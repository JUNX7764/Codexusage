import Foundation
import CryptoKit

enum QuotaHistoryStartup {
    static func make(visualPreview: Bool, create: () -> QuotaCycleCoordinator) -> QuotaCycleCoordinator? {
        visualPreview ? nil : create()
    }
}

struct QuotaCycleSnapshot: Equatable {
    let state: QuotaCycleState
    let isLoading: Bool
    let isSaved: Bool
    // 两种面板共用同一份展示记录。修复旧版合并的轮次只影响展示，不改存档或用卡归属。
    let records: [QuotaCycleRecord]
    var confirmedResetPosts: [Date] = []
    var isEmpty: Bool { records.isEmpty }

    // 公共消息只能辅助说明已经观测到的提前重置，不能产生新周期、推断用卡或改写额度。
    enum Reason: Equatable {
        case natural, redeemed, early, possibleOfficial(Date), unknown, planChange
        case running, expired, pending, pendingPlan
    }

    func reason(for cycle: QuotaCycleRecord, now: Date) -> Reason {
        switch cycle.end {
        case .natural: return .natural
        case .redeemed: return .redeemed
        case .unconfirmed: return .planChange
        case nil:
            if cycle.id == state.current?.id, let pending = state.pendingTransition {
                return pending.reason == .planChange ? .pendingPlan : .pending
            }
            return cycle.expectedResetAt <= now ? .expired : .running
        case .gap, .earlyUnknown: break
        }
        guard let lower = cycle.boundaryLower, let upper = cycle.boundaryUpper else {
            return cycle.end == .earlyUnknown ? .early : .unknown
        }
        if cycle.end == .gap {
            let policy = QuotaCyclePolicy()
            guard cycle.expectedResetAt.timeIntervalSince(upper) > policy.resetJitter,
                  let index = records.firstIndex(where: { $0.id == cycle.id }),
                  index + 1 < records.count, let next = records[index + 1].evidence.first,
                  next.observedAt == upper, let plan = cycle.evidence.last?.planType, next.planType == plan,
                  next.resetAt.timeIntervalSince(cycle.expectedResetAt) > policy.resetJitter,
                  cycle.lastObservedUsedPercent - next.usedPercent >= policy.meaningfulDrop else { return .unknown }
        }
        // 跨日长缺口或有用卡证据时，不能单凭公开帖时间判断来源。
        guard upper.timeIntervalSince(lower) <= 86400, upper < cycle.expectedResetAt,
              !state.redemptions.contains(where: {
                  ($0.status == .reset || $0.status == .alreadyRedeemed) &&
                  $0.responseAt >= lower && $0.responseAt <= upper
              }), let post = confirmedResetPosts.first(where: { $0 > lower && $0 <= upper && $0 <= now })
        else { return .early }
        return .possibleOfficial(post)
    }

    init(state: QuotaCycleState, isLoading: Bool, isSaved: Bool) {
        self.state = state
        self.isLoading = isLoading
        self.isSaved = isSaved
        let policy = QuotaCyclePolicy()
        var rows: [QuotaCycleRecord] = []
        for cycle in state.closed { cycle.appendDisplayRecords(to: &rows, policy: policy) }
        state.current?.appendDisplayRecords(to: &rows, policy: policy)
        records = rows
    }
}

private extension QuotaCycleRecord {
    // 存档去重后没有连续心跳，不能直接重放。只认长缺口后的归零、截止时间明显前移，
    // 且新截止时间下又有独立正用量。连续空闲读数只形成一个边界。
    func appendDisplayRecords(to rows: inout [QuotaCycleRecord], policy: QuotaCyclePolicy) {
        guard evidence.count >= 3 else { rows.append(self); return }
        var start = 0
        var lastPositive: Int?
        for i in evidence.indices where evidence[i].usedPercent > 0 {
            defer { lastPositive = i }
            guard let prior = lastPositive, i > prior + 1 else { continue }
            let old = evidence[prior], first = evidence[prior + 1]
            let anchor = evidence[i - 1], next = evidence[i]
            guard old.usedPercent >= policy.meaningfulDrop, old.planType != nil,
                  first.observedAt.timeIntervalSince(old.observedAt) > policy.maximumContinuousGap,
                  next.observedAt.timeIntervalSince(anchor.observedAt) >= policy.confirmationMinDelay,
                  abs(next.resetAt.timeIntervalSince(anchor.resetAt)) <= policy.resetJitter,
                  next.resetAt.timeIntervalSince(old.resetAt) > policy.resetJitter,
                  evidence[(prior + 1)...i].allSatisfy({ $0.planType == old.planType &&
                      $0.resetAt.timeIntervalSince(old.resetAt) > policy.resetJitter }) else { continue }
            // ID 必须跨刷新稳定，末段沿用原 ID，保证选中状态和当前轮标记一致。
            let digest = SHA256.hash(data: Data("quota-gap|\(id)|\(prior)".utf8))
            let segmentID = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            rows.append(QuotaCycleRecord(id: segmentID, startKind: start == 0 ? startKind : .afterGap,
                inferredStartAt: start == 0 ? inferredStartAt : nil, firstObservedAt: evidence[start].observedAt,
                expectedResetAt: old.resetAt, lastObservedAt: old.observedAt,
                lastObservedUsedPercent: old.usedPercent, boundaryLower: old.observedAt,
                boundaryUpper: first.observedAt, end: .gap, incomplete: true,
                evidence: Array(evidence[start...prior])))
            start = prior + 1
        }
        guard start > 0 else { rows.append(self); return }
        var tail = self
        tail.startKind = .afterGap
        tail.inferredStartAt = nil
        tail.firstObservedAt = evidence[start].observedAt
        tail.incomplete = true
        tail.evidence = Array(evidence[start...])
        rows.append(tail)
    }
}

