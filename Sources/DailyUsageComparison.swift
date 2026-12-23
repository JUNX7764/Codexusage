import Foundation

/// 每日读数和比较所用的纯数据；缺失、补值和零活动保持不同语义。
enum DailyUsageEntry: Equatable {
    case reported(Double), inferredZero, scanned(Double), missing
}

enum DailyUsageComparison {
    struct Reading: Equatable {
        let date: String
        let entry: DailyUsageEntry
        let isToday: Bool
    }

    static func reading(date: String, entry: DailyUsageEntry, today: String?) -> Reading {
        Reading(date: date, entry: entry, isToday: date == today)
    }

    static func comparableAmount(_ reading: Reading) -> Double? {
        guard !reading.isToday else { return nil }
        switch reading.entry {
        case .reported(let value): return value.isFinite && value >= 0 ? value : nil
        case .inferredZero: return 0
        case .scanned, .missing: return nil
        }
    }

    static func difference(from baseline: Reading, to current: Reading) -> Double? {
        guard let base = comparableAmount(baseline), let value = comparableAmount(current) else { return nil }
        return value - base
    }
}
