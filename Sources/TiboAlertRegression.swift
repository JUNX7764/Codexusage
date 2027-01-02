import AppKit

enum TiboAlertRegression {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    @MainActor static func run() throws {
        func expect(_ value: Bool, _ context: String) throws {
            if !value { throw Failure(description: "Tibo alerts: \(context)") }
        }
        // 不初始化系统通知中心，独立检查投递来源和两个入口的标识边界。
        let notificationCenter = NSObject(), unrelatedCenter = NSObject()
        func destination(_ id: String, immediate: Bool = true, from sender: NSObject) -> TiboNotifications.Destination? {
            TiboNotifications.Destination(id: id, immediate: immediate,
                source: ObjectIdentifier(sender), registered: ObjectIdentifier(notificationCenter))
        }
        try expect(destination("tibo.event.1", from: notificationCenter) == .tibo("event.1") &&
                   destination("reset-expiry.2", from: notificationCenter) == .expiry("reset-expiry.2"), "notification routing")
        for id in ["tibo.", "reset-expiry.", "", "other.tibo.event"] {
            try expect(destination(id, from: notificationCenter) == nil, "accepted an invalid notification")
        }
        for id in ["tibo.1", "reset-expiry.2"] {
            try expect(destination(id, immediate: false, from: notificationCenter) == nil &&
                       destination(id, from: unrelatedCenter) == nil, "accepted unrelated notification")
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
        func enabledOptions(_ center: TiboAlertCenter) -> Set<TiboAlertCenter.Option> {
            Set(center.settingsMenu().items.compactMap { item in
                item.state == .on ? item.representedObject as? TiboAlertCenter.Option : nil
            })
        }
        try expect(enabledOptions(inbox) == [.system, .bell, .banner], "changed alert defaults")
        let customized = MemoryDefaults(suiteName: "TiboRegression.\(UUID().uuidString)")!
        customized.set(false, forKey: TiboAlertCenter.Option.system.defaultsKey)
        customized.set(true, forKey: TiboAlertCenter.Option.oneHour.defaultsKey)
        try expect(enabledOptions(TiboAlertCenter(defaults: customized)) == [.bell, .banner, .oneHour],
                   "overrode saved notification choices")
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
        let windows = [cards, preview]
        for sample in [now, start, end - 1] {
            let rows = TiboDisplay.rows(windows, now: sample)
            try expect(rows.count == 1 && rows.first?.kind == .forecast && rows.first?.event?.id == preview.id,
                       "most imminent or already running window must precede a later forecast")
        }
        let atEnd = TiboDisplay.rows(windows, now: end)
        try expect(atEnd.map(\.kind) == [.forecast, .pending] && atEnd.last?.event?.id == preview.id,
                   "at the exact deadline the previous forecast must return to history")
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

        // 按公开接口结构构造三个阶段，不依赖网络或真实帖子。
        let original = ["id": "post-a", "stage": "预告", "url": "https://example.invalid/announcement"]
        let stamp = "2026-12-20T02:05:00.000+08:00"
        let post = ["id": "post-b", "stage": "确认完成", "author": "fixture",
                    "publishedAt": stamp, "url": "https://example.invalid/confirmation"]
        let feed: [[String: Any]] = [
            ["id": "a", "type": "direct_reset", "title": "预告", "status": "announced",
             "presentation": ["status": "announced"], "posts": [original],
             "estimate": ["from": "2026-12-20T02:00:00.000+08:00", "through": "2026-12-20T08:00:00.000+08:00"]],
            ["id": "b", "type": "direct_reset", "title": "部分到账", "status": "confirmed",
             "confirmationBasis": "receipt_review", "confirmedAt": NSNull(), "createdAt": stamp,
             "occurredOn": "2026-12-20", "presentation": ["audienceZh": "部分账号"],
             "posts": [], "url": "https://example.invalid/review"],
            ["id": "b", "type": "direct_reset", "title": "确认", "status": "confirmed",
             "confirmationBasis": "source_post", "confirmedAt": stamp, "posts": [post, original]]
        ]
        guard let parsed = Fetcher.parseTiboResets(["events": feed]).events, parsed.count == 3
        else { throw Failure(description: "Tibo evidence payload") }
        let (forecast, receipt, source) = (parsed[0], parsed[1], parsed[2])
        let checked = start + 600
        try expect(receipt.evidence == .receiptReview && receipt.occurrenceDay == "12-20" &&
            receipt.audience == "部分账号" && receipt.link.hasSuffix("/review") && !receipt.resolves(forecast) &&
            source.evidence == .sourcePost && !source.confirmedByTibo && source.link.hasSuffix("/confirmation") &&
            source.resolves(forecast), "confirmation must link by announcement post, never just by time")
        let unresolved = TiboDisplay.rows([receipt, forecast], now: end)
        try expect(unresolved.map(\.kind) == [.confirmed, .pending] && unresolved.last?.link == forecast.link,
                   "unrelated same-day receipt must preserve the pending event and its original link")
        try expect(TiboDisplay.rows([forecast, source], now: end).map(\.kind) == [.confirmed],
                   "matched post must replace the pending history row")
        var otherType = source
        otherType.type = "reset_credit"
        try expect(TiboDisplay.rows([otherType, forecast], now: end).map(\.kind) == [.confirmed, .pending],
                   "a different kind of confirmation cannot consume this forecast")
        let store = MemoryDefaults(suiteName: "TiboEvidence.\(UUID().uuidString)")!
        let mixed = TiboAlertCenter(defaults: store)
        mixed.ingest([forecast], now: now)
        mixed.ingest([forecast, receipt], now: checked)
        try expect(mixed.unread.count == 2 && mixed.unread.first?.isProminent == false &&
            mixed.unread.first?.title.contains("部分账号") == true && mixed.banner?.matches(forecast) == true &&
            mixed.bell == mixed.banner, "partial receipt must not consume or displace unrelated forecast")
        let resumed = TiboAlertCenter(defaults: store)
        resumed.ingest([receipt, forecast], now: checked)
        try expect(resumed.unread == mixed.unread && resumed.banner == mixed.banner, "mixed alert restore")
        resumed.ingest([forecast, receipt, source], now: checked)
        try expect(resumed.unread.count == 1 && resumed.unread[0].matches(source) &&
            !resumed.unread[0].matches(receipt) && !resumed.unread[0].title.contains("Tibo") &&
            resumed.banner == nil && resumed.bell == nil, "source upgrade is distinct, quiet and resolves forecast")
        resumed.dismiss(source.alertKey)
        let replay = TiboAlertCenter(defaults: store)
        replay.ingest([source, receipt, forecast], now: checked)
        try expect(replay.unread.isEmpty, "read confirmations or earlier receipts resurfaced")
        var credit = source
        credit.type = "reset_credit"
        replay.ingest([credit], now: checked)
        try expect(replay.banner?.matches(credit) == true && replay.bell == replay.banner,
                   "credit confirmation must be prominent")
        for status in ["expired_unconfirmed", "likely_completed"] {
            var pending = TiboAlertState()
            _ = pending.ingest([forecast], now: now, oneHour: true)
            var expired = feed[0]
            expired["presentation"] = ["status": status]
            expired["confirmationBasis"] = "source_post"
            let rows = Fetcher.parseTiboResets(["events": [expired]]).events ?? []
            try expect(rows.count == 1 && pending.ingest(rows, now: start - 1800, oneHour: true).isEmpty &&
                pending.unread.isEmpty && !TiboDisplay.rows(rows, now: checked).contains(where: { $0.confirmed }),
                "presentation state and evidence alone cannot confirm or trigger advance")
        }

        var alternate = TiboAlertState()
        _ = alternate.ingest([preview], now: now, oneHour: false)
        var same = preview
        same.status = "confirmed"
        let done = alternate.ingest([same], now: now + 300, oneHour: false)
        try expect(done.count == 1 && done[0].confirmed && alternate.unread == done,
                   "same ID announcement-to-confirmation change")
        try expect(TiboDisplay.rows([preview, same], now: end).map(\.kind) == [.confirmed],
                   "same event confirmed later must not appear in history twice")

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
        try checkHistoryOrder()
    }