// All state and I/O belong to queue. The lock guards activation synchronously, including
// a second check after scheduling UI delivery, so stale callbacks cannot leak accounts.
final class QuotaCycleCoordinator {
    typealias Scheduler = (@escaping () -> Void) -> Void
    private struct Partition {
        var state = QuotaCycleState()
        var canWrite = true
        var saved = true
        var lastSavedAt: Date?
        var savedSemantic: QuotaCycleState?
    }
    private let queue = DispatchQueue(label: "com.local.codex-usage.quota-history", qos: .utility)
    private let lock = NSLock()
    private let store: QuotaCycleStore
    private let schedule: Scheduler
    private let deliver: (QuotaCycleSnapshot) -> Void
    private let reducer = QuotaCycleReducer(policy: QuotaCyclePolicy())
    private var activeKey: String?
    private var activeGeneration = 0
    private var activation = 0
    private var partitions: [String: Partition] = [:] // queue only

    init(root: URL, writer: @escaping QuotaCycleStore.Writer,
         schedule: @escaping Scheduler = { DispatchQueue.main.async(execute: $0) },
         deliver: @escaping (QuotaCycleSnapshot) -> Void) {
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
        lock.lock(); defer { lock.unlock() }
        return activeKey == key && activeGeneration == generation && activation == token
    }
    private func publish(_ snapshot: QuotaCycleSnapshot, key: String?, generation: Int, token: Int) {
        schedule { [weak self] in
            guard let self = self, self.accepts(key, generation, token) else { return }
            self.deliver(snapshot)
        }
    }
    private func partition(_ key: String) -> Partition {
        if let existing = partitions[key] { return existing }
        var result = Partition()
        do { result.state = try store.load(accountKey: key); result.savedSemantic = semantic(result.state) }
        catch { result.canWrite = false; result.saved = false }
        partitions[key] = result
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
        lock.lock()
        let changedAccount = key != activeKey
        if changedAccount { activation += 1 }
        activeKey = key; activeGeneration = generation; let token = activation
        lock.unlock()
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
        lock.lock(); let token = activation; lock.unlock()
        guard accepts(key, generation, token) else { return }
        queue.async {
            guard self.accepts(key, generation, token) else { return }
            var p = self.partition(key)
            let before = p.state
            self.reducer.ingest(sample, into: &p.state)
            guard before != p.state else { return }
            self.save(&p, key: key, at: sample.observedAt)
            self.partitions[key] = p
            self.publish(QuotaCycleSnapshot(state: p.state, isLoading: false, isSaved: p.saved), key: key, generation: generation, token: token)
        }
    }
    // A confirmed operation remains a fact for its original partition after a switch.
    func recordRedemption(_ evidence: QuotaRedemptionEvidence, identity: String, generation: Int,
                          completion: ((Bool) -> Void)? = nil) {
        guard let key = Self.accountKey(identity) else {
            if let completion = completion { schedule { completion(false) } }
            return
        }
        lock.lock(); let token = activation; lock.unlock()
        queue.async {
            var p = self.partition(key)
            let before = p.state
            self.reducer.record(evidence, into: &p.state)
            // A failed write must be retried even if the reducer already holds this
            // event in memory. An unchanged, already-saved event is idempotent.
            if before != p.state || !p.saved {
                self.save(&p, key: key, at: evidence.responseAt, force: true)
                self.partitions[key] = p
                self.publish(QuotaCycleSnapshot(state: p.state, isLoading: false, isSaved: p.saved), key: key, generation: generation, token: token)
            }
            let recorded = p.state.redemptions.contains {
                $0.operationHash == evidence.operationHash &&
                    ($0.status == .reset || ($0.status == evidence.status && $0.responseAt >= evidence.responseAt))
            }
            if let completion = completion { self.schedule { completion(recorded && p.saved) } }
        }
    }
    // Test synchronization only; no real sleeps or network.
    func drain(_ completion: @escaping () -> Void) { queue.async(execute: completion) }
}
