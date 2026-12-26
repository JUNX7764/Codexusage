import Foundation
import os

/// Main-thread request broker: active quota requests bypass the background
/// limit and reuse a matching in-flight request. Background work never joins
/// the main refresh group and queued work is discarded on sleep or changes.
@MainActor
final class AccountQuotaScheduler<Input, Output> {
    typealias Start = @MainActor (Input, @escaping @MainActor @Sendable (Output) -> Void) -> Void
    private final class Flight {
        let key: String
        let input: Input
        let background: Bool
        var valid = true
        var completions: [(Output) -> Void] = []
        var backgroundCompletion: ((Output) -> Void)?
        init(key: String, input: Input, background: Bool, completion: @escaping (Output) -> Void) {
            self.key = key; self.input = input; self.background = background
            if background { backgroundCompletion = completion } else { completions = [completion] }
        }
    }
    private struct Pending {
        let key: String
        let input: Input
        let start: Start
        let completion: (Output) -> Void
    }
    private let matches: (Input, Input) -> Bool
    private let limit: Int
    private var flights: [Flight] = []
    private var pending: [Pending] = []
    private var paused = false

    init(limit: Int = 2, matches: @escaping (Input, Input) -> Bool) {
        self.limit = max(1, limit); self.matches = matches
    }
    private func matchingFlight(key: String, input: Input) -> Flight? {
        flights.first { $0.valid && $0.key == key && matches($0.input, input) }
    }
    func active(key: String, input: Input, start: @escaping Start, completion: @escaping (Output) -> Void) {
        pending.removeAll { $0.key == key }
        if let flight = matchingFlight(key: key, input: input) {
            flight.completions.append(completion)
        } else {
            launch(key: key, input: input, background: false, start: start, completion: completion)
        }
    }
    func background(key: String, input: Input, start: @escaping Start, completion: @escaping (Output) -> Void) {
        guard !paused else { return }
        if let flight = matchingFlight(key: key, input: input) {
            flight.backgroundCompletion = completion
            return
        }
        pending.removeAll { $0.key == key }
        pending.append(Pending(key: key, input: input, start: start, completion: completion))
        drain()
    }
    func discardPending() { pending.removeAll() }
    func invalidate(key: String) {
        pending.removeAll { $0.key == key }
        for flight in flights where flight.key == key { flight.valid = false }
    }
    func invalidateAll() {
        discardPending()
        for flight in flights { flight.valid = false }
    }
    func setPaused(_ value: Bool) {
        paused = value
        if value { discardPending() } else { drain() }
    }
    private func drain() {
        while !paused && !pending.isEmpty && flights.lazy.filter({ $0.background }).count < limit {
            let item = pending.removeFirst()
            launch(key: item.key, input: item.input, background: true, start: item.start, completion: item.completion)
        }
    }
    private func launch(key: String, input: Input, background: Bool, start: @escaping Start,
                        completion: @escaping (Output) -> Void) {
        let flight = Flight(key: key, input: input, background: background, completion: completion)
        flights.append(flight)
        start(input) { [weak self, flight] output in
            guard let self else { return }
            self.flights.removeAll { $0 === flight }
            flight.backgroundCompletion?(output)
            for completion in flight.completions { completion(output) }
            self.drain()
        }
    }
}

/// Tickets are assigned when a request actually starts, not when a subscriber
/// joins it. A later start or a mutation invalidates earlier responses.
struct AccountRequestFreshness {
    enum Channel { case quota, cards, official }
    struct Ticket: Equatable {
        fileprivate let epoch: Int
        fileprivate let sequence: Int
    }
    private var epoch = 0
    private var nextSequence = 0
    private var latest: [String: [Channel: Ticket]] = [:]
    mutating func begin(key: String, channel: Channel) -> Ticket {
        nextSequence += 1
        let ticket = Ticket(epoch: epoch, sequence: nextSequence)
        latest[key, default: [:]][channel] = ticket
        return ticket
    }
    func accepts(_ ticket: Ticket, key: String, channel: Channel) -> Bool {
        ticket.epoch == epoch && latest[key]?[channel] == ticket
    }
    mutating func invalidate(key: String) { latest[key] = nil }
    mutating func invalidateAll() { epoch += 1; latest.removeAll() }
}

