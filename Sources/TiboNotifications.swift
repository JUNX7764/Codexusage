import Foundation
import UserNotifications

/// AppDelegate 在启动时持有并在主线程调用。只处理本应用的 Tibo 通知，
/// 提醒的已读、到期和跨进程去重由 TiboAlertState 管理。
final class TiboNotifications: NSObject, UNUserNotificationCenterDelegate {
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
        let ids = [Self.prefix + key]
        center?.removePendingNotificationRequests(withIdentifiers: ids)
        center?.removeDeliveredNotifications(withIdentifiers: ids)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(notification.request.identifier.hasPrefix(Self.prefix) ? [.banner, .list] : [])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.identifier
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              id.hasPrefix(Self.prefix), id.count > Self.prefix.count else {
            completionHandler()
            return
        }
        let key = String(id.dropFirst(Self.prefix.count))
        DispatchQueue.main.async { [weak self] in
            self?.onOpen(key)
            completionHandler()
        }
    }

    private static func trace(_ message: String) {
        print("TIBO_DEMO \(message)")
        fflush(stdout)
    }
}
