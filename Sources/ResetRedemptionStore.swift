import Foundation

/// All methods are called on the main thread. Unknown or conflicting on-disk data is
/// retained and blocks a new request for the affected account.
final class ResetRedemptionStore {
    enum Confirmed: String { case reset, alreadyRedeemed, nothingToReset, noCredit }

    struct Pending: Equatable {
        let identity: String
        let cardID: String
        let key: String
        let createdAt: Date?
        let baselineCycleID: UUID?
        let confirmed: Confirmed?
        let confirmedAt: Date?

        init?(values: [String: Any], expectedIdentity: String? = nil) {
            guard let identity = values["identity"] as? String, identity.hasPrefix("account:"),
                  identity.count > "account:".count, expectedIdentity == nil || identity == expectedIdentity,
                  let cardID = values["cardID"] as? String, !cardID.isEmpty,
                  let key = values["key"] as? String, !key.isEmpty else { return nil }
            let rawConfirmed = values["confirmedStatus"]
            let rawConfirmedAt = values["confirmedAt"]
            let confirmed = (rawConfirmed as? String).flatMap(Confirmed.init(rawValue:))
            let confirmedAt = rawConfirmedAt as? Date
            guard (rawConfirmed == nil && rawConfirmedAt == nil) ||
                  (confirmed != nil && confirmedAt != nil) else { return nil }
            self.confirmed = confirmed; self.confirmedAt = confirmedAt
            self.identity = identity
            self.cardID = cardID
            self.key = key
            self.createdAt = values["createdAt"] as? Date
            self.baselineCycleID = (values["baselineCycleID"] as? String).flatMap(UUID.init(uuidString:))
        }

        init(identity: String, cardID: String, key: String, createdAt: Date, baselineCycleID: UUID?) {
            self.identity = identity; self.cardID = cardID; self.key = key
            self.createdAt = createdAt; self.baselineCycleID = baselineCycleID
            self.confirmed = nil; self.confirmedAt = nil
        }

        var values: [String: Any] {
            var result: [String: Any] = ["identity": identity, "cardID": cardID, "key": key]
            if let createdAt = createdAt { result["createdAt"] = createdAt }
            if let baselineCycleID = baselineCycleID { result["baselineCycleID"] = baselineCycleID.uuidString }
            if let confirmed = confirmed, let confirmedAt = confirmedAt {
                result["confirmedStatus"] = confirmed.rawValue; result["confirmedAt"] = confirmedAt
            }
            return result
        }
    }

    enum State: Equatable { case none, pending(Pending), blocked }
    private let defaults: UserDefaults
    private let synchronize: () -> Bool
    private let legacyKey = "pendingResetRedemptionV1"
    private let accountsKey = "pendingResetRedemptionsV2"
    private var inFlight: [String: UUID] = [:]

    init(defaults: UserDefaults = .standard, synchronize: (() -> Bool)? = nil) {
        self.defaults = defaults
        self.synchronize = synchronize ?? { defaults.synchronize() }
    }

    private func accounts() -> [String: Any]? {
        guard let raw = defaults.object(forKey: accountsKey) else { return [:] }
        return raw as? [String: Any]
    }

    func state(for identity: String) -> State {
        guard var records = accounts() else { return .blocked }
        if let raw = defaults.object(forKey: legacyKey) {
            guard let legacy = raw as? [String: Any],
                  let legacyIdentity = legacy["identity"] as? String,
                  legacyIdentity.hasPrefix("account:"), legacyIdentity.count > "account:".count else { return .blocked }
            if let pending = Pending(values: legacy) {
                if let existing = records[legacyIdentity] {
                    guard let values = existing as? [String: Any],
                          let other = Pending(values: values, expectedIdentity: legacyIdentity),
                          other.key == pending.key, other.cardID == pending.cardID else {
                        return legacyIdentity == identity ? .blocked : stateWithoutLegacy(identity, records: records)
                    }
                } else {
                    records[legacyIdentity] = legacy // preserve original fields
                    defaults.set(records, forKey: accountsKey)
                    guard synchronize() else { return .blocked }
                }
                defaults.removeObject(forKey: legacyKey)
                if !synchronize() {
                    defaults.set(legacy, forKey: legacyKey)
                    return .blocked
                }
            } else if legacyIdentity == identity {
                return .blocked
            }
        }
        return stateWithoutLegacy(identity, records: records)
    }

    private func stateWithoutLegacy(_ identity: String, records: [String: Any]) -> State {
        guard let raw = records[identity] else { return .none }
        guard let values = raw as? [String: Any], let pending = Pending(values: values, expectedIdentity: identity) else { return .blocked }
        return .pending(pending)
    }

    func isInFlight(_ identity: String) -> Bool { inFlight[identity] != nil }

    /// Persists the operation before the network request. An existing unknown
    /// operation may only be reused, never replaced with another idempotency key.
    func start(_ pending: Pending, flightID: UUID) -> Bool {
        guard !isInFlight(pending.identity) else { return false }
        switch state(for: pending.identity) {
        case .blocked: return false
        case .pending(let existing): guard existing == pending else { return false }
        case .none:
            guard var records = accounts() else { return false }
            records[pending.identity] = pending.values
            defaults.set(records, forKey: accountsKey)
        }
        // A failed earlier synchronize may have left a value in the process cache.
        // Never send even an existing request until it is durable.
        guard synchronize() else { return false }
        inFlight[pending.identity] = flightID
        return true
    }

    /// Persist an explicit server result before recording it in cycle history.
    /// Failed writes leave the in-memory result intact for a later retry.
    func recordResult(_ pending: Pending, flightID: UUID, result: Confirmed, at: Date) -> Bool {
        guard inFlight[pending.identity] == flightID,
              case .pending(let stored) = state(for: pending.identity), stored == pending,
              var records = accounts(), var values = records[pending.identity] as? [String: Any] else { return false }
        values["confirmedStatus"] = result.rawValue
        values["confirmedAt"] = at
        records[pending.identity] = values
        defaults.set(records, forKey: accountsKey)
        return synchronize()
    }

    /// Only an acknowledged history write may clear a confirmed request.
    @discardableResult
    func finish(_ pending: Pending, flightID: UUID, historySaved: Bool) -> Bool {
        guard inFlight[pending.identity] == flightID else { return false }
        inFlight.removeValue(forKey: pending.identity)
        guard historySaved, case .pending(let stored) = state(for: pending.identity),
              stored.key == pending.key, stored.cardID == pending.cardID,
              stored.confirmed != nil, var records = accounts() else { return true }
        let old = records.removeValue(forKey: pending.identity)
        defaults.set(records, forKey: accountsKey)
        if !synchronize(), let old = old {
            records[pending.identity] = old
            defaults.set(records, forKey: accountsKey)
        }
        return true
    }
}
