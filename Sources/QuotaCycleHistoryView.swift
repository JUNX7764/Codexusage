import AppKit

// Controller owns this object; rebuilding an AppKit view does not reset the page or selection.
final class QuotaCycleUIState {
    var browser = QuotaCycleBrowser()
    var hover: UUID?
    func reset() { browser = QuotaCycleBrowser(); hover = nil }
}

extension QuotaCycleSnapshot.Reason {
    // 窄面板一列约 40pt，悬停提示和辅助功能保留完整归因。
    var columnLabel: String {
        switch self {
        case .natural: return "正常到期"
        case .redeemed: return "重置卡"
        case .early: return "提前重置"
        case .possibleOfficial: return "疑似官方"
        case .unknown: return "原因未知"
        case .planChange: return "额度变更"
        case .running: return "进行中"
        case .expired, .pending, .pendingPlan: return "待确认"
        }
    }
}

final class QuotaCycleHistoryView: NSView {
    static let expandedHeight: CGFloat = 129
    private var snapshot: QuotaCycleSnapshot
    private let available: Bool
    private let otherWindowOnly: Bool
    private var now: Date
    private let state: QuotaCycleUIState
    private let earlier = NSButton(title: "‹", target: nil, action: nil)
    private let newer = NSButton(title: "›", target: nil, action: nil)
    private let more = NSButton(title: "更早记录", target: nil, action: nil)
    private let legend = NSTextField(labelWithString: "")
    private let message = NSTextField(labelWithString: "")
    private let chart: QuotaCycleChart
    private lazy var contentHeight = heightAnchor.constraint(equalToConstant: Self.expandedHeight)
    override var isFlipped: Bool { true }

