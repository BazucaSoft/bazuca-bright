import AppKit
import Security
import ServiceManagement

var verbose = false
var displays: [Display] = []
var menuBar: MenuBar!
var tap: CFMachPort?
var signalSources: [DispatchSourceSignal] = []

var macDisplay: Display? { displays.first { $0.builtin } }
var externalDisplays: [Display] { displays.filter { !$0.builtin } }

let label = "com.bazucasoft.bright"  // bundle id, also the launchd label
let plistPath = home + "/Library/LaunchAgents/\(label).plist"  // macOS 12 and ad-hoc builds (see signedWithTeam)
let logPath = home + "/Library/Logs/bright.log"
let timeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss "; return f }()

func note(_ s: String) { fputs(timeFormat.string(from: Date()) + s + "\n", stderr) }

/// Opening Bazuca Bright while it runs (Finder, Spotlight, Launchpad) opens the light bulb menu.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        menuBar.open()
        return false
    }
}

private let appDelegate = AppDelegate()

// MARK: - Sync

/// Mac brightness changes right after a key press or slider move come from the user, not the light sensor.
private var macAdjustedUntil = Date.distantPast

/// Sync keeps the proportion between the current Mac and external values.
func rememberProportion() {
    guard let mac = macDisplay else { return }
    for e in externalDisplays { config.refs[e.key] = Ref(mac: mac.brightness, ext: e.brightness) }
    saveSoon()
}

func follow() {
    guard config.sync, let mac = macDisplay else { return }
    for e in externalDisplays {
        guard let r = config.refs[e.key] else { continue }
        let v = (r.ext * mac.brightness / max(r.mac, 1)).rounded()
        if v != e.brightness.rounded() { e.set(v); menuBar.update(e) }
    }
}

/// A change made by hand (keys or slider).
func userSet(_ d: Display, _ value: Double) {
    if d.builtin { macAdjustedUntil = Date() + 1.5 }
    d.set(value)
    if config.sync { rememberProportion() }
}

private func macBrightnessChanged(_ value: Double) {
    guard let mac = macDisplay else { return }
    mac.brightness = value * 100
    menuBar.update(mac)
    if verbose { note("Mac display: \(Int(mac.brightness.rounded()))%") }
    guard config.sync else { return }
    if Date() < macAdjustedUntil { rememberProportion() } else { follow() }
}

private var observed = Set<CGDirectDisplayID>()

private func observeMac() {
    guard let mac = macDisplay, !observed.contains(mac.id) else { return }
    let r = dsObserve(mac.id, mac.id) { _, _, _, _, info in
        guard let v = (info as NSDictionary?)?["value"] as? Double else { return }
        DispatchQueue.main.async { macBrightnessChanged(v) }
    }
    if r == 0 { observed.insert(mac.id) } else { note("Could not watch the Mac display brightness (\(r)).") }
}

func reloadDisplays() {
    let old = displays
    displays = discoverDisplays()
    observeMac()
    for e in externalDisplays {
        if let o = old.first(where: { $0.key == e.key }) { e.adopt(o) }
        e.refresh { if config.sync { follow() } }
        e.refreshVolume()
    }
    note("Displays: " + (displays.map { $0.name + ($0.builtin ? "" : " (DDC)") }.joined(separator: ", ")))
}

private var reloadWork: DispatchWorkItem?

/// Monitors plugged in or out, or waking up: debounced, the system sends several callbacks.
func scheduleReload() {
    reloadWork?.cancel()
    let w = DispatchWorkItem { reloadDisplays() }
    reloadWork = w
    DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
}

// MARK: - Keys

/// Steps on the same 16-step grid as macOS (64 with ⌥⇧ held).
private func stepped(_ v: Double, up: Bool, fine: Bool) -> Double {
    let s = fine ? 100.0 / 64 : 100.0 / 16
    return ((v / s).rounded() + (up ? 1 : -1)) * s
}