    private static func checkHistoryOrder() throws {
        // 12 月 26 日预告的进展仍是 in_progress，但已过窗。核实日期与收录日期可能跨年。
        let feed: [[String: Any]] = [
            ["id": "dec26", "type": "direct_reset", "status": "announced", "title": "上次进展",
             "presentation": ["status": "in_progress", "expired": true],
             "estimate": ["from": "2026-12-25T19:39:35.000Z", "through": "2026-12-25T21:00:00.000Z"],
             "url": "https://example.invalid/dec26"],
            ["id": "dec25", "type": "direct_reset", "status": "confirmed", "title": "部分账号到账",
             "occurredOn": "2026-12-25", "createdAt": "2027-01-02T01:00:00.000+08:00"],
            ["id": "jan1", "type": "direct_reset", "status": "confirmed", "title": "额度重置已完成",
             "confirmedAt": "2027-01-01T09:10:43.000+08:00"],
            ["id": "dec27", "type": "direct_reset", "status": "confirmed", "title": "额度重置已完成",
             "confirmedAt": "2026-12-27T09:21:52.000+08:00"]
        ]
        guard let events = Fetcher.parseTiboResets(["events": feed]).events, events.count == feed.count,
              let windowStart = events[0].estimateFrom,
              let now = Fmt.iso("2027-01-02T19:00:00.000+08:00") else {
            throw Failure(description: "Tibo history fixture parse")
        }
        let rows = TiboDisplay.rows(events, now: now)
        guard rows.map(\.kind) == [.confirmed, .confirmed, .pending, .confirmed],
              rows.compactMap({ $0.event?.id }) == ["jan1", "dec27", "dec26", "dec25"],
              rows[2].text.contains("12-26"), rows[2].text.contains("待确认"),
              !rows[2].confirmed, rows[2].link.hasSuffix("/dec26") else {
            throw Failure(description: "Tibo mixed history must use Beijing event dates across the year boundary")
        }
        // 单独验证上游过期标志与本机时钟，任一方明确过期均不能置顶。
        let within = windowStart + 1
        var plain = feed[0]
        plain["presentation"] = ["status": "expired_unconfirmed"]
        guard TiboDisplay.rows([events[0]], now: within).first?.kind == .pending,
              let marked = Fetcher.parseTiboResets(["events": [plain]]).events,
              TiboDisplay.rows(marked, now: within).first?.kind == .pending else {
            throw Failure(description: "Tibo upstream expired forecast must never appear as current")
        }
    }
}

private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
}
