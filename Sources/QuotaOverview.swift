import Foundation

/// 进度条填充和参考刻度都采用剩余口径。仅用官方截止时间，不猜下一轮起点。
enum QuotaPace {
    case fiveHour, sevenDay

    func fraction(reset: Date?, now: Date, fresh: Bool) -> Double? {
        guard fresh, let seconds = reset?.timeIntervalSince(now), seconds > 0 else { return nil }
        let duration: TimeInterval = self == .fiveHour ? 18_000 : 604_800
        guard seconds <= duration else { return nil }
        // 千分之一小于一个显示点，避免同一轮刷新不同回调反复重建整张卡。
        return (seconds / duration * 1000).rounded() / 1000
    }
}

enum QuotaOverview {
    static let staleAfter: TimeInterval = 600

    static func resetText(_ reset: Date?, now: Date) -> String {
        guard let reset else { return "重置时间未知" }
        return reset > now ? Fmt.quotaReset(reset) + " 重置" : "等待重置确认"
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
                if stale {
                    item.statusText = "额度已过期"
                } else if let count = summary.resetCredits, !pending(row.source) {
                    item.cardsText = "重置卡 \(count) 张"
                }
                func append(_ title: String, _ remaining: Int?, _ reset: Date?, _ kind: QuotaPace?) {
                    guard let remaining else { return }
                    item.quotas.append(.init(title: title, resetText: resetText(reset, now: now),
                        remaining: remaining, notices: [], pace: kind?.fraction(reset: reset, now: now, fresh: !stale)))
                }
                append("5 小时窗口", summary.remaining5h, summary.reset5h, .fiveHour)
                append("7 天窗口", summary.remaining7d, summary.reset7d, .sevenDay)
                if let other = summary.otherWindow {
                    append(other.title, summary.otherRemaining, other.reset, nil)
                }
            } else {
                item.statusText = "加载中…"
            }
            return item
        }
    }
}
