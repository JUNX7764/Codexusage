import AppKit

/// 折叠时只做辅助图示。未知值留空，空间不足时优先保留标题与数字。
enum EmberSummary {
    case cycles([Double])
    case tools([Double])
    case cache(Double)

    var hasContent: Bool {
        switch self {
        case .cycles(let values), .tools(let values):
            return values.allSatisfy { $0.isFinite && $0 >= 0 } && values.contains { $0 > 0 }
        case .cache(let ratio):
            return (0...1).contains(ratio)
        }
    }

    static func history(_ model: UsagePanelModel, now: Date) -> (String, Self?) {
        let snapshot = model.quotaHistory
        let state = snapshot.state
        guard model.quotaHistoryAvailable else { return ("账号不可用", nil) }
        if snapshot.isLoading { return ("读取中…", nil) }
        if !snapshot.isSaved { return ("历史未保存", nil) }
        if state.pendingTransition != nil { return ("等待确认", nil) }
        guard let current = state.current else {
            return (model.otherWindowOnly ? "无 7 天窗口" : "暂无记录", nil)
        }
        if current.expectedResetAt <= now { return ("等待重置确认", nil) }
        let values = (state.closed.suffix(5) + [current]).map(\.lastObservedUsedPercent)
        let percentage = QuotaCycleChart.usedPercentage(current.lastObservedUsedPercent)
        return ("本轮已用 " + percentage, .cycles(values))
    }
}

final class EmberSummaryView: NSView {
    let graphic: EmberSummary
    init(_ graphic: EmberSummary) {
        self.graphic = graphic
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.init(300), for: .horizontal)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        setAccessibilityElement(false)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: 45, height: 14) }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width >= 20, graphic.hasContent else { return }
        let ink = EmberPalette.ink
        let muted: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.56 : 0.32
        func bar(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ opacity: CGFloat) {
            guard width > 0, height > 0 else { return }
            ink.withAlphaComponent(opacity).setFill()
            let radius = min(1, width / 2, height / 2)
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: height),
                         xRadius: radius, yRadius: radius).fill()
        }
        switch graphic {
        case .cycles(let values):
            let step = bounds.width / 6
            for (offset, value) in values.reversed().prefix(6).enumerated() {
                let x = bounds.maxX - CGFloat(offset + 1) * step
                bar(x, 0, step * 0.76, max(1, bounds.height * min(value, 100) / 100), offset == 0 ? 1 : muted)
            }
        case .tools(let amounts):
            let total = amounts.reduce(0, +)
            guard total > 0, total.isFinite else { return }
            var segments = Array(amounts.prefix(3))
            if amounts.count > 3 { segments.append(amounts.dropFirst(3).reduce(0, +)) }
            var x: CGFloat = 0
            for (index, amount) in segments.enumerated() {
                let width = (bounds.width - CGFloat(segments.count - 1)) * CGFloat(amount / total)
                bar(x, bounds.midY - 2.5, width, 5, 1 - CGFloat(index) * 0.23)
                x += width + 1
            }
        case .cache(let ratio):
            let count = Int(bounds.width / 2.5)
            let step = bounds.width / CGFloat(count)
            for i in 0..<count {
                let x = CGFloat(i) * step
                bar(x, bounds.midY - 4, step * 0.56, 8, muted)
                bar(x, bounds.midY - 4, step * 0.56 * max(0, min(1, ratio * Double(count) - Double(i))), 8, 1)
            }
        }
    }
}

/// 复用同一张原生趋势图和日期选择。概览只给读数和图，明细在原位补环比。
final class EmberTrendView: NSView {
    private let title = PanelUI.label("", size: 12, weight: .medium, wrapping: false)
    private let value: NSTextField
    private let unit = PanelUI.label("Token", size: 11, color: .secondaryLabelColor, wrapping: false)
    private let account: Bool
    private let readingWidth: CGFloat