/// Owned by AppDelegate on the main thread. Keep the five-minute cadence even if
/// a quota request overlaps a deadline. Several missed deadlines coalesce.
struct RefreshSchedule {
    enum Work: Equatable { case quota, full }
    private let interval: TimeInterval = 300
    private var nextDue: Date?
    private var lastTick: Date?
    private var active = false
    private var pendingFull = false
    var isActive: Bool { active }

    mutating func abandon() { active = false; pendingFull = false }

    mutating func request(manual: Bool, now: Date) -> Work? {
        if let last = lastTick, now < last { nextDue = nil }
        lastTick = now
        let due = nextDue.map { now >= $0 } ?? true
        if due {
            let previous = nextDue ?? now
            let intervals = floor(now.timeIntervalSince(previous) / interval) + 1
            nextDue = previous.addingTimeInterval(intervals * interval)
        }
        let full = manual || due
        if active {
            pendingFull = pendingFull || full
            return nil
        }
        active = true
        return full ? .full : .quota
    }

    mutating func finish() -> Work? {
        if pendingFull {
            pendingFull = false
            return .full
        }
        active = false
        return nil
    }
}

/// Coalesces immutable snapshots received while storage is busy. Encoding, I/O
/// and successful-write deduplication are owned by the serial writer queue.
/// Optional `volatileKeys` (e.g. `lastAttemptAt`) are excluded from the deduplication
/// digest so idle polls do not rewrite disk; a full snapshot is still persisted
/// whenever any non-volatile field changes or `heartbeatInterval` elapses.
final class StatusSnapshotWriter: Sendable {
    typealias Snapshot = [String: any Sendable]
    // 每轮额度成功都会推进两个时间字段，只有时间变化时跟随五分钟心跳落盘。
    static let pollingTimestamps: Set<String> = ["lastAttemptAt", "quotaLastSuccess"]
    private let queue = DispatchQueue(label: "com.local.codex-usage.status", qos: .utility)
    private struct State: Sendable {
        var pending: Snapshot?
        var running = false
        var savedDigest: Data?
        var lastWrittenAt: Date?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let volatileKeys: Set<String>
    private let heartbeatInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let write: @Sendable (Data) throws -> Void

    init(volatileKeys: Set<String> = [],
         heartbeatInterval: TimeInterval = 300,
         now: @escaping @Sendable () -> Date = { Date() },
         write: @escaping @Sendable (Data) throws -> Void) {
        self.volatileKeys = volatileKeys
        self.heartbeatInterval = heartbeatInterval
        self.now = now
        self.write = write
    }

    func submit(_ snapshot: Snapshot) {
        state.withLock { state in
            state.pending = snapshot
            guard !state.running else { return }
            state.running = true
            // 一次完成标记和入队，防止另一个提交者提前返回，退出时先于写任务排空队列。
            queue.async { self.drainPending() }
        }
    }

    private func takePending() -> (Snapshot, Data?, Date?)? {
        state.withLock { state in
            guard let next = state.pending else {
                state.running = false
                return nil
            }
            state.pending = nil
            return (next, state.savedDigest, state.lastWrittenAt)
        }
    }

    private func drainPending() {
        // 只在锁内取出待写快照或登记写入结果。编码及磁盘阻塞不会卡住主线程提交。
        while let (snapshot, savedDigest, lastWrittenAt) = takePending() {
            do {
                let digest: Data
                let preEncoded: Data?
                if volatileKeys.isEmpty {
                    let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys, .prettyPrinted])
                    digest = data
                    preEncoded = data
                } else {
                    var semantic = snapshot
                    for key in volatileKeys { semantic.removeValue(forKey: key) }
                    digest = try JSONSerialization.data(withJSONObject: semantic, options: [.sortedKeys])
                    preEncoded = nil
                }
                let timestamp = now()
                let heartbeatDue = !volatileKeys.isEmpty && (lastWrittenAt.map {
                    let elapsed = timestamp.timeIntervalSince($0)
                    return elapsed >= heartbeatInterval || elapsed < 0
                } ?? true)
                if digest != savedDigest || heartbeatDue {
                    let data = try preEncoded ?? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys, .prettyPrinted])
                    try write(data)
                    state.withLock {
                        $0.savedDigest = digest
                        $0.lastWrittenAt = timestamp
                    }
                }
            } catch {
                NSLog("[CodexUsage] status write failed: %@", error.localizedDescription)
            }
        }
    }

    func waitForWrites() { queue.sync {} }
}