/// Brightness keys over an external display are handled here; over the Mac display they go on to macOS.
private func brightnessKey(up: Bool, down: Bool, fine: Bool) -> Bool {
    var id: CGDirectDisplayID = 0, n: UInt32 = 0
    CGGetDisplaysWithPoint(CGEvent(source: nil)?.location ?? .zero, 1, &id, &n)
    guard n > 0, let d = displays.first(where: { $0.id == id }), !d.builtin else {
        macAdjustedUntil = Date() + 1.5
        return false
    }
    guard down else { return true }
    let press = {
        userSet(d, stepped(d.brightness, up: up, fine: fine))
        menuBar.update(d)
        OSD.shared.show(d)
        if verbose { note("\(d.name): \(Int(d.brightness.rounded()))%") }
    }
    // Step from the monitor's real value, not a guess.
    if d.brightnessKnown { press() } else { d.refresh(press) }
    return true
}

/// Volume keys go to the monitor only while the sound goes to it; otherwise macOS handles them.
private func volumeKey(_ code: Int, down: Bool, fine: Bool) -> Bool {
    guard let d = audioMonitor() else { return false }
    guard down else { return true }
    let press = {
        if code == 7 { d.toggleMute() } else { d.setVolume(stepped(d.unmuted ?? d.volume, up: code == 0, fine: fine)) }
        menuBar.update(d)
        OSD.shared.show(volumeOf: d)
        if verbose { note("\(d.name) volume: " + (d.muted ? "muted" : "\(Int(d.volume.rounded()))%")) }
    }
    if d.volumeKnown { press() } else { d.refreshVolume(press) }
    return true
}

private func handle(_ event: CGEvent) -> Bool {
    guard let e = NSEvent(cgEvent: event), e.subtype.rawValue == 8 else { return false }
    let code = (e.data1 & 0xFFFF0000) >> 16
    let down = (e.data1 & 0xFF00) >> 8 == 0xA
    let fine = e.modifierFlags.contains([.shift, .option])
    switch code {
    case 2, 3: return brightnessKey(up: code == 2, down: down, fine: fine)  // NX_KEYTYPE_BRIGHTNESS_UP / DOWN
    case 0, 1, 7: return volumeKey(code, down: down, fine: fine)            // NX_KEYTYPE_SOUND_UP / DOWN, MUTE
    default: return false
    }
}

/// The tap re-sends every system-defined event (special keys, but also mouse button events), which needs
/// Accessibility. Without it WindowServer drops them all ("Sender is prohibited from synthesizing events")
/// and clicks stop working, so the tap only exists while that permission is granted.
private func startTap() -> Bool {
    // Both checks: on 2026-11-28 the first one alone said yes right after the permission was reset, and clicks died.
    guard CGPreflightPostEventAccess() && AXIsProcessTrusted() else { return false }
    let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                              eventsOfInterest: CGEventMask(1 << 14),  // system-defined (special keys) only
                              callback: { _, type, event, _ in
        tapProven = true
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        return handle(event) ? nil : Unmanaged.passUnretained(event)
    }, userInfo: nil)
    guard let t else { return false }
    tap = t
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
    watchTap()
    return true
}

// Safety net for the clicks: an active tap without a real Accessibility permission makes WindowServer drop every
// system-defined event, mouse buttons included, and the checks above said yes wrongly twice (2026-11-28 and 11-29).
// Every mouse click also produces a system-defined event, so the first click after the tap starts proves it works.
// Until then, a click the system saw but the tap didn't means the tap is swallowing them: it is removed at once.
private var tapProven = false
private var tapWatch: Timer?

