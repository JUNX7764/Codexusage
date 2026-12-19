import AppKit

final class DailyUsageChart: NSView {
    /// 图元口径：官方日桶 / 官方范围内缺桶（官方客户端按 0 渲染）/ 本机扫描补今日 / 缺失。
    typealias Entry = DailyUsageEntry
    private var days: [(String, Entry)] = []
    private var todayKey: String?
    var selectedIndexForPreview: Int? { selection }
    var selectedTextForPreview: String { readingText }
    private var selection: Int? { didSet { refreshReading() } }
    private var baselineDate: String?
    /// 日期与读数以及临时比较结果；刷新时重新绑定新卡片。
    var onReadingChange: ((DailyUsageComparison.Reading?, String, String?) -> Void)? { didSet { refreshReading() } }
    private var readingText = ""
    private var orange: NSColor { PanelAccent.codex.color }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    /// 近 30 个日历日止于今日（官方最大源日期更晚时以其为界）；允许补值时用描边柱区分。
    static func entries(snapshot: OfficialUsageSnapshot?, scannedToday: Double?, now: Date = Date()) -> ([(String, Entry)], String?) {
        var entries: [(String, Entry)] = []
        var today: String?
        if let snapshot = snapshot, !snapshot.days.isEmpty {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.calendar = calendar
            formatter.dateFormat = "yyyy-MM-dd"
            let todayName = formatter.string(from: now)
            today = todayName
            let end = max(todayName, snapshot.maxDay ?? todayName)
            if let endDate = formatter.date(from: end) {
                for index in (0..<30).reversed() {
                    guard let dayDate = calendar.date(byAdding: .day, value: -index, to: endDate) else { continue }
                    let day = formatter.string(from: dayDate)
                    let entry: Entry
                    switch snapshot.day(day) {
                    case .reported(let value): entry = .reported(value)
                    case .inferredZero: entry = .inferredZero
                    case .missing:
                        if day == todayName, let scannedToday { entry = .scanned(scannedToday) }
                        else { entry = .missing }
                    }
                    entries.append((day, entry))
                }
            }
        }
        return (entries, today)
    }
    init(snapshot: OfficialUsageSnapshot?, scannedToday: Double? = nil) {
        let data = Self.entries(snapshot: snapshot, scannedToday: scannedToday)
        days = data.0
        todayKey = data.1
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 61).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("账号用量趋势图，左右方向键选择日期，空格固定或取消比较，Esc 取消比较")
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(snapshot: OfficialUsageSnapshot?, scannedToday: Double?) {
        let selectedDate = selection.flatMap { days.indices.contains($0) ? days[$0].0 : nil }
        let data = Self.entries(snapshot: snapshot, scannedToday: scannedToday)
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
        case 49: toggleBaseline()
        case 53: if !cancelComparison() { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }
    private func reading(at index: Int) -> DailyUsageComparison.Reading {
        DailyUsageComparison.reading(date: days[index].0, entry: days[index].1, today: todayKey)
    }
    private func comparableAmount(at index: Int) -> Double? {
        guard days.indices.contains(index) else { return nil }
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
        case .reported(let amount): value = Fmt.tokensAbbr(amount) + (day.isToday ? " Token（今日未结束）" : " Token")
        case .scanned(let amount): value = Fmt.tokensAbbr(amount) + " Token（本机补值，今日未结束）"
        case .inferredZero: value = "0 Token（无活动记录）"
        case .missing: value = day.isToday ? "今日暂无账号数据" : "暂无数据"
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
        let barWidth = min(6, width)
        let barInset = (width - barWidth) / 2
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
                let height = max(minimum, CGFloat(value / maxValue) * 46)
                // 仅顶部 1.5pt 微圆角、底部齐平（基线）；今日空心描边柱同一路径。
                let bar = PanelVisuals.dailyBarPath(in: NSRect(x: x + barInset, y: 46 - height, width: barWidth, height: height))
                let color: NSColor = day.0 == baselineDate ? .labelColor :
                    ((index == selection || (selection == nil && day.0 == todayKey)) ? orange : .tertiaryLabelColor)
                if open {
                    color.setStroke(); bar.lineWidth = 1; bar.stroke()
                } else {
                    color.setFill(); bar.fill()
                }
            }
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor]
        for index in [0, 15, 29] where index < days.count {
            let text = String(days[index].0.suffix(5)) as NSString
            let textSize = text.size(withAttributes: attributes)
            let x = min(max(0, CGFloat(index) * width - textSize.width / 2), bounds.width - textSize.width)
            text.draw(at: NSPoint(x: x, y: 49), withAttributes: attributes)
        }
    }
}

final class UsageShareBar: NSView {
    let fraction: Double
    let barColor: NSColor
    init(fraction: Double, color: NSColor = PanelAccent.codex.color) {
        self.fraction = min(1, max(0, fraction))
        self.barColor = color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: UsageBarMetrics.height).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let radius = UsageBarMetrics.cornerRadius
        NSColor.secondaryLabelColor.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            barColor.setFill()
        }
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height), xRadius: radius, yRadius: radius).fill()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
