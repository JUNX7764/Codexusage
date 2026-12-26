import Foundation

enum UsageComparison {
    enum Value: Equatable {
        case insufficient, unchanged, fromZero(Double), percent(Double)
        var text: String {
            switch self {
            case .insufficient: return "数据不足"
            case .unchanged: return "持平"
            case .fromZero(let value): return "由 0 增至 " + Fmt.tokensAbbr(value)
            case .percent(let value):
                if value != 0 && abs(value) <= 0.5 {
                    if abs(value) < 0.01 { return value > 0 ? "增幅<0.01%" : "降幅<0.01%" }
                    return String(format: "%@%.2f%%", value > 0 ? "+" : "−", abs(value))
                }
                // 只有本期确实为 0 才显示 −100%。保留小额用量与零用量的区别。
                if value > -100 && value <= -99.5 {
                    return value < -99.99 ? "降幅>99.99%" : String(format: "−%.2f%%", -value)
                }
                return String(format: "%@%.0f%%", value > 0 ? "+" : (value < 0 ? "−" : ""), abs(value))
            }
        }
    }
    struct Item {
        let value: Value
        let description: String
        // 两段范围的日期说明始终独立，合并提示只看共同原因。
        let unavailableReason: String?
    }
    static func compare(_ current: Double, _ prior: Double) -> Value {
        guard current.isFinite, prior.isFinite, current >= 0, prior >= 0 else { return .insufficient }
        if prior == 0 { return current == 0 ? .unchanged : .fromZero(current) }
        if current == prior { return .unchanged }
        let change = (current - prior) / prior * 100
        guard change.isFinite else { return .insufficient }
        // 量级相差超过 Double 精度时，减法也可能把非零用量舍掉。
        return .percent(current > 0 ? max(change, (-100.0).nextUp) : -100)
    }
    /// 今日和图表取值保持一致。账号历史只使用官方数据。
    static func evaluate(snapshot: OfficialUsageSnapshot?, now: Date, estimate: AccountTodayEstimate? = nil) -> (Item, Item) {
        let today = LocalScanDay.key(now)
        let local = estimate?.preferred(on: today, over: snapshot)
        let source = local == nil ? "来源：官方账号用量" : "今日为本机估算，历史为官方账号用量"
        let issue: String?
        if let snapshot {
            let age = now.timeIntervalSince(snapshot.fetchedAt)
            if snapshot.days.isEmpty { issue = "尚未取得每日数据" }
            else if age < 0 { issue = "查询时间异常" }
            else { issue = age > UsageFreshness.staleSeconds ? "查询结果已过期" : nil }
        } else { issue = "尚未取得数据" }
        return evaluate(now: now, source: source, issue: issue) { date in
            if date == today, let local { return .scanned(local) }
            switch snapshot?.day(date) ?? .missing {
            case .reported(let amount): return .reported(amount)
            case .inferredZero: return .inferredZero
            case .missing: return .missing
            }
        }
    }

    static func evaluate(local: LocalUsageTrend?, now: Date) -> (Item, Item) {
        let issue = local == nil ? "尚未取得本机数据" : local?.comparisonIssue(at: now)
        return evaluate(now: now, source: "来源：本机用量（全部账号和工具）", issue: issue) { date in
            local?.entry(on: date) ?? .missing
        }
    }

    /// 按本地日历对比今日与昨日、最近 7 日（含今日）与此前 7 日。两段各自检查数据完整性。
    private static func evaluate(now: Date, source: String, issue: String?,
                                 entry: (String) -> DailyUsageEntry) -> (Item, Item) {
        let weeklyFormula = "两组7日总量比较：（最近7日总量−前7日总量）÷前7日总量×100%"
        let dates = LocalUsageTrend.dateKeys(ending: now, count: 14)
        guard dates.count == 14 else {
            let invalid = Item(value: .insufficient, description: source + "；日期异常", unavailableReason: "日期异常")
            return (invalid, invalid)
        }
        let entries = dates.map(entry)
        let amounts = entries.map { day -> Double? in
            switch day {
            case .reported(let value), .scanned(let value): return value
            case .inferredZero: return 0
            case .missing: return nil
            }
        }
        func item(_ range: String, length: Int) -> Item {
            let prefix = source + "；" + range
            if let issue {
                return Item(value: .insufficient, description: prefix + "；" + issue, unavailableReason: issue)
            }
            let indexes = 0..<(2 * length)
            let missing = indexes.filter { amounts[$0] == nil }.map { dates[$0] }
            guard missing.isEmpty else {
                return Item(value: .insufficient, description: prefix + "；缺少日期：" + missing.joined(separator: "、"),
                            unavailableReason: "每日数据不全")
            }
            let current = amounts.prefix(length).compactMap { $0 }.reduce(0, +)
            let prior = amounts.dropFirst(length).prefix(length).compactMap { $0 }.reduce(0, +)
            let value = compare(current, prior)
            let inferred = entries.prefix(2 * length).contains(.inferredZero)
            let note = value == .insufficient ? "；数值无效" : (inferred ? "；范围内无活动记录日期按 0 计" : "")
            let detail = length == 1 && value != .insufficient
                ? "\n今日暂计 \(Fmt.tokensAbbr(current)) Token，昨日全天 \(Fmt.tokensAbbr(prior)) Token" : ""
            return Item(value: value, description: prefix + note + detail, unavailableReason: value == .insufficient ? "数值无效" : nil)
        }
        let dailyRange = "\(dates[0]) 对比 \(dates[1])（今日未结束）"
        let weeklyRange = "\(dates[6]) 至 \(dates[0]) 对比 \(dates[13]) 至 \(dates[7])（今日未结束）；\(weeklyFormula)"
        return (item(dailyRange, length: 1), item(weeklyRange, length: 7))
    }
}

extension LocalUsageTrend {
    func entry(on day: String) -> DailyUsageEntry {
        guard let value = days[day], value.isFinite, value >= 0 else { return .missing }
        return .reported(value)
    }

    func comparisonIssue(at now: Date) -> String? {
        guard sampleDay == LocalScanDay.key(now) else { return "今日尚未扫描" }
        let age = now.timeIntervalSince(sampledAt)
        if age < 0 { return "扫描时间异常" }
        if age > UsageFreshness.staleSeconds { return "本机数据已过期" }
        return isPartial ? "本机数据不完整" : nil
    }
}
