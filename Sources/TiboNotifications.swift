import Foundation
import UserNotifications

/// 全应用共用一个通知代理。Tibo 未读动态和账号重置卡使用不同标识和去重状态。
@MainActor
final class TiboNotifications: NSObject, UNUserNotificationCenterDelegate, ResetExpiryDelivery {
    var expiry: ResetExpiryNotifications?
    /// 由收件箱核验未读、通知开关和有效期，冷启动时也能识别上次运行投递的通知。
    var isCurrentTibo: ((String) -> Bool)?
    nonisolated private static let prefix = "tibo."
    // 系统代理可在任意队列调用。只校验来源和请求标识，不跨队列传递通知中心或通知正文。
    nonisolated private let centerID: ObjectIdentifier?
    private let center: UNUserNotificationCenter?
    private let onOpen: (String) -> Void
    private var checkingPermission = false
    private var waiting: [String: (alert: TiboAlert, demo: Bool)] = [:]
    // add 回调和 willPresent 没有固定先后顺序，提交前就登记，已读或撤销时立即清掉。
    private var submitted: [String: Date] = [:]

    init(onOpen: @escaping (String) -> Void) {
        self.onOpen = onOpen
        // 裸可执行文件不能注册 UNUserNotificationCenter，保留应用内提醒。
        center = Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
        centerID = center.map(ObjectIdentifier.init)
        super.init()
        center?.delegate = self
    }

    func authorize() {
        guard let center, !checkingPermission else { return }
        checkingPermission = true
        center.getNotificationSettings { [weak self] settings in
            let status = settings.authorizationStatus
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch status {
                case .notDetermined:
                    self.center?.requestAuthorization(options: [.alert]) { [weak self] granted, error in
                        let allowed = granted && error == nil
                        DispatchQueue.main.async { [weak self] in self?.finishAuthorization(allowed) }
                    }
                case .authorized, .provisional:
                    self.finishAuthorization(true)
                case .denied:
                    self.finishAuthorization(false)
                @unknown default:
                    self.finishAuthorization(false)
                }
            }
        }
    }

    func deliver(_ alert: TiboAlert, demo: Bool) {
        guard center != nil else {
            if demo { Self.trace("authorization=unavailable") }
            return
        }
        guard waiting[alert.key] == nil, submitted[alert.key] == nil,
              alert.expires > Date(), isCurrentTibo?(alert.key) != false else { return }
        waiting[alert.key] = (alert, demo)
        if demo { Self.trace("authorization=checking") }
        authorize()
    }

    // 同一轮权限判断只发起一次申请。用户在授权期间已读的消息已从 waiting 移除。
    private func finishAuthorization(_ granted: Bool) {
        guard let center else { return }
        self.checkingPermission = false
        let batch = self.waiting
        self.waiting.removeAll()
        for (alert, demo) in batch.values {
            if demo { Self.trace(granted ? "authorization=granted" : "authorization=denied") }
            guard granted else { continue }
            let key = alert.key
            guard alert.expires > Date(), self.isCurrentTibo?(key) != false else {
                if demo { Self.trace("delivery=expired") }
                continue
            }
            let content = UNMutableNotificationContent()
            content.title = (demo ? "【模拟】" : "") + alert.title
            content.body = alert.detail
            let request = UNNotificationRequest(identifier: Self.prefix + key,
                                                content: content, trigger: nil)
            self.submitted[key] = alert.expires
            center.add(request) { [weak self] error in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    // 撤销可能早于系统接收请求，回调时再清一次迟到的通知。
                    guard error == nil, self.isSubmitted(key) else {
                        self.remove(key)
                        if demo { Self.trace(error == nil ? "delivery=withdrawn" : "delivery=failed") }
                        return
                    }
                    if demo { Self.trace("delivery=submitted") }
                }
            }
        }
    }

    func remove(_ key: String) {
        waiting.removeValue(forKey: key)
        submitted.removeValue(forKey: key)
        withdrawNotification(id: Self.prefix + key)
    }

    private func isSubmitted(_ key: String) -> Bool {
        guard let expires = submitted[key], expires > Date() else { return false }
        return isCurrentTibo?(key) != false
    }

    func checkExpiryPermission(_ done: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard let center else { return done(false) }
        center.getNotificationSettings { settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            DispatchQueue.main.async { done(allowed) }
        }
    }

    func postExpiry(id: String, count: Int, first: Date, done: @escaping @MainActor @Sendable (Bool) -> Void) {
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

    enum Destination: Equatable, Sendable {
        case tibo(String), expiry(String)

        /// 只有同一个通知中心发出的本地即时通知可以打开对应入口。
        init?(id: String, immediate: Bool, source: ObjectIdentifier, registered: ObjectIdentifier?) {
            guard source == registered, immediate else { return nil }
            let tiboPrefix = TiboNotifications.prefix
            let expiryPrefix = ResetExpiryNotifications.prefix
            if id.hasPrefix(tiboPrefix), id.count > tiboPrefix.count {
                self = .tibo(String(id.dropFirst(tiboPrefix.count)))
            } else if id.hasPrefix(expiryPrefix), id.count > expiryPrefix.count {
                self = .expiry(id)
            } else {
                return nil
            }
        }
    }

    nonisolated private func destination(_ request: UNNotificationRequest, from source: UNUserNotificationCenter) -> Destination? {
        Destination(id: request.identifier, immediate: request.trigger == nil,
                    source: ObjectIdentifier(source), registered: centerID)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        guard let target = destination(notification.request, from: center) else { return completionHandler([]) }
        DispatchQueue.main.async { [weak self] in
            let valid: Bool
            switch target {
            case .tibo(let key): valid = self?.isSubmitted(key) == true
            case .expiry(let id): valid = self?.expiry?.matches(id) == true
            }
            completionHandler(valid ? [.banner, .list] : [])
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let target = destination(response.notification.request, from: center) else {
            completionHandler()
            return
        }
        DispatchQueue.main.async { [weak self] in
            switch target {
            case .tibo(let key):
                if let self, self.isCurrentTibo?(key) ?? self.isSubmitted(key) { self.onOpen(key) }
            case .expiry(let id):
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
