import Foundation
import CryptoKit

/// 仅在已有权限时投递。调用和回调都在主线程，离线回归不接触系统通知中心。
@MainActor
protocol ResetExpiryDelivery: AnyObject {
    func checkExpiryPermission(_ done: @escaping @MainActor @Sendable (Bool) -> Void)
    func postExpiry(id: String, count: Int, first: Date, done: @escaping @MainActor @Sendable (Bool) -> Void)
    func withdrawNotification(id: String)
}

@MainActor
final class ResetExpiryNotifications {
    nonisolated static let prefix = "reset-expiry."
    private static let key = "resetExpiry.history.v1"
    private typealias Cards = [String: Date]

    private struct Notice: Codable, Equatable {
        let id: String
        let cards: Cards
    }

    private struct History: Codable, Equatable {
        var sent: Cards = [:]
        var active: Notice?
    }

    private let defaults: UserDefaults
    private weak var delivery: ResetExpiryDelivery?
    private var history: History
    private var verified: Cards = [:]
    private var checking: Notice?
    private var pendingOpen: String?
    var onOpen: (() -> Void)?

    init(defaults: UserDefaults, delivery: ResetExpiryDelivery) {
        self.defaults = defaults
        self.delivery = delivery
        history = defaults.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode(History.self, from: $0)
        } ?? History()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: Self.key) }
    }

    private static func expiring(_ cards: [ResetCard], identity: String?, now: Date) -> Cards {
        guard let identity, !identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [:] }
        var result: Cards = [:]
        for card in cards where card.usable && card.expires > now && card.expires <= now + ResetExpiryHint.urgentThreshold {
            guard let id = card.id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { continue }
            let key = "\(identity.utf8.count):\(identity)\(id.utf8.count):\(id)\(card.expires.timeIntervalSince1970.bitPattern)"
            result[Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()] = card.expires
        }
        return result
    }

    func update(identity: String?, cards: [ResetCard], now: Date) {
        verified = Self.expiring(cards, identity: identity, now: now)
        let old = history
        history.sent = history.sent.filter { $0.value > now }
        if let active = history.active, !matches(active.id, now: now) {
            delivery?.withdrawNotification(id: active.id)
            history.active = nil
        }
        if history != old { save() }

        if let pendingOpen {
            self.pendingOpen = nil
            if matches(pendingOpen, now: now) { onOpen?() }
        }
        guard checking?.cards != verified else { return }
        checking = nil
        // 只有新增临期卡才触发通知。合并时保留先前那张更早的到期时间。
        let fresh = verified.filter { history.sent[$0.key] == nil }
        guard !fresh.isEmpty, let first = verified.values.min(), let delivery else { return }
        let notice = Notice(id: Self.prefix + UUID().uuidString, cards: verified)
        checking = notice
        delivery.checkExpiryPermission { [weak self] allowed in
            guard let self, self.checking?.id == notice.id else { return }
            self.checking = nil
            guard allowed, first > Date() else { return }
            self.submit(notice, first: first)
        }
    }

    private func submit(_ notice: Notice, first: Date) {
        guard let delivery else { return }
        if let old = history.active { delivery.withdrawNotification(id: old.id) }
        // 提交期间也可能刷新或切换账号。先占用去重键，失败时撤回该批次。
        let added = notice.cards.keys.filter { history.sent[$0] == nil }
        history.active = notice
        history.sent.merge(notice.cards) { _, new in new }
        save()
        delivery.postExpiry(id: notice.id, count: notice.cards.count, first: first) { [weak self] success in
            guard let self else { return }
            if !success {
                for key in added { self.history.sent.removeValue(forKey: key) }
            }
            if !success || !self.matches(notice.id) {
                self.delivery?.withdrawNotification(id: notice.id)
                if self.history.active?.id == notice.id { self.history.active = nil }
                self.save()
            }
        }
    }

    func matches(_ id: String, now: Date = Date()) -> Bool {
        guard let active = history.active, active.id == id, !active.cards.isEmpty else { return false }
        return active.cards.allSatisfy { verified[$0.key] != nil && $0.value > now }
    }

    func open(_ id: String) {
        if matches(id) {
            onOpen?()
        } else if history.active?.id == id && verified.isEmpty {
            // 从通知冷启动时等待第一份明细。核验失败、切号和关闭通知都会使点击失效。
            pendingOpen = id
        }
    }
}

enum ResetExpiryRegression {
    private final class Defaults: UserDefaults {
        var saved: Data?
        override func data(forKey key: String) -> Data? { saved }
        override func set(_ value: Any?, forKey key: String) { saved = value as? Data }
    }

    private final class Delivery: ResetExpiryDelivery {
        var checks: [@MainActor @Sendable (Bool) -> Void] = []
        var posts: [(id: String, count: Int, first: Date, done: @MainActor @Sendable (Bool) -> Void)] = []
        var removed: [String] = []
        func checkExpiryPermission(_ done: @escaping @MainActor @Sendable (Bool) -> Void) { checks.append(done) }
        func postExpiry(id: String, count: Int, first: Date, done: @escaping @MainActor @Sendable (Bool) -> Void) {
            posts.append((id, count, first, done))
        }
        func withdrawNotification(id: String) { removed.append(id) }
    }

