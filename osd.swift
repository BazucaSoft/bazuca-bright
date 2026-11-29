import AppKit

/// Brightness and volume HUD matching the one macOS shows for the built-in display (measured from a screenshot of
/// macOS 27: Liquid Glass capsule at the top right, sun on the left, 16-segment bar). macOS only shows
/// its own HUD for the built-in display and its own outputs, so this one is used for monitors.
final class OSD {
    static let shared = OSD()
    private let size = NSSize(width: 307, height: 65)
    private var panel: NSPanel!
    private let bar = Bar()
    private let icon = NSImageView()
    private var hideWork: DispatchWorkItem?

    /// White in dark mode, black in light mode, at full strength like the system HUD.
    static let ink = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .white : .black }

    private func build() {
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false

        let content = NSView(frame: NSRect(origin: .zero, size: size))
        icon.symbolConfiguration = .init(pointSize: 21, weight: .medium)
        icon.contentTintColor = OSD.ink
        icon.frame = NSRect(x: 22.5, y: (size.height - 27) / 2, width: 27, height: 27)
        bar.frame = NSRect(x: 62.5, y: (size.height - 4) / 2, width: 212.5, height: 4)
        [icon, bar].forEach(content.addSubview)

        panel.contentView = glassView(content, radius: size.height / 2)
    }

    func show(_ d: Display) { show(on: d.screen, symbol: "sun.max.fill", fraction: d.brightness / 100) }

    /// On the screen under the cursor, like the brightness HUD.
    func show(volumeOf d: Display) {
        let v = d.muted ? 0 : d.volume
        let symbol = d.muted ? "speaker.slash.fill" : v == 0 ? "speaker.fill" : v < 34 ? "speaker.wave.1.fill"
            : v < 67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        let mouse = NSEvent.mouseLocation
        show(on: NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }, symbol: symbol, fraction: v / 100)
    }

    private func show(on target: NSScreen?, symbol: String, fraction: Double) {
        guard let screen = target ?? NSScreen.main else { return }
        if panel == nil { build() }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        bar.fraction = fraction
        // 10 pt below the menu bar (30 pt; some screens report none when it auto-hides) and from the right edge.
        let f = screen.frame
        let menuBar = max(f.maxY - screen.visibleFrame.maxY, 30)
        panel.setFrameOrigin(NSPoint(x: f.maxX - size.width - 10, y: f.maxY - menuBar - 10 - size.height))
        if !panel.isVisible || panel.alphaValue < 1 {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; self?.panel.animator().alphaValue = 0 },
                                                 completionHandler: { if self?.panel.alphaValue == 0 { self?.panel.orderOut(nil) } })
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }
}

/// 16 segments like macOS; a value between steps (fine steps, sync, monitor buttons) fills part of one.
private final class Bar: NSView {
    var fraction = 0.0 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let n = 16, gap: CGFloat = 1
        let w = (bounds.width - gap * CGFloat(n - 1)) / CGFloat(n)
        let r = bounds.height / 2
        NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).addClip()  // rounded ends of the whole bar
        for i in 0..<n {
            let seg = NSRect(x: CGFloat(i) * (w + gap), y: 0, width: w, height: bounds.height)
            OSD.ink.withAlphaComponent(0.23).setFill()
            NSBezierPath(roundedRect: seg, xRadius: 1, yRadius: 1).fill()
            let filled = min(1, max(0, fraction * Double(n) - Double(i)))
            guard filled > 0 else { continue }
            OSD.ink.setFill()
            var part = seg
            part.size.width = w * filled
            NSBezierPath(roundedRect: part, xRadius: 1, yRadius: 1).fill()
        }
    }
}

/// Liquid Glass on macOS 26; a blurred HUD background with the same shape on older systems.
func glassView(_ content: NSView, radius: CGFloat) -> NSView {
    if #available(macOS 26.0, *) {
        let glass = NSGlassEffectView(frame: content.frame)
        glass.cornerRadius = radius
        glass.contentView = content
        return glass
    }
    let blur = NSVisualEffectView(frame: content.frame)
    blur.material = .hudWindow
    blur.blendingMode = .behindWindow
    blur.state = .active
    blur.wantsLayer = true
    blur.layer?.cornerRadius = radius
    blur.layer?.masksToBounds = true
    content.autoresizingMask = [.width, .height]
    blur.addSubview(content)
    return blur
}
