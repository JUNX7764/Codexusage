import Darwin
import Foundation
import SQLite3

/// Cindy 的本地日表已合并活跃与归档会话。不能再加导入的 Codex 日志、
/// 分叉线程继承的累计值或按另一时区归日的 daily_token_attribution。
enum CindyUsageReader {
    static let name = "Cindy"

    struct Source {
        let directory: String

        static var local: Self {
            Self(directory: NSHomeDirectory() + "/Library/Application Support/CindyGlobal")
        }
    }

    typealias Days = [String: [String: [Double]]] // 本地日期 → 模型 → [输入（含缓存）, 输出]

    struct State: Codable, Equatable {
        let directory: String
        let timeZone: String
        let sampleDay: String
        let lastSeen: Date
        let days: Days
    }

    static func scan(_ source: Source, previous: State?, now: Date, calendar: Calendar) -> (State?, UsageSourceStatus) {
        let zone = calendar.timeZone
        let today = LocalScanDay.key(now, timeZone: zone)
        let cutoff = calendar.date(byAdding: .day, value: -31, to: now) ?? now.addingTimeInterval(-31 * 86400)
        let recent = previous.flatMap { $0.directory == source.directory && $0.lastSeen >= cutoff ? $0 : nil }
        let fallback = recent.flatMap { $0.timeZone == zone.identifier && $0.sampleDay <= today ? $0 : nil }
        do {
            let databases = try discover(source.directory)
            guard !databases.isEmpty else { return (fallback, recent == nil ? .absent : .failed) }
            let oldest = LocalScanDay.key(calendar.date(byAdding: .day, value: -30, to: now) ?? cutoff, timeZone: zone)
            var days: Days = [:]
            for database in databases.values {
                try read(database, oldest: oldest, today: today, calendar: calendar, into: &days)
            }
            // 换库、WAL 启停或部分库读取失败时，整批保留上次确认的快照。
            guard try discover(source.directory) == databases else { throw ReadError.invalid }
            if let fallback, fallback.sampleDay == today, fallback.days == days { return (fallback, .available) }
            return (State(directory: source.directory, timeZone: zone.identifier, sampleDay: today,
                          lastSeen: now, days: days), .available)
        } catch {
            return (fallback, .failed)
        }
    }

    private enum ReadError: Error { case invalid }

    private struct FileID: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Database: Equatable {
        let path: String
        let hasWAL: Bool
        let modified: Date?
    }

    private static func info(_ path: String) throws -> stat? {
        var value = stat()
        if lstat(path, &value) == 0 { return value }
        if errno == ENOENT { return nil }
        throw ReadError.invalid
    }

    private static func discover(_ directory: String) throws -> [FileID: Database] {
        guard let root = try info(directory) else { return [:] }
        guard root.st_mode & S_IFMT == S_IFDIR else { throw ReadError.invalid }
        // Foundation 可能把 /private/var 简写回 /var，SQLite 的 NOFOLLOW 会拒绝这个父目录别名。
        guard let resolved = realpath(directory, nil) else { throw ReadError.invalid }
        defer { free(resolved) }
        let dir = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        var databases: [FileID: Database] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() {
            // 只读顶层主库，排除迁移备份、锁库、sidecar 和符号链接。
            guard name.hasPrefix("cindy-"), name.hasSuffix(".db") else { continue }
            let id = name.dropFirst(6).dropLast(3).lowercased()
            guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
                  !id.split(whereSeparator: { $0 == "-" || $0 == "_" }).contains(where: { ["bak", "backup", "copy"].contains($0) })
            else { continue }
            let path = dir.appendingPathComponent(name).path
            guard let file = try info(path) else { throw ReadError.invalid }
            if file.st_mode & S_IFMT == S_IFLNK { continue }
            guard file.st_mode & S_IFMT == S_IFREG else { throw ReadError.invalid }
            let fileID = FileID(device: file.st_dev, inode: file.st_ino)
            let wal = try info(path + "-wal")
            if let wal {
                guard wal.st_mode & S_IFMT == S_IFREG, let shm = try info(path + "-shm"),
                      shm.st_mode & S_IFMT == S_IFREG else { throw ReadError.invalid }
            } else if try info(path + "-journal") != nil { throw ReadError.invalid }
            // 同一 inode 的硬链接仅选一次，优先有活动 WAL 的原路径。
            if let existing = databases[fileID] {
                if wal == nil { continue }
                guard !existing.hasWAL else { throw ReadError.invalid }
            }
            let time = file.st_mtimespec
            let modified = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
            databases[fileID] = Database(path: path, hasWAL: wal != nil, modified: wal == nil ? modified : nil)
        }
        return databases
    }

