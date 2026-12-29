import Foundation
import os

// 先让后台写入完成，再显式交付给主线程，可在两步之间切换账号。
final class TestDelivery: Sendable {
    private let pending = OSAllocatedUnfairLock(initialState: [QuotaCycleCoordinator.Delivery]())
    private let received = OSAllocatedUnfairLock(initialState: [QuotaCycleSnapshot]())
    var snapshots: [QuotaCycleSnapshot] { received.withLock { $0 } }
    func reset() { received.withLock { $0.removeAll() } }
    @MainActor func receive(_ snapshot: QuotaCycleSnapshot) {
        precondition(Thread.isMainThread)
        received.withLock { $0.append(snapshot) }
    }
    private let writeCount = OSAllocatedUnfairLock(initialState: 0)
    let failing = OSAllocatedUnfairLock(initialState: false)
    var writes: Int { writeCount.withLock { $0 } }

    func write(_ data: Data, to url: URL) throws {
        precondition(!Thread.isMainThread)
        writeCount.withLock { $0 += 1 }
        if failing.withLock({ $0 }) { throw NSError(domain: "failure", code: 1) }
        try data.write(to: url, options: .atomic)
    }

    func schedule(_ action: @escaping QuotaCycleCoordinator.Delivery) {
        pending.withLock { $0.append(action) }
    }

    func deliver() {
        let jobs = pending.withLock { actions in
            defer { actions.removeAll() }
            return actions
        }
        MainActor.assumeIsolated { for job in jobs { job() } }
    }
}

func check(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}
let t = Date(timeIntervalSince1970: 1_800_000_000)
func sample(_ seconds: Double, _ used: Double, _ reset: Double = 604800, plan: String? = "plus") -> QuotaObservation {
    QuotaObservation(requestStartedAt: t.addingTimeInterval(seconds - 1), observedAt: t.addingTimeInterval(seconds), usedPercent: used, resetAt: t.addingTimeInterval(reset), planType: plan)
}
let reducer = QuotaCycleReducer(policy: QuotaCyclePolicy())
var state = QuotaCycleState()
switch CommandLine.arguments[1] {
case "slidingGapRecovery":
    reducer.ingest(sample(0, 25), into: &state)
    reducer.ingest(sample(40000, 0, 644800), into: &state)
    check(state.pendingTransition?.reason == .gap, "do not close on a single drop")
    reducer.ingest(sample(40010, 0, 644810), into: &state)
    check(state.closed.map(\.lastObservedUsedPercent) == [25] && state.closed.first?.end == .gap,
          "a moving zero must not overwrite a used window")
    for i in 2...250 {
        let seconds = Double(i * 10) + 40000
        reducer.ingest(sample(seconds, 0, seconds + 604800), into: &state)
    }
    reducer.ingest(sample(42510, 4, 647300), into: &state)
    check(state.closed.count == 1 && state.current?.lastObservedUsedPercent == 4, "one idle period, one new window")
    reducer.ingest(sample(50000, 3, 654800), into: &state)
    reducer.ingest(sample(50010, 2, 654800), into: &state)
    check(state.closed.count == 1 && state.current?.lastObservedUsedPercent == 4, "falling second sample cannot confirm")
case "unchangedPositiveSliding":
    reducer.ingest(sample(0, 40, 100000), into: &state)
    reducer.ingest(sample(120, 40, 101000), into: &state)
    check(state.pendingTransition?.reason == .anomaly, "first deadline jump is unconfirmed")
    for step in 2...10 {
        let at = Double(step * 120)
        reducer.ingest(sample(at, 40, 101000 + at - 120), into: &state)
    }
    reducer.ingest(sample(1230, 60, 102080), into: &state)
    check(state.closed.isEmpty && state.current?.lastObservedUsedPercent == 60 && state.pendingTransition == nil,
          "matching non-zero sliding heartbeats must not freeze the window or cause phantom gaps")
case "legacySliding":
    // e8232b6 的 reducer + store 真实生成的假数据。两次跨夜滑动后，第一次归零稳定一笔才涨，
    // 第二次直接涨。旧版只保存了 25、0、4、6、2、3，没有第二个 0。
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("legacy-sliding-v3.json")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let key = String(repeating: "a", count: 64)
    let dir = root.appendingPathComponent(key)
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: dir.appendingPathComponent("history-v1.json"))
        let store = QuotaCycleStore(root: root) { _, _ in fatalError("read only") }
        let s = try store.load(accountKey: key)
        let all = s.closed + [s.current!]
        check(all.map { $0.evidence.map(\.usedPercent) } == [[25], [0, 4, 6], [2, 3]],
              "repair both stored zero and missing zero without inventing evidence")
        check(s.closed.map(\.end) == [.gap, .gap], "do not claim the reason for either drop")
    } catch { check(false, "legacy fixture: \(error)") }
