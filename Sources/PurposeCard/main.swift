// Derived in part from op-why (MIT, see LICENSES/op-why.txt).
// Information only. Approval, cancellation and all input stay in 1Password.
import AppKit
import CardLogic

let arguments = CommandLine.arguments
let isPreview = arguments.count == 4 && arguments[1] == "--preview"
let isCheck = arguments.count == 2 && arguments[1] == "--check"
guard isPreview || isCheck || arguments.count == 2, isPreview || isCheck || (Int32(arguments[1]) ?? 0) > 1 else { exit(64) }
let parent = Int32(arguments[1]) ?? 0

var content = [
    "reason": "读取部署令牌，用于检查测试环境的构建状态", "action": "读取字段", "project": "~/Developer/示例项目",
    "vault": "开发", "item": "部署服务", "target": "npm",
]
if !isPreview && !isCheck {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    guard input.count <= 8192, let fields = try? JSONDecoder().decode([String: String].self, from: input) else { exit(65) }
    content = fields
}

func report(_ line: String) {
    print(line)
    fflush(stdout)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
if isPreview { app.appearance = NSAppearance(named: arguments[2] == "dark" ? .darkAqua : .aqua) }
guard let screen = NSScreen.main else { exit(1) }

final class PurposeCard: NSView {
    override var isFlipped: Bool { true }
    override var allowsVibrancy: Bool { false }
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "1Password 访问用途")
    private let source = NSTextField(labelWithString: "1PassAgent")
    private let purpose = NSTextField(wrappingLabelWithString: content["reason"] ?? "")
    private var rows: [(NSTextField, NSTextField)] = []
    private var tableTop: CGFloat = 0
    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    private var needsContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    private var accent: NSColor {
        isDark ? NSColor(srgbRed: 1, green: 0.82, blue: 0.47, alpha: 1)
               : NSColor(srgbRed: 0.12, green: 0.32, blue: 0.56, alpha: 1)
    }

    init() {
        super.init(frame: .zero)
        icon.image = NSImage(systemSymbolName: "touchid", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 22, weight: .medium)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        source.font = .systemFont(ofSize: 12, weight: .medium)
        source.alignment = .right
        purpose.font = .systemFont(ofSize: 16, weight: .medium)
        purpose.maximumNumberOfLines = 0
        purpose.lineBreakMode = .byWordWrapping
        for view in [icon, title, source, purpose] { addSubview(view) }
        for (key, name) in [("操作", "action"), ("项目", "project"), ("保险库", "vault"), ("条目", "item"), ("交给", "target")] {
            guard let value = content[name], !value.isEmpty else { continue }
            let label = NSTextField(labelWithString: key), text = NSTextField(labelWithString: value)
            label.font = .systemFont(ofSize: 12, weight: .medium)
            text.font = .systemFont(ofSize: 12.5, weight: .regular)
            text.lineBreakMode = .byTruncatingMiddle
            text.maximumNumberOfLines = 1
            text.setAccessibilityLabel(key + " " + value)
            rows.append((label, text))
            addSubview(label)
            addSubview(text)
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    @discardableResult
    func fit(_ width: CGFloat) -> NSSize {
        let inner = width - 36
        let height = ceil(purpose.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: inner, height: 1500)).height)
        tableTop = 43 + height + 11
        let size = NSSize(width: width, height: tableTop + CGFloat(rows.count) * 21 + 28)
        setFrameSize(size)
        icon.frame = NSRect(x: 17, y: 11, width: 25, height: 25)
        title.frame = NSRect(x: 49, y: 14, width: width - 175, height: 20)
        source.frame = NSRect(x: width - 125, y: 15, width: 108, height: 18)
        purpose.frame = NSRect(x: 16, y: 43, width: inner, height: height)
        for (index, row) in rows.enumerated() {
            let y = tableTop + 8 + CGFloat(index) * 21
            row.0.frame = NSRect(x: 24, y: y, width: 53, height: 18)
            row.1.frame = NSRect(x: 80, y: y, width: width - 105, height: 18)
        }
        needsDisplay = true
        return size
    }

    /// Try narrower cards before giving up on a small screen.
    func fit(beside box: CGRect, in area: CGRect) -> CGRect? {
        let width = min(area.width - 24, max(370, min(box.width, 480)))
        for candidate in [width, 370, 310] where candidate >= 310 && candidate <= width {
            if let target = placement(near: box, in: area, size: fit(candidate)) { return target }
        }
        return nil
    }

    private func refresh() {
        icon.contentTintColor = accent
        title.textColor = accent
        let quiet: NSColor = needsContrast ? .labelColor : .secondaryLabelColor
        source.textColor = quiet
        rows.forEach { $0.0.textColor = quiet }
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    override func draw(_ dirtyRect: NSRect) {
        let border: CGFloat = needsContrast ? 1.5 : 0.75
        let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: border / 2, dy: border / 2), xRadius: 18, yRadius: 18)
        let isSolid = needsContrast || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        (isDark ? NSColor(srgbRed: 0.075, green: 0.10, blue: 0.15, alpha: isSolid ? 1 : 0.90)
                : NSColor(srgbRed: 0.99, green: 0.985, blue: 0.97, alpha: isSolid ? 1 : 0.90)).setFill()
        edge.fill()
        accent.withAlphaComponent(needsContrast ? 0.85 : 0.32).setStroke()
        edge.lineWidth = border
        edge.stroke()
        let box = NSRect(x: 12, y: tableTop, width: bounds.width - 24, height: bounds.height - tableTop - 12)
        NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.064 : 0.047).setFill()
        NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
    }
}

