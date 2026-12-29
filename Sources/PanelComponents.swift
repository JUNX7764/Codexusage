import AppKit

enum PanelAccent: Equatable {
    case codex, external, response, cache

    private static let externalLight = PanelVisuals.rgb(0x2B6F9E)
    private static let externalDark = PanelVisuals.rgb(0x86BDE8)
    // 模型响应（柔青）/ 缓存命中（柔金）：取自既有柔彩色板家族，深浅色双态
    // dynamic provider 与 .external 同款实现模式；纯色不渐变
    private static let responseLight = PanelVisuals.rgb(0x2F7D6D)
    private static let responseDark = PanelVisuals.rgb(0x8FD0C4)
    private static let cacheLight = PanelVisuals.rgb(0x997B2F)
    private static let cacheDark = PanelVisuals.rgb(0xE0C284)

    private static let externalColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? externalDark : externalLight
    }
    private static let responseColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? responseDark : responseLight
    }
    private static let cacheColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? cacheDark : cacheLight
    }

    var color: NSColor {
        switch self {
        case .codex: return RemainingColorTier.orange.color()
        case .external: return Self.externalColor
        case .response: return Self.responseColor
        case .cache: return Self.cacheColor
        }
    }

    var symbol: String {
        switch self {
        case .codex: return "square.stack.3d.up.fill"
        case .external: return "square.stack.3d.up"
        case .response: return PanelVisuals.responseSymbol
        case .cache: return PanelVisuals.cacheSymbol
        }
    }
}

@MainActor
enum PanelUI {
    // 仅在同步构建视图时提供当前面板的材质。绘制和回调保存自己的副本，
    // 避免预览、其他面板或菜单栏跟随一次样式切换改变配色。
    @TaskLocal static var material = PanelMaterial.solid
    @TaskLocal static var design = PanelDesign.classic
    static var ember: Bool { design == .ember }
    static let separatorHeight: CGFloat = 1