    init(snapshot: QuotaCycleSnapshot, available: Bool, state: QuotaCycleUIState,
         otherWindowOnly: Bool = false, now: Date = Date()) {
        self.snapshot = snapshot; self.available = available; self.state = state; self.now = now
        self.otherWindowOnly = otherWindowOnly
        chart = QuotaCycleChart(state: state, snapshot: snapshot, now: now)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        contentHeight.isActive = true
        for view in [earlier, newer, more, legend, message, chart] { addSubview(view) }
        for button in [earlier, newer, more] { button.bezelStyle = .inline; button.target = self; button.font = .systemFont(ofSize: 11) }
        earlier.action = #selector(showEarlier); newer.action = #selector(showNewer); more.action = #selector(showMore)
        earlier.setAccessibilityLabel("更早的额度周期"); newer.setAccessibilityLabel("更新的额度周期")
        more.setAccessibilityLabel("加载更早的额度周期")
        let legendText = NSMutableAttributedString(string: "■ 已用   ", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: PanelAccent.codex.color])
        legendText.append(NSAttributedString(string: "■ 距上限   ", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor]))
        legendText.append(NSAttributedString(string: "● 当前", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: PanelAccent.codex.color]))
        legend.attributedStringValue = legendText
        message.font = .systemFont(ofSize: 10)
        message.lineBreakMode = .byTruncatingTail
        message.maximumNumberOfLines = 1
        message.textColor = .labelColor
        chart.changed = { [weak self] in self?.refresh() }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let width = bounds.width
        if chart.isHidden {
            message.frame = NSRect(x: 0, y: 2, width: width, height: 15)
            return
        }
        legend.frame = NSRect(x: 0, y: 0, width: max(50, width - 132), height: 19)
        more.frame = NSRect(x: max(0, width - 132), y: 0, width: 78, height: 19)
        earlier.frame = NSRect(x: width - 51, y: 0, width: 24, height: 19)
        newer.frame = NSRect(x: width - 26, y: 0, width: 24, height: 19)
        message.frame = legend.frame
        chart.frame = NSRect(x: 0, y: 21, width: width, height: Self.expandedHeight - 21)
    }
    func update(snapshot: QuotaCycleSnapshot, now: Date) {
        self.snapshot = snapshot
        self.now = now
        chart.update(snapshot: snapshot, now: now)
        refresh()
    }
    var previewText: String { message.isHidden ? "" : message.stringValue }
    var previewTooltip: String { chart.toolTip ?? "" }
    var previewPercentageLabels: [String] { chart.percentageLabelsForPreview }
    var previewReasonLabels: [String] { chart.reasonLabelsForPreview }
    var previewLayoutFits: Bool {
        chart.frame.maxY == bounds.maxY && legend.frame.maxY <= chart.frame.minY
            && chart.frame.width <= bounds.width
    }
    private func refresh() {
        let records = state.browser.records
        if chart.isHidden != records.isEmpty {
            for view in [chart, earlier, newer] as [NSView] { view.isHidden = records.isEmpty }
            contentHeight.constant = records.isEmpty ? 19 : Self.expandedHeight
            needsLayout = true
        }
        let visible = state.browser.visible
        let first = visible.first.flatMap { item in records.firstIndex { $0.id == item.id } } ?? 0
        earlier.isEnabled = first > max(0, records.count - state.browser.visibleLimit)
        newer.isEnabled = state.browser.olderPage > 0
        more.isHidden = state.browser.visibleLimit >= records.count
        // 有数据时只显示图例和柱子。加载与保存异常复用图例位置，不占用图表下方空间。
        let status: String
        if !snapshot.isSaved { status = "历史未保存" }
        else if snapshot.isLoading { status = "正在读取历史" }
        else if !records.isEmpty { status = "" }
        else if !available { status = "无法确认稳定账户，暂不记录" }
        else if otherWindowOnly { status = "当前套餐没有 7 天额度窗口，暂无周期记录" }
        else { status = "首次读取到 7 天额度和重置时间后开始记录" }
        message.isHidden = status.isEmpty
        legend.isHidden = !status.isEmpty
        message.stringValue = status
        message.toolTip = status.isEmpty ? nil : status
        let selected = state.hover ?? state.browser.selectedCycleID
        let description = records.first(where: { $0.id == selected }).map { cycle in
            Self.fullDescription(cycle, reason: snapshot.reason(for: cycle, now: now))
        }
        chart.toolTip = state.hover == nil ? nil : description
        chart.setAccessibilityValue(description)
        chart.needsDisplay = true
    }
    @objc private func showEarlier() {
        state.hover = nil; state.browser.earlier()
        if let id = state.browser.visible.last?.id { state.browser.select(id) }
        refresh()
    }
    @objc private func showNewer() {
        state.hover = nil; state.browser.newer()
        if let id = state.browser.visible.last?.id { state.browser.select(id) }
        refresh()
    }
    @objc private func showMore() { state.browser.loadEarlier(); refresh() }
    // 展示用 formatter 按线程与格式缓存（Fmt 同款约定）：悬停与面板重建每轮调用十几次
    private static func formatter(_ format: String) -> DateFormatter {
        let key = "CodexUsage.QuotaCycleHistoryView.df.\(format)"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = format
        dict[key] = f
        return f
    }
    static func date(_ date: Date, format: String = "MM/dd HH:mm") -> String {
        formatter(format).string(from: date)
    }
    static func fullDescription(_ cycle: QuotaCycleRecord, reason: QuotaCycleSnapshot.Reason) -> String {
        let used = QuotaCycleChart.usedPercentage(cycle.lastObservedUsedPercent)
        let remaining = QuotaCycleChart.usedPercentage(cycle.remainingAtLastObservation)
        let title: String
        switch reason {
        case .natural: title = "正常到期 · 到期未用约 \(remaining)"
        case .redeemed: title = "主动用卡 · 重置前剩余约 \(remaining)"
        case .early: title = cycle.end == .gap ? "提前重置（来源未知）" : "提前重置（来源未知）· 重置前剩余约 \(remaining)"
        case .possibleOfficial(let time):
            title = "疑似官方重置\nTibo 于 " + date(time) + " 发帖确认重置，无法确认是否覆盖本账号"
        case .unknown: title = "结束原因未知"
        case .planChange: title = "套餐/额度变更"
        case .pendingPlan: title = "套餐/额度变更待确认"
        case .pending: title = "重置待确认"
        case .expired: title = "等待重置确认 · 剩余 \(remaining)"
        case .running: title = "进行中 · 当前剩余 \(remaining)"
        }
        let format = "yyyy/MM/dd HH:mm"
        let start: String
        if let inferred = cycle.inferredStartAt { start = "开始时间推算 " + date(inferred, format: format) }
        else if cycle.startKind == .afterGap { start = "观测缺口后首次观测 " + date(cycle.firstObservedAt, format: format) }
        else if cycle.startKind == .afterPlanChange { start = "开始时间未知，首次观测 " + date(cycle.firstObservedAt, format: format) }
        else { start = "首次观测 " + date(cycle.firstObservedAt, format: format) }
        let end: String
        if let lower = cycle.boundaryLower, let upper = cycle.boundaryUpper {
            end = (cycle.end == .gap ? "观测缺口，结束时间在 " : "结束边界在 ") + date(lower, format: format) + " 至 " + date(upper, format: format) + " 之间"
        } else if cycle.end == nil {
            end = "至今，" + (reason == .expired ? "原定" : "预计") + "重置 " + date(cycle.expectedResetAt, format: format)
        } else { end = "结束时间未知" }
        let last = "最后观测已用 \(used)" + (cycle.lastObservedAt == cycle.boundaryLower
            ? "" : " · " + date(cycle.lastObservedAt, format: format))
        return [title, last, start, end].joined(separator: "\n")
    }
}

