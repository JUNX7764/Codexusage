import AppKit
import UserNotifications
import os

// 仅加入独立的测试模块。用同名本地类型接替系统中心，保留真实的授权状态枚举和请求模型。
// 授权结果、展示回执和点击由测试指定顺序，在后台队列回调。
protocol UNUserNotificationCenterDelegate: AnyObject {}
struct UNNotification {
    let request: UNNotificationRequest

    init(identifier: String) {
        // 系统请求不是 Sendable，只把标识交给回调所在的线程。
        request = UNNotificationRequest(identifier: identifier, content: UNMutableNotificationContent(), trigger: nil)
    }
}
struct UNNotificationResponse {
    let notification: UNNotification
    let actionIdentifier: String
}

@MainActor
final class UNUserNotificationCenter {
    struct Settings: Sendable { let authorizationStatus: UNAuthorizationStatus }
    static let instance = UNUserNotificationCenter()
    static func current() -> UNUserNotificationCenter { instance }
    weak var delegate: UNUserNotificationCenterDelegate?
    var settings: [@Sendable (Settings) -> Void] = []
    var decisions: [@Sendable (Bool, Error?) -> Void] = []
    var sent: [UNNotificationRequest] = []
    var receipts: [@Sendable (Error?) -> Void] = []
    var removed: [String] = []
    var withdrawn: [String] = []

    func getNotificationSettings(_ completion: @escaping @Sendable (Settings) -> Void) { settings.append(completion) }
    func requestAuthorization(options: UNAuthorizationOptions, completion: @escaping @Sendable (Bool, Error?) -> Void) {
        precondition(options == [.alert])
        decisions.append(completion)
    }
    func add(_ request: UNNotificationRequest, completion: @escaping @Sendable (Error?) -> Void) {
        precondition(request.trigger == nil && !request.content.title.isEmpty && !request.content.body.isEmpty)
        sent.append(request)
        receipts.append(completion)
    }
    func removePendingNotificationRequests(withIdentifiers ids: [String]) { removed += ids }
    func removeDeliveredNotifications(withIdentifiers ids: [String]) { withdrawn += ids }
    func check(_ status: UNAuthorizationStatus) {
        let block = settings.removeFirst()
        background { block(Settings(authorizationStatus: status)) }
    }
    func receive(_ i: Int, success: Bool = true) {
        let callback = receipts[i]
        background { callback(success ? nil : NSError(domain: "fixture", code: 1)) }
    }
}

final class FakeDefaults: UserDefaults {
    private var memory: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { memory[key] = value }
    override func set(_ value: Bool, forKey key: String) { memory[key] = value }
    override func object(forKey key: String) -> Any? { memory[key] }
    override func data(forKey key: String) -> Data? { memory[key] as? Data }
}

@MainActor
func background(_ work: @escaping @Sendable () -> Void) {
    let done = OSAllocatedUnfairLock(initialState: false)
    DispatchQueue.global().async {
        work()
        DispatchQueue.main.async { done.withLock { $0 = true } }
    }
    let deadline = Date() + 5
    while !done.withLock({ $0 }) && Date() < deadline { RunLoop.main.run(until: Date() + 0.01) }
    precondition(done.withLock { $0 })
}
