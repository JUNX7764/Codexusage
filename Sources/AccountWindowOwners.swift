import Foundation

/// 与主线程的额度摘要同步更新。owner 仅接收 QuotaCycleCoordinator.accountKey 生成的摘要。
final class AccountWindowOwners {
    private enum Claim: Codable, Equatable {
        case owner(String)
        case conflict
    }
    private struct Ledger: Codable {
        let day: String
        var claims: [AccountUsageWindow: Claim] = [:]
    }
    private static let key = "accountUsage.windowOwners.v1"
    private let defaults: UserDefaults?
    private var ledger: Ledger

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        ledger = defaults?.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode(Ledger.self, from: $0)
        } ?? Ledger(day: "")
    }

    private func checkDay(_ now: Date) {
        let day = LocalScanDay.key(now)
        guard ledger.day != day else { return }
        if !ledger.claims.isEmpty { defaults?.removeObject(forKey: Self.key) }
        ledger = Ledger(day: day)
    }

    func observe(window: AccountUsageWindow, owner: String, now: Date) {
        checkDay(now)
        guard !owner.isEmpty, window.isCurrent(at: now) else { return }
        let previous = ledger.claims[window]
        // 当天一旦观察到不同账号共用该窗口，后续刷新、移除或重新登录都不能解除冲突。
        guard previous != .conflict, previous != .owner(owner) else { return }
        ledger.claims[window] = previous == nil ? .owner(owner) : .conflict
        if let defaults, let data = try? JSONEncoder().encode(ledger) {
            defaults.set(data, forKey: Self.key)
        }
    }

    func windows(for owner: String, current: AccountUsageWindow, now: Date) -> Set<AccountUsageWindow> {
        checkDay(now)
        guard !owner.isEmpty, current.isCurrent(at: now), ledger.claims[current] == .owner(owner) else { return [] }
        // 同日用卡或自然重置后，旧窗口可能已过期，仍保留当天已经确认的用量。
        return Set(ledger.claims.compactMap { window, claim in
            window.plan == current.plan && claim == .owner(owner) ? window : nil
        })
    }
}