    init(model: UsagePanelModel, chart: DailyUsageChart, account: Bool, scope: NSButton,
         comparison: (UsageComparison.Item, UsageComparison.Item)?, now: Date, width: CGFloat) {
        // 明细与经典面板由本机用量表头承载，概览仅在本机趋势上显示。
        let indicator = !account && comparison == nil ? PanelUI.scanIndicator(model.codexTokens) : nil
        readingWidth = width - scope.fittingSize.width - 16 - (indicator.map { $0.fittingSize.width + 4 } ?? 0)
        self.account = account
        value = PanelUI.label("", size: account ? 16.5 : 18, weight: .semibold, wrapping: false, monospacedDigits: true)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 5)
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
        let reading = PanelUI.stack(orientation: .horizontal, alignment: .firstBaseline, spacing: 4)
        title.identifier = .init("ember.day")
        value.identifier = .init("ember.amount")
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        value.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        value.allowsExpansionToolTips = true
        unit.identifier = .init("ember.unit")
        unit.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        unit.setAccessibilityElement(false)
        for field in [title, value, unit] { reading.addArrangedSubview(field) }
        row.addArrangedSubview(reading)
        if let indicator { row.addArrangedSubview(indicator) }
        row.addArrangedSubview(PanelUI.spacer())
        row.addArrangedSubview(scope)
        row.heightAnchor.constraint(equalToConstant: 29).isActive = true
        PanelUI.addFullWidth(row, to: root)
        PanelUI.addFullWidth(chart, to: root)
        if let comparison {
            let comparisons = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
            comparisons.identifier = .init("daily-comparison")
            comparisons.heightAnchor.constraint(equalToConstant: 20).isActive = true
            func add(_ caption: String, _ item: UsageComparison.Item) {
                let label = PanelUI.label(caption, size: 11, color: .secondaryLabelColor, wrapping: false)
                label.toolTip = item.description
                label.setAccessibilityHelp(item.description)
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
                let amount = PanelUI.label(item.value.text, size: 11.5, weight: .semibold, wrapping: false, monospacedDigits: true)
                amount.allowsExpansionToolTips = true
                amount.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
                comparisons.addArrangedSubview(label)
                comparisons.addArrangedSubview(amount)
            }
            if let reason = comparison.0.unavailableReason, reason == comparison.1.unavailableReason {
                let label = PanelUI.label("\(reason)，暂无法计算日环比和 7 日环比",
                                          size: 11, color: .secondaryLabelColor, wrapping: false)
                label.identifier = .init("daily-comparison-unavailable")
                label.toolTip = comparison.0.description + "\n" + comparison.1.description
                label.setAccessibilityHelp(label.toolTip)
                comparisons.addArrangedSubview(label)
            } else {
                add("日环比", comparison.0)
                comparisons.addArrangedSubview(PanelUI.spacer())
                add("7日环比", comparison.1)
            }
            PanelUI.addFullWidth(comparisons, to: root)
            let message = PanelUI.label("", size: 11, color: .secondaryLabelColor, wrapping: false, monospacedDigits: true)
            message.identifier = .init("daily-comparison-message")
            message.heightAnchor.constraint(equalToConstant: 20).isActive = true
            message.allowsExpansionToolTips = true
            PanelUI.addFullWidth(message, to: root)
            if account, let total = model.official?.lifetime {
                let cumulative = PanelUI.label("当前账号官方累计  \(Fmt.tokensAbbr(total)) Token", size: 11,
                                               color: .secondaryLabelColor, wrapping: false)
                cumulative.setAccessibilityHelp(String(format: "%.0f Token", total))
                PanelUI.addFullWidth(cumulative, to: root)
            }
            chart.onReadingChange = { [weak self, weak comparisons, weak message] day, text, difference in
                guard let self else { return }
                self.update(day, text: text)
                comparisons?.isHidden = difference != nil
                message?.isHidden = difference == nil
                message?.stringValue = difference ?? ""
            }
        } else {
            chart.onReadingChange = { [weak self, weak chart] day, text, difference in
                guard let self else { return }
                self.update(day, text: text)
                chart?.axisComparison = difference
            }
        }
        if account {
            if let error = model.officialError {
                PanelUI.addFullWidth(PanelUI.label(error, size: 11, color: .secondaryLabelColor), to: root)
            }
            if let snapshot = model.official, now.timeIntervalSince(snapshot.fetchedAt) > UsageFreshness.staleSeconds {
                PanelUI.addFullWidth(PanelUI.label("数据已过期 · 最后成功 \(Fmt.dayTime(snapshot.fetchedAt))",
                                                   size: 11, color: .secondaryLabelColor), to: root)
            }
        } else if comparison == nil {
            let notices = model.codexTokens.notices.filter { $0.level != .info || model.localTrend != nil }
            for notice in PanelUI.notices(notices) { PanelUI.addFullWidth(notice, to: root) }
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { nil }

    private func update(_ day: DailyUsageComparison.Reading?, text: String) {
        let previous = title.stringValue
        let today = day?.isToday ?? true
        title.stringValue = today ? (account ? "今日暂计" : "今日用量") :
            String((day?.date ?? "").suffix(5)).replacingOccurrences(of: "-", with: "/")
        switch day?.entry ?? .missing {
        case .reported(let amount): value.stringValue = Fmt.tokensAbbr(amount)
        case .scanned(let amount):
            title.stringValue = "今日估算"
            value.stringValue = "≈" + Fmt.tokensAbbr(amount)
        case .inferredZero:
            value.stringValue = "0"
        case .missing:
            value.stringValue = "—"
        }
        // 标题、读数、单位不能互相挤掉半个词，图表滑动时保持字号稳定。
        let available = readingWidth - title.intrinsicContentSize.width - unit.intrinsicContentSize.width
        unit.isHidden = value.stringValue == "—" || value.intrinsicContentSize.width > available
        if previous != title.stringValue, !previous.isEmpty {
            PanelMotion.reveal(value, duration: PanelMotion.quick, from: 0.72)
        }
        value.setAccessibilityValue(text)
        value.setAccessibilityHelp(day?.date)
    }
}
