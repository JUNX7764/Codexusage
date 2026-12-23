import Foundation

enum AccountUsageRegression {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run() throws {
        func expect(_ ok: Bool, _ message: String) throws {
            if !ok { throw Failure(description: "Account usage: \(message)") }
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day = LocalScanDay.key(now), reset = now + 86_400
        let managed = AccountSource.managed("fixture")
        let week = QuotaWindow(usedPercent: 30, reset: reset)
        let pro = AccountUsageWindow(plan: "prolite", reset: reset.timeIntervalSince1970)!
        let plus = AccountUsageWindow(plan: "plus", reset: reset.timeIntervalSince1970)!
        var usage = UsageData()
        usage.localSampleDay = day
        usage.localStatus = .available
        usage.tokensToday = TokenScanner.Stats(total: 999, accountTotals: [pro: 300, plus: 40])
        usage.sevenDay = week
        usage.planType = "PROLITE"

        func row(_ source: AccountSource, background plan: String? = nil) -> AccountRowModel {
            let summary = plan.map { AccountSummary(QuotaData(sevenDay: week, planType: $0), now: now) }
            return AccountRowModel(source: source, title: "same name", tag: nil, isCurrent: plan == nil,
                                   remaining5h: nil, remaining7d: 70, status: .ok, background: summary)
        }
        let proRows = [row(.cli), row(managed, background: "plus")]
        let plusRows = [row(.cli, background: "prolite"), row(managed)]
        func resolve(_ rows: [AccountRowModel], source: AccountSource = .cli, count: Int? = 1,
                     quotaAt: Date = now, scannedAt: Date = now) -> AccountTodayEstimate? {
            AccountTodayEstimate.resolve(usage: usage, source: source, managedCount: count, rows: rows,
                                         quotaAt: quotaAt, scannedAt: scannedAt, now: now)
        }

        // 两个账号显示名称和周重置秒完全相同。切换后仍复用同一份设备扫描。
        let estimate = AccountTodayEstimate(day: day, tokens: 300)
        try expect(resolve(proRows) == estimate && resolve(proRows, source: managed) == nil, "initial or mismatched source")
        AccountIsolation.clear(&usage)
        try expect(resolve(plusRows, source: managed) == nil, "old estimate during switch")
        usage.sevenDay = week
        usage.planType = "plus"
        try expect(resolve(plusRows, source: managed)?.tokens == 40, "Plus received Pro usage")
        var unauthorized = plusRows
        unauthorized[1].status = .needsReauth
        try expect(resolve(unauthorized, source: managed) == nil && resolve([plusRows[1]], source: managed) == nil,
                   "unverified selected account or missing CLI row")
        var duplicate = [row(.cli, background: "plus"), row(managed)]
        try expect(resolve(duplicate, source: managed) == nil, "ambiguous Plus accounts")
        duplicate[0].duplicatesCurrentIdentity = true
        try expect(resolve(duplicate, source: managed)?.tokens == 40, "same identity counted as another account")
        usage.planType = "prolite"
        try expect(resolve(proRows) == estimate, "switch back to Pro")

        var peer = proRows[1]
        peer.status = .needsReauth
        try expect(resolve([proRows[0], peer]) == nil, "unverified peer")
        peer = proRows[1]
        peer.background?.fetchedAt = now - QuotaOverview.staleAfter - 1
        try expect(resolve([proRows[0], peer]) == nil && resolve(proRows, count: nil) == nil, "stale or unknown peer")
        try expect(resolve(proRows, quotaAt: now - QuotaOverview.staleAfter - 1) == nil &&
                   resolve(proRows, scannedAt: now - UsageFreshness.staleSeconds - 1) == nil, "stale quota or scan")
        usage.sevenDay?.reset = reset + 1
        try expect(resolve(proRows) == nil, "rounded reset second")
        usage.sevenDay = week
        usage.localSampleDay = LocalScanDay.key(now - 86_400)
        try expect(resolve(proRows) == nil, "previous day leaked into today")
        usage.localSampleDay = day
        usage.tokensError = "fixture"
        try expect(resolve(proRows) == nil, "failed scan")
        usage.tokensError = nil
        usage.quotaError = "fixture"
        try expect(resolve(proRows) == nil, "failed quota")
        usage.quotaError = nil
        usage.tokensToday?.accountTotals[pro] = nil
        try expect(resolve(proRows) == nil && resolve([], count: 0) == nil, "fell back to Plus or whole device")

        func preferred(_ official: Double) -> Double? {
            let snapshot = OfficialUsageSnapshot(lifetime: nil, days: [day: official], fetchedAt: now)
            return estimate.preferred(on: day, over: snapshot)
        }
        try expect(estimate.preferred(on: day, over: nil) == 300 && preferred(20) == 300 &&
                   preferred(300) == nil && preferred(350) == nil, "official data must replace, never add to, the estimate")
        try expect(estimate.preferred(on: LocalScanDay.key(now + 86_400), over: nil) == nil, "expired estimate")
        try checkOwners(at: Calendar.current.startOfDay(for: now) + 43_200)
    }

