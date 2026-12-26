import Foundation

/// Foundation 的回调类型不携带队列信息。注册和回调放在一起，保证执行时已在主线程。
/// 保留同步交付，避免将睡眠通知或菜单跟踪期间的定时器延后到下一轮。
@MainActor
enum MainEvents {
    static func observe(_ center: NotificationCenter, _ name: Notification.Name,
                        callback: @escaping @MainActor @Sendable () -> Void) -> NSObjectProtocol {
        center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { callback() }
        }
    }

    static func timer(_ interval: TimeInterval, repeats: Bool, mode: RunLoop.Mode = .default,
                      callback: @escaping @MainActor @Sendable () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            MainActor.assumeIsolated { callback() }
        }
        RunLoop.main.add(timer, forMode: mode)
        return timer
    }

    /// 菜单跟踪期间按步骤驱动预览。返回 false 时同步停止，不将 Timer 传给跨隔离区的回调。
    static func poll(_ interval: TimeInterval, mode: RunLoop.Mode,
                     step: @escaping @MainActor @Sendable () -> Bool) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { timer in
            if !MainActor.assumeIsolated({ step() }) { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: mode)
        return timer
    }
}
