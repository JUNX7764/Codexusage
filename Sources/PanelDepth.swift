import AppKit

extension PanelActionButton: PanelPressDecorating {
    func animatePressDecoration() {
        PanelDepth.press(self, from: PanelDepth.pressState(self))
    }
}

/// 只借用卡面、按钮与阅读区的几何信息。临时层不持有视图、文本、位图或业务模型。
@MainActor
enum PanelDepth {
    private static func light(on view: NSView, named name: String, tint: NSColor,
                              draw: (CAGradientLayer, NSColor) -> Void) {
        guard PanelMotion.allowsLight, view.window != nil, !view.visibleRect.isEmpty else { return }
        view.wantsLayer = true
        guard let host = view.layer else { return }
        let light = CAGradientLayer()
        light.name = name
        light.opacity = 0
        light.frame = host.bounds
        light.cornerRadius = host.cornerRadius
        light.cornerCurve = .continuous
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 每次只退掉自己的图层，不能让旧回调误删连按后的新光影。
        CATransaction.setCompletionBlock { [weak light] in light?.removeFromSuperlayer() }
        host.sublayers?.first { $0.name == name }?.removeFromSuperlayer()
        host.addSublayer(light)
        view.effectiveAppearance.performAsCurrentDrawingAppearance { draw(light, tint) }
        CATransaction.commit()
    }

    /// 从前到后依次拉开卡面高光，背景和内容有不同的起步时间与行程。控件原地响应。
    static func open(_ views: [NSView], ember: Bool) {
        var index = 0
        for view in views where !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty {
            let depth = CGFloat(min(index, 4))
            let delay = Double(depth) * PanelMotion.step
            index += 1
            if view is EmberQuotaSection { continue } // 顶部用标记和读数自行入场
            PanelMotion.reveal(view, duration: PanelMotion.travel, from: ember ? 0.20 : 0.34, delay: delay)
            guard let card = view as? PanelCardView else { continue }
            light(on: card, named: "panel.fx.depth", tint: ember ? EmberPalette.ink : PanelAccent.codex.color) { face, tint in
                face.startPoint = CGPoint(x: 0.18, y: card.isFlipped ? 0 : 1)
                face.endPoint = CGPoint(x: 0.74, y: card.isFlipped ? 1 : 0)
                face.colors = [tint.withAlphaComponent(0.19).cgColor, tint.withAlphaComponent(0.035).cgColor,
                               NSColor.clear.cgColor]
                face.borderWidth = 0.8
                face.borderColor = tint.withAlphaComponent(0.32).cgColor
                face.cornerRadius = max(face.cornerRadius, 8)
                let width = face.bounds.width, height = face.bounds.height
                let inset = min(height * 0.23, 6 + 2 * depth)
                PanelMotion.animate(face, "bounds.size.width", from: width - 3 * inset, to: width,
                                    duration: PanelMotion.travel, key: "spread", delay: delay)
                PanelMotion.animate(face, "bounds.size.height", from: height - 2 * inset, to: height,
                                    duration: PanelMotion.travel, key: "lift", delay: delay)
                PanelMotion.frames(face, "opacity", [0, 1, 0], at: [0, 0.29, 1],
                                   duration: PanelMotion.travel + 2 * PanelMotion.step, key: "focus", delay: delay)
            }
        }
    }

    struct Pressure {
        var scale: CGFloat = 1
        var opacity: CGFloat = 0
    }

    static func pressState(_ button: NSView?) -> Pressure {
        guard let ring = button?.layer?.sublayers?.first(where: { $0.name == "panel.fx.pressure" }) else { return .init() }
        return Pressure(scale: PanelMotion.shown(ring, key: "compress") { $0.transform.m11 },
                        opacity: PanelMotion.shown(ring, key: "contact") { CGFloat($0.opacity) })
    }

