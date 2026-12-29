import AppKit

/// 动画只改变显示层，命中、焦点和辅助功能始终读取本次布局的最终值。
@MainActor
enum PanelMotion {
    static let quick = 0.125
    static let content = 0.185
    static let travel = 0.245
    static let glow = 0.48
    // 仅供隔离回归收紧显示策略，不修改系统设置，也不允许覆盖用户已开启的辅助功能。
    @TaskLocal static var simplified = false
    static var enabled: Bool { !simplified && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var contrast: Bool { simplified || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    static var opaque: Bool { simplified || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }

    static func animate(_ layer: CALayer, _ path: String, from: Any, to: Any, duration: Double,
                        key: String, additive: Bool = false) {
        let name = "panel." + key
        guard enabled else { layer.removeAnimation(forKey: name); return }
        let animation = CABasicAnimation(keyPath: path)
        animation.fromValue = from
        animation.toValue = to
        animation.isAdditive = additive
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.21, 0.77, 0.24, 1)
        layer.add(animation, forKey: name)
    }

    static func reveal(_ view: NSView, duration: Double = content, from: Float = 0.32) {
        guard enabled, view.window != nil else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let start = layer.animation(forKey: "panel.reveal") == nil ? from : layer.presentation()?.opacity ?? from
        animate(layer, "opacity", from: start, to: layer.opacity, duration: duration, key: "reveal")
    }

    static func move(_ view: NSView, down: CGFloat, duration: Double = travel) {
        guard enabled, view.window != nil, abs(down) >= 0.5 else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let offset = view.superview?.isFlipped == true ? down : -down
        animate(layer, "position.y", from: offset, to: 0, duration: duration, key: "move", additive: true)
    }

    static func enter(_ view: NSView, down: CGFloat = -4) {
        move(view, down: down, duration: content)
        reveal(view)
    }

    static func rotate(_ button: NSButton, expanding: Bool) {
        guard enabled, button.window != nil else { return }
        button.wantsLayer = true
        guard let layer = button.layer else { return }
        animate(layer, "transform.rotation.z", from: expanding ? Double.pi / 2 : -Double.pi / 2,
                to: 0, duration: content, key: "disclosure")
    }

    static func background(_ layer: CALayer?, from color: CGColor?) {
        guard enabled, let layer, let color, let end = layer.backgroundColor, color != end else { return }
        animate(layer, "backgroundColor", from: layer.presentation()?.backgroundColor ?? color,
                to: end, duration: quick, key: "hover")
    }

    static func press(_ view: NSView) {
        guard enabled, view.window != nil else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        animate(layer, "transform.scale", from: 0.96, to: 1, duration: quick, key: "press")
    }

    static func stop(in layer: CALayer?) {
        guard let layer else { return }
        for name in layer.animationKeys() ?? [] where name.hasPrefix("panel.") {
            layer.removeAnimation(forKey: name)
        }
        layer.sublayers?.forEach { stop(in: $0) }
    }
}

/// 只保留元素相对阅读区上缘的位置。重排时不缓存包含账号、旧读数的快照。
@MainActor
struct PanelPositions<Key: Hashable> {
    private let positions: [Key: CGFloat]

    private static func top(_ view: NSView, in container: NSView, presented: Bool = false) -> CGFloat {
        let rect = view.convert(view.bounds, to: container)
        var top = container.isFlipped ? rect.minY - container.bounds.minY : container.bounds.maxY - rect.maxY
        if presented, let layer = view.layer, layer.animation(forKey: "panel.move") != nil,
           let current = layer.presentation() {
            top += (current.position.y - layer.position.y) * (view.superview?.isFlipped == true ? 1 : -1)
        }
        return top
    }

    init(_ views: [Key: NSView], in container: NSView) {
        positions = PanelMotion.enabled ? views.mapValues { Self.top($0, in: container, presented: true) } : [:]
    }

    func apply(_ views: [Key: NSView], in container: NSView, limit: CGFloat = 96) {
        guard !positions.isEmpty, PanelMotion.enabled else { return }
        for (key, view) in views where !view.visibleRect.isEmpty {
            if let previous = positions[key] {
                let distance = previous - Self.top(view, in: container)
                view.layer?.removeAnimation(forKey: "panel.move")
                PanelMotion.move(view, down: max(-limit, min(limit, distance)))
            } else {
                PanelMotion.enter(view)
            }
        }
    }
}

/// 图表游标与读数同步，鼠标快速扫过时从屏幕上当前的位置接续。
@MainActor
final class PanelCursor {
    private let marker = CALayer()

    func follow(in host: NSView, frame: CGRect?, color: NSColor, animated: Bool) {
        guard let frame, !frame.isEmpty else {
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
