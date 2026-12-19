import Foundation

/// 日志没有账号 ID。只允许按原始套餐和 7 天窗口的绝对重置秒严格匹配。
struct AccountUsageWindow: Hashable, Codable {
    let plan: String
    let reset: Int64

    init?(plan: String?, reset: Double?) {
        guard let plan = plan?.lowercased(), ["pro", "prolite", "plus"].contains(plan),
              let reset, let seconds = Int64(exactly: reset), seconds > 0 else { return nil }
        self.plan = plan
        self.reset = seconds
    }

    func isCurrent(at now: Date) -> Bool {
        let remaining = Double(reset) - now.timeIntervalSince1970
        return remaining > 0 && remaining <= 7 * 86_400
    }
}

struct AccountTodayEstimate: Equatable {
    let day: String
    let tokens: Double

    /// 只在当前账号额度、其它可选账号的摘要和本机扫描都可信时给出估算。
    /// 同一身份的重复登录在账号菜单中合并，不能当作另一个账号。
    static func resolve(usage: UsageData, source: AccountSource, managedCount: Int?,
                        rows: [AccountRowModel], quotaAt: Date?, scannedAt: Date?, now: Date,
                        verifiedWindows: (AccountUsageWindow) -> Set<AccountUsageWindow> = { [$0] }) -> Self? {
        func fresh(_ date: Date?, within limit: TimeInterval) -> Bool {
            guard let date else { return false }
            return (0...limit).contains(now.timeIntervalSince(date))
        }
        let day = LocalScanDay.key(now)
        guard let managedCount, usage.localSampleDay == day, usage.localStatus == .available,
              usage.tokensError == nil, fresh(scannedAt, within: UsageFreshness.staleSeconds),
              usage.quotaError == nil, usage.sevenDayError == nil, !usage.sevenDayUnavailable,
              fresh(quotaAt, within: QuotaOverview.staleAfter),
              let window = AccountUsageWindow(plan: usage.planType, reset: usage.sevenDay?.reset?.timeIntervalSince1970),
              window.isCurrent(at: now), let totals = usage.tokensToday?.accountTotals, !totals.isEmpty else { return nil }
        let windows = verifiedWindows(window)
        guard windows.contains(window) else { return nil }

        if managedCount == 0 {
            guard source == .cli else { return nil }
        } else {
            let selected = rows.filter(\.isCurrent)
            guard selected.count == 1, selected.first?.source == source, selected.first?.status == .ok,
                  rows.contains(where: { $0.source == .cli }) else { return nil }
            for row in rows where !row.isCurrent && !row.duplicatesCurrentIdentity {
                guard row.status == .ok, let summary = row.background, !summary.failed,
                      fresh(summary.fetchedAt, within: QuotaOverview.staleAfter),
                      let other = summary.usageWindow, other.isCurrent(at: now),
                      !windows.contains(other) else { return nil }
            }
        }
        let tokens = windows.reduce(0.0) { $0 + (totals[$1] ?? 0) }
        guard tokens.isFinite, tokens > 0 else { return nil }
        return Self(day: day, tokens: tokens)
    }

    /// 两边可能覆盖同一次请求。官方追平或超过估算时直接采用官方值。
    func preferred(on date: String, over snapshot: OfficialUsageSnapshot?) -> Double? {
        guard date == day, tokens > (snapshot?.days[date] ?? 0) else { return nil }
        return tokens
    }
}