    static func stack(orientation: NSUserInterfaceLayoutOrientation = .vertical,
                      alignment: NSLayoutConstraint.Attribute = .width,
                      spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = orientation
        stack.alignment = alignment
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    static func addFullWidth(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        // NSStackView.alignment = .width 内部约束仅 defaultHigh(750)，
        // 对高 hugging 按钮/行视图仍须显式 required 宽度约束保证撑满。
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    static func pin(_ view: NSView, to container: NSView) {
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    static func foreground(_ color: NSColor) -> NSColor {
        if ember && color == .secondaryLabelColor {
            return material.increasedContrast ? .labelColor : EmberPalette.secondary
        }
        return material.foreground(color)
    }

    static func label(_ text: String, size: CGFloat = 12,
                      weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor,
                      wrapping: Bool = true,
                      monospacedDigits: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = monospacedDigits
            ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = foreground(color)
        label.maximumNumberOfLines = wrapping ? 0 : 1
        label.cell?.lineBreakMode = wrapping ? .byWordWrapping : .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    static func symbol(_ name: String, size: CGFloat = 16,
                       color: NSColor = .secondaryLabelColor) -> NSImageView {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        let view = NSImageView(image: image ?? NSImage())
        view.contentTintColor = foreground(color)
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setAccessibilityElement(false)
        return view
    }

    static func spacer() -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    static func separator() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.heightAnchor.constraint(equalToConstant: separatorHeight).isActive = true
        return line
    }

    static func scanIndicator(_ section: UsagePanelModel.TokenSection) -> NSImageView? {
        guard !section.scanNotices.isEmpty else { return nil }
        let detail = section.scanNotices.map(\.text).joined(separator: "\n")
        let icon = symbol("exclamationmark.circle", size: 11)
        icon.identifier = .init("usage.scanIndicator")
        icon.alphaValue = material.increasedContrast ? 1 : 0.68
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        icon.toolTip = detail
        icon.setAccessibilityElement(true)
        icon.setAccessibilityLabel("本机用量可能不完整")
        icon.setAccessibilityHelp(detail)
        return icon
    }

    static func notices(_ notices: [UsagePanelModel.Notice]) -> [NSView] {
        notices.map { notice in
            let color: NSColor
            switch notice.level {
            case .info, .stale, .error: color = .secondaryLabelColor
            case .warning: color = PanelAccent.codex.color
            }
            return label(notice.text, size: 11, color: color)
        }
    }
}

enum PanelBackgroundStyle: String, CaseIterable {
    case solid, liquidGlass, classicMaterial
    static let defaultsKey = "panelBackgroundStyle"
    var menuTitle: String {
        switch self { case .solid: return "纯色"; case .liquidGlass: return "液态玻璃"; case .classicMaterial: return "经典毛玻璃" }
    }
    static func parse(_ raw: String?) -> Self { Self(rawValue: raw ?? "") ?? .solid }
    func effective(liquidSupported: Bool, reduceTransparency: Bool) -> Self {
        if reduceTransparency { return .solid }
        return self == .liquidGlass && !liquidSupported ? .classicMaterial : self
    }
}

final class PanelSolidBackgroundView: NSView {
    var ember = false { didSet { if ember != oldValue { needsDisplay = true } } }
    var opacity: CGFloat = 1 { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (ember ? EmberPalette.paper : PanelSurface.canvas).withAlphaComponent(opacity).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class PanelActionButton: NSButton {
    static let refreshID = NSUserInterfaceItemIdentifier("CodexRole.footer.refresh")
    let material = PanelUI.material
    enum Style {
        case plain, prominent, subtleAccent, darkHeader
        /// 版本胶囊专用：常驻 6% 灰底、hover 16%（与 .plain 的 0/11% 区分，暗示可点击）。
        case pillNeutral, emberDetails
    }

    var menuItem: NSMenuItem?
    var style: Style = .plain { didSet { needsDisplay = true } }
    private var hovered = false { didSet { needsDisplay = true } }
    private var hoverTrackingArea: NSTrackingArea?
    /// 指向光标开关（版本胶囊用）：cursor rect 只能在 resetCursorRects() 里注册。
    var pointingHandCursor = false
    var capturesContentClicks = false
    override var acceptsFirstResponder: Bool { style == .emberDetails ? isEnabled : super.acceptsFirstResponder }
    override func keyDown(with event: NSEvent) {
        if style == .emberDetails, isEnabled, [36, 49].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if !event.isARepeat { performClick(nil) }
        } else { super.keyDown(with: event) }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return capturesContentClicks && hit != nil ? self : hit
    }
    /// 外观切换后重生成 attributed title 的钩子（footer 刷新 pill 的附件图标预着色用）。
    var appearanceChangeHandler: (() -> Void)?
    override var wantsUpdateLayer: Bool { true }
    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                hovered = false
                PanelMotion.stop(in: layer)
            }
            alphaValue = isEnabled ? 1.0 : 0.6
            needsDisplay = true
        }
    }

    override func updateLayer() {
        let activeHover = (hovered || isHighlighted) && isEnabled
        let previous = layer?.backgroundColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .prominent:
                let color = PanelAccent.codex.color
                layer?.backgroundColor = color.withAlphaComponent(isEnabled ? (activeHover ? 0.78 : 1) : 0.45).cgColor
            case .darkHeader:
                layer?.backgroundColor = NSColor.white.withAlphaComponent(activeHover ? 0.16 : 0).cgColor
            case .plain:
                layer?.backgroundColor = (activeHover
                    ? NSColor.labelColor.withAlphaComponent(0.11)
                    : NSColor.clear).cgColor
            case .subtleAccent where material.usesGlass:
                material.styleAccentButton(self, highlighted: activeHover)
            case .subtleAccent:
                layer?.backgroundColor = PanelAccent.codex.color.withAlphaComponent(isEnabled ? (activeHover ? 0.32 : 0.18) : 0.10).cgColor
            case .emberDetails:
                layer?.backgroundColor = EmberPalette.ink.withAlphaComponent(activeHover ? 0.18 : 0.075).cgColor
                layer?.borderWidth = material.increasedContrast ? 1 : 0
                layer?.borderColor = EmberPalette.ink.cgColor
            case .pillNeutral:
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isEnabled ? (activeHover ? 0.16 : 0.06) : 0.03).cgColor
            }
        }
        if window != nil { PanelMotion.background(layer, from: previous) }
    }
    override func mouseDown(with event: NSEvent) {
        if isEnabled { PanelMotion.press(self) }
        super.mouseDown(with: event)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        appearanceChangeHandler?()
    }
    override func resetCursorRects() {
        if pointingHandCursor { addCursorRect(bounds, cursor: .pointingHand) }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }
    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        hovered = true
    }
    override func mouseExited(with event: NSEvent) { hovered = false }

    func setHoveredForPreview(_ value: Bool) {
        hovered = isEnabled ? value : false
        updateLayer()
    }
}

