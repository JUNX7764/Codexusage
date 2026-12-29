import AppKit

/// 只绘制额度区域右侧的光和品牌图。动画复用图层，不逐帧重算玻璃像素。
final class EmberLight: NSView {
    private let mark = CALayer()
    private let contour = CAGradientLayer()
    private let reflection = CAGradientLayer()
    private let bloom = CAGradientLayer()
    private var sequence = 0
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
        // 直接复用玻璃图的透明通道，中心孔和六瓣之间的间隙始终透空。
        let silhouette = CALayer()
        silhouette.contents = mark.contents
        silhouette.contentsGravity = .resizeAspect
        contour.name = "ember.contour"
        contour.mask = silhouette
        contour.type = .radial
        contour.startPoint = CGPoint(x: 0.5, y: 0.46)
        contour.endPoint = CGPoint(x: 1, y: 0.96)
        contour.colors = [PanelVisuals.rgb(0xFF852D, alpha: 0).cgColor, PanelVisuals.rgb(0xFF922F).cgColor,
                          PanelVisuals.rgb(0xFFFCE2).cgColor, PanelVisuals.rgb(0xFFCA71, alpha: 0.72).cgColor,
                          PanelVisuals.rgb(0xFFB967, alpha: 0).cgColor]
        contour.opacity = 0
        bloom.type = .radial
        bloom.startPoint = CGPoint(x: 0.5, y: 0.5)
        bloom.endPoint = CGPoint(x: 1, y: 1)
        bloom.colors = [PanelVisuals.rgb(0xFFD28C, alpha: 0.55).cgColor, PanelVisuals.rgb(0xFFAE51, alpha: 0).cgColor]
        bloom.opacity = 0
        reflection.name = "ember.reflection"
        reflection.type = .radial
        reflection.colors = [PanelVisuals.rgb(0xFFFEEA).cgColor, EmberPalette.gold.cgColor,
                             PanelVisuals.rgb(0xFFAC4E, alpha: 0).cgColor]
        reflection.startPoint = CGPoint(x: 0.5, y: 0.5)
        reflection.endPoint = CGPoint(x: 1, y: 1)
        reflection.opacity = 0
        layer?.addSublayer(bloom)
        layer?.addSublayer(mark)
        layer?.addSublayer(contour)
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
        contour.frame = mark.frame
        contour.mask?.frame = contour.bounds
        bloom.frame = mark.frame.insetBy(dx: -side * 0.35, dy: -side * 0.18)
        reflection.frame = CGRect(x: base.x - side * 0.32, y: base.y - 4, width: side * 0.64, height: 8)
        CATransaction.commit()
    }

    /// 在旧卡离窗前取合成时钟。关闭、停止或自然结束后均无可接续的时刻。
    var activeStart: CFTimeInterval? {
        guard PanelMotion.allowsLight, window != nil, !visibleRect.isEmpty,
              let trace = contour.animation(forKey: "panel.trace") else { return nil }
        let start = contour.convertTime(trace.beginTime, to: nil)
        return (0..<trace.duration).contains(CACurrentMediaTime() - start) ? start : nil
    }

    func illuminate(startedAt: CFTimeInterval = CACurrentMediaTime()) {
        guard PanelMotion.allowsLight, let percent, percent > 0, mark.contents != nil,
              window != nil, !visibleRect.isEmpty, CACurrentMediaTime() - startedAt < PanelMotion.glow else { return }
        let power = sqrt(Double(percent) / 100)
        let duration = PanelMotion.glow
        // 透明终态的合成层可能被系统延后回收。只清理本轮，不碰再次打开后的新动画。
        sequence &+= 1
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, sequence] in
            guard let self, self.sequence == sequence else { return }
            for light in [self.bloom, self.contour, self.reflection] { PanelMotion.stop(in: light) }
        }
        // 先点亮内六边，再沿固定遮罩向外掠过。光心略高于图心，最后抵达下沿。
        // 不移动图标或余量分界，不重算玻璃像素。
        let rings: [[NSNumber]] = [
            [0, 0.06, 0.14, 0.20, 0.27], [0.12, 0.22, 0.29, 0.33, 0.42],
            [0.54, 0.66, 0.73, 0.78, 0.85], [0.77, 0.87, 0.93, 0.97, 1], [0.82, 0.91, 0.96, 0.99, 1]
        ]
        PanelMotion.frames(contour, "locations", rings, at: [0, 0.16, 0.48, 0.68, 1],
                           duration: duration, key: "trace", ease: false, startedAt: startedAt)
        PanelMotion.frames(contour, "opacity", [0, power, power, 0, 0], at: [0, 0.13, 0.53, 0.72, 1],
                           duration: duration, key: "light", startedAt: startedAt)
        PanelMotion.frames(bloom, "opacity", [0, 0.14 * power, 0.86 * power, 0], at: [0, 0.18, 0.52, 1],
                           duration: duration, key: "light", startedAt: startedAt)
        // 轮廓落到底部才接上反光，横向铺开后收回中心。
        let times: [NSNumber] = [0, 0.57, 0.75, 1]
        PanelMotion.frames(reflection, "opacity", [0, 0, power, 0], at: times,
                           duration: duration, key: "light", startedAt: startedAt)
        PanelMotion.frames(reflection, "transform.scale.x", [0.12, 0.12, 1.72, 0.38], at: times,
                           duration: duration, key: "shine", startedAt: startedAt)
        CATransaction.commit()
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
