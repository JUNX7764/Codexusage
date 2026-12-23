import AppKit

private extension NSAppearance {
    var darkPanelMaterial: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

/// 单个面板当前生效的材质。系统版本与降低透明度的回退由 PanelBackgroundStyle.effective 决定。
struct PanelMaterial: Equatable {
    let style: PanelBackgroundStyle
    let increasedContrast: Bool
    static let solid = PanelMaterial(style: .solid, increasedContrast: false)

    var isLiquid: Bool { style == .liquidGlass }
    var usesGlass: Bool { style != .solid }

    private static func tone(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { PanelVisuals.rgb($0.darkPanelMaterial ? dark : light) }
    }

    private static let warm = tone(0x984214, 0xFFBF8F)
    private static let secondary = tone(0x515763, 0xCBD0D9)
    private static let primary = tone(0x22252B, 0xF5F6F9)
    var accent: NSColor { usesGlass ? Self.warm : PanelAccent.codex.color }

    /// 只调整正文、辅助文字和橙色强调色，保留警告、异常等其他语义色。
    func foreground(_ original: NSColor) -> NSColor {
        guard usesGlass else { return original }
        if original == .secondaryLabelColor { return increasedContrast ? .labelColor : Self.secondary }
        if original == .labelColor { return increasedContrast ? .labelColor : Self.primary }
        if original == PanelAccent.codex.color { return Self.warm }
        return original
    }

    @MainActor
    func styleAccentButton(_ button: PanelActionButton, highlighted: Bool) {
        guard let layer = button.layer else { return }
        let dark = button.effectiveAppearance.darkPanelMaterial
        let refresh = button.identifier == PanelActionButton.refreshID
        let tint: UInt32 = dark ? (highlighted ? 0x66452F : 0x48342B) : (highlighted ? 0xFFCFAC : 0xFFEBDC)
        layer.backgroundColor = PanelVisuals.rgb(tint, alpha: refresh ? 0.96 : 0.84).cgColor
        layer.borderColor = (dark ? PanelVisuals.rgb(0xFFC392, alpha: 0.22) : PanelVisuals.rgb(0xB5571D, alpha: 0.17)).cgColor
        layer.borderWidth = 0.5
        layer.cornerRadius = isLiquid ? (refresh ? 14 : 12) : (refresh ? 9 : 7)
        layer.cornerCurve = .continuous
        if !refresh, button.contentTintColor != accent { button.contentTintColor = accent }
    }
}

/// 在面板两端增加中性色浓度，让没有卡片承托的页头和页脚不受桌面颜色干扰。
final class MaterialVeil: NSView {
    private(set) var material = PanelMaterial.solid
    var ember = false {
        didSet {
            if ember != oldValue {
                updateEmberGlass()
                updateColors()
            }
        }
    }
    private var continuousGlass: NSView?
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

    func apply(_ material: PanelMaterial) -> Bool {
        guard self.material != material else { return false }
        self.material = material
        isHidden = !material.usesGlass
        updateEmberGlass()
        updateColors()
        updateGeometry()
        return true
    }