case "slowConfirmation":
    func slow(_ value: QuotaObservation) -> QuotaObservation {
        var adjusted = value
        adjusted.background = true
        return adjusted
    }
    for (deadline, plan, reason) in [(604800.0, "plus", QuotaCycleEnd.earlyUnknown),
                                      (260, "plus", .natural), (604800, "pro", .unconfirmed)] {
        var s = QuotaCycleState()
        reducer.ingest(sample(0, 53, deadline), into: &s)
        reducer.ingest(slow(sample(300, 0, 605100, plan: plan)), into: &s)
        reducer.ingest(slow(sample(600, 2, 605100, plan: plan)), into: &s)
        check(s.closed.map(\.end) == [reason], "background confirmation for \(reason)")
    }
    for (firstSlow, nextSlow, delay, confirm) in [(true, false, 420.0, true), (false, true, 300, true),
                                               (true, true, 421, false), (false, false, 190, false)] {
        var s = QuotaCycleState()
        let first = sample(2000, 0, 606800), second = sample(2000 + delay, 4, 606800)
        reducer.ingest(sample(0, 55), into: &s)
        reducer.ingest(firstSlow ? slow(first) : first, into: &s)
        reducer.ingest(nextSlow ? slow(second) : second, into: &s)
        check((s.closed.count == 1) == confirm, "confirmation deadline")
    }
    reducer.ingest(sample(0, 55), into: &state)
    reducer.record(QuotaRedemptionEvidence(operationHash: "event", originalRequestedAt: t, responseAt: t,
        status: .reset, baselineCycleID: state.current?.id), into: &state)
    reducer.ingest(slow(sample(182, 0, 604982)), into: &state)
    check(state.closed.isEmpty, "do not enlarge the redemption window")
    for n in 1...20 {
        let seconds = Double(182 + 300 * n)
        reducer.ingest(slow(sample(seconds, 0, seconds + 604800)), into: &state)
    }
    check(state.closed.isEmpty && state.current?.lastObservedUsedPercent == 55, "unanchored zero never absorbs usage")
    reducer.ingest(slow(sample(6482, 3, 610982)), into: &state)
    check(state.closed.map(\.end) == [.gap], "stable deadline confirmed after idle background")
case "storeRecovery":
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = QuotaCycleStore(root: root) { try $0.write(to: $1, options: .atomic) }
    let key = String(repeating: "c", count: 64)
    func collapsed(_ samples: [QuotaObservation]) -> QuotaCycleState {
        var s = QuotaCycleState()
        reducer.ingest(samples.first!, into: &s)
        let last = samples.last!
        s.current?.evidence = samples
        s.current?.lastObservedUsedPercent = last.usedPercent
        s.current?.expectedResetAt = last.resetAt
        s.current?.lastObservedAt = last.observedAt
        s.previous = last
        s.lastRequestStartedAt = last.requestStartedAt
        return s
    }
    do {
        let values = [sample(0, 1), sample(300, 25), sample(40000, 0, 644800), sample(60000, 0, 664800),
                      sample(62000, 1, 664800), sample(64000, 93, 664800), sample(190000, 0, 794800), sample(210000, 4, 794800)]
        var old = collapsed(values)
        reducer.ingest(sample(220000, 0, 824800), into: &old)
        try store.save(old, accountKey: key)
        let fixed = try store.load(accountKey: key)
        let reloaded = try store.load(accountKey: key)
        check(reloaded == fixed, "stable grouping and IDs even before persistence")
        check(fixed.closed.map(\.lastObservedUsedPercent) == [25, 93] && fixed.current?.lastObservedUsedPercent == 4, "decode real gaps")
        check(fixed.closed.allSatisfy { $0.incomplete && $0.end == .gap } && fixed.current?.startKind == .afterGap,
              "do not infer a precise transition")
        check(fixed.closed.flatMap(\.evidence) + fixed.current!.evidence == values, "every observation kept exactly once")
        check(fixed.current?.id == old.current?.id && fixed.pendingTransition == old.pendingTransition, "baseline ID and candidate kept")
        try store.save(fixed, accountKey: key)
        let again = try store.load(accountKey: key)
        check(again == fixed, "no repeated split")
        reducer.ingest(sample(220020, 2, 824800), into: &old)
        old.closed[0].end = .redeemed
        old.redemptions = [QuotaRedemptionEvidence(operationHash: QuotaCycleCoordinator.operationHash("test"),
            originalRequestedAt: t, responseAt: t, status: .reset, baselineCycleID: old.closed[0].id)]
        try store.save(old, accountKey: key)
        let historical = try store.load(accountKey: key)
        check(historical.closed.map(\.end) == [.gap, .gap, .redeemed] && historical.current == old.current &&
              historical.closed.last?.id == old.closed[0].id && historical.redemptions == old.redemptions, "retain original end and attribution")
        for tail in [[sample(2000, 0, 606800)], [sample(2000, 0, 606800), sample(2300, 0, 607100)],
                     [sample(2000, 0, 604920), sample(2300, 5, 604920)], [sample(2000, 0, 604000), sample(2400, 3, 604000)],
                     [sample(2000, 0, 606800), sample(2200, 3, 606800, plan: "pro")],
                     [sample(2000, 0, 606800), sample(2200, 3, 604800)],
                     [sample(100, 0, 604960), sample(300, 5, 604960)],
                     [sample(2000, 24, 606800), sample(2300, 25, 606800)],
                     [sample(2000, 0, 604921), sample(2300, 2, 604801)],
                     [sample(2000, 4, 606800), sample(2300, 3, 606800)]] {
            let before = collapsed([sample(0, 25)] + tail)
            try store.save(before, accountKey: key)
            let after = try store.load(accountKey: key)
            check(after == before, "ambiguous observations must stay grouped")
        }
    } catch { check(false, "recovery: \(error)") }
