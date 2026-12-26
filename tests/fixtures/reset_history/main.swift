import Foundation
import os

func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    if !value() { fputs("FAIL: \(message)\n", stderr); exit(1) }
}
let work = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RESET_TEST_ROOT"]!)
let root = work.appendingPathComponent("history-\(UUID().uuidString)")
let identity = "account:fixture|workspace"
let now = Date(timeIntervalSince1970: 1000)
let event = QuotaRedemptionEvidence(operationHash: QuotaCycleCoordinator.operationHash("fixture-operation"),
    originalRequestedAt: now, responseAt: now.addingTimeInterval(1), status: .reset, baselineCycleID: nil)
let failWrite = OSAllocatedUnfairLock(initialState: true)
let coordinator = QuotaCycleCoordinator(root: root, writer: { data, url in
    if failWrite.withLock({ $0 }) { throw NSError(domain: "fixture", code: 1) }
    try data.write(to: url, options: .atomic)
}, deliver: { _ in })
@MainActor
func record(_ coordinator: QuotaCycleCoordinator, _ event: QuotaRedemptionEvidence, identity: String = identity) -> Bool {
    var saved: Bool?
    coordinator.recordRedemption(event, identity: identity, generation: 1) { value in
        expect(Thread.isMainThread, "delivery must run on main")
        saved = value
    }
    let deadline = Date().addingTimeInterval(5)
    while saved == nil && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(saved != nil, "completion must be delivered")
    return saved == true
}
expect(!record(coordinator, event), "failed history write must report failure")
failWrite.withLock { $0 = false }
expect(record(coordinator, event), "identical in-memory event must retry failed write")
expect(record(coordinator, event), "saved identical event is idempotent")
expect(!record(coordinator, event, identity: "account:invalid"), "unusable partition cannot report success")
let rejected = QuotaRedemptionEvidence(operationHash: QuotaCycleCoordinator.operationHash("invalid-time"),
    originalRequestedAt: now.addingTimeInterval(2), responseAt: now, status: .reset, baselineCycleID: nil)
expect(!record(coordinator, rejected), "invalid event cannot report success")
let loaded = try QuotaCycleStore(root: root, writer: { _, _ in }).load(accountKey: QuotaCycleCoordinator.accountKey(identity)!)
expect(loaded.redemptions.count == 1 && loaded.redemptions[0] == event, "confirmed event persists once")
// A new coordinator simulates a process restart between history save and pending cleanup.
let restarted = QuotaCycleCoordinator(root: root, writer: { data, url in try data.write(to: url, options: .atomic) },
    deliver: { _ in })
expect(record(restarted, event), "already saved event acknowledges after restart")
let loadedAgain = try QuotaCycleStore(root: root, writer: { _, _ in }).load(accountKey: QuotaCycleCoordinator.accountKey(identity)!)
expect(loadedAgain.redemptions.count == 1, "restart replay remains idempotent")
print("Reset history acknowledgment: all fixtures passed")