    private static func checkOwners(at now: Date) throws {
        let defaults = FixtureDefaults(suiteName: "OwnerRegression.\(UUID().uuidString)")!
        let first = AccountUsageWindow(plan: "pro", reset: now.timeIntervalSince1970 + 60)!
        let second = AccountUsageWindow(plan: "pro", reset: now.timeIntervalSince1970 + 172_800)!
        let third = AccountUsageWindow(plan: "pro", reset: now.timeIntervalSince1970 + 259_200)!
        let plus = AccountUsageWindow(plan: "plus", reset: Double(second.reset))!
        let later = now + 120
        var owners = AccountWindowOwners(defaults: defaults)
        owners.observe(window: first, owner: "A", now: now)
        owners.observe(window: first, owner: "A", now: now)
        guard defaults.writes == 1, owners.windows(for: "A", current: second, now: later).isEmpty,
              owners.windows(for: "A", current: first, now: later).isEmpty else {
            throw Failure(description: "repeated write or unconfirmed current window")
        }
        owners.observe(window: second, owner: "A", now: later)
        owners.observe(window: plus, owner: "A", now: later)
        owners = AccountWindowOwners(defaults: defaults)
        guard owners.windows(for: "A", current: second, now: later) == [first, second],
              owners.windows(for: "B", current: second, now: later).isEmpty else {
            throw Failure(description: "same-day rollover mixed accounts or plans")
        }
        owners.observe(window: second, owner: "B", now: later)
        owners = AccountWindowOwners(defaults: defaults)
        owners.observe(window: second, owner: "A", now: later)
        owners.observe(window: third, owner: "A", now: later)
        guard owners.windows(for: "A", current: second, now: later).isEmpty,
              owners.windows(for: "B", current: second, now: later).isEmpty,
              owners.windows(for: "A", current: third, now: later) == [first, third] else {
            throw Failure(description: "conflicting window reused after restart")
        }
        let tomorrow = now + 86_400
        guard owners.windows(for: "A", current: third, now: tomorrow).isEmpty, defaults.values.isEmpty else {
            throw Failure(description: "old owner ledger survived day change")
        }
        owners.observe(window: second, owner: "B", now: tomorrow)
        guard owners.windows(for: "B", current: second, now: tomorrow) == [second] else {
            throw Failure(description: "old conflict carried forward")
        }
    }

    private final class FixtureDefaults: UserDefaults {
        var values: [String: Data] = [:]
        var writes = 0
        override func data(forKey key: String) -> Data? { values[key] }
        override func set(_ value: Any?, forKey key: String) { values[key] = value as? Data; writes += 1 }
        override func removeObject(forKey key: String) { values[key] = nil }
    }
}
