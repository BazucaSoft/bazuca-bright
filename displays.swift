import AppKit
import IOKit

// MARK: - Private APIs (loaded at runtime)

private let ds = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
private let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
private func fn<T>(_ lib: UnsafeMutableRawPointer?, _ name: String, _: T.Type) -> T {
    unsafeBitCast(dlsym(lib, name)!, to: T.self)
}

private let dsGet = fn(ds, "DisplayServicesGetBrightness", (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32).self)
private let dsSet = fn(ds, "DisplayServicesSetBrightness", (@convention(c) (CGDirectDisplayID, Float) -> Int32).self)
let dsObserve = fn(ds, "DisplayServicesRegisterForBrightnessChangeNotifications",
                   (@convention(c) (CGDirectDisplayID, CGDirectDisplayID, CFNotificationCallback) -> Int32).self)
private let avCreate = fn(iokit, "IOAVServiceCreateWithService", (@convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?).self)
private let avWrite = fn(iokit, "IOAVServiceWriteI2C", (@convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn).self)
private let avRead = fn(iokit, "IOAVServiceReadI2C", (@convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn).self)

// MARK: - DDC/CI (I2C address 0x37)

let vcpBrightness: UInt8 = 0x10
let vcpVolume: UInt8 = 0x62

/// All DDC traffic goes through one queue: monitors need ~50 ms between commands.
private let ddcQueue = DispatchQueue(label: "bright.ddc")

private func ddcWrite(_ av: CFTypeRef, _ vcp: UInt8, _ value: UInt16) -> Bool {
    var p: [UInt8] = [0x84, 0x03, vcp, UInt8(value >> 8), UInt8(value & 0xFF), 0]
    p[5] = p[0..<5].reduce(0x6E ^ 0x51, ^)
    return avWrite(av, 0x37, 0x51, &p, 6) == kIOReturnSuccess
}

/// (current, max), or nil if the monitor gave no valid answer.
private func ddcRead(_ av: CFTypeRef, _ vcp: UInt8) -> (UInt16, UInt16)? {
    for _ in 0..<3 {
        var req: [UInt8] = [0x82, 0x01, vcp, 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ vcp]
        if avWrite(av, 0x37, 0x51, &req, 4) == kIOReturnSuccess {
            usleep(40_000)
            var r = [UInt8](repeating: 0, count: 12)
            if avRead(av, 0x37, 0x51, &r, 12) == kIOReturnSuccess, r[1] == 0x88, r[2] == 0x02, r[3] == 0, r[4] == vcp,
               r[0..<10].reduce(0x50, ^) == r[10] {
                return (UInt16(r[8]) << 8 | UInt16(r[9]), UInt16(r[6]) << 8 | UInt16(r[7]))
            }
        }
        usleep(50_000)
    }
    return nil
}

// MARK: - Displays

final class Display {
    let id: CGDirectDisplayID
    let name: String
    let key: String       // stable across reconnects, used in the config
    let av: CFTypeRef?    // DDC channel; nil for the built-in display
    var brightness = 50.0 // 0–100
    var volume = 50.0     // 0–100, monitor speakers / headphone jack
    /// Volume to restore while muted: the monitor has no DDC mute, so muting sets the volume to 0.
    private(set) var unmuted: Double?
    private var maxValue: [UInt8: UInt16] = [:]
    /// Values read from or written to the monitor; the others are a guess (after waking it may not answer yet).
    private var known = Set<UInt8>()
    private var pending: [UInt8: UInt16] = [:]
    private var writing = false

    var builtin: Bool { av == nil }
    var screen: NSScreen? { NSScreen.screens.first { $0.displayID == id } }

    init(id: CGDirectDisplayID, av: CFTypeRef?) {
        self.id = id
        self.av = av
        name = NSScreen.screens.first { $0.displayID == id }?.localizedName ?? (av == nil ? "Built-in Display" : "External Display")
        key = String(format: "%x-%x-%x", CGDisplayVendorNumber(id), CGDisplayModelNumber(id), CGDisplaySerialNumber(id))
        if av == nil {
            var b: Float = 0.5
            if dsGet(id, &b) == 0 { brightness = Double(b) * 100 }
        }
    }

    var brightnessKnown: Bool { av == nil || known.contains(vcpBrightness) }
    var volumeKnown: Bool { known.contains(vcpVolume) }

    /// The same monitor's last values before a reload, until it answers again.
    func adopt(_ old: Display) {
        brightness = old.brightness
        volume = old.volume
        unmuted = old.unmuted
    }

    func set(_ value: Double) {
        brightness = min(100, max(0, value))
        guard av != nil else { _ = dsSet(id, Float(brightness / 100)); return }
        write(vcpBrightness, brightness)
    }