    private static func read(_ database: Database, oldest: String, today: String,
                             calendar: Calendar, into days: inout Days) throws {
        // 已关闭的 WAL 库按静态快照读，避免 SQLite 创建 -wal / -shm。
        // 活动库必须读取已提交的 WAL，不能用 immutable 忽略尚未回写的行。
        let uri = URL(fileURLWithPath: database.path).absoluteString
            + (database.hasWAL ? "?mode=ro&readonly_shm=1" : "?mode=ro&immutable=1")
        var handle: OpaquePointer?
        defer { if let handle { sqlite3_close(handle) } }
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(uri, &handle, flags, nil) == SQLITE_OK, let db = handle else { throw ReadError.invalid }
        sqlite3_busy_timeout(db, 500)
        let options = "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY;"
        guard sqlite3_exec(db, options, nil, nil, nil) == SQLITE_OK else { throw ReadError.invalid }
        let sql = """
            SELECT day, model, input_tokens, cache_read_tokens, cache_create_tokens, output_tokens
            FROM daily_model_usage WHERE agent_kind = 'codex' AND day BETWEEN ? AND ?
            """
        var statement: OpaquePointer?
        defer { if let statement { sqlite3_finalize(statement) } }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement,
              sqlite3_bind_text(stmt, 1, oldest, -1, transient) == SQLITE_OK,
              sqlite3_bind_text(stmt, 2, today, -1, transient) == SQLITE_OK else { throw ReadError.invalid }
        func text(_ index: Int32) throws -> String {
            guard sqlite3_column_type(stmt, index) == SQLITE_TEXT, sqlite3_column_bytes(stmt, index) <= 256,
                  let bytes = sqlite3_column_text(stmt, index) else { throw ReadError.invalid }
            let value = String(cString: bytes)
            guard value.utf8.count == sqlite3_column_bytes(stmt, index) else { throw ReadError.invalid }
            return value
        }
        func tokens(_ index: Int32) throws -> Double {
            guard sqlite3_column_type(stmt, index) == SQLITE_INTEGER,
                  let value = Double(exactly: sqlite3_column_int64(stmt, index)), value >= 0 else { throw ReadError.invalid }
            return value
        }
        let formatter = LocalScanDay.formatter(in: calendar.timeZone)
        while true {
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else { throw ReadError.invalid }
            let raw = try text(1).lowercased()
            let model = raw[..<(raw.range(of: "#billing=")?.lowerBound ?? raw.endIndex)].trimmingCharacters(in: .whitespacesAndNewlines)
            guard ExternalTokenScanner.isOpenAIModel(model) else { continue }
            let day = try text(0)
            guard let date = formatter.date(from: day), formatter.string(from: date) == day else { throw ReadError.invalid }
            let input = try tokens(2) + tokens(3) + tokens(4)
            let output = try tokens(5)
            guard input + output > 0 else { continue }
            var values = days[day]?[model] ?? [0, 0]
            values[0] += input
            values[1] += output
            guard values[0] + values[1] < 9_007_199_254_740_992 else { throw ReadError.invalid }
            days[day, default: [:]][model] = values
        }
    }
}
