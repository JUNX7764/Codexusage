import Foundation

enum AccountUsageScannerRegression {
    static func run(root: URL) throws {
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw CodexOfflineRegression.Failure(description: "Account scan: " + message) }
        }
        let folder = root.appendingPathComponent("usage-match")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let state = root.appendingPathComponent("usage-match-state.json")
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 12))!
        let day = LocalScanDay.key(now)
        let reset = now.timeIntervalSince1970 + 86_400
        let pro = AccountUsageWindow(plan: "prolite", reset: reset)!
        let plus = AccountUsageWindow(plan: "plus", reset: reset)!
        let another = AccountUsageWindow(plan: "plus", reset: reset + 1)!
        let a = folder.appendingPathComponent("rollout-\(day)-a.jsonl")
        let b = folder.appendingPathComponent("rollout-\(day)-b.jsonl")
        func usage(_ total: Int) -> [String: Int] {
            ["input_tokens": total - 2, "cached_input_tokens": 5, "output_tokens": 2, "total_tokens": total]
        }
        func event(_ type: String, _ data: [String: Any], _ time: Double) throws -> Data {
            var line = try JSONSerialization.data(withJSONObject: ["timestamp": Fmt.isoFracStamp(now + time),
                                                                   "type": type, "payload": data])
            line.append(10)
            return line
        }
        func request(_ id: String, _ total: Int = 20, at time: Double = -120) throws -> Data {
            try event("token_usage_record", ["response_id": id, "usage": usage(total)], time)
        }
        func count(_ window: AccountUsageWindow, _ total: Int = 20, at time: Double = -119) throws -> Data {
            let week = ["window_minutes": 10080, "resets_at": Int(window.reset)]
            var limits: [String: Any] = ["plan_type": window.plan, "primary": week]
            if window.plan == "plus" {
                limits["primary"] = ["window_minutes": 300, "resets_at": Int(reset) - 80_000]
                limits["secondary"] = week
            }
            let info = ["last_token_usage": usage(total), "total_token_usage": usage(total)]
            return try event("event_msg", ["type": "token_count", "rate_limits": limits, "info": info], time)
        }
        func scan(_ date: Date = now) -> TokenScanner.Result {
            TokenScanner.scan(root: folder.path, statePath: state.path, now: date)
        }

        // 混合账号、同一周重置秒但不同套餐、同套餐的不同秒，以及跨文件复制和冲突。
        var lines = try request("response-test-main") + count(pro)
        lines += try request("plus", 30) + count(plus, 30)
        lines += try request("different", 40) + count(another, 40)
        lines += try request("ambiguous") + count(pro)
        lines += try request("mismatch") + count(pro, 21) + count(plus)
        lines += try request("missing") + event("event_msg", ["type": "token_count"], -119) + count(plus)
        lines += try request("late") + count(pro, at: -59)
        lines += try request("future", at: 30) + count(plus, at: 31)
        lines += try request("") + count(pro)
        lines += try request("pending", 50)
        try lines.write(to: a)
        try (request("response-test-main") + count(pro) + request("ambiguous") + count(plus)).write(to: b)
        let first = scan()
        try check(first.today.accountTotals == [pro: 20, plus: 30, another: 40] && first.seven.accountTotals.isEmpty,
                  "mixed plans, reset boundaries, request pairing or duplicate handling")
        let saved = try Data(contentsOf: state)
        try check(!String(decoding: saved, as: UTF8.self).contains("response-test-main"), "persisted response ID")
        // 模拟升级前的 v5 缓存，设备口径保持原值，补建当日证据。
        var legacy = try JSONDecoder().decode(TokenScanner.State.self, from: saved)
        for path in Array(legacy.files.keys) { legacy.files[path]?.accountUsage = nil }
        try JSONEncoder().encode(legacy).write(to: state)
        let rebuilt = scan()
        try check(rebuilt.today.accountTotals == first.today.accountTotals && rebuilt.today.total == first.today.total,
                  "v5 account evidence migration changed device totals")
        // 追加跨扫描、跨缓存读写的快照，前面穿插无关事件，秒差上限包含 60 秒。
        let writer = try FileHandle(forWritingTo: a)
        try writer.seekToEnd()
        try writer.write(contentsOf: event("event_msg", ["type": "other"], -100) + count(plus, 50, at: -60))
        try writer.close()
        let expected = [pro: 20.0, plus: 80.0, another: 40.0]
        try check(scan().today.accountTotals == expected && scan().today.accountTotals == expected,
                  "incremental match was lost or counted twice")
        try check(scan(now + 86_400).today.accountTotals.isEmpty, "previous day evidence leaked")
    }
}
