import AppKit

/// Light bulb in the menu bar: a slider per display, the monitor volume while the sound goes to it, and the sync toggle.
final class MenuBar: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var rows: [SliderRow] = []

    override init() {
        super.init()
        item.button?.image = bulbIcon()
        item.button?.image?.accessibilityDescription = "Bazuca Bright"
        menu.delegate = self
        item.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        rows = []
        let audio = audioMonitor()
        for d in displays {
            // Refreshing picks up changes made with the monitor's own buttons.
            let row = add(SliderRow(d, d.name, get: { d.brightness }, set: { userSet(d, $0) }))
            d.refresh { row.update() }
            if d === audio {
                let vol = add(SliderRow(d, d.name + " Volume", get: { d.muted ? 0 : d.volume }, set: { d.setVolume($0) }))
                d.refreshVolume { vol.update() }
            }
        }
        if displays.isEmpty { menu.addItem(withTitle: "No controllable displays", action: nil, keyEquivalent: "") }
        menu.addItem(.separator())
        let sync = NSMenuItem(title: "Sync external with Mac", action: #selector(toggleSync), keyEquivalent: "")
        sync.target = self
        sync.state = config.sync ? .on : .off
        sync.isEnabled = macDisplay != nil && !externalDisplays.isEmpty
        menu.addItem(sync)
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = startsAtLogin() ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Bazuca Bright", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func add(_ row: SliderRow) -> SliderRow {
        rows.append(row)
        let mi = NSMenuItem()
        mi.view = row
        menu.addItem(mi)
        return row
    }

    func menuDidClose(_ menu: NSMenu) { rows = [] }

    func open() { item.button?.performClick(nil) }

    /// Keeps open sliders in step with changes from keys or the light sensor.
    func update(_ d: Display) { rows.filter { $0.display === d }.forEach { $0.update() } }

    @objc private func toggleSync() {
        config.sync.toggle()
        if config.sync { rememberProportion() }
        config.save()
    }

    @objc private func toggleLogin(_ mi: NSMenuItem) { setStartAtLogin(mi.state == .off) }

    @objc private func quit() { exit(0) }  // launchd only restarts on a crash
}

private final class SliderRow: NSView {
    let display: Display
    private let get: () -> Double
    private let set: (Double) -> Void
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let value = NSTextField(labelWithString: "")

    init(_ d: Display, _ title: String, get: @escaping () -> Double, set: @escaping (Double) -> Void) {
        display = d
        self.get = get
        self.set = set
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 50))
        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.frame = NSRect(x: 14, y: 27, width: 180, height: 17)
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        value.textColor = .secondaryLabelColor
        value.alignment = .right
        value.frame = NSRect(x: 196, y: 27, width: 50, height: 17)
        slider.frame = NSRect(x: 14, y: 4, width: 232, height: 22)
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(changed)
        [name, value, slider].forEach(addSubview)
        update()
    }

    required init?(coder: NSCoder) { nil }

    func update() {
        slider.doubleValue = get()
        value.stringValue = "\(Int(get().rounded()))%"
    }

    @objc private func changed() {
        set(slider.doubleValue)
        value.stringValue = "\(Int(slider.doubleValue.rounded()))%"
    }
}

/// Round light bulb with a filament, drawn as a template image for the menu bar (18 × 18 pt).
private func bulbIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        NSColor.black.set()
        let c = NSPoint(x: 9, y: 11.3), r: CGFloat = 5.6
        let glass = NSBezierPath()
        glass.appendArc(withCenter: c, radius: r, startAngle: 232, endAngle: -52, clockwise: true)
        glass.curve(to: NSPoint(x: 11.1, y: 5.2), controlPoint1: NSPoint(x: 11.9, y: 6.6), controlPoint2: NSPoint(x: 11.1, y: 6.0))
        glass.line(to: NSPoint(x: 6.9, y: 5.2))
        glass.curve(to: NSPoint(x: c.x + r * cos(232 * .pi / 180), y: c.y + r * sin(232 * .pi / 180)), controlPoint1: NSPoint(x: 6.9, y: 6.0), controlPoint2: NSPoint(x: 6.1, y: 6.6))
        glass.close()
        glass.lineWidth = 1.4
        glass.lineJoinStyle = .round
        glass.stroke()

        let base = NSBezierPath()
        base.move(to: NSPoint(x: 7.2, y: 3.5)); base.line(to: NSPoint(x: 10.8, y: 3.5))
        base.move(to: NSPoint(x: 8.1, y: 1.8)); base.line(to: NSPoint(x: 9.9, y: 1.8))
        base.lineWidth = 1.4
        base.lineCapStyle = .round
        base.stroke()

        let filament = NSBezierPath()
        for s: CGFloat in [-1, 1] {
            let stem = NSPoint(x: 9 + s * 0.95, y: 9.4)
            filament.move(to: NSPoint(x: stem.x, y: 5.2))
            filament.line(to: stem)
            filament.appendArc(withCenter: NSPoint(x: stem.x + s * 0.85, y: stem.y + 0.85), radius: 1.2,
                               startAngle: s < 0 ? -45 : 225, endAngle: s < 0 ? 315 : -135, clockwise: s > 0)
        }
        filament.lineWidth = 0.8
        filament.lineCapStyle = .round
        filament.stroke()
        return true
    }
    img.isTemplate = true
    return img
}
