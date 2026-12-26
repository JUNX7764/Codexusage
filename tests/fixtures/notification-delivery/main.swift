import AppKit
import UserNotifications
import os

@MainActor
func runProbe() {
    let now = Date()
    let settings = FakeDefaults(suiteName: "IsolatedTest")!
    let center = UNUserNotificationCenter.current()
    let inbox = TiboAlertCenter(defaults: settings)
    inbox.connectNotifications()
    // 投递前确认应用绑定的是替身，防止在测试里意外触发系统权限请求。
    guard let service = center.delegate as? TiboNotifications else { fatalError("fake not registered") }
    var views = 0, opened = 0
    inbox.onView = { _ in views += 1 }
    inbox.onOpenExpiringCards = { opened += 1 }

    func present(_ i: Int, allowed: Bool, override: UNUserNotificationCenter? = nil) {
        let identifier = center.sent[i].identifier
        let sender = override ?? center
        let results = OSAllocatedUnfairLock(initialState: [UNNotificationPresentationOptions]())
        background {
            service.userNotificationCenter(sender, willPresent: UNNotification(identifier: identifier)) { options in
                results.withLock { $0.append(options) }
            }
        }
        precondition(results.withLock { $0 } == [allowed ? [.banner, .list] : []])
    }

    func click(_ i: Int, cancel: Bool = false) {
        let identifier = center.sent[i].identifier
        let result = OSAllocatedUnfairLock(initialState: 0)
        background {
            let response = UNNotificationResponse(notification: UNNotification(identifier: identifier),
                actionIdentifier: cancel ? UNNotificationDismissActionIdentifier : UNNotificationDefaultActionIdentifier)
            service.userNotificationCenter(center, didReceive: response) {
                result.withLock { $0 += 1 }
            }
        }
        precondition(result.withLock { $0 } == 1)
    }

    func event(_ key: String) -> TiboEvent {
        TiboEvent(id: key, type: "direct_reset", status: "announced", title: "识别测试",
            estimateLabel: nil, estimateFrom: now + 36000, estimateThrough: now + 57600,
            presentationStatus: nil, occurredAt: now, link: "")
    }
    let a = event("a"), b = event("b")
    inbox.ingest([a,b], now: now)
    inbox.ingest([b,a], now: now)
    precondition(center.settings.count == 1 && inbox.unread.count == 2)
    center.check(.notDetermined)
    precondition(center.decisions.count == 1)
    inbox.dismiss(inbox.unread.first(where: { $0.matches(a) })!.key)
    let grant = center.decisions.removeFirst()
    background { grant(true, nil) }
    precondition(center.sent.count == 1 && center.sent[0].identifier == "tibo." + inbox.unread[0].key)
    present(0, allowed: true)
    present(0, allowed: false, override: UNUserNotificationCenter())
    click(0, cancel: true)
    precondition(views == 0)
    click(0)
    precondition(views == 1)
    inbox.dismiss(inbox.unread[0].key)
    center.receive(0)
    present(0, allowed: false)
    click(0)
    precondition(views == 1 && center.removed.contains(center.sent[0].identifier))
    print("PASS Tibo batching, delayed authorization, read and late receipt, foreign center, click")

    let c = event("c"), d = event("d")
    inbox.ingest([c], now: now)
    center.check(.denied)
    precondition(center.decisions.isEmpty && center.sent.count == 1 && inbox.banner?.matches(c) == true)
    inbox.ingest([c,d], now: now)
    center.check(.provisional)
    precondition(center.sent.count == 2)
    center.receive(1, success: false)
    present(1, allowed: false)
    precondition(center.withdrawn.contains(center.sent[1].identifier))
    print("PASS denied keeps in-app alerts, provisional delivery, failed submission withdrawal")

    let cards = [ResetCard(expires: now + 3600, name: "", id: "card1", usable: true),
                 ResetCard(expires: now + 86400, name: "", id: "card2", usable: true)]
    func showCards(_ id: String?) {
        inbox.updateExpiringCards(identity: id, cards: id == nil ? [] : cards, now: now)
    }
    showCards("a"); showCards("a")
    precondition(center.settings.count == 1)
    showCards(nil)
    center.check(.authorized)
    precondition(center.sent.count == 2)
    showCards("a")
    center.check(.notDetermined)
    precondition(center.sent.count == 2 && center.decisions.isEmpty)
    showCards("a")
    center.check(.authorized)
    precondition(center.sent.count == 3 && center.sent[2].identifier.hasPrefix("reset-expiry.") &&
                 center.sent[2].content.title.hasPrefix("2 张"))
    present(2, allowed: true)
    center.receive(2)
    showCards("a")
    precondition(center.settings.isEmpty)
    click(2)
    precondition(opened == 1 && views == 1)
    showCards("b")
    present(2, allowed: false)
    click(2)
    precondition(opened == 1)
    center.check(.authorized)
    precondition(center.sent.count == 4)
    showCards(nil)
    center.receive(3)
    present(3, allowed: false)
    precondition(center.withdrawn.contains(center.sent[3].identifier))
    print("PASS 24h grouped expiry, permission status, no duplicate, switch and late completion")

    let disabled = FakeDefaults(suiteName: "IsolatedDisabled")!
    disabled.set(false, forKey: TiboAlertCenter.Option.system.defaultsKey)
    let quiet = TiboAlertCenter(defaults: disabled)
    quiet.connectNotifications()
    quiet.ingest([a], now: now)
    quiet.updateExpiringCards(identity: "a", cards: cards, now: now)
    precondition(center.settings.isEmpty && center.sent.count == 4 && quiet.bell != nil && quiet.banner != nil)
    print("PASS system preference leaves bell and banner enabled")
}

MainActor.assumeIsolated { runProbe() }
