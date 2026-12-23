import Foundation

/// 本机表格和趋势图共用一轮扫描。只合并 Codex 与外部来源，不按账号筛选或补入官方值。
struct LocalUsageTrend: Equatable {
    let days: [String: Double]
    let sampledAt: Date
    let sampleDay: String
    let isPartial: Bool

    static func combine(local: [String: Double], external: [String: Double],
                        now: Date, isPartial: Bool) -> Self {
        var days: [String: Double] = [:]
        for key in dateKeys(ending: now, count: 30) {
            // 不完整扫描没有记录时保留缺失，不能把读取失败解释成当天用量为 0。
            if isPartial && local[key] == nil && external[key] == nil { continue }
            days[key] = (local[key] ?? 0) + (external[key] ?? 0)
        }
        return Self(days: days, sampledAt: now, sampleDay: LocalScanDay.key(now), isPartial: isPartial)
    }

    func total(last count: Int) -> Double? {
        guard (1...30).contains(count) else { return nil }
        // 按连续自然日取值。缺一天时不能向前多取一天凑足数量。
        let keys = Self.dateKeys(ending: sampledAt, count: count)
        guard keys.first == sampleDay, keys.count == count else { return nil }
        var total = 0.0
        for key in keys {
            guard let value = days[key] else { return nil }
            total += value
        }
        return total
    }

    /// 第一项为本机今天，随后按本地日历逆序，夏令时切换时仍以自然日为单位。
    static func dateKeys(ending now: Date, count: Int) -> [String] {
        guard count > 0 else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return (0..<count).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: now) else { return nil }
            return LocalScanDay.key(date, timeZone: calendar.timeZone)
        }
    }
}
