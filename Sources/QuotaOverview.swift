import Foundation

/// 进度条填充和参考刻度都采用剩余口径。仅用官方截止时间，不猜下一轮起点。
enum QuotaPace {
    case fiveHour, sevenDay

    private var duration: TimeInterval { self == .fiveHour ? 18_000 : 604_800 }
    var divisions: Int { self == .fiveHour ? 5 : 7 }

    /// 按完整窗口的标准速度折算余量。重置时间只影响进度差，不截断节余。
    func allowance(usedPercent: Double?) -> String? {
        guard let used = usedPercent, (0...100).contains(used) else { return nil }
        if used == 100 { return "本轮额度已用完" }
        return "还可用 " + Self.timeText(duration * (100 - used) / 100)
    }

    private static func timeText(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "不足 1 分钟" }
        let minutes = Int((seconds / 60).rounded())
        if minutes >= 1_440 {
            let hours = Int((seconds / 3_600).rounded())
            let rest = hours % 24
            return "\(hours / 24) 天" + (rest == 0 ? "" : " \(rest) 小时")
        }
        if minutes >= 360 { return "\(Int((seconds / 3_600).rounded())) 小时" }
        if minutes < 60 { return "\(minutes) 分钟" }
        let rest = minutes % 60
        return "\(minutes / 60) 小时" + (rest == 0 ? "" : " \(rest) 分")
    }

    func fraction(reset: Date?, now: Date, fresh: Bool) -> Double? {
        guard fresh, let seconds = reset?.timeIntervalSince(now), seconds > 0 else { return nil }
        guard seconds <= duration else { return nil }
        // 千分之一小于一个显示点，避免同一轮刷新不同回调反复重建整张卡。
        return (seconds / duration * 1000).rounded() / 1000
    }
}

enum QuotaOverview {
    static let staleAfter: TimeInterval = 600

    struct ResetPresentation: Equatable {
        enum Phase: Equatable {
            case scheduled
            case approaching
            case elapsed
        }

        let phase: Phase
        let text: String
        let originalTime: String
    }

    struct Comparison: Equatable {
        let remaining: Int
        let fraction: Double
        var reference: Int { Int((fraction * 100).rounded()) }
        var difference: Int { remaining - reference }

        let allowance: String?

        var detail: String? {
            guard let allowance else { return nil }
            let status = difference == 0 ? "进度正常"
                : difference > 0 ? "节余 \(difference)%" : "超前消耗 \(-difference)%"
            return allowance + " · " + status
        }
    }

    static func resetText(_ reset: Date?, now: Date) -> String {
        guard let reset else { return "时间未知" }
        return reset > now ? Fmt.quotaReset(reset) + " 重置" : "等待重置确认"
    }

    static func resetPresentation(_ reset: Date?, now: Date, fresh: Bool = true,
                                  calendar: Calendar = .autoupdatingCurrent) -> ResetPresentation? {
        guard let reset else { return nil }
        let remaining = reset.timeIntervalSince(now)
        guard remaining.isFinite else { return nil }
        let dateAndTime = Fmt.quotaReset(reset).replacingOccurrences(of: "-", with: "/")
        let originalTime = dateAndTime + " 重置"
        if remaining <= 0 {
            return .init(phase: .elapsed, text: "已到重置时间", originalTime: originalTime)
        }
        let displayTime: String
        if calendar.isDate(reset, inSameDayAs: now) {
            displayTime = "今天 \(Fmt.time(reset))"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                  calendar.isDate(reset, inSameDayAs: tomorrow) {
            displayTime = "明天 \(Fmt.time(reset))"
        } else {
            displayTime = dateAndTime
        }
        if fresh && remaining <= 3_600 {
            let minutes = Int(ceil(remaining / 60))
            let interval = minutes == 60 ? "1 小时后重置" : "\(minutes) 分钟后重置"
            return .init(phase: .approaching, text: "\(interval) · \(displayTime)", originalTime: originalTime)
        }
        return .init(phase: .scheduled, text: displayTime + " 重置", originalTime: originalTime)
    }

    static func comparison(for quota: UsagePanelModel.Quota) -> Comparison? {
        guard let remaining = quota.remaining, (0...100).contains(remaining),
              let fraction = quota.markerFraction,
              quota.resetPresentation?.phase != .elapsed,
              !quota.notices.contains(where: { $0.level != .info }) else { return nil }
        return Comparison(remaining: remaining, fraction: fraction, allowance: quota.allowance)
    }

    static func build(rows: [AccountRowModel], live: [UsagePanelModel.Quota], liveCount: Int?,
                      now: Date, pending: (AccountSource) -> Bool = { _ in false }) -> [UsagePanelModel.QuotaAccount] {
        // 账号菜单允许切换凭据来源，同一身份在概览只列一次。保留选中但尚未登录的 CLI 入口。
        let accounts = rows.filter { $0.isCurrent || ($0.status != .unavailable && !$0.duplicatesCurrentIdentity) }
        guard accounts.count > 1 else { return [] }
        return accounts.map { row in
            var item = UsagePanelModel.QuotaAccount(source: row.source, title: row.title,
                isCurrent: row.isCurrent, cardsText: "重置卡 未知", statusText: nil, quotas: [])
            if row.status == .needsReauth {
                item.statusText = "需重新登录"
            } else if row.isCurrent {
                item.quotas = live
                if let liveCount { item.cardsText = "重置卡 \(liveCount) 张" }
            } else if row.status == .failed {
                item.statusText = "额度查询失败"
            } else if row.status == .ok, let summary = row.background {
                let stale = CodexFreshness.isStale(lastSuccess: summary.fetchedAt,
                    hasData: true, now: now, after: staleAfter)
                item.plan = summary.planType
                if stale {
                    item.statusText = "额度已过期"
                } else if let count = summary.resetCredits, !pending(row.source) {
                    item.cardsText = "重置卡 \(count) 张"
                }
                func append(_ title: String, _ used: Double?, _ reset: Date?, _ kind: QuotaPace?) {
                    guard let remaining = Fmt.remaining(used) else { return }
                    item.quotas.append(.init(title: title, resetText: resetText(reset, now: now),
                        remaining: remaining, notices: [], pace: kind?.fraction(reset: reset, now: now, fresh: !stale),
                        resetPresentation: resetPresentation(reset, now: now, fresh: !stale),
                        allowance: kind?.allowance(usedPercent: used), kind: kind))
                }
                append("5 小时窗口", summary.used5h, summary.reset5h, .fiveHour)
                append("7 天窗口", summary.used7d, summary.reset7d, .sevenDay)
                if let other = summary.otherWindow {
                    append(other.title, other.usedPercent, other.reset, nil)
                }
            } else {
                item.statusText = "加载中…"
            }
            return item
        }
    }
}
