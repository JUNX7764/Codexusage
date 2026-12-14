import Foundation
import Darwin

enum NowledgeUsageReader {
    static let name = "Nowledge Mem"

    struct Source {
        let path: String
        let isInstalled: Bool

        static var local: Self {
            let home = NSHomeDirectory()
            let app = "/Applications/Nowledge Mem.app"
            let isInstalled = [app, home + app].contains { path in
                Bundle(path: path)?.bundleIdentifier == "co.nowledge.mem.desktop"
            }
            let path = home + "/Library/Application Support/co.nowledge.mem.desktop/builtin_agents/state/token_usage.jsonl"
            return Self(path: path, isInstalled: isInstalled)
        }
    }

    struct Day: Codable, Equatable {
        var models: [String: [Double]] = [:] // [input, output]
        var unreportedCalls: Int64 = 0
    }

    struct Fingerprint: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    struct State: Codable, Equatable {
        let path: String
        let fingerprint: Fingerprint
        let timeZone: String
        let sampleDay: String
        let lastSeen: Date
        let days: [String: Day]
    }

    private struct Entry: Decodable {
        let ts: String
        let src: String?
        let model: String?
        let input: Int64?
        let output: Int64?
        let kind: String?
        let count: Int64?

        enum CodingKeys: String, CodingKey {
            case ts, src, model, kind, count
            case input = "in"
            case output = "out"
        }
    }

    private enum Contribution {
        case ignored
        case tokens(model: String, input: Int64, output: Int64)
        case unreported(Int64)
    }

    // These are Nowledge Mem's built-in model call lanes. Imported Codex sessions
    // and other tools' usage do not qualify, even if a record has an OpenAI model.
    private static let builtInSources: Set<String> = [
        "identity_extraction", "knowledge_agent", "decision", "ai_now", "ai_now_history_checkpoint",
    ]
    private static let maximumFileBytes = 256 * 1024 * 1024
    private static let maximumLineBytes = 32 * 1024

    static func scan(_ source: Source, previous: State?, now: Date, calendar: Calendar) -> (State?, UsageSourceStatus) {
        let sameSource = previous.flatMap { $0.path == source.path ? $0 : nil }
        let compatible = sameSource.flatMap { $0.timeZone == calendar.timeZone.identifier ? $0 : nil }
        let lowerDate = calendar.date(byAdding: .day, value: -31, to: now) ?? now.addingTimeInterval(-31 * 86400)
        let recent = sameSource.map { $0.lastSeen >= lowerDate } ?? false
        let fd = open(source.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            let missing = errno == ENOENT
            if missing && !source.isInstalled && !recent { return (nil, .absent) }
            return (compatible, .failed)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= maximumFileBytes else { return (compatible, .failed) }
        let fingerprint = Fingerprint(info)
        let today = LocalScanDay.key(now, timeZone: calendar.timeZone)
        if let compatible, compatible.fingerprint == fingerprint, compatible.sampleDay == today {
            return (compatible, .available)
        }

        let oldest = LocalScanDay.key(lowerDate, timeZone: calendar.timeZone)
        guard let days = readDays(file, size: Int(info.st_size), oldest: oldest, today: today, timeZone: calendar.timeZone),
              fstat(fd, &info) == 0, Fingerprint(info) == fingerprint,
              lstat(source.path, &info) == 0, Fingerprint(info) == fingerprint else { return (compatible, .failed) }
        return (State(path: source.path, fingerprint: fingerprint, timeZone: calendar.timeZone.identifier,
                      sampleDay: today, lastSeen: now, days: days), .available)
    }

    private static func readDays(_ file: FileHandle, size: Int, oldest: String, today: String,
                                 timeZone: TimeZone) -> [String: Day]? {
        let decoder = JSONDecoder()
        var days: [String: Day] = [:]
        var remaining = size
        var pending = Data()
        var hasCompleteLine = false
        while remaining > 0 {
            guard let chunk = try? file.read(upToCount: min(256 * 1024, remaining)), !chunk.isEmpty else { return nil }
            remaining -= chunk.count
            pending.append(chunk)
            var start = pending.startIndex
            while start < pending.endIndex, let end = pending[start...].firstIndex(of: 0x0A) {
                guard end - start <= maximumLineBytes else { return nil }
                let line = pending[start..<end]
                start = pending.index(after: end)
                if line.isEmpty { continue }
                guard let entry = try? decoder.decode(Entry.self, from: line),
                      let contribution = contribution(from: entry) else { return nil }
                hasCompleteLine = true
                if case .ignored = contribution { continue }
                guard let date = Fmt.iso(entry.ts) else { return nil }
                let day = LocalScanDay.key(date, timeZone: timeZone)
                if day >= oldest && day <= today, !add(contribution, to: &days[day, default: Day()]) { return nil }
            }
            pending = Data(pending[start...])
            guard pending.count <= maximumLineBytes else { return nil }
        }
        // The writer terminates each entry with a newline. An unfinished tail must
        // not contribute until the next scan sees the committed line.
        if !pending.isEmpty && !hasCompleteLine { return nil }
        return days
    }

    private static func contribution(from entry: Entry) -> Contribution? {
        if entry.kind == "missing_usage" {
            guard let count = entry.count, count > 0 else { return nil }
            return .unreported(count)
        }
        guard entry.kind == nil, let input = entry.input, input >= 0,
              let output = entry.output, output >= 0 else { return nil }
        guard let rawModel = entry.model?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
              !rawModel.isEmpty else { return .unreported(1) }
        let model = rawModel.hasPrefix("subscription:") ? String(rawModel.dropFirst("subscription:".count)) : rawModel
        guard ExternalTokenScanner.isOpenAIModel(model),
              let source = entry.src, builtInSources.contains(source) else { return .ignored }
        return .tokens(model: model, input: input, output: output)
    }

    private static func add(_ contribution: Contribution, to day: inout Day) -> Bool {
        switch contribution {
        case .ignored:
            return true
        case let .tokens(model, input, output):
            day.models[model, default: [0, 0]][0] += Double(input)
            day.models[model, default: [0, 0]][1] += Double(output)
            return true
        case let .unreported(count):
            let (total, overflow) = day.unreportedCalls.addingReportingOverflow(count)
            guard !overflow else { return false }
            day.unreportedCalls = total
            return true
        }
    }
}