    static func press(_ button: PanelActionButton, from state: Pressure) {
        guard button.isEnabled else { return }
        let tint: NSColor = switch button.style {
        case .darkHeader, .prominent: .white
        case .emberDetails: EmberPalette.ink
        default: PanelAccent.codex.color
        }
        light(on: button, named: "panel.fx.pressure", tint: tint) { ring, color in
            ring.borderWidth = 1.15
            ring.cornerRadius = max(6, ring.cornerRadius)
            ring.borderColor = color.withAlphaComponent(0.54).cgColor
            ring.colors = [color.withAlphaComponent(0.04).cgColor, color.withAlphaComponent(0.16).cgColor]
            let times: [NSNumber] = [0, 0.18, 0.52, 0.78, 1]
            PanelMotion.frames(ring, "transform.scale", [state.scale, 0.90, 1.036, 0.989, 1],
                               at: times, duration: PanelMotion.travel, key: "compress")
            PanelMotion.frames(ring, "opacity", [state.opacity, 1, 0.80, 0.36, 0],
                               at: times, duration: PanelMotion.travel, key: "contact")
        }
    }

    /// 记录距视口上沿的距离，跨文档高度变化和滚动恢复。日图留在原控件上，
    /// 其下沿随新增环比、用量表向下展开；经典面板用同一条边缘衔接卡片开合。
    @MainActor
    struct Edge {
        private let name: String
        private let distance: CGFloat
        private let opacity: CGFloat

        static func clear(in stack: NSStackView) {
            for layer in stack.layer?.sublayers ?? [] where layer.name?.hasPrefix("panel.fx.edge.") == true {
                layer.removeFromSuperlayer()
            }
        }

        init?(_ card: NSView?, id: PanelCardID, in stack: NSStackView) {
            guard PanelMotion.allowsLight, let card, !card.visibleRect.isEmpty else { return nil }
            let name = "panel.fx.edge." + id.rawValue
            self.name = name
            let y: CGFloat
            if let edge = stack.layer?.sublayers?.first(where: { $0.name == name }) {
                y = PanelMotion.shown(edge, key: "edge") { $0.position.y }
                opacity = PanelMotion.shown(edge, key: "fold") { CGFloat($0.opacity) }
            } else {
                y = stack.isFlipped ? card.frame.maxY : card.frame.minY
                opacity = 0
            }
            distance = stack.isFlipped ? y - stack.visibleRect.minY : stack.visibleRect.maxY - y
        }

        func move(to card: NSView?, in stack: NSStackView, ember: Bool) {
            guard let card, !card.visibleRect.isEmpty else { return }
            let visible = stack.visibleRect
            func clipped(_ y: CGFloat) -> CGFloat { max(visible.minY, min(y, visible.maxY)) }
            let start = clipped(stack.isFlipped ? visible.minY + distance : visible.maxY - distance)
            let end = clipped(stack.isFlipped ? card.frame.maxY : card.frame.minY)
            guard abs(end - start) > 1 else { return }
            light(on: stack, named: name, tint: ember ? EmberPalette.ink : PanelAccent.codex.color) { edge, tint in
                edge.bounds = CGRect(x: 0, y: 0, width: card.bounds.width, height: 48)
                edge.position = CGPoint(x: card.frame.midX, y: end)
                // 经典版的卡面不透明，光放在前景。亮度集中在卡片两侧，避免划过文字。
                edge.zPosition = 1
                edge.colors = [0, 0.16, 0.40, 0.16, 0].map { tint.withAlphaComponent($0).cgColor }
                edge.locations = [0, 0.44, 0.5, 0.56, 1]
                let sides = CAGradientLayer()
                sides.frame = edge.bounds
                sides.startPoint = CGPoint(x: 0, y: 0.5)
                sides.endPoint = CGPoint(x: 1, y: 0.5)
                sides.colors = [0, 1, 0.16, 0.16, 1, 0].map { NSColor.black.withAlphaComponent($0).cgColor }
                sides.locations = [0, 0.015, 0.16, 0.84, 0.985, 1]
                edge.mask = sides
                PanelMotion.settle(edge, "position.y", from: start, to: end, limit: 3.5, key: "edge")
                PanelMotion.frames(edge, "opacity", [opacity, 1, 0.76, 0], at: [0, 0.16, 0.58, 1],
                                   duration: PanelMotion.travel, key: "fold")
            }
        }
    }
}
