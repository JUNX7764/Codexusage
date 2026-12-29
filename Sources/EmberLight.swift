import AppKit

/// 只绘制额度区域右侧的光和品牌图。动画复用图层，不逐帧重算玻璃像素。
final class EmberLight: NSView {
    private let mark = CALayer()
    private let reflection = CAGradientLayer()
    private let bloom = CAGradientLayer()
    private var percent: Int?
    private var image: NSImage?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(percent: Int?) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(false)
        self.percent = percent
        image = percent.flatMap { EmberMark.image(remaining: $0) }
        mark.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        mark.contentsGravity = .resizeAspect
        bloom.type = .radial
        bloom.startPoint = CGPoint(x: 0.5, y: 0.5)
        bloom.endPoint = CGPoint(x: 1, y: 1)
        bloom.colors = [PanelVisuals.rgb(0xFFD28C, alpha: 0.55).cgColor, PanelVisuals.rgb(0xFFAE51, alpha: 0).cgColor]
        bloom.opacity = 0
        reflection.colors = [0.0, 0.44, 1.0, 0.44, 0.0].map { EmberPalette.gold.withAlphaComponent($0).cgColor }
        reflection.startPoint = CGPoint(x: 0, y: 0.5)
        reflection.endPoint = CGPoint(x: 1, y: 0.5)
        reflection.opacity = 0
        layer?.addSublayer(bloom)
        layer?.addSublayer(mark)
        layer?.addSublayer(reflection)
    }
    required init?(coder: NSCoder) { nil }

    private var side: CGFloat { min(127, bounds.width * 0.36) }
    private var center: CGPoint { CGPoint(x: bounds.width * 0.717, y: bounds.minY + 66) }
    private var base: CGPoint { CGPoint(x: center.x + 2, y: center.y + side * 0.445) }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.frame = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        bloom.frame = mark.frame.insetBy(dx: -side * 0.35, dy: -side * 0.18)
        reflection.frame = CGRect(x: base.x - side * 0.32, y: base.y - 1, width: side * 0.64, height: 2)
        CATransaction.commit()
    }

    func illuminate() {
        guard PanelMotion.enabled, !PanelMotion.contrast, !PanelMotion.opaque, let percent, percent > 0 else { return }
        // 标记、环境光和底部反光分开驱动。图形轻抬，光晕从核心向外散开。
        PanelMotion.animate(mark, "position.y", from: 9, to: 0, duration: PanelMotion.travel,
                            key: "rise", additive: true)
        PanelMotion.animate(mark, "transform.scale", from: 0.86, to: 1, duration: PanelMotion.travel, key: "focus")
        PanelMotion.animate(bloom, "transform.scale", from: 0.46, to: 1.26, duration: PanelMotion.glow, key: "expand")
        for (target, peak) in [(bloom, 0.95), (reflection, 1.0)] {
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [0, peak * sqrt(Double(percent) / 100), 0]
            pulse.keyTimes = [0, target === bloom ? 0.36 : 0.51, 1]
            pulse.duration = PanelMotion.glow
            pulse.calculationMode = .cubic
            target.add(pulse, forKey: "panel.light")
        }
        PanelMotion.animate(reflection, "transform.scale.x", from: 0.12, to: 1.65, duration: PanelMotion.glow, key: "shine")
    }

    func fadeOut(from previous: EmberLight) {
        guard PanelMotion.enabled, percent == nil, previous.percent != nil, let contents = previous.mark.contents else { return }
        // 失效时模型层已无图形，只让上一枚图形消退，不保留旧光晕或交互。
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = [contents, contents]
        animation.duration = PanelMotion.content
        mark.add(animation, forKey: "panel.retiringMark")
        PanelMotion.animate(mark, "opacity", from: 0.75, to: 0, duration: PanelMotion.content, key: "dim")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let percent, percent > 0, !PanelMotion.contrast, !bounds.isEmpty,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let power = pow(CGFloat(percent) / 100, 0.62)
        func ellipse(_ at: CGPoint, _ w: CGFloat, _ h: CGFloat, color: UInt32, opacity: CGFloat) {
            context.saveGState()
            context.translateBy(x: at.x, y: at.y)
            context.scaleBy(x: w, y: h)
            NSGradient(starting: PanelVisuals.rgb(color, alpha: opacity * power),
                       ending: PanelVisuals.rgb(color, alpha: 0))?
                .draw(fromCenter: .zero, radius: 0, toCenter: .zero, radius: 1, options: [])
            context.restoreGState()
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds)
        ellipse(CGPoint(x: center.x + side / 2, y: center.y + 10), side * 1.47, side * 0.68, color: 0xC37338, opacity: 0.44)
        ellipse(CGPoint(x: center.x, y: center.y + 12), side * 0.78, side * 0.57, color: 0xFFAD58, opacity: 0.48)
        for (rise, intensity) in [(0.46, 0.45), (0.19, 0.27)] {
            let start = CGPoint(x: center.x + 0.26 * side, y: center.y + 14)
            let ray = NSBezierPath()
            ray.move(to: start)
            ray.curve(to: CGPoint(x: bounds.maxX + 18, y: center.y - rise * side),
                      controlPoint1: CGPoint(x: start.x + 20, y: center.y),
                      controlPoint2: CGPoint(x: bounds.maxX - 23, y: center.y - rise * side * 0.95))
            ray.lineWidth = 0.75
            PanelVisuals.rgb(0xFFBD75, alpha: power * intensity).setStroke()
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -2), blur: 5, color: EmberPalette.gold.cgColor)
            ray.stroke()
            context.restoreGState()
        }
        ellipse(base, side * 0.49, 5.5, color: 0xFFAC4E, opacity: 0.9)
        ellipse(base, side * 0.32, 1.6, color: 0xFFD492, opacity: 1)
        ellipse(base, 10, 2.2, color: 0xFFF9E8, opacity: 1)
    }
}