    @MainActor static func run() throws {
        func expect(_ ok: Bool, _ context: String) throws {
            if !ok { throw TiboAlertRegression.Failure(description: "Reset expiry: " + context) }
        }
        let now = Date()
        let defaults = Defaults(suiteName: "ResetExpiryRegression.\(UUID().uuidString)")!
        let sender = Delivery()
        var alerts = ResetExpiryNotifications(defaults: defaults, delivery: sender)
        let account = "account:sample-private"
        let first = ResetCard(expires: now + 3600, name: "secret-name", id: "secret-id", usable: true)
        let last = ResetCard(expires: now + 86_400, name: "", id: "last", usable: true)
        let cards = [last, first, first, ResetCard(expires: now, name: "", id: "expired", usable: true),
                     ResetCard(expires: now + 86_401, name: "", id: "later", usable: true),
                     ResetCard(expires: now + 5, name: "", id: "invalid"),
                     ResetCard(expires: now + 5, name: "", id: " ", usable: true)]
        alerts.update(identity: " ", cards: cards, now: now)
        try expect(sender.checks.isEmpty, "unknown account")
        alerts.update(identity: account, cards: cards, now: now)
        alerts.update(identity: account, cards: cards.reversed(), now: now)
        try expect(sender.checks.count == 1, "concurrent checks")
        alerts.update(identity: nil, cards: [], now: now)
        sender.checks.removeFirst()(true)
        alerts.update(identity: account, cards: cards, now: now)
        sender.checks.popLast()?(false)
        try expect(sender.posts.isEmpty && defaults.saved == nil, "cancelled or denied permission")
        alerts.update(identity: account, cards: cards, now: now)
        sender.checks.popLast()?(true)
        try expect(sender.posts.count == 1 && sender.posts[0].count == 2 && sender.posts[0].first == first.expires,
                   "24h boundary, usable cards and grouping")
        let post = sender.posts[0]
        post.done(true)
        let saved = String(decoding: defaults.saved ?? Data(), as: UTF8.self)
        try expect(!saved.isEmpty && !saved.contains(account) && !saved.contains("secret-"), "private metadata")
        alerts = ResetExpiryNotifications(defaults: defaults, delivery: sender)
        var opens = 0
        alerts.onOpen = { opens += 1 }
        alerts.open(post.id)
        try expect(opens == 0, "relaunch requires verification")
        alerts.update(identity: account, cards: cards, now: now)
        try expect(opens == 1, "deferred click after relaunch")
        alerts.open(post.id)
        try expect(sender.checks.isEmpty && opens == 2 && !alerts.matches(post.id, now: first.expires),
                   "relaunch deduplication, click and expiry")
        alerts.update(identity: "account:second", cards: cards, now: now)
        alerts.open(post.id)
        try expect(sender.removed == [post.id] && sender.checks.count == 1 && opens == 2, "account isolation")
        sender.checks.removeFirst()(true)
        sender.posts.last?.done(false)
        alerts.update(identity: "account:second", cards: cards, now: now)
        sender.checks.popLast()?(true)
        try expect(sender.posts.count == 3, "retry failed submission")
        alerts.update(identity: nil, cards: [], now: now)
        sender.posts.last?.done(true)
        let late = sender.posts[2].id
        try expect(sender.removed.suffix(2) == [late, late], "late submission")
        alerts.update(identity: account, cards: [first, last], now: now)
        try expect(sender.checks.isEmpty, "switch must not clear history")
        var extended = first
        extended.expires.addTimeInterval(300)
        alerts.update(identity: account, cards: [extended, last], now: now)
        sender.checks.popLast()?(true)
        try expect(sender.posts.count == 4 && sender.posts.last?.count == 2 &&
                   sender.posts.last?.first == extended.expires, "changed expiry and current count")
        sender.posts.last?.done(true)
        let additional = ResetCard(expires: now + 70_000, name: "", id: "new", usable: true)
        alerts.update(identity: account, cards: [extended, additional, last], now: now)
        sender.checks.popLast()?(true)
        try expect(sender.posts.last?.count == 3 && sender.posts.last?.first == extended.expires, "earliest across batches")
        sender.posts.last?.done(false)
        alerts.update(identity: account, cards: [extended, last], now: now)
        try expect(sender.checks.isEmpty, "failed batch must keep earlier deduplication")
        alerts.update(identity: nil, cards: [], now: last.expires)
        let cleaned = try JSONSerialization.jsonObject(with: defaults.saved ?? Data()) as? [String: Any]
        try expect((cleaned?["sent"] as? [String: Any])?.isEmpty == true && cleaned?["active"] == nil, "prune")
    }
}
