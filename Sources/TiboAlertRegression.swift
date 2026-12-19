import Foundation

enum TiboAlertRegression {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run() throws {
        func expect(_ value: Bool, _ context: String) throws {
            if !value { throw Failure(description: "Tibo alerts: \(context)") }
        }
        let now = ISO8601DateFormatter().date(from: "2026-12-19T16:00:00+08:00")!
        let start = now + 36_000
        let end = start + 21_600
        let preview = TiboEvent(id: "window", type: "direct_reset", status: "announced",
            title: "预告", estimateLabel: nil, estimateFrom: start, estimateThrough: end,
            presentationStatus: nil, occurredAt: now, link: "")
        let history = TiboEvent(id: "old", type: "direct_reset", status: "confirmed",
            title: "已确认", estimateLabel: nil, estimateFrom: nil, estimateThrough: nil,
            presentationStatus: nil, occurredAt: now - 30, link: "")
        var state = TiboAlertState()
        let initial = state.ingest([preview, history], now: now, oneHour: true)
        try expect(initial.count == 1 && !initial[0].confirmed && initial[0].matches(preview)
            && initial[0].detail == "预计 12月20日 02:00–08:00（北京时间）", "first fetch vs. historical records")
        // Exercise the actual preferences keys and state restoration without touching the app domain.
        let defaults = MemoryDefaults(suiteName: "TiboRegression.\(UUID().uuidString)")!
        let inbox = TiboAlertCenter(defaults: defaults)
        inbox.ingest([preview, history], now: now)
        let restored = TiboAlertCenter(defaults: defaults)
        try expect(restored.banner == initial.first && restored.bell == initial.first, "restore unread")
        restored.dismiss(initial[0].key)
        let reopened = TiboAlertCenter(defaults: defaults)
        reopened.ingest([preview, history], now: now + 300)
        try expect(reopened.unread.isEmpty, "read notification returned after relaunch")
        defaults.set(false, forKey: TiboAlertCenter.Option.bell.defaultsKey)
        let noBell = TiboAlertCenter(defaults: defaults)
        var laterPreview = preview
        laterPreview.id = "later"
        noBell.ingest([laterPreview], now: now + 600)
        try expect(noBell.bell == nil && noBell.banner != nil, "saved preference affected another channel")

        let data = try JSONEncoder().encode(state)
        state = try JSONDecoder().decode(TiboAlertState.self, from: data)
        var reworded = preview
        reworded.title = "更新措辞"
        reworded.estimateLabel = "更新预估文案"
        reworded.link = "https://example.invalid"
        try expect(state.ingest([history, reworded], now: now + 300, oneHour: true).isEmpty &&
            state.unread == initial, "polling, restart and reordering must not resend")
        state.markRead(initial[0].key)
        try expect(state.ingest([preview], now: now + 600, oneHour: true).isEmpty && state.unread.isEmpty,
                   "read state lost")
        var revised = preview
        revised.estimateThrough = end + 3600
        let update = state.ingest([revised, revised], now: now + 900, oneHour: true)
        try expect(update.count == 1 && update[0].title.contains("更新") && update[0].matches(revised)
            && !update[0].matches(preview), "time change must replace exactly one alert")
        try expect(state.ingest([revised], now: start - 3601, oneHour: true).isEmpty &&
            state.ingest([revised], now: start - 3600, oneHour: false).isEmpty, "disabled or premature advance")
        let warning = state.ingest([revised], now: start - 3300, oneHour: true)
        try expect(warning.count == 1 && warning[0].matches(revised) && warning[0].key != update[0].key &&
            state.unread == warning, "304 should still test the one-hour window")
        try expect(state.ingest([revised], now: start - 300, oneHour: true).isEmpty, "repeated advance")
        state.expire(now: start)
        try expect(state.unread.isEmpty, "stale advance reminder")
        var multiple = TiboAlertState()
        var cards = preview
        cards.id = "cards"
        cards.type = "reset_credit"
        cards.estimateFrom = start + 86_400
        cards.estimateThrough = end + 86_400
        let pair = multiple.ingest([preview, cards], now: now, oneHour: true)
        try expect(Set(pair.map(\.key)) == [preview.alertKey, cards.alertKey], "independent forecasts")
        let change = multiple.ingest([cards, revised], now: now + 300, oneHour: true)
        try expect(change.count == 1 && change[0].matches(revised) && multiple.unread.count == 2 &&
            multiple.unread.contains { $0.matches(cards) }, "a revision must leave other forecasts intact")
        let early = multiple.ingest([cards, revised], now: start - 3600, oneHour: true)
        try expect(early.count == 1 && early[0].matches(revised) && multiple.unread.count == 2 &&
            multiple.unread.contains { $0.matches(cards) }, "advance must leave other forecasts intact")
        let later = multiple.ingest([cards], now: start + 86_400 - 3600, oneHour: true)
        try expect(later.count == 1 && later[0].matches(cards) && multiple.unread == later,
                   "independent advance for second forecast")
        let snapshot = initial[0]
        try expect(!snapshot.isSuperseded(by: [], now: now) &&
            !snapshot.isSuperseded(by: [cards, reworded], now: now) &&
            snapshot.isSuperseded(by: [revised], now: now) &&
            snapshot.isSuperseded(by: [], now: end), "viewed forecast expiry or revision")

