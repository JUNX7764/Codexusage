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

    private static func pressDuringReveal(_ button: NSButton) -> Bool {
        guard PanelMotion.enabled, !PanelMotion.contrast else { return true }
        guard let layer = button.layer else { return false }
        PanelMotion.reveal(button, duration: PanelMotion.travel, from: 0.20)
        for delay in [0.030, 0.110] {
            waitFrame(delay)
            guard let shown = layer.presentation()?.opacity, shown < layer.opacity else { return false }
            PanelMotion.press(button)
            PanelMotion.reveal(button)
            guard let pulse = layer.animation(forKey: "panel.press") as? CAKeyframeAnimation,
                  let start = pulse.values?.first as? Float, abs(start - shown) < 0.04,
                  layer.animation(forKey: "panel.reveal") == nil else { return false }
            print("Press opacity", shown, "→", start)
        }
        waitFrame(0.045)
        guard let dip = layer.presentation()?.opacity, dip < 0.75 * layer.opacity else { return false }
        waitFrame(PanelMotion.quick)
        print("Press minimum sample", dip, "restored", layer.presentation()?.opacity ?? -1)
        return layer.presentation()?.opacity == layer.opacity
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
        panel.close()
        panel.show(anchoredTo: anchor)
        root.layoutSubtreeIfNeeded()
        guard let meter = views(QuotaProgressView.self).first, let fill = meter.layer?.sublayers?.first?.sublayers?.first,
              let chart = views(DailyUsageChart.self).first, let control = button(),
              meter.isIntroducing == PanelMotion.enabled, root.layer?.animation(forKey: "panel.move") == nil,
              control.layer?.animation(forKey: "panel.move") == nil else { return fail("opening") }
        if chart.visibleRect.isEmpty {
            chart.scrollToVisible(chart.bounds)
            chart.introduce()
        }
        CATransaction.flush()
        RunLoop.main.run(until: Date() + 0.085)
        if PanelMotion.enabled {
            let width = fill.presentation()?.bounds.width ?? 0
            print("Opening quota (pt)", width, "of", fill.bounds.width, "chart", chart.plot.fraction(0, of: 30),
                  chart.plot.fraction(29, of: 30))
            guard width > 0, width < fill.bounds.width, chart.plot.isRunning,
                  chart.plot.fraction(0, of: 30) > chart.plot.fraction(29, of: 30) else { return fail("opening frame") }
        }
        control.setHoveredForPreview(false)
        control.setHoveredForPreview(true)
        guard (control.layer?.animation(forKey: "panel.hover") != nil) == PanelMotion.enabled else {
            return fail("button hover")
        }
        control.setHoveredForPreview(false)
        guard capture("motion"), panel.showChartHoverForPreview(index: 24), !chart.plot.isRunning else {
            return fail("inspect while animating")
        }
        guard pressDuringReveal(control) else { return fail("press continuity") }
        if ember {
            guard EmberRegression.clickVisibleCenter(control, after: 0.035), let next = button(),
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
        closing.scrollToVisible(closing.bounds)
        closing.clearSelectionForAccountChange()
        closing.introduce()
        guard closing.plot.isRunning == PanelMotion.enabled else { return fail("chart restart") }
        panel.close()
        guard !closing.plot.isRunning, !meter.isIntroducing else { return fail("close") }
        return PanelMotion.$simplified.withValue(true) {
            panel.show(anchoredTo: anchor)
            defer { panel.close() }
            guard panel.isOpen, let meter = views(QuotaProgressView.self).first, !meter.isIntroducing,
                  views(DailyUsageChart.self).allSatisfy({ !$0.plot.isRunning }),
                  descendants(root).allSatisfy({ $0.layer?.animationKeys()?.contains(where: { $0.hasPrefix("panel.") }) != true })
            else { return fail("reduced motion") }
            guard capture("reduced") else { return false }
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
