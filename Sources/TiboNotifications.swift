import Foundation
import UserNotifications

/// 全应用共用一个通知代理。Tibo 未读动态和账号重置卡使用不同标识和去重状态。
final class TiboNotifications: NSObject, UNUserNotificationCenterDelegate, ResetExpiryDelivery {
    var expiry: ResetExpiryNotifications?
    private static let prefix = "tibo."
    private let center: UNUserNotificationCenter?
    private let onOpen: (String) -> Void
    private var checkingPermission = false
    private var waiting: [String: (alert: TiboAlert, demo: Bool)] = [:]

    init(onOpen: @escaping (String) -> Void) {
        self.onOpen = onOpen
        // 裸可执行文件不能注册 UNUserNotificationCenter，保留应用内提醒。
        center = Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
        super.init()
        center?.delegate = self
    }

    func authorize() {
        guard let center, !checkingPermission else { return }
        checkingPermission = true
        center.getNotificationSettings { [weak self] settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert]) { granted, error in
                    self?.finishAuthorization(granted && error == nil)
                }
            case .authorized, .provisional:
                self?.finishAuthorization(true)
            case .denied:
                self?.finishAuthorization(false)
            @unknown default:
                self?.finishAuthorization(false)
            }
        }
    }

    func deliver(_ alert: TiboAlert, demo: Bool) {
        guard center != nil else {
            if demo { Self.trace("authorization=unavailable") }
            return
        }
        waiting[alert.key] = (alert, demo)
        if demo { Self.trace("authorization=checking") }
        authorize()
    }

    // 同一轮权限判断只发起一次申请。用户在授权期间已读的消息已从 waiting 移除。
    private func finishAuthorization(_ granted: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let center = self.center else { return }
            self.checkingPermission = false
            let batch = self.waiting
            self.waiting.removeAll()
            for (alert, demo) in batch.values {
                if demo { Self.trace(granted ? "authorization=granted" : "authorization=denied") }
                guard granted else { continue }
                let content = UNMutableNotificationContent()
                content.title = (demo ? "【模拟】" : "") + alert.title
                content.body = alert.detail
                let request = UNNotificationRequest(identifier: Self.prefix + alert.key,
                                                    content: content, trigger: nil)
                center.add(request) { error in
                    if demo { Self.trace(error == nil ? "delivery=submitted" : "delivery=failed") }
                }
            }
        }
    }

    func remove(_ key: String) {
        waiting.removeValue(forKey: key)
        withdrawNotification(id: Self.prefix + key)
    }

    func checkExpiryPermission(_ done: @escaping (Bool) -> Void) {
        guard let center else { return done(false) }
        center.getNotificationSettings { settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            DispatchQueue.main.async { done(allowed) }
        }
    }

    func postExpiry(id: String, count: Int, first: Date, done: @escaping (Bool) -> Void) {
        guard let center else { return done(false) }
        let content = UNMutableNotificationContent()
        content.title = "\(count) 张重置卡即将到期"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        content.body = (count > 1 ? "最早 " : "") + formatter.string(from: first) + " 到期，点击查看重置卡"
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
            DispatchQueue.main.async { done(error == nil) }
        }
    }

    func withdrawNotification(id: String) {
        let ids = [id]
        center?.removePendingNotificationRequests(withIdentifiers: ids)
        center?.removeDeliveredNotifications(withIdentifiers: ids)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let id = notification.request.identifier
        guard id.hasPrefix(ResetExpiryNotifications.prefix) else {
            completionHandler(id.hasPrefix(Self.prefix) ? [.banner, .list] : [])
            return
        }
        DispatchQueue.main.async { [weak self] in
            completionHandler(self?.expiry?.matches(id) == true ? [.banner, .list] : [])
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.identifier
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
            completionHandler()
            return
        }
        DispatchQueue.main.async { [weak self] in
            if id.hasPrefix(Self.prefix), id.count > Self.prefix.count {
                self?.onOpen(String(id.dropFirst(Self.prefix.count)))
            } else if id.hasPrefix(ResetExpiryNotifications.prefix) {
                self?.expiry?.open(id)
            }
            completionHandler()
        }
    }

    private static func trace(_ message: String) {
        print("TIBO_DEMO \(message)")
        fflush(stdout)
    }
}