    func setVolume(_ value: Double) {
        unmuted = nil
        volume = min(100, max(0, value))
        write(vcpVolume, volume)
    }

    func toggleMute() {
        if let u = unmuted { return setVolume(u) }
        let v = volume
        setVolume(0)
        unmuted = v
    }

    private func write(_ vcp: UInt8, _ percent: Double) {
        known.insert(vcp)
        pending[vcp] = UInt16((percent / 100 * Double(maxValue[vcp] ?? 100)).rounded())
        flush()
    }

    /// Writes only the latest value: a fast key repeat or slider drag doesn't queue up stale writes.
    private func flush() {
        guard !writing, let (vcp, v) = pending.first, let av else { return }
        pending[vcp] = nil
        writing = true
        ddcQueue.async {
            let ok = ddcWrite(av, vcp, v)
            usleep(50_000)
            DispatchQueue.main.async {
                if !ok { note("DDC write failed on \(self.name)") }
                self.writing = false
                self.flush()
            }
        }
    }

    /// Reads the monitor's current value (it may have been changed with its own buttons).
    func refresh(_ done: @escaping () -> Void = {}) {
        guard let av else {
            var b: Float = 0
            if dsGet(id, &b) == 0 { brightness = Double(b) * 100 }
            return done()
        }
        read(av, vcpBrightness, done) { self.brightness = $0 }
    }

    func refreshVolume(_ done: @escaping () -> Void = {}) {
        guard let av else { return done() }
        read(av, vcpVolume, done) {
            if $0 > 0 { self.unmuted = nil }  // raised with the monitor's own buttons
            self.volume = $0
        }
    }

    var muted: Bool { unmuted != nil }

    private func read(_ av: CFTypeRef, _ vcp: UInt8, _ done: @escaping () -> Void, _ apply: @escaping (Double) -> Void) {
        ddcQueue.async {
            let r = ddcRead(av, vcp)
            DispatchQueue.main.async {
                if let (cur, max) = r, max > 0, !self.writing, self.pending[vcp] == nil {
                    self.maxValue[vcp] = max
                    self.known.insert(vcp)
                    apply(Double(cur) * 100 / Double(max))
                }
                done()
            }
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0 }
}

private func prop(_ e: io_registry_entry_t, _ key: String, recursive: Bool = false) -> Any? {
    recursive
        ? IORegistryEntrySearchCFProperty(e, kIOServicePlane, key as CFString, nil, IOOptionBits(kIORegistryIterateRecursively))
        : IORegistryEntryCreateCFProperty(e, key as CFString, nil, 0)?.takeRetainedValue()
}

/// EDID identity of the monitor behind an external AV service: walk up to its `dispextN` node,
/// whose framebuffer child publishes the product attributes.
private func productAttributes(_ service: io_service_t) -> [String: Any]? {
    var e = service
    IOObjectRetain(e)
    defer { IOObjectRelease(e) }
    while true {
        var name = [CChar](repeating: 0, count: 128)
        IORegistryEntryGetName(e, &name)
        if String(cString: name).hasPrefix("dispext") {
            return (prop(e, "DisplayAttributes", recursive: true) as? [String: Any])?["ProductAttributes"] as? [String: Any]
        }
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(e, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        IOObjectRelease(e)
        e = parent
    }
}

/// Built-in display first, then externals that answer DDC.
func discoverDisplays() -> [Display] {
    var services: [(attrs: [String: Any]?, av: CFTypeRef)] = []
    var iter: io_iterator_t = 0
    IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter)
    while case let s = IOIteratorNext(iter), s != 0 {
        if prop(s, "Location") as? String == "External", let av = avCreate(nil, s)?.takeRetainedValue() {
            services.append((productAttributes(s), av))
        }
        IOObjectRelease(s)
    }
    IOObjectRelease(iter)

    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    var result: [Display] = []
    var externals: [CGDirectDisplayID] = []
    for id in ids.prefix(Int(n)) {
        if CGDisplayIsBuiltin(id) != 0 { result.insert(Display(id: id, av: nil), at: 0) } else { externals.append(id) }
    }
    for id in externals {
        let i = services.firstIndex { s in
            guard let a = s.attrs else { return false }
            return a["LegacyManufacturerID"] as? UInt32 == CGDisplayVendorNumber(id)
                && a["ProductID"] as? UInt32 == CGDisplayModelNumber(id)
                && a["SerialNumber"] as? UInt32 == CGDisplaySerialNumber(id)
        } ?? (externals.count == 1 && services.count == 1 ? 0 : nil)
        if let i { result.append(Display(id: id, av: services.remove(at: i).av)) }
    }
    return result
}
