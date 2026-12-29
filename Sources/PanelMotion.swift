import AppKit

/// 控件可在通用按压反馈之后绘制自己的装饰。
@MainActor
protocol PanelPressDecorating: AnyObject {
    func animatePressDecoration()
}

/// 动画只改变显示层，命中、焦点和辅助功能始终读取本次布局的最终值。
@MainActor
enum PanelMotion {
    // 只调整可见过渡。业务时钟、悬停驻留和刷新提示的触发点不经过这里。
    static let speed = 0.75
    static let quick = 0.125 / speed
    static let content = 0.185 / speed
    static let travel = 0.245 / speed
    static let glow = 0.48 / speed
    static let step = 0.032 / speed

    // 仅供隔离回归收紧显示策略，不修改系统设置，也不允许覆盖用户已开启的辅助功能。
    @TaskLocal static var simplified = false
    static var enabled: Bool { !simplified && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var contrast: Bool { simplified || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    static var opaque: Bool { simplified || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    static var allowsLight: Bool { enabled && !contrast && !opaque }

    /// 每个转折点是一次到位或回弹。固定键替换在途动画，不改变模型层和响应时机。
    static func frames(_ layer: CALayer, _ path: String, _ values: [Any], at times: [NSNumber],
                       duration: Double, key: String, delay: Double = 0, ease: Bool = true,
                       startedAt: CFTimeInterval? = nil) {
        let name = "panel." + key
        guard enabled else { layer.removeAnimation(forKey: name); return }
        let animation = CAKeyframeAnimation(keyPath: path)
        animation.values = values
        animation.keyTimes = times
        animation.duration = duration
        if ease {
            animation.timingFunctions = times.dropFirst().map { _ in .init(name: .easeInEaseOut) }
        }
        if startedAt != nil || delay > 0 {
            animation.beginTime = layer.convertTime(startedAt ?? CACurrentMediaTime(), from: nil) + delay
            if delay > 0 { animation.fillMode = .backwards }
        }
        layer.add(animation, forKey: name)
    }

    /// 仅移动底色或光影。长距离有上限，刚开始就反向时按实际剩余路程缩小回弹。
    static func settle(_ layer: CALayer, _ path: String, from start: CGFloat, to end: CGFloat,
                       limit: CGFloat, key: String) {
        let overshoot = max(-limit, min(limit, (end - start) * 0.076))
        frames(layer, path, [start, end + overshoot, end - overshoot * 0.27, end],
               at: [0, 0.54, 0.8, 1], duration: travel, key: key)
    }

    /// 同一次事务的第二次操作可能早于首个呈现帧。此时首帧值仍是用户看到的位置。
    static func shown(_ layer: CALayer, key: String, value: (CALayer) -> CGFloat) -> CGFloat {
        if let animation = layer.animation(forKey: "panel." + key) as? CAKeyframeAnimation,
           animation.beginTime == 0, let start = animation.values?.first as? NSNumber {
            return CGFloat(start.doubleValue)
        }
        return value(layer.presentation() ?? layer)
    }

    static func animate(_ layer: CALayer, _ path: String, from: Any, to: Any, duration: Double,
                        key: String, additive: Bool = false, delay: Double = 0) {
        let name = "panel." + key
        guard enabled else { layer.removeAnimation(forKey: name); return }
        // 同一控件的瞬时反馈与悬停共用底色，反向操作从当前呈现值接续。
        if path == "backgroundColor" {
            for prior in layer.animationKeys() ?? [] where prior.hasPrefix("panel.") && prior != name {
                if (layer.animation(forKey: prior) as? CAPropertyAnimation)?.keyPath == path {
                    layer.removeAnimation(forKey: prior)
                }
            }
        }
        let animation = CABasicAnimation(keyPath: path)
        animation.fromValue = from
        animation.toValue = to
        animation.isAdditive = additive
        animation.duration = duration
        if delay > 0 {
            animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
            animation.fillMode = .backwards
        }
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.55, 0.27, 1)
        layer.add(animation, forKey: name)
    }

    static func reveal(_ view: NSView, duration: Double = content, from: Float = 0.32, delay: Double = 0) {
        guard enabled, !contrast, view.window != nil else { return }
        view.wantsLayer = true
        guard let layer = view.layer, layer.animation(forKey: "panel.press") == nil else { return }
        let running = layer.animation(forKey: "panel.reveal") != nil
        let start = running ? layer.presentation()?.opacity ?? from : from
        animate(layer, "opacity", from: start, to: layer.opacity, duration: duration,
                key: "reveal", delay: running ? 0 : delay)
    }

    /// 同一屏只分几拍。首帧已有可读内容，所有控件立即接收操作。
    static func cascade(_ views: [NSView], ember: Bool) {
        guard enabled else { return }
        var index = 0
        for view in views where !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty {
            reveal(view, duration: travel, from: ember ? 0.20 : 0.34, delay: Double(min(index, 4)) * step)
            index += 1
        }
    }

    static func enter(_ view: NSView, down: CGFloat = 5, delay: Double = 0) {
        reveal(view, duration: content, delay: delay)
        // 只有独立读数或说明可位移。标题、列表、图表和可交互的整行原地显现。
        guard enabled, !contrast, let label = view as? NSTextField, !label.isSelectable, view.window != nil,
              !view.visibleRect.isEmpty, let layer = view.layer else { return }
        let offset = view.superview?.isFlipped == true ? down : -down
        animate(layer, "position.y", from: offset, to: 0, duration: content,
                key: "move", additive: true, delay: delay)
    }

    /// 换图前读取旧箭头离自身静止方向还有多少弧度。±π 表示同一朝向。
    static func disclosureOffset(_ icon: NSView?) -> CGFloat {
        guard let layer = icon?.layer,
              let rotation = layer.animation(forKey: "panel.disclosure") as? CAKeyframeAnimation,
              let first = rotation.values?.first as? NSValue else { return 0 }
        // 同一次事务内连续反向时，新图层可能还没有呈现帧。
        let shown = rotation.beginTime == 0 ? nil : layer.presentation()
        let transform = shown?.transform ?? first.caTransform3DValue
        return abs(atan2(transform.m12, transform.m11))
    }

    /// AppKit 管理视图的 anchorPoint，不可直接旋转以左下角为锚的图层。
    static func rotate(_ icon: NSView, expanding: Bool, reversing offset: CGFloat, halfTurn: Bool = false) {
        guard enabled, icon.window != nil else { return }
        icon.wantsLayer = true
        guard let layer = icon.layer else { return }
        let x = (0.5 - layer.anchorPoint.x) * layer.bounds.width
        let y = (0.5 - layer.anchorPoint.y) * layer.bounds.height
        // 卡片展开换成向下字形，首帧正转回右方，收起则反向。页脚的上下字形相差半圈。
        let turn: CGFloat = halfTurn ? .pi : .pi / 2
        let remaining = turn - offset
        guard remaining > 0 else { return }
        let angle = expanding ? remaining : -remaining
        let rotation = CAKeyframeAnimation(keyPath: "transform")
        rotation.values = (0...8).map { index in
            var value = CATransform3DMakeTranslation(x, y, 0)
            value = CATransform3DRotate(value, angle * (1 - CGFloat(index) / 8), 0, 0, 1)
            return NSValue(caTransform3D: CATransform3DTranslate(value, -x, -y, 0))
        }
        rotation.duration = (halfTurn ? travel : content) * remaining / turn
        rotation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(rotation, forKey: "panel.disclosure")
    }

    static func highlight(_ view: NSView, color: NSColor, key: String, duration: Double = travel) {
        guard enabled, !contrast, view.window != nil else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        view.displayIfNeeded()
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            animate(layer, "backgroundColor", from: color.cgColor,
                    to: layer.backgroundColor ?? NSColor.clear.cgColor, duration: duration, key: key)
        }
    }

    static func background(_ layer: CALayer?, from color: CGColor?) {
        guard enabled, let layer, let color, let end = layer.backgroundColor, color != end else { return }
        animate(layer, "backgroundColor", from: layer.presentation()?.backgroundColor ?? color,
                to: end, duration: quick, key: "hover")
    }

    static func press(_ view: NSView) {
        guard enabled, !contrast, view.window != nil, (view as? NSControl)?.isEnabled != false else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        // 先取样再接管淡入。按下后短暂压暗，再恢复到按钮自身的透明度，不累乘连按。
        let reveal = layer.animation(forKey: "panel.reveal") as? CABasicAnimation
        let press = layer.animation(forKey: "panel.press") as? CAKeyframeAnimation
        let start = layer.presentation()?.opacity ?? (press?.values?.first as? Float)
            ?? (reveal?.fromValue as? Float) ?? layer.opacity
        layer.removeAnimation(forKey: "panel.reveal")
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        pulse.values = [start, min(start, 0.54 * layer.opacity), layer.opacity]
        pulse.keyTimes = [0, 0.26, 1]
        pulse.timingFunctions = [.init(name: .easeOut), .init(name: .easeInEaseOut)]
        pulse.duration = quick
        layer.add(pulse, forKey: "panel.press")
        (view as? PanelPressDecorating)?.animatePressDecoration()
    }

    static func stop(in layer: CALayer?) {
        guard let layer else { return }
        for name in layer.animationKeys() ?? [] where name.hasPrefix("panel.") {
            layer.removeAnimation(forKey: name)
        }
        layer.sublayers?.forEach { stop(in: $0) }
        if layer.name?.hasPrefix("panel.fx.") == true { layer.removeFromSuperlayer() }
    }
}

/// 只保留元素相对阅读区上缘的位置。重排时不缓存包含账号、旧读数的快照。
@MainActor
struct PanelPositions<Key: Hashable> {
    private let positions: [Key: CGFloat]

