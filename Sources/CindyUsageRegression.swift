import Foundation
import SQLite3

enum CindyUsageRegression {
    static func run(in root: URL) throws {
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw CodexOfflineRegression.Failure(description: "Cindy: " + message) }
        }
        let folder = root.appendingPathComponent("CindyGlobal", isDirectory: true)
        let cache = root.appendingPathComponent("cindy-external.json").path
        let source = CindyUsageReader.Source(directory: folder.path)
        let name = CindyUsageReader.name
        let zone = TimeZone(secondsFromGMT: 8 * 3600)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let now = calendar.date(from: DateComponents(year: 2027, month: 1, day: 2, minute: 5))!
        func day(_ offset: Int) -> String {
            LocalScanDay.key(calendar.date(byAdding: .day, value: offset, to: now)!, timeZone: zone)
        }
        func scan(_ when: Date = now, enabled: Bool = true) -> ExternalTokenScanner.Result {
            ExternalTokenScanner.scan(roots: [], hermesDB: nil, statePath: cache, now: when,
                                      cindySource: enabled ? source : nil, timeZone: zone)
        }
        func execute(_ db: OpaquePointer?, _ sql: String) throws {
            let result = sqlite3_exec(db, sql, nil, nil, nil)
            try check(result == SQLITE_OK, "fixture SQL (SQLite \(sqlite3_extended_errcode(db)))")
        }
        func withDatabase(_ filename: String, _ body: (OpaquePointer?) throws -> Void) throws {
            var db: OpaquePointer?
            let rc = sqlite3_open(folder.appendingPathComponent(filename).path, &db)
            defer { sqlite3_close(db) }
            try check(rc == SQLITE_OK, "fixture database")
            try execute(db, """
                CREATE TABLE daily_model_usage (
                    day TEXT, agent_kind TEXT, model TEXT, input_tokens INTEGER, output_tokens INTEGER,
                    cache_read_tokens INTEGER, cache_create_tokens INTEGER, cost_currency TEXT DEFAULT 'USD',
                    updated_at INTEGER DEFAULT 0, PRIMARY KEY(day, agent_kind, model, cost_currency));
                """)
            try body(db)
        }

        let absent = scan()
        try check(absent.sourceStatus[name] == .absent && absent.error == nil && absent.tools[name] == nil,
                  "uninstalled source must be absent")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = folder.appendingPathComponent("cindy-abc123.db")
        try Data("backup".utf8).write(to: database.appendingPathExtension("bak"))
        let native = root.appendingPathComponent("native-codex/sessions")
        for url in [native, folder.appendingPathComponent("codex-home/sessions"),
                    folder.appendingPathComponent("codex-home/archived_sessions")] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            let record = """
                {"timestamp":"2027-01-01T16:00:59Z","type":"turn_context","payload":{"model":"gpt-6.3-astra"}}
                {"timestamp":"2027-01-01T16:01:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":999,"output_tokens":1,"total_tokens":1000}}}}

                """
            try Data(record.utf8).write(to: url.appendingPathComponent("rollout-\(day(0))-imported.jsonl"))
        }
        let insert = "INSERT INTO daily_model_usage(day,agent_kind,model,input_tokens,output_tokens,cache_read_tokens,cache_create_tokens) VALUES"
        try withDatabase(database.lastPathComponent) { db in
            // 保持写连接开启，已提交的新账在 WAL 中。别名不带 WAL，不能替代原库。
            try execute(db, """
                PRAGMA journal_mode=WAL;
                PRAGMA wal_autocheckpoint=0;
                \(insert)
                  ('\(day(0))', 'codex', 'gpt-6.3-astra#billing=subscription', 10,4,20,30),
                  ('\(day(0))', 'codex', 'gpt-6.3-astra#billing=api', 1,4,2,3),
                  ('\(day(0))', 'codex', 'k3.2-flash#billing=api', 900,9,0,0),
                  ('\(day(0))', 'claude-code', 'gpt-6.3-astra', 900,9,0,0),
                  ('\(day(-6))', 'codex', 'o3', 6,1,0,0),
                  ('\(day(-7))', 'codex', 'codex-mini', 9,1,0,0),
                  ('\(day(-29))', 'codex', 'gpt-5', 13,1,0,0),
                  ('\(day(-30))', 'codex', 'gpt-5', 990,10,0,0),
                  ('\(day(1))', 'codex', 'gpt-5', 490,10,0,0);
                CREATE TABLE daily_token_attribution AS SELECT * FROM daily_model_usage;
                """)
            try check(fm.fileExists(atPath: database.path + "-wal"), "WAL fixture is not active")
            let first = scan()
            try check(first.error == nil && first.sourceStatus[name] == .available && first.cindySampleDay == day(0),
                      "live database and local day")
            try check(first.tools[name]?.map(\.total) == [74, 81, 105]
                      && [first.today.total, first.seven.total, first.thirty.total] == [74, 81, 105],
                      "duplicate source, wrong model or window")
            try check(first.today.models.count == 1 && first.today.models["gpt-6.3-astra"]?.input == 66
                      && first.today.output == 8 && first.thirty.models.values.map(\.total).reduce(0, +) == 105,
                      "billing tags or cache accounting")
            try check(first.dailyTotals == [day(0): 74, day(-6): 7, day(-7): 10, day(-29): 14],
                      "trend must match local calendar windows")
            let local = TokenScanner.scan(root: native.path, statePath: root.appendingPathComponent("cindy-native.json").path,
                                          now: now, timeZone: zone)
            let merged = LocalUsageMerge.combine(local.today, first.today)
            try check(merged?.total == 1074 && merged?.models["gpt-6.3-astra"]?.total == 1074,
                      "imported Codex session must count only at the native source")
            let omitted = scan(enabled: false)
            try check(omitted.sourceStatus[name] == nil && omitted.today.total == 0, "disabled source leaked from cache")
            try check(scan().today.total == 74, "repeat scan accumulated the same snapshot")
            try execute(db, "UPDATE daily_model_usage SET input_tokens=17 WHERE model LIKE '%#billing=subscription'")
            try check(scan().today.total == 81, "WAL update must replace the previous total")
            // macOS SQLite 会拒绝写入带硬链接的库。完成写入后再创建排序更早的别名。
            try fm.linkItem(at: database, to: folder.appendingPathComponent("cindy-aaa123.db"))
            try check(scan().today.total == 81, "hard-linked alias must not mask the active WAL or duplicate usage")
        }
        try withDatabase("cindy-xyz789.db") { db in
            try execute(db, "\(insert) ('\(day(0))','codex','gpt-6.3-astra',2,1,0,0)")
            try check(scan().today.total == 84, "distinct databases must each contribute once")
            try execute(db, "UPDATE daily_model_usage SET input_tokens=-1")
            let invalid = scan()
            try check(invalid.sourceStatus[name] == .failed && invalid.today.total == 84,
                      "bad second database must not replace the last complete snapshot")
            try execute(db, "UPDATE daily_model_usage SET input_tokens=1")
            try check(scan().today.total == 83, "reduced total must replace previous snapshot")
        }
        let offline = root.appendingPathComponent("cindy-offline")
        try fm.moveItem(at: folder, to: offline)
        let missing = scan()
        try check(missing.sourceStatus[name] == .failed && missing.today.total == 83, "missing source lost snapshot")
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
        let stale = scan(tomorrow)
        try check(stale.cindySampleDay == day(0) && !stale.hasSample(on: day(1))
                  && stale.seven.total == 83 && stale.thirty.total == 100, "failed rollover must retain history only")
        try fm.moveItem(at: offline, to: folder)
        let recovered = scan(tomorrow)
        try check(recovered.sourceStatus[name] == .available && recovered.cindySampleDay == day(1)
                  && recovered.tools[name]?.map(\.total) == [500, 583, 600], "recovered windows or future row")
    }
}
