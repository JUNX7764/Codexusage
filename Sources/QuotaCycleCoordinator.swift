import Foundation
import CryptoKit
import os

enum QuotaHistoryStartup {
    static func make(visualPreview: Bool, create: () -> QuotaCycleCoordinator) -> QuotaCycleCoordinator? {
        visualPreview ? nil : create()
    }
}

struct QuotaCycleSnapshot: Equatable {
    let state: QuotaCycleState
    let isLoading: Bool
    let isSaved: Bool
    var isEmpty: Bool { state.current == nil && state.closed.isEmpty }
}

// 历史读写由串行队列排序。账号切换不等待磁盘，UI 接收前再次核对账号和代次。
final class QuotaCycleCoordinator: Sendable {
    typealias Delivery = @MainActor @Sendable () -> Void
    typealias Scheduler = @Sendable (@escaping Delivery) -> Void

    private struct Selection: Sendable {
        var key: String?
        var generation = 0
        var activation = 0
    }

    private struct Partition {
        var state = QuotaCycleState()
        var canWrite = true
        var saved = true
        var lastSavedAt: Date?
        var savedSemantic: QuotaCycleState?
    }
    private let queue = DispatchQueue(label: "com.local.codex-usage.quota-history", qos: .utility)
    private let selection = OSAllocatedUnfairLock(initialState: Selection())
    private let store: QuotaCycleStore
    private let schedule: Scheduler
    private let deliver: @MainActor @Sendable (QuotaCycleSnapshot) -> Void
    private let reducer = QuotaCycleReducer(policy: QuotaCyclePolicy())
    private let partitions = OSAllocatedUnfairLock(initialState: [String: Partition]())