    private static func top(_ view: NSView, in container: NSView) -> CGFloat {
        let rect = view.convert(view.bounds, to: container)
        return container.isFlipped ? rect.minY - container.bounds.minY : container.bounds.maxY - rect.maxY
    }

    init(_ views: [Key: NSView], in container: NSView) {
        positions = PanelMotion.enabled ? views.mapValues { Self.top($0, in: container) } : [:]
    }

    // AppKit 立即按新布局命中。卡片和交互行在最终位置分批出现。
    func apply(_ views: [Key: NSView], in container: NSView) {
        guard !positions.isEmpty, PanelMotion.enabled else { return }
        var inserted: [NSView] = []
        for (key, view) in views where !view.visibleRect.isEmpty {
            if let previous = positions[key] {
                guard abs(previous - Self.top(view, in: container)) >= 0.5 else { continue }
                PanelMotion.reveal(view, duration: PanelMotion.quick, from: 0.72)
            } else {
                inserted.append(view)
            }
        }
        let ordered = inserted.sorted { Self.top($0, in: container) < Self.top($1, in: container) }
        PanelMotion.cascade(ordered, ember: false)
    }
}

/// 图表游标与读数同步，鼠标快速扫过时从屏幕上当前的位置接续。
@MainActor
final class PanelCursor {
    private let marker = CALayer()