private func watchTap() {
    tapProven = false
    let started = Date()
    tapWatch?.invalidate()
    let t = Timer(timeInterval: 0.5, repeats: true) { _ in
        if tapProven { tapWatch?.invalidate(); tapWatch = nil; return }
        let buttons: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let sinceClick = buttons.flatMap { b in [CGEventSourceStateID.hidSystemState, .combinedSessionState]
            .map { CGEventSource.secondsSinceLastEventType($0, eventType: b) } }.min() ?? .infinity
        // A click after the tap started, long enough ago that the tap should have seen it.
        guard sinceClick < Date().timeIntervalSince(started), sinceClick > 0.3 else { return }
        removeTap()
        note("The keys tap was swallowing mouse clicks (Accessibility not really granted): removed it. "
            + "Allow Bazuca Bright in System Settings → Privacy & Security → Accessibility.")
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
    RunLoop.main.add(t, forMode: .common)
    tapWatch = t
}

private func removeTap() {
    tapWatch?.invalidate()
    tapWatch = nil
    guard let t = tap else { return }
    CGEvent.tapEnable(tap: t, enable: false)
    CFMachPortInvalidate(t)
    tap = nil
}

/// The permission answer is cached for the life of the process, so a change in System Settings is only seen
/// by a new one: exit and let launchd start it again (KeepAlive restarts on a non-zero exit).
private func relaunch() {
    config.save()
    note("Accessibility settings changed: restarting.")
    exit(1)
}

// MARK: - Commands

func runDaemon() {
    // launchd can't put "~" in the bundled plist's StandardErrorPath, so the log is opened here.
    if isatty(STDERR_FILENO) == 0 { freopen(logPath, "a", stderr); setvbuf(stderr, nil, _IOLBF, 0) }  // freopen makes it fully buffered
    try? FileManager.default.createDirectory(atPath: configDir, withIntermediateDirectories: true)
    let lock = open(lockPath, O_CREAT | O_RDWR, 0o644)
    // A copy that is handing over (see setStartAtLogin) may still hold the lock for a moment.
    var locked = false
    for _ in 0..<50 where lock >= 0 {
        if flock(lock, LOCK_EX | LOCK_NB) == 0 { locked = true; break }
        usleep(100_000)
    }
    guard locked else { note("bright is already running."); exit(1) }
    startAtLoginOnFirstOpen()

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.delegate = appDelegate
    config = Config.load()
    menuBar = MenuBar()
    reloadDisplays()

    if !startTap() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        note("Missing Accessibility permission (needed for the brightness and volume keys): System Settings → Privacy & Security → Accessibility.")
    }
    // Posted when the Accessibility list changes in System Settings.
    DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.accessibility.api"),
                                                        object: nil, queue: .main) { _ in
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { relaunch() }
    }

    CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
        if !flags.contains(.beginConfigurationFlag) { DispatchQueue.main.async { scheduleReload() } }
    }, nil)
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
        scheduleReload()
    }

    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { config.save(); exit(0) }
        src.resume()
        signalSources.append(src)
    }
    app.run()
}

@discardableResult
func run(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

func install() {
    guard enableStartAtLogin(), let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { exit(1) }
    print("""
        Installed: bright starts now and at every login.
        The first time, macOS asks for Accessibility permission for \(exe) (brightness and volume keys).
        Log: ~/Library/Logs/bright.log
        """)
}

// MARK: - Start at login

/// Started by launchd as the login item (not opened from Finder, Spotlight or Terminal).
let isLoginItem = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label

/// Starts the app at every login, and now. Errors go to the log.
@discardableResult
func enableStartAtLogin() -> Bool {
    guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { return false }
    if #available(macOS 13, *), signedWithTeam() {
        // Registered from inside the app, Login Items shows it with the app's name and icon.
        // Unregister first so a rebuilt app is the one that runs.
        legacyUninstall()
        let service = SMAppService.agent(plistName: "\(label).plist")
        try? service.unregister()
        do { try service.register() } catch { note("Could not register \(label): \(error)"); return false }
        if service.status == .requiresApproval {
            note("Turn on Bazuca Bright in System Settings > General > Login Items.")
            SMAppService.openSystemSettingsLoginItems()
        }
        return true
    }
    unregisterAgent()
    return legacyInstall(exe)
}

