import AppKit

func check(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

switch CommandLine.arguments.dropFirst().first {
case "dailyCorners":
    let rect = NSRect(x: 0, y: 0, width: 6, height: 20)
    let path = PanelVisuals.dailyBarPath(in: rect)
    check(path.bounds == rect, "rounding must preserve width, height and bounds")
    check(path.contains(NSPoint(x: 0.05, y: 10)), "bar body kept")
    // 翻转视图：最小 y 是视觉顶部（圆角），最大 y 是基线（直角）。
    check(!path.contains(NSPoint(x: 0.05, y: 0.05)), "top corner is rounded")
    check(path.contains(NSPoint(x: 0.05, y: 19.9)), "bottom stays flush at baseline")
    for height in [0.2, 1.0, 3.0] {
        let tiny = PanelVisuals.dailyBarPath(in: NSRect(x: 0, y: 0, width: 6, height: height))
        check(tiny.bounds.minY >= 0 && tiny.bounds.maxY <= height + 0.0001, "short bars stay in bounds")
    }
    print("PASS: dailyCorners")
case "capacityTrack":
    let column = NSRect(x: 20, y: 0, width: 43, height: 58)
    let zero = PanelVisuals.capacityTrack(in: column, usedPercent: 0)
    check(zero.track.width == 12 && zero.track.midX == column.midX, "one centered 12pt slot")
    check(zero.fill == nil, "0% does not fabricate usage")
    let half = PanelVisuals.capacityTrack(in: column, usedPercent: 50)
    check(abs(half.fill!.height / half.track.height - 0.5) < 0.0001, "fill is normalized")
    check(half.fill!.maxY == half.track.maxY && half.fill!.width == half.track.width
        && half.fill!.minX == half.track.minX, "fill shares track x-range and anchors at its bottom edge")
    let full = PanelVisuals.capacityTrack(in: column, usedPercent: 100)
    check(full.fill == full.track, "100% fills the slot")
    let tiny = PanelVisuals.capacityTrack(in: column, usedPercent: 0.4)
    check(tiny.fill!.height < 1, "tiny use is not inflated")
    check(PanelVisuals.capacityTrack(in: column, usedPercent: .nan).fill == nil, "nonfinite does not fill")
    check(PanelVisuals.capacityTrack(in: column, usedPercent: -5).fill == nil, "negative does not fill")
    let narrow = PanelVisuals.capacityTrack(in: NSRect(x: 0, y: 0, width: 10, height: 58), usedPercent: 50)
    check(narrow.track.width == 6 && narrow.track.midX == 5, "narrow columns clamp track width")
    print("PASS: capacityTrack")
case "deltaChip":
    let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    for value in ["+18.0%", "−6.0%", "持平", "由 0 增至 11.8M", "数据不足"] {
        let size = PanelDeltaChip.size(for: value, font: font)
        check(size.height == 20 && size.width > 12, "chip has text and padding")
    }
    check(!PanelDeltaChip.requiresTwoRows(halfWidth: 144, captionWidth: 40, chipWidth: 77), "normal width stays one row")
    check(PanelDeltaChip.requiresTwoRows(halfWidth: 120, captionWidth: 40, chipWidth: 77), "narrow long values must not truncate numbers")
    print("PASS: deltaChip")
case "dailyComparison":
    let zero = DailyUsageComparison.reading(date: "2026-12-01", entry: .inferredZero, today: "2026-12-03")
    let current = DailyUsageComparison.reading(date: "2026-12-02", entry: .reported(120), today: "2026-12-03")
    let missing = DailyUsageComparison.reading(date: "2026-11-30", entry: .missing, today: "2026-12-03")
    let today = DailyUsageComparison.reading(date: "2026-12-03", entry: .reported(50), today: "2026-12-03")
    let scanned = DailyUsageComparison.reading(date: "2026-12-02", entry: .scanned(50), today: "2026-12-03")
    check(zero.date == "2026-12-01" && current.date == "2026-12-02" && current.entry == .reported(120), "reading date and value update immediately")
    check(DailyUsageComparison.difference(from: zero, to: current) == 120, "zero baseline gives positive difference")
    check(DailyUsageComparison.difference(from: current, to: zero) == -120, "difference preserves direction")
    check(DailyUsageComparison.difference(from: zero, to: zero) == 0, "zero is a real value")
    check(DailyUsageComparison.difference(from: zero, to: missing) == nil, "missing is not zero")
    check(DailyUsageComparison.difference(from: zero, to: today) == nil, "today is incomplete")
    check(DailyUsageComparison.difference(from: zero, to: scanned) == nil, "local fill is not comparable")
    print("PASS: dailyComparison")
case "cardDisclosure":
    let suiteName = "card-disclosure-\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suiteName)!
    defer { store.removePersistentDomain(forName: suiteName) }
    func savedDesign() -> PanelDesign { PanelDesign.parse(store.string(forKey: PanelDesign.defaultsKey)) }
    check(savedDesign() == .ember, "new installs start in Ember")
    let folded = Data(#"{"order":["tools","quota","tokens","daily"],"collapsed":["tokens"]}"#.utf8)
    store.set(folded, forKey: PanelCardLayout.defaultsKey)
    let upgraded = PanelCardLayout.load(store: store)
    check(savedDesign() == .ember && upgraded.visibleOrder(for: savedDesign(), summary: true) == [.quota, .tokens, .resetCards],
          "upgrades with a folded local card start with the complete summary")
    for style in [PanelDesign.classic, .ember] {
        store.set(style.rawValue, forKey: PanelDesign.defaultsKey)
        check(savedDesign() == style, "explicit design survives restart")
        check(upgraded.visibleOrder(for: style, summary: false).first == .tools && !upgraded.isExpanded(.tokens),
              "summary preserves custom order and folded details")
    }
    check(store.data(forKey: PanelCardLayout.defaultsKey) == folded, "changing design must not rewrite legacy layout")
    store.removeObject(forKey: PanelCardLayout.defaultsKey)
    var layout = PanelCardLayout.load(store: store)
    check(layout.collapsed == [.tools, .response, .cache], "default details collapsed")
    check(layout.visibleOrder == PanelCardID.allCases, "disclosure must not hide cards")
    let legacy = try! JSONSerialization.data(withJSONObject: ["order": ["daily", "quota"], "hidden": ["tokens"]])
    store.set(legacy, forKey: PanelCardLayout.defaultsKey)
    layout = PanelCardLayout.load(store: store)
    check(layout.order.first == .tokens && layout.isVisible(.tokens) && layout.collapsed == [.tools, .response, .cache],
          "visible legacy trend becomes the merged usage card")
    let trendOnly = try! JSONSerialization.data(withJSONObject: ["order": ["daily", "cache"], "collapsed": ["daily"]])
    check(PanelCardLayout.decoded(from: trendOnly)?.collapsed == [.tokens], "legacy trend-only disclosure")
    for hidden in [[], ["tokens"], ["daily"], ["tokens", "daily"]] {
        let old = try! JSONSerialization.data(withJSONObject: [
            "order": ["daily", "tools", "quota", "cache", "tokens", "tibo", "resetCards", "quotaHistory", "response"],
            "hidden": hidden + ["response"], "collapsed": ["daily", "tools"]
        ])
        let migrated = PanelCardLayout.decoded(from: old)!
        check(migrated.order == [.tools, .quota, .cache, .tokens, .tibo, .resetCards, .quotaHistory, .response],
              "merging must retain the local card position and other card ordering")
        check(migrated.isVisible(.tokens) == (hidden.count < 2) && !migrated.isVisible(.response),
              "only hiding both old cards should hide the merged card")
        check(migrated.visibleOrder(for: .ember, summary: true) == [.quota, .tokens, .resetCards],
              "legacy visibility and custom order never remove or move the summary chart")
        check(migrated.collapsed == [.tools], "local disclosure takes precedence over trend disclosure")
        let saved = migrated.encoded()!
        check(!String(decoding: saved, as: UTF8.self).contains("daily") && PanelCardLayout.decoded(from: saved) == migrated,
              "migration must be stable after saving the eight-card layout")
    }
    for id in PanelCardID.allCases { layout.setExpanded(true, for: id) }
    layout.save(store: store)
    check(PanelCardLayout.load(store: store).collapsed.isEmpty, "explicitly opened details survive restart")
    for id in PanelCardID.allCases { layout.setExpanded(false, for: id) }
    check(layout.collapsed == [.quotaHistory, .tokens, .tools, .response, .cache], "only interactive cards can collapse")
    layout.setVisible(false, for: .cache)
    layout.move(.cache, direction: .up)
    layout.save(store: store)
    var reopened = PanelCardLayout.load(store: store)
    check(reopened == layout, "collapsed, hidden and reordered cards survive restart together")
    reopened.setVisible(true, for: .cache)
    check(!reopened.isExpanded(.cache), "showing a hidden card must preserve disclosure")
    PanelCardLayout.default.save(store: store)
    check(PanelCardLayout.load(store: store) == .default, "reset restores compact defaults")
    print("PASS: cardDisclosure")
case "layoutModel":
    check(PanelCardLayout.default.order == PanelCardID.allCases, "default order")
    check(PanelCardLayout.default.visibleOrder == PanelCardID.allCases, "default visibility")
    var layout = PanelCardLayout.default
    layout.setVisible(false, for: .tools)
    check(!layout.isVisible(.tools) && !layout.visibleOrder.contains(.tools), "hide card")
    layout.setVisible(true, for: .tools)
    check(layout.isVisible(.tools), "re-show card")
    layout.move(.tokens, direction: .up)
    check(layout.order.firstIndex(of: .tokens)! < layout.order.firstIndex(of: .tibo)!, "move up")
    var top = PanelCardLayout.default
    top.move(.quota, direction: .up)
    check(top.order == PanelCardID.allCases, "move at top is a no-op")
    var bottom = PanelCardLayout.default
    // 默认末位现为「缓存命中」（新增模型响应/缓存命中两卡排在末两位）
    bottom.move(.cache, direction: .down)
    check(bottom.order == PanelCardID.allCases, "move at bottom is a no-op")
    var dragged = PanelCardLayout.default
    dragged.setVisible(false, for: .tools)
    dragged.setExpanded(true, for: .cache)
    check(dragged.move(.quota, toInsertionIndex: 4)
        && dragged.order == [.resetCards, .tibo, .tokens, .quota, .quotaHistory, .tools, .response, .cache],
        "moving downward inserts after the crossed rows in their original order")
    check(!dragged.move(.quota, toInsertionIndex: 3) && !dragged.move(.quota, toInsertionIndex: 4),
        "slots immediately before and after the source keep its place")
    check(!dragged.move(.quota, toInsertionIndex: -1) && !dragged.move(.quota, toInsertionIndex: dragged.order.count + 1),
        "outside insertion slots are rejected")
    check(dragged.move(.quota, toInsertionIndex: dragged.order.count) && dragged.order.last == .quota,
        "moving beyond the last row appends the source")
    check(dragged.move(.quota, toInsertionIndex: 0) && dragged.order == PanelCardID.allCases,
        "moving to the first position restores the original order")
    check(dragged.hidden == [.tools] && dragged.isExpanded(.cache),
        "dragging leaves both visibility and disclosure preferences unchanged")
    let suiteName = "ui-refinements-\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suiteName)!
    defer { store.removePersistentDomain(forName: suiteName) }
    layout.save(store: store)
    check(PanelCardLayout.load(store: store) == layout, "roundtrip")
    store.set(Data("garbage".utf8), forKey: PanelCardLayout.defaultsKey)
    check(PanelCardLayout.load(store: store) == .default, "corrupt falls back")
    store.removeObject(forKey: PanelCardLayout.defaultsKey)
    check(PanelCardLayout.load(store: store) == .default, "missing falls back")
    let patched = PanelCardLayout(order: [.tokens, .quota], hidden: [])
    check(patched.order == [.tokens, .quota] + PanelCardID.allCases.filter { $0 != .tokens && $0 != .quota },
          "missing cards appended in default order")
    let duplicated = PanelCardLayout(order: [.tokens, .tokens, .tools], hidden: [])
    check(duplicated.order == [.tokens, .tools] + PanelCardID.allCases.filter { $0 != .tokens && $0 != .tools },
          "duplicates collapsed")
    check(PanelCardLayout.decoded(from: Data()) == nil, "empty payload rejected")
    let unknown = try! JSONSerialization.data(withJSONObject: ["order": ["daily", "bogus"], "hidden": []])
    check(PanelCardLayout.decoded(from: unknown) == nil, "unknown id rejected")
    print("PASS: layoutModel")
default:
    fputs("FAIL: unknown visual fixture\n", stderr); exit(1)
}