    func follow(in host: NSView, frame: CGRect?, color: NSColor, animated: Bool) {
        guard let frame, !frame.isEmpty else {
            marker.removeAnimation(forKey: "panel.cursor")
            marker.removeFromSuperlayer()
            return
        }
        let attached = marker.superlayer != nil
        if !attached {
            host.wantsLayer = true
            host.layer?.addSublayer(marker)
        }
        let previous = marker.presentation()?.position.x ?? marker.position.x
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marker.frame = frame
        marker.cornerRadius = min(4, frame.width / 2)
        host.effectiveAppearance.performAsCurrentDrawingAppearance {
            marker.backgroundColor = color.cgColor
        }
        CATransaction.commit()
        if attached && animated && previous != frame.midX {
            PanelMotion.animate(marker, "position.x", from: previous, to: frame.midX,
                                duration: PanelMotion.quick, key: "cursor")
        }
    }
}

/// 只重绘正在入场的图表，坐标轴、读数和命中始终用真实值。开始查看即停在终值。
@MainActor
final class PanelPlotMotion {
    private weak var host: NSView?
    private var timer: Timer?
    private var startTime: CFTimeInterval = 0
    private var duration: Double = 0
    private var progress = 1.0
    var isRunning: Bool { timer != nil }

    func start(in view: NSView, ember: Bool) {
        finish()
        guard PanelMotion.enabled, view.window?.isVisible == true,
              !view.visibleRect.isEmpty, !view.isHiddenOrHasHiddenAncestor else { return }
        host = view
        startTime = CACurrentMediaTime()
        duration = ember ? PanelMotion.glow : PanelMotion.travel + 2 * PanelMotion.step
        progress = 0
        view.needsDisplay = true
        let clock = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.tick() }
        }
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
    }

    func finish() {
        timer?.invalidate()
        timer = nil
        progress = 1
        host?.needsDisplay = true
        host = nil
    }

    private func tick() {
        progress = (CACurrentMediaTime() - startTime) / duration
        guard progress < 1, PanelMotion.enabled, let host, host.window?.isVisible == true,
              !host.visibleRect.isEmpty, !host.isHiddenOrHasHiddenAncestor else { finish(); return }
        host.needsDisplay = true
    }

    func fraction(_ index: Int, of count: Int) -> CGFloat {
        guard progress < 1 else { return 1 }
        let shift = Double(index) / Double(max(1, count - 1)) * 0.36
        let t = min(1, max(0, (progress - shift) / 0.64))
        return 1 - 0.84 * (1 - t) * (1 - t) * (1 - t)
    }

    isolated deinit { timer?.invalidate() }
}
