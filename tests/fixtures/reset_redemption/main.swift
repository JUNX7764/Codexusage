import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: \(message)\n", stderr); exit(1) }
}
func runFixtures() {
    let suiteName = "ResetRedemptionFixture.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName); defaults.synchronize() }
    let store = ResetRedemptionStore(defaults: defaults)
    let now = Date(timeIntervalSince1970: 1000)
    func pending(_ identity: String, _ key: String) -> ResetRedemptionStore.Pending {
        ResetRedemptionStore.Pending(identity: identity, cardID: "card-\(identity)", key: key, createdAt: now, baselineCycleID: nil)
    }
    let a = pending("account:a", "key-a")
    let b = pending("account:b", "key-b")
    let flightA = UUID(), flightB = UUID(), retryA = UUID()
    expect(store.start(a, flightID: flightA), "start A")
    expect(!store.start(a, flightID: flightA), "same account cannot start twice")
    expect(store.start(b, flightID: flightB), "B can start while A in flight")
    expect(store.isInFlight(a.identity) && store.isInFlight(b.identity), "both operations tracked")
    store.finish(a, flightID: flightA, historySaved: false)
    expect(!store.isInFlight(a.identity) && store.isInFlight(b.identity), "A completion does not affect B")
    expect(store.state(for: a.identity) == .pending(a), "unknown A retained")
    expect(!store.start(pending(a.identity, "different-key"), flightID: retryA), "cannot replace unknown key")
    expect(store.start(a, flightID: retryA), "retry reuses the original key")
    expect(store.recordResult(b, flightID: flightB, result: .reset, at: now), "persist B result")
    store.finish(b, flightID: flightB, historySaved: true)
    expect(store.state(for: b.identity) == .none, "resolved B removed independently")
    expect(store.state(for: a.identity) == .pending(a), "B completion leaves A")
    store.finish(b, flightID: flightB, historySaved: true)
    expect(!store.finish(a, flightID: flightA, historySaved: true), "old A callback ignored after retry")
    expect(store.isInFlight(a.identity), "stale completion does not clear A flight")
    expect(store.recordResult(a, flightID: retryA, result: .reset, at: now), "persist A result")
    store.finish(a, flightID: retryA, historySaved: true)
    expect(store.state(for: a.identity) == .none, "resolved A removed")

    let legacy: [String: Any] = ["identity": a.identity, "cardID": a.cardID, "key": a.key,
                                 "createdAt": now, "extra": "preserved"]
    defaults.set(legacy, forKey: "pendingResetRedemptionV1")
    expect(store.state(for: a.identity) == .pending(a), "legacy request migrated")
    expect(defaults.object(forKey: "pendingResetRedemptionV1") == nil, "legacy removed after migration")
    let migrated = defaults.dictionary(forKey: "pendingResetRedemptionsV2")?[a.identity] as? [String: Any]
    expect(migrated?["extra"] as? String == "preserved", "legacy unknown fields retained")
    expect(store.start(a, flightID: flightA), "legacy operation retried")
    expect(store.recordResult(a, flightID: flightA, result: .reset, at: now), "persist migrated result")
    store.finish(a, flightID: flightA, historySaved: true)

    defaults.set(["identity": a.identity, "cardID": "broken"], forKey: "pendingResetRedemptionV1")
    expect(store.state(for: a.identity) == .blocked, "damaged legacy blocks its owner")
    expect(store.state(for: b.identity) == .none, "damaged identified legacy does not block B")
    expect(store.start(b, flightID: flightB), "B can start despite A damaged legacy")
    expect(store.recordResult(b, flightID: flightB, result: .noCredit, at: now), "persist B with damaged A legacy")
    store.finish(b, flightID: flightB, historySaved: true)
    expect(defaults.object(forKey: "pendingResetRedemptionV1") != nil, "damaged legacy preserved")
    defaults.set(["cardID": "broken"], forKey: "pendingResetRedemptionV1")
    expect(store.state(for: b.identity) == .blocked, "unidentified legacy blocks all accounts")
    defaults.set(legacy, forKey: "pendingResetRedemptionV1")
    defaults.set([a.identity: pending(a.identity, "different-key").values], forKey: "pendingResetRedemptionsV2")
    expect(store.state(for: a.identity) == .blocked, "conflicting legacy and V2 block A")
    expect(store.state(for: b.identity) == .none, "conflict does not block B")
    expect(defaults.object(forKey: "pendingResetRedemptionV1") != nil, "conflicting legacy preserved")
    // A synchronize failure leaves an in-process value. Retrying must synchronize it
    // successfully before any network request is allowed.
    defaults.removeObject(forKey: "pendingResetRedemptionV1")
    defaults.removeObject(forKey: "pendingResetRedemptionsV2")
    var syncOK = false
    var syncCalls = 0
    let failing = ResetRedemptionStore(defaults: defaults, synchronize: { syncCalls += 1; return syncOK })
    expect(!failing.start(a, flightID: flightA), "failed initial sync cannot start")
    expect(!failing.start(a, flightID: flightA) && syncCalls == 2, "retry cannot bypass failed sync")
    syncOK = true
    expect(failing.start(a, flightID: flightA), "retry starts only after sync succeeds")
    syncOK = false
    expect(!failing.recordResult(a, flightID: flightA, result: .reset, at: now), "failed result sync is reported")
    expect(failing.finish(a, flightID: flightA, historySaved: false), "failed result sync releases flight")
    guard case .pending(let cached) = failing.state(for: a.identity) else { fatalError("failed sync lost confirmed value") }
    expect(cached.confirmed == .reset, "failed sync retains result in process")
    expect(!failing.start(cached, flightID: retryA), "recovery cannot bypass failed result sync")
    syncOK = true
    expect(failing.start(cached, flightID: retryA), "recovery waits for successful synchronization")
    expect(failing.finish(cached, flightID: retryA, historySaved: false), "failed history releases flight")
    let restarted = ResetRedemptionStore(defaults: defaults)
    guard case .pending(let saved) = restarted.state(for: a.identity) else { fatalError("confirmed pending missing after restart") }
    expect(saved.confirmed == .reset && saved.confirmedAt == now, "confirmed result survives restart")
    expect(restarted.start(saved, flightID: retryA), "confirmed record can be recovered without HTTP")
    expect(restarted.finish(saved, flightID: retryA, historySaved: true), "history acknowledgment clears confirmed")
    expect(restarted.state(for: a.identity) == .none, "cleared after successful history")
    print("ResetRedemptionStore: all fixtures passed")
}
runFixtures()