case "backgroundPartitions":
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let delivery = TestDelivery()
    let c = QuotaCycleCoordinator(root: root, writer: { try delivery.write($0, to: $1) },
        schedule: { delivery.schedule($0) }, deliver: { delivery.receive($0) })
    func drain() {
        let signal = DispatchSemaphore(value: 0)
        c.drain { signal.signal() }
        check(signal.wait(timeout: .now() + 5) == .success, "background drain")
        delivery.deliver()
    }
    let a = "account:a|workspace", b = "account:b|workspace"
    c.activate(accountIdentity: a, generation: 1)
    c.observe(sample(0, 88), identity: a, generation: 1)
    drain()
    delivery.reset()
    c.observeBackground(sample(100, 90), identity: a)
    c.observeBackground(sample(100, 91), identity: "token:unstable")
    c.observeBackground(sample(0, 22), identity: b)
    c.observeBackground(sample(300, 23), identity: b)
    c.observeBackground(sample(100, 80), identity: b)
    c.observeBackground(sample(2000, 0, 606800), identity: b)
    drain()
    check(delivery.snapshots.isEmpty && delivery.writes == 4, "background writes isolated and stale response ignored")
    c.observeBackground(sample(2300, 2, 606800), identity: b)
    c.activate(accountIdentity: b, generation: 2)
    drain()
    let saved = delivery.snapshots.last!.state
    check(saved.closed.map(\.lastObservedUsedPercent) == [23] && saved.current?.lastObservedUsedPercent == 2,
          "switch sees the queued write")
    check(saved.previous?.background == true, "background cadence preserved")
    c.activate(accountIdentity: a, generation: 3)
    drain()
    check(delivery.snapshots.last?.state.current?.lastObservedUsedPercent == 88, "foreground remained unchanged")
    do {
        let store = QuotaCycleStore(root: root) { _, _ in fatalError("read only") }
        let bState = try store.load(accountKey: QuotaCycleCoordinator.accountKey(b)!)
        check(bState == saved, "reload isolated background history")
    } catch { check(false, "background reload: \(error)") }
case "firstObservation":
    reducer.ingest(sample(0, 43), into: &state)
    check(state.current?.lastObservedUsedPercent == 43, "used percentage")
    check(state.current?.remainingAtLastObservation == 57, "remaining")
    check(state.current?.startKind == .inferred && state.closed.isEmpty, "inferred only")
case "sameWindow":
    reducer.ingest(sample(0, 30), into: &state)
    let id = state.current!.id
    for (time, used, reset) in [(10.0, 31.0, 604830.0), (20, 32, 604680), (30, 32, 604920)] {
        reducer.ingest(sample(time, used, reset), into: &state)
    }
    reducer.ingest(sample(30, 40), into: &state)
    reducer.ingest(sample(25, 90), into: &state)
    for value in [Double.nan, Double.infinity, -1, 101] { reducer.ingest(sample(40, value), into: &state) }
    check(state.current?.id == id && state.closed.isEmpty, "stable cycle")
    check(state.current?.expectedResetAt == sample(0, 30).resetAt, "original deadline")
    check(state.current?.lastObservedUsedPercent == 32, "reject duplicate, old and invalid")
case "earlyReset":
    reducer.ingest(sample(0, 72), into: &state)
    reducer.ingest(sample(100, 2, 605800), into: &state)
    check(state.closed.isEmpty, "candidate must not split")
    reducer.ingest(sample(120, 3, 605800), into: &state)
    check(state.closed.count == 1, "confirmed transition splits")
    check(state.closed.first?.end == .earlyUnknown && state.closed.first?.lastObservedUsedPercent == 72, "old evidence")
    check(state.current?.lastObservedUsedPercent == 3, "new evidence")
case "transitions":
    reducer.ingest(sample(604700, 0), into: &state)
    reducer.ingest(sample(604810, 0, 1209600), into: &state)
    check(state.closed.isEmpty, "natural requires another independent observation")
    reducer.ingest(sample(604830, 0, 1209600), into: &state)
    check(state.closed.first?.end == .natural, "natural zero to zero")
    state = QuotaCycleState()
    reducer.ingest(sample(0, 70), into: &state)
    reducer.ingest(sample(1900000, 1, 2419200), into: &state)
    check(state.closed.isEmpty && state.pendingTransition?.reason == .gap, "long gap awaits a stable confirmation")
    reducer.ingest(sample(1900120, 1, 2419200), into: &state)
    check(state.closed.count == 1 && state.closed.first?.end == .gap && state.current?.startKind == .afterGap, "long gap does not invent cycles")
    state = QuotaCycleState()
    reducer.ingest(sample(0, 99.6), into: &state)
    check(state.current?.wasObservedFull == false, "rounded full is not full")
    reducer.ingest(sample(10, 20, 600000), into: &state)
    check(state.closed.isEmpty && state.pendingTransition != nil, "deadline rollback is uncertain")
case "reviewBoundaries":
    reducer.ingest(sample(604700, 0), into: &state)
    reducer.ingest(sample(604810, 0), into: &state)
    reducer.ingest(sample(604820, 0, 1209600), into: &state)
    check(state.closed.isEmpty, "old expired reset must await confirmation")
    reducer.ingest(sample(604840, 0, 1209600), into: &state)
    check(state.closed.first?.end == .natural, "expired old reset must not block natural transition")
    check(state.closed.first?.boundaryLower == sample(604810, 0).observedAt && state.closed.first?.boundaryUpper == sample(604820, 0).observedAt, "boundary interval")
    state = QuotaCycleState()
    reducer.ingest(sample(0, 72), into: &state)
    reducer.ingest(sample(100, 2, 605800), into: &state)
    reducer.ingest(sample(120, 1, 605800), into: &state)
    check(state.closed.isEmpty, "declining new window is not stable")
case "candidates":
    reducer.ingest(sample(0, 72), into: &state)
    reducer.ingest(sample(100, 2, 605800), into: &state)
    reducer.ingest(sample(100, 2, 605800), into: &state)
    check(state.closed.isEmpty, "replay cannot confirm")
    reducer.ingest(sample(120, 73), into: &state)
    check(state.closed.isEmpty && state.current?.lastObservedUsedPercent == 73 && state.anomalies.count == 1, "rollback retains anomaly")
    state = QuotaCycleState()
    reducer.ingest(sample(0, 72), into: &state)
    reducer.ingest(sample(100, 2, 605800), into: &state)
    reducer.ingest(sample(290, 3, 605800), into: &state)
    check(state.closed.isEmpty, "timeout cannot confirm")
    state = QuotaCycleState()
    reducer.ingest(sample(0, 72), into: &state)
    reducer.ingest(sample(100, 2, 605800, plan: "pro"), into: &state)
    check(state.closed.isEmpty && state.pendingTransition?.reason == .planChange, "first plan change remains uncertain")
    reducer.ingest(sample(120, 3, 605800, plan: "pro"), into: &state)
    check(state.closed.first?.end == .unconfirmed, "stable plan change remains unconfirmed")
