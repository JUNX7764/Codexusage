import Foundation

enum TiboPreview {
    // An isolated preview bundle must stay offline when reopened from Finder or a notification.
    static let demo = Bundle.main.bundleIdentifier == "com.local.codex-usage.tibo-preview"
    static let flow = demo || CommandLine.arguments.contains { $0.hasPrefix("--visual-preview-tibo-flow") }
    static let multiple = flow || CommandLine.arguments.contains { $0.hasPrefix("--visual-preview-tibo-multi") }
    static let sessionStart = Date()
    static let enabled = demo || CommandLine.arguments.contains { $0.hasPrefix("--visual-preview-tibo") }

    static func usage(isPro: Bool) -> OfficialUsageSnapshot {
        let pattern = [10, 14, 22, 7, 28, 34, 17, 8, 25, 13, 19, 30, 20, 15]
        var days: [String: Double] = [:]
        // 模拟 Pro 账号今日读数尚未返回。Plus 账号展示可比较的完整数据。
        for offset in (isPro ? 1 : 0)..<30 {
            guard let date = Calendar.current.date(byAdding: .day, value: -offset, to: sessionStart) else { continue }
            let value = pattern[(offset + (isPro ? 0 : 5)) % pattern.count]
            days[LocalScanDay.key(date)] = Double(value) * (isPro ? 1_000_000 : 420_000)
        }
        return OfficialUsageSnapshot(lifetime: isPro ? 1_520_000_000 : 638_000_000, days: days, fetchedAt: sessionStart)
    }

    /// 两次模拟轮询都走正式 JSON 解析器。固定模拟标识和时间，无真实原帖链接。
    struct Sequence {
        let id = "demo-" + UUID().uuidString
        let start = Date()
        let credit: Bool

        func response(confirmed: Bool, receipt: Bool = false) -> TiboFetchOutcome {
            let now = Date()
            let timestamp = ISO8601DateFormatter()
            let from = timestamp.string(from: start)
            let through = timestamp.string(from: start + 3600)
            let at = timestamp.string(from: now)
            let time = DateFormatter()
            time.locale = Locale(identifier: "zh_CN")
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            time.timeZone = calendar.timeZone
            time.dateFormat = "M月d日 HH:mm"
            let first = time.string(from: start)
            time.dateFormat = calendar.isDate(start, inSameDayAs: start + 3600) ? "HH:mm" : "M月d日 HH:mm"
            let label = "北京时间 \(first)–\(time.string(from: start + 3600))"
            let state = confirmed ? "confirmed" : "announced"
            let subject = credit ? "发放重置卡" : "额度重置"
            var event: [String: Any] = [
                "id": id, "type": credit ? "reset_credit" : "direct_reset", "status": state,
                "presentation": ["status": state], "createdAt": from,
                "title": confirmed ? "\(subject)已确认" : "\(subject)预告"
            ]
            var posts = [["id": id, "author": "thsottiaux", "stage": credit ? "发卡预告" : "预告", "publishedAt": from]]
            if !confirmed {
                event["estimate"] = ["label": label, "basis": "model", "from": from, "through": through]
            } else if receipt {
                event["confirmationBasis"] = "receipt_review"
                event["title"] = "\(subject) · 部分账号已到账"
                event["confirmedAt"] = NSNull()
                posts = []
            } else {
                event["confirmationBasis"] = "source_post"
                event["confirmedAt"] = at
                posts.insert(["id": id + "-confirmed", "author": "thsottiaux",
                              "stage": credit ? "确认发卡" : "确认完成", "publishedAt": at], at: 0)
            }
            event["posts"] = posts
            let parsed = Fetcher.parseTiboResets(["events": [event], "checkedAt": at])
            guard let events = parsed.events, events.count == 1 else { return .failure("模拟动态解析失败") }
            return .fresh(events, checkedAt: parsed.checkedAt)
        }
    }

    static func announcement(now: Date) -> TiboEvent {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let tomorrow = calendar.startOfDay(for: now).addingTimeInterval(86_400)
        let parts = calendar.dateComponents([.month, .day], from: tomorrow)
        return TiboEvent(id: "demo-reset", type: "direct_reset", status: "announced",
            title: "Codex 额度重置预告", estimateLabel: "北京时间 \(parts.month!)月\(parts.day!)日 02:00–08:00",
            estimateFrom: tomorrow + 7_200, estimateThrough: tomorrow + 28_800,
            presentationStatus: nil, occurredAt: now, link: "")
    }
}
