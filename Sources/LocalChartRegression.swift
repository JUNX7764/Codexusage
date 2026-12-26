import AppKit

@MainActor
enum LocalChartRegression {
    static func run() throws {
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw CodexOfflineRegression.Failure(description: "Local usage chart: " + message) }
        }
        let calendar = Calendar(identifier: .gregorian)
        let now = calendar.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 12))!
        let keys = LocalUsageTrend.dateKeys(ending: now, count: 30)
        // 最近 7 日为 800，前 7 日为 700。今日 200 包含 50 个外部工具 Token。
        var days = Dictionary(uniqueKeysWithValues: keys.prefix(14).map { ($0, 100.0) })
        days[keys[0]] = 150
        let local = LocalUsageTrend.combine(local: days, external: [keys[0]: 50], now: now, isPartial: false)
        let bars = DailyUsageChart.entries(local: local, now: now).0
        try check(bars.count == 30 && bars.first?.1 == .reported(0) && bars.last?.1 == .reported(200), "zero and today")
        for period in [1, 7, 30] {
            let values = bars.suffix(period).compactMap { item -> Double? in
                if case .reported(let amount) = item.1 { return amount }
                return nil
            }
            try check(values.count == period && values.reduce(0, +) == local.total(last: period), "period totals")
        }
        let result = UsageComparison.evaluate(local: local, now: now)
        try check(result.0.value.text == "+100%" && result.1.value.text == "+14%"
                  && result.0.description.contains("本机用量") && !result.1.description.contains("官方"), "source and comparison")
        let partial = LocalUsageTrend.combine(local: days, external: [:], now: now, isPartial: true)
        try check(DailyUsageChart.entries(local: partial, now: now).0.first?.1 == .missing, "missing day shown as zero")
        for (sample, date) in [(partial, now), (local, now + 1801), (local, now - 1), (local, now + 86_400)] {
            let blocked = UsageComparison.evaluate(local: sample, now: date)
            try check(blocked.0.value == .insufficient && blocked.1.value == .insufficient, "unreliable data compared")
        }
        let chart = DailyUsageChart(local: local, now: now)
        try check(chart.selectedTextForPreview == "\(keys[0])\n200 Token（今日）", "device label")
        chart.update(local: local, now: now + 86_400)
        try check(chart.selectedTextForPreview == "暂无每日数据", "stale day carried forward")
        chart.update(local: local, now: now)
        try check(chart.accessibilityLabel()?.contains("本机用量趋势图") == true, "device accessibility label")
    }
}
