import AppKit

/// 只在显式假数据预览中运行。读取真实控件位图和合成中的图层，不截取桌面。
@MainActor
enum PanelMotionRegression {
    private static func centered(_ button: NSButton, details: Bool) -> Bool {
        let bounds = button.bounds
        guard let window = button.window, let image = button.bitmapImageRepForCachingDisplay(in: bounds) else { return false }
        button.cacheDisplay(in: bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / bounds.width
        let w = image.pixelsWide, h = image.pixelsHigh, inset = Int(4 * scale)
        guard let bg = image.colorAt(x: inset, y: h / 2)?.usingColorSpace(.sRGB) else { return false }
        var ink = CGRect.null
        var columns: [Int] = []
        for x in inset..<(w - inset) {
            for y in inset..<(h - inset) {
                guard let p = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                let delta = abs(p.redComponent - bg.redComponent) + abs(p.greenComponent - bg.greenComponent)
                    + abs(p.blueComponent - bg.blueComponent) + abs(p.alphaComponent - bg.alphaComponent)
                if delta > 0.44 {
                    ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
                    if columns.last != x { columns.append(x) }
                }
            }
        }
        let gap = CGFloat(zip(columns.dropFirst(), columns).map { $0 - $1 - 1 }.max() ?? 0) / scale
        let x = ink.midX / scale - bounds.midX, y = ink.midY / scale - bounds.midY
        print("Footer", button.accessibilityLabel() ?? "", "center offset (pt)", x, y, "gap", gap)
        guard ink.width / scale > (details ? 58 : 34), abs(x) <= 1, abs(y) <= 1,
              gap >= 3, gap <= 8, ink.minX / scale >= 9 else { return false }
        return [2, bounds.midX, bounds.maxX - 2].allSatisfy { x in
            window.contentView?.hitTest(button.convert(.init(x: x, y: bounds.midY), to: nil)) === button
        }
    }

    private static func waitFrame(_ seconds: TimeInterval) {
        CATransaction.flush()
        RunLoop.main.run(until: Date() + seconds)
    }

    private static func layers(in view: NSView) -> [CALayer] {
        func collect(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(collect) }
        return view.layer.map(collect) ?? []
    }

    private static func resting(_ view: NSView) -> Bool {
        let active = layers(in: view).filter {
            $0.name?.hasPrefix("panel.fx.") == true ||
            $0.animationKeys()?.contains(where: { $0.hasPrefix("panel.") }) == true
        }
        for layer in active {
            print("Still attached", layer.name ?? "-", layer.animationKeys() ?? [], layer.presentation()?.opacity ?? -1)
        }
        return active.isEmpty
    }

    private static func depth(in root: NSView) -> Bool {
        let faces = layers(in: root).filter { $0.name == "panel.fx.depth" }
        guard PanelMotion.allowsLight else { return faces.isEmpty }
        let samples = faces.compactMap { $0.presentation() }
        let widths = samples.map { $0.bounds.width }
        let opacity = samples.map { $0.opacity }
        print("Design change depth (pt)", widths, "light", opacity)
        return samples.count >= 2 && (opacity.max() ?? 0) - (opacity.min() ?? 0) > 0.08 &&
            samples.contains { $0.bounds.width < ($0.superlayer?.bounds.width ?? 0) - 1 } &&
            samples.allSatisfy { CATransform3DIsIdentity($0.superlayer?.transform ?? CATransform3DIdentity) }
    }

    /// 在同一组图层上采样三次。光环通过玻璃内孔后移向外缘，底部反光须最后亮起。
    private static func illumination(_ view: EmberLight) -> Bool {
        let sublayers = view.layer?.sublayers ?? []
        guard let trace = sublayers.first(where: { $0.name == "ember.contour" }) as? CAGradientLayer,
              let reflection = sublayers.first(where: { $0.name == "ember.reflection" }),
              trace.mask?.contents != nil, trace.mask?.frame == trace.bounds else { return false }
        guard PanelMotion.allowsLight else { return trace.opacity == 0 && reflection.opacity == 0 }
        func sample() -> (radius: Double, light: Float, bounce: Float)? {
            guard let ring = trace.presentation(), let radius = ring.locations?[2].doubleValue,
                  let base = reflection.presentation() else { return nil }
            print("Ember contour radius", radius, "light", ring.opacity, "reflection", base.opacity)
            return (radius, ring.opacity, base.opacity)
        }
        guard let inner = sample() else { return false }
        waitFrame(0.175)
        guard let outer = sample() else { return false }
        waitFrame(0.22)
        guard let base = sample() else { return false }
        waitFrame(0.34)
        guard trace.presentation()?.opacity == 0, reflection.presentation()?.opacity == 0 else { return false }
        return inner.radius > 0.16 && outer.radius > inner.radius + 0.20 &&
            min(inner.light, outer.light) > 0.1 && max(inner.bounce, outer.bounce) < 0.05 &&
            base.light < 0.10 && base.bounce > 0.10 && resting(view)
    }

    private static func barHover(_ hero: EmberQuotaSection) -> Bool {
        guard let light = hero.light, let window = hero.window, let row = hero.readings.first else { return false }
        let meter = row.meter
        let center = meter.convert(CGPoint(x: meter.bounds.midX, y: meter.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.enterExitEvent(with: type, location: center, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        }
        let enter = event(.mouseEntered), exit = event(.mouseExited)
        guard meter.trackingAreas.contains(where: { ($0.owner as? NSView) === meter }),
              hero.readings.dropFirst().allSatisfy({ $0.meter.onBarEnter == nil }),
              meter.visibleRect.intersection(meter.bounds) == meter.visibleRect, light.activeStart == nil else { return false }
        row.mouseEntered(with: enter)
        guard meter.showsComparison, light.activeStart == nil else { return false }
        meter.mouseExited(with: exit)
        meter.mouseEntered(with: enter)
        let start = light.activeStart
        let shouldLight = PanelMotion.allowsLight && (row.quota.liveRemaining ?? 0) > 0
        guard (start != nil) == shouldLight else { return false }
        waitFrame(0.085)
        meter.mouseEntered(with: enter)
        guard light.activeStart == start, !shouldLight || illumination(light) else { return false }
        meter.mouseEntered(with: enter)
        guard light.activeStart == nil else { return false }
        meter.mouseExited(with: exit)
        meter.mouseEntered(with: enter)
        guard (light.activeStart != nil) == shouldLight else { return false }
        meter.mouseExited(with: exit)
        row.mouseExited(with: exit)
        waitFrame(PanelMotion.glow + 0.1)
        PanelMotion.$simplified.withValue(true) { meter.mouseEntered(with: enter) }
        meter.mouseExited(with: exit)
        return light.activeStart == nil && resting(light)
    }

    /// 快速反向时比较同一视口内的位置，不能直接比较新旧文档的 y 坐标。
    private static func fold(in root: NSView, id: PanelCardID, toggle: () -> Bool) -> Bool {
        guard PanelMotion.allowsLight else { return true }
        func edge() -> CALayer? {
            layers(in: root).first { $0.name == "panel.fx.edge." + id.rawValue }
        }
        guard toggle(), let forward = edge(), let stack = descendants(root).compactMap({ $0 as? NSStackView })
            .first(where: { $0.layer === forward.superlayer }) else { return false }
        func distance(_ y: CGFloat) -> CGFloat {
            stack.isFlipped ? y - stack.visibleRect.minY : stack.visibleRect.maxY - y
        }
        let destination = distance(forward.position.y)
        waitFrame(0.063)
        guard let first = forward.presentation(), first.opacity > 0.18 else { return false }
        let before = distance(first.position.y)
        guard toggle(), let reverse = edge(), forward.superlayer == nil,
              let movement = reverse.animation(forKey: "panel.edge") as? CAKeyframeAnimation,
              let start = movement.values?.first as? NSNumber else { return false }
        let resumed = distance(CGFloat(start.doubleValue))
        waitFrame(0.085)
        guard let returning = reverse.presentation(), returning.opacity > 0.15 else { return false }
        let after = distance(returning.position.y)
        print("Fold", id.rawValue, "target", destination, "interrupted", before, "resumed", resumed, "back", after)
        waitFrame(PanelMotion.travel)
        return before < destination && abs(resumed - min(before, stack.visibleRect.height)) < 6 &&
            after < resumed && edge() == nil
    }

    private static func pressDuringReveal(_ button: PanelActionButton) -> Bool {
        guard PanelMotion.enabled, !PanelMotion.contrast else { return true }
        guard let layer = button.layer else { return false }
        PanelMotion.reveal(button, duration: PanelMotion.travel, from: 0.20)
        for delay in [0.030, 0.110] {
            waitFrame(delay)
            guard let shown = layer.presentation()?.opacity, shown < layer.opacity else { return false }
            let previous = PanelDepth.pressState(button)
            PanelMotion.press(button)
            PanelMotion.reveal(button)
            let resumed = PanelDepth.pressState(button)
            guard abs(previous.scale - resumed.scale) < 0.02,
                  abs(previous.opacity - resumed.opacity) < 0.08 else { return false }
            guard let pulse = layer.animation(forKey: "panel.press") as? CAKeyframeAnimation,
                  let start = pulse.values?.first as? Float, abs(start - shown) < 0.04,
                  layer.animation(forKey: "panel.reveal") == nil else { return false }
            print("Press opacity", shown, "→", start)
        }
        waitFrame(0.045)
        guard let dip = layer.presentation()?.opacity, dip < 0.75 * layer.opacity else { return false }
        if PanelMotion.allowsLight {
            let compressed = PanelDepth.pressState(button)
            waitFrame(0.12)
            let spring = PanelDepth.pressState(button)
            waitFrame(0.09)
            let settle = PanelDepth.pressState(button)
            print("Press scale", compressed.scale, spring.scale, settle.scale)
            guard compressed.scale < 0.96, spring.scale > 1.01, settle.scale < 1,
                  settle.scale > compressed.scale, spring.opacity > 0.4 else { return false }
        }
        waitFrame(PanelMotion.quick)
        print("Press minimum sample", dip, "restored", layer.presentation()?.opacity ?? -1)
        guard layer.presentation()?.opacity == layer.opacity, resting(button) else { return false }
        PanelMotion.press(button)
        button.isEnabled = false
        defer { button.isEnabled = true }
        PanelMotion.press(button)
        return abs(button.alphaValue - 0.6) < 0.001 && resting(button)
    }

    private static func reverseAccount(in root: NSView) -> Bool {
        guard PanelMotion.enabled, PanelPreview.emberSample else { return true }
        func bar() -> EmberAccountBar? { descendants(root).compactMap { $0 as? EmberAccountBar }.first }
        func switchTab(_ id: String, expected: [String]) -> Bool {
            guard let target = descendants(root).first(where: { $0.identifier?.rawValue == id }) as? NSButton,
                  let action = target.action, NSApp.sendAction(action, to: target.target, from: target) else { return false }
            let rows = descendants(root).compactMap { $0 as? EmberReading }
            return rows.map { $0.value.stringValue } == expected && rows.allSatisfy { !$0.meter.isTransitioning }
        }
        if CommandLine.arguments.contains("--visual-preview-ember-pro") {
            guard switchTab("quota-account-managed:preview-team", expected: ["86%", "64%"]) else { return false }
            waitFrame(PanelMotion.travel + 0.06)
        }
        guard let original = bar()?.lensPosition, switchTab("quota-account-cli", expected: ["72%"]) else { return false }
        waitFrame(0.074)
        guard let shown = bar()?.lensPosition,
              switchTab("quota-account-managed:preview-team", expected: ["86%", "64%"]),
              let resumed = bar()?.lensPosition else { return false }
        waitFrame(PanelMotion.travel + 0.06)
        print("Account selection (pt)", original, "interrupted", shown, "resumed", resumed, "rest", bar()?.lensPosition ?? -1)
        return shown > original + 1 && abs(shown - resumed) < 5 && bar()?.lensPosition == original
    }

    private static func reverseDetails(_ panel: UsagePanelController, button: () -> NSButton?) -> Bool {
        func icon() -> CALayer? { button()?.subviews.compactMap { $0 as? PanelButtonLabel }.first?.icon.layer }
        waitFrame(PanelMotion.travel + 0.04)
        // 同一事务内反向，图层还没显示时应回到原朝向，不能额外转半圈。
        panel.toggleEmberDetails()
        panel.toggleEmberDetails()
        guard panel.showingEmberSummary, icon()?.animation(forKey: "panel.disclosure") == nil else { return false }
        var interrupted = 0
        for delay in [0.02, 0.055, 0.10, 0.14, 0.05, 0.025] {
            waitFrame(delay)
            let expanding = panel.showingEmberSummary
            let previous = icon()?.presentation()?.transform
            guard EmberRegression.clickVisibleCenter(button(), after: 0),
                  panel.showingEmberSummary != expanding,
                  button()?.accessibilityLabel() == (expanding ? "收起明细" : "查看明细") else { return false }
            let rotation = icon()?.animation(forKey: "panel.disclosure") as? CAKeyframeAnimation
            if !PanelMotion.enabled {
                guard rotation == nil else { return false }
                continue
            }
            guard let old = previous else { return false }
            let first = (rotation?.values?.first as? NSValue)?.caTransform3DValue ?? CATransform3DIdentity
            let before = atan2(old.m12, old.m11), after = atan2(first.m12, first.m11)
            // 新旧 SF Symbol 方向相反，换图后可见朝向应相同。允许事件分派与取样间的一帧。
            let jump = abs(.pi - abs((after - before).remainder(dividingBy: 2 * .pi)))
            print("Details reverse (deg)", before * 180 / .pi, "→", after * 180 / .pi, "jump", jump * 180 / .pi)
            guard jump < 0.30 else { return false }
            if abs(before) > 0.3 { interrupted += 1 }
        }
        guard PanelMotion.enabled else { return panel.showingEmberSummary }
        waitFrame(PanelMotion.travel + 0.04)
        guard let final = icon()?.presentation()?.transform else { return false }
        return panel.showingEmberSummary && CATransform3DIsIdentity(final) && interrupted >= 2
    }

    private static func reverseCard(_ name: String, in root: NSView) -> Bool {
        func title() -> PanelDisclosureButton? {
            descendants(root).compactMap { $0 as? PanelDisclosureButton }.first {
                $0.participatesInKeyViewLoop && $0.accessibilityLabel()?.contains(name) == true
            }
        }
        func icon() -> NSView? {
            guard let button = title() else { return nil }
            if let label = button.subviews.compactMap({ $0 as? PanelButtonLabel }).first { return label.icon }
            return button.superview?.subviews.compactMap { $0 as? PanelDisclosureButton }
                .first { !$0.participatesInKeyViewLoop }
        }
        func toggleTwice() -> Bool {
            guard let initial = title(), let window = initial.window, window.makeFirstResponder(initial) else { return false }
            for index in 0..<2 {
                guard let button = title(), let action = button.action,
                      NSApp.sendAction(action, to: button.target, from: button), window.firstResponder === title(),
                      let arrow = icon(), (arrow.layer?.animation(forKey: "panel.disclosure") != nil)
                        == (index == 0 && PanelMotion.enabled) else { return false }
            }
            return true
        }
        guard toggleTwice(), PanelMotion.$simplified.withValue(true, operation: toggleTwice) else { return false }
        guard PanelMotion.enabled else { return true }
        if name == "重置卡" {
            title()?.scrollToVisible(title()?.bounds ?? .zero)
            guard fold(in: root, id: .resetCards, toggle: {
                guard let button = title(), let action = button.action else { return false }
                return NSApp.sendAction(action, to: button.target, from: button)
            }) else { return false }
        }
        var interrupted = false
        for delay in [0.02, 0.06, 0.03, PanelMotion.content + 0.04] {
            guard let button = title() else { return false }
            button.scrollToVisible(button.bounds)
            waitFrame(delay)
            let expanding = button.accessibilityLabel()?.hasPrefix("展开") == true
            guard let arrow = icon(), let old = arrow.layer?.presentation()?.transform,
                  EmberRegression.clickVisibleCenter(arrow as? NSButton ?? button, after: 0),
                  title()?.accessibilityLabel()?.hasPrefix(expanding ? "收起" : "展开") == true,
                  let rotation = icon()?.layer?.animation(forKey: "panel.disclosure") as? CAKeyframeAnimation,
                  let first = (rotation.values?.first as? NSValue)?.caTransform3DValue else { return false }
            let before = atan2(old.m12, old.m11), after = atan2(first.m12, first.m11)
            // 窗口坐标系中向右为 0，向下为 -π/2。换图后必须保持同一有向角。
            let jump = abs(after - before - (expanding ? .pi / 2 : -.pi / 2))
            print("Card reverse (deg)", name, before * 180 / .pi, "→", after * 180 / .pi, "jump", jump * 180 / .pi)
            guard jump < 0.30, abs(rotation.duration * 0.75 - 0.185 * abs(after) / (.pi / 2)) < 0.001 else { return false }
            if abs(before) > 0.3 { interrupted = true }
        }
        waitFrame(PanelMotion.content + 0.04)
        guard let final = icon()?.layer?.presentation()?.transform else { return false }
        return CATransform3DIsIdentity(final) && interrupted
    }

    static func run(_ panel: UsagePanelController, anchor: NSStatusBarButton) -> Bool {
        let root = panel.panelContentView
        let ember = panel.usesEmber
        func fail(_ stage: String) -> Bool { print("Panel motion failed at", stage); return false }
        func views<T: NSView>(_ type: T.Type) -> [T] { descendants(root).compactMap { $0 as? T } }
        func button() -> PanelActionButton? {
            views(PanelActionButton.self).first {
                $0.identifier?.rawValue == (ember ? "CodexRole.footer.details" : PanelActionButton.refreshID.rawValue)
            }
        }
        func capture(_ name: String) -> Bool {
            let args = CommandLine.arguments
            let prefix = "--visual-preview-scenes="
            guard let option = args.first(where: { $0.hasPrefix(prefix) }) else { return true }
            let folder = URL(fileURLWithPath: String(option.dropFirst(prefix.count)), isDirectory: true)
            return args.contains("--visual-preview-content") &&
                panel.savePreviewImage(to: folder.appendingPathComponent(name + ".png").path, duringMotion: true)
        }
        guard PanelPreview.active, panel.isOpen, let original = button(), centered(original, details: ember),
              abs(PanelMotion.travel * 0.75 - 0.245) < 0.00001 else { return fail("initial geometry") }
        func staticOpening() -> Bool {
            root.layoutSubtreeIfNeeded()
            func settled() -> Bool {
                guard let layer = root.layer, layer.opacity == 1, CATransform3DIsIdentity(layer.transform),
                      let chart = views(DailyUsageChart.self).first, !chart.plot.isRunning,
                      chart.plot.fraction(0, of: 30) == 1, chart.plot.fraction(29, of: 30) == 1,
                      views(QuotaCycleChart.self).allSatisfy({ !$0.plot.isRunning }),
                      views(EmberLight.self).allSatisfy({ $0.activeStart == nil }),
                      !views(QuotaProgressView.self).isEmpty, resting(root) else { return false }
                return views(QuotaProgressView.self).allSatisfy { !$0.isIntroducing && !$0.isTransitioning }
            }
            guard settled() else { return false }
            waitFrame(0.085)
            return settled()
        }
        for hover in [true, false] {
            guard panel.verifyOpeningForPreview(anchoredTo: anchor, byHover: hover, check: staticOpening)
            else { return fail(hover ? "hover opening" : "click reopening") }
            print("Static panel opening and refresh", hover ? "hover" : "click", "PASS")
        }
        if ember && PanelPreview.emberSample {
            guard let hero = views(EmberQuotaSection.self).first, barHover(hero) else { return fail("main bar hover") }
            print("Ember bar hover: PASS (enter, hold, re-enter, reduced)", hero.readings.first?.quota.title ?? "")
        }
        // 改变风格是用户的明确操作，保留并验证卡片、额度、图表及品牌图的过渡。
        guard capture("opening"), panel.selectDesignForPreview(ember ? .classic : .ember),
              panel.selectDesignForPreview(ember ? .ember : .classic) else { return fail("design switch") }
        root.layoutSubtreeIfNeeded()
        guard let meter = views(QuotaProgressView.self).first, let fill = meter.layer?.sublayers?.first?.sublayers?.first,
              let chart = views(DailyUsageChart.self).first, let control = button(),
              meter.isIntroducing == PanelMotion.enabled, root.layer?.animation(forKey: "panel.move") == nil,
              control.layer?.animation(forKey: "panel.move") == nil else { return fail("design change") }
        if chart.visibleRect.isEmpty {
            chart.scrollToVisible(chart.bounds)
            chart.introduce()
        }
        CATransaction.flush()
        RunLoop.main.run(until: Date() + 0.085)
        if PanelMotion.enabled {
            let width = fill.presentation()?.bounds.width ?? 0
            print("Design change quota (pt)", width, "of", fill.bounds.width, "chart", chart.plot.fraction(0, of: 30),
                  chart.plot.fraction(29, of: 30))
            guard width > 0, width < fill.bounds.width, chart.plot.isRunning,
                  chart.plot.fraction(0, of: 30) > chart.plot.fraction(29, of: 30) else { return fail("design change frame") }
        }
        guard depth(in: root) else { return fail("card depth") }
        control.setHoveredForPreview(false)
        control.setHoveredForPreview(true)
        guard (control.layer?.animation(forKey: "panel.hover") != nil) == PanelMotion.enabled else {
            return fail("button hover")
        }
        control.setHoveredForPreview(false)
        guard capture("motion"), panel.showChartHoverForPreview(index: 24), !chart.plot.isRunning else {
            return fail("inspect while animating")
        }
        if ember {
            guard let mark = views(EmberLight.self).first, illumination(mark) else { return fail("contour") }
        }
        guard pressDuringReveal(control) else { return fail("press continuity") }
        if ember {
            let selected = chart.selectedIndexForPreview
            guard fold(in: root, id: .tokens, toggle: {
                panel.toggleEmberDetails()
                return views(DailyUsageChart.self).first === chart && chart.selectedIndexForPreview == selected
            }) else { return fail("chart continuity") }
            guard EmberRegression.clickVisibleCenter(button(), after: 0.035), let next = button(),
                  next.accessibilityLabel() == "收起明细", centered(next, details: true),
                  let icon = next.subviews.compactMap({ $0 as? PanelButtonLabel }).first?.icon,
                  (icon.layer?.animation(forKey: "panel.disclosure") != nil) == PanelMotion.enabled,
                  let window = next.window, window.makeFirstResponder(next),
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                    isARepeat: false, keyCode: 49) else { return fail("details click") }
            next.keyDown(with: event)
            guard let back = button(), window.firstResponder === back, back.accessibilityLabel() == "查看明细",
                  centered(back, details: true) else { return fail("details keyboard") }
            guard reverseDetails(panel, button: button) else { return fail("details reversal") }
            guard reverseAccount(in: root) else { return fail("account reversal") }
            if PanelMotion.allowsLight, PanelPreview.emberSample {
                let previous = views(EmberLight.self).first?.activeStart
                panel.toggleEmberDetails()
                panel.toggleEmberDetails()
                guard let started = views(EmberLight.self).first?.activeStart, started != previous,
                      panel.verifyLightRebuildForPreview(wait: waitFrame) else { return fail("contour continuation") }
            }
        }
        func period(_ index: Int) -> ToolPeriodButton? {
            views(ToolPeriodButton.self).first { $0.tag == index && $0.accessibilityLabel()?.hasPrefix("工具明细") == true }
        }
        if ember { panel.toggleEmberDetails() }
        for name in ["工具明细", "Tibo", "重置卡"] {
            guard reverseCard(name, in: root) else { return fail(name + " reversal") }
        }
        guard let heading = views(PanelDisclosureButton.self).first(where: { $0.accessibilityLabel() == "展开工具明细" })
        else { return fail("tools heading") }
        heading.scrollToVisible(heading.bounds)
        heading.performClick(nil)
        for index in [1, 2, 0] {
            guard EmberRegression.clickVisibleCenter(period(index), after: 0.043),
                  let selected = period(index), selected.accessibilityValue() as? Int == 1,
                  let selector = selected.superview as? PanelPeriodSelector, selector.isSliding == PanelMotion.enabled
            else { return fail("rapid period selection") }
        }
        guard capture("period"), let closing = views(DailyUsageChart.self).first else { return false }
        if PanelMotion.enabled {
            guard let selected = period(0), let selector = selected.superview as? PanelPeriodSelector else { return false }
            let end = selected.frame.midX
            waitFrame(0.17)
            let overshoot = selector.selectionFrame.midX - end
            waitFrame(0.09)
            let rebound = selector.selectionFrame.midX - end
            waitFrame(0.12)
            print("Period displacement (pt)", overshoot, rebound, selector.selectionFrame.midX - end)
            guard overshoot < 0, rebound > 0, selector.selectionFrame.midX == end, !selector.isSliding else {
                return fail("period damping")
            }
        }
        closing.scrollToVisible(closing.bounds)
        closing.clearSelectionForAccountChange()
        closing.introduce()
        if let control = button() { PanelMotion.press(control) }
        views(EmberLight.self).first?.illuminate()
        guard closing.plot.isRunning == PanelMotion.enabled else { return fail("chart restart") }
        panel.close()
        guard !closing.plot.isRunning, !meter.isIntroducing, resting(root) else { return fail("close") }
        return PanelMotion.$simplified.withValue(true) {
            panel.show(anchoredTo: anchor)
            defer { panel.close() }
            guard panel.isOpen, let meter = views(QuotaProgressView.self).first, !meter.isIntroducing,
                  views(DailyUsageChart.self).allSatisfy({ !$0.plot.isRunning }),
                  descendants(root).allSatisfy({ $0.layer?.animationKeys()?.contains(where: { $0.hasPrefix("panel.") }) != true })
            else { return fail("reduced motion") }
            guard resting(root), capture("reduced") else { return false }
            if ember {
                let summary = panel.showingEmberSummary
                guard EmberRegression.clickVisibleCenter(button(), after: 0.03), panel.showingEmberSummary != summary,
                      descendants(root).allSatisfy({ $0.layer?.animation(forKey: "panel.disclosure") == nil })
                else { return fail("reduced disclosure") }
            }
            return true
        }
    }
}