    init(root: URL, writer: @escaping QuotaCycleStore.Writer,
         schedule: @escaping Scheduler = { DispatchQueue.main.async(execute: $0) },
         deliver: @escaping @MainActor @Sendable (QuotaCycleSnapshot) -> Void) {
        store = QuotaCycleStore(root: root, writer: writer)
        self.schedule = schedule; self.deliver = deliver
    }
    static func accountKey(_ identity: String?) -> String? {
        guard let identity = identity, identity.hasPrefix("account:"),
              let separator = identity.firstIndex(of: "|"),
              separator > identity.index(identity.startIndex, offsetBy: 8),
              identity.index(after: separator) < identity.endIndex else { return nil }
        return SHA256.hash(data: Data(("quota-cycle-v1|" + identity).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func operationHash(_ key: String) -> String {
        SHA256.hash(data: Data(("quota-redemption-v1|" + key).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func accepts(_ key: String?, _ generation: Int, _ token: Int) -> Bool {
        selection.withLock { $0.key == key && $0.generation == generation && $0.activation == token }
    }
    private func publish(_ snapshot: QuotaCycleSnapshot, key: String?, generation: Int, token: Int) {
        schedule { [weak self] in
            guard let self = self, self.accepts(key, generation, token) else { return }
            self.deliver(snapshot)
        }
    }
    private func partition(_ key: String) -> Partition {
        if let existing = partitions.withLock({ $0[key] }) { return existing }
        var result = Partition()
        do { result.state = try store.load(accountKey: key); result.savedSemantic = semantic(result.state) }
        catch { result.canWrite = false; result.saved = false }
        let loaded = result
        partitions.withLock { $0[key] = loaded }
        return result
    }
    private func semantic(_ value: QuotaCycleState) -> QuotaCycleState {
        var result = value
        result.previous = nil; result.lastRequestStartedAt = nil
        if var current = result.current {
            current.lastObservedAt = current.firstObservedAt
            // Deadline drift from a sliding window is maintained in memory and
            // captured at the heartbeat, rather than forcing a write each poll.
            if let first = current.evidence.first { current.expectedResetAt = first.resetAt }
            result.current = current
        }
        return result
    }
    private func save(_ value: inout Partition, key: String, at: Date, force: Bool = false) {
        guard value.canWrite else { return }
        let normalized = semantic(value.state)
        let heartbeat = value.lastSavedAt.map { at.timeIntervalSince($0) >= reducer.policy.heartbeatInterval } ?? true
        guard force || normalized != value.savedSemantic || heartbeat || !value.saved else { return }
        do {
            try store.save(value.state, accountKey: key)
            value.lastSavedAt = at; value.savedSemantic = normalized; value.saved = true
        } catch { value.saved = false }
    }
    func activate(accountIdentity: String?, generation: Int) {
        let key = Self.accountKey(accountIdentity)
        let (changedAccount, token) = selection.withLock { selected in
            let changed = key != selected.key
            if changed { selected.activation += 1 }
            selected.key = key
            selected.generation = generation
            return (changed, selected.activation)
        }
        guard let key = key else {
            publish(QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: false, isSaved: true), key: nil, generation: generation, token: token)
            return
        }
        if changedAccount { publish(QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: true, isSaved: true), key: key, generation: generation, token: token) }
        queue.async {
            let p = self.partition(key)
            self.publish(QuotaCycleSnapshot(state: p.state, isLoading: false, isSaved: p.saved), key: key, generation: generation, token: token)
        }
    }
    func observe(_ sample: QuotaObservation, identity: String, generation: Int) {
        guard let key = Self.accountKey(identity) else { return }
        let token = selection.withLock { $0.activation }
        guard accepts(key, generation, token) else { return }
        queue.async {
            guard self.accepts(key, generation, token) else { return }
            if let snapshot = self.ingest(sample, key: key) {
                self.publish(snapshot, key: key, generation: generation, token: token)
            }
        }
    }
    // 调用方已经复核凭据、代次、请求票据和后台名单。只入原账号队列，不改选择、不发布到当前面板。
    // 若紧接着切入该账号，activate 的读取排在本次写入之后。
    func observeBackground(_ sample: QuotaObservation, identity: String) {
        guard let key = Self.accountKey(identity), selection.withLock({ $0.key != key }) else { return }
        queue.async {
            var slow = sample
            slow.background = true
            _ = self.ingest(slow, key: key)
        }
    }
    private func ingest(_ sample: QuotaObservation, key: String) -> QuotaCycleSnapshot? {
        dispatchPrecondition(condition: .onQueue(queue))
        var p = partition(key)
        let before = p.state
        reducer.ingest(sample, into: &p.state)
        guard before != p.state else { return nil }
        save(&p, key: key, at: sample.observedAt)
        partitions.withLock { [p] in $0[key] = p }
        return QuotaCycleSnapshot(state: p.state, isLoading: false, isSaved: p.saved)
    }
    // A confirmed operation remains a fact for its original partition after a switch.
    func recordRedemption(_ evidence: QuotaRedemptionEvidence, identity: String, generation: Int,
                          completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        guard let key = Self.accountKey(identity) else {
            if let completion = completion { schedule { completion(false) } }
            return
        }
        let token = selection.withLock { $0.activation }
        queue.async {
            var p = self.partition(key)
            let before = p.state
            self.reducer.record(evidence, into: &p.state)
            // A failed write must be retried even if the reducer already holds this
            // event in memory. An unchanged, already-saved event is idempotent.
            if before != p.state || !p.saved {
                self.save(&p, key: key, at: evidence.responseAt, force: true)
                self.partitions.withLock { [p] in $0[key] = p }
                self.publish(QuotaCycleSnapshot(state: p.state, isLoading: false, isSaved: p.saved), key: key, generation: generation, token: token)
            }
            let recorded = p.state.redemptions.contains {
                $0.operationHash == evidence.operationHash &&
                    ($0.status == .reset || ($0.status == evidence.status && $0.responseAt >= evidence.responseAt))
            }
            let saved = recorded && p.saved
            if let completion { self.schedule { completion(saved) } }
        }
    }
    // Test synchronization only; no real sleeps or network.
    func drain(_ completion: @escaping @Sendable () -> Void) { queue.async(execute: completion) }
}