enum PanelSurface {
    // 纯色及系统降低透明度时使用的底色。
    static let canvas = NSColor(name: nil) { appearance in
        NSColor(white: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.115 : 0.952, alpha: 1)
    }
    static let fill = NSColor(name: nil) { appearance in
        NSColor(white: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.167 : 1, alpha: 1)
    }
}

final class PanelComparisonStack: NSStackView {
    private struct Entry {
        let caption: NSTextField
        let chip: PanelDeltaChip
        let row: NSStackView
    }
    private var entries: [Entry] = []
    private var stackHeight: NSLayoutConstraint!
    private var isTwoRows = false

    /// 正负号表示增减，不将用量变化解释为好坏。
    init(pairs: [(caption: String, text: String, description: String)]) {
        super.init(frame: .zero)
        orientation = .horizontal; alignment = .centerY; spacing = 4
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true; layer?.cornerRadius = 6
        stackHeight = heightAnchor.constraint(equalToConstant: 32)
        stackHeight.isActive = true
        spacing = 9
        for pair in pairs {
            let caption = PanelUI.label(pair.caption, size: 11, color: .secondaryLabelColor, wrapping: false)
            caption.alignment = .center
            caption.setContentHuggingPriority(.init(1), for: .horizontal)
            caption.toolTip = pair.description
            caption.setAccessibilityHelp(pair.description)
            // 数值语义仍可被 VoiceOver 读取：说明文字携带完整值，胶囊本身是装饰元素。
            caption.setAccessibilityValue(pair.text)
            let chip = PanelDeltaChip(text: pair.text)
            chip.valueLabel.toolTip = pair.description
            let row = NSStackView(views: [caption, chip])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 4
            row.translatesAutoresizingMaskIntoConstraints = false
            addArrangedSubview(row)
            entries.append(Entry(caption: caption, chip: chip, row: row))
        }
        // 左右两半等宽，保持与旧版两列一致的对齐。
        if entries.count == 2 {
            entries[0].row.widthAnchor.constraint(equalTo: entries[1].row.widthAnchor).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); needsDisplay = true
    }
    override func layout() {
        super.layout()
        guard bounds.width > 0, entries.count == 2 else { return }
        let available = bounds.width - spacing
        let halfWidth = max(0, available / 2)
        // 用固有文本宽度而不是当前被压缩后的 frame 决策，避免来回抖动；极端长值（如「由 0 增至 …」）转两行且不截断数字。
        let next = entries.contains {
            PanelDeltaChip.requiresTwoRows(halfWidth: halfWidth,
                captionWidth: $0.caption.intrinsicContentSize.width,
                chipWidth: $0.chip.intrinsicContentSize.width)
        }
        guard next != isTwoRows else { return }
        isTwoRows = next
        for entry in entries {
            entry.row.orientation = next ? .vertical : .horizontal
            entry.row.alignment = next ? .centerX : .centerY
            entry.row.spacing = next ? 1 : 4
        }
        stackHeight.constant = next ? 46 : 32
    }
}

class PanelCardView: NSView {
    let contentStack = PanelUI.stack(spacing: 4)
    let material = PanelUI.material

    private(set) var sectionRule: NSBox?

    init(padding: CGFloat = 12, continuous: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        if continuous {
            let rule = PanelUI.separator()
            sectionRule = rule
            addSubview(rule)
            addSubview(contentStack)
            let side = EmberPalette.inset - 16
            NSLayoutConstraint.activate([
                rule.topAnchor.constraint(equalTo: topAnchor),
                rule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: side),
                rule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -side),
                contentStack.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: padding),
                contentStack.leadingAnchor.constraint(equalTo: rule.leadingAnchor),
                contentStack.trailingAnchor.constraint(equalTo: rule.trailingAnchor),
                contentStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding)
            ])
            return
        }
        layer?.cornerRadius = PanelVisuals.cardCornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        if material.usesGlass {
            let surface = MaterialFace(material: material)
            surface.translatesAutoresizingMaskIntoConstraints = false
            addSubview(surface)
            PanelUI.pin(surface, to: self)
        }
        addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: topAnchor, constant: padding),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            contentStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard sectionRule == nil else { return }
            layer?.backgroundColor = material.usesGlass ? NSColor.clear.cgColor : PanelSurface.fill.cgColor
            let contrast = PanelMotion.contrast
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(contrast ? 0.34 : 0.085).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 面板预览／事件回归共用的子视图枚举（含自身）
@MainActor
func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
