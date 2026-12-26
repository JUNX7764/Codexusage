import Foundation
import os

/// 离线复现后台回调和多个请求同时读写的情形。传入的目录和凭据均来自自检夹具。
@MainActor
enum ConcurrencyRegression {
    private static func check(_ ok: Bool, _ context: String) throws {
        if !ok { throw CodexOfflineRegression.Failure(description: "Concurrency: \(context)") }
    }

    static func mainEvents() throws {
        let center = NotificationCenter()
        let name = Notification.Name("CodexUsage.selfTest.mainEvents")
        var deliveries = 0
        let observer = MainEvents.observe(center, name) {
            if Thread.isMainThread { deliveries += 1 }
        }
        center.post(name: name, object: nil)
        try check(deliveries == 1, "main-thread notification was deferred")
        DispatchQueue.global().async { center.post(name: name, object: nil) }

        var fires = 0, steps = 0
        let once = MainEvents.timer(0.01, repeats: false) { fires += 1 }
        let poll = MainEvents.poll(0.01, mode: .common) {
            steps += 1
            return steps < 3
        }
        defer { once.invalidate(); poll.invalidate() }
        let deadline = Date() + 5
        while (deliveries < 2 || fires < 1 || steps < 3) && Date() < deadline {
            RunLoop.main.run(until: Date() + 0.01)
        }
        center.removeObserver(observer)
        center.post(name: name, object: nil)
        try check(deliveries == 2, "background notification lost or removed observer still active")
        try check(fires == 1 && !once.isValid && steps == 3 && !poll.isValid, "timer did not stop")
    }

    static func rotation(root: URL, tokens: CodexAuth.Tokens) throws {
        let path = root.appendingPathComponent("rotation-race/accounts-v1.json").path
        let store = ManagedAccountStore(path: path)
        guard let account = try store.upsert(tokens: tokens, activate: true) else {
            throw CodexOfflineRegression.Failure(description: "Missing rotation fixture")
        }
        let handle = store.handle(key: account.key)
        let results = OSAllocatedUnfairLock(initialState: [(access: String, wrote: Bool)]())
        DispatchQueue.concurrentPerform(iterations: 16) { i in
            if let result = try? handle.commitRotated(expected: tokens, accessToken: "access-\(i)",
                                                      refreshToken: "refresh-\(i)", idToken: nil) {
                results.withLock { $0.append(result) }
            }
        }
        // 迟到的旧请求即使收到拒绝，也不能使已经换新的账号失效。
        handle.refreshRejectedPermanently(expected: tokens)
        let values = results.withLock { $0 }
        guard let winner = values.first(where: { $0.wrote }) else {
            throw CodexOfflineRegression.Failure(description: "No rotation persisted")
        }
        try check(values.count == 16 && values.filter(\.wrote).count == 1 &&
                  values.allSatisfy { $0.access == winner.access }, "stale rotation replaced the winner")
        let current = store.account(key: account.key)
        let reopened = ManagedAccountStore(path: path)
        try check(current?.tokens.accessToken == winner.access &&
                  current?.tokens.refreshToken == winner.access.replacingOccurrences(of: "access-", with: "refresh-") &&
                  current?.needsReauth == false && reopened.activeSource == .managed(account.key) &&
                  reopened.account(key: account.key) == current, "inconsistent account after reopen")
    }

    static func scans(root: String, state: String, now: Date, total: Double, files: Int) throws {
        let successes = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let scan = TokenScanner.scan(root: root, statePath: state, now: now)
            if scan.error == nil && scan.thirty.total == total && scan.thirty.files == files {
                successes.withLock { $0 += 1 }
            }
        }
        try check(successes.withLock { $0 } == 8, "concurrent scan lost or double-counted records")
    }
}