case "redemption":
    reducer.ingest(sample(0, 72), into: &state)
    let id = state.current!.id
    let event = QuotaRedemptionEvidence(operationHash: "hash", originalRequestedAt: t.addingTimeInterval(5), responseAt: t.addingTimeInterval(10), status: .reset, baselineCycleID: id)
    reducer.record(event, into: &state)
    reducer.record(event, into: &state)
    reducer.record(QuotaRedemptionEvidence(operationHash: "hash", originalRequestedAt: nil, responseAt: t.addingTimeInterval(11), status: .alreadyRedeemed, baselineCycleID: id), into: &state)
    check(state.redemptions.count == 1 && state.redemptions[0].status == .reset && state.closed.isEmpty, "dedup preserves reset, no fabricated cycle")
    reducer.ingest(sample(10, 2, 605800), into: &state)
    check(state.closed.isEmpty, "request before response is not post-redemption")
    reducer.ingest(sample(20, 2, 605800), into: &state)
    check(state.closed.count == 1 && state.closed.first?.end == .redeemed, "new sample confirms redemption")
case "redemptionSafety":
    for status: QuotaRedemptionStatus in [.unknown, .nothingToReset, .noCredit, .alreadyRedeemed] {
        var s = QuotaCycleState()
        reducer.ingest(sample(0, 70), into: &s)
        reducer.record(QuotaRedemptionEvidence(operationHash: "operation", originalRequestedAt: nil, responseAt: t.addingTimeInterval(10), status: status, baselineCycleID: s.current!.id), into: &s)
        reducer.ingest(sample(20, 2, 605800), into: &s)
        check(s.closed.isEmpty, "unconfirmed status must not mark redemption")
    }
    reducer.ingest(sample(0, 70), into: &state)
    let event = QuotaRedemptionEvidence(operationHash: "op", originalRequestedAt: t.addingTimeInterval(5), responseAt: t.addingTimeInterval(10), status: .reset, baselineCycleID: state.current!.id)
    reducer.record(event, into: &state)
    reducer.ingest(sample(20, 70), into: &state)
    check(state.closed.isEmpty, "no 7d change means no cycle")
    reducer.ingest(sample(30, 2), into: &state)
    check(state.closed.first?.end == .redeemed, "same deadline and drop can confirm")
case "anomalies":
    reducer.ingest(sample(0, 70), into: &state)
    reducer.ingest(sample(10, 69.5), into: &state)
    check(state.closed.isEmpty && state.pendingTransition?.reason == .anomaly, "same deadline correction retained")
    state = QuotaCycleState()
    reducer.ingest(sample(0, 70), into: &state)
    reducer.ingest(sample(10, 70, 605800), into: &state)
    check(state.closed.isEmpty && state.pendingTransition?.reason == .anomaly, "deadline change alone uncertain")
    state = QuotaCycleState()
    reducer.ingest(sample(0, 70), into: &state)
    reducer.ingest(sample(10, 2, 604900), into: &state)
    check(state.closed.isEmpty && state.pendingTransition?.reason == .anomaly, "jitter and drop alone uncertain")