private final class QuotaCycleAccessibilityItem: NSAccessibilityElement {
    var onPress: (() -> Void)?
    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
}

final class QuotaCycleChart: NSView {
    private let state: QuotaCycleUIState
    private var snapshot: QuotaCycleSnapshot
    private var now: Date
    var changed: (() -> Void)?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    static func isCurrent(_ cycle: QuotaCycleRecord, snapshot: QuotaCycleSnapshot) -> Bool { snapshot.state.current?.id == cycle.id }
    static func usedPercentage(_ value: Double) -> String {
        String(format: "%.1f", value).replacingOccurrences(of: ".0", with: "") + "%"
    }
    var reasonLabelsForPreview: [String] { state.browser.visible.map { snapshot.reason(for: $0, now: now).columnLabel } }
    var percentageLabelsForPreview: [String] { state.browser.visible.map { Self.usedPercentage($0.lastObservedUsedPercent) } }
    init(state: QuotaCycleUIState, snapshot: QuotaCycleSnapshot, now: Date) {
        self.state = state; self.snapshot = snapshot; self.now = now; super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.group)
        setAccessibilityLabel("额度周期图，使用左右方向键选择周期")
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(snapshot: QuotaCycleSnapshot, now: Date) {
        self.snapshot = snapshot
        self.now = now
        needsDisplay = true
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.acceptsMouseMovedEvents = true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas(); trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }
    private func cycle(at event: NSEvent) -> QuotaCycleRecord? {
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else { return nil }
        let x = location.x
        let visible = state.browser.visible, width = max(1, (bounds.width - 22) / 6)
        let index = Int(floor((x - 22) / width)) - (6 - visible.count)
        return index >= 0 && index < visible.count ? visible[index] : nil
    }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        let id = cycle(at: event)?.id
        guard state.hover != id else { return }
        state.hover = id
        changed?()
    }
    override func mouseExited(with event: NSEvent) { state.hover = nil; changed?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let selected = cycle(at: event) else { return }
        window?.makeFirstResponder(self); state.browser.select(selected.id); state.hover = nil; changed?()
    }
    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 123 || event.keyCode == 124 else { super.keyDown(with: event); return }
        let records = state.browser.records
        guard !records.isEmpty else { return }
        let index = records.firstIndex { $0.id == state.browser.selectedCycleID } ?? records.count - 1
        let target = max(0, min(records.count - 1, index + (event.keyCode == 123 ? -1 : 1)))
        let id = records[target].id
        if !state.browser.visible.contains(where: { $0.id == id }) {
            if event.keyCode == 123 { state.browser.earlier() } else { state.browser.newer() }
        }
        if state.browser.visible.contains(where: { $0.id == id }) { state.browser.select(id) }
        state.hover = nil; changed?()
    }
    override func accessibilityChildren() -> [Any]? {
        guard let window = window else { return [] }
        let visible = state.browser.visible, width = max(1, (bounds.width - 22) / 6)
        return visible.enumerated().map { index, cycle in
            let item = QuotaCycleAccessibilityItem()
            let x = 22 + CGFloat(index + 6 - visible.count) * width
            let frameInWindow = convert(NSRect(x: x, y: 0, width: width, height: bounds.height), to: nil)
            item.setAccessibilityFrame(window.convertToScreen(frameInWindow))
            item.setAccessibilityParent(self)
            item.setAccessibilityRole(.button)
            let full = QuotaCycleHistoryView.fullDescription(cycle, reason: snapshot.reason(for: cycle, now: now))
            item.setAccessibilityLabel((Self.isCurrent(cycle, snapshot: snapshot) ? "当前轮次，" : "") + full)
            item.onPress = { [weak self] in self?.state.browser.select(cycle.id); self?.state.hover = nil; self?.changed?() }
            return item
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let visible = state.browser.visible, width = max(1, (bounds.width - 22) / 6)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor]
        ("100%" as NSString).draw(at: NSPoint(x: 0, y: 0), withAttributes: attrs)
        for (i, cycle) in visible.enumerated() {
            let x = 22 + CGFloat(i + 6 - visible.count) * width
            if cycle.id == (state.hover ?? state.browser.selectedCycleID) {
                PanelAccent.codex.color.withAlphaComponent(0.09).setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: width, height: 64), xRadius: 4, yRadius: 4).fill()
            }
            // 单根额度槽：居中 12pt 灰槽，绿色按该轮自身上限归一化的已用比例从底部填充；0% 不画绿色。
            let geometry = PanelVisuals.capacityTrack(in: NSRect(x: x, y: 2, width: width, height: 58),
                usedPercent: cycle.lastObservedUsedPercent)
            let trackPath = NSBezierPath(roundedRect: geometry.track, xRadius: 2, yRadius: 2)
            NSColor.secondaryLabelColor.withAlphaComponent(0.25).setFill()
            trackPath.fill()
            if let fill = geometry.fill {
                NSGraphicsContext.saveGraphicsState()
                trackPath.addClip()
                PanelAccent.codex.color.setFill()
                NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            let date = cycle.inferredStartAt ?? cycle.firstObservedAt
            let label = (cycle.inferredStartAt == nil ? "" : "~") + QuotaCycleHistoryView.date(date, format: "MM/dd")
            let text = label as NSString, size = text.size(withAttributes: attrs)
            let isCurrent = Self.isCurrent(cycle, snapshot: snapshot)
            let markerWidth: CGFloat = isCurrent ? 6 : 0
            let textX = x + max(0, (width - size.width - markerWidth) / 2)
            text.draw(at: NSPoint(x: textX, y: 64), withAttributes: attrs)
            if isCurrent {
                PanelAccent.codex.color.setFill()
                NSBezierPath(ovalIn: NSRect(x: textX + size.width + 2, y: 68, width: 3, height: 3)).fill()
            }
            let percentage = Self.usedPercentage(cycle.lastObservedUsedPercent) as NSString
            let percentageAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ]
            let percentageSize = percentage.size(withAttributes: percentageAttrs)
            percentage.draw(at: NSPoint(x: x + max(0, (width - percentageSize.width) / 2), y: 78),
                            withAttributes: percentageAttrs)
            let reason = snapshot.reason(for: cycle, now: now)
            let labelText = reason.columnLabel as NSString
            let labelAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9),
                .foregroundColor: isCurrent ? PanelAccent.codex.color : NSColor.secondaryLabelColor
            ]
            let labelWidth = labelText.size(withAttributes: labelAttrs).width
            labelText.draw(at: NSPoint(x: x + (width - labelWidth) / 2, y: 93), withAttributes: labelAttrs)
        }
    }
}

