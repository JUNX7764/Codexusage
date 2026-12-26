import Foundation

@main
struct AccountQuotaSchedulerRegression {
    @MainActor static func main() {
        let scheduler = AccountQuotaScheduler<Int, String>(limit: 2, matches: ==)
        var started: [String] = []
        var callbacks: [String: @MainActor (String) -> Void] = [:]
        var received: [String] = []
        func start(_ name: String) -> AccountQuotaScheduler<Int, String>.Start {
            { input, done in started.append("\(name):\(input)"); callbacks[name] = done }
        }
        func background(_ name: String, _ input: Int = 1) {
            scheduler.background(key: name, input: input, start: start(name)) { received.append("\(name):\($0)") }
        }
        func finish(_ name: String) { callbacks.removeValue(forKey: name)!(name) }

        background("a"); background("b"); background("c")
        precondition(started == ["a:1", "b:1"])
        background("a"); background("c"); background("c", 2)
        precondition(started.count == 2, "slow background requests must be deduplicated")
        scheduler.active(key: "a", input: 1, start: start("active-a")) { received.append("active:\($0)") }
        scheduler.active(key: "d", input: 1, start: start("d")) { received.append("d:\($0)") }
        precondition(started == ["a:1", "b:1", "d:1"], "active work must reuse matching request or bypass limit")
        finish("a")
        precondition(received.contains("active:a") && started.last == "c:2")
        finish("c"); finish("b"); finish("d")

        background("old", 1)
        scheduler.invalidate(key: "old")
        scheduler.active(key: "old", input: 2, start: start("new")) { received.append("new:\($0)") }
        precondition(started.suffix(2) == ["old:1", "new:2"], "re-login must not reuse stale credentials")
        finish("old"); finish("new")

        background("e"); background("f"); background("g")
        scheduler.setPaused(true)
        finish("e"); finish("f")
        precondition(!started.contains("g:1"), "sleep must discard pending work")
        scheduler.setPaused(false)
        precondition(!started.contains("g:1"), "wake must not replay stale queued work")
        background("g")
        precondition(started.last == "g:1")
        finish("g")

        var revision = 0
        var accepted = 0
        let oldRevision = revision
        scheduler.background(key: "relogin", input: 1, start: start("relogin")) { _ in
            if revision == oldRevision { accepted += 1 }
        }
        scheduler.invalidate(key: "relogin")
        revision += 1
        finish("relogin")
        precondition(accepted == 0, "late results must be rejected after account replacement")

        var wakeResult = ""
        scheduler.background(key: "wake", input: 1, start: start("wake")) { _ in wakeResult = "old" }
        scheduler.setPaused(true)
        scheduler.setPaused(false)
        scheduler.background(key: "wake", input: 1, start: start("duplicate")) { _ in wakeResult = "new" }
        precondition(!started.contains("duplicate:1"), "wake must reuse a matching outstanding request")
        finish("wake")
        precondition(wakeResult == "new", "wake must replace the outdated summary callback")

        // Controlled timings: an active subscriber joins a request started
        // earlier in the background, then redemption invalidates both reads.
        struct Result { let startedAt: Int; let ticket: AccountRequestFreshness.Ticket; let value: String }
        let timed = AccountQuotaScheduler<Int, Result>(matches: ==)
        var freshness = AccountRequestFreshness()
        @MainActor final class TestClock { var now = 10 }
        let clock = TestClock()
        var timedCallbacks: [@MainActor (Result) -> Void] = []
        var tickets: [AccountRequestFreshness.Ticket] = []
        var observed: [(String, Int)] = []
        var completed = 0
        let timedStart: AccountQuotaScheduler<Int, Result>.Start = { _, done in
            let ticket = freshness.begin(key: "A", channel: .quota)
            let started = clock.now
            tickets.append(ticket)
            timedCallbacks.append { result in
                precondition(result.startedAt == started)
                done(result)
            }
        }
        timed.background(key: "A", input: 1, start: timedStart) { _ in }
        clock.now = 20
        timed.active(key: "A", input: 1, start: timedStart) { result in
            completed += 1
            if freshness.accepts(result.ticket, key: "A", channel: .quota) {
                observed.append((result.value, result.startedAt))
            }
        }
        precondition(timedCallbacks.count == 1, "active subscriber must reuse background request")
        let oldCard = freshness.begin(key: "A", channel: .cards)
        // Redemption completes while another account is selected.
        timed.invalidate(key: "A")
        freshness.invalidate(key: "A")
        clock.now = 30
        timed.active(key: "A", input: 1, start: timedStart) { result in
            completed += 1
            if freshness.accepts(result.ticket, key: "A", channel: .quota) {
                observed.append((result.value, result.startedAt))
            }
        }
        let cardAt30 = freshness.begin(key: "A", channel: .cards)
        clock.now = 33
        // The delayed post-redemption read must start even if the first is slow.
        timed.invalidate(key: "A")
        freshness.invalidate(key: "A")
        timed.active(key: "A", input: 1, start: timedStart) { result in
            completed += 1
            if freshness.accepts(result.ticket, key: "A", channel: .quota) {
                observed.append((result.value, result.startedAt))
            }
        }
        let cardAt33 = freshness.begin(key: "A", channel: .cards)
        precondition(timedCallbacks.count == 3, "delayed refresh was swallowed")
        timedCallbacks[2](Result(startedAt: 33, ticket: tickets[2], value: "new"))
        timedCallbacks[1](Result(startedAt: 30, ticket: tickets[1], value: "middle"))
        timedCallbacks[0](Result(startedAt: 10, ticket: tickets[0], value: "old"))
        precondition(completed == 3 && observed.count == 1 && observed[0].0 == "new" && observed[0].1 == 33,
                     "stale completions must finish their groups but never publish")
        precondition(!freshness.accepts(oldCard, key: "A", channel: .cards) &&
                     !freshness.accepts(cardAt30, key: "A", channel: .cards) &&
                     freshness.accepts(cardAt33, key: "A", channel: .cards))

        clock.now = 40
        timed.background(key: "A", input: 1, start: timedStart) { _ in }
        clock.now = 50
        var acceptedStart = 0
        timed.active(key: "A", input: 1, start: timedStart) { result in
            if freshness.accepts(result.ticket, key: "A", channel: .quota) {
                acceptedStart = result.startedAt
            }
        }
        precondition(timedCallbacks.count == 4)
        timedCallbacks[3](Result(startedAt: 40, ticket: tickets[3], value: "shared"))
        precondition(acceptedStart == 40, "reused response must carry the actual network start time")

        let beforeSleep = freshness.begin(key: "A", channel: .cards)
        let official = freshness.begin(key: "A", channel: .official)
        precondition(freshness.accepts(beforeSleep, key: "A", channel: .cards)
                     && !freshness.accepts(beforeSleep, key: "A", channel: .official)
                     && freshness.accepts(official, key: "A", channel: .official),
                     "cards and official usage must have separate tickets")
        freshness.invalidateAll()
        precondition(!freshness.accepts(beforeSleep, key: "A", channel: .cards),
                     "sleep must discard reads from before wake")

        var schedule = RefreshSchedule()
        precondition(schedule.request(manual: false, now: Date()) == .full && schedule.isActive)
        // A switch/wake can start account-scoped work without admitting another
        // full scan through the still-active main schedule.
        precondition(schedule.isActive)
        schedule.abandon()
        precondition(!schedule.isActive)
        print("account quota scheduler: PASS")
    }
}
