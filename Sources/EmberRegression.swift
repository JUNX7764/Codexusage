import AppKit

/// 只使用内存中的合成账号。--self-test 覆盖数据边界，--visual-preview-ember-test 检查真实的 AppKit 控件。
enum EmberRegression {
    static func run() throws {
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw CodexOfflineRegression.Failure(description: "Ember: " + message) }
        }
        try check(PanelDesign.parse(nil) == .ember && PanelDesign.parse("classic") == .classic &&
                  PanelDesign.parse("ember") == .ember &&
                  PanelDesign.parse("unknown") == .classic, "style fallback")
        var layout = PanelCardLayout.default
        let summary: [PanelCardID] = [.quota, .tokens, .resetCards]
        try check(layout.visibleOrder(for: .classic, summary: true) == PanelCardID.allCases &&
                  layout.visibleOrder(for: .ember, summary: true) == summary &&
                  layout.order(for: .ember).starts(with: summary) && layout.useEmberHistoryDefault, "default projection")
        layout.setExpanded(false, for: .tokens)
        layout.setVisible(false, for: .resetCards)
        try check(layout.visibleOrder(for: .ember, summary: true) == [.quota, .tokens] &&
                  !layout.isExpanded(.tokens), "summary inherited disclosure or revived hidden reset cards")
        layout.setVisible(false, for: .quota)
        layout.setVisible(false, for: .tokens)
        try check(layout.visibleOrder(for: .ember, summary: true) == [.quota, .tokens] &&
                  layout.visibleOrder(for: .ember, summary: false) == layout.visibleOrder &&
                  layout.visibleOrder(for: .classic, summary: false) == layout.visibleOrder,
                  "summary visibility leaked into details or classic")
        layout.setExpanded(true, for: .quotaHistory)
        layout.move(.tokens, direction: .down, design: .ember)
        layout.move(.tokens, direction: .down, design: .ember)
        try check(layout.order(for: .ember) == PanelCardID.allCases && !layout.useEmberHistoryDefault &&
                  layout.encoded().flatMap(PanelCardLayout.decoded) == layout, "explicit order lost on reload")
        let old = Data(#"{"order":["tools","quota"],"hidden":["response"],"collapsed":[]}"#.utf8)
        let legacy = PanelCardLayout.decoded(from: old)
        try check(legacy?.order(for: .ember).first == .tools && legacy?.isVisible(.response) == false &&
                  legacy?.useEmberHistoryDefault == false, "legacy order or expansion lost")
        let oldHidden = Data(#"{"order":["tools","daily","tokens","quota"],"hidden":["daily","tokens"],"collapsed":["tokens"]}"#.utf8)
        let migrated = PanelCardLayout.decoded(from: oldHidden)
        try check(migrated?.visibleOrder(for: .ember, summary: true) == summary &&
                  migrated?.isExpanded(.tokens) == false && migrated?.isVisible(.tokens) == false &&
                  migrated?.visibleOrder(for: .ember, summary: false).first == .tools,
                  "legacy layout changed summary or lost detail preferences")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var window = UsagePanelModel.Quota(title: "5 小时窗口", resetText: "—", remaining: 0, notices: [],
            pace: 0.6, resetPresentation: QuotaOverview.resetPresentation(now + 600, now: now),
            allowance: QuotaPace.fiveHour.allowance(usedPercent: 100), kind: .fiveHour)
        try check(window.liveRemaining == 0 && QuotaOverview.comparison(for: window)?.difference == -60,
                  "true zero discarded")
        var revised = window
        revised.remaining = 82
        func transition(_ next: UsagePanelModel.Quota, sameAccount: Bool = true, manual: Bool = true) -> QuotaTransition {
            QuotaTransition.resolve(from: window, to: next, sameAccount: sameAccount, manual: manual)
        }
        try check(transition(window) == .unchanged && transition(revised) == .value &&
                  transition(revised, manual: false) == .replace &&
                  transition(revised, sameAccount: false) == .replace, "refresh / account animation isolation")
        revised.resetPresentation = QuotaOverview.resetPresentation(now + 601, now: now)
        try check(transition(revised) == .replace, "reset time drift must not interpolate")
        revised.remaining = 100
        revised.resetPresentation = QuotaOverview.resetPresentation(now + 18000, now: now)
        try check(transition(revised) == .renewed &&
                  QuotaTransition.resolve(from: revised, to: revised, sameAccount: true, manual: true) == .unchanged,
                  "renewal feedback repeated")
        revised.notices = [.stale(nil)]
        try check(transition(revised) == .expired, "expired reading should dim")
        revised.notices = []
        revised.remaining = nil
        try check(transition(revised) == .expired, "missing substituted for zero")
        revised.remaining = 80
        revised.resetPresentation = nil
        try check(transition(revised) == .replace, "unknown period interpolated")
        window.notices = [.init(text: "说明", level: .info)]
        try check(window.liveRemaining == 0 && QuotaOverview.comparison(for: window)?.remaining == 0,
                  "informational notice hid a live reading")
        var missing = window
        missing.unavailable = true
        try check(missing.displayableRemaining == nil && missing.liveRemaining == nil &&
                  missing.markerFraction == nil && QuotaOverview.comparison(for: missing) == nil &&
                  !PanelRefreshResult.comparable([missing], [window]) &&
                  !PanelRefreshResult.comparable([window], [missing]), "missing window compared as a live reading")
        var drift = window
        drift.resetPresentation = QuotaOverview.resetPresentation(now + 610, now: now)
        try check(PanelRefreshResult.comparable([window], [drift]) && transition(drift) == .replace,
                  "deadline jitter and balance changes conflated")
        for kind in [QuotaPace.fiveHour, .sevenDay] {
            func reading(_ seconds: TimeInterval, _ amount: Int) -> UsagePanelModel.Quota {
                var copy = window
                copy.kind = kind
                copy.title = kind == .fiveHour ? "5 小时窗口" : "7 天窗口"
                copy.remaining = amount
                copy.resetPresentation = QuotaOverview.resetPresentation(now + seconds, now: now)
                return copy
            }
            func change(_ old: UsagePanelModel.Quota, _ new: UsagePanelModel.Quota) -> QuotaTransition {
                QuotaTransition.resolve(from: old, to: new, sameAccount: true, manual: true)
            }
            let before = reading(600, 86)
            var missing = before
            missing.unavailable = true
            var reset = PanelQuotaReset(operation: "demo", until: now + 180, before: [before])
            let lower = reading(600, 84)
            let refill = reading(600, 98)
            try check(reset.boundary(from: before, to: missing) == nil &&
                      reset.boundary(from: missing, to: before) != .confirmed &&
                      reset.boundary(from: before, to: lower) != .confirmed &&
                      reset.boundary(from: lower, to: before) == .uncertain &&
                      reset.boundary(from: before, to: refill) == .confirmed &&
                      reset.boundary(from: refill, to: reading(600, 97)) == nil,
                      "delayed refill lost its baseline or blocked later consumption")
            let elapsed = reading(-2, 86)
            let restored = reading(8, 86)
            try check(change(elapsed, restored) == .restored && change(elapsed, reading(8, 84)) == .restored &&
                      change(elapsed, reading(118, 100)) == .restored && change(restored, elapsed) == .expired &&
                      change(reading(18, 86), restored) == .replace, "deadline jitter across expiration")
            let renewed = reading(119, 100)
            try check(change(elapsed, renewed) == .renewed && change(renewed, renewed) == .unchanged &&
                      change(renewed, reading(119, 97)) == .value, "renewal outside jitter did not settle")
        }
        window.notices = [.init(text: "旧数据", level: .warning)]
        try check(window.liveRemaining == nil && window.displayableRemaining == 0 &&
                  QuotaOverview.comparison(for: window) == nil, "stale window scored")
        window.notices = []
        window.resetPresentation = QuotaOverview.resetPresentation(now, now: now)
        try check(window.displayableRemaining == nil && QuotaOverview.comparison(for: window) == nil, "elapsed window scored")
        window.resetPresentation = nil
        window.remaining = 101
        try check(window.displayableRemaining == nil && QuotaOverview.comparison(for: window) == nil, "invalid remaining")
        window.remaining = 74
        var week = window
        week.title = "7 天窗口"
        week.kind = .sevenDay
        week.remaining = 9
        let names = ["abc_X99@example.org", "ABC_X99@example.net", "", "账号 4", "alice04@example.org"]
        var accounts = names.enumerated().map { index, name in
            UsagePanelModel.QuotaAccount(source: .managed(String(index)), title: name, isCurrent: index == 4,
                cardsText: "重置卡 未知", statusText: nil, quotas: [window, week], plan: "pro")
        }
        accounts[1].statusText = "额度已过期"
        let tabs = EmberAccountTab.make(accounts, plan: "plus")
        try check(tabs.map(\.name) == ["@example.org", "@example.net", "ali••04"] && tabs.last?.current == true &&
                  tabs.last?.source == accounts.last?.source, "collision or active overflow")
        try check(tabs[0].plan == "Pro" && tabs[2].plan == "Plus" && tabs[0].remaining == 9 &&
                  tabs[0].subtitle == "5H 74% · 7D 9%" && tabs[2].subtitle == tabs[0].subtitle &&
                  tabs[1].remaining == nil && tabs[1].subtitle == "额度已过期", "plan, low window or stale reading")
        let aliases = EmberAccountTab.make(Array(accounts[2...3]), plan: nil)
        try check(aliases.map(\.name) == ["应用内 1", "应用内 2"] &&
                  EmberAccountTab.make([accounts[0]], plan: nil).isEmpty, "aliases or single account")
        var cli = accounts[2]
        cli.source = .cli
        let mixed = EmberAccountTab.make([accounts[0], cli, accounts[3]], plan: nil)
        try check(mixed.map(\.name) == ["abc••99", "Codex", "应用内 2"], "mixed source alias rank")
        var pair = Array(accounts.prefix(2))
        pair[1].statusText = nil
        pair[0].title = "shared@example.org · 5CD1"
        pair[1].title = "shared@example.org · 4EF2"
        pair[0].quotas = [week]
        pair[1].quotas = [week, window]
        let workspace = EmberAccountTab.make(pair, plan: nil)
        try check(workspace.map(\.name) == ["••5CD1", "••4EF2"] &&
                  workspace.map(\.subtitle) == ["5H — · 7D 9%", "5H 74% · 7D 9%"],
                  "workspace or single and reversed windows")
        pair[0].quotas = [window, week]
        pair[0].quotas[0].remaining = 0
        pair[0].quotas[1].notices = [.init(text: "已过期", level: .warning)]
        pair[1].quotas[0].notices = [.init(text: "暂不可用", level: .info)]
        pair[1].quotas[0].unavailable = true
        pair[1].quotas[1].notices = [.init(text: "普通说明", level: .info)]
        pair[1].quotas[1].remaining = 100
        try check(EmberAccountTab.make(pair, plan: nil).map(\.subtitle) == ["5H 0% · 7D —", "5H 100% · 7D —"],
                  "zero and missing windows must differ")
        pair[0].quotas = [.init(title: "30 天窗口", resetText: "—", remaining: 98, notices: [])]
        pair[1].quotas = []
        pair[1].plan = nil
        let other = EmberAccountTab.make(pair, plan: nil)
        try check(other[0].subtitle == "30D 98%" && other[1].subtitle == "额度待更新" && other[1].plan == nil,
                  "other quota period or missing data")
        try check(EmberSummary.cache(0).hasContent && !EmberSummary.cache(.nan).hasContent &&
                  !EmberSummary.tools([0, 0]).hasContent && !EmberSummary.cycles([1, -1]).hasContent,
                  "empty graphic")
    }

    @MainActor
    static func verifyTabs(in root: NSView, values: [String], plans: [String]) -> Bool {
        root.layoutSubtreeIfNeeded()
        guard let bar = descendants(root).compactMap({ $0 as? EmberAccountBar }).first,
              bar.tabs.map(\.subtitle) == values, bar.tabs.compactMap(\.plan) == plans else { return false }
        for tab in bar.tabs {
            guard let button = descendants(bar).first(where: {
                $0.identifier?.rawValue == "quota-account-" + tab.source.encoded
            }) else { return false }
            let fields = descendants(button).compactMap { $0 as? NSTextField }
            func label(_ role: String) -> NSTextField? {
                fields.first { $0.identifier?.rawValue == "ember.account." + role }
            }
            guard let name = label("name"), let plan = label("plan"), let detail = label("subtitle"),
                  name.stringValue == tab.name, plan.stringValue == tab.plan, detail.stringValue == tab.subtitle,
                  let white = name.textColor?.usingColorSpace(.sRGB),
                  min(white.redComponent, white.greenComponent, white.blueComponent, white.alphaComponent) > 0.99
            else {
                print("Ember account label verification failed for \(values.count) tabs")
                return false
            }
            let frames = [name, plan, detail].map { $0.convert($0.bounds, to: button) }
            if bar.tabs.count == 3 {
                let heading = frames[0].union(frames[1])
                guard name.superview?.hasAmbiguousLayout == false,
                      abs(heading.midX - button.bounds.midX) <= 1, abs(heading.midX - frames[2].midX) <= 1
                else {
                    print("Ember account heading is not centered: \(heading), detail \(frames[2]), button \(button.bounds)")
                    return false
                }
            }
            guard frames[0].maxX <= frames[1].minX,
                  abs(frames[0].midY - frames[1].midY) <= 3,
                  !frames[2].intersects(frames[0]), !frames[2].intersects(frames[1]),
                  frames.allSatisfy({ button.bounds.contains($0) }),
                  [name, plan, detail].allSatisfy({ $0.frame.width >= $0.intrinsicContentSize.width && !$0.isHiddenOrHasHiddenAncestor })
            else {
                print("Ember account layout failed for \(values.count) tabs, frames \(frames), widths \([name, plan, detail].map { $0.intrinsicContentSize.width })")
                return false
            }
        }
        return true
    }

    /// AppKit 按最终布局命中。按屏幕上按钮及其父视图此刻的合成位置点击，覆盖重排尚未结束的时段。
    @MainActor
    static func clickVisibleCenter(_ button: NSButton?, after delay: TimeInterval) -> Bool {
        guard let button, let window = button.window else { return false }
        window.contentView?.layoutSubtreeIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date() + delay)
        let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
        guard button.window === window, button.visibleRect.contains(center) else {
            print("Ember click target not visible", button.tag, center, button.visibleRect)
            return false
        }
        var point = button.convert(center, to: nil)
        var ancestor: NSView? = button
        while let view = ancestor {
            if let layer = view.layer, let shown = layer.presentation() {
                point.y += (shown.position.y - layer.position.y) * (view.superview?.isFlipped == true ? -1 : 1)
            }
            ancestor = view.superview
        }
        guard window.contentView?.hitTest(point) === button else {
            print("Ember visual hit mismatch", button.identifier?.rawValue ?? "bucket", button.tag, point)
            return false
        }
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 86, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0)
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return false }
        window.makeKey()
        // 有的按钮在 mouseDown 内同步跟踪松开事件，有的交给窗口下一次分派。
        NSApp.postEvent(up, atStart: true)
        window.sendEvent(down)
        if let pending = window.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true) {
            window.sendEvent(pending)
        }
        return true
    }

    /// 用临时上内边距让原生裁剪区在指定位置停留，逐像素检查页头至账号条之间的底色。
    @MainActor
    private static func verifyPullBackground(in root: NSView, quota: EmberQuotaSection) -> Bool {
        guard let scroll = quota.enclosingScrollView, scroll.verticalScrollElasticity == .allowed,
              let window = root.window, let document = scroll.documentView, let bar = quota.accountBar,
              let tab = descendants(bar).compactMap({ $0 as? NSButton }).first else { return false }
        let clip = scroll.contentView
        let insets = clip.contentInsets, origin = clip.bounds.origin
        defer {
            clip.contentInsets = insets
            clip.scroll(to: origin)
            scroll.reflectScrolledClipView(clip)
        }
        let top = scroll.convert(scroll.bounds, to: root).maxY
        let pixel = 1 / window.backingScaleFactor
        for pull in [0, pixel, 24, 7.5, pixel / 2, 0] {
            clip.contentInsets = NSEdgeInsets(top: pull, left: 0, bottom: 0, right: 0)
            clip.scroll(to: NSPoint(x: 0, y: pull))
            scroll.reflectScrolledClipView(clip)
            root.layoutSubtreeIfNeeded()
            let center = tab.convert(NSPoint(x: tab.bounds.midX, y: tab.bounds.midY), to: nil)
            guard abs(top - document.convert(document.bounds, to: root).maxY - pull) < 0.01,
                  window.contentView?.hitTest(center) === tab else { return false }
            // 两侧空白避开账号选中框、文字和滚动条，取样覆盖接缝上下各 2pt。
            let area = NSRect(x: 0, y: top - ceil(pull) - 2, width: root.bounds.width, height: ceil(pull) + 4)
            guard let image = root.bitmapImageRepForCachingDisplay(in: area) else { return false }
            root.cacheDisplay(in: area, to: image)
            for x in [Int(12 / pixel), image.pixelsWide - Int(18 / pixel)] {
                // 同一位图内用固定页头做参照，避免显示器色彩配置影响读数。
                guard let color = image.colorAt(x: x, y: 0)?.usingColorSpace(.sRGB),
                      max(color.redComponent, color.greenComponent, color.blueComponent) < 0.25 else { return false }
                for y in 0..<image.pixelsHigh {
                    guard let p = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), p.alphaComponent > 0.99,
                          max(abs(p.redComponent - color.redComponent), abs(p.greenComponent - color.greenComponent),
                              abs(p.blueComponent - color.blueComponent)) < 0.01 else {
                        print("Ember pull background mismatch (pt)", pull, "at pixel", x, y,
                              image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) as Any, "expected", color)
                        return false
                    }
                }
            }
        }
        return true
    }

    @MainActor
    static func verifyPanel(_ panel: UsagePanelController) -> Bool {
        let root = panel.panelContentView
        func views<T: NSView>(_ type: T.Type) -> [T] { descendants(root).compactMap { $0 as? T } }
        func button(_ id: String) -> NSButton? { views(NSButton.self).first { $0.identifier?.rawValue == id } }
        func click(_ id: String) -> Bool {
            guard let view = button(id), view.isEnabled, !view.isHiddenOrHasHiddenAncestor,
                  view.hitTest(NSPoint(x: view.frame.midX, y: view.frame.midY)) === view else { return false }
            view.performClick(nil)
            root.layoutSubtreeIfNeeded()
            return panel.isOpen
        }
        func fail(_ reason: String) -> Bool {
            print("Ember panel regression failed at \(reason)")
            return false
        }
        let select = panel.selectDesignForPreview
        func entries() -> [String] { views(EmberReading.self).map { $0.value.stringValue } }
        func quotaGeometry(_ heights: [CGFloat]) -> Bool {
            root.layoutSubtreeIfNeeded()
            guard let section = views(EmberQuotaSection.self).first,
                  section.readings.count == heights.count else { return false }
            return zip(section.readings, heights).allSatisfy { row, height in
                let meter = row.meter
                let frame = meter.convert(meter.bounds, to: section)
                return abs(frame.minX - 21) < 0.5 && abs(section.bounds.maxX - frame.maxX - 21) < 0.5 &&
                    meter.layer?.sublayers?.first?.frame.height == height
            }
        }
        let details = "CodexRole.footer.details"
        let layout = panel.panelLayout
        guard verifyTabs(in: root, values: ["5H 86% · 7D 64%", "5H — · 7D 72%"], plans: ["Plus", "Pro"]),
              entries() == ["86%", "64%"], EmberMark.image(remaining: 86) != nil,
           let hero = views(EmberQuotaSection.self).first, let window = root.window, panel.accountMenuButton() != nil,
           button(PanelActionButton.refreshID.rawValue)?.keyEquivalent == "r",
           button(details)?.accessibilityLabel() == "查看明细", views(TokenBucketRow.self).isEmpty,
           views(MaterialFace.self).isEmpty else { return fail("overview, white tabs and controls") }
        guard quotaGeometry([7, 6]), panel.captureEmberScene("01-overview") else { return fail("overview quota geometry") }
        let check = panel.onCheckUpdate
        var checks = 0
        panel.onCheckUpdate = { checks += 1 }
        defer { panel.onCheckUpdate = check }
        guard click("CodexRole.header.version"), checks == 1 else { return fail("version action") }
        let second = hero.readings[1]
        guard window.makeFirstResponder(second), second.meter.showsComparison,
              hero.explanation.stringValue.contains("折合") else { return fail("quota focus") }
        second.performClick(nil)
        window.makeFirstResponder(nil)
        guard second.meter.showsComparison, panel.captureEmberScene("02-pace"), hero.cancelSelection(), !hero.cancelSelection()
        else { return fail("pin and release") }
        guard let chart = views(DailyUsageChart.self).first else { return fail("missing chart") }
        func chartTop() -> CGFloat {
            let frame = chart.convert(chart.bounds, to: root)
            return root.isFlipped ? frame.minY : root.bounds.maxY - frame.maxY
        }
        let top = chartTop()
        guard panel.showChartHoverForPreview(index: 28),
              let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                  windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                  isARepeat: false, keyCode: 49) else { return fail("select usage date") }
        chart.keyDown(with: space)
        guard panel.showChartHoverForPreview(index: 27), chart.axisComparison?.contains("→") == true else {
            return fail("inline date comparison")
        }
        guard panel.captureEmberScene("03-days"), click(details), quotaGeometry([7, 6]), chart.selectedIndexForPreview == 27, chart.axisComparison == nil,
              let message = views(NSTextField.self).first(where: { $0.identifier?.rawValue == "daily-comparison-message" }),
              !message.isHidden, message.stringValue.contains("→"), chart.cancelComparison(), message.isHidden,
              button(details)?.accessibilityLabel() == "收起明细",
              views(DailyUsageChart.self).first === chart, abs(chartTop() - top) <= 1,
              views(TokenBucketRow.self).count == 3, views(EmberSummaryView.self).count >= 2,
              views(MaterialFace.self).isEmpty, views(NSTextField.self).contains(where: { $0.stringValue == "本轮已用 36%" })
        else { return fail("detail content or chart moved from \(top) to \(chartTop())") }
        guard let detailQuota = views(EmberQuotaSection.self).first, verifyPullBackground(in: root, quota: detailQuota)
        else { return fail("detail pull background or tab hit") }
        chart.keyDown(with: space)
        guard !message.isHidden, message.stringValue.contains("已固定"), chart.cancelComparison(), message.isHidden
        else { return fail("repeated detail comparison") }
        chart.clearSelectionForAccountChange()
        guard let firstRow = views(TokenBucketRow.self).first, firstRow.verifyHoverForPreview() else {
            return fail("ordinary bucket hover")
        }
        firstRow.performClick(nil)
        let buckets = views(TokenBucketRow.self)
        guard buckets.count == 3, buckets[0].verifyHoverForPreview(expandedInEmber: true),
              buckets[1].verifyHoverForPreview() else { return fail("expanded bucket hover") }
        buckets[0].performClick(nil)
        let local = panel.dailyReadingForPreview
        guard let expand = views(NSButton.self).first(where: { $0.accessibilityLabel() == "展开工具明细" }) else {
            return fail("tools disclosure")
        }
        expand.performClick(nil)
        guard panel.panelLayout.isExpanded(.tools), let close = views(NSButton.self).first(where: {
            $0.accessibilityLabel() == "收起工具明细"
        }) else { return fail("tools did not open") }
        close.performClick(nil)
        guard click("quota-account-cli"), entries() == ["72%"], quotaGeometry([7]), panel.dailyReadingForPreview == local,
              views(EmberAccountBar.self).first?.isSliding == PanelMotion.enabled,
              views(EmberReading.self).first?.meter.isTransitioning == false,
              verifyTabs(in: root, values: ["5H 86% · 7D 64%", "5H — · 7D 72%"], plans: ["Plus", "Pro"]),
              views(NSTextField.self).contains(where: { $0.stringValue == "1 张" }),
              views(NSTextField.self).contains(where: { $0.stringValue == "本轮已用 28%" }),
              panel.selectUsageScopeForPreview(account: true), let official = panel.dailyReadingForPreview,
              official != local, views(TokenBucketRow.self).count == 3, click("quota-account-managed:preview-team"),
              entries() == ["86%", "64%"], panel.dailyReadingForPreview != official,
              views(NSTextField.self).contains(where: { $0.stringValue == "2 张" }),
              panel.selectUsageScopeForPreview(account: false),
              panel.dailyReadingForPreview == local else { return fail("account and scope isolation") }
        guard panel.scrollToEndForPreview(), click(details), views(TokenBucketRow.self).isEmpty,
              abs(chartTop() - top) <= 1 else { return fail("fixed footer or return to overview") }
        guard select(.classic), views(EmberHeader.self).isEmpty, button(details) == nil,
              button("CodexRole.footer.version") != nil, panel.panelLayout == layout,
              select(.ember), button(details) != nil, views(EmberHeader.self).count == 1,
              panel.panelLayout == layout else { return fail("style menu round trip") }
        guard click(details), let fold = views(NSButton.self).first(where: {
            $0.accessibilityLabel() == "收起本机用量"
        }) else { return fail("local usage disclosure") }
        fold.performClick(nil)
        guard views(DailyUsageChart.self).isEmpty, click(details), views(DailyUsageChart.self).count == 1,
              panel.selectUsageScopeForPreview(account: true), panel.dailyReadingForPreview != local,
              panel.selectUsageScopeForPreview(account: false), panel.dailyReadingForPreview == local,
              select(.classic), views(DailyUsageChart.self).isEmpty, select(.ember),
              views(DailyUsageChart.self).count == 1, !panel.panelLayout.isExpanded(.tokens),
              click(details), views(DailyUsageChart.self).isEmpty,
              let unfold = views(NSButton.self).first(where: { $0.accessibilityLabel() == "展开本机用量" })
        else { return fail("folded details hid the summary trend or lost disclosure") }
        unfold.performClick(nil)
        guard click(details), panel.panelLayout == layout else { return fail("restore usage disclosure") }
        return true
    }
}