// Fixed fake observations for visual/event tests; never initializes a store.
enum QuotaCyclePreviewFixture {
    static let now = Date(timeIntervalSince1970: 1_793_897_600)
    static func make(count: Int, currentUsed: Double? = nil, currentReset: Date? = nil,
                     observedAt: Date = now) -> QuotaCycleSnapshot {
        let offset = currentReset.map { min(604800, max(0, 604800 - $0.timeIntervalSince(observedAt))) } ?? 400000
        let base = observedAt.addingTimeInterval(-Double(max(0, count - 1)) * 604800 - offset)
        var records: [QuotaCycleRecord] = []
        for i in 0..<max(0, count) {
            let start = base.addingTimeInterval(Double(i) * 604800)
            let observed = start.addingTimeInterval(offset)
            let used = (i == count - 1 ? currentUsed : nil) ?? [100.0, 81, 72, 36, 0][i % 5]
            let sample = QuotaObservation(requestStartedAt: observed.addingTimeInterval(-1), observedAt: observed,
                                          usedPercent: used, resetAt: start.addingTimeInterval(604800), planType: "fixture")
            let ending: QuotaCycleEnd = [QuotaCycleEnd.natural, .redeemed, .earlyUnknown, .gap, .unconfirmed][i % 5]
            let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", i + 1))!
            records.append(QuotaCycleRecord(id: id, startKind: i == 0 ? .inferred : .observedTransition,
                inferredStartAt: i == 0 ? start : nil, firstObservedAt: observed, expectedResetAt: sample.resetAt,
                lastObservedAt: observed, lastObservedUsedPercent: used,
                boundaryLower: i == count - 1 ? nil : observed,
                boundaryUpper: i == count - 1 ? nil : observed.addingTimeInterval(120),
                end: i == count - 1 ? nil : ending, incomplete: i == 0, evidence: [sample]))
        }
        var state = QuotaCycleState()
        if let last = records.popLast() { state.closed = records; state.current = last; state.previous = last.evidence.last; state.lastRequestStartedAt = state.previous?.requestStartedAt }
        return QuotaCycleSnapshot(state: state, isLoading: false, isSaved: true)
    }
}