case "store":
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = String(repeating: "a", count: 64)
    let store = QuotaCycleStore(root: root) { data, url in try data.write(to: url, options: .atomic) }
    reducer.ingest(sample(0, 43), into: &state)
    do {
        try store.save(state, accountKey: key)
        let loaded = try store.load(accountKey: key)
        check(loaded == state, "roundtrip")
        var pendingState = state
        reducer.ingest(sample(100, 2, 605800), into: &pendingState)
        try store.save(pendingState, accountKey: key)
        let pendingReload = try store.load(accountKey: key)
        check(pendingReload.pendingTransition == pendingState.pendingTransition, "pending survives restart")
        try store.save(state, accountKey: key)
        var ended = QuotaCycleState()
        reducer.ingest(sample(604700, 0), into: &ended)
        reducer.ingest(sample(604810, 0, 1209600), into: &ended)
        reducer.ingest(sample(604830, 0, 1209600), into: &ended)
        let endedKey = String(repeating: "c", count: 64)
        try store.save(ended, accountKey: endedKey)
        let endedReload = try store.load(accountKey: endedKey)
        check(endedReload.closed.first?.end == .natural, "confirmed cycle survives validation and reload")
        var changedPlan = QuotaCycleState()
        reducer.ingest(sample(0, 70), into: &changedPlan)
        reducer.ingest(sample(100, 2, 605800, plan: "pro"), into: &changedPlan)
        reducer.ingest(sample(120, 3, 605800, plan: "pro"), into: &changedPlan)
        let planKey = String(repeating: "d", count: 64)
        try store.save(changedPlan, accountKey: planKey)
        let planReload = try store.load(accountKey: planKey)
        check(planReload.closed.first?.end == .unconfirmed && planReload.current?.startKind == .afterPlanChange, "plan recovery survives restart")
        let other = try store.load(accountKey: String(repeating: "b", count: 64))
        check(other.current == nil, "partition")
        let path = root.appendingPathComponent(key).appendingPathComponent("history-v1.json")
        let bytes = try Data(contentsOf: path)
        let mode = (try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as! NSNumber).intValue
        let dirMode = (try FileManager.default.attributesOfItem(atPath: path.deletingLastPathComponent().path)[.posixPermissions] as! NSNumber).intValue
        check(mode & 0o777 == 0o600 && dirMode & 0o777 == 0o700, "permissions")
        let failing = QuotaCycleStore(root: root) { _, _ in throw NSError(domain: "injected", code: 1) }
        do { try failing.save(state, accountKey: key); check(false, "writer must fail") } catch {}
        let afterFailure = try Data(contentsOf: path)
        check(afterFailure == bytes, "writer failure preserves file")
        var duplicate = state
        duplicate.closed = [state.current!, state.current!]
        duplicate.closed[0].end = .natural; duplicate.closed[1].end = .natural
        do { try store.save(duplicate, accountKey: key); check(false, "duplicate IDs") } catch {}
        var invalid = state
        invalid.current?.lastObservedUsedPercent = 101
        do { try store.save(invalid, accountKey: key); check(false, "invalid percent") } catch {}
        var json = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
        var corrupt = json
        var badCurrent = corrupt["current"] as! [String: Any]
        badCurrent["lastObservedUsedPercent"] = 101
        corrupt["current"] = badCurrent
        let invalidBytes = try JSONSerialization.data(withJSONObject: corrupt)
        try invalidBytes.write(to: path)
        do { _ = try store.load(accountKey: key); check(false, "invalid decoded number") } catch {}
        do { try store.save(state, accountKey: key); check(false, "invalid file must not be overwritten") } catch {}
        let protected = try Data(contentsOf: path)
        check(protected == invalidBytes, "corrupt file preserved")
        corrupt = json
        var closed = corrupt["current"] as! [String: Any]
        closed["end"] = "natural"
        corrupt["closed"] = [closed]
        try JSONSerialization.data(withJSONObject: corrupt).write(to: path)
        do { _ = try store.load(accountKey: key); check(false, "duplicate decoded IDs") } catch {}
        try bytes.write(to: path)
        json["schemaVersion"] = 4
        let future = try JSONSerialization.data(withJSONObject: json)
        try future.write(to: path)
        do { _ = try store.load(accountKey: key); check(false, "future schema") } catch {}
        do { try store.save(state, accountKey: key); check(false, "do not overwrite future file") } catch {}
        let unchanged = try Data(contentsOf: path)
        check(unchanged == future, "future file remains")
        do { try store.save(state, accountKey: "../escape"); check(false, "reject path") } catch {}
    } catch { check(false, "store error: \(error)") }
case "coordinator":
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let delivery = TestDelivery()
    var snapshots: [QuotaCycleSnapshot] { delivery.snapshots }
    var writes: Int { delivery.writes }
    let coordinator = QuotaCycleCoordinator(root: root, writer: { try delivery.write($0, to: $1) },
        schedule: { delivery.schedule($0) }, deliver: { delivery.receive($0) })
    func drain() {
        let signal = DispatchSemaphore(value: 0)
        coordinator.drain { signal.signal() }
        check(signal.wait(timeout: .now() + 5) == .success, "coordinator drain")
    }
    func deliver() { delivery.deliver() }
    let a = "account:a|workspace", b = "account:b|workspace"
    coordinator.activate(accountIdentity: a, generation: 1); drain()
    coordinator.observe(sample(0, 91), identity: a, generation: 1); drain()
    coordinator.activate(accountIdentity: b, generation: 2); drain(); deliver()
    check(snapshots.allSatisfy { $0.state.current == nil }, "old account load/data never delivered")
    delivery.reset()
    coordinator.observe(sample(0, 20), identity: a, generation: 1)
    coordinator.observe(sample(0, 30), identity: b, generation: 2); drain(); deliver()
    check(snapshots.last?.state.current?.lastObservedUsedPercent == 30, "accepted current account")
    let initialWrites = writes
    for i in 1...20 { coordinator.observe(sample(Double(i * 10), 30), identity: b, generation: 2) }
    drain(); deliver()
    check(writes == initialWrites, "repeated polls do not write")
    coordinator.observe(sample(310, 30), identity: b, generation: 2); drain(); deliver()
    check(writes == initialWrites + 1, "heartbeat write (initial=\(initialWrites), writes=\(writes), saved=\(snapshots.last?.isSaved as Any))")
    check(snapshots.last?.state.current?.evidence.count == 1, "duplicate evidence suppressed")
    delivery.reset()
    coordinator.activate(accountIdentity: b, generation: 3); drain(); deliver()
    check(!snapshots.contains(where: { $0.isLoading }) && snapshots.last?.state.current?.lastObservedUsedPercent == 30, "same identity generation preserves state")
    coordinator.observe(sample(320, 40), identity: b, generation: 2); drain(); deliver()
    check(snapshots.last?.state.current?.lastObservedUsedPercent == 30, "old generation refused")
    let operation = QuotaRedemptionEvidence(operationHash: QuotaCycleCoordinator.operationHash("test"), originalRequestedAt: t.addingTimeInterval(315), responseAt: t.addingTimeInterval(316), status: .reset, baselineCycleID: snapshots.last?.state.current?.id)
    coordinator.recordRedemption(operation, identity: b, generation: 3)
    coordinator.activate(accountIdentity: b, generation: 4); drain(); deliver()
    check(snapshots.last?.state.redemptions.count == 1 && snapshots.last?.state.current?.lastObservedUsedPercent == 30, "generation preserves redemption and current state")
    let before = writes
    coordinator.activate(accountIdentity: "token:unstable", generation: 5)
    coordinator.observe(sample(400, 90), identity: "token:unstable", generation: 5); drain(); deliver()
    check(writes == before, "unstable identity cannot write")
