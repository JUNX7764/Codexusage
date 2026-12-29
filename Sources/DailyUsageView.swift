import AppKit

final class DailyUsageChart: NSView {
    /// .reported 为当前图表来源的实数。推断零值与本机估算只用于账号图。
    typealias Entry = DailyUsageEntry
    private var days: [(String, Entry)] = []
    private var todayKey: String?
    private enum Scope { case local, account }
    private var scope: Scope = .account
    private var localIssue: String?
    var ember = false { didSet { if ember != oldValue { needsDisplay = true } } }
    var axisComparison: String? { didSet { if axisComparison != oldValue { needsDisplay = true } } }

    var selectedIndexForPreview: Int? { selection }
    var selectedTextForPreview: String { readingText }
    private let cursor = PanelCursor()
    let plot = PanelPlotMotion()
    func introduce() {
        guard !days.isEmpty, baselineDate == nil, selection == nil else { return }
        plot.start(in: self, ember: ember)
    }
    private var selection: Int? {
        didSet {
            if selection != nil { plot.finish() }
            refreshReading()
            positionCursor(animated: oldValue != selection)
        }
    }
    private func positionCursor(animated: Bool) {
        var frame: CGRect?
        if let selection, days.indices.contains(selection), bounds.width > 0 {
            let width = bounds.width / CGFloat(days.count)
            frame = CGRect(x: (CGFloat(selection) + 0.5) * width - 0.5, y: 0, width: 1, height: ember ? 42 : 46)
        }
        let accent = ember ? EmberPalette.ink : PanelAccent.codex.color
        cursor.follow(in: self, frame: frame, color: accent.withAlphaComponent(PanelMotion.contrast ? 0.72 : 0.36),
                      animated: animated)
    }
    override func layout() {
        super.layout()
        positionCursor(animated: false)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        positionCursor(animated: false)
    }
    private var baselineDate: String?
    /// 日期与读数以及临时比较结果；刷新时重新绑定新卡片。
    var onReadingChange: ((DailyUsageComparison.Reading?, String, String?) -> Void)? { didSet { refreshReading() } }
    private var readingText = ""
    private static let activeBar = NSColor(name: nil) { appearance in
        PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0xFFD097 : 0xCD6728)
    }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    /// 近 30 个日历日止于今日（官方最大源日期更晚时以其为界）；本机估算用描边柱区分。
    static func entries(snapshot: OfficialUsageSnapshot?, estimate: AccountTodayEstimate?, now: Date = Date()) -> ([(String, Entry)], String?) {
        var entries: [(String, Entry)] = []
        var today: String?
        let estimated = estimate?.preferred(on: LocalScanDay.key(now), over: snapshot)
        if snapshot?.days.isEmpty == false || estimated != nil {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.calendar = calendar
            formatter.dateFormat = "yyyy-MM-dd"
            let todayName = formatter.string(from: now)
            today = todayName
            let end = max(todayName, snapshot?.maxDay ?? todayName)
            if let endDate = formatter.date(from: end) {
                for index in (0..<30).reversed() {
                    guard let dayDate = calendar.date(byAdding: .day, value: -index, to: endDate) else { continue }
                    let day = formatter.string(from: dayDate)
                    let entry: Entry
                    if day == todayName, let estimated {
                        entry = .scanned(estimated)
                    } else {
                        switch snapshot?.day(day) ?? .missing {
                        case .reported(let value): entry = .reported(value)
                        case .inferredZero: entry = .inferredZero
                        case .missing: entry = .missing
                        }
                    }
                    entries.append((day, entry))
                }
            }
        }
        return (entries, today)
    }
    static func entries(local: LocalUsageTrend?, now: Date = Date()) -> ([(String, Entry)], String?) {
        let today = LocalScanDay.key(now)
        guard let local, local.sampleDay == today, local.sampledAt <= now else { return ([], nil) }
        let dates = LocalUsageTrend.dateKeys(ending: now, count: 30)
        return (dates.reversed().map { ($0, local.entry(on: $0)) }, today)
    }

    convenience init(snapshot: OfficialUsageSnapshot?, estimate: AccountTodayEstimate? = nil) {
        self.init(frame: .zero)
        update(snapshot: snapshot, estimate: estimate)
    }

    convenience init(local: LocalUsageTrend?, now: Date = Date()) {
        self.init(frame: .zero)
        update(local: local, now: now)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 61).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(snapshot: OfficialUsageSnapshot?, estimate: AccountTodayEstimate?) {
        update(Self.entries(snapshot: snapshot, estimate: estimate), scope: .account)
    }

    func update(local: LocalUsageTrend?, now: Date = Date()) {
        update(Self.entries(local: local, now: now), scope: .local, issue: local?.comparisonIssue(at: now))
    }

    private func update(_ data: ([(String, Entry)], String?), scope: Scope, issue: String? = nil) {
        let changed = self.scope != scope
        let selectedDate = changed ? nil : selection.flatMap { days.indices.contains($0) ? days[$0].0 : nil }
        if changed { baselineDate = nil; plot.finish() }
        self.scope = scope
        localIssue = issue
        let title = scope == .local ? "本机用量趋势图" : "账号用量趋势图"
        let keys = issue == nil ? "，空格固定或取消比较，Esc 取消比较" : ""
        setAccessibilityLabel(title + "，左右方向键选择日期" + keys)
        days = data.0
        todayKey = data.1
        // didSet 同时更新图形和辅助功能，日期没变时也要显示新数值。
        if let baseline = baselineDate {
            let index = days.firstIndex { $0.0 == baseline }
            if index.flatMap({ comparableAmount(at: $0) }) == nil { baselineDate = nil }
        }
        selection = selectedDate.flatMap { key in days.firstIndex { $0.0 == key } }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { plot.finish() }
        window?.acceptsMouseMovedEvents = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        guard !days.isEmpty else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let index = min(days.count - 1, max(0, Int(x / max(1, bounds.width) * CGFloat(days.count))))
        if selection != index { selection = index }
    }
    override func mouseExited(with event: NSEvent) {
        selection = baselineDate.flatMap { key in days.firstIndex { $0.0 == key } }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool {
        guard let index = selection, comparableAmount(at: index) != nil else { return false }
        toggleBaseline()
        return true
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        mouseMoved(with: event)
        toggleBaseline()
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func keyDown(with event: NSEvent) {
        guard !days.isEmpty else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 123: selection = max(0, (selection ?? days.count) - 1)
        case 124: selection = min(days.count - 1, (selection ?? -1) + 1)
        case 36, 49: if !event.isARepeat { toggleBaseline() }
        case 53: if !cancelComparison() { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }
    private func reading(at index: Int) -> DailyUsageComparison.Reading {
        DailyUsageComparison.reading(date: days[index].0, entry: days[index].1, today: todayKey)
    }
    private func comparableAmount(at index: Int) -> Double? {
        guard localIssue == nil, days.indices.contains(index) else { return nil }
        return DailyUsageComparison.comparableAmount(reading(at: index))
    }
    private func toggleBaseline() {
        guard let index = selection else { return }
        if baselineDate == days[index].0 { baselineDate = nil }
        else if comparableAmount(at: index) != nil { baselineDate = days[index].0 }
        refreshReading()
    }
    @discardableResult func cancelComparison() -> Bool {
        guard baselineDate != nil else { return false }
        baselineDate = nil
        refreshReading()
        return true
    }
    func clearSelectionForAccountChange() {
        baselineDate = nil
        selection = nil
    }
    private func refreshReading() {
        needsDisplay = true
        let index = selection ?? todayKey.flatMap { key in days.firstIndex { $0.0 == key } } ?? days.indices.last
        guard let index = index, days.indices.contains(index) else {
            readingText = "暂无每日数据"
            setAccessibilityValue(readingText)
            onReadingChange?(nil, readingText, nil)
            return
        }
        let day = reading(at: index)
        let value: String
        switch day.entry {
        case .reported(let amount):
            let tokens = Fmt.tokensAbbr(amount) + " Token"
            if scope == .local {
                value = tokens + (day.isToday ? "（今日）" : "")
            } else {
                value = "官方 " + tokens + (day.isToday ? "（今日暂计）" : "")
            }
        case .scanned(let amount): value = "约 " + Fmt.tokensAbbr(amount) + " Token（本机估算）"
        case .inferredZero: value = "0 Token（无活动记录）"
        case .missing: value = day.isToday ? (scope == .local ? "今日暂无本机数据" : "今日暂无账号数据") : "暂无数据"
        }
        readingText = "\(day.date)\n\(value)"
        var comparison: String?
        if let baseline = baselineDate, let baseIndex = days.firstIndex(where: { $0.0 == baseline }),
           comparableAmount(at: baseIndex) != nil {
            if index == baseIndex { comparison = "已固定 \(baseline) · 选择另一天" }
            else if let delta = DailyUsageComparison.difference(from: reading(at: baseIndex), to: day) {
                let sign = delta > 0 ? "+" : (delta < 0 ? "−" : "")
                comparison = "\(baseline) → \(day.date)  \(sign)\(Fmt.tokensAbbr(abs(delta))) Token"
            } else { comparison = "\(baseline) · 今日或缺失数据不可比较" }
        }
        setAccessibilityValue(readingText.replacingOccurrences(of: "\n", with: "，") + (comparison.map { "，" + $0 } ?? ""))
        onReadingChange?(day, value, comparison)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !days.isEmpty else {
            let text = "暂无每日数据" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            let size = text.size(withAttributes: attrs)
            let x = (bounds.width - size.width) / 2
            let y = (46 - size.height) / 2
            text.draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
            return
        }
        let maxValue = max(1, days.compactMap { item -> Double? in
            switch item.1 { case .reported(let value), .scanned(let value): return value; default: return nil }
        }.max() ?? 1)
        let width = bounds.width / CGFloat(days.count)
        let plotHeight: CGFloat = ember ? 42 : 46
        let barWidth = ember ? min(6.5, width * 0.64) : min(6, width)
        let barInset = (width - barWidth) / 2
        let active = ember ? Self.activeBar : PanelAccent.codex.color
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let dim: NSColor = ember ? (PanelMotion.contrast ? .secondaryLabelColor :
            PanelVisuals.rgb(dark ? 0x82736A : 0xD8CBC0)) : .tertiaryLabelColor
        for (index, day) in days.enumerated() {
            let x = CGFloat(index) * width

            let dayValue: Double?
            var open = false   // 今日未结束：描边空心柱
            switch day.1 {
            case .reported(let value): dayValue = value
            case .scanned(let value): dayValue = value; open = true
            case .inferredZero: dayValue = 0
            case .missing: dayValue = nil
            }
            if let value = dayValue {
                let minimum: CGFloat = open ? (value == 0 ? 2 : 3) : (value == 0 ? 1 : 2)
                let height = max(minimum, CGFloat(value / maxValue) * plotHeight * plot.fraction(index, of: days.count))
                // 仅顶部 1.5pt 微圆角、底部齐平（基线）；今日空心描边柱同一路径。
                let bar = PanelVisuals.dailyBarPath(in: NSRect(x: x + barInset, y: plotHeight - height, width: barWidth, height: height))
                let selected = index == selection || (selection == nil && day.0 == todayKey)
                let color: NSColor = day.0 == baselineDate ? .labelColor : (selected ? active : dim)
                if ember, day.0 == baselineDate {
                    NSColor.labelColor.setFill()
                    NSBezierPath(roundedRect: CGRect(x: x + barInset, y: plotHeight + 1, width: barWidth, height: 2),
                                 xRadius: 1, yRadius: 1).fill()
                }
                if open {
                    color.setStroke(); bar.lineWidth = 1; bar.stroke()
                } else {
                    color.setFill(); bar.fill()
                }
            }
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: ember ? 10.5 : 9),
            .foregroundColor: ember ? EmberPalette.secondary : NSColor.secondaryLabelColor
        ]
        if ember, let axisComparison {
            let text = axisComparison as NSString
            let scaled: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: text.size(withAttributes: attributes).width > bounds.width ? 9 : 10.5),
                .foregroundColor: NSColor.labelColor
            ]
            text.draw(at: NSPoint(x: 0, y: 47), withAttributes: scaled)
            return
        }
        for index in [0, 15, 29] where index < days.count {
            let date = String(days[index].0.suffix(5))
            let text: NSString
            if ember {
                text = (days[index].0 == todayKey ? "今天" : date.replacingOccurrences(of: "-", with: "/")) as NSString
            } else {
                text = date as NSString
            }
            let textSize = text.size(withAttributes: attributes)
            let x = min(max(0, CGFloat(index) * width - textSize.width / 2), bounds.width - textSize.width)
            text.draw(at: NSPoint(x: x, y: ember ? 47 : 49), withAttributes: attributes)
        }
    }
}

final class UsageShareBar: NSView {
    let fraction: Double
    let barColor: NSColor
    private let fill = CALayer()
    init(fraction: Double, color: NSColor = PanelAccent.codex.color) {
        self.fraction = min(1, max(0, fraction))
        self.barColor = color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: UsageBarMetrics.height).isActive = true
        wantsLayer = true
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        fill.cornerRadius = UsageBarMetrics.cornerRadius
        layer?.addSublayer(fill)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.cornerRadius = UsageBarMetrics.cornerRadius
            layer?.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.16).cgColor
            fill.backgroundColor = barColor.cgColor
        }
    }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = NSRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height)
        CATransaction.commit()
    }
    func introduce(delay: Double) {
        guard fraction > 0, !visibleRect.isEmpty else { return }
        PanelMotion.animate(fill, "bounds.size.width", from: 0, to: fill.bounds.width,
                            duration: PanelMotion.travel, key: "share", delay: delay)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
