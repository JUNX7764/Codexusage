import Foundation

enum NowledgeUsageRegression {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run(in root: URL) throws {
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw Failure(description: "Nowledge Mem: \(message)") }
        }

        let folder = root.appendingPathComponent("nowledge-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ledger = folder.appendingPathComponent("token_usage.jsonl")
        let cache = folder.appendingPathComponent("external-state.json").path
        let source = NowledgeUsageReader.Source(path: ledger.path, isInstalled: true)
        let absentSource = NowledgeUsageReader.Source(path: ledger.path, isInstalled: false)
        let name = NowledgeUsageReader.name

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 10))!
        let now = calendar.date(byAdding: .hour, value: 15, to: start)!
        let sampleDay = LocalScanDay.key(now)
        func timestamp(onDay day: Int, seconds: Double = 5) -> String {
            Fmt.isoFracStamp(calendar.date(byAdding: .day, value: day, to: start)!.addingTimeInterval(seconds))
        }
        func line(_ entry: [String: Any], newline: Bool = true) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: entry)
            if newline { data.append(0x0A) }
            return data
        }
        func usage(_ day: Int, model: String?, input: Int, output: Int, source: String = "knowledge_agent",
                   newline: Bool = true, seconds: Double = 5) throws -> Data {
            var entry: [String: Any] = ["ts": timestamp(onDay: day, seconds: seconds), "src": source,
                                        "in": input, "out": output, "task_id": "same-task"]
            entry["model"] = model
            return try line(entry, newline: newline)
        }
        func scan(_ source: NowledgeUsageReader.Source?, at date: Date = now) -> ExternalTokenScanner.Result {
            ExternalTokenScanner.scan(roots: [], hermesDB: nil, statePath: cache, now: date, nowledgeSource: source)
        }

        let absent = scan(absentSource)
        try expect(absent.sourceStatus[name] == .absent && absent.error == nil && absent.tools[name] == nil,
                   "an uninstalled source must stay absent")
        let withoutCache = scan(source)
        try expect(withoutCache.sourceStatus[name] == .failed && withoutCache.tools[name] == nil,
                   "an installed, unreadable source must stay unavailable")

        var data = try usage(0, model: "subscription:gpt-6-luna", input: 12, output: 3)
        data.append(try usage(0, model: "GPT-6-LUNA", input: 9, output: 2, seconds: 19))
        data.append(try usage(0, model: "subscription:glm-5.3-flash", input: 900, output: 90))
        data.append(try usage(0, model: "gpt-6-luna", input: 400, output: 40, source: "codex_cli"))
        data.append(try usage(0, model: nil, input: 200, output: 20))
        data.append(try line(["ts": timestamp(onDay: 0), "kind": "missing_usage", "count": 3]))
        data.append(try usage(0, model: "o3", input: 6, output: 1, seconds: -5))
        data.append(try usage(-6, model: "subscription:codex-mini-latest", input: 10, output: 3))
        data.append(try usage(-7, model: "o3", input: 7, output: 2))
        data.append(try usage(-29, model: "gpt-5", input: 3, output: 2))
        data.append(try usage(-30, model: "gpt-5", input: 500, output: 50))
        data.append(try usage(0, model: "gpt-6-luna", input: 2, output: 1, newline: false))
        try data.write(to: ledger, options: .atomic)

        let first = scan(source)
        try expect(first.sourceStatus[name] == .available && first.error == nil, "fixture must be readable")
        try expect(first.tools[name]?.map(\.total) == [26, 46, 60], "local day boundaries or OpenAI attribution are wrong")
        try expect(first.today.models.keys.sorted() == ["gpt-6-luna"] && first.today.models["gpt-6-luna"]?.input == 21,
                   "bare and subscription model names must share one attribution")
        try expect(first.thirty.total == 60 && first.thirty.models.values.map(\.total).reduce(0, +) == 60,
                   "OpenAI calls must feed both external totals and per-model totals")
        try expect(first.nowledgeUnreportedCalls == [4, 4, 4] && first.nowledgeSampleDay == sampleDay,
                   "missing usage and missing model should be visible")
        try expect(scan(nil).sourceStatus[name] == nil && scan(nil).today.total == 0,
                   "omitting the source must not read or include the saved ledger")

        data.append(0x0A)
        try data.write(to: ledger, options: .atomic)
        let afterTail = scan(source)
        try expect(afterTail.tools[name]?.map(\.total) == [29, 49, 63], "completed tail must be counted once")
        try expect(scan(source).today.total == 29, "unchanged ledger must not double count")

        let malformed = data + Data("invalid JSON\n".utf8)
        try malformed.write(to: ledger, options: .atomic)
        let failed = scan(source)
        try expect(failed.sourceStatus[name] == .failed && failed.today.total == 29
                   && failed.nowledgeUnreportedCalls == [4, 4, 4], "invalid replacement must retain confirmed usage")
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
        let failedTomorrow = scan(source, at: tomorrow)
        try expect(failedTomorrow.nowledgeSampleDay == sampleDay && failedTomorrow.thirty.total == 58,
                   "previous successful day and in-window cached usage must survive a failed rollover")

        let replacement = try usage(0, model: "gpt-5", input: 4, output: 1)
        try replacement.write(to: ledger, options: .atomic)
        let recovered = scan(source)
        try expect(recovered.sourceStatus[name] == .available && recovered.today.total == 5,
                   "ledger rotation should replace its snapshot instead of adding to it")
    }
}
