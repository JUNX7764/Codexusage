import Foundation

func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    if !value() { fputs("FAIL: \(message)\n", stderr); exit(1) }
}
let work = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RESET_TEST_ROOT"]!)
let root = work.appendingPathComponent("history-\(UUID().uuidString)")
let identity = "account:fixture|workspace"
let now = Date(timeIntervalSince1970: 1000)
let event = QuotaRedemptionEvidence(operationHash: QuotaCycleCoordinator.operationHash("fixture-operation"),
    originalRequestedAt: now, responseAt: now.addingTimeInterval(1), status: .reset, baselineCycleID: nil)
var failWrite = true
let coordinator = QuotaCycleCoordinator(root: root, writer: { data, url in
    if failWrite { throw NSError(domain: "fixture", code: 1) }
    try data.write(to: url, options: .atomic)
}, schedule: { $0() }, deliver: { _ in })
func record(_ coordinator: QuotaCycleCoordinator, _ event: QuotaRedemptionEvidence, identity: String = identity) -> Bool {
    let done = DispatchSemaphore(value: 0)
    var saved = false
    coordinator.recordRedemption(event, identity: identity, generation: 1) { value in saved = value; done.signal() }
    expect(done.wait(timeout: .now() + 5) == .success, "completion must be delivered")
    return saved
}
expect(!record(coordinator, event), "failed history write must report failure")
failWrite = false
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
    schedule: { $0() }, deliver: { _ in })
expect(record(restarted, event), "already saved event acknowledges after restart")
let loadedAgain = try QuotaCycleStore(root: root, writer: { _, _ in }).load(accountKey: QuotaCycleCoordinator.accountKey(identity)!)
expect(loadedAgain.redemptions.count == 1, "restart replay remains idempotent")
print("Reset history acknowledgment: all fixtures passed")