func startsAtLogin() -> Bool {
    if #available(macOS 13, *), signedWithTeam() { return SMAppService.agent(plistName: "\(label).plist").status == .enabled }
    return FileManager.default.fileExists(atPath: plistPath)
}

/// The first time the app is opened (Finder, Spotlight) it also starts at every login, and the login item takes over.
func startAtLoginOnFirstOpen() {
    let flag = configDir + "/opened"
    guard !isLoginItem, isatty(STDIN_FILENO) == 0, !FileManager.default.fileExists(atPath: flag) else { return }
    FileManager.default.createFile(atPath: flag, contents: nil)
    if enableStartAtLogin(), startsAtLogin() { prepareToQuit(); exit(0) }
}

/// Removing the login item also stops the process it started, so the running copy hands over: to the login item
/// when turning it on, to a new copy of the app when turning it off.
func setStartAtLogin(_ on: Bool) {
    if on {
        if enableStartAtLogin(), startsAtLogin() { prepareToQuit(); exit(0) }
        return
    }
    let open = NSWorkspace.OpenConfiguration()
    open.createsNewApplicationInstance = true
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: open) { _, _ in
        DispatchQueue.main.async { prepareToQuit(); uninstall(); exit(0) }
    }
}

/// Before another copy takes over (see setStartAtLogin).
func prepareToQuit() { config.save() }

func legacyInstall(_ exe: String) -> Bool {
    let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key><array><string>\(exe)</string><string>run</string></array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
            <key>ProcessType</key><string>Interactive</string>
            <key>StandardErrorPath</key><string>\(logPath)</string>
        </dict>
        </plist>

        """
    do { try plist.write(toFile: plistPath, atomically: true, encoding: .utf8) } catch {
        note("Could not write \(plistPath): \(error)"); return false
    }
    run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
    guard run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plistPath]) == 0 else {
        note("launchctl failed to load \(plistPath)."); return false
    }
    return true
}

func legacyUninstall() {
    guard FileManager.default.fileExists(atPath: plistPath) else { return }
    run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
    try? FileManager.default.removeItem(atPath: plistPath)
}

/// SMAppService pins the login item to the app's signature: an ad-hoc signed build (no team) is refused after every
/// rebuild or update (OS_REASON_CODESIGNING), so those builds use a LaunchAgent in ~/Library/LaunchAgents instead.
func signedWithTeam() -> Bool {
    var code: SecStaticCode?
    var info: CFDictionary?
    guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess, let code,
          SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
    else { return false }
    return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] != nil
}

func unregisterAgent() {
    if #available(macOS 13, *) { try? SMAppService.agent(plistName: "\(label).plist").unregister() }
}

func uninstall() {
    unregisterAgent()
    legacyUninstall()
    print("Removed start at login.")
}

func help() {
    print("""
        bright — brightness keys control the display under the mouse cursor;
        volume keys control the monitor while the sound goes to it (DisplayPort/HDMI)

        Commands:
          bright install      start automatically at login (launchd)
          bright uninstall    remove start at login
          bright run [-v]     run in the foreground (-v prints changes)
          bright help         show this list

        Settings are in the menu bar (light bulb). Config: ~/.config/bright/config
        """)
}

// MARK: - main

setvbuf(stdout, nil, _IOLBF, 0)
var args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn") }
// Opened from Finder, Spotlight or Launchpad while not running (no arguments, no terminal): run.
if args.isEmpty && isatty(STDIN_FILENO) == 0 { args = ["run"] }

switch args.first {
case "run":
    verbose = args.contains("-v")
    runDaemon()
case "install": install()
case "uninstall": uninstall()
case nil, "help", "-h", "--help": help()
default:
    note("Unknown command: \(args[0])\n")
    help()
    exit(1)
}