        var late = TiboAlertState()
        try expect(late.ingest([preview], now: start - 2000, oneHour: true).count == 1 &&
            late.ingest([preview], now: start - 1700, oneHour: true).isEmpty, "double alert on late first sight")
        try expect(late.ingest([preview], now: end, oneHour: true).isEmpty &&
            late.unread.isEmpty, "expired window cannot auto-confirm")

        var alerts = TiboAlertState()
        _ = alerts.ingest([preview], now: now, oneHour: false)
        var confirmation = history
        confirmation.id = "separate"
        confirmation.occurredAt = now + 300
        let other = alerts.ingest([confirmation, preview], now: now + 300, oneHour: false)
        try expect(other.count == 1 && other[0].confirmed && alerts.unread.count == 2,
                   "unrelated confirmation must not hide a future forecast")
        alerts.markRead(other[0].key)
        confirmation.id = "within"
        confirmation.occurredAt = start + 10
        let current = alerts.ingest([confirmation, preview], now: start + 300, oneHour: false)
        try expect(current.count == 1 && current[0].confirmed && alerts.unread == current,
                   "new confirmation ID must resolve a matching time window")
        confirmation.type = "reset_credit"
        let credit = alerts.ingest([confirmation], now: start + 600, oneHour: false)
        try expect(credit.count == 1 && credit[0].title.contains("重置卡") && alerts.unread.first == credit.first,
                   "credit notice must be distinct from direct reset")
        var alternate = TiboAlertState()
        _ = alternate.ingest([preview], now: now, oneHour: false)
        var same = preview
        same.status = "confirmed"
        let done = alternate.ingest([same], now: now + 300, oneHour: false)
        try expect(done.count == 1 && done[0].confirmed && alternate.unread == done,
                   "same ID announcement-to-confirmation change")

        try expect(snapshot.isSuperseded(by: [same], now: now + 300),
                   "viewed forecast should not survive same-ID confirmation")
        var future = same
        future.occurredAt = start
        var chronology = TiboAlertState()
        _ = chronology.ingest([preview], now: now, oneHour: false)
        try expect(chronology.ingest([future], now: now + 300, oneHour: false).isEmpty &&
            chronology.unread == initial && !snapshot.isSuperseded(by: [future], now: now + 300),
                   "future confirmation must not replace active forecast")
        same.occurredAt = nil
        try expect(chronology.ingest([same], now: now + 600, oneHour: false).count == 1,
                   "known forecast may transition without confirmation timestamp")

        var anonymous = preview
        anonymous.id = ""
        var missing = TiboAlertState()
        let first = missing.ingest([anonymous], now: now, oneHour: false)
        try expect(first.count == 1 && first[0].matches(anonymous) && !first[0].matches(preview) &&
            missing.ingest([anonymous], now: now + 300, oneHour: false).isEmpty, "missing ID fallback")
        _ = missing.ingest([], now: now + 600, oneHour: false)
        try expect(missing.unread == first, "empty response is not explicit withdrawal")
        anonymous.status = "cancelled"
        try expect(missing.ingest([anonymous], now: now + 900, oneHour: true).isEmpty &&
            missing.unread.isEmpty && first[0].isSuperseded(by: [anonymous], now: now + 900),
                   "explicit cancellation")
        var likely = preview
        likely.presentationStatus = "likely_completed"
        var backfill = history
        backfill.id = "older"
        backfill.occurredAt = now - 90_000
        try expect(missing.ingest([likely, backfill], now: now + 1200, oneHour: true).isEmpty,
                   "no alert for guessed completion or backfill")
    }
}

private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
}
