import AppKit

/// The feed is public. One inbox per installation, independent of account switches.
final class TiboAlertCenter: NSObject {
    enum Option: String, CaseIterable {
        case system, bell, banner, oneHour

        var title: String {
            switch self {
            case .system: return "系统通知"
            case .bell: return "菜单栏未读提醒"
            case .banner: return "面板顶部提醒"
            case .oneHour: return "提前 1 小时提醒"
            }
        }
        var defaultsKey: String { "tiboAlert.\(rawValue)" }
    }

    private static let stateKey = "tiboAlert.inbox.v1"
    private let defaults: UserDefaults?
    private var options: Set<Option>
    private var state: TiboAlertState
    private var notifications: TiboNotifications?
    private let demo: Bool
    var onChange: (() -> Void)?
    var onView: ((TiboAlert) -> Void)?
    var onOpenExpiringCards: (() -> Void)?
    var unread: [TiboAlert] { state.unread }
    var confirmedResetPosts: [Date] { state.confirmedResetPosts }
    private var prominent: TiboAlert? { unread.first(where: \.isProminent) }
    var banner: TiboAlert? { options.contains(.banner) ? prominent : nil }
    var bell: TiboAlert? { options.contains(.bell) ? prominent : nil }

    init(defaults: UserDefaults?, demo: Bool = false) {
        self.defaults = defaults
        self.demo = demo
        options = Set(Option.allCases.filter {
            defaults?.object(forKey: $0.defaultsKey) as? Bool ?? ($0 != .oneHour)
        })
        state = defaults?.data(forKey: Self.stateKey).flatMap {
            try? JSONDecoder().decode(TiboAlertState.self, from: $0)
        } ?? TiboAlertState()
        super.init()
    }

    func connectNotifications() {
        notifications = TiboNotifications { [weak self] key in self?.view(key) }
        notifications?.isCurrentTibo = { [weak self] key in
            guard let self, self.options.contains(.system) else { return false }
            return self.unread.contains { $0.key == key && $0.expires > Date() }
        }
        if let defaults, !demo, let notifications {
            let expiry = ResetExpiryNotifications(defaults: defaults, delivery: notifications)
            expiry.onOpen = { [weak self] in self?.onOpenExpiringCards?() }
            notifications.expiry = expiry
            if !options.contains(.system) { updateExpiringCards(identity: nil, cards: [], now: Date()) }
        }
        expire()
    }

    func updateExpiringCards(identity: String?, cards: [ResetCard], now: Date) {
        notifications?.expiry?.update(identity: options.contains(.system) ? identity : nil, cards: cards, now: now)
    }

    // Always ingest the successful snapshot, including a reused 304, for the one-hour option.
    func ingest(_ events: [TiboEvent], now: Date) {
        let previous = state
        let new = state.ingest(events, now: now, oneHour: options.contains(.oneHour))
        if options.isDisjoint(with: [.system, .bell, .banner]) {
            for alert in new { state.markRead(alert.key) }
        }
        saveChanges(from: previous)
        if options.contains(.system) {
            for alert in new where unread.contains(alert) {
                notifications?.deliver(alert, demo: demo)
            }
        }
    }

    func expire(now: Date = Date()) {
        guard !unread.isEmpty else { return }
        let previous = state
        state.expire(now: now)
        saveChanges(from: previous)
    }

    private func saveChanges(from previous: TiboAlertState) {
        guard state != previous else { return }
        if let defaults, let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: Self.stateKey)
        }
        for old in previous.unread where !unread.contains(where: { $0.key == old.key }) {
            notifications?.remove(old.key)
        }
        if unread != previous.unread { onChange?() }
    }

    func dismiss(_ key: String) {
        let previous = state
        state.markRead(key)
        saveChanges(from: previous)
    }

    func view(_ key: String) {
        expire()
        guard let alert = unread.first(where: { $0.key == key }) else { return }
        onView?(alert)
    }

    func settingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for option in Option.allCases {
            let item = NSMenuItem(title: option.title, action: #selector(toggle(_:)), keyEquivalent: "")
            item.target = self
            if option == .system { item.toolTip = "同时控制 Tibo 动态和当前账号的重置卡到期通知" }
            item.representedObject = option
            item.state = options.contains(option) ? .on : .off
            menu.addItem(item)
        }
        // Keep an in-app way to read the alert even with both the banner and card hidden.
        if let alert = prominent ?? unread.first {
            menu.addItem(.separator())
            let item = NSMenuItem(title: "查看未读动态（\(unread.count)）", action: #selector(viewFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = alert.key
            menu.addItem(item)
        }
        return menu
    }

    @objc private func viewFromMenu(_ sender: NSMenuItem) {
        if let key = sender.representedObject as? String { view(key) }
    }

    @objc private func toggle(_ sender: NSMenuItem) {
        guard let option = sender.representedObject as? Option else { return }
        let enabled = !options.contains(option)
        if enabled { options.insert(option) } else { options.remove(option) }
        defaults?.set(enabled, forKey: option.defaultsKey)
        sender.state = enabled ? .on : .off
        if option == .system {
            if enabled { notifications?.authorize() }
            else {
                for alert in unread { notifications?.remove(alert.key) }
                updateExpiringCards(identity: nil, cards: [], now: Date())
            }
        }
        onChange?()
    }
}