case "slidingWrites":
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let delivery = TestDelivery()
    var latest: QuotaCycleSnapshot? { delivery.snapshots.last }
    var writes: Int { delivery.writes }
    let c = QuotaCycleCoordinator(root: root, writer: { try delivery.write($0, to: $1) },
        schedule: { delivery.schedule($0) }, deliver: { delivery.receive($0) })
    func drain() {
        let signal = DispatchSemaphore(value: 0)
        c.drain { signal.signal() }
        check(signal.wait(timeout: .now() + 10) == .success, "drain sliding writes")
        delivery.deliver()
    }
    let identity = "account:sliding|workspace"
    c.activate(accountIdentity: identity, generation: 1)
    for i in 0...360 {
        let at = Double(i * 10)
        c.observe(sample(at, 0, 604800 + at), identity: identity, generation: 1)
    }
    drain()
    check(writes <= 16 && latest?.state.closed.isEmpty == true, "sliding heartbeat write bound: \(writes)")
    let key = QuotaCycleCoordinator.accountKey(identity)!
    let store = QuotaCycleStore(root: root) { data, url in try data.write(to: url, options: .atomic) }
    let restored = try! store.load(accountKey: key)
    check(restored.current?.id == latest?.state.current?.id && restored.current?.firstObservedAt == t, "restart preserves cycle identity")
case "browser":
    for count in [0, 1, 5, 6, 7, 12, 13, 25] {
        var records: [QuotaCycleRecord] = []
        for i in 0..<count {
            var s = QuotaCycleState(); reducer.ingest(sample(Double(i * 1000), 10), into: &s)
            records.append(s.current!)
        }
        var browser = QuotaCycleBrowser(); browser.update(records)
        check(browser.visible.count == min(6, count), "latest page")
        if count == 25 {
            check(browser.visible.map(\.id) == Array(records[19..<25]).map(\.id), "25 newest")
            browser.earlier()
            check(browser.visible.map(\.id) == Array(records[13..<19]).map(\.id), "25 prior")
            browser.earlier()
            check(browser.visible.map(\.id) == Array(records[13..<19]).map(\.id), "default 12 limit")
            browser.loadEarlier(); browser.earlier()
            check(browser.visible.map(\.id) == Array(records[7..<13]).map(\.id), "older records expand")
            browser.newer(); browser.newer()
        }
        if count > 6 {
            browser.earlier()
            check(browser.visible.last?.id == records[count - 7].id, "earlier page anchor")
            let fixed = browser.visible.map(\.id)
            var s = QuotaCycleState(); reducer.ingest(sample(30000, 50), into: &s)
            browser.update(records + [s.current!])
            check(browser.visible.map(\.id) == fixed, "historical page stable after refresh")
            browser.newer()
            check(browser.visible.last?.id == s.current!.id, "newer reaches latest")
        }
    }
case "coordinatorFailure":
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let delivery = TestDelivery()
    delivery.failing.withLock { $0 = true }
    var latest: QuotaCycleSnapshot? { delivery.snapshots.last }
    let c = QuotaCycleCoordinator(root: root, writer: { try delivery.write($0, to: $1) },
        schedule: { delivery.schedule($0) }, deliver: { delivery.receive($0) })
    func wait(_ coordinator: QuotaCycleCoordinator) {
        let sem = DispatchSemaphore(value: 0)
        coordinator.drain { sem.signal() }
        check(sem.wait(timeout: .now() + 5) == .success, "wait")
        delivery.deliver()
    }
    let identity = "account:failure|workspace"
    c.activate(accountIdentity: identity, generation: 1); wait(c)
    c.observe(sample(0, 5), identity: identity, generation: 1); wait(c)
    check(latest?.isSaved == false && latest?.state.current != nil, "failed writer keeps in-memory state")
    delivery.failing.withLock { $0 = false }
    c.observe(sample(10, 5), identity: identity, generation: 1); wait(c)
    check(latest?.isSaved == true && delivery.writes == 2, "later retry recovers")
    let key = QuotaCycleCoordinator.accountKey(identity)!
    let path = root.appendingPathComponent(key).appendingPathComponent("history-v1.json")
    let bad = Data("not JSON".utf8); try! bad.write(to: path)
    let c2 = QuotaCycleCoordinator(root: root, writer: { _, _ in check(false, "corrupt partition must never be overwritten") },
        schedule: { delivery.schedule($0) }, deliver: { delivery.receive($0) })
    c2.activate(accountIdentity: identity, generation: 2); wait(c2)
    c2.observe(sample(20, 10), identity: identity, generation: 2); wait(c2)
    check(latest?.isSaved == false && (try! Data(contentsOf: path)) == bad, "corrupt file preserved")
case "planRecovery":
    reducer.ingest(sample(0, 70), into: &state)
    reducer.ingest(sample(100, 2, 605800, plan: "pro"), into: &state)
    check(state.closed.isEmpty, "first plan sample pending")
    reducer.ingest(sample(100, 2, 605800, plan: "pro"), into: &state)
    check(state.closed.isEmpty, "replayed plan change is not a second request")
    reducer.ingest(sample(120, 3, 605800, plan: "pro"), into: &state)
    check(state.closed.first?.end == .unconfirmed, "plan change is not a natural or early reset")
    check(state.current?.incomplete == true && state.current?.lastObservedUsedPercent == 3, "new plan resumes incomplete")
    var churn = QuotaCycleState()
    reducer.ingest(sample(0, 70), into: &churn)
    reducer.ingest(sample(100, 2, 605800, plan: "pro"), into: &churn)
    reducer.ingest(sample(120, 4, 605800, plan: "team"), into: &churn)
    check(churn.closed.isEmpty, "changing plans cannot confirm")
    reducer.ingest(sample(140, 5, 605800, plan: "pro"), into: &churn)
    check(churn.closed.isEmpty, "return to earlier candidate cannot confirm")
    reducer.ingest(sample(160, 6, 605800, plan: "pro"), into: &churn)
    check(churn.closed.first?.end == .unconfirmed, "stable new plan recovers")
