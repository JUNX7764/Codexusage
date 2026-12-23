import Foundation
import SQLite3

enum LocalUsageTrendRegression {
    static func run(root: URL) throws {
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw CodexOfflineRegression.Failure(description: "Local trend: " + message) }
        }
        let folder = root.appendingPathComponent("local-trend")
        let sessions = folder.appendingPathComponent("sessions")
        let tools = folder.appendingPathComponent("tools")
        for url in [sessions, tools] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 5, hour: 12))!
        func date(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: now)! }
        func line(_ obj: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: obj) + Data([10])
        }

        // 逐文件累计，含 30 天前的基线和次日记录。跨日复扫时窗口应自然前移。
        func codex(_ offset: Int, _ total: Int) throws -> Data {
            let usage = ["input_tokens": total - 1, "output_tokens": 1, "total_tokens": total]
            return try line(["timestamp": Fmt.isoFracStamp(date(offset)), "type": "event_msg",
                             "payload": ["type": "token_count", "info": ["total_token_usage": usage]]])
        }
        let today = LocalScanDay.key(now)
        var records = Data(), cumulative = 0
        for (day, delta) in [(-30, 1000), (-29, 101), (-7, 103), (-6, 107), (-1, 109), (0, 113), (1, 127)] {
            cumulative += delta
            records.append(try codex(day, cumulative))
        }
        try records.write(to: sessions.appendingPathComponent("rollout-\(today)-first.jsonl"))
        try codex(0, 11).write(to: sessions.appendingPathComponent("rollout-\(today)-second.jsonl"))

        let toolFile = tools.appendingPathComponent("assistant.jsonl")
        let log = try line(["timestamp": Fmt.isoFracStamp(now), "model": "gpt-5",
                            "usage": ["input_tokens": 5, "cache_read_input_tokens": 7, "output_tokens": 1]])
            + line(["timestamp": Fmt.isoFracStamp(date(-6)), "model": "o3", "usage": ["input_tokens": 17]])
        try log.write(to: toolFile)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: toolFile.path)
        let ledger = folder.appendingPathComponent("ledger.jsonl")
        try line(["ts": Fmt.isoFracStamp(now), "src": "knowledge_agent", "model": "gpt-5",
                  "in": 18, "out": 1]).write(to: ledger)
        let source = NowledgeUsageReader.Source(path: ledger.path, isInstalled: true)
        let hermes = folder.appendingPathComponent("usage.db")
        var db: OpaquePointer?
        try check(sqlite3_open(hermes.path, &db) == SQLITE_OK, "fixture database")
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE session_model_usage (session_id, model, billing_provider, billing_base_url, billing_mode,
                task, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, last_seen);
            INSERT INTO session_model_usage VALUES ('a', 'gpt-5', '', '', '', '', 13, 1, 7, 2, \(date(-7).timeIntervalSince1970));
            """
        try check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "Hermes fixture")

        func scan(_ when: Date, _ ledger: NowledgeUsageReader.Source?, expected: [Double]) throws {
            let local = TokenScanner.scan(root: sessions.path,
                statePath: folder.appendingPathComponent("local.json").path, now: when)
            let external = ExternalTokenScanner.scan(roots: [tools.path], hermesDB: hermes.path,
                statePath: folder.appendingPathComponent("external.json").path, now: when, nowledgeSource: ledger)
            try check(local.error == nil && external.error == nil, "scan failed")
            let trend = LocalUsageTrend.combine(local: local.dailyTotals, external: external.dailyTotals,
                                                now: when, isPartial: false)
            try check(trend.days.count == 30 && trend.days[trend.sampleDay] == expected[0]
                      && trend.days[LocalScanDay.key(date(-2))] == 0, "local calendar or empty-day handling")
            let rows = [(local.today, external.today), (local.seven, external.seven), (local.thirty, external.thirty)]
            for (i, count) in [1, 7, 30].enumerated() {
                let row = LocalUsageMerge.combine(rows[i].0, rows[i].1)
                try check(row?.total == expected[i] && trend.total(last: count) == row?.total, "table vs \(count) days")
            }
        }
        try scan(now, source, expected: [156, 389, 616])
        // 上次读取过的账本不能混入本次未授权的扫描。
        try scan(now, nil, expected: [137, 370, 597])
        try scan(date(1), source, expected: [127, 392, 642])
        let partial = LocalUsageTrend.combine(local: [today: 5], external: [LocalScanDay.key(date(-7)): 11],
                                              now: now, isPartial: true)
        try check(partial.days.count == 2 && partial.total(last: 1) == 5 && partial.total(last: 7) == nil
                  && partial.total(last: 0) == nil && partial.total(last: 31) == nil, "partial days must stay missing")
    }
}

extension LocalUsageTrend {
    /// 只供离线面板演示，按各周期增量生成可核对到表格的 30 天模拟柱图。
    static func preview(now: Date, local: [TokenScanner.Stats], external: [ExternalTokenScanner.Stats],
                        partial: Bool) -> Self {
        let keys = dateKeys(ending: now, count: 30)
        let totals = zip(local, external).map { $0.total + $1.total }
        var values: [String: Double] = [:]
        var offset = 0
        var prior = 0.0
        for (end, total) in zip([1, 7, 30], totals) {
            let weights = (offset..<end).map { (day: Int) -> Double in
                let seed = day * 17 + day * day
                return Double(1 + seed % 23)
            }
            let scale = (total - prior) / weights.reduce(0, +)
            var remaining = total - prior
            for i in offset..<end {
                let value = i == end - 1 ? remaining : (weights[i - offset] * scale).rounded()
                values[keys[i]] = value
                remaining -= value
            }
            prior = total
            offset = end
        }
        return combine(local: values, external: [:], now: now, isPartial: partial)
    }
}
