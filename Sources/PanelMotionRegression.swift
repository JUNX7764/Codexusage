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
        }
        func period(_ index: Int) -> ToolPeriodButton? {
            views(ToolPeriodButton.self).first { $0.tag == index && $0.accessibilityLabel()?.hasPrefix("工具明细") == true }
        }
        if ember { panel.toggleEmberDetails() }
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
            return capture("reduced")
        }
    }
}