    // 暖光明细没有单张卡片的 MaterialFace，液态玻璃在整个面板下只安装一次。
    private func updateEmberGlass() {
        guard #available(macOS 26.0, *), ember, material.isLiquid, let parent = superview else {
            continuousGlass?.removeFromSuperview()
            continuousGlass = nil
            return
        }
        guard continuousGlass == nil else { return }
        let glass = NSGlassEffectView(frame: frame)
        glass.cornerRadius = 16
        glass.style = .regular
        glass.contentView = NSView(frame: bounds)
        glass.autoresizingMask = [.width, .height]
        glass.setAccessibilityElement(false)
        parent.addSubview(glass, positioned: .below, relativeTo: self)
        continuousGlass = glass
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
        guard material.usesGlass else { return }
        let dark = effectiveAppearance.darkPanelMaterial
        let palette: (neutral: UInt32, middle: CGFloat, edge: CGFloat)
        if material.isLiquid {
            palette = dark ? (0x11141C, 0.42, 0.61) : (0xC8D1DC, 0.36, 0.60)
        } else {
            palette = dark ? (0x11151A, 0.57, 0.82) : (0xE9EBEE, 0.60, 0.82)
        }
        let inner = PanelVisuals.rgb(palette.neutral, alpha: material.increasedContrast ? 0.92 : palette.middle).cgColor
        let outer = PanelVisuals.rgb(dark ? 0x151920 : 0xF3F6FA, alpha: material.increasedContrast ? 0.96 : palette.edge).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if ember {
            // 连续分区没有独立卡片衬底。共享同一层雾面，透明背景下保持数字对比度。
            let alpha: CGFloat = material.increasedContrast ? 0.97 : (material.isLiquid ? 0.67 : 0.82)
            let paper = PanelVisuals.rgb(dark ? 0x201F23 : 0xFEFDFC, alpha: alpha).cgColor
            tint.colors = Array(repeating: paper, count: 6)
        } else {
            tint.colors = [outer, outer, inner, inner, outer, outer]
        }
        CATransaction.commit()
    }

    private func updateGeometry() {
        guard material.usesGlass, tint.frame != bounds else { return }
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
    private let body = CAGradientLayer()
    private let rim: (gradient: CAGradientLayer, outline: CAShapeLayer)?

    init(material: PanelMaterial) {
        self.material = material
        rim = material.isLiquid && !material.increasedContrast ? (CAGradientLayer(), CAShapeLayer()) : nil
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)

        if #available(macOS 26.0, *), material.isLiquid {
            let glass = NSGlassEffectView(frame: bounds)
            glass.cornerRadius = PanelVisuals.cardCornerRadius
            glass.style = .regular
            glass.contentView = NSView(frame: bounds)
            glass.autoresizingMask = [.width, .height]
            glass.setAccessibilityElement(false)
            addSubview(glass)
        }
        body.cornerCurve = .continuous
        body.cornerRadius = PanelVisuals.cardCornerRadius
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
        layer?.shadowOffset = CGSize(width: 0, height: material.isLiquid ? -1.5 : -0.5)
        layer?.shadowRadius = material.isLiquid ? 3.5 : 1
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
        if material.increasedContrast {
            let fill = PanelVisuals.rgb(dark ? 0x1D1F23 : 0xFFFFFF)
            colors = [fill, fill]
        } else if material.isLiquid {
            colors = dark ? [PanelVisuals.rgb(0x252B38, alpha: 0.65), PanelVisuals.rgb(0x101522, alpha: 0.73)]
                          : [PanelVisuals.rgb(0xFFFFFF, alpha: 0.47), PanelVisuals.rgb(0xF7FAFF, alpha: 0.40)]
        } else {
            colors = dark ? [PanelVisuals.rgb(0x33363B, alpha: 0.80), PanelVisuals.rgb(0x303438, alpha: 0.81)]
                          : [PanelVisuals.rgb(0xFFFFFF, alpha: 0.80), PanelVisuals.rgb(0xFEFEFE, alpha: 0.79)]
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body.colors = colors.map(\.cgColor)
        if let rim {
            let shine: [CGFloat] = dark ? [0.35, 0.10, 0.04, 0.16] : [0.99, 0.63, 0.22, 0.73]
            rim.gradient.colors = shine.map { NSColor.white.withAlphaComponent($0).cgColor }
        }
        layer?.shadowOpacity = material.isLiquid ? (dark ? 0.16 : 0.105) : (dark ? 0.12 : 0.055)
        layer?.shadowColor = (dark ? NSColor.black : PanelVisuals.rgb(0x162C48)).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        guard !bounds.isEmpty, body.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body.frame = bounds
        let radius = PanelVisuals.cardCornerRadius
        if let rim {
            let inset = rim.outline.lineWidth / 2
            let innerRadius = radius - inset
            rim.gradient.frame = bounds
            rim.outline.frame = bounds
            rim.outline.path = CGPath(roundedRect: bounds.insetBy(dx: inset, dy: inset),
                                      cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)
        }
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
    }
}