case "slidingResetAt":
    for interval in [10.0, 130.0] {
        var sliding = QuotaCycleState()
        reducer.ingest(sample(0, 0), into: &sliding)
        let id = sliding.current!.id
        for i in 1...361 {
            let at = Double(i) * interval
            reducer.ingest(sample(at, 0, 604800 + at), into: &sliding)
        }
        check(sliding.closed.isEmpty && sliding.current?.id == id, "sliding deadline retains cycle")
        check(sliding.current?.firstObservedAt == t && sliding.pendingTransition == nil, "sliding deadline retains first observation")
        let last = 361.0 * interval
        reducer.ingest(sample(last + interval, 1, 604800 + last), into: &sliding)
        check(sliding.current?.id == id && sliding.current?.lastObservedUsedPercent == 1, "fixed deadline and usage update same cycle")
    }
case "expiredRedemption":
    reducer.ingest(sample(0, 70, 3600), into: &state)
    let id = state.current!.id
    reducer.record(QuotaRedemptionEvidence(operationHash: "op", originalRequestedAt: t.addingTimeInterval(5), responseAt: t.addingTimeInterval(10), status: .reset, baselineCycleID: id), into: &state)
    reducer.ingest(sample(3500, 70, 3600), into: &state)
    reducer.ingest(sample(3610, 0, 608400), into: &state)
    reducer.ingest(sample(3630, 0, 608400), into: &state)
    check(state.closed.first?.end == .natural, "expired redemption must not claim natural boundary")
case "slidingNaturalRegression":
    // 复刻 2025-11-20 13:38 真实序列：临近重置的心跳（53%、reset 漂移 115s ≤ jitter）→
    // 滑动 reset 样本触发 natural 候选 → 120s 后 reset 恰漂移 120s 的样本确认，natural 关闭仍正常。
    reducer.ingest(sample(0, 53, 604800), into: &state)
    reducer.ingest(sample(604911, 53, 604915), into: &state)
    check(state.current?.lastObservedAt == t.addingTimeInterval(604911) && state.current?.evidence.count == 1, "heartbeat advances within jitter")
    reducer.ingest(sample(604921, 0, 604921 + 604798), into: &state)
    check(state.closed.isEmpty && state.pendingTransition?.reason == .natural, "sliding sample arms natural candidate")
    reducer.ingest(sample(605041, 0, 604921 + 604798 + 120), into: &state)
    check(state.closed.count == 1 && state.closed.first?.end == .natural, "natural close at exact jitter boundary")
    check(state.closed.first?.lastObservedUsedPercent == 53 &&
        state.closed.first?.boundaryLower == t.addingTimeInterval(604911) &&
        state.closed.first?.boundaryUpper == t.addingTimeInterval(604921), "old cycle keeps 53% evidence and boundary")
    check(state.current?.startKind == .observedTransition &&
        state.current?.firstObservedAt == t.addingTimeInterval(604921) &&
        state.current?.lastObservedAt == t.addingTimeInterval(605041) &&
        state.current?.lastObservedUsedPercent == 0 && state.current?.evidence.count == 1, "new cycle anchored at sliding sample")
    check(state.anomalies.isEmpty && state.pendingTransition == nil, "no anomaly inflation on natural path")
case "gapWithUsage":
    // 非零用量周期经缺口关闭仍正常入史：零用量丢弃规则不误伤有实际用量的窗口。
    reducer.ingest(sample(0, 40), into: &state)
    let id = state.current!.id
    reducer.ingest(sample(1000, 40, 604800 + 1000), into: &state)
    check(state.closed.isEmpty && state.pendingTransition?.reason == .gap, "gap candidate armed after long silence")
    reducer.ingest(sample(1130, 41, 604800 + 1000), into: &state)
    check(state.closed.count == 1 && state.closed.first?.end == .gap && state.closed.first?.startKind == .inferred &&
        state.closed.first?.lastObservedUsedPercent == 40, "non-zero usage cycle closes as gap")
    check(state.current?.id != id && state.current?.startKind == .afterGap &&
        state.current?.firstObservedAt == t.addingTimeInterval(1000) &&
        state.current?.lastObservedUsedPercent == 41 && state.current?.evidence.count == 2, "new window starts at anchor with usage")
    check(state.pendingTransition == nil, "candidate consumed by close")