let card = PurposeCard()
let panel = NSPanel(
    contentRect: NSRect(origin: .zero, size: card.fit(min(406, screen.visibleFrame.width - 32))),
    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
panel.level = .floating
panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
panel.hidesOnDeactivate = false
panel.ignoresMouseEvents = true
panel.isOpaque = false
panel.hasShadow = true
panel.backgroundColor = .clear
panel.animationBehavior = .none
let blur = NSVisualEffectView(frame: card.bounds)
blur.material = .popover
blur.blendingMode = .behindWindow
blur.state = .active
blur.wantsLayer = true
blur.layer?.cornerRadius = 18
blur.layer?.masksToBounds = true
blur.addSubview(card)
panel.contentView = blur

if isPreview {
    // Renders only this view with fictional names. It never captures the screen.
    card.appearance = app.appearance
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(card.bounds.width) * 2, pixelsHigh: Int(card.bounds.height) * 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
    bitmap.size = card.bounds.size
    card.cacheDisplay(in: card.bounds, to: bitmap)
    guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
    try png.write(to: URL(fileURLWithPath: arguments[3]))
    exit(0)
}

/// Owner, visibility and geometry of 1Password's own windows. No titles, screenshots or scripting.
func prompts() -> [Int: CGRect]? {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
    var visible: [Int: CGRect] = [:]
    for window in windows {
        guard let owner = window[kCGWindowOwnerName as String] as? String, ["1Password", "1Password 7"].contains(owner),
              (window[kCGWindowLayer as String] as? Int ?? 0) >= 100,
              (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let number = window[kCGWindowNumber as String] as? Int,
              let raw = window[kCGWindowBounds as String] as? NSDictionary,
              let box = CGRect(dictionaryRepresentation: raw),
              (220...850).contains(box.width), (95...850).contains(box.height) else { continue }
        visible[number] = box
    }
    return visible
}

guard let initial = prompts() else { exit(1) }
if isCheck { exit(0) }

/// Another card means another task is also waiting, so a new prompt could be for either.
@MainActor func hasCompetitor() -> Bool {
    let me = NSRunningApplication.current
    guard let url = me.executableURL else { return true }
    return NSWorkspace.shared.runningApplications.contains {
        $0.processIdentifier != me.processIdentifier && $0.executableURL == url
    }
}

@MainActor func destination(_ dialog: CGRect) -> CGRect? {
    guard let first = NSScreen.screens.first else { return nil }
    let box = CGRect(x: dialog.minX, y: first.frame.maxY - dialog.maxY, width: dialog.width, height: dialog.height)
    guard let area = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: box.midX, y: box.midY)) })?.visibleFrame else { return nil }
    return card.fit(beside: box, in: area)
}

MainActor.assumeIsolated {
    var tracker = PromptTracker(initial: Set(initial.keys))
    var reported = Set<String>()
    report("ready")
    Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in
        if getppid() != parent { exit(0) }
        MainActor.assumeIsolated {
            guard let visible = prompts() else { return }
            let sight = tracker.look(at: visible, hasCompetitor: hasCompetitor)
            if sight == .unclear, reported.insert("unclear").inserted { report("unclear") }
            guard case .prompt(let box) = sight else {
                if panel.isVisible { panel.orderOut(nil) }
                return
            }
            if reported.insert("prompt").inserted { report("prompt") }
            guard let target = destination(box) else { return panel.orderOut(nil) }
            if target != panel.frame {
                panel.setFrame(target, display: true)
                panel.invalidateShadow()
            }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }
}
app.run()
