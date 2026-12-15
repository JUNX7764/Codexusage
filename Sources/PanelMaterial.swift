import AppKit

private extension NSAppearance {
    var darkPanelMaterial: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

private func materialColor(_ rgb: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

/// 单个面板当前生效的材质。系统版本与降低透明度的回退由 PanelBackgroundStyle.effective 决定。
struct PanelMaterial: Equatable {
    let style: PanelBackgroundStyle
    let strong: Bool
    static let solid = PanelMaterial(style: .solid, strong: false)

    var liquid: Bool { style == .liquidGlass }
    var on: Bool { style != .solid }

    private static func tone(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { materialColor($0.darkPanelMaterial ? dark : light) }
    }

    private static let warm = tone(0x984214, 0xFFBF8F)
    private static let secondary = tone(0x515763, 0xCBD0D9)
    private static let primary = tone(0x22252B, 0xF5F6F9)
    var accent: NSColor { on ? Self.warm : PanelAccent.codex.color }

    /// 只调整正文、辅助文字和橙色强调色，保留警告、异常等其他语义色。
    func foreground(_ original: NSColor) -> NSColor {
        guard on else { return original }
        if original == .secondaryLabelColor { return strong ? .labelColor : Self.secondary }
        if original == .labelColor { return strong ? .labelColor : Self.primary }
        if original == PanelAccent.codex.color { return Self.warm }
        return original
    }

    @MainActor
    func action(_ button: PanelActionButton, over: Bool) {
        guard on, button.style == .subtleAccent, let layer = button.layer else { return }
        let dark = button.effectiveAppearance.darkPanelMaterial
        let refresh = button.identifier?.rawValue == "CodexRole.footer.refresh"
        let tint: UInt32 = dark ? (over ? 0x66452F : 0x48342B) : (over ? 0xFFCFAC : 0xFFEBDC)
        layer.backgroundColor = materialColor(tint, alpha: refresh ? 0.96 : 0.84).cgColor
        layer.borderColor = (dark ? materialColor(0xFFC392, alpha: 0.22) : materialColor(0xB5571D, alpha: 0.17)).cgColor
        layer.borderWidth = 0.5
        layer.cornerRadius = liquid ? (refresh ? 14 : 12) : (refresh ? 9 : 7)
        layer.cornerCurve = .continuous
        if !refresh, button.contentTintColor != accent { button.contentTintColor = accent }
    }
}

/// 在面板两端增加中性色浓度，让没有卡片承托的页头和页脚不受桌面颜色干扰。
final class MaterialVeil: NSView {
    private(set) var material = PanelMaterial.solid
    private let tint = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        setAccessibilityElement(false)
        wantsLayer = true
        tint.startPoint = CGPoint(x: 0.5, y: 1)
        tint.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(tint)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(_ material: PanelMaterial) {
        guard self.material != material else { return }
        self.material = material
        isHidden = !material.on
        updateColors()
        updateGeometry()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    private func updateColors() {
        guard material.on else { return }
        let dark = effectiveAppearance.darkPanelMaterial
        let neutral: UInt32 = dark ? (material.liquid ? 0x11141C : 0x11151A) : (material.liquid ? 0xC8D1DC : 0xE9EBEE)
        let middle: CGFloat = material.liquid ? (dark ? 0.42 : 0.36) : (dark ? 0.57 : 0.60)
        let edge: CGFloat = material.liquid ? (dark ? 0.61 : 0.60) : 0.82
        let inner = materialColor(neutral, alpha: material.strong ? 0.92 : middle).cgColor
        let outer = materialColor(dark ? 0x151920 : 0xF3F6FA, alpha: material.strong ? 0.96 : edge).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.colors = [outer, outer, inner, inner, outer, outer]
        CATransaction.commit()
    }

    private func updateGeometry() {
        guard material.on, tint.frame != bounds else { return }
        // 按点数保留页头与页脚的渐变宽度，避免卡片展开时整片遮罩跟着拉伸。
        let h = max(320, bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.frame = bounds
        tint.locations = [0, 37 / h, 113 / h, 1 - 108 / h, 1 - 25 / h, 1].map { NSNumber(value: Double($0)) }
        CATransaction.commit()
    }
}

/// 只用于玻璃样式的卡片底层。内容、焦点和鼠标命中仍由原卡片负责。
final class MaterialFace: NSView {
    let material: PanelMaterial
    private static let radius: CGFloat = 12
    private let body = CAGradientLayer()
    private let rim: (gradient: CAGradientLayer, outline: CAShapeLayer)?

    init(material: PanelMaterial) {
        self.material = material
        rim = material.liquid && !material.strong ? (CAGradientLayer(), CAShapeLayer()) : nil
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)

        if #available(macOS 26.0, *), material.liquid {
            let glass = NSGlassEffectView(frame: bounds)
            glass.cornerRadius = Self.radius
            glass.style = .regular
            glass.contentView = NSView(frame: bounds)
            glass.autoresizingMask = [.width, .height]
            glass.setAccessibilityElement(false)
            addSubview(glass)
        }
        body.cornerCurve = .continuous
        body.cornerRadius = Self.radius
        body.startPoint = CGPoint(x: 0.28, y: 1)
        body.endPoint = CGPoint(x: 0.64, y: 0)
        layer?.addSublayer(body)
        if let rim {
            rim.gradient.startPoint = CGPoint(x: 0.36, y: 1)
            rim.gradient.endPoint = CGPoint(x: 0.64, y: 0)
            rim.gradient.locations = [0, 0.32, 0.72, 1]
            rim.outline.fillColor = nil
            rim.outline.strokeColor = NSColor.white.cgColor
            rim.outline.lineWidth = 0.85
            rim.gradient.mask = rim.outline
            layer?.addSublayer(rim.gradient)
        }
        layer?.shadowOffset = CGSize(width: 0, height: material.liquid ? -1.5 : -0.5)
        layer?.shadowRadius = material.liquid ? 3.5 : 1
        updateColors()
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let dark = effectiveAppearance.darkPanelMaterial
        let colors: [NSColor]
        if material.strong {
            let fill = materialColor(dark ? 0x1D1F23 : 0xFFFFFF)
            colors = [fill, fill]
        } else if material.liquid {
            colors = dark ? [materialColor(0x252B38, alpha: 0.65), materialColor(0x101522, alpha: 0.73)]
                          : [materialColor(0xFFFFFF, alpha: 0.47), materialColor(0xF7FAFF, alpha: 0.40)]
        } else {
            colors = dark ? [materialColor(0x33363B, alpha: 0.80), materialColor(0x303438, alpha: 0.81)]
                          : [materialColor(0xFFFFFF, alpha: 0.80), materialColor(0xFEFEFE, alpha: 0.79)]
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body.colors = colors.map(\.cgColor)
        if let rim {
            let shine: [CGFloat] = dark ? [0.35, 0.10, 0.04, 0.16] : [0.99, 0.63, 0.22, 0.73]
            rim.gradient.colors = shine.map { NSColor.white.withAlphaComponent($0).cgColor }
        }
        layer?.shadowOpacity = material.liquid ? (dark ? 0.16 : 0.105) : (dark ? 0.12 : 0.055)
        layer?.shadowColor = (dark ? NSColor.black : materialColor(0x162C48)).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        guard !bounds.isEmpty, body.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body.frame = bounds
        if let rim {
            let inset = rim.outline.lineWidth / 2
            let radius = Self.radius - inset
            rim.gradient.frame = bounds
            rim.outline.frame = bounds
            rim.outline.path = CGPath(roundedRect: bounds.insetBy(dx: inset, dy: inset),
                                      cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Self.radius, cornerHeight: Self.radius, transform: nil)
        CATransaction.commit()
    }
}