case "migration":
    // v1 与 v2 存量迁移（线上已落 v2，需能二次迁移）：2 条真实周期（保留）+ 1 条 observedTransition/gap
    // 零用量 stub + 25 条 afterGap/gap 伪周期（一并剔除）+ 滑动异常堆积（压缩）；
    // current/previous/lastRequestStartedAt 原样保留，schemaVersion 升到 3。
    func record(_ start: Double, _ last: Double, _ reset: Double, _ used: Double, ev: [QuotaObservation],
                startKind: QuotaCycleStart, end: QuotaCycleEnd?, lower: Double, upper: Double) -> QuotaCycleRecord {
        QuotaCycleRecord(id: UUID(), startKind: startKind,
            inferredStartAt: startKind == .inferred ? t.addingTimeInterval(reset - 604800) : nil,
            firstObservedAt: t.addingTimeInterval(start), expectedResetAt: t.addingTimeInterval(reset),
            lastObservedAt: t.addingTimeInterval(last), lastObservedUsedPercent: used,
            boundaryLower: t.addingTimeInterval(lower), boundaryUpper: t.addingTimeInterval(upper),
            end: end, incomplete: startKind == .inferred || startKind == .afterGap, evidence: ev)
    }
    func makeFixture(_ version: Int) -> QuotaCycleState {
        var v = QuotaCycleState()
        v.schemaVersion = version
        v.closed.append(record(0, 604700, 604800, 99, ev: [sample(0, 99, 604800)], startKind: .inferred, end: .natural, lower: 604700, upper: 604810))
        v.closed.append(record(604810, 1209500, 1209600, 53, ev: [sample(604810, 41, 1209600), sample(1209500, 53, 1209600)], startKind: .observedTransition, end: .natural, lower: 1209500, upper: 1209700))
        v.closed.append(record(1209700, 1209820, 1209700 + 604800, 0, ev: [sample(1209700, 0, 1209700 + 604800)], startKind: .observedTransition, end: .gap, lower: 1209820, upper: 1210750))
        for i in 0..<25 {
            let at = 1210750.0 + Double(i) * 1020
            let next = i < 24 ? at + 1020 : 1236250
            v.closed.append(record(at, at, at + 604800, 0, ev: [sample(at, 0, at + 604800)], startKind: .afterGap, end: .gap, lower: at, upper: next))
        }
        let anchorReset = 1236250.0 + 604800
        let anchor = sample(1236250, 0, anchorReset), later = sample(1240000, 1, anchorReset)
        v.current = QuotaCycleRecord(id: UUID(), startKind: .afterGap, inferredStartAt: nil,
            firstObservedAt: anchor.observedAt, expectedResetAt: anchor.resetAt, lastObservedAt: later.observedAt,
            lastObservedUsedPercent: 1, boundaryLower: nil, boundaryUpper: nil, end: nil, incomplete: true,
            evidence: [anchor, later])
        v.previous = later
        v.lastRequestStartedAt = later.requestStartedAt
        // pending 须满足 valid() 不变量（迁移前置守卫会校验）：requestStartedAt 不晚于 previous、observedAt 不早于 current.lastObservedAt。
        let pendingFirst = QuotaObservation(requestStartedAt: later.requestStartedAt, observedAt: t.addingTimeInterval(1240010),
            usedPercent: 0, resetAt: t.addingTimeInterval(anchorReset + 130), planType: "plus")
        v.pendingTransition = QuotaPendingTransition(baselineCycleID: v.current!.id, first: pendingFirst, reason: .anomaly)
        for i in 0..<40 {
            let at = 1210000.0 + Double(i) * 130
            v.anomalies.append(sample(at, 0, at + 604800))
        }
        v.anomalies.append(sample(1216210, 7, 1216210 + 604800 + 100000))
        return v
    }
    for version in [1, 2] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = String(repeating: "e", count: 64)
        let source = makeFixture(version)
        let dir = root.appendingPathComponent(key, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONEncoder().encode(source).write(to: dir.appendingPathComponent("history-v1.json"), options: .atomic)
            let store = QuotaCycleStore(root: root) { data, url in try data.write(to: url, options: .atomic) }
            let migrated = try store.load(accountKey: key)
            check(migrated.schemaVersion == 3, "schema upgraded from \(version)")
            check(migrated.closed.count == 2, "zero-usage stub and pseudo cycles dropped (from \(version))")
            check(migrated.closed.map(\.startKind) == [.inferred, .observedTransition] &&
                migrated.closed[0].end == .natural && migrated.closed[0].lastObservedUsedPercent == 99 &&
                migrated.closed[1].end == .natural && migrated.closed[1].lastObservedUsedPercent == 53, "real cycles kept in order (from \(version))")
            check(migrated.anomalies.count == 2 && migrated.anomalies[0].usedPercent == 0 && migrated.anomalies[1].usedPercent == 7, "sliding anomalies compressed, real anomaly kept (from \(version))")
            check(migrated.current?.id == source.current?.id && migrated.current?.lastObservedUsedPercent == 1 &&
                migrated.current?.expectedResetAt == source.current?.expectedResetAt &&
                migrated.current?.evidence == source.current?.evidence && migrated.current?.startKind == .afterGap, "current preserved untouched (from \(version))")
            check(migrated.pendingTransition == nil, "pending cleared (from \(version))")
            check(migrated.previous == source.previous && migrated.lastRequestStartedAt == source.lastRequestStartedAt &&
                migrated.redemptions.isEmpty, "rest preserved (from \(version))")
            try store.save(migrated, accountKey: key)
            let reloaded = try store.load(accountKey: key)
            check(reloaded == migrated, "migrated v3 state roundtrips (from \(version))")
        } catch { check(false, "migration error (from \(version)): \(error)") }
    }
case "migrationInvalidV1":
    // 损坏 v1：迁移前置守卫沿用旧保护语义拒绝加载（invalidState），文件字节保持原样、永不被改写。
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = String(repeating: "f", count: 64)
    var v1 = QuotaCycleState()
    v1.schemaVersion = 1
    let r = QuotaCycleReducer(policy: QuotaCyclePolicy())
    r.ingest(sample(0, 70), into: &v1)
    var bad = v1.current!
    bad.lastObservedUsedPercent = 101
    v1.current = bad
    let dir = root.appendingPathComponent(key, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("history-v1.json")
        let bytes = try JSONEncoder().encode(v1)
        try bytes.write(to: path, options: .atomic)
        let store = QuotaCycleStore(root: root) { data, url in try data.write(to: url, options: .atomic) }
        do {
            _ = try store.load(accountKey: key)
            check(false, "invalid v1 must be rejected")
        } catch QuotaCycleStore.StoreError.invalidState {
            // 预期路径：损坏 v1 不迁移、不加载。
        } catch {
            check(false, "unexpected error: \(error)")
        }
        let after = try Data(contentsOf: path)
        check(after == bytes, "invalid v1 file bytes preserved")
    } catch { check(false, "migrationInvalidV1 error: \(error)") }
default: exit(2)
}
