import Cocoa
import SQLite3
import Darwin
import Network
import os

// MARK: - 离线自检和本地夹具

/// 离线网络夹具会在非主线程交付。超时返回后迟到的回调不能再修改测试栈上的变量。
private final class FixtureResponse<Value: Sendable>: Sendable {
    private let value = OSAllocatedUnfairLock<Value?>(initialState: nil)
    private let ready = DispatchSemaphore(value: 0)

    func resolve(_ result: Value) {
        value.withLock { $0 = result }
        ready.signal()
    }

    func wait(seconds: TimeInterval = 5) -> Value? {
        guard ready.wait(timeout: .now() + seconds) == .success else { return nil }
        return value.withLock { $0 }
    }
}

final class ProfileFixtureProtocol: URLProtocol {
    private struct Response {
        var status = 200
        var body = Data()
        var delay: TimeInterval = 0
    }
    private static let fixture = OSAllocatedUnfairLock(initialState: Response())

    static var status: Int {
        get { fixture.withLock { $0.status } }
        set { fixture.withLock { $0.status = newValue } }
    }
    static var body: Data {
        get { fixture.withLock { $0.body } }
        set { fixture.withLock { $0.body = newValue } }
    }
    static var delay: TimeInterval {
        get { fixture.withLock { $0.delay } }
        set { fixture.withLock { $0.delay = newValue } }
    }

    private let stateLock = NSLock()
    private var cancelled = false

    private func isCancelled() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return cancelled
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, body, delay) = Self.fixture.withLock { ($0.status, $0.body, $0.delay) }
        if delay > 0 {
            let deadline = Date().addingTimeInterval(delay)
            while Date() < deadline {
                if isCancelled() { return }
                Thread.sleep(forTimeInterval: min(0.01, max(0, deadline.timeIntervalSinceNow)))
            }
        }
        guard !isCancelled() else { return }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "ProfileFixture", code: 1))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        guard !isCancelled() else { return }
        client?.urlProtocol(self, didLoad: body)
        guard !isCancelled() else { return }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        stateLock.lock()
        cancelled = true
        stateLock.unlock()
    }
}

final class FetcherFixtureProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)
    private static let fixture = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    static var handler: Handler? {
        get { fixture.withLock { $0 } }
        set { fixture.withLock { $0 = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let fn = Self.handler
        guard let url = request.url, let fn = fn else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "FetcherFixture", code: 1))
            return
        }
        let (status, headers, body) = fn(request)
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "FetcherFixture", code: 2))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
enum CodexOfflineRegression {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw Failure(description: message) }
    }

    private static func verifyPanelMaterials() throws {
        try expect(PanelBackgroundStyle.parse(nil) == .solid && PanelBackgroundStyle.parse("bad") == .solid,
                   "background default")
        let fallback: [(PanelBackgroundStyle, PanelBackgroundStyle)] = [
            (.solid, .solid), (.classicMaterial, .classicMaterial), (.liquidGlass, .classicMaterial)
        ]
        for (style, legacy) in fallback {
            try expect(PanelBackgroundStyle.parse(style.rawValue) == style, "background preference round-trip")
            for supported in [false, true] {
                let normal = style.effective(liquidSupported: supported, reduceTransparency: false)
                let reduced = style.effective(liquidSupported: supported, reduceTransparency: true)
                try expect(normal == (supported ? style : legacy) && reduced == .solid,
                           "incorrect fallback for \(style), liquid support \(supported)")
            }
        }

        // 复用同一块背景，覆盖只改变对比度、退回纯色和重新开启材质。
        let veil = MaterialVeil(frame: NSRect(x: 0, y: 0, width: 330, height: 480))
        let solid = PanelMaterial.solid
        try expect(!solid.usesGlass && solid.foreground(.secondaryLabelColor) == .secondaryLabelColor
                   && solid.accent == PanelAccent.codex.color, "solid panel must preserve its original palette")
        for style in [PanelBackgroundStyle.classicMaterial, .liquidGlass] {
            let standard = PanelMaterial(style: style, increasedContrast: false)
            let strong = PanelMaterial(style: style, increasedContrast: true)
            try expect(strong.foreground(.secondaryLabelColor) == .labelColor,
                       "high contrast left secondary text muted for \(style)")
            // 同一对动态色须随绘制外观切换，浅色下主文字更暗，深色下主文字更亮。
            let primary = standard.foreground(.labelColor)
            let secondary = standard.foreground(.secondaryLabelColor)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                var ordered = false
                NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                    guard let p = primary.usingColorSpace(.sRGB)?.brightnessComponent,
                          let s = secondary.usingColorSpace(.sRGB)?.brightnessComponent else { return }
                    ordered = name == .aqua ? p < s : p > s
                }
                try expect(ordered, "incorrect label hierarchy for \(style), \(name.rawValue)")
            }
            for material in [standard, strong, solid, standard, solid] {
                try expect(veil.apply(material), "material change was ignored")
                try expect(!veil.apply(material), "unchanged material requested a rebuild")
                try expect(veil.material == material && veil.isHidden == (material.style == .solid),
                           "stale background after switching to \(material)")
                try expect(veil.hitTest(NSPoint(x: 30, y: 30)) == nil, "background intercepted a click")
                try expect(material.foreground(.systemRed) == .systemRed, "material changed an error color")
            }
        }
    }

    static func run() -> Int32 {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsage-self-test-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try ConcurrencyRegression.mainEvents()
            try LocalUsageTrendRegression.run(root: root)
            try LocalChartRegression.run()
            try EmberRegression.run()
            try AccountUsageScannerRegression.run(root: root)
            try AccountUsageRegression.run()
            try NowledgeUsageRegression.run(in: root)
            try CindyUsageRegression.run(in: root)
            try TiboAlertRegression.run()
            try ResetExpiryRegression.run()
            try expect(ResetExpiryHint(remaining: 0) == nil && ResetExpiryHint(remaining: 259_201) == nil &&
                       ResetExpiryHint(remaining: 259_200)?.urgent == false &&
                       ResetExpiryHint(remaining: 86_401)?.urgent == false &&
                       ResetExpiryHint(remaining: 86_400)?.urgent == true &&
                       ResetExpiryHint(remaining: 59)?.countdown == "1 分钟内到期", "重置卡临期边界")
            // Official reader uses mock responses and a temporary auth directory only.
            let fakeHome = root.appendingPathComponent("fake-home")
            try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
            let payload = try JSONSerialization.data(withJSONObject: ["email": "fixture@example.invalid", "sub": "fixture-subject"])
            let encoded = payload.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let authObject: [String: Any] = ["tokens": ["access_token": "fake-access", "id_token": "x.\(encoded).x", "account_id": "fixture-workspace"]]
            let authData = try JSONSerialization.data(withJSONObject: authObject)
            try authData.write(to: fakeHome.appendingPathComponent("auth.json"))
            let expectedAuth = CodexAuth.load(at: fakeHome.appendingPathComponent("auth.json").path)
            try expect(expectedAuth?.tokens.email == "fixture@example.invalid", "root email claim not parsed")
            guard let request = OfficialUsageReader.request(expected: expectedAuth) else { throw Failure(description: "valid auth request rejected") }
            try expect(request.url == OfficialUsageReader.endpoint && request.value(forHTTPHeaderField: "ChatGPT-Account-ID") == "fixture-workspace", "workspace header missing")
            let nativeFixture: [String: Any] = ["stats": ["lifetime_tokens": 42, "daily_usage_buckets": [["start_date": "2026-11-05", "tokens": 42]]]]
            let native = OfficialUsageReader.parse(nativeFixture)
            try expect(native?.lifetime == 42 && native?.days["2026-11-05"] == 42, "native profile parsing failed")
            let mockConfig = URLSessionConfiguration.ephemeral
            mockConfig.protocolClasses = [ProfileFixtureProtocol.self]
            ProfileFixtureProtocol.body = try JSONSerialization.data(withJSONObject: nativeFixture)
            ProfileFixtureProtocol.status = 200; ProfileFixtureProtocol.delay = 0
            if case .success(let snapshot) = OfficialUsageReader.read(expected: expectedAuth, authPath: fakeHome.appendingPathComponent("auth.json").path, configuration: mockConfig) {
                try expect(snapshot.lifetime == 42, "mock profile result wrong")
            } else { throw Failure(description: "mock profile failed") }
            ProfileFixtureProtocol.body = Data(#"{"stats":{"lifetime_tokens":123,"daily_usage_buckets":[{"start_date":"2026-11-05","tokens":42},null,{"start_date":"2026-11-07","tokens":81}]}}"#.utf8)
            if case .failure(.invalid) = OfficialUsageReader.read(expected: expectedAuth,
                authPath: fakeHome.appendingPathComponent("auth.json").path, configuration: mockConfig) {} else {
                throw Failure(description: "a malformed daily bucket was accepted as an empty or sparse chart")
            }
            try expect(OfficialUsageReader.parse(["summary": ["lifetimeTokens": 42], "dailyUsageBuckets": "bad"]) == nil,
                       "a malformed app-server bucket list was treated as missing")
            try expect(OfficialUsageReader.parse(["stats": ["lifetime_tokens": 42]])?.lifetime == 42,
                       "a valid lifetime-only response requires no daily buckets")
            ProfileFixtureProtocol.status = 401
            if case .failure(.unauthorized) = OfficialUsageReader.read(expected: expectedAuth, authPath: fakeHome.appendingPathComponent("auth.json").path, configuration: mockConfig) {} else { throw Failure(description: "401 was not surfaced") }
            ProfileFixtureProtocol.status = 200; ProfileFixtureProtocol.body = Data(repeating: 120, count: 2 * 1024 * 1024 + 1)
            if case .failure = OfficialUsageReader.read(expected: expectedAuth, authPath: fakeHome.appendingPathComponent("auth.json").path, configuration: mockConfig) {} else { throw Failure(description: "oversize response accepted") }
            ProfileFixtureProtocol.body = Data(); ProfileFixtureProtocol.delay = 0.3
            if case .failure(.timeout) = OfficialUsageReader.read(expected: expectedAuth, timeout: 0.05, authPath: fakeHome.appendingPathComponent("auth.json").path, configuration: mockConfig) {} else { throw Failure(description: "profile timeout not handled") }
            ProfileFixtureProtocol.delay = 0
            let changedWorkspace: [String: Any] = ["tokens": ["access_token": "fake-access", "id_token": "x.\(encoded).x", "account_id": "other-workspace"]]
            try JSONSerialization.data(withJSONObject: changedWorkspace).write(to: fakeHome.appendingPathComponent("auth.json"))
            if case .failure(.identityMismatch) = OfficialUsageReader.read(expected: expectedAuth, authPath: fakeHome.appendingPathComponent("auth.json").path) {} else { throw Failure(description: "workspace switch accepted") }
            try authData.write(to: fakeHome.appendingPathComponent("auth.json"))
            let wrongHome = root.appendingPathComponent("wrong-home").path
            if case .failure(.identityMismatch) = OfficialUsageReader.read(expected: expectedAuth, authPath: wrongHome + "/auth.json") {} else { throw Failure(description: "different credential home accepted") }
            try expect(OfficialUsageReader.parse(["summary": [:], "dailyUsageBuckets": [["startDate":"2026-02-30", "tokens":1]]]) == nil, "invalid official date accepted")
            try expect(UsageAttribution.owner(path: "/data/a/file.jsonl", roots: ["/data", "/data/a", "/data/a"]) == 1, "duplicate or overlapping roots attributed twice")

            try expect(UsageComparison.compare(0, 0) == .unchanged && UsageComparison.compare(10, 0) == .fromZero(10), "zero-base comparison wrong")
            try expect(UsageComparison.compare(10_001, 10_000).text == "+0.01%"
                       && UsageComparison.compare(9_999, 10_000).text == "−0.01%"
                       && UsageComparison.compare(99_999, 100_000).text == "降幅<0.01%"
                       && UsageComparison.compare(100_001, 100_000).text == "增幅<0.01%",
                       "a small change was displayed as signed zero")
            try expect(UsageComparison.compare(700, 1_000_000).text == "−99.93%"
                       && UsageComparison.compare(5, 1_000).text == "−99.50%"
                       && UsageComparison.compare(1, 10_000).text == "−99.99%"
                       && UsageComparison.compare(1, 1_000_000).text == "降幅>99.99%"
                       && UsageComparison.compare(1, 1e18).text == "降幅>99.99%"
                       && UsageComparison.compare(0, 1_000_000).text == "−100%",
                       "small positive usage must not look like zero")
            let compareNow = Date()
            let compareFmt = DateFormatter(); compareFmt.locale = Locale(identifier: "en_US_POSIX")
            compareFmt.timeZone = .current; compareFmt.dateFormat = "yyyy-MM-dd"
            func compareKey(_ offset: Int) -> String {
                compareFmt.string(from: Calendar.current.date(byAdding: .day, value: -offset, to: compareNow)!)
            }
            // 今日 118、昨日 100、前 5 日 88、更早 7 日 100：日环比 +18%、周环比 −6%
            let complete = OfficialUsageSnapshot(lifetime: nil, days: Dictionary(uniqueKeysWithValues: (0..<14).map { i in
                (compareKey(i), Double(i == 0 ? 118 : (i == 1 ? 100 : (i < 7 ? 88 : 100))))
            }), fetchedAt: compareNow)
            let comparisons = UsageComparison.evaluate(snapshot: complete, now: compareNow)
            try expect(comparisons.0.value.text == "+18%" && comparisons.1.value.text == "−6%", "complete comparison mismatch")
            try expect(comparisons.0.description.contains("\(compareKey(0)) 对比 \(compareKey(1))（今日未结束）")
                       && comparisons.0.description.contains("官方账号用量")
                       && comparisons.0.description.contains("今日暂计 118 Token，昨日全天 100 Token"), "daily range, amounts or source incorrect")
            try expect(comparisons.1.description.contains("\(compareKey(6)) 至 \(compareKey(0))")
                       && comparisons.1.description.contains("\(compareKey(13)) 至 \(compareKey(7))")
                       && comparisons.1.description.contains("两组7日总量比较")
                       && comparisons.1.description.contains("（最近7日总量−前7日总量）÷前7日总量×100%"), "weekly range or formula incorrect")
            // 今日只取一个来源。图表、读数和两种环比同步切回官方，累计与历史不变。
            let openEnd = OfficialUsageSnapshot(lifetime: nil, days: complete.days.filter { $0.key != compareKey(0) }, fetchedAt: compareNow)
            let localEstimate = AccountTodayEstimate(day: compareKey(0), tokens: 118)
            var delayed = complete
            delayed.days[compareKey(0)] = 1
            for partial in [openEnd, delayed] {
                let estimated = UsageComparison.evaluate(snapshot: partial, now: compareNow, estimate: localEstimate)
                try expect(estimated.0.value == comparisons.0.value && estimated.1.value == comparisons.1.value
                           && estimated.0.description.contains("本机估算") && estimated.1.description.contains("本机估算"),
                           "chart and comparisons must use the same account estimate exactly once")
                let chart = DailyUsageChart.entries(snapshot: partial, estimate: localEstimate, now: compareNow).0
                try expect(chart.last?.1 == .scanned(118) && chart.dropLast().last?.1 == .reported(100),
                           "account estimate overwrote history or failed to replace incomplete today")
            }
            let unfilled = UsageComparison.evaluate(snapshot: openEnd, now: compareNow)
            try expect(unfilled.0.value == .insufficient && unfilled.0.description.contains("缺少日期：\(compareKey(0))"), "missing today without estimate not flagged")
            let priorDay = AccountTodayEstimate(day: compareKey(1), tokens: 999)
            try expect(DailyUsageChart.entries(snapshot: openEnd, estimate: priorDay, now: compareNow).0.last?.1 == .missing
                       && UsageComparison.evaluate(snapshot: openEnd, now: compareNow, estimate: priorDay).0.value == .insufficient,
                       "yesterday's estimate carried forward")
            let dailyReadout = DailyUsageChart(snapshot: delayed, estimate: localEstimate)
            dailyReadout.onReadingChange = { _, _, _ in }
            try expect(dailyReadout.selectedTextForPreview.contains("本机估算") && !dailyReadout.selectedTextForPreview.contains("官方"),
                       "matched estimate labeled as official")
            dailyReadout.update(snapshot: complete, estimate: localEstimate)
            try expect(dailyReadout.selectedTextForPreview.contains("官方 118 Token（今日暂计）")
                       && !UsageComparison.evaluate(snapshot: complete, now: compareNow, estimate: localEstimate).0.description.contains("本机估算"),
                       "official catch-up must retire estimate")
            let offlineChart = DailyUsageChart.entries(snapshot: nil, estimate: localEstimate, now: compareNow).0
            try expect(offlineChart.last?.1 == .scanned(118) && offlineChart.dropLast().allSatisfy { $0.1 == .missing },
                       "unavailable official usage must not fabricate history")
            var yearComponents = DateComponents(); yearComponents.year = 2026; yearComponents.month = 1; yearComponents.day = 2; yearComponents.hour = 12
            let yearNow = Calendar.current.date(from: yearComponents)!
            let yearBoundary = OfficialUsageSnapshot(lifetime: nil, days: ["2026-01-02": 1], fetchedAt: yearNow)
            let boundary = UsageComparison.evaluate(snapshot: yearBoundary, now: yearNow)
            try expect(boundary.0.description.contains("2026-01-02 对比 2026-01-01")
                       && boundary.1.description.contains("2025-12-27 至 2026-01-02")
                       && boundary.1.description.contains("2025-12-20 至 2025-12-26"), "cross-year dates incorrect")
            let noDate = UsageComparison.evaluate(snapshot: nil, now: compareNow)
            try expect(noDate.0.value == .insufficient && noDate.0.description.contains("尚未取得"), "missing source not explained")
            let stale = UsageComparison.evaluate(snapshot: complete, now: compareNow.addingTimeInterval(1801))
            try expect(stale.1.value == .insufficient && stale.1.description.contains("已过期"), "stale comparison allowed")
            var missingDays = complete
            missingDays.days.removeValue(forKey: compareKey(11))
            let unknownSparse = UsageComparison.evaluate(snapshot: missingDays, now: compareNow)
            try expect(unknownSparse.0.value == comparisons.0.value && unknownSparse.1.value == .insufficient
                       && unknownSparse.1.description.contains(compareKey(11)), "unknown sparse date or independent windows wrong")
            missingDays.sparsePolicy = .officialActivity
            let officialSparse = UsageComparison.evaluate(snapshot: missingDays, now: compareNow)
            try expect(officialSparse.0.value == comparisons.0.value && officialSparse.1.value != .insufficient
                       && officialSparse.1.description.contains("按 0"), "official sparse date not counted as zero")
            try expect(missingDays.day(compareKey(11)) == .inferredZero && missingDays.day(compareKey(14)) == .missing
                       && missingDays.day(compareKey(-1)) == .missing, "sparse date bounds wrong")
            var outside = missingDays; outside.days.removeValue(forKey: compareKey(13))
            let outsideResult = UsageComparison.evaluate(snapshot: outside, now: compareNow)
            try expect(outsideResult.0.value == comparisons.0.value && outsideResult.1.value == .insufficient
                       && outsideResult.1.description.contains(compareKey(13)), "out-of-range date was invented")
            var explicitZero = complete; explicitZero.days[compareKey(1)] = 0
            try expect(UsageComparison.evaluate(snapshot: explicitZero, now: compareNow).0.value == .fromZero(118), "zero-base comparison incorrect")
            let emptyOfficial = OfficialUsageReader.parse(["stats": ["lifetime_tokens": 42, "daily_usage_buckets": []]])
            try expect(emptyOfficial?.day("2026-11-05") == .missing, "empty official days were fabricated")
            try expect(OfficialUsageReader.parse(["metadata": ["stats_error": "failure"], "stats": ["daily_usage_buckets": [["start_date": "2026-11-05", "tokens": 1]]]]) == nil,
                       "failed stats exposed sparse policy")
            let nativeSparse = OfficialUsageReader.parse(["stats": ["daily_usage_buckets": [["start_date": "2026-11-03", "tokens": 0], ["start_date": "2026-11-05", "tokens": 5]]]])
            try expect(nativeSparse?.day("2026-11-03") == .reported(0) && nativeSparse?.day("2026-11-04") == .inferredZero && nativeSparse?.day("2026-11-02") == .missing,
                       "native sparse, explicit zero, or range semantics incorrect")

            let now = Date(timeIntervalSince1970: 1_800_000_000)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
            for (offset, weekday) in weekdays.enumerated() {
                let date = calendar.date(from: DateComponents(year: 2026, month: 11, day: 8 + offset, hour: 6, minute: 15))!
                let expected = String(format: "11-%02d %@ 06:15", 8 + offset, weekday)
                try expect(Fmt.quotaReset(date) == expected, "quota reset weekday or local time is incorrect")
                try expect(Fmt.dayTime(date) == String(format: "11-%02d 06:15", 8 + offset),
                           "machine-readable date format changed")
            }
            try expect(Fmt.tokensAbbr(20_000) == "20K" && Fmt.tokensAbbr(300_000) == "300K"
                       && Fmt.tokensAbbr(1_500_000) == "1.5M" && Fmt.tokensAbbr(nil) == "--",
                       "token abbreviation scale or missing value is incorrect")
            let visibleModels = TokenModelList.visible([
                "gpt-zero": ModelTokenUsage(),
                "gpt-a": ModelTokenUsage(input: 80, output: 20, total: 100),
                "gpt-b": ModelTokenUsage(input: 150, output: 50, total: 200)
            ])
            try expect(visibleModels.map { $0.name } == ["gpt-b", "gpt-a"],
                       "model details are not sorted by usage with zero rows filtered")

            try expect(CodexNumber.finite(Double.nan) == nil, "NaN accepted as a quota value")
            try expect(CodexNumber.finite(Double.infinity) == nil, "infinity accepted as a quota value")
            try expect(CodexNumber.finite(true) == nil, "boolean accepted as a quota value")
            try expect(CodexNumber.nonnegativeInteger(Double(Int.max)) == nil
                       && CodexNumber.nonnegativeInteger(1e100) == nil
                       && CodexNumber.nonnegativeInteger(1.5) == nil,
                       "out-of-range or fractional card count was accepted")
            try expect(CodexNumber.nonnegativeInteger(0) == 0,
                       "valid zero card count was rejected")

            for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
                let card = PanelCardView()
                let strip = PanelComparisonStack(pairs: [("日环比", "+18%", "对比口径")])
                card.appearance = NSAppearance(named: appearanceName); strip.appearance = NSAppearance(named: appearanceName)
                card.updateLayer(); strip.updateLayer()
                try expect(card.layer?.backgroundColor != nil && strip.layer?.backgroundColor != nil
                           && card.layer?.backgroundColor != strip.layer?.backgroundColor,
                           "comparison strip must keep a transparent background inside the card")
            }

            let tiers: [(Int?, RemainingColorTier)] = [
                (nil, .normal), (0, .red), (19, .red), (20, .orange), (39, .orange),
                (40, .normal), (79, .normal), (80, .green), (100, .green)
            ]
            for (remaining, expected) in tiers {
                try expect(RemainingColorTier(remaining: remaining) == expected,
                           "wrong menu bar color tier for \(remaining.map(String.init) ?? "nil")")
            }
            let previewLine = StackImage.Line(label: "5H", value: "90%", remaining: 90)
            let oneDigit = StackImage.Line(label: "5H", value: "9%", remaining: 9)
            let threeDigits = StackImage.Line(label: "7D", value: "100%", remaining: 100)
            let warned = StackImage.Line(label: "⚠ 7D", value: "100%", remaining: 100)
            let barWidth = StackImage.make(line1: previewLine, line2: previewLine).size.width
            let wide = StackImage.make(line1: previewLine, line2: threeDigits).size.width
            let warningWidth = StackImage.make(line1: previewLine, line2: warned).size.width
            try expect(barWidth <= 42 && wide > barWidth && warningWidth > wide &&
                       StackImage.make(line1: oneDigit, line2: nil).size.width < barWidth &&
                       StackImage.make(line1: oneDigit, line2: previewLine).size.width == barWidth,
                       "menu bar must fit its longest actual line without reserving absent digits or warning glyphs")
            print("StackImage widths (pt): regular=\(barWidth) full=\(wide) warning=\(warningWidth)")
            let barNow = Date(timeIntervalSince1970: 100_000)
            let barElapsed = StackImage.Line.quota(label: "7D", usedPercent: 90, stale: false,
                                                   reset: barNow, now: barNow)
            let barFuture = StackImage.Line.quota(label: "7D", usedPercent: 90, stale: false,
                                                  reset: barNow + 1, now: barNow)
            let barStale = StackImage.Line.quota(label: "7D", usedPercent: 90, stale: true,
                                                 reset: nil, now: barNow)
            try expect(barElapsed.label == "⚠ 7D" && barElapsed.value == "--" && barElapsed.remaining == nil
                       && barFuture.label == "7D" && barFuture.value == "10%"
                       && barStale.label == "⚠ 7D" && barStale.value == "10%",
                       "menu bar should withhold a past cycle without clearing stale or future data")
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = NSAppearance(named: name)!
                // 菜单栏图片已全面动态取色；此处分外观验证解析结果与渲染仍然成立
                let green = RemainingColorTier.green.color(for: appearance).usingColorSpace(.sRGB)
                try expect(green.map { $0.greenComponent > $0.redComponent
                                      && $0.greenComponent > $0.blueComponent } == true,
                           "green tier did not resolve to green for \(name.rawValue)")
                let image = StackImage.make(line1: previewLine, line2: previewLine, appearance: appearance)
                try expect(!image.isTemplate && image.cacheMode == .never
                           && image.size.width > 0 && image.tiffRepresentation != nil,
                           "menu bar uncached color image did not render for \(name.rawValue)")
                // 取余量条中线。只有底槽的像素约 22% 不透明，已填充部分为文字色。
                for value in [0, 8, 25, 57, 100] {
                    let line = StackImage.Line(label: "7D", value: "\(value)%", remaining: value)
                    let bar = StackImage.make(line1: line, line2: nil, appearance: appearance)
                    guard let data = bar.tiffRepresentation, let rep = NSBitmapImageRep(data: data)
                    else { throw Failure(description: "missing single-window menu bar image") }
                    let scale = CGFloat(rep.pixelsWide) / bar.size.width
                    let width = Int((bar.size.width - 1) * scale)
                    let y = rep.pixelsHigh - Int(4 * scale) - 1
                    let alpha = (0..<width).map { rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0 }
                    let fill = CGFloat(alpha.filter { $0 > 0.6 }.count)
                    try expect(abs(fill - CGFloat(width * value) / 100) <= 1.5 && alpha[width / 2] > 0.1,
                               "incorrect remaining quota bar at \(value)%")
                }
                for line in [barStale, barElapsed, StackImage.Line(label: "30D", value: "--", remaining: nil)] {
                    let image = StackImage.make(line1: line, line2: nil, appearance: appearance)
                    guard let data = image.tiffRepresentation, let rep = NSBitmapImageRep(data: data)
                    else { throw Failure(description: "missing stale menu bar image") }
                    let y = rep.pixelsHigh - Int(4 * CGFloat(rep.pixelsHigh) / image.size.height) - 1
                    try expect((rep.colorAt(x: rep.pixelsWide / 2, y: y)?.alphaComponent ?? 1) == 0,
                               "stale or absent data must not draw a remaining quota bar")
                }
                // 未读铃铛只能增加左侧一列，不得挤压或覆盖警告、额度文字。
                for second in [warned, nil] {
                    func pixels(bell: Bool) -> NSBitmapImageRep? {
                        StackImage.make(line1: previewLine, line2: second, appearance: appearance, bell: bell)
                            .tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }
                    }
                    guard let plain = pixels(bell: false), let unread = pixels(bell: true),
                          unread.pixelsHigh == plain.pixelsHigh, unread.pixelsWide > plain.pixelsWide
                    else { throw Failure(description: "missing Tibo bell column") }
                    let dx = unread.pixelsWide - plain.pixelsWide
                    var hasBlue = false
                    for y in 0..<plain.pixelsHigh {
                        for x in 0..<dx {
                            if let c = unread.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                               c.alphaComponent > 0.5, c.blueComponent > c.redComponent + 0.2 { hasBlue = true }
                        }
                        for x in 0..<plain.pixelsWide where plain.colorAt(x: x, y: y) != unread.colorAt(x: x + dx, y: y) {
                            throw Failure(description: "Tibo bell changed the quota or warning pixels")
                        }
                    }
                    try expect(hasBlue, "missing blue Tibo bell on the left")
                }
            }

            // 外观重绘必须真正改变文字颜色：浅色外观画深字，深色外观画浅字。
            func neutralInkCount(_ image: NSImage, white: Bool) -> Int {
                guard let data = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: data) else { return 0 }
                var count = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              color.alphaComponent > 0.8 else { continue }
                        let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                        let brightness = (channels[0] + channels[1] + channels[2]) / 3
                        let grayscale = channels.allSatisfy { abs($0 - brightness) < 0.02 }
                        if grayscale && (white ? brightness > 0.8 : brightness < 0.2) { count += 1 }
                    }
                }
                return count
            }
            let neutralLine = StackImage.Line(label: "5H", value: "50%", remaining: 50)
            let lightImage = StackImage.make(line1: neutralLine, line2: neutralLine,
                                             appearance: NSAppearance(named: .aqua)!)
            let darkImage = StackImage.make(line1: neutralLine, line2: neutralLine,
                                            appearance: NSAppearance(named: .darkAqua)!)
            try expect(neutralInkCount(lightImage, white: false) > 0,
                       "light appearance override did not draw dark menu bar text")
            try expect(neutralInkCount(darkImage, white: true) > 0,
                       "dark appearance override did not draw light menu bar text")

            // 菜单栏匀速进度差六档：d = 剩余 − 参考，边界逐一核对；新鲜 0% 强制红。
            let paceEdges: [(Int, MenuBarPaceTier)] = [
                (16, .cyan), (15, .green), (6, .green), (5, .normal), (1, .normal), (0, .normal),
                (-1, .yellow), (-5, .yellow), (-6, .orange), (-15, .orange), (-16, .red)
            ]
            for (difference, expected) in paceEdges {
                try expect(MenuBarPaceTier.tier(remaining: 50 + difference, reference: 50) == expected,
                           "wrong menu bar pace tier for difference \(difference)")
            }
            for reference in [0, 1, nil] as [Int?] {
                try expect(MenuBarPaceTier.tier(remaining: 0, reference: reference) == .red,
                           "fresh 0% must stay red regardless of the reference")
            }
            try expect(MenuBarPaceTier.tier(remaining: nil, reference: 50) == .normal
                       && MenuBarPaceTier.tier(remaining: 50, reference: nil) == .normal
                       && MenuBarPaceTier.tier(remaining: nil, reference: nil) == .normal,
                       "missing remaining or reference must fall back to normal")
            // 参考线与面板 QuotaPace.fraction + Comparison.reference 完全同口径；非法输入无参考线。
            let paceOrigin = Date(timeIntervalSince1970: 2_000_000)
            for pace in [QuotaPace.fiveHour, .sevenDay] {
                for ratio in [0.0, 0.001, 0.125, 0.5, 0.7455, 0.999, 1.0] {
                    let reset = paceOrigin.addingTimeInterval(pace.duration * ratio)
                    let expected = pace.fraction(reset: reset, now: paceOrigin, fresh: true).map { Int(($0 * 100).rounded()) }
                    try expect(MenuBarPaceTier.reference(reset: reset, duration: pace.duration, now: paceOrigin) == expected,
                               "menu bar reference diverged from the panel for a \(Int(pace.duration))s window at \(ratio)")
                }
            }
            let paceMonth = 2_592_000.0
            try expect(MenuBarPaceTier.reference(reset: paceOrigin.addingTimeInterval(paceMonth / 2), duration: paceMonth,
                                                 now: paceOrigin) == 50,
                       "30-day window midpoint should reference 50%")
            for duration in [0.0, -60, Double.infinity, Double.nan] {
                try expect(MenuBarPaceTier.reference(reset: paceOrigin.addingTimeInterval(60), duration: duration,
                                                     now: paceOrigin) == nil,
                           "invalid window duration must not produce a reference")
            }
            try expect(MenuBarPaceTier.reference(reset: nil, duration: paceMonth, now: paceOrigin) == nil
                       && MenuBarPaceTier.reference(reset: paceOrigin, duration: paceMonth, now: paceOrigin) == nil
                       && MenuBarPaceTier.reference(reset: paceOrigin.addingTimeInterval(-1), duration: paceMonth, now: paceOrigin) == nil
                       && MenuBarPaceTier.reference(reset: paceOrigin.addingTimeInterval(paceMonth + 1), duration: paceMonth,
                                                    now: paceOrigin) == nil,
                       "reference must be nil without a reset, at or past the reset, or beyond the window")
            // lastOK 对齐：两次拉取之间 now 推进不改变速度色也不产生 ⚠；若改用 now，参考线会后移并跨档。
            let paceReset = barNow.addingTimeInterval(9_000)   // 5 小时窗口半程，采样时刻参考 50
            func paced(_ usedPercent: Double?, now: Date, stale: Bool = false, reset: Date? = paceReset,
                       error: String? = nil, lastOK: Date? = barNow) -> StackImage.Line {
                StackImage.Line.quota(label: "5H", usedPercent: usedPercent, stale: stale, reset: reset,
                                      now: now, paceDuration: QuotaPace.fiveHour.duration,
                                      error: error, lastOK: lastOK)
            }
            let paceEarly = paced(45, now: barNow.addingTimeInterval(60))
            let paceLate = paced(45, now: barNow.addingTimeInterval(240))
            try expect(paceEarly.label == "5H" && paceEarly.value == "55%" && paceEarly.paceTier == .normal
                       && paceLate.label == "5H" && paceLate.paceTier == paceEarly.paceTier,
                       "pace tier drifted between two renders of the same reading")
            let paceUnanchored = StackImage.Line.quota(label: "5H", usedPercent: 45, stale: false, reset: paceReset,
                                                       now: barNow.addingTimeInterval(240), paceDuration: QuotaPace.fiveHour.duration)
            try expect(paceUnanchored.paceTier == .green,
                       "control sample: a render-time reference would have crossed a tier boundary")
            // 报错：首次失败立即带 ⚠，旧值保留采样时刻的速度色（而非回退白），且不随 now 漂移。
            let paceFailed = paced(30, now: barNow.addingTimeInterval(30), error: "timeout")
            try expect(paceFailed.label == "⚠ 5H" && paceFailed.value == "70%" && paceFailed.paceTier == .cyan
                       && paced(30, now: barNow.addingTimeInterval(200), error: "timeout").paceTier == .cyan,
                       "an error must warn at once while keeping the sampled pace color")
            let paceStale = paced(80, now: barNow.addingTimeInterval(900), stale: true)
            let paceStaleEmpty = paced(nil, now: barNow.addingTimeInterval(900), stale: true)
            try expect(paceStale.label == "⚠ 5H" && paceStale.value == "20%" && paceStale.paceTier == .red
                       && paceStaleEmpty.label == "⚠ 5H" && paceStaleEmpty.value == "--" && paceStaleEmpty.remaining == nil,
                       "stale data must warn while keeping its sampled pace color")
            let paceNoReset = paced(50, now: barNow, reset: nil)
            let paceElapsed = paced(50, now: paceReset.addingTimeInterval(1))
            try expect(paceNoReset.label == "⚠ 5H" && paceNoReset.value == "50%" && paceNoReset.paceTier == .normal,
                       "a missing reset must warn instead of guessing a pace color")
            try expect(paceElapsed.label == "⚠ 5H" && paceElapsed.value == "--" && paceElapsed.remaining == nil,
                       "an elapsed reset must withhold the value")
            // 真值表：⚠ 当且仅当过期、报错、已过重置、无值或算不出参考线；无 ⚠ 的白色必为 0 ≤ d ≤ 5 且剩余 > 0。
            let percents: [Double?] = [nil, 100, 70, 50, 30]
            let resets: [Date?] = [paceReset, nil]
            let lastOKs: [Date?] = [barNow, nil]
            var paceTruthCases = 0
            for usedPercent in percents {
                for reset in resets {
                    for lastOK in lastOKs {
                        for stale in [false, true] {
                            for hasError in [false, true] {
                                for elapsed in [false, true] {
                                    let now = elapsed ? paceReset.addingTimeInterval(1) : barNow.addingTimeInterval(60)
                                    let line = paced(usedPercent, now: now, stale: stale, reset: reset,
                                                     error: hasError ? "timeout" : nil, lastOK: lastOK)
                                    let reference = MenuBarPaceTier.reference(reset: reset, duration: QuotaPace.fiveHour.duration,
                                                                              now: lastOK ?? now)
                                    let expectWarning = stale || hasError || elapsed || line.remaining == nil || reference == nil
                                    try expect(line.label.hasPrefix("⚠ ") == expectWarning,
                                               "warning channel diverged from its inputs")
                                    paceTruthCases += 1
                                    guard !line.label.hasPrefix("⚠ ") else { continue }
                                    guard let remaining = line.remaining, let reference else {
                                        throw Failure(description: "unwarned menu bar line lacks a value or reference")
                                    }
                                    try expect(line.value == "\(remaining)%", "unwarned menu bar value must match its remaining")
                                    if line.paceTier == .normal {
                                        try expect(remaining > 0 && (0...5).contains(remaining - reference),
                                                   "a white menu bar percentage must mean fresh and on pace")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            try expect(paceTruthCases == 160, "pace truth table must cover 160 input combinations")
            // 像素级：数字与底部细条都直接匹配该档色值、且不等于旧剩余档色；含 ⚠ 的单行不画细条。
            // 显式位图上下文直接绘入 sRGB，避开 NSImage tiffRepresentation 经显示器色彩描述文件中转的色偏。
            let paceSamples: [(MenuBarPaceTier, Int)] = [
                (.cyan, 15), (.green, 15), (.normal, 50), (.yellow, 80), (.orange, 90), (.red, 80)
            ]
            func paceBitmap(_ image: NSImage) -> NSBitmapImageRep? {
                guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width),
                                                 pixelsHigh: Int(image.size.height), bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
                rep.size = image.size
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                image.draw(in: NSRect(origin: .zero, size: image.size), from: .zero, operation: .sourceOver,
                           fraction: 1, respectFlipped: false, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                return rep
            }
            func paceResolved(_ color: NSColor, _ appearance: NSAppearance) -> NSColor? {
                var result: NSColor?
                appearance.performAsCurrentDrawingAppearance { result = color.usingColorSpace(.sRGB) }
                return result
            }
            func paceClose(_ a: NSColor?, _ b: NSColor?) -> Bool {
                guard let a, let b else { return false }
                return abs(a.redComponent - b.redComponent) <= 0.05
                    && abs(a.greenComponent - b.greenComponent) <= 0.05
                    && abs(a.blueComponent - b.blueComponent) <= 0.05
            }
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = NSAppearance(named: name)!
                try expect(paceClose(paceResolved(MenuBarPaceTier.normal.color(for: appearance), appearance),
                                     paceResolved(.labelColor, appearance)),
                           "normal pace tier must resolve to the system label color for \(name.rawValue)")
                for (tier, remaining) in paceSamples {
                    let expected = paceResolved(tier.color(for: appearance), appearance)
                    let line = StackImage.Line(label: "5H", value: "\(remaining)%", remaining: remaining, paceTier: tier)
                    let image = StackImage.make(line1: line, line2: nil, appearance: appearance)
                    guard let rep = paceBitmap(image) else { throw Failure(description: "missing paced menu bar image") }
                    let fill = (image.size.width - 1) * CGFloat(remaining) / 100
                    let x = Int(fill / 2), y = rep.pixelsHigh - 4 - 1
                    let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
                    // 系统 labelColor 自带约 0.85 不透明度；其余五档为纯实色。
                    let solidAlpha: CGFloat = tier == .normal ? 0.8 : 0.9
                    try expect(x > 0 && CGFloat(x) < fill && (pixel?.alphaComponent ?? 0) > solidAlpha
                               && paceClose(pixel, expected),
                               "\(tier) bar fill did not use its own pace color for \(name.rawValue)")
                    if tier != .normal {
                        let legacy = paceResolved(RemainingColorTier(remaining: remaining).color(for: appearance), appearance)
                        try expect(!paceClose(pixel, legacy),
                                   "pace bar fill must not fall back to remaining-based color at \(remaining)%")
                    }
                    let width = Int(image.size.width - 1)
                    let beyond = Int(fill) + 2
                    try expect(beyond < width && (rep.colorAt(x: beyond, y: y)?.alphaComponent ?? 1) < 0.5,
                               "pace bar fill length must still equal remaining percentage")
                    // 数字字形实心像素同样取该档颜色；白色档在浅底为深、深底为浅。
                    var digitSharesInk = false
                    for row in 0..<(rep.pixelsHigh - 6) {
                        for column in 0..<rep.pixelsWide {
                            guard let ink = rep.colorAt(x: column, y: row)?.usingColorSpace(.sRGB),
                                  ink.alphaComponent > 0.8, paceClose(ink, expected) else { continue }
                            digitSharesInk = true
                        }
                    }
                    try expect(digitSharesInk, "pace digits for \(tier) must share the tier color")
                    if tier == .normal {
                        let brightness = ((pixel?.redComponent ?? 0) + (pixel?.greenComponent ?? 0)
                                          + (pixel?.blueComponent ?? 0)) / 3
                        try expect(name == .aqua ? brightness < 0.2 : brightness > 0.8,
                                   "normal pace color must stay readable under \(name.rawValue)")
                    }
                }
                for line in [paceFailed, paceStale, paceStaleEmpty, paceNoReset, paceElapsed] {
                    let image = StackImage.make(line1: line, line2: nil, appearance: appearance)
                    guard let data = image.tiffRepresentation, let rep = NSBitmapImageRep(data: data)
                    else { throw Failure(description: "missing warned menu bar image") }
                    let y = rep.pixelsHigh - Int(4 * CGFloat(rep.pixelsHigh) / image.size.height) - 1
                    try expect((rep.colorAt(x: rep.pixelsWide / 2, y: y)?.alphaComponent ?? 1) == 0,
                               "warned menu bar line must not draw a remaining quota bar")
                }
            }

            var previewCreatedStore = false
            let previewHistory = QuotaHistoryStartup.make(visualPreview: true) {
                previewCreatedStore = true
                return QuotaCycleCoordinator(root: root.appendingPathComponent("preview-must-not-exist"),
                    writer: { _, _ in throw Failure(description: "preview writer called") }, deliver: { _ in })
            }
            try expect(previewHistory == nil && !previewCreatedStore &&
                       !FileManager.default.fileExists(atPath: root.appendingPathComponent("preview-must-not-exist").path),
                       "preview created history storage")
            let previewState = QuotaCycleUIState()
            let fixtureSnapshot = QuotaCyclePreviewFixture.make(count: 13)
            previewState.browser.update(fixtureSnapshot.state.closed + [fixtureSnapshot.state.current!])
            let unsavedView = QuotaCycleHistoryView(snapshot: QuotaCycleSnapshot(state: fixtureSnapshot.state, isLoading: false, isSaved: false), available: true, state: previewState)
            try expect(unsavedView.previewText.contains("历史未保存"), "history save failure was not exposed")
            let compactView = QuotaCycleHistoryView(snapshot: fixtureSnapshot, available: true, state: previewState)
            let selectedCycle = fixtureSnapshot.state.current!
            try expect(compactView.previewText == QuotaCycleHistoryView.detail(selectedCycle, pending: nil).0 &&
                       !compactView.previewText.contains("最后观测"), "history should show only its first detail line")
            try expect(compactView.previewTooltip.contains("最后观测") && compactView.previewTooltip.contains("已用"),
                       "compact history lost complete hover details")
            try expect(QuotaCycleChart.usedPercentage(81) == "81%" &&
                       QuotaCycleChart.usedPercentage(0) == "0%" &&
                       QuotaCycleChart.usedPercentage(99.6) == "99.6%" &&
                       QuotaCycleChart.usedPercentage(100) == "100%", "cycle percentage labels incorrect")
            compactView.setFrameSize(NSSize(width: 282, height: 132))
            compactView.layoutSubtreeIfNeeded()
            try expect(compactView.previewPercentageLabels.count == 6 && compactView.previewLayoutFits,
                       "compact percentage row or single detail line does not fit")
            let emptyState = QuotaCycleUIState()
            let loadingView = QuotaCycleHistoryView(snapshot: QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: true, isSaved: true), available: true, state: emptyState)
            try expect(loadingView.previewText.contains("正在读取历史"), "history loading state missing")
            let unstableView = QuotaCycleHistoryView(snapshot: QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: false, isSaved: true), available: false, state: emptyState)
            try expect(unstableView.previewText.contains("无法确认稳定账户"), "unstable account loading state incorrect")
            let noCycles = QuotaCyclePreviewFixture.make(count: 0)
            let history = QuotaCycleHistoryView(snapshot: noCycles, available: true, state: emptyState, otherWindowOnly: true)
            try expect(history.previewText.contains("没有 7 天") && history.fittingSize.height == 19,
                       "empty history should show a single status line")
            emptyState.browser.update([selectedCycle])
            history.update(snapshot: fixtureSnapshot, now: now)
            try expect(history.fittingSize.height == 132 && history.previewPercentageLabels.count == 1,
                       "first observation failed to restore history chart height")
            let waiting = fixtureSnapshot.state.current!
            let waitingDetail = QuotaCycleHistoryView.detail(waiting, pending: nil, now: waiting.expectedResetAt.addingTimeInterval(1))
            try expect(waitingDetail.0.contains("等待重置确认"), "expired reset was shown as active")
            let redeemedFixture = fixtureSnapshot.state.closed.first { $0.end == .redeemed }!
            let redeemedText = QuotaCycleHistoryView.detail(redeemedFixture, pending: nil, now: now)
            let endLabel = QuotaCycleHistoryView.date(redeemedFixture.boundaryUpper!, format: "MM/dd")
            try expect(redeemedText.0.contains(endLabel) && redeemedText.0.contains("主动用卡") && redeemedText.0.contains("–"),
                       "historical cycle did not show start and ending boundary")
            let currentText = QuotaCycleHistoryView.detail(waiting, pending: nil, now: waiting.firstObservedAt)
            try expect(currentText.0.contains("至今") && currentText.0.contains(QuotaCycleHistoryView.date(waiting.expectedResetAt, format: "MM/dd")),
                       "current cycle did not show start and expected end")
            let fullDetail = QuotaCycleHistoryView.fullDescription(redeemedFixture, pending: nil, now: now)
            let preciseFormat = "yyyy/MM/dd HH:mm"
            try expect(fullDetail.contains(QuotaCycleHistoryView.date(redeemedFixture.boundaryLower!, format: preciseFormat)) &&
                       fullDetail.contains(QuotaCycleHistoryView.date(redeemedFixture.boundaryUpper!, format: preciseFormat)),
                       "cycle tooltip and accessibility omitted boundary interval")
            try expect(QuotaCycleChart.isCurrent(waiting, snapshot: fixtureSnapshot) &&
                       !QuotaCycleChart.isCurrent(redeemedFixture, snapshot: fixtureSnapshot),
                       "current marker was tied to selection instead of current cycle")
            var wideBoundary = redeemedFixture
            wideBoundary.boundaryUpper = wideBoundary.boundaryLower!.addingTimeInterval(2 * 86400)
            let wideText = QuotaCycleHistoryView.detail(wideBoundary, pending: nil, now: now)
            try expect(wideText.0.contains(QuotaCycleHistoryView.date(wideBoundary.boundaryLower!, format: "MM/dd")) &&
                       wideText.0.contains(QuotaCycleHistoryView.date(wideBoundary.boundaryUpper!, format: "MM/dd")) &&
                       wideText.0.contains("间"), "multi-day boundary falsely collapsed to a point")
            let planChange = fixtureSnapshot.state.closed.first { $0.end == .unconfirmed }!
            let planDetail = QuotaCycleHistoryView.detail(planChange, pending: nil)
            try expect(planDetail.0.contains("套餐/额度变更") && !planDetail.1.contains("到期未用"), "plan change mislabeled as waste")
            var historyFixture = QuotaData()
            historyFixture.sevenDay = QuotaWindow(usedPercent: 35, reset: now.addingTimeInterval(1000))
            try expect(QuotaHistoryAdapter.observation(historyFixture, requestStartedAt: now, observedAt: now) != nil,
                       "valid fresh 7d not accepted by history adapter")
            historyFixture.error = "failed"
            try expect(QuotaHistoryAdapter.observation(historyFixture, requestStartedAt: now, observedAt: now) == nil,
                       "failed response entered history")
            historyFixture.error = nil
            historyFixture.sevenDay = nil
            try expect(QuotaHistoryAdapter.observation(historyFixture, requestStartedAt: now, observedAt: now) == nil,
                       "missing 7d must not use prior cached window")
            historyFixture.sevenDay = QuotaWindow(usedPercent: 35, reset: nil)
            try expect(QuotaHistoryAdapter.observation(historyFixture, requestStartedAt: now, observedAt: now) == nil,
                       "missing reset entered history")
            let missing = Fetcher.parseUsage([:], now: now, email: nil)
            try expect(missing.fiveHour == nil && missing.fiveHourError != nil, "missing 5H was not rejected")
            try expect(missing.sevenDay == nil && missing.sevenDayError != nil, "missing 7D was not rejected")
            try expect(missing.error != nil, "empty quota response was reported successful")

            let partial = Fetcher.parseUsage([
                "rate_limit": [
                    "primary_window": ["used_percent": "NaN"],
                    "secondary_window": ["used_percent": 35]
                ]
            ], now: now, email: nil)
            try expect(partial.fiveHour == nil && partial.fiveHourError != nil, "invalid 5H became zero")
            try expect(partial.sevenDay?.usedPercent == 35 && partial.sevenDayError == nil,
                       "valid 7D was discarded with invalid 5H")

            let reverse = Fetcher.parseUsage([
                "usage": ["limits": [
                    ["window": "5h", "used": 0, "limit": 100],
                    ["window": "7d", "used": Double.nan, "limit": 100]
                ]],
                "rate_limit_reset_credits": ["available_count": true]
            ], now: now, email: nil)
            try expect(reverse.fiveHour?.usedPercent == 0, "valid zero-use value was rejected")
            try expect(reverse.sevenDay == nil && reverse.sevenDayError != nil, "invalid 7D was treated as zero")
            try expect(reverse.resetCredits == nil, "boolean reset-card count was accepted")
            let mixed = Fetcher.parseUsage(["usage": ["limits": [
                ["window": "5h", "used": 0, "limit": 100], NSNull(), "unknown",
                ["window": "7d", "used": 35, "limit": 100, "reset_after_seconds": 300]
            ] as [Any]]], now: now, email: nil)
            try expect(mixed.error == nil && mixed.fiveHour?.usedPercent == 0 && mixed.sevenDay?.usedPercent == 35
                       && QuotaHistoryAdapter.observation(mixed, requestStartedAt: now, observedAt: now)?.usedPercent == 35,
                       "one malformed entry dropped valid quota windows or the 7d observation")
            let mixedFormats = Fetcher.parseUsage([
                "rate_limit": ["secondary_window": ["used_percent": 4, "limit_window_seconds": 604800]],
                "limits": [NSNull(), ["window": "7d", "used": 70, "limit": 100]] as [Any]
            ], now: now, email: nil)
            try expect(mixedFormats.sevenDay?.usedPercent == 70 && mixedFormats.fiveHour == nil,
                       "a malformed sibling prevented the current window from overriding its legacy value")
            try expect(Fetcher.parseUsage(["limits": [NSNull(), false] as [Any]], now: now, email: nil).error != nil,
                       "a list without valid quota windows was accepted")
            for badCount: Any in [Double(Int.max), 1e100, 1.5, true] {
                let parsed = Fetcher.parseUsage(["rate_limit_reset_credits": ["available_count": badCount]],
                                                now: now, email: nil)
                try expect(parsed.resetCredits == nil, "invalid available_count was converted unsafely")
            }
            let legacy = Fetcher.parseUsage(["rate_limit": [
                "primary_window": ["used_percent": 15, "limit_window_seconds": 18_000],
                "secondary_window": ["used_percent": 64, "limit_window_seconds": 604_800]
            ]], now: now, email: nil)
            try expect(legacy.fiveHour?.usedPercent == 15 && legacy.sevenDay?.usedPercent == 64,
                       "valid legacy windows did not parse")

            let badgeCases: [(String?, String, UInt32)] = [
                ("free", "Free", 0x949BA6), ("go", "Go", 0x16A6A1), ("plus", "Plus", 0x2887E8),
                ("pro_100", "Pro 100", 0x8B5CF6), ("pro 200", "Pro 200", 0xE2A23A),
                ("pro-500", "Pro 500", 0xE46B45), ("pro_5x", "Pro", 0x8B5CF6),
                ("pro_20x", "Pro", 0x8B5CF6), ("prolite", "Pro", 0x8B5CF6),
                ("business_standard", "Business Standard", 0x3976B9),
                ("business_premium", "Business Premium", 0x256F78),
                ("enterprise", "Enterprise", 0x38465F), ("edu", "Edu", 0x578E68),
                ("unrecognized", "Unknown", 0x9CA3AF), (nil, "Unknown", 0x9CA3AF)
            ]
            for (raw, title, rgb) in badgeCases {
                let badge = SubscriptionBadge.resolve(raw)
                try expect(badge.title == title && badge.rgb == rgb, "incorrect subscription badge for \(raw ?? "nil")")
            }
            try expect(SubscriptionBadge.resolve("pro", apiKey: true).title == "API Key", "API key confused with subscription")
            let authFixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: authFixture) }
            for (json, expected) in [("{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"test\"}", true),
                                     ("{\"OPENAI_API_KEY\":\"test\"}", true),
                                     ("{\"auth_mode\":\"chatgpt\",\"OPENAI_API_KEY\":\"test\"}", false),
                                     ("{\"OPENAI_API_KEY\":null}", false)] {
                try Data(json.utf8).write(to: authFixture)
                try expect(CodexAuth.usesAPIKey(at: authFixture.path) == expected, "API key authentication detection failed")
            }
            for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
                let badge = PlanBadgeLabel(wrappingLabelWithString: " Pro ")
                badge.wantsLayer = true; badge.planColor = SubscriptionBadge.resolve("pro").color
                badge.appearance = NSAppearance(named: appearanceName); badge.updateLayer()
                try expect(badge.layer?.backgroundColor != nil && badge.textColor != nil, "subscription badge colors missing")
            }

            // Synthetic compatibility fixtures; these are not captured Pro responses.
            for plan in ["pro", "prolite"] {
                let one = Fetcher.parseUsage(["plan_type": plan, "rate_limit": [
                    "primary_window": NSNull(),
                    "secondary_window": ["used_percent": 45, "limit_window_seconds": 604800]
                ]], now: now, email: nil)
                try expect(one.fiveHourNotApplicable && one.fiveHourError == nil && one.sevenDay != nil,
                           "recognized single-window plan not handled")
                let invalid = Fetcher.parseUsage(["plan_type": plan, "rate_limit": [
                    "primary_window": ["used_percent": "bad", "limit_window_seconds": 18000],
                    "secondary_window": ["used_percent": 45, "limit_window_seconds": 604800]
                ]], now: now, email: nil)
                try expect(!invalid.fiveHourNotApplicable && invalid.fiveHourError != nil,
                           "invalid 5H hidden by plan")
                let valid = Fetcher.parseUsage(["plan_type": plan, "rate_limit": [
                    "primary_window": ["used_percent": 10, "limit_window_seconds": 18000],
                    "secondary_window": ["used_percent": 45, "limit_window_seconds": 604800]
                ]], now: now, email: nil)
                try expect(!valid.fiveHourNotApplicable && valid.fiveHour != nil,
                           "valid 5H hidden by plan")
            }
            let unknownPlan = Fetcher.parseUsage(["plan_type": "unknown", "rate_limit": [
                "secondary_window": ["used_percent": 45, "limit_window_seconds": 604800]
            ]], now: now, email: nil)
            try expect(!unknownPlan.fiveHourNotApplicable && unknownPlan.fiveHourError == "暂未提供",
                       "unknown capability interpreted as not applicable")

            let previousWindow = QuotaWindow(usedPercent: 20, reset: nil)
            var notApplicable = QuotaData(); notApplicable.fiveHourNotApplicable = true
            let single = QuotaMerge.fiveHour(notApplicable, old: previousWindow, oldLastOK: now, wasNotApplicable: false, now: now)
            try expect(single.0 == nil && single.1 == nil && single.2, "single-window transition retained 5H data")
            var failure = QuotaData(); failure.error = "network"; failure.fiveHourError = "network"
            let retained = QuotaMerge.fiveHour(failure, old: single.0, oldLastOK: single.1, wasNotApplicable: single.2, now: now)
            try expect(retained.2 && retained.0 == nil, "request failure changed capability")
            var restored = QuotaData(); restored.fiveHour = previousWindow
            let dual = QuotaMerge.fiveHour(restored, old: retained.0, oldLastOK: retained.1, wasNotApplicable: retained.2, now: now)
            try expect(!dual.2 && dual.0 != nil && dual.1 == now, "5H did not recover after plan switch")

            let localFixture = TokenScanner.Stats(input: 100, output: 20, total: 120, files: 1,
                models: ["gpt-x": ModelTokenUsage(input: 100, output: 20, total: 120)])
            let extFixture = ExternalTokenScanner.Stats(input: 30, output: 10,
                models: ["gpt-x": ModelTokenUsage(input: 30, output: 10, total: 40)])
            let totalFixture = LocalUsageMerge.combine(localFixture, extFixture)
            try expect(totalFixture?.total == 160 && totalFixture?.models["gpt-x"]?.total == 160,
                       "same-model aggregation failed to close")
            try expect(LocalUsageMerge.combine(nil, nil) == nil, "missing sources treated as zero")

            let badDuration = Fetcher.parseUsage(["plan_type": "pro", "rate_limit": [
                "primary_window": ["used_percent": 10, "limit_window_seconds": 12345],
                "secondary_window": ["used_percent": 45, "limit_window_seconds": 604800]
            ]], now: now, email: nil)
            try expect(badDuration.fiveHour == nil && !badDuration.fiveHourNotApplicable && badDuration.fiveHourError != nil,
                       "unknown window duration was accepted or hidden")

            let last = now.addingTimeInterval(-100)
            let retainedSeven = QuotaMerge.sevenDay(failure, old: previousWindow, oldLastOK: last, now: now)
            try expect(retainedSeven.0?.usedPercent == 20 && retainedSeven.1 == last,
                       "failed refresh changed the previous 7d value or timestamp")
            try expect(CodexFreshness.isStale(lastSuccess: last, hasData: true, now: now, after: 50),
                       "retained old data was not stale")
            try expect(CodexFreshness.isStale(lastSuccess: now + 1, hasData: true, now: now, after: 100)
                       && !CodexFreshness.isStale(lastSuccess: last, hasData: true, now: now, after: 100)
                       && !CodexFreshness.isStale(lastSuccess: nil, hasData: false, now: now, after: 100),
                       "clock rollback, inclusive freshness limit or missing data handled incorrectly")
            try expect(Fmt.remaining(.nan) == nil && Fmt.remaining(.infinity) == nil
                       && Fmt.remaining(.greatestFiniteMagnitude) == 0 && Fmt.remaining(-.greatestFiniteMagnitude) == 100,
                       "nonfinite or out-of-range quota caused an unsafe integer conversion")

            var schedule = RefreshSchedule()
            try expect(schedule.request(manual: false, now: now) == .full, "initial refresh must read slow sources")
            try expect(schedule.request(manual: true, now: now) == nil, "active refresh overlapped")
            try expect(schedule.finish() == .full && schedule.finish() == nil, "manual follow-up failed to coalesce")
            try expect(schedule.request(manual: false, now: now.addingTimeInterval(299)) == .quota, "fast quota skipped")
            try expect(schedule.request(manual: false, now: now.addingTimeInterval(300)) == nil
                       && schedule.finish() == .full, "deadline lost during in-flight quota")
            _ = schedule.finish()

            var slowNetwork = RefreshSchedule()
            var completesAt: Int?
            var fullStarts: [Int] = []
            for second in 0...1811 {
                if completesAt == second {
                    let next = slowNetwork.finish()
                    completesAt = next == nil ? nil : second + 11
                    if next == .full { fullStarts.append(second) }
                }
                if second <= 1800 && second.isMultiple(of: 10),
                   let work = slowNetwork.request(manual: false, now: now.addingTimeInterval(Double(second))) {
                    completesAt = second + 11
                    if work == .full { fullStarts.append(second) }
                }
            }
            try expect(fullStarts.count == 7 && fullStarts.enumerated().allSatisfy { index, actual in
                (index * 300 ... index * 300 + 11).contains(actual)
            }, "five-minute refresh starved on a slow network: \(fullStarts)")
            var wake = RefreshSchedule()
            _ = wake.request(manual: false, now: now)
            _ = wake.finish()
            let later = now.addingTimeInterval(8 * 3600)
            try expect(wake.request(manual: false, now: later) == .full && wake.finish() == nil
                       && wake.request(manual: false, now: later) == .quota, "sleep triggered catch-up bursts")

            var overnightUsage = UsageData()
            overnightUsage.localStatus = .available
            overnightUsage.tokensToday = TokenScanner.Stats(input: 90, output: 10, total: 100)
            overnightUsage.extToday = ExternalTokenScanner.Stats(input: 40, output: 10)
            overnightUsage.localSampleDay = "2026-11-20"
            overnightUsage.externalSampleDay = overnightUsage.localSampleDay
            overnightUsage.sourceStatus = ["Proma": .available, "Hermes": .absent]
            try expect(overnightUsage.today(on: "2026-11-20").total == 150, "same-day aggregate missing")
            try expect(overnightUsage.today(on: "2026-11-21").total == nil, "yesterday leaked into today")
            overnightUsage.externalSampleDay = "2026-11-21"
            try expect(overnightUsage.today(on: "2026-11-21").total == nil, "partial new day presented as complete")
            overnightUsage.localStatus = .absent
            try expect(overnightUsage.today(on: "2026-11-21").total == 50, "absent local source blocked valid external usage")
            overnightUsage.sourceStatus["Proma"] = .failed
            try expect(overnightUsage.today(on: "2026-11-21").total == 50, "failed source cleared a same-day trusted external value")
            overnightUsage.sourceStatus[NowledgeUsageReader.name] = .failed
            try expect(overnightUsage.today(on: "2026-11-21").total == nil, "failed Mem read without cache appeared complete")
            overnightUsage.nowledgeSampleDay = "2026-11-21"
            try expect(overnightUsage.today(on: "2026-11-21").total == 50, "same-day cached Mem read should be retained")
            overnightUsage.sourceStatus[CindyUsageReader.name] = .failed
            overnightUsage.cindySampleDay = "2026-11-20"
            try expect(overnightUsage.today(on: "2026-11-21").total == nil, "failed Cindy read used a previous-day sample")
            overnightUsage.cindySampleDay = "2026-11-21"
            try expect(overnightUsage.today(on: "2026-11-21").total == 50, "same-day cached Cindy read should be retained")
            overnightUsage.externalSampleDay = "2026-11-20"
            try expect(overnightUsage.today(on: "2026-11-21").total == nil, "stale external value leaked into today after failure")

            let cardPayload: [String: Any] = ["credits": [
                ["id": "fixture-card", "reset_type": "codex_rate_limits", "status": "available", "expires_at": now.addingTimeInterval(3_600).timeIntervalSince1970,
                 "title": "Full reset (Weekly + 5 hr)"],
                ["status": "available", "expires_at": now.addingTimeInterval(-1).timeIntervalSince1970,
                 "title": "expired by time"],
                ["status": "used", "expires_at": now.addingTimeInterval(86_400).timeIntervalSince1970,
                 "title": "already used"]
            ]]
            let cardsResult = Fetcher.parseResetCards(cardPayload, now: now)
            guard let cards = cardsResult.cards else {
                throw Failure(description: "valid card list failed: \(cardsResult.error ?? "unknown")")
            }
            try expect(cards.count == 1 && cards[0].name == "全额重置卡", "expired/used reset cards counted as available")
            try expect(cards[0].usable && cards[0].id == "fixture-card", "eligible card lost its ID")
            let fixtureAuth = CodexAuth.Snapshot(tokens: CodexAuth.Tokens(accessToken: "fixture-token", refreshToken: nil, idToken: nil, email: nil, accountID: "fixture-account"))
            guard let request = Fetcher.resetUseRequest(auth: fixtureAuth, cardID: "fixture-card", key: "fixture-key"),
                  let body = request.httpBody,
                  let payload = try JSONSerialization.jsonObject(with: body) as? [String: String] else {
                throw Failure(description: "reset request construction failed")
            }
            try expect(request.httpMethod == "POST" && request.url?.absoluteString.hasSuffix("/wham/rate-limit-reset-credits/consume") == true
                       && payload["credit_id"] == "fixture-card" && payload["redeem_request_id"] == "fixture-key"
                       && request.value(forHTTPHeaderField: "ChatGPT-Account-ID") == "fixture-account", "reset request contract changed")
            func resetResponse(_ code: String) -> Data { Data("{\"code\":\"\(code)\"}".utf8) }
            try expect(Fetcher.parseResetUseResponse(status: 200, data: resetResponse("reset")) == .success
                       && Fetcher.parseResetUseResponse(status: 200, data: resetResponse("already_redeemed")) == .alreadyRedeemed
                       && Fetcher.parseResetUseResponse(status: 200, data: resetResponse("nothing_to_reset")) == .nothingToReset
                       && Fetcher.parseResetUseResponse(status: 200, data: resetResponse("no_credit")) == .noCredit
                       && Fetcher.parseResetUseResponse(status: 500, data: resetResponse("reset")) == .unknown
                       && Fetcher.parseResetUseResponse(status: 200, data: resetResponse("future")) == .unknown
                       && Fetcher.parseResetUseResponse(status: nil, data: nil) == .unknown, "reset response safety classification changed")
            let unknownCard = Fetcher.parseResetCards(["credits": [["id": "future", "status": "available", "reset_type": "other", "expires_at": now.addingTimeInterval(3600).timeIntervalSince1970]]], now: now)
            try expect(unknownCard.cards?.first?.usable == false, "unknown card type became usable")
            try expect(CodexFreshness.availableCards(cards + [
                ResetCard(expires: now.addingTimeInterval(-1), name: "stale cache")
            ], now: now).count == 1, "expired cached card counted as usable")
            let missingCards = Fetcher.parseResetCards(["error": "upstream"], now: now)
            try expect(missingCards.cards == nil && missingCards.error != nil,
                       "missing card container was accepted as an empty success")
            let wrongCards = Fetcher.parseResetCards(["credits": [:]], now: now)
            try expect(wrongCards.cards == nil && wrongCards.error != nil,
                       "wrong-type card container was accepted as an empty success")
            let malformedCard = Fetcher.parseResetCards(["credits": [["expires_at": true]]], now: now)
            try expect(malformedCard.cards == nil && malformedCard.error != nil,
                       "invalid card expiration was treated as an expired card")
            let emptyCards = Fetcher.parseResetCards(["credits": []], now: now)
            try expect(emptyCards.cards?.isEmpty == true && emptyCards.error == nil,
                       "valid empty card list was rejected")

            let priorCardsOK = now.addingTimeInterval(-1_000)
            let cardsR = CodexFreshness.apply(fresh: missingCards.cards, failure: missingCards.error,
                old: cards, oldLastOK: priorCardsOK, oldError: nil, now: now)
            try expect(cardsR.value?.count == 1 && cardsR.lastOK == priorCardsOK && cardsR.error != nil,
                       "failed card response cleared old cards or advanced last-success")

            // Tibo 重置动态（AIHOT codex-resets）：解析严格性、展示行、三态合并
            let tiboPayload: [String: Any] = [
                "checkedAt": "2026-09-29T11:25:32.988+08:00",
                "events": [
                    ["id": "t1", "type": "direct_reset", "status": "announced",
                     "title": "Tibo 预告将重置额度",
                     "createdAt": "2026-09-27T05:41:35.000+08:00",
                     "estimate": ["label": "北京时间 9月29日 03:00–9月30日 03:00",
                                  "from": "2026-09-29T03:00:00.000+08:00",
                                  "through": "2026-09-30T03:00:00.000+08:00"],
                     "posts": [["url": "https://x.com/thsottiaux/status/2103963215885701493"]],
                     "url": "https://aihot.news/codex-reset"],
                    ["id": "t2", "type": "reset_credit", "status": "confirmed",
                     "title": "重置卡已发放",
                     "createdAt": "2026-09-26T08:07:13.000+08:00",
                     "updatedAt": "2026-10-29T00:59:04.000+08:00",
                     "posts": [], "url": "https://aihot.news/codex-reset"],
                    ["id": "t3", "status": "announced"],   // 缺 title：单条脏数据，跳过
                    ["id": "t4", "type": "direct_reset", "status": "announced",
                     "title": "预告但未给窗口", "createdAt": "2026-09-20T00:00:00.000+08:00",
                     "posts": [], "url": "https://aihot.news/codex-reset"],
                    // 窗口比 t1 早但 createdAt 比 t1 晚：钉死「按窗口排而非按记录时间排」
                    ["id": "t5", "type": "direct_reset", "status": "announced",
                     "title": "更早窗口的预告", "createdAt": "2026-09-28T00:00:00.000+08:00",
                     "estimate": ["label": "北京时间 9月28日 03:00–9月29日 23:00",
                                  "from": "2026-09-28T03:00:00.000+08:00",
                                  "through": "2026-09-29T23:00:00.000+08:00"],
                     "posts": [], "url": "https://aihot.news/codex-reset"],
                    // 未提供窗口的旧预告按创建时间回到历史。
                    ["id": "t6", "type": "direct_reset", "status": "announced",
                     "title": "更早的无窗口预告", "createdAt": "2026-09-19T00:00:00.000+08:00",
                     "posts": [], "url": "https://aihot.news/codex-reset"],
                    // presentation=likely_completed：窗口已过大概率已生效（AIHOT 页面按
                    // 「已生效」渲染），窗口再晚也不占预告行
                    ["id": "t7", "type": "direct_reset", "status": "announced",
                     "title": "已过窗口的旧预告", "createdAt": "2026-09-30T06:00:00.000+08:00",
                     "presentation": ["status": "likely_completed"],
                     "estimate": ["label": "北京时间 9月30日 03:00–10月1日 03:00",
                                  "from": "2026-09-30T03:00:00.000+08:00",
                                  "through": "2026-10-01T03:00:00.000+08:00"],
                     "posts": [], "url": "https://aihot.news/codex-reset"],
                    // 额度重置确认更新，展开历史时应排在发放重置卡之前。
                    ["id": "t8", "type": "direct_reset", "status": "confirmed",
                     "title": "Codex 额度重置已完成",
                     "createdAt": "2026-09-29T09:00:00.000+08:00",
                     "confirmedAt": "2026-09-29T10:00:00.000+08:00",
                     "posts": [], "url": "https://aihot.news/codex-reset"]
                ]
            ]
            let tiboParsed = Fetcher.parseTiboResets(tiboPayload)
            guard let tiboEvents = tiboParsed.events else {
                throw Failure(description: "valid tibo payload failed: \(tiboParsed.error ?? "unknown")")
            }
            try expect(tiboEvents.count == 7, "malformed tibo event was not skipped")
            try expect(tiboEvents[0].estimateLabel?.contains("9月29日") == true
                       && tiboEvents[0].estimateFrom != nil
                       && tiboEvents[0].estimateThrough != nil,
                       "tibo estimate window did not parse")
            try expect(tiboEvents[0].link.hasPrefix("https://x.com/"),
                       "tibo post link did not win over page url")
            try expect(tiboEvents[1].occurredAt == Fmt.isoFrac.date(from: "2026-09-26T08:07:13.000+08:00"),
                       "tibo occurredAt must fall back to createdAt, never the batch-refreshed updatedAt")
            try expect(tiboEvents[1].link == "https://aihot.news/codex-reset",
                       "tibo page url fallback was lost")
            try expect(tiboEvents[5].presentationStatus == "likely_completed",
                       "tibo presentation.status was dropped")
            try expect(tiboParsed.checkedAt != nil, "tibo checkedAt watermark was dropped")
            let noTibo = Fetcher.parseTiboResets(["error": "upstream"])
            try expect(noTibo.events == nil && noTibo.error != nil,
                       "missing tibo events container was accepted")
            let badTibo = Fetcher.parseTiboResets(["events": [:]])
            try expect(badTibo.events == nil && badTibo.error != nil,
                       "wrong-type tibo events container was accepted")
            let emptyTibo = Fetcher.parseTiboResets(["events": []])
            try expect(emptyTibo.events?.isEmpty == true && emptyTibo.error == nil,
                       "valid empty tibo event list was rejected")

            // 同时进行的两个窗口只摘要较晚开始的一条。已过期预告与确认记录混排。
            guard let duringWindow = Fmt.isoFrac.date(from: "2026-09-29T12:00:00.000+08:00"),
                  let afterWindow = Fmt.isoFrac.date(from: "2026-10-01T12:00:00.000+08:00") else {
                throw Failure(description: "tibo display fixture dates failed to parse")
            }
            let rowsDuring = TiboDisplay.rows(tiboEvents, now: duringWindow)
            try expect(rowsDuring.count == 5 && rowsDuring[0].kind == .forecast
                       && rowsDuring[0].text == "预估 北京时间 9月29日 03:00–9月30日 03:00",
                       "latest-window announced tibo row did not render estimate-only text")
            try expect(!rowsDuring[0].text.contains("Tibo 预告将重置额度"),
                       "announced tibo row still carried the event title")
            try expect(!rowsDuring[0].text.contains("待确认"),
                       "pending marker shown while estimate window still open")
            try expect(rowsDuring[1].confirmed && rowsDuring[1].text.contains("额度重置已完成")
                       && rowsDuring[2].confirmed && rowsDuring[2].text.contains("重置卡已发放")
                       && rowsDuring.prefix(3).map(\.link) == [tiboEvents[0].link, tiboEvents[6].link, tiboEvents[1].link],
                       "confirmed tibo history must keep both events and links, latest first")
            try expect(rowsDuring.compactMap { $0.event?.id } == ["t1", "t8", "t2", "t4", "t6"]
                       && rowsDuring.suffix(2).allSatisfy { $0.kind == .pending && !$0.confirmed },
                       "expired undated windows, overlapping forecasts or future likely completion misclassified")
            let shuffledAnnounced = [tiboEvents[3], tiboEvents[0]]
            try expect(TiboDisplay.rows(shuffledAnnounced, now: duringWindow)[0].text
                           == "预估 北京时间 9月29日 03:00–9月30日 03:00",
                       "announced pick not by latest estimate window")
            let noWindow = tiboEvents[2]
            guard let created = noWindow.occurredAt else { throw Failure(description: "missing announcement time") }
            try expect(TiboDisplay.rows([noWindow], now: created + 86_399).first?.text == "预告但未给窗口"
                       && TiboDisplay.rows([noWindow], now: created + 86_400).first?.kind == .pending,
                       "announced tibo row without estimate did not fall back to title")
            let rowsAfter = TiboDisplay.rows(tiboEvents, now: afterWindow)
            try expect(rowsAfter.compactMap { $0.event?.id } == ["t7", "t8", "t1", "t5", "t2", "t4", "t6"]
                       && rowsAfter.filter { $0.kind == .pending }.count == 5
                       && rowsAfter.allSatisfy { $0.confirmed || ($0.kind == .pending && $0.text.contains("待确认")) },
                       "expired forecasts must join history by window start without acquiring confirmation")
            try expect(TiboDisplay.rows([], now: duringWindow).first?.text == "暂无重置动态",
                       "empty tibo events did not render the placeholder")
            // 窗口仍在未来的推算完成记录不作为预告置顶，也不能当作已确认。
            let filteredOut = [TiboEvent(id: "t-only-expired", type: "direct_reset", status: "announced",
                title: "重置卡已发放", estimateLabel: "北京时间 11月13日 07:00–10:00",
                estimateFrom: Fmt.isoFrac.date(from: "2026-11-13T07:00:00.000+08:00"),
                estimateThrough: Fmt.isoFrac.date(from: "2026-11-13T10:00:00.000+08:00"),
                presentationStatus: "likely_completed", occurredAt: nil, link: "https://aihot.news/codex-reset")]
            let rowsFilteredOut = TiboDisplay.rows(filteredOut, now: afterWindow)
            try expect(rowsFilteredOut.count == 1 && rowsFilteredOut[0].text == "暂无等待生效的重置"
                       && rowsFilteredOut[0].link.isEmpty && !rowsFilteredOut[0].confirmed,
                       "all-filtered tibo events left the card blank instead of a placeholder row")

            // 三态合并：fresh 推进成功时间；unchanged(304) 保留旧值但推进成功时间；failure 保留旧值旧时间
            let tiboOldOK = now.addingTimeInterval(-1_000)
            let tiboFreshR = TiboFreshness.apply(outcome: .fresh(tiboEvents, checkedAt: tiboParsed.checkedAt),
                old: nil, oldCheckedAt: nil, oldLastOK: nil, oldError: nil, now: now)
            try expect(tiboFreshR.value?.count == 7 && tiboFreshR.lastOK == now && tiboFreshR.error == nil,
                       "fresh tibo outcome did not advance state")
            let tiboUnchangedR = TiboFreshness.apply(outcome: .unchanged,
                old: tiboEvents, oldCheckedAt: tiboParsed.checkedAt, oldLastOK: tiboOldOK, oldError: nil, now: now)
            try expect(tiboUnchangedR.value?.count == 7 && tiboUnchangedR.lastOK == now
                       && tiboUnchangedR.checkedAt == tiboParsed.checkedAt,
                       "304 tibo outcome cleared data or did not advance last-success")
            let tiboFailR = TiboFreshness.apply(outcome: .failure("HTTP 500"),
                old: tiboEvents, oldCheckedAt: nil, oldLastOK: tiboOldOK, oldError: nil, now: now)
            try expect(tiboFailR.value?.count == 7 && tiboFailR.lastOK == tiboOldOK && tiboFailR.error == "HTTP 500",
                       "failed tibo outcome cleared old events or advanced last-success")

            // 外部用量（OpenAI 模型 · 非 Codex CLI）：甄别谓词（正负例均取自本机外部工具实测模型名）
            try expect(ExternalTokenScanner.isOpenAIModel("gpt-5.6-sol")
                       && ExternalTokenScanner.isOpenAIModel("GPT-6.1-SOL")
                       && ExternalTokenScanner.isOpenAIModel("gpt-5.5")
                       && ExternalTokenScanner.isOpenAIModel("codex-mini-latest")
                       && ExternalTokenScanner.isOpenAIModel("chatgpt-4o-latest")
                       && ExternalTokenScanner.isOpenAIModel("o3")
                       && ExternalTokenScanner.isOpenAIModel("o4-mini"),
                       "OpenAI-family model names were rejected")
            try expect(!ExternalTokenScanner.isOpenAIModel("glm-5.2")
                       && !ExternalTokenScanner.isOpenAIModel("k3-256k")
                       && !ExternalTokenScanner.isOpenAIModel("kimi-k3")
                       && !ExternalTokenScanner.isOpenAIModel("claude-sonnet-5")
                       && !ExternalTokenScanner.isOpenAIModel("minimax-m3")
                       && !ExternalTokenScanner.isOpenAIModel("deepseek-v4-flash")
                       && !ExternalTokenScanner.isOpenAIModel("qwen3.8-max")
                       && !ExternalTokenScanner.isOpenAIModel("ark-code-latest")
                       && !ExternalTokenScanner.isOpenAIModel("mimo-v2.5-pro")
                       && !ExternalTokenScanner.isOpenAIModel("opus")
                       && !ExternalTokenScanner.isOpenAIModel("auto")
                       && !ExternalTokenScanner.isOpenAIModel("")
                       && !ExternalTokenScanner.isOpenAIModel(nil),
                       "non-OpenAI or missing model names were accepted")

            // 行解析：_createdAt(ms)/timestamp(ISO8601) 双格式、cache 计入 input
            //（对齐中转/monitor 总量口径）、非 OpenAI 模型剔除、modelUsage 汇总行跳过、
            // 缺时间/坏 usage 跳过。基准取「本地正午」，任何时区下 ±数小时偏移都不跨日。
            guard let extBase = ExternalTokenScanner.dayFmt.date(from: "2026-10-09")?
                .addingTimeInterval(12 * 3600) else {
                throw Failure(description: "external scan fixture base date failed to parse")
            }
            let extMS = extBase.timeIntervalSince1970 * 1000
            let localISO: String = {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ"
                return f.string(from: extBase)
            }()
            var fs = ExternalTokenScanner.FileState()
            ExternalTokenScanner.parseLines([
                "{\"type\":\"assistant\",\"_createdAt\":\(extMS),\"message\":{\"model\":\"gpt-5.6-sol\",\"usage\":{\"input_tokens\":100,\"cache_read_input_tokens\":50,\"cache_creation_input_tokens\":20,\"output_tokens\":30}}}",
                "{\"type\":\"assistant\",\"_createdAt\":\(extMS),\"message\":{\"model\":\"glm-5.2\",\"usage\":{\"input_tokens\":999,\"output_tokens\":999}}}",
                "{\"type\":\"result\",\"_createdAt\":\(extMS),\"modelUsage\":{\"gpt-5.6-sol\":{}},\"usage\":{\"input\":700,\"output\":70}}",
                "{\"type\":\"result\",\"_createdAt\":\(extMS),\"model\":\"gpt-5.6-sol\",\"usage\":{\"input\":700,\"output\":70}}",
                "{\"type\":\"assistant\",\"_createdAt\":\(extMS),\"model\":\"gpt-5.6-sol\",\"usage\":{\"input_tokens\":1e308,\"output_tokens\":1e308}}",
                "{\"type\":\"assistant\",\"_createdAt\":\(extMS),\"model\":\"gpt-5.6-sol\",\"usage\":{\"input_tokens\":0.5,\"output_tokens\":-1}}",
                "{\"type\":\"assistant\",\"timestamp\":\"\(localISO)\",\"message\":{\"model\":\"gpt-6.1-sol\",\"usage\":{\"input_tokens\":200,\"output_tokens\":40}}}",
                "{\"type\":\"assistant\",\"message\":{\"model\":\"gpt-5.6-sol\",\"usage\":{\"input_tokens\":500,\"output_tokens\":50}}}",
                "{\"type\":\"assistant\",\"_createdAt\":\(extMS),\"message\":{\"model\":\"gpt-5.6-sol\",\"usage\":\"bad\"}}"
            ].joined(separator: "\n"), cutoffKey: "2000-01-01", into: &fs)
            let extDayKey = ExternalTokenScanner.dayFmt.string(from: extBase)
            // 100+50(cache_read)+20(cache_creation)+200，cache 计入 input
            try expect(fs.days.count == 1 && fs.days[extDayKey] == [370, 70],
                       "external parse did not aggregate OpenAI usage only (got \(fs.days))")
            try expect(fs.daysByModel[extDayKey]?["gpt-5.6-sol"] == [170, 30]
                       && fs.daysByModel[extDayKey]?["gpt-6.1-sol"] == [200, 40]
                       && fs.daysByModel[extDayKey]?.count == 2,
                       "external per-model aggregation wrong (got \(fs.daysByModel))")

            // 本地会话统计端到端（临时 sessions 根 + 临时状态文件，不碰真实 ~/.codex）：
            // 窗口分桶 + codex 压缩归档 .jsonl.zst 必须计入 30 天窗口（2026-10 实况：
            // 7 天外的会话全是 .zst，漏掉它们 30 天=7 天）；环境无 zstd 时降级为明文
            // 文件仅覆盖窗口逻辑，并打印提示
            let sesRoot = root.path + "/codex-sessions"
            let sesState = root.path + "/ses-scan-state.json"
            func sesStamp(_ d: Date) -> String {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
                return f.string(from: d)
            }
            func sesDayDir(_ d: Date) -> String {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = "yyyy/MM/dd"
                return f.string(from: d)
            }
            func sesUsage(_ input: Int) -> String {
                "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":"
                    + "{\"total_token_usage\":{\"input_tokens\":\(input),\"output_tokens\":1,"
                    + "\"total_tokens\":\(input + 1)}}}}\n"
            }
            // .zst 夹具：① 内嵌真实 zstd CLI 生成的 .zst 帧（base64，与 Codex 归档
            // 同源 zstandard 格式）——始终可用，直接进扫描根覆盖 .zst 统计路径；
            // ② 系统 zstd 命令现压一个夹具（覆盖另一压缩参数组合）——命令缺失则跳过，
            // 解码侧不依赖它
            let sesOld = now.addingTimeInterval(-10 * 86400)   // 30 天内、7 天外
            let sesNew = now.addingTimeInterval(-2 * 86400)    // 7 天内
            for d in [sesOld, sesNew] {
                try FileManager.default.createDirectory(
                    atPath: sesRoot + "/" + sesDayDir(d), withIntermediateDirectories: true)
            }
            try sesUsage(499).write(toFile: sesRoot + "/" + sesDayDir(sesNew)
                + "/rollout-\(sesStamp(sesNew))-aaaa.jsonl", atomically: true, encoding: .utf8)
            // 内嵌真实帧：内容为 input 2999 / output 1 / total 3000 的 token_count 行
            let embeddedFrame = Data(base64Encoded:
                "KLUv/SSPHQMA0sUTGJApbS0Z12AkEl97m2Cpu98CaigcG8vtJ4CUUiqlDOxbAW59GWME9uVGaTyxY3Hb5zhWNaTxOmcr4SQelO2F0wM59HqxiMOJCbwdEcJPAgYAXnEY8ATnUD9HA+oGQ6Hyj2drig==")!
            try embeddedFrame.write(to: URL(fileURLWithPath: sesRoot + "/" + sesDayDir(sesOld)
                + "/rollout-\(sesStamp(sesOld))-cccc.jsonl.zst"))
            // 系统 zstd 命令夹具（编码侧可选，解码侧不依赖）
            func zstdCompress(src: String, dst: String) -> Bool {
                let bin = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd",
                           "/opt/local/bin/zstd", "/usr/bin/zstd"]
                    .first { FileManager.default.isExecutableFile(atPath: $0) }
                guard let bin = bin else { return false }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: bin)
                p.arguments = ["-q", "-f", "-o", dst, "--", src]
                p.standardError = FileHandle.nullDevice
                do { try p.run(); p.waitUntilExit() } catch { return false }
                return p.terminationStatus == 0
            }
            let oldPlain = root.path + "/old-session.jsonl"
            try sesUsage(2999).write(toFile: oldPlain, atomically: true, encoding: .utf8)
            let zstOK = zstdCompress(src: oldPlain,
                                     dst: sesRoot + "/" + sesDayDir(sesOld)
                                         + "/rollout-\(sesStamp(sesOld))-bbbb.jsonl.zst")
            if !zstOK {
                print("CodexUsage --self-test: note: no system zstd CLI, second .zst fixture skipped "
                      + "(embedded real frame still covers the decode path)")
            }
            let t1 = TokenScanner.scan(root: sesRoot, statePath: sesState, now: now)
            try expect(t1.seven.total == 500 && t1.seven.files == 1,
                       "tokens 7d window wrong (got \(t1.seven.total)/\(t1.seven.files))")
            // 30 天窗口 = 明文 500 + 内嵌真实帧 3000 + （系统 zstd 夹具 3000）
            let expect30 = zstOK ? 6500.0 : 3500.0
            let expectFiles = zstOK ? 3 : 2
            try expect(t1.thirty.total == expect30 && t1.thirty.files == expectFiles,
                       "tokens 30d window wrong — .zst archived sessions missed "
                       + "(got \(t1.thirty.total)/\(t1.thirty.files))")
            let t2 = TokenScanner.scan(root: sesRoot, statePath: sesState, now: now)
            try expect(t2.thirty.total == expect30 && t2.thirty.files == expectFiles,
                       "tokens incremental rescan double-counted or dropped entries")
            try ConcurrencyRegression.scans(root: sesRoot, state: sesState, now: now, total: expect30, files: expectFiles)
            try expect(t2.seven.models["未知模型"]?.total == 500
                       && t2.thirty.models["未知模型"]?.total == expect30,
                       "legacy records without model metadata were not grouped as unknown")

            // A session can switch models between turns. Deltas follow the active turn_context,
            // including when a later incremental append switches back to an earlier model.
            let modelRoot = root.path + "/model-session"
            try FileManager.default.createDirectory(atPath: modelRoot, withIntermediateDirectories: true)
            let modelFile = modelRoot + "/rollout-\(sesStamp(now))-models.jsonl"
            let modelState = root.path + "/model-state.json"
            let modelStamp = Fmt.isoFrac.string(from: now)
            func modelContext(_ model: String) -> String {
                "{\"timestamp\":\"\(modelStamp)\",\"type\":\"turn_context\",\"payload\":{\"model\":\"\(model)\"}}\n"
            }
            func modelUsage(_ input: Int) -> String {
                "{\"timestamp\":\"\(modelStamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":\(input),\"output_tokens\":1,\"total_tokens\":\(input + 1)}}}}\n"
            }
            let initialModels = modelContext("gpt-5.5-codex") + modelUsage(99)
                + modelContext("gpt-5.5") + modelUsage(249)
            try initialModels.write(toFile: modelFile, atomically: true, encoding: .utf8)
            let models1 = TokenScanner.scan(root: modelRoot, statePath: modelState, now: now)
            try expect(models1.today.total == 250
                       && models1.today.models["gpt-5.5-codex"]?.total == 100
                       && models1.today.models["gpt-5.5"]?.total == 150,
                       "initial per-model turn attribution wrong (got \(models1.today.models))")
            let modelHandle = FileHandle(forWritingAtPath: modelFile)!
            modelHandle.seekToEndOfFile()
            modelHandle.write(Data((modelContext("gpt-5.5-codex") + modelUsage(399)).utf8))
            try modelHandle.close()
            let models2 = TokenScanner.scan(root: modelRoot, statePath: modelState, now: now)
            try expect(models2.today.total == 400
                       && models2.today.models["gpt-5.5-codex"]?.total == 250
                       && models2.today.models["gpt-5.5"]?.total == 150
                       && models2.today.models.values.reduce(0) { $0 + $1.total } == models2.today.total,
                       "incremental model switch attribution wrong (got \(models2.today.models))")

            // One session crosses midnight: cumulative 100 yesterday, then 140 today.
            let crossRoot = root.path + "/cross-session"
            try FileManager.default.createDirectory(atPath: crossRoot, withIntermediateDirectories: true)
            let crossFile = crossRoot + "/rollout-2000-01-01T00-00-00-cross.jsonl"
            let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
            func event(_ value: Int, _ date: Date) -> String {
                let stamp = Fmt.isoFrac.string(from: date)
                return "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":\(value),\"output_tokens\":0,\"total_tokens\":\(value)}}}}\n"
            }
            try event(100, yesterday).write(toFile: crossFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: crossFile)
            let crossState = root.path + "/cross-state.json"
            _ = TokenScanner.scan(root: crossRoot, statePath: crossState, now: now)
            let fh = FileHandle(forWritingAtPath: crossFile)!
            fh.seekToEndOfFile()
            fh.write(Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":100}}}}\n".utf8))
            fh.write(Data(event(140, now).utf8)); try fh.close()
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: crossFile)
            let cross = TokenScanner.scan(root: crossRoot, statePath: crossState, now: now)
            try expect(cross.today.total == 40 && cross.seven.total == 140 && cross.thirty.total == 140 && cross.seven.files == 1,
                       "cross-midnight cumulative delta misattributed")
            // Old cache schema is rebuilt from events, not reused as a creation-day total.
            let legacyState = root.path + "/legacy-scan-state.json"
            try "{\"files\":{}}".write(toFile: legacyState, atomically: true, encoding: .utf8)
            let migrated = TokenScanner.scan(root: crossRoot, statePath: legacyState, now: now)
            try expect(migrated.today.total == 40 && migrated.thirty.total == 140,
                       "legacy cache migration did not rebuild event buckets")
            // Both archive and original can exist while compression completes.
            let duplicate = crossFile + ".zst"
            try embeddedFrame.write(to: URL(fileURLWithPath: duplicate))
            let overlap = TokenScanner.scan(root: crossRoot, statePath: crossState, now: now)
            try expect(overlap.thirty.total == 140 && overlap.thirty.files == 1,
                       "compressed and plain overlap was counted twice")
            let invalidState = root.path + "/invalid-v2-state.json"
            let malformedCache: [String: Any] = ["version": 2, "files": [crossFile:
                ["size": 1, "mtime": 0, "offset": 0, "previous": [100], "days": ["2000-01-01": [1]]]]]
            try JSONSerialization.data(withJSONObject: malformedCache).write(to: URL(fileURLWithPath: invalidState))
            let repaired = TokenScanner.scan(root: crossRoot, statePath: invalidState, now: now)
            try expect(repaired.today.total == 40 && repaired.thirty.total == 140,
                       "malformed v2 cache did not rebuild safely")
            let crossAgain = TokenScanner.scan(root: crossRoot, statePath: crossState, now: now)
            try expect(crossAgain.today.total == 40 && crossAgain.thirty.total == 140,
                       "cross-midnight cache rescan changed totals")

            // 损坏 .zst：解不开的归档本轮跳过且不写状态条目，不阻塞其余会话统计
            let badRoot = root.path + "/codex-sessions-badzst"
            for d in [sesOld, sesNew] {
                try FileManager.default.createDirectory(
                    atPath: badRoot + "/" + sesDayDir(d), withIntermediateDirectories: true)
            }
            try Data([0x28, 0xB5, 0x2F, 0xFD, 0x01, 0x00, 0xAA, 0xBB]).write(
                to: URL(fileURLWithPath: badRoot + "/" + sesDayDir(sesOld)
                    + "/rollout-\(sesStamp(sesOld))-bad.jsonl.zst"))
            try sesUsage(777).write(toFile: badRoot + "/" + sesDayDir(sesNew)
                + "/rollout-\(sesStamp(sesNew))-good.jsonl", atomically: true, encoding: .utf8)
            let br = TokenScanner.scan(root: badRoot, statePath: root.path + "/bad-scan-state.json", now: now)
            try expect(br.thirty.total == 778 && br.thirty.files == 1,
                       "corrupt .zst archive was not skipped cleanly "
                       + "(got \(br.thirty.total)/\(br.thirty.files))")

            // 大文件分块读取：候选事件位于文件开头和结尾时均应正确统计
            let tailRoot = root.path + "/codex-sessions-tail"
            try FileManager.default.createDirectory(
                atPath: tailRoot + "/" + sesDayDir(sesNew), withIntermediateDirectories: true)
            let padding = String(repeating:
                "{\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}\n",
                count: 17_000)   // ~1.3MB，超过单个读取块
            try (padding + sesUsage(1234)).write(
                toFile: tailRoot + "/" + sesDayDir(sesNew)
                    + "/rollout-\(sesStamp(sesNew))-cccc.jsonl", atomically: true, encoding: .utf8)
            try (sesUsage(2222) + padding).write(
                toFile: tailRoot + "/" + sesDayDir(sesNew)
                    + "/rollout-\(sesStamp(sesNew))-dddd.jsonl", atomically: true, encoding: .utf8)
            let tr = TokenScanner.scan(root: tailRoot, statePath: root.path + "/tail-scan-state.json", now: now)
            try expect(tr.thirty.total == 1235 + 2223 && tr.thirty.files == 2,
                       "tail-read or full-file fallback returned wrong totals (got \(tr.thirty.total))")

            // ── 模型响应 / 缓存命中（token_usage_record 双统计管线）· Task 1 十项断言 ──
            // 全部临时 root + 临时 statePath；不触真实 ~/.codex/sessions 与生产 state。
            // 数据事实（2026-11-15）：record 行不含 "total_token_usage" 子串；record 与
            // token_count 1:1 共存（叠加必双计）；usage 是逐请求终值；cached ⊆ input；
            // cache_write 字段存在不得假设恒为 0；envelope timestamp 为 ISO8601 毫秒。
            func runContext(_ model: String, _ at: Date) -> String {
                "{\"timestamp\":\"\(Fmt.isoFrac.string(from: at))\",\"type\":\"turn_context\",\"payload\":{\"model\":\"\(model)\"}}\n"
            }
            func runTaskStart(_ at: Date) -> String {
                "{\"timestamp\":\"\(Fmt.isoFrac.string(from: at))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n"
            }
            func runToolOut(_ at: Date, _ payloadType: String) -> String {
                "{\"timestamp\":\"\(Fmt.isoFrac.string(from: at))\",\"type\":\"response_item\",\"payload\":{\"type\":\"\(payloadType)\",\"output\":\"ok\"}}\n"
            }
            func runRecord(_ at: Date, _ input: Double, _ cached: Double, _ write: Double, _ output: Double) -> String {
                "{\"timestamp\":\"\(Fmt.isoFrac.string(from: at))\",\"type\":\"token_usage_record\",\"payload\":{\"turn_id\":\"t\",\"usage\":"
                    + "{\"input_tokens\":\(Int(input)),\"cached_input_tokens\":\(Int(cached)),\"cache_write_input_tokens\":\(Int(write)),"
                    + "\"output_tokens\":\(Int(output)),\"reasoning_output_tokens\":0,\"total_tokens\":\(Int(input + output))}}}\n"
            }
            func runCount(_ at: Date, _ cum: Double,
                          last: (input: Double, cached: Double, write: Double, output: Double)? = nil) -> String {
                var info = "{\"total_token_usage\":{\"input_tokens\":\(Int(cum)),\"output_tokens\":1,\"total_tokens\":\(Int(cum + 1))}"
                if let last = last {
                    info += ",\"last_token_usage\":{\"input_tokens\":\(Int(last.input)),\"cached_input_tokens\":\(Int(last.cached)),"
                        + "\"cache_write_input_tokens\":\(Int(last.write)),\"output_tokens\":\(Int(last.output))}"
                }
                return "{\"timestamp\":\"\(Fmt.isoFrac.string(from: at))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":\(info)}}}\n"
            }

            // 断言 1/2/4/5/7（timing root）：已知起止时刻 → 加权 tok/s、中位耗时、命中率精确手算；
            // turn 内多请求边界切分与跨 turn 不串；模型切换与未知模型；record 与 token_count 共存只出 record 一份
            let rt0 = now
            let timingRoot = root.path + "/runs-timing"
            try FileManager.default.createDirectory(atPath: timingRoot, withIntermediateDirectories: true)
            let timingFile = timingRoot + "/rollout-\(sesStamp(now))-runs.jsonl"
            // terra：durs 6 + 6 + 0.5 + 1 + 2 = 15.5s（长工具 10s 被边界排除；task_started 重置跨 turn；
            // record 间回退起点 31→33）；out 520；in 4400；cached 3200；
            // hist [2,1,0,2,0,0,0,0]（0.5/1→(0,1]，2→(1,2]，6/6→(4,8]）
            try (
                runContext("gpt-6.1-terra", rt0)
                    + runTaskStart(rt0)
                    + runRecord(rt0.addingTimeInterval(6), 1000, 800, 0, 120)
                    + runToolOut(rt0.addingTimeInterval(16), "custom_tool_call_output")
                    + runRecord(rt0.addingTimeInterval(22), 1000, 800, 0, 120)
                    + runToolOut(rt0.addingTimeInterval(22.5), "function_call_output")
                    + runRecord(rt0.addingTimeInterval(23), 400, 0, 0, 40)
                    + runTaskStart(rt0.addingTimeInterval(30))
                    + runRecord(rt0.addingTimeInterval(31), 1000, 800, 0, 120)
                    + runRecord(rt0.addingTimeInterval(33), 1000, 800, 0, 120)
                    + runContext("gpt-6.1-sol", rt0.addingTimeInterval(40))
                    + runTaskStart(rt0.addingTimeInterval(40))
                    + runRecord(rt0.addingTimeInterval(42), 500, 0, 100, 60)
                    // 共存的 token_count（含 last_token_usage）：差分管线照常，runs 不得吸入
                    + runCount(rt0.addingTimeInterval(7), 5000, last: (300, 0, 0, 3))
                    + runCount(rt0.addingTimeInterval(24), 9000, last: (300, 0, 0, 3))
            ).write(toFile: timingFile, atomically: true, encoding: .utf8)
            // 无 turn_context 的记录归「未知模型」
            try (runTaskStart(rt0) + runRecord(rt0.addingTimeInterval(4), 300, 100, 0, 30))
                .write(toFile: timingRoot + "/rollout-\(sesStamp(now))-runs-unknown.jsonl", atomically: true, encoding: .utf8)
            let timingState = root.path + "/runs-timing-state.json"
            let tT = TokenScanner.scan(root: timingRoot, statePath: timingState, now: now)
            let terra = tT.thirty.runs["gpt-6.1-terra"]
            try expect(terra?.requests == 5 && terra?.sumDuration == 15.5 && terra?.sumOutput == 520
                       && terra?.sumInput == 4400 && terra?.sumCached == 3200,
                       "record pipeline boundary split or sums wrong (got \(String(describing: terra)))")
            try expect(terra?.weightedTps == 520 / 15.5,
                       "weighted tok/s mismatch (got \(String(describing: terra?.weightedTps)))")
            try expect(terra?.histogram == [2, 1, 0, 2, 0, 0, 0, 0],
                       "histogram buckets wrong (got \(String(describing: terra?.histogram)))")
            // n=5 目标 2.5：累积跨 (0,1] 后在 (1,2] 桶内插值 → 1 + (2.5−2)/1 = 1.5s
            try expect(terra?.medianSeconds == 1.5,
                       "median interpolation wrong (got \(String(describing: terra?.medianSeconds)))")
            try expect(terra?.cacheHitRate == 3200.0 / 4400.0,
                       "cache hit rate mismatch (got \(String(describing: terra?.cacheHitRate)))")
            let sol = tT.thirty.runs["gpt-6.1-sol"]
            // cache_write > 0 也是缓存证据：命中率 0%（非 —）；turn_context 切换后归新模型
            try expect(sol?.requests == 1 && sol?.weightedTps == 30 && sol?.cacheHitRate == 0,
                       "sol model-switch attribution or write-evidence wrong (got \(String(describing: sol)))")
            try expect(tT.thirty.runs["未知模型"]?.requests == 1 && tT.thirty.runs["未知模型"]?.sumDuration == 4,
                       "records without turn_context were not grouped as unknown (got \(tT.thirty.runs))")
            // 双计红线 + 零回归：token_count 差分管线数字不动（cum 5000→9000 → total 9001），runs 不吸入两源
            try expect(tT.thirty.total == 9001 && tT.thirty.files == 1,
                       "token_count delta pipeline changed (got \(tT.thirty.total))")
            try expect(tT.thirty.runs.values.reduce(0) { $0 + $1.sumInput } == 4400 + 500 + 300,
                       "token_count or fallback leaked into record stats (got \(tT.thirty.runs))")

            // 断言 3（guards root）：dur ≤ 0、dur > 900s、input_tokens ≤ 0 整条剔除（timing 与缓存都不进）
            let guardRoot = root.path + "/runs-guards"
            try FileManager.default.createDirectory(atPath: guardRoot, withIntermediateDirectories: true)
            let rt1 = now
            try (
                runContext("gpt-5.6-terra", rt1)
                    + runRecord(rt1.addingTimeInterval(-10), 999, 0, 0, 9)      // 无 turn 起点 → dur 0
                    + runTaskStart(rt1)
                    + runRecord(rt1, 500, 0, 0, 5)                              // dur 0
                    + runRecord(rt1.addingTimeInterval(1000), 500, 0, 0, 5)     // dur > 900s（挂起污染）
                    + runRecord(rt1.addingTimeInterval(1005), 0, 0, 0, 5)       // input ≤ 0
                    + runRecord(rt1.addingTimeInterval(1010), 100, 50, 0, 10)   // 唯一有效：dur 5
                    + runRecord(rt1.addingTimeInterval(1015), 100, 150, 0, 10)
                    + runRecord(rt1.addingTimeInterval(1020), 100, -5, 0, 10)
                    + runRecord(rt1.addingTimeInterval(1025), 100, 50, -1, 10)
                    + runRecord(rt1.addingTimeInterval(1030), 100, 50, 0, -10)
                    + "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n"
                    + runRecord(rt1.addingTimeInterval(1035), 100, 50, 0, 10) // 新 turn 缺时间，不能沿用上一轮边界
            ).write(toFile: guardRoot + "/rollout-\(sesStamp(now))-guards.jsonl", atomically: true, encoding: .utf8)
            let tG = TokenScanner.scan(root: guardRoot, statePath: root.path + "/runs-guard-state.json", now: now)
            let guarded = tG.thirty.runs["gpt-5.6-terra"]
            try expect(guarded?.requests == 1 && guarded?.sumDuration == 5 && guarded?.sumInput == 100
                       && guarded?.sumCached == 50 && guarded?.sumOutput == 10,
                       "invalid records were not excluded entirely (got \(String(describing: guarded)))")
            try expect(guarded?.cacheHitRate == 0.5,
                       "cache denominator polluted by invalid records (got \(String(describing: guarded?.cacheHitRate)))")

            // 断言 6（nocache root）：窗口无任何 cached/cache_write 证据 → 命中率 nil（UI —）；
            // 全部模型无证据 → 汇总行同 nil；有证据的窗口汇总非 nil
            let noCacheRoot = root.path + "/runs-nocache"
            try FileManager.default.createDirectory(atPath: noCacheRoot, withIntermediateDirectories: true)
            let rt2 = now
            try (
                runContext("gpt-nocache", rt2)
                    + runTaskStart(rt2)
                    + runRecord(rt2.addingTimeInterval(3), 700, 0, 0, 50)
                    + runRecord(rt2.addingTimeInterval(8), 300, 0, 0, 20)
            ).write(toFile: noCacheRoot + "/rollout-\(sesStamp(now))-nocache.jsonl", atomically: true, encoding: .utf8)
            let tN = TokenScanner.scan(root: noCacheRoot, statePath: root.path + "/runs-nocache-state.json", now: now)
            let noCache = tN.thirty.runs["gpt-nocache"]
            try expect(noCache?.requests == 2 && noCache?.cacheHitRate == nil,
                       "models without cache evidence must report nil hit rate (got \(String(describing: noCache?.cacheHitRate)))")
            try expect(ModelRunStats.combine(tN.thirty.runs).cacheHitRate == nil,
                       "aggregate row must be nil when no model has cache evidence")
            try expect(ModelRunStats.combine(tT.thirty.runs).cacheHitRate != nil,
                       "aggregate cache evidence lost")

            // 断言 7（fallback root）：整文件零 record 才回退 last_token_usage 一份（usageSource=2 持久化）；
            // 旧格式只有累计 total 的贡献为 0；回退记录无耗时证据（tok/s 与中位 —）
            let fallbackRoot = root.path + "/runs-fallback"
            try FileManager.default.createDirectory(atPath: fallbackRoot, withIntermediateDirectories: true)
            let rt3 = now
            let fallbackFile = fallbackRoot + "/rollout-\(sesStamp(now))-fallback.jsonl"
            try (
                runContext("gpt-5.5", rt3)
                    + runCount(rt3, 1000, last: (2000, 1500, 0, 30))
                    + runCount(rt3.addingTimeInterval(5), 3000, last: (2000, 1500, 0, 30))
            ).write(toFile: fallbackFile, atomically: true, encoding: .utf8)
            try (runContext("gpt-old", rt3) + runCount(rt3, 500))
                .write(toFile: fallbackRoot + "/rollout-\(sesStamp(now))-legacy.jsonl", atomically: true, encoding: .utf8)
            try (runContext("gpt-invalid", rt3) + runCount(rt3, 200, last: (100, 200, 0, 10)))
                .write(toFile: fallbackRoot + "/rollout-\(sesStamp(now))-invalid.jsonl", atomically: true, encoding: .utf8)
            let fallbackState = root.path + "/runs-fallback-state.json"
            let tS = TokenScanner.scan(root: fallbackRoot, statePath: fallbackState, now: now)
            let fallback = tS.thirty.runs["gpt-5.5"]
            try expect(fallback?.requests == 1 && fallback?.sumInput == 2000 && fallback?.sumCached == 1500
                       && fallback?.sumOutput == 30,
                       "last_token_usage file-level fallback wrong (got \(String(describing: fallback)))")
            try expect(fallback?.sumDuration == 0 && fallback?.weightedTps == nil && fallback?.medianSeconds == nil,
                       "fallback record must carry no timing evidence (got \(String(describing: fallback)))")
            try expect(fallback?.cacheHitRate == 0.75,
                       "fallback cache rate wrong (got \(String(describing: fallback?.cacheHitRate)))")
            try expect(tS.thirty.runs["gpt-old"] == nil,
                       "cumulative-only legacy format must contribute zero to runs")
            try expect(tS.thirty.runs["gpt-invalid"] == nil && tS.thirty.models["gpt-invalid"]?.total == 201,
                       "invalid fallback must not affect the separate cumulative pipeline")
            if let data = try? Data(contentsOf: URL(fileURLWithPath: fallbackState)),
               let saved = try? JSONDecoder().decode(TokenScanner.State.self, from: data),
               // 枚举器 url.path 是符号链接解析后的形式（/var → /private/var），
               // 与 fixture 字符串前缀不同——按条目值查找而非路径键
               let entry = saved.files.values.first(where: { $0.usageSource == 2 }) {
                try expect(entry.usageSource == 2, "fallback usageSource not persisted (got \(entry.usageSource))")
                try expect(entry.recordDaysByModel.values.contains { models in
                    models.values.contains { $0.count == 15 && $0[0] == 1 && $0[3] == 2000 && $0[4] == 1500 }
                }, "fallback persisted bucket contents wrong")
            } else {
                try expect(false, "fallback state entry missing")
            }

            // 断言 8（needle root）：needle 预筛 + 严格 type/payload.type 校验——
            // 消息行即使携带用量形状数字或 needle 子串也不产生统计
            let needleRoot = root.path + "/runs-needle"
            try FileManager.default.createDirectory(atPath: needleRoot, withIntermediateDirectories: true)
            let rt5 = now
            try (
                runContext("gpt-needle", rt5)
                    + runTaskStart(rt5)
                    + "{\"timestamp\":\"\(Fmt.isoFrac.string(from: rt5))\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"input_tokens 88888 cached_input_tokens 88888 output_tokens 88888\"}]}}\n"
                    + "{\"timestamp\":\"\(Fmt.isoFrac.string(from: rt5))\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"task_started custom_tool_call_output token_usage_record events\"}]}}\n"
                    + runRecord(rt5.addingTimeInterval(5), 111, 0, 0, 11)
            ).write(toFile: needleRoot + "/rollout-\(sesStamp(now))-needle.jsonl", atomically: true, encoding: .utf8)
            let tH = TokenScanner.scan(root: needleRoot, statePath: root.path + "/runs-needle-state.json", now: now)
            let needleStats = tH.thirty.runs["gpt-needle"]
            try expect(needleStats?.requests == 1 && needleStats?.sumInput == 111,
                       "message lines leaked into record stats (got \(String(describing: needleStats)))")

            // 断言 9（v3/arity）：v3 状态作废整体重扫不崩溃；recordDaysByModel arity 坏条目被拒绝并重建。
            // 状态键取自 clean scan 保存的真实键（枚举器 url.path 口径），确保命中跳过路径
            let v3State = root.path + "/runs-v3-state.json"
            let anyKey = URL(fileURLWithPath: timingFile).resolvingSymlinksInPath().path
            try ("{\"version\":3,\"files\":{\"\(anyKey)\":{\"size\":999999,\"mtime\":0,\"offset\":0,"
                + "\"previous\":[1,1,1],\"days\":{},\"daysByModel\":{}}}}")
                .write(toFile: v3State, atomically: true, encoding: .utf8)
            let tV3 = TokenScanner.scan(root: timingRoot, statePath: v3State, now: now)
            try expect(tV3.thirty.runs["gpt-6.1-terra"]?.requests == 5 && tV3.thirty.total == 9001,
                       "v3 state was not discarded and rebuilt cleanly (got \(tV3.thirty.runs) total=\(tV3.thirty.total))")
            if let data = try? Data(contentsOf: URL(fileURLWithPath: timingState)),
               let saved = try? JSONDecoder().decode(TokenScanner.State.self, from: data),
               let (timingKey, clean) = saved.files.first(where: { $0.value.currentModel == "gpt-6.1-sol" }) {
                let arityState = root.path + "/runs-arity-state.json"
                // size/mtime 与真实文件一致（命中跳过路径），仅 recordDaysByModel 13 值 arity 非法
                try ("{\"version\":4,\"files\":{\"\(timingKey)\":{\"size\":\(clean.size),\"mtime\":\(clean.mtime),\"offset\":\(clean.offset),"
                    + "\"previous\":[0,0,0],\"days\":{},\"daysByModel\":{},\"turnStartTs\":null,\"boundaryTs\":null,\"usageSource\":1,"
                    + "\"recordDaysByModel\":{\"2000-01-01\":{\"gpt-x\":[1,2,3,4,5,6,7,8,9,10,11,12,13]}}}}}")
                    .write(toFile: arityState, atomically: true, encoding: .utf8)
                let tArity = TokenScanner.scan(root: timingRoot, statePath: arityState, now: now)
                try expect(tArity.thirty.runs["gpt-6.1-terra"]?.requests == 5
                           && tArity.thirty.runs["gpt-6.1-terra"]?.sumDuration == 15.5,
                           "bad recordDaysByModel arity was not rejected and rebuilt (got \(tArity.thirty.runs))")
            } else {
                try expect(false, "clean timing state missing for arity test")
            }

            // 断言 10（window root）：毫秒时间戳按事件本地日归日；周期外行不进统计；
            // 系统 zstd 压缩的 record 帧归档与明文结果一致
            let windowRoot = root.path + "/runs-window"
            try FileManager.default.createDirectory(atPath: windowRoot, withIntermediateDirectories: true)
            let midnight = Calendar.current.startOfDay(for: now)
            let lateYesterday = midnight.addingTimeInterval(-0.5)   // 昨日 23:59:59.5
            try (
                runContext("gpt-5.5-codex", midnight.addingTimeInterval(-40 * 86400))
                    + runTaskStart(midnight.addingTimeInterval(-40 * 86400))
                    + runRecord(midnight.addingTimeInterval(-40 * 86400 + 2), 800, 0, 0, 80)   // 40 天前 → 周期外
                    + runTaskStart(lateYesterday.addingTimeInterval(-3))
                    + runRecord(lateYesterday, 800, 400, 0, 80)                                 // 昨日
                    + runRecord(lateYesterday.addingTimeInterval(2), 800, 400, 0, 80)           // 今日 00:00:01.5
            ).write(toFile: windowRoot + "/rollout-\(sesStamp(now))-window.jsonl", atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: now],
                                                  ofItemAtPath: windowRoot + "/rollout-\(sesStamp(now))-window.jsonl")
            let tW = TokenScanner.scan(root: windowRoot, statePath: root.path + "/runs-window-state.json", now: now)
            try expect(tW.today.runs["gpt-5.5-codex"]?.requests == 1
                       && tW.seven.runs["gpt-5.5-codex"]?.requests == 2
                       && tW.thirty.runs["gpt-5.5-codex"]?.requests == 2,
                       "window or local-day bucketing of record timestamps wrong "
                       + "(today=\(tW.today.runs) 7d=\(tW.seven.runs) 30d=\(tW.thirty.runs))")
            let zstPlainRoot = root.path + "/runs-zst-plain"
            let zstArchRoot = root.path + "/runs-zst-arch"
            let zstDay = now.addingTimeInterval(-3 * 86400)
            for dir in [zstPlainRoot, zstArchRoot] {
                try FileManager.default.createDirectory(atPath: dir + "/" + sesDayDir(zstDay), withIntermediateDirectories: true)
            }
            let zstPlainPath = zstPlainRoot + "/rollout-\(sesStamp(zstDay))-plain.jsonl"
            try (
                runContext("gpt-6.1-sol", zstDay)
                    + runTaskStart(zstDay)
                    + runToolOut(zstDay.addingTimeInterval(1), "custom_tool_call_output")
                    + runRecord(zstDay.addingTimeInterval(9), 600, 480, 0, 90)
            ).write(toFile: zstPlainPath, atomically: true, encoding: .utf8)
            if zstdCompress(src: zstPlainPath,
                            dst: zstArchRoot + "/rollout-\(sesStamp(zstDay))-arch.jsonl.zst") {
                let tP = TokenScanner.scan(root: zstPlainRoot, statePath: root.path + "/runs-zst-plain-state.json", now: now)
                let tZ = TokenScanner.scan(root: zstArchRoot, statePath: root.path + "/runs-zst-arch-state.json", now: now)
                try expect(tP.thirty.runs == tZ.thirty.runs && tZ.thirty.runs["gpt-6.1-sol"]?.sumDuration == 8
                           && tZ.thirty.runs["gpt-6.1-sol"]?.sumCached == 480,
                           "zst record archive mismatch (plain=\(tP.thirty.runs) zst=\(tZ.thirty.runs))")
            } else {
                print("CodexUsage --self-test: note: no system zstd CLI, record .zst fixture skipped "
                      + "(embedded token_count frame still covers the decode path)")
            }

            // 外部用量增量扫描端到端（临时 roots + 临时状态文件，不碰真实 ~/.proma / ~/.claude）：
            // 窗口分桶、嵌套枚举、首见旧文件跳过、追加增量、删除剔除、截断重扫
            let extRootA = root.path + "/proma-a"
            let extRootB = root.path + "/claude-b"
            try FileManager.default.createDirectory(atPath: extRootA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: extRootB + "/nested", withIntermediateDirectories: true)
            func extLine(_ model: String, _ at: Date, inTok: Double, outTok: Double) -> String {
                "{\"type\":\"assistant\",\"_createdAt\":\(at.timeIntervalSince1970 * 1000),"
                    + "\"message\":{\"model\":\"\(model)\",\"usage\":{"
                    + "\"input_tokens\":\(Int(inTok)),\"output_tokens\":\(Int(outTok))}}}"
            }
            // 时区改变而文件未改动：UTC 的 D−30、D−7、D−1 分别移入上海的三个窗口。
            // 用同一缓存往返切换，不改机器时区；覆盖模型、响应、外部工具的分项及旧版无时区缓存。
            do {
                let utc = TimeZone(secondsFromGMT: 0)!
                let shanghai = TimeZone(identifier: "Asia/Shanghai")!
                let instant = Fmt.iso("2026-12-14T08:00:00Z")!
                let codexDir = root.path + "/zone-codex", toolDir = root.path + "/zone-tool"
                let localState = root.appendingPathComponent("zone-codex.json")
                let toolState = root.appendingPathComponent("zone-tool.json")
                let model = "gpt-zone"
                var localLog = runContext(model, instant.addingTimeInterval(-31 * 86400))
                var toolLog = ""
                for (i, day) in ["2026-11-14", "2026-12-07", "2026-12-13"].enumerated() {
                    let at = Fmt.iso(day + "T17:30:00Z")!
                    localLog += runTaskStart(at.addingTimeInterval(-5)) + runRecord(at, 90, 30, 0, 10)
                    localLog += event((i + 1) * 100, at)
                    toolLog += extLine(model, at, inTok: 40, outTok: 10) + "\n"
                }
                for (dir, name, log) in [(codexDir, "rollout-2026-11-14T17-30-00-z.jsonl", localLog),
                                         (toolDir, "z.jsonl", toolLog)] {
                    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                    try log.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
                    try FileManager.default.setAttributes([.modificationDate: instant], ofItemAtPath: dir + "/" + name)
                }
                func checkZone(_ zone: TimeZone, counts: [Double]) throws {
                    let local = TokenScanner.scan(root: codexDir, statePath: localState.path, now: instant, timeZone: zone)
                    let tool = ExternalTokenScanner.scan(roots: [toolDir], hermesDB: nil, statePath: toolState.path,
                                                         now: instant, timeZone: zone)
                    let periods = [local.today, local.seven, local.thirty]
                    try expect(local.error == nil && periods.map { $0.total } == counts.map { $0 * 100 }
                               && periods.map { $0.models[model]?.total ?? 0 } == counts.map { $0 * 100 }
                               && periods.map { $0.runs[model]?.sumInput ?? 0 } == counts.map { $0 * 90 },
                               "Codex local-day cache reused across time zones: \(zone.identifier)")
                    let tools = [tool.today, tool.seven, tool.thirty]
                    try expect(tool.error == nil && tools.map { $0.total } == counts.map { $0 * 50 }
                               && tools.map { $0.models[model]?.total ?? 0 } == counts.map { $0 * 50 }
                               && tool.tools["Proma"]?.map { $0.total } == counts.map { $0 * 50 },
                               "external local-day cache reused across time zones: \(zone.identifier)")
                }
                try checkZone(utc, counts: [0, 1, 2])
                try checkZone(shanghai, counts: [1, 2, 3])
                try checkZone(utc, counts: [0, 1, 2])
                for path in [localState, toolState] {
                    var old = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
                    old.removeValue(forKey: "fileTimeZone")
                    try JSONSerialization.data(withJSONObject: old).write(to: path, options: .atomic)
                }
                try checkZone(shanghai, counts: [1, 2, 3])
            }

            let fileA = extRootA + "/a.jsonl"
            let fileB = extRootB + "/nested/b.jsonl"   // 嵌套目录也必须枚举到
            let fileC = extRootA + "/old.jsonl"
            try [extLine("gpt-5.6-sol", extBase, inTok: 100, outTok: 10),
                 extLine("gpt-5.6-sol", extBase.addingTimeInterval(-6 * 86400), inTok: 1000, outTok: 100),
                 // −7 天：含今天共 7 天的窗口不含此行（钉口径），30 天窗口仍计入
                 extLine("gpt-5.6-sol", extBase.addingTimeInterval(-7 * 86400), inTok: 5000, outTok: 500)]
                .joined(separator: "\n").appending("\n")
                .write(toFile: fileA, atomically: true, encoding: .utf8)
            try extLine("gpt-5.6-sol", extBase.addingTimeInterval(-29 * 86400), inTok: 10000, outTok: 1000)
                .appending("\n").write(toFile: fileB, atomically: true, encoding: .utf8)
            // 内容是今天但 mtime 在 40 天前：首见旧文件跳过，不计入
            try extLine("gpt-5.5", extBase, inTok: 99999, outTok: 9999).appending("\n")
                .write(toFile: fileC, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.modificationDate: extBase.addingTimeInterval(-40 * 86400)], ofItemAtPath: fileC)

            let extRoots = [extRootA, extRootB]
            let extStatePath = root.path + "/ext-scan-state.json"
            let s1 = ExternalTokenScanner.scan(roots: extRoots, hermesDB: nil,
                                               statePath: extStatePath, now: extBase)
            try expect(s1.today.input == 100 && s1.today.output == 10,
                       "external today window wrong (got \(s1.today.input)/\(s1.today.output))")
            try expect(s1.seven.input == 1100 && s1.seven.output == 110,
                       "external 7d window wrong or −7d row leaked into 7-calendar-day window "
                       + "(got \(s1.seven.input))")
            try expect(s1.thirty.input == 16100 && s1.thirty.output == 1610,
                       "external 30d window wrong (old-file skip or nested enumeration failed)")
            try expect(s1.today.models["gpt-5.6-sol"]?.total == 110
                       && s1.seven.models["gpt-5.6-sol"]?.total == 1210
                       && s1.thirty.models["gpt-5.6-sol"]?.total == 17710,
                       "external per-model window totals do not match aggregate totals")

            let aliasRoot = root.path + "/proma-alias"
            try FileManager.default.createSymbolicLink(atPath: aliasRoot, withDestinationPath: extRootA)
            let dedup = ExternalTokenScanner.scan(roots: [extRootA, aliasRoot, extRootA + "/nested"], hermesDB: nil,
                statePath: root.path + "/alias-state.json", now: extBase)
            let oneRoot = ExternalTokenScanner.scan(roots: [extRootA], hermesDB: nil,
                statePath: root.path + "/one-root-state.json", now: extBase)
            try expect(dedup.thirty.total == oneRoot.thirty.total, "aliased source counted twice")
            try expect(dedup.tools.values.reduce(0) { $0 + $1[2].total } == dedup.thirty.total,
                       "tool attribution does not add to source total")

            let handleA = try FileHandle(forWritingTo: URL(fileURLWithPath: fileA))
            _ = try handleA.seekToEnd()
            handleA.write(Data(extLine("gpt-5.6-sol", extBase, inTok: 100, outTok: 10)
                .appending("\n").utf8))
            try handleA.close()
            let s2 = ExternalTokenScanner.scan(roots: extRoots, hermesDB: nil,
                                               statePath: extStatePath, now: extBase)
            try expect(s2.today.input == 200 && s2.seven.input == 1200 && s2.thirty.input == 16200,
                       "external incremental append was double-counted or missed")

            try FileManager.default.removeItem(atPath: fileB)
            let s3 = ExternalTokenScanner.scan(roots: extRoots, hermesDB: nil,
                                               statePath: extStatePath, now: extBase)
            try expect(s3.thirty.input == 6200,
                       "deleted external session file still contributed to the 30d window "
                       + "(got \(s3.thirty.input), state persisted: \(FileManager.default.contents(atPath: extStatePath) != nil))")

            try extLine("gpt-5.6-sol", extBase, inTok: 30, outTok: 3).appending("\n")
                .write(toFile: fileA, atomically: true, encoding: .utf8)
            let s4 = ExternalTokenScanner.scan(roots: extRoots, hermesDB: nil,
                                               statePath: extStatePath, now: extBase)
            try expect(s4.today.input == 30 && s4.seven.input == 30 && s4.thirty.input == 30,
                       "truncated external file did not rebase its aggregation")

            // 外部用量失败面：已安装来源全部不可读 → error；未安装（路径不存在）不算失败；
            // 部分来源失败须明确报告（增量状态保留旧贡献，下轮自愈）
            let notADir = root.path + "/not-a-dir"
            try Data("x".utf8).write(to: URL(fileURLWithPath: notADir))
            let badScan = ExternalTokenScanner.scan(roots: [notADir], hermesDB: nil,
                                                    statePath: root.path + "/ext-bad-state.json", now: extBase)
            try expect(badScan.error != nil, "unreadable installed root was reported as success")
            let absentScan = ExternalTokenScanner.scan(roots: [root.path + "/does-not-exist"], hermesDB: nil,
                                                       statePath: root.path + "/ext-absent-state.json", now: extBase)
            try expect(absentScan.error == nil, "not-installed source was reported as failure")
            let notDB = root.path + "/not-a-db"
            try Data("plain text".utf8).write(to: URL(fileURLWithPath: notDB))
            let badHermes = ExternalTokenScanner.scan(roots: [], hermesDB: notDB,
                                                      statePath: root.path + "/ext-badhermes-state.json", now: extBase)
            try expect(badHermes.error != nil, "corrupt hermes db was reported as success")
            let partialScan = ExternalTokenScanner.scan(roots: [extRootA, notADir], hermesDB: nil,
                                                        statePath: root.path + "/ext-partial-state.json", now: extBase)
            try expect(partialScan.error != nil && partialScan.isPartial && partialScan.thirty.input == 30,
                       "partially readable sources were reported as total failure")

            do {
            // An observed empty source that later disappears is failed, not a fresh zero.
            let emptyRoot = root.path + "/external-empty"
            let emptyState = root.path + "/external-empty-state.json"
            try FileManager.default.createDirectory(atPath: emptyRoot, withIntermediateDirectories: true)
            let emptyFirst = ExternalTokenScanner.scan(roots: [emptyRoot], hermesDB: nil, statePath: emptyState, now: extBase)
            try expect(emptyFirst.error == nil && emptyFirst.sourceStatus["Proma"] == .available, "empty source should be a valid zero")
            let firstCacheDate = try FileManager.default.attributesOfItem(atPath: emptyState)[.modificationDate] as! Date
            _ = ExternalTokenScanner.scan(roots: [emptyRoot], hermesDB: nil, statePath: emptyState, now: extBase)
            let secondCacheDate = try FileManager.default.attributesOfItem(atPath: emptyState)[.modificationDate] as! Date
            try expect(firstCacheDate == secondCacheDate, "unchanged external cache was rewritten")
            try FileManager.default.removeItem(atPath: emptyRoot)
            let missingEmpty = ExternalTokenScanner.scan(roots: [emptyRoot], hermesDB: nil, statePath: emptyState, now: extBase)
            try expect(missingEmpty.error != nil && missingEmpty.sourceStatus["Proma"] == .failed, "disappeared empty source was treated as absent")

            // 符号链接 root 指向的目标消失（NAS/iCloud 卸载形态）：realpath 链断裂后
            // stable 只能还原到链接自身路径，knownRoots 原始键必须命中并报 failed
            let linkRoot = root.path + "/proma-link"
            let linkTarget = root.path + "/proma-link-target"
            try FileManager.default.createDirectory(atPath: linkTarget, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: linkRoot, withDestinationPath: linkTarget)
            let linkState = root.path + "/proma-link-state.json"
            _ = ExternalTokenScanner.scan(roots: [linkRoot], hermesDB: nil, statePath: linkState, now: extBase)
            try FileManager.default.removeItem(atPath: linkTarget)
            let danglingLink = ExternalTokenScanner.scan(roots: [linkRoot], hermesDB: nil, statePath: linkState, now: extBase)
            try expect(danglingLink.error != nil && danglingLink.sourceStatus["Proma"] == .failed, "dangling symlinked source was treated as absent")

            // A failed atomic write can be retried, without touching any real user data.
            let retryDir = root.path + "/external-retry"
            let retryPath = retryDir + "/state.json"
            try Data("block parent".utf8).write(to: URL(fileURLWithPath: retryDir))
            _ = ExternalTokenScanner.scan(roots: [], hermesDB: nil, statePath: retryPath, now: extBase)
            try FileManager.default.removeItem(atPath: retryDir)
            try FileManager.default.createDirectory(atPath: retryDir, withIntermediateDirectories: true)
            _ = ExternalTokenScanner.scan(roots: [], hermesDB: nil, statePath: retryPath, now: extBase)
            try expect(FileManager.default.fileExists(atPath: retryPath), "failed external cache write was not retried")

            // Legacy Hermes rows and daily history migrate together and stay readable by old versions.
            let legacyPath = root.path + "/external-v5.json"
            let migratedPath = root.path + "/external-v6.json"
            var legacy = ExternalTokenScanner.State()
            legacy.hermes = ExternalTokenScanner.HermesState(rows: ["row": [100, 20]], days: [extDayKey: [100, 20]], daysByModel: [extDayKey: ["gpt-test": [100, 20]]])
            try JSONEncoder().encode(legacy).write(to: URL(fileURLWithPath: legacyPath))
            let migrated = ExternalTokenScanner.scan(roots: [], hermesDB: nil, statePath: migratedPath, now: extBase, legacyStatePath: legacyPath)
            let migratedState = try JSONDecoder().decode(ExternalTokenScanner.State.self, from: Data(contentsOf: URL(fileURLWithPath: migratedPath)))
            let rollbackState = try JSONDecoder().decode(ExternalTokenScanner.State.self, from: Data(contentsOf: URL(fileURLWithPath: legacyPath)))
            try expect(migrated.thirty.total == 120 && migratedState.hermes == legacy.hermes && rollbackState.hermes == legacy.hermes,
                       "Hermes migration or rollback snapshot lost baselines or daily history")

            }
            // hermes 差分（临时 sqlite 夹具）：首扫按 last_seen 回填、累计行增长入当日、
            // 计数重置 rebase 不倒扣、行删除移出快照但保留历史差分
            let hdbPath = root.path + "/hermes-fixture.db"
            var hdbPtr: OpaquePointer?
            guard sqlite3_open_v2(hdbPath, &hdbPtr,
                                  SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
                  let hdb = hdbPtr else {
                throw Failure(description: "hermes fixture db could not be created")
            }
            defer { sqlite3_close(hdb) }
            func hexec(_ sql: String) throws {
                var err: UnsafeMutablePointer<CChar>?
                guard sqlite3_exec(hdb, sql, nil, nil, &err) == SQLITE_OK else {
                    let msg = err.map { String(cString: $0) } ?? "unknown"
                    sqlite3_free(err)
                    throw Failure(description: "hermes fixture exec failed: \(msg)")
                }
            }
            try hexec("""
                CREATE TABLE session_model_usage (
                    session_id TEXT, model TEXT, billing_provider TEXT, billing_base_url TEXT,
                    billing_mode TEXT, task TEXT, input_tokens INTEGER, output_tokens INTEGER,
                    cache_read_tokens INTEGER, cache_write_tokens INTEGER, last_seen REAL);
                """)
            try hexec("INSERT INTO session_model_usage VALUES ('s1', 'gpt-6.1-sol', 'p', 'u', 'm', 't', 1000, 100, 0, 0, \(extBase.timeIntervalSince1970 - 3600));")
            try hexec("INSERT INTO session_model_usage VALUES ('s2', 'glm-5.2', 'p', 'u', 'm', 't', 5000, 500, 0, 0, \(extBase.timeIntervalSince1970 - 3600));")
            let hStatePath = root.path + "/ext-hermes-state.json"
            let h1 = ExternalTokenScanner.scan(roots: [], hermesDB: hdbPath,
                                               statePath: hStatePath, now: extBase)
            try expect(h1.today.input == 1000 && h1.today.output == 100 && h1.thirty.input == 1000,
                       "hermes first scan did not backfill OpenAI rows by last_seen (got \(h1.today.input))")
            try expect(h1.today.models["gpt-6.1-sol"]?.total == 1100
                       && h1.today.models.count == 1,
                       "hermes model attribution included a non-OpenAI model or lost usage")
            try hexec("UPDATE session_model_usage SET input_tokens = 2500, last_seen = \(extBase.timeIntervalSince1970 - 1800) WHERE session_id = 's1'")
            let h2 = ExternalTokenScanner.scan(roots: [], hermesDB: hdbPath,
                                               statePath: hStatePath, now: extBase)
            // 回填 1000（base-3600）+ 差分 1500（base-1800）同属今天 → 2500
            try expect(h2.today.input == 2500 && h2.today.output == 100,
                       "hermes cumulative diff did not land in the right day bucket (got \(h2.today.input))")
            let hFault = ExternalTokenScanner.scan(roots: [], hermesDB: hdbPath,
                statePath: hStatePath, now: extBase, hermesFailAfterRows: 1)
            try expect(hFault.error != nil && hFault.today.input == 2500,
                       "failed sqlite step changed the committed snapshot")
            func checkHermes(_ fields: String, expected: Double) throws {
                try hexec("UPDATE session_model_usage SET \(fields) WHERE session_id = 's1'")
                let snapshot = ExternalTokenScanner.scan(roots: [], hermesDB: hdbPath, statePath: hStatePath, now: extBase)
                try expect(snapshot.today.input == expected && snapshot.today.output == 100,
                           "invalid Hermes row changed snapshot or swallowed recovery: \(fields), got \(snapshot.today.input)")
            }
            try checkHermes("input_tokens = 2550, last_seen = 0", expected: 2500)
            try checkHermes("last_seen = \(extBase.timeIntervalSince1970)", expected: 2550)
            try checkHermes("input_tokens = -80", expected: 2550)
            try checkHermes("input_tokens = 'bad'", expected: 2550)
            try hexec("UPDATE session_model_usage SET input_tokens = 2600 WHERE session_id = 's1'")
            let hRecovered = ExternalTokenScanner.scan(roots: [], hermesDB: hdbPath,
                statePath: hStatePath, now: extBase)
            try expect(hRecovered.today.input == 2600, "sqlite recovery double-counted")
            try hexec("UPDATE session_model_usage SET input_tokens = 10 WHERE session_id = 's1'")
            let h3 = ExternalTokenScanner.scan(roots: [], hermesDB: hdbPath,
                                               statePath: hStatePath, now: extBase)
            try expect(h3.today.input == 2600 && h3.today.output == 100,
                       "hermes counter reset produced negative or inflated usage")
            try hexec("DELETE FROM session_model_usage WHERE session_id = 's1'")
            let h4 = ExternalTokenScanner.scan(roots: [], hermesDB: hdbPath,
                                               statePath: hStatePath, now: extBase)
            try expect(h4.today.input == 2600 && h4.thirty.input == 2600,
                       "deleted hermes row changed historical aggregation")

            // Stable account identity survives token rotation; different workspace and
            // incomplete identities are conservative boundaries.
            func jwt(_ claims: [String: Any]) throws -> String {
                let data = try JSONSerialization.data(withJSONObject: claims)
                return "x." + data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") + ".x"
            }
            let idJWT = try jwt(["sub": "user-a"])
            func authIdentity(_ token: String, _ account: String?) -> String? {
                CodexAuth.identity(CodexAuth.Snapshot(tokens: CodexAuth.Tokens(
                    accessToken: token, refreshToken: nil, idToken: idJWT, email: nil, accountID: account)))
            }
            try expect(authIdentity("old", "workspace-a") == authIdentity("new", "workspace-a"),
                       "same-account token rotation changed identity")
            try expect(authIdentity("old", "workspace-a") != authIdentity("old", "workspace-b")
                       && authIdentity("old", nil) != authIdentity("new", nil),
                       "workspace or incomplete identity was mixed")

            var isolated = UsageData()
            isolated.planType = "old"; isolated.email = "old@example.test"; isolated.resetCredits = 1
            isolated.fiveHour = QuotaWindow(usedPercent: 50, reset: nil)
            isolated.resetCards = [ResetCard(expires: now, name: "old")]
            isolated.quotaError = "old error"; isolated.resetCardsError = "old error"
            AccountIsolation.clear(&isolated)
            try expect(isolated.planType == nil && isolated.email == nil && isolated.resetCredits == nil
                       && isolated.fiveHour == nil && isolated.resetCards == nil
                       && isolated.quotaError == nil && isolated.resetCardsError == nil,
                       "account switch retained account-bound data")
            try expect(!AccountIsolation.accepts(capturedGeneration: 1, currentGeneration: 2,
                       capturedIdentity: "a", currentIdentity: "b")
                       && !AccountIsolation.accepts(capturedGeneration: 1, currentGeneration: 3,
                       capturedIdentity: "a", currentIdentity: "a"),
                       "late response accepted after account switch")

            let authPath = root.appendingPathComponent("auth.json").path
            func authDocument(_ access: String, _ refresh: String, _ id: String, _ marker: String) -> [String: Any] {
                ["auth_mode": "chatgpt", "marker": marker,
                 "tokens": ["access_token": access, "refresh_token": refresh,
                            "id_token": id, "account_id": "fake-account"]]
            }
            let initialData = try JSONSerialization.data(withJSONObject: authDocument("old-a", "old-r", "old-i", "before"))
            try initialData.write(to: URL(fileURLWithPath: authPath))
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: authPath)
            guard let expected = CodexAuth.load(at: authPath) else {
                throw Failure(description: "temporary auth file could not be read")
            }
            // CLI 在刷新期间切到 API Key，旧 tokens 字段可能仍然完全相同。
            for mode in ["API_KEY", ""] {
                var keyMode = authDocument("old-a", "old-r", "old-i", "switched")
                keyMode["auth_mode"] = mode
                keyMode["OPENAI_API_KEY"] = "fixture"
                let original = try JSONSerialization.data(withJSONObject: keyMode)
                try original.write(to: URL(fileURLWithPath: authPath))
                let current = CodexAuth.loadWithMode(at: authPath)
                let write = try? CodexAuth.writeBack(at: authPath, expected: expected.tokens, accessToken: "late",
                                                    refreshToken: nil, idToken: nil)
                let retained = try Data(contentsOf: URL(fileURLWithPath: authPath))
                try expect(current.usesAPIKey && current.snapshot == nil && write?.wrote != true && retained == original,
                           "API key mode read or overwrote stale OAuth credentials")
            }

            // Simulate the Codex CLI rotating all auth fields while our request is in flight.
            let clientData = try JSONSerialization.data(withJSONObject: authDocument("client-a", "client-r", "client-i", "client-change"))
            try clientData.write(to: URL(fileURLWithPath: authPath), options: .atomic)
            let beforeConflict = try Data(contentsOf: URL(fileURLWithPath: authPath))
            let conflict = try CodexAuth.writeBack(at: authPath, expected: expected.tokens,
                accessToken: "stale-response", refreshToken: "stale-refresh", idToken: "stale-id")
            try expect(!conflict.wrote && conflict.access == "client-a", "CLI credential rotation was overwritten")
            let afterConflict = try Data(contentsOf: URL(fileURLWithPath: authPath))
            try expect(beforeConflict == afterConflict, "conflict path changed the latest auth document")
            guard let latest = CodexAuth.load(at: authPath) else {
                throw Failure(description: "latest temporary auth file could not be read")
            }
            try expect(!CodexAuth.sameAuth(expected.tokens, latest.tokens),
                       "pre-request freshness check missed rotated authentication fields")

            let success = try CodexAuth.writeBack(at: authPath, expected: latest.tokens,
                accessToken: "rotated-a", refreshToken: "rotated-r", idToken: "rotated-i")
            try expect(success.wrote && success.access == "rotated-a", "credential refresh did not save")
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: authPath))) as! [String: Any]
            let savedTokens = saved["tokens"] as! [String: Any]
            try expect(saved["marker"] as? String == "client-change", "new unrelated auth document data was lost")
            try expect(savedTokens["account_id"] as? String == "fake-account", "unrelated token field was lost")
            try expect(savedTokens["access_token"] as? String == "rotated-a"
                       && savedTokens["refresh_token"] as? String == "rotated-r"
                       && savedTokens["id_token"] as? String == "rotated-i", "rotated auth fields were not saved")
            let permissions = try FileManager.default.attributesOfItem(atPath: authPath)[.posixPermissions] as! NSNumber
            try expect(permissions.intValue & 0o077 == 0, "auth file gained group/other permissions")

            let failedTarget = root.appendingPathComponent("directory-target").path
            try FileManager.default.createDirectory(atPath: failedTarget, withIntermediateDirectories: false)
            try Data("marker".utf8).write(to: URL(fileURLWithPath: failedTarget).appendingPathComponent("marker"))
            var writeFailed = false
            do { try AtomicJSONFile.replace(Data("new".utf8), at: failedTarget) }
            catch { writeFailed = true }
            try expect(writeFailed, "atomic credential write failure was swallowed")
            let tempFiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
                .filter { $0.hasSuffix(".tmp") }
            try expect(tempFiles.isEmpty, "failed write left a temporary credential file")

            // 更新检查：Release 版本号比较（v 前缀与 describe/dirty 尾巴剥离、逐段数值、短侧补 0、无法解析不提示）
            try expect(!UpdateCheck.isOutdated(local: "v1.0.1", remote: "v1.0.1"), "same release flagged outdated")
            try expect(UpdateCheck.isOutdated(local: "v1.0.0-1-g95952a1", remote: "v1.0.1"), "newer release not detected")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.1", remote: "v1.0.0"), "older release flagged outdated")
            try expect(UpdateCheck.isOutdated(local: "v1.9", remote: "v1.10"), "segments compared as numbers, not strings")
            try expect(!UpdateCheck.isOutdated(local: "v1.10", remote: "v1.9"), "segments compared as numbers, not strings")
            try expect(!UpdateCheck.isOutdated(local: "v1.2", remote: "v1.2.0"), "shorter version not zero-padded")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.0-dirty", remote: "v1.0.0"), "dirty suffix not stripped")
            try expect(UpdateCheck.isOutdated(local: "v1.0.0", remote: "v1.0.1-beta"), "prerelease suffix not stripped")
            try expect(!UpdateCheck.isOutdated(local: "unknown", remote: "v9.9.9"), "unknown local version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "v1.0.0", remote: "unknown"), "unknown remote version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "", remote: "v1.0.0"), "empty local version flagged outdated")
            try expect(!UpdateCheck.isOutdated(local: "abc", remote: "1.2"), "non-numeric local version flagged outdated")
            try expect(["v1..2", "v1.2.", "v1.+2", "12345"].allSatisfy { UpdateCheck.normalized($0) == nil },
                       "malformed version or numeric git hash treated as an installable version")

            // 更新检查与脚本都只认附件完整的 Release；最新空 Release 不遮挡最近可安装版本
            func releaseAssets(_ tag: String) -> [[String: Any]] {
                ["CodexUsage.zip", "CodexUsage.zip.sha256"].map { name in
                    ["name": name, "state": "uploaded", "size": 123,
                     "browser_download_url": "https://github.com/JUNX7764/Codexusage/releases/download/\(tag)/\(name)"]
                }
            }
            let completeRelease: [String: Any] = [
                "tag_name": "v1.0.8", "draft": false, "prerelease": false,
                "assets": releaseAssets("v1.0.8"),
            ]
            let emptyRelease: [String: Any] = [
                "tag_name": "v1.0.9", "draft": false, "prerelease": false, "assets": [],
            ]
            let zipOnlyRelease: [String: Any] = [
                "tag_name": "v1.0.10", "draft": false, "prerelease": false,
                "assets": [releaseAssets("v1.0.10")[0]],
            ]
            for (key, value) in [("state", "starter" as Any), ("size", 0 as Any),
                                 ("browser_download_url", "" as Any)] {
                var assets = releaseAssets("v1.0.9")
                assets[0][key] = value
                var incomplete = emptyRelease
                incomplete["assets"] = assets
                try expect(UpdateCheck.latestDownloadableTag(in: [incomplete, completeRelease]) == "v1.0.8",
                           "incomplete asset blocked a valid release")
            }
            try expect(UpdateCheck.latestDownloadableTag(in: [emptyRelease, completeRelease]) == "v1.0.8",
                       "empty latest release hid downloadable release")
            try expect(UpdateCheck.latestDownloadableTag(in: [zipOnlyRelease]) == nil,
                       "release without SHA256 accepted")
            try expect(UpdateCheck.latestDownloadableTag(in: [emptyRelease]) == nil,
                       "release without assets accepted")
            var prerelease = completeRelease
            prerelease["prerelease"] = true
            try expect(UpdateCheck.latestDownloadableTag(in: [prerelease, completeRelease]) == "v1.0.8",
                       "prerelease not skipped")

            try expect(UpdateCheck.displayNotes("  ") == "本版本暂未提供详细更新说明", "empty update notes")
            try expect(UpdateCheck.displayNotes("## 新增\n- **新功能**") == "新增\n• 新功能", "update notes formatting")
            var notedRelease = completeRelease; notedRelease["body"] = "测试说明"
            let selected = UpdateCheck.latestDownloadableRelease(in: [emptyRelease, notedRelease])
            try expect(selected?.tag == "v1.0.8" && selected?.notes == "测试说明", "notes must match downloadable release")
            try verifyPanelMaterials()

            // 第三方链接白名单：仅 http/https 允许打开
            try expect(Fmt.webURL("https://x.com/a") != nil && Fmt.webURL("http://aihot.news") != nil,
                       "http/https tibo link was rejected")
            try expect(Fmt.webURL("javascript:alert(1)") == nil && Fmt.webURL("file:///etc/passwd") == nil
                       && Fmt.webURL("") == nil,
                       "non-web tibo link scheme was accepted")

            // 面板卡片布局：默认、显隐、排序、持久化与损坏回退（独立 UserDefaults suite，不碰生产偏好）
            let layoutSuite = "CodexUsage-self-test-layout-\(UUID().uuidString)"
            let layoutStore = UserDefaults(suiteName: layoutSuite)!
            defer { layoutStore.removePersistentDomain(forName: layoutSuite) }
            try expect(PanelCardLayout.default.order == PanelCardID.allCases && PanelCardLayout.default.hidden.isEmpty,
                       "layout default order")
            try expect(PanelCardLayout.default.visibleOrder == PanelCardID.allCases, "layout default visibility")
            try expect(UsagePanelModel.responseMetricNote.contains("统计口径") && UsagePanelModel.responseMetricNote.contains("端到端口径"),
                       "response metric note text")
            var customLayout = PanelCardLayout.default
            customLayout.setVisible(false, for: .tools)
            try expect(!customLayout.isVisible(.tools) && !customLayout.visibleOrder.contains(.tools),
                       "hidden card excluded from visible order")
            try expect(customLayout.visibleOrder.count == PanelCardID.allCases.count - 1, "hidden count")
            customLayout.move(.tokens, direction: .up)
            try expect(customLayout.order.firstIndex(of: .tokens)! < customLayout.order.firstIndex(of: .tibo)!,
                       "move up swaps neighbor")
            for _ in PanelCardID.allCases { customLayout.move(.tokens, direction: .up) }
            try expect(customLayout.order.first == .tokens, "move up clamps at top")
            customLayout.move(.tokens, direction: .up)
            try expect(customLayout.order.first == .tokens, "move at top is a no-op")
            for _ in PanelCardID.allCases { customLayout.move(.tokens, direction: .down) }
            try expect(customLayout.order.last == .tokens, "move down clamps at bottom")
            customLayout.save(store: layoutStore)
            try expect(PanelCardLayout.load(store: layoutStore) == customLayout, "layout roundtrip")
            layoutStore.set(Data("not json".utf8), forKey: PanelCardLayout.defaultsKey)
            try expect(PanelCardLayout.load(store: layoutStore) == .default, "corrupt layout falls back to default")
            if let encoded = PanelCardLayout.default.encoded() {
                var payload = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
                payload["order"] = ["quota", "daily", "nonsense-id"]
                let unknownData = try JSONSerialization.data(withJSONObject: payload)
                try expect(PanelCardLayout.decoded(from: unknownData) == nil,
                           "unknown card id rejects layout")
                payload["order"] = ["daily"]
                let patched = PanelCardLayout.decoded(from: try JSONSerialization.data(withJSONObject: payload))
                try expect(patched?.order == [.tokens] + PanelCardID.allCases.filter { $0 != .tokens },
                           "legacy daily card must migrate before missing cards are appended")
                payload["order"] = ["daily", "cache", "tokens", "quota"]
                payload["hidden"] = ["tokens", "tools"]
                payload["collapsed"] = ["tokens", "response"]
                let merged = PanelCardLayout.decoded(from: try JSONSerialization.data(withJSONObject: payload))
                try expect(merged?.order.prefix(3) == [.cache, .tokens, .quota] && merged?.hidden == [.tools]
                           && merged?.collapsed == [.tokens, .response], "merged usage layout lost visibility, position or disclosure")
            } else {
                throw Failure(description: "layout encode failed")
            }

            // 每日读数即时随日期更新，零值可比较，缺失与今日不可比较。
            let base = DailyUsageComparison.reading(date: "2026-12-01", entry: .inferredZero, today: "2026-12-03")
            let current = DailyUsageComparison.reading(date: "2026-12-02", entry: .reported(120), today: "2026-12-03")
            let missingDaily = DailyUsageComparison.reading(date: "2026-11-30", entry: .missing, today: "2026-12-03")
            let today = DailyUsageComparison.reading(date: "2026-12-03", entry: .scanned(50), today: "2026-12-03")
            try expect(base.date == "2026-12-01" && current.date == "2026-12-02" && current.entry == .reported(120), "daily reading updates immediately")
            try expect(DailyUsageComparison.difference(from: base, to: current) == 120, "daily comparison supports zero baseline")
            try expect(DailyUsageComparison.difference(from: current, to: base) == -120, "daily comparison direction")
            try expect(DailyUsageComparison.difference(from: base, to: missingDaily) == nil && DailyUsageComparison.difference(from: base, to: today) == nil, "missing and today cannot be compared")

            // 视觉原语：柱顶圆角几何与单根额度槽归一化（纯坐标计算，不依赖视图）
            let dailyRect = NSRect(x: 0, y: 0, width: 6, height: 20)
            let dailyPath = PanelVisuals.dailyBarPath(in: dailyRect)
            try expect(dailyPath.bounds == dailyRect, "daily rounding preserves bounds")
            try expect(dailyPath.contains(NSPoint(x: 0.05, y: 10)) && !dailyPath.contains(NSPoint(x: 0.05, y: 0.05)),
                       "top corner rounded, bottom flush")
            let tinyPath = PanelVisuals.dailyBarPath(in: NSRect(x: 0, y: 0, width: 6, height: 0.4))
            try expect(tinyPath.bounds.maxY <= 0.4 + 0.0001, "short bar stays in bounds")
            let column = NSRect(x: 20, y: 0, width: 43, height: 58)
            let zeroTrack = PanelVisuals.capacityTrack(in: column, usedPercent: 0)
            try expect(zeroTrack.track.width == 12 && zeroTrack.track.midX == column.midX && zeroTrack.fill == nil,
                       "0% keeps centered track without fabricated fill")
            let halfTrack = PanelVisuals.capacityTrack(in: column, usedPercent: 50)
            try expect(abs(halfTrack.fill!.height / halfTrack.track.height - 0.5) < 0.0001,
                       "fill normalized to its own capacity")
            try expect(halfTrack.fill!.maxY == halfTrack.track.maxY && halfTrack.fill!.width == halfTrack.track.width,
                       "fill anchored at track bottom")
            let fullTrack = PanelVisuals.capacityTrack(in: column, usedPercent: 100)
            try expect(fullTrack.fill == fullTrack.track, "100% fills the slot")
            try expect(PanelVisuals.capacityTrack(in: column, usedPercent: 0.4).fill!.height < 1,
                       "tiny use is not inflated")
            try expect(PanelVisuals.capacityTrack(in: column, usedPercent: .nan).fill == nil, "nonfinite does not fill")
            try expect(PanelVisuals.dailySymbol == "chart.bar.fill" && PanelVisuals.historySymbol != PanelVisuals.dailySymbol,
                       "history and daily symbols differ")
            try expect(NSImage(systemSymbolName: PanelVisuals.historySymbol, accessibilityDescription: nil) != nil,
                       "history symbol exists on this runtime")

            // 悬停面板纯逻辑（Sources/PanelHover.swift）：inclusive 边界、桥区（只放宽
            // keep-open 不放宽打开）、转换 token 簿记、点击决策矩阵、偏好默认值
            let hoverIcon = NSRect(x: 100, y: 760, width: 40, height: 24)
            let hoverPanel = NSRect(x: 100, y: 400, width: 320, height: 340)
            let hoverGeo = PanelHoverGeometry(statusItemFrame: hoverIcon, panelFrames: [hoverPanel])
            try expect(!hoverIcon.contains(NSPoint(x: hoverIcon.maxX, y: hoverIcon.maxY)),
                       "对照：NSRect.contains 为半开（右/上边缘不在内）")
            try expect(PanelHoverGeometry.containsInclusive(hoverIcon, NSPoint(x: hoverIcon.maxX, y: hoverIcon.maxY)),
                       "inclusive 判定必须含右/上边缘像素（菜单栏图标常在边缘悬停/点击）")
            try expect(hoverGeo.containsStatusItem(NSPoint(x: hoverIcon.minX, y: hoverIcon.minY)),
                       "图标判定含左/下边缘")
            try expect(!hoverGeo.containsStatusItem(NSPoint(x: hoverIcon.maxX + 1, y: hoverIcon.midY)),
                       "图标判定不外扩")
            try expect(hoverGeo.containsPanel(NSPoint(x: hoverPanel.maxX, y: hoverPanel.maxY)),
                       "面板判定含右/上边缘")
            try expect(hoverGeo.isWithinHoverArea(NSPoint(x: hoverIcon.midX, y: hoverPanel.maxY + 4)),
                       "图标-面板桥区计入保持区")
            try expect(!hoverGeo.isWithinHoverArea(NSPoint(x: hoverIcon.midX, y: hoverPanel.maxY + 10)),
                       "桥区外不保持（面板桥 8pt 与图标桥 8pt 之间的死区）")
            try expect(!hoverGeo.isWithinHoverArea(NSPoint(x: 0, y: 0)), "远离区域不保持")
            let hoverGeoNoPanel = PanelHoverGeometry(statusItemFrame: hoverIcon, panelFrames: [])
            try expect(hoverGeoNoPanel.isWithinHoverArea(NSPoint(x: hoverIcon.minX - 5, y: hoverIcon.midY)),
                       "无面板时图标周围桥区仍保持")
            try expect(!hoverGeoNoPanel.isWithinHoverArea(NSPoint(x: hoverIcon.minX - 20, y: hoverIcon.midY)),
                       "无面板时远离图标不保持")
            try expect(PanelHoverGeometry(statusItemFrame: nil, panelFrames: []).isWithinHoverArea(NSPoint(x: 0, y: 0)) == false,
                       "无图标无面板时处处不保持")
            try expect(!hoverGeo.containsStatusItem(NSPoint(x: hoverPanel.midX, y: hoverPanel.midY))
                       && hoverGeo.isWithinHoverArea(NSPoint(x: hoverPanel.midX, y: hoverPanel.midY)),
                       "桥区判定不把面板内点误判为图标")

            var hoverIntent = PanelHoverIntent()
            let hoverToken1 = hoverIntent.begin(.show)
            try expect(hoverIntent.consume(hoverToken1), "首次触发应生效")
            try expect(!hoverIntent.consume(hoverToken1), "同 token 二次触发须被丢弃")
            let hoverToken2 = hoverIntent.begin(.hide)
            hoverIntent.cancel()
            try expect(!hoverIntent.consume(hoverToken2), "取消后的触发须被丢弃")
            let hoverToken3 = hoverIntent.begin(.show)
            _ = hoverIntent.begin(.hide)
            try expect(!hoverIntent.consume(hoverToken3), "被新转换顶替的旧 token 须失效")

            try expect(panelHoverClickOutcome(isShown: false, presentedByHover: false) == .present, "未打开点击=打开")
            try expect(panelHoverClickOutcome(isShown: true, presentedByHover: false) == .close, "普通常开点击=关闭")
            try expect(panelHoverClickOutcome(isShown: true, presentedByHover: true) == .pin, "hover 打开首次点击=固定常开")

            let hoverSuite = "CodexUsage-self-test-hover-\(UUID().uuidString)"
            let hoverStore = UserDefaults(suiteName: hoverSuite)!
            defer { hoverStore.removePersistentDomain(forName: hoverSuite) }
            try expect(PanelHoverPreference.load(from: hoverStore), "悬停偏好缺省必须为开")
            hoverStore.set(false, forKey: PanelHoverPreference.defaultsKey)
            try expect(!PanelHoverPreference.load(from: hoverStore), "悬停偏好写入后须如实读取")
            PanelHoverPreference.save(true, to: hoverStore)
            try expect(PanelHoverPreference.load(from: hoverStore), "悬停偏好 save 须写回")

            // 开机自启：偏好三态（缺省=未表达→默认开）与 LaunchAgent plist 模板契约
            let loginSuite = "CodexUsage-self-test-login-\(UUID().uuidString)"
            let loginStore = UserDefaults(suiteName: loginSuite)!
            defer { loginStore.removePersistentDomain(forName: loginSuite) }
            try expect(LaunchAtLoginPreference.explicitValue(from: loginStore) == nil, "自启偏好缺省=未表达（默认开生效）")
            LaunchAtLoginPreference.save(false, to: loginStore)
            try expect(LaunchAtLoginPreference.explicitValue(from: loginStore) == false, "显式关闭须如实读取（阻止默认开装回）")
            LaunchAtLoginPreference.save(true, to: loginStore)
            try expect(LaunchAtLoginPreference.explicitValue(from: loginStore) == true, "显式开启须如实读取")
            let loginPlist = AppDelegate.launchAgentPlistContent(label: "com.local.codex-usage",
                executablePath: "/tmp/fake/CodexUsage.app/Contents/MacOS/CodexUsage")
            let parsedLoginPlist = try PropertyListSerialization.propertyList(
                from: Data(loginPlist.utf8), options: [], format: nil) as? [String: Any]
            let parsedKeepAlive = parsedLoginPlist?["KeepAlive"] as? [String: Any]
            try expect(parsedLoginPlist?["Label"] as? String == "com.local.codex-usage"
                && parsedLoginPlist?["RunAtLoad"] as? Bool == true
                && (parsedLoginPlist?["ProgramArguments"] as? [String]) == ["/tmp/fake/CodexUsage.app/Contents/MacOS/CodexUsage"],
                "LaunchAgent plist 模板须携带 label、RunAtLoad 与可执行路径（update.sh 契约）")
            try expect(parsedKeepAlive?["SuccessfulExit"] as? Bool == false, "KeepAlive SuccessfulExit 限定仅异常退出复活")

            // ── Batch 1 稳定性与性能回归测试（全离线，使用临时目录与假凭据） ──
            do {
                // 1) Fmt 并发压力测试 + tokensAbbr 非有限/负数保护
                try expect(Fmt.tokensAbbr(.nan) == "--"
                           && Fmt.tokensAbbr(.infinity) == "--"
                           && Fmt.tokensAbbr(-.infinity) == "--"
                           && Fmt.tokensAbbr(-42) == "0",
                           "Fmt.tokensAbbr did not guard non-finite or negative values")
                var tool = UsagePanelModel.ToolEntry(name: "Tool", total: 0, input: nil, output: nil, status: .failed)
                try expect(tool.fraction(of: 100) == nil, "missing usage displayed as a 0% share")
                tool.total = 20
                try expect(tool.fraction(of: 100) == 0.2 && tool.fraction(of: 0) == nil
                           && tool.fraction(of: .infinity) == nil && tool.fraction(of: .nan) == nil
                           && Fmt.runRequests(ModelRunStats(requests: Double.greatestFiniteMagnitude)) == "—",
                           "unsafe tool share or request count")
                let expectedISO = Fmt.isoFrac.date(from: "2026-11-25T10:20:30.456Z")!
                let fmtFailed = OSAllocatedUnfairLock(initialState: false)
                DispatchQueue.concurrentPerform(iterations: 8) { _ in
                    for _ in 0..<200 {
                        let d1 = Fmt.parseDateValue("2026-11-25T10:20:30.456Z")
                        let d2 = Fmt.iso("2026-11-25T10:20:30Z")
                        let d3 = Fmt.parseDateValue("2026-11-25T10:20:30")
                        let s1 = Fmt.isoFracStamp(expectedISO)
                        let s2 = Fmt.isoStamp(expectedISO)
                        let s3 = Fmt.dayTime(expectedISO)
                        if d1 != expectedISO || d2 == nil || d3 == nil || s1.isEmpty || s2.isEmpty || s3.isEmpty {
                            fmtFailed.withLock { $0 = true }
                        }
                    }
                }
                try expect(!fmtFailed.withLock { $0 }, "concurrent Fmt formatting/parsing produced corrupt or nil result")

                // 2) streamZstd >256 KiB 尾块排空（154B 压缩帧解压 313,553B > 256 KiB 块大小）
                let bigZstFrame = Data(base64Encoded:
                    "KLUv/QRoxAAAYHsicGFkIjoiYSJ9CgIACvz2RT7IV+AIXAAAAAIAmv4gBzAVAAElAwCihA8RoG8YRHTkdbW6AiDkOnhU0aPg3nvHU+cgBimG51PZDE16Hnr3FdtH6unEdv6GFfJnkeTAbMLzsWuz4Zb2Aw0gkEyUDymDt4UCAOaJwwgAKNDvaNBFRuAJFo5XVAdjlQICFAJKUg==")!
                let bigZstRoot = root.path + "/zst-big-drain"
                try FileManager.default.createDirectory(atPath: bigZstRoot, withIntermediateDirectories: true)
                let bigZstPath = bigZstRoot + "/rollout-\(sesStamp(now))-bigdrain.jsonl.zst"
                try bigZstFrame.write(to: URL(fileURLWithPath: bigZstPath))
                var drainedBytes = 0
                let drainOK = TokenScanner.streamZstd(path: bigZstPath) { chunk in drainedBytes += chunk.count }
                try expect(drainOK && drainedBytes == 313_553,
                           "streamZstd failed to drain >256 KiB final chunk (ok=\(drainOK) bytes=\(drainedBytes))")
                let bigScan = TokenScanner.scan(root: bigZstRoot, statePath: root.path + "/zst-big-state.json", now: now)
                try expect(bigScan.thirty.total == 4322 && bigScan.thirty.files == 1,
                           "TokenScanner missed tail event in >256 KiB zstd frame (got \(bigScan.thirty.total))")

                // 3) TokenScanner v4→v5 迁移强制重建可读文件（恢复 timedOutput），并保留暂不可读文件旧总量
                let migRoot = root.path + "/v4-mig-root"
                try FileManager.default.createDirectory(atPath: migRoot, withIntermediateDirectories: true)
                let migReadable = migRoot + "/rollout-\(sesStamp(now))-readable.jsonl"
                let migUnreadable = migRoot + "/rollout-\(sesStamp(now))-unreadable.jsonl"
                try (runContext("gpt-6.1-mig", now) + runTaskStart(now)
                     + runRecord(now.addingTimeInterval(5), 500, 250, 0, 50)
                     + runCount(now.addingTimeInterval(5), 1000)).write(toFile: migReadable, atomically: true, encoding: .utf8)
                try (runContext("gpt-6.1-mig", now) + runTaskStart(now)
                     + runRecord(now.addingTimeInterval(4), 400, 200, 0, 40)
                     + runCount(now.addingTimeInterval(4), 800)).write(toFile: migUnreadable, atomically: true, encoding: .utf8)
                let seedStatePath = root.path + "/v4-seed-state.json"
                _ = TokenScanner.scan(root: migRoot, statePath: seedStatePath, now: now)
                let seedState = try JSONDecoder().decode(TokenScanner.State.self, from: Data(contentsOf: URL(fileURLWithPath: seedStatePath)))
                // 构造真实 v4 形态（version=4 且 recordDaysByModel 为 14 值布局）
                var v4State = seedState
                v4State.version = 4
                for (k, var entry) in v4State.files {
                    for (day, var models) in entry.recordDaysByModel {
                        for (m, vals) in models where vals.count == 15 {
                            models[m] = Array(vals.prefix(14))
                        }
                        entry.recordDaysByModel[day] = models
                    }
                    entry.needsRebuild = nil
                    v4State.files[k] = entry
                }
                let v4LegacyPath = root.path + "/v4-legacy.json"
                let v5TargetPath = root.path + "/v5-target.json"
                try JSONEncoder().encode(v4State).write(to: URL(fileURLWithPath: v4LegacyPath))
                try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: migUnreadable)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: migUnreadable) }
                let migRes1 = TokenScanner.scan(root: migRoot, statePath: v5TargetPath, now: now, legacyStatePath: v4LegacyPath)
                let migRun1 = migRes1.thirty.runs["gpt-6.1-mig"]
                // 可读文件重建后 timedOutput=50、sumDuration=5 → weightedTps == 10；不可读文件保留旧 total=801
                try expect(migRun1?.timedOutput == 50 && migRun1?.sumDuration == 5 && migRun1?.weightedTps == 10,
                           "v4->v5 migration did not rebuild readable file timedOutput (got \(String(describing: migRun1)))")
                try expect(migRes1.thirty.total == 1001 + 801,
                           "v4->v5 migration dropped unreadable file old total (got \(migRes1.thirty.total))")
                let savedV5 = try JSONDecoder().decode(TokenScanner.State.self, from: Data(contentsOf: URL(fileURLWithPath: v5TargetPath)))
                try expect(savedV5.files.values.contains(where: { $0.needsRebuild == nil })
                           && savedV5.files.values.contains(where: { $0.needsRebuild == true }),
                           "v4->v5 migration needsRebuild flags wrong after partial rebuild")
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: migUnreadable)
                let migRes2 = TokenScanner.scan(root: migRoot, statePath: v5TargetPath, now: now, legacyStatePath: v4LegacyPath)
                let migRun2 = migRes2.thirty.runs["gpt-6.1-mig"]
                try expect(migRun2?.timedOutput == 90 && migRun2?.sumDuration == 9,
                           "unreadable migrated file did not rebuild once readable (got \(String(describing: migRun2)))")

                // 4) ExternalTokenScanner：损坏 v6 不覆盖健康 v5，且从 v5 自动恢复 Hermes 历史
                let cLegacy = root.path + "/ext-corrupt-v5.json"
                let cV6 = root.path + "/ext-corrupt-v6.json"
                var healthyV5 = ExternalTokenScanner.State()
                healthyV5.hermes = ExternalTokenScanner.HermesState(
                    rows: ["r1": [100, 20]],
                    days: [extDayKey: [100, 20]],
                    daysByModel: [extDayKey: ["gpt-5.6-sol": [100, 20]]]
                )
                try JSONEncoder().encode(healthyV5).write(to: URL(fileURLWithPath: cLegacy))
                try Data("{corrupt json".utf8).write(to: URL(fileURLWithPath: cV6))
                try FileManager.default.setAttributes([.modificationDate: extBase.addingTimeInterval(60)], ofItemAtPath: cV6)
                let cRes = ExternalTokenScanner.scan(roots: [], hermesDB: nil, statePath: cV6,
                                                     now: extBase, legacyStatePath: cLegacy)
                let v5After = try JSONDecoder().decode(ExternalTokenScanner.State.self, from: Data(contentsOf: URL(fileURLWithPath: cLegacy)))
                let v6After = try JSONDecoder().decode(ExternalTokenScanner.State.self, from: Data(contentsOf: URL(fileURLWithPath: cV6)))
                try expect(cRes.thirty.total == 120 && v5After.hermes == healthyV5.hermes && v6After.hermes == healthyV5.hermes,
                           "corrupt v6 overwrote healthy v5 or failed to recover Hermes state")

                // 5) ExternalTokenScanner 空闲 5 分钟扫描零磁盘写入
                let idleRoot = root.path + "/ext-idle-root"
                try FileManager.default.createDirectory(atPath: idleRoot, withIntermediateDirectories: true)
                try (extLine("gpt-5.6-sol", extBase, inTok: 100, outTok: 10) + "\n")
                    .write(toFile: idleRoot + "/s.jsonl", atomically: true, encoding: .utf8)
                let idleV5 = root.path + "/ext-idle-v5.json"
                let idleV6 = root.path + "/ext-idle-v6.json"
                _ = ExternalTokenScanner.scan(roots: [idleRoot], hermesDB: nil, statePath: idleV6,
                                              now: extBase, legacyStatePath: idleV5)
                let v5Mtime1 = try FileManager.default.attributesOfItem(atPath: idleV5)[.modificationDate] as! Date
                let v6Mtime1 = try FileManager.default.attributesOfItem(atPath: idleV6)[.modificationDate] as! Date
                Thread.sleep(forTimeInterval: 0.02)
                _ = ExternalTokenScanner.scan(roots: [idleRoot], hermesDB: nil, statePath: idleV6,
                                              now: extBase.addingTimeInterval(300), legacyStatePath: idleV5)
                let v5Mtime2 = try FileManager.default.attributesOfItem(atPath: idleV5)[.modificationDate] as! Date
                let v6Mtime2 = try FileManager.default.attributesOfItem(atPath: idleV6)[.modificationDate] as! Date
                try expect(v5Mtime1 == v5Mtime2 && v6Mtime1 == v6Mtime2,
                           "idle 5-minute external scan rewrote state files unnecessarily")

                // 6) ExternalTokenScanner 畸形 <2 元素数组防护（不崩溃）
                let malformedExtPath = root.path + "/ext-malformed-arrays.json"
                let malformedJSON = """
                    {"files":{"/fake/a.jsonl":{"offset":10,"days":{"\(extDayKey)":[1]},"daysByModel":{"\(extDayKey)":{"gpt-5.6-sol":[]}}}},
                     "hermes":{"rows":{"k":[1]},"days":{"\(extDayKey)":[]},"daysByModel":{"\(extDayKey)":{"gpt-5.6-sol":[9]}}}}
                    """
                try Data(malformedJSON.utf8).write(to: URL(fileURLWithPath: malformedExtPath))
                let malScan = ExternalTokenScanner.scan(roots: [], hermesDB: nil, statePath: malformedExtPath, now: extBase)
                try expect(malScan.thirty.total == 0, "malformed <2-element arrays caused bad aggregation")
                var malFile = ExternalTokenScanner.FileState()
                malFile.days[extDayKey] = [99]
                malFile.daysByModel[extDayKey] = ["gpt-5.6-sol": []]
                ExternalTokenScanner.parseLine(extLine("gpt-5.6-sol", extBase, inTok: 12, outTok: 3),
                                               cutoffKey: "2000-01-01", into: &malFile)
                try expect(malFile.days[extDayKey] == [12, 3], "parseLine did not safely replace malformed <2 array")

                // 7) Hermes 毫秒 last_seen 归一化 + 含 '|' 列防键碰撞
                let hPipePath = root.path + "/hermes-pipe-ms.db"
                var hPipePtr: OpaquePointer?
                guard sqlite3_open_v2(hPipePath, &hPipePtr, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
                      let hPipe = hPipePtr else {
                    throw Failure(description: "hermes pipe fixture db failed")
                }
                defer { sqlite3_close(hPipe) }
                func pexec(_ sql: String) throws {
                    var err: UnsafeMutablePointer<CChar>?
                    guard sqlite3_exec(hPipe, sql, nil, nil, &err) == SQLITE_OK else {
                        let msg = err.map { String(cString: $0) } ?? "unknown"
                        sqlite3_free(err)
                        throw Failure(description: "hermes pipe exec failed: \(msg)")
                    }
                }
                try pexec("""
                    CREATE TABLE session_model_usage (
                        session_id TEXT, model TEXT, billing_provider TEXT, billing_base_url TEXT,
                        billing_mode TEXT, task TEXT, input_tokens INTEGER, output_tokens INTEGER,
                        cache_read_tokens INTEGER, cache_write_tokens INTEGER, last_seen REAL);
                    """)
                let msSeen = (extBase.timeIntervalSince1970 - 600) * 1000.0
                try pexec("INSERT INTO session_model_usage VALUES ('a|b', 'gpt-6.1-sol', 'p', 'u', 'm', 'c', 100, 10, 0, 0, \(msSeen));")
                try pexec("INSERT INTO session_model_usage VALUES ('a', 'gpt-6.1-sol', 'p', 'u', 'm', 'b|c', 200, 20, 0, 0, \(msSeen));")
                let hPipeRes = ExternalTokenScanner.scan(roots: [], hermesDB: hPipePath,
                                                         statePath: root.path + "/hermes-pipe-state.json", now: extBase)
                try expect(hPipeRes.today.input == 300 && hPipeRes.today.output == 30,
                           "hermes ms last_seen or pipe-delimited key collision failed (got \(hPipeRes.today.input)/\(hPipeRes.today.output))")

                // 8) Fetcher 请求头 ChatGPT-Account-ID、NSNull 回退、Tibo 过滤与 ETag 清除、token-hash 401 刷新
                let reqWithAcct = Fetcher.usageRequest(Fetcher.usageURL, token: "tok", accountID: "acct-42")
                let reqNoAcct = Fetcher.usageRequest(Fetcher.usageURL, token: "tok", accountID: "")
                try expect(reqWithAcct?.value(forHTTPHeaderField: "ChatGPT-Account-ID") == "acct-42"
                           && reqNoAcct?.value(forHTTPHeaderField: "ChatGPT-Account-ID") == nil,
                           "usageRequest ChatGPT-Account-ID header behavior wrong")
                let nsNullUsage = Fetcher.parseUsage([
                    "rate_limit": [
                        "primary_window": [
                            "limit_window_seconds": NSNull(),
                            "used_percent": 40,
                            "reset_at": NSNull(),
                            "resets_at": now.addingTimeInterval(1800).timeIntervalSince1970
                        ],
                        "secondary_window": [
                            "limit_window_seconds": 604800,
                            "used_percent": 50,
                            "reset_at": NSNull(),
                            "reset_after_seconds": NSNull(),
                            "reset_after": 3600
                        ]
                    ],
                    "usage": ["limits": [["window": "5h", "used": 120, "limit": 100]]]
                ], now: now, email: nil)
                try expect(nsNullUsage.fiveHour?.usedPercent == 100
                           && nsNullUsage.sevenDay?.usedPercent == 50
                           && nsNullUsage.sevenDay?.reset != nil,
                           "NSNull fallback or over-limit clamping in parseUsage failed")
                let nsNullCards = Fetcher.parseResetCards([
                    "credits": NSNull(),
                    "reset_credits": [[
                        "id": "c1", "status": "available", "reset_type": "codex_rate_limits",
                        "expires_at": NSNull(), "expiresAt": now.addingTimeInterval(3600).timeIntervalSince1970
                    ]]
                ], now: now)
                try expect(nsNullCards.cards?.count == 1 && nsNullCards.error == nil,
                           "NSNull fallback in parseResetCards failed")
                let tiboSanitize = Fetcher.parseTiboResets([
                    "events": [
                        ["id": "badlink", "type": "direct_reset", "status": " confirmed ", "title": " 已确认 ",
                         "posts": [["url": "javascript:alert(1)"]], "url": "https://aihot.news/codex-reset"],
                        ["id": "cancelled", "type": "direct_reset", "status": "cancelled", "title": "已取消",
                         "createdAt": "2026-11-25T10:00:00.000+08:00"]
                    ]
                ])
                try expect(tiboSanitize.events?.count == 2
                           && tiboSanitize.events?[0].link == "https://aihot.news/codex-reset"
                           && tiboSanitize.events?[0].title == "已确认",
                           "parseTiboResets did not trim or reject non-web postLink")
                let tiboCancelRows = TiboDisplay.rows([tiboSanitize.events![1]], now: now)
                try expect(tiboCancelRows.count == 1 && tiboCancelRows[0].confirmed == false
                           && tiboCancelRows[0].text == "暂无等待生效的重置",
                           "TiboDisplay misclassified unknown/cancelled status as confirmed")

                // Fetcher Tibo ETag 清除 & 无 ETag 时 304 不返回 unchanged
                let mockFetcherConfig = URLSessionConfiguration.ephemeral
                mockFetcherConfig.protocolClasses = [FetcherFixtureProtocol.self]
                var acceptedETag: String?
                func runTiboMock(accept: Bool = true, _ fn: @escaping FetcherFixtureProtocol.Handler) -> TiboFetchOutcome {
                    FetcherFixtureProtocol.handler = fn
                    let response = FixtureResponse<TiboFetchOutcome>()
                    Fetcher.fetchTiboResets(etag: acceptedETag, configuration: mockFetcherConfig) { response.resolve($0) }
                    let out = response.wait() ?? .failure("timeout")
                    if accept, case .fresh(_, _, let etag) = out { acceptedETag = etag }
                    return out
                }
                if case .failure = runTiboMock({ _ in (304, [:], Data()) }) {} else {
                    throw Failure(description: "304 without prior ETag was treated as unchanged")
                }
                if case .fresh = runTiboMock({ req in
                    guard req.value(forHTTPHeaderField: "Accept-Encoding")?.contains("gzip") == true,
                          req.value(forHTTPHeaderField: "Authorization") == nil else { return (406, [:], Data()) }
                    return (200, ["ETag": "\"e1\""], Data("{\"events\":[]}".utf8))
                }) {} else {
                    throw Failure(description: "anonymous Tibo request with gzip and ETag failed")
                }
                if case .fresh = runTiboMock(accept: false, { _ in (200, ["ETag": "\"sleep\""], Data("{\"events\":[]}".utf8)) }) {} else {
                    throw Failure(description: "discarded Tibo snapshot fixture failed")
                }
                if case .unchanged = runTiboMock({ req in
                    (req.value(forHTTPHeaderField: "If-None-Match") == "\"e1\"" ? 304 : 500, [:], Data())
                }) {} else {
                    throw Failure(description: "304 with prior ETag did not return unchanged")
                }
                if case .fresh = runTiboMock({ _ in (200, [:], Data("{\"events\":[]}".utf8)) }) {} else {
                    throw Failure(description: "200 omitting ETag failed")
                }
                if case .failure = runTiboMock({ req in
                    (req.value(forHTTPHeaderField: "If-None-Match") == nil ? 304 : 500, [:], Data())
                }) {} else {
                    throw Failure(description: "200 without ETag did not clear cached ETag")
                }

                // Fetcher 401 token-hash 刷新成功 & 刷新失败填充双窗口 error
                let hashAuthPath = root.path + "/token-hash-auth.json"
                let hashDoc: [String: Any] = ["tokens": ["access_token": "opaque-old-\(UUID().uuidString)", "refresh_token": "rt-opaque"]]
                try JSONSerialization.data(withJSONObject: hashDoc).write(to: URL(fileURLWithPath: hashAuthPath))
                guard let hashSnap = CodexAuth.load(at: hashAuthPath) else {
                    throw Failure(description: "token-hash auth failed to load")
                }
                try expect(CodexAuth.identity(hashSnap)?.hasPrefix("token-hash:") == true, "expected token-hash identity")
                let newOpaqueToken = "opaque-new-\(UUID().uuidString)"
                FetcherFixtureProtocol.handler = { req in
                    if req.url?.absoluteString == Fetcher.refreshURL {
                        return (200, [:], Data("{\"access_token\":\"\(newOpaqueToken)\",\"refresh_token\":\"rt-new\"}".utf8))
                    }
                    if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(newOpaqueToken)" {
                        return (200, [:], Data("{\"rate_limit\":{\"primary_window\":{\"used_percent\":12,\"limit_window_seconds\":18000},\"secondary_window\":{\"used_percent\":34,\"limit_window_seconds\":604800}}}".utf8))
                    }
                    return (401, [:], Data())
                }
                let qResponse = FixtureResponse<QuotaData>()
                Fetcher.fetchQuota(auth: hashSnap, store: CodexAuthFileStore(path: hashAuthPath), configuration: mockFetcherConfig) {
                    qResponse.resolve($0)
                }
                guard let qOut = qResponse.wait() else { throw Failure(description: "401 fixture timed out") }
                try expect(qOut.error == nil && qOut.fiveHour?.usedPercent == 12 && qOut.sevenDay?.usedPercent == 34,
                           "token-hash 401 refresh failed (error=\(qOut.error ?? "nil"))")

                // 401 刷新失败（无 refresh_token）须同时填充 fiveHourError/sevenDayError
                let noRtAuthPath = root.path + "/no-rt-auth.json"
                try JSONSerialization.data(withJSONObject: ["tokens": ["access_token": "opaque-nort-\(UUID().uuidString)"]])
                    .write(to: URL(fileURLWithPath: noRtAuthPath))
                let noRtSnap = CodexAuth.load(at: noRtAuthPath)!
                FetcherFixtureProtocol.handler = { _ in (401, [:], Data()) }
                let failResponse = FixtureResponse<QuotaData>()
                Fetcher.fetchQuota(auth: noRtSnap, store: CodexAuthFileStore(path: noRtAuthPath), configuration: mockFetcherConfig) {
                    failResponse.resolve($0)
                }
                guard let failOut = failResponse.wait() else { throw Failure(description: "401 fixture timed out") }
                try expect(failOut.error != nil && failOut.fiveHourError == failOut.error && failOut.sevenDayError == failOut.error,
                           "401 refresh failure did not populate fiveHourError and sevenDayError")

                // 9) AtomicJSONFile 模式归一化（0o400 -> 0o600）+ CodexAuth 空串/apikey 处理
                let roFile = root.path + "/readonly-mode.json"
                try Data("{}".utf8).write(to: URL(fileURLWithPath: roFile))
                try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: roFile)
                try AtomicJSONFile.replace(Data("{\"ok\":true}".utf8), at: roFile)
                let normPerms = (try FileManager.default.attributesOfItem(atPath: roFile)[.posixPermissions] as! NSNumber).intValue
                try expect(normPerms == 0o600, "AtomicJSONFile did not normalize 0o400 to 0o600 (got \(String(normPerms, radix: 8)))")

                let emptyModeAuth = root.path + "/empty-mode-auth.json"
                try Data("{\"auth_mode\":\"\",\"OPENAI_API_KEY\":\"sk-test\"}".utf8).write(to: URL(fileURLWithPath: emptyModeAuth))
                try expect(CodexAuth.usesAPIKey(at: emptyModeAuth), "empty auth_mode blocked OPENAI_API_KEY fallback")
                let apiKeyWithTokens = root.path + "/apikey-with-tokens.json"
                try Data("{\"auth_mode\":\"apikey\",\"tokens\":{\"access_token\":\"stale\"}}".utf8).write(to: URL(fileURLWithPath: apiKeyWithTokens))
                try expect(CodexAuth.load(at: apiKeyWithTokens) == nil, "CodexAuth.load loaded stale tokens in explicit apikey mode")
                let emptySubID = try jwt(["sub": ""])
                let realAccessJWT = try jwt(["sub": "u-real", "https://api.openai.com/auth": ["chatgpt_account_id": "acct-real"]])
                let emptyCoalesce = CodexAuth.Snapshot(tokens: CodexAuth.Tokens(
                    accessToken: realAccessJWT, refreshToken: nil, idToken: emptySubID, email: nil, accountID: ""))
                try expect(CodexAuth.identity(emptyCoalesce) == "account:u-real|acct-real",
                           "CodexAuth.identity did not treat empty strings as missing")
            }

            // 账号切换：托管账号存储、App 内登录协议与回调监听（仅 loopback）、
            // 托管账号续期不触碰 ~/.codex/auth.json、菜单行模型、账号代次。全部用临时目录与假凭据。
            do {
                @Sendable func accountTokens(_ idToken: String, _ access: String, _ refresh: String) -> CodexAuth.Tokens {
                    CodexAuth.Tokens(accessToken: access, refreshToken: refresh, idToken: idToken,
                                     email: CodexAuth.jwtEmail(idToken),
                                     accountID: CodexAuth.chatgptAccountID(idToken: idToken, accessToken: nil))
                }
                let idA = try jwt(["sub": "user-a", "email": "a@example.invalid",
                                   "https://api.openai.com/auth": ["chatgpt_account_id": "acct-a"]])
                let idB = try jwt(["sub": "user-b", "email": "b@example.invalid",
                                   "https://api.openai.com/auth": ["chatgpt_account_id": "acct-b"]])
                let idC = try jwt(["sub": "user-c", "email": "c@example.invalid",
                                   "https://api.openai.com/auth": ["chatgpt_account_id": "acct-c"]])
                let identityA = "account:user-a|acct-a"

                // 1) 存储：空存储跟随 Codex CLI；稳定身份入库；文件 0600 且不含用户标识/邮箱明文
                let accountsPath = root.appendingPathComponent("managed/accounts-v1.json").path
                let store = ManagedAccountStore(path: accountsPath)
                try expect(store.all.isEmpty && store.knownAccountCount == 0 && store.activeSource == .cli, "new account store must follow Codex CLI")
                guard let accountA = try store.upsert(tokens: accountTokens(idA, "a-1", "r-1"), now: now) else {
                    throw Failure(description: "stable identity was not accepted by the account store")
                }
                try expect(store.knownAccountCount == 1 && accountA.identity == identityA && accountA.key == ManagedAccountStore.key(forIdentity: identityA)
                           && accountA.key.count == 16 && !accountA.needsReauth, "managed account key or identity wrong")
                try ConcurrencyRegression.rotation(root: root, tokens: accountA.tokens)
                let unstable = try store.upsert(tokens: CodexAuth.Tokens(accessToken: "opaque", refreshToken: "r", idToken: nil,
                                                                        email: nil, accountID: nil))
                try expect(unstable == nil, "identity without a stable subject or workspace was stored")
                try expect(ManagedAccountStore(path: accountsPath).all == [accountA], "managed account did not round-trip")
                let storedPermissions = try FileManager.default.attributesOfItem(atPath: accountsPath)[.posixPermissions] as! NSNumber
                let directoryPermissions = try FileManager.default.attributesOfItem(
                    atPath: (accountsPath as NSString).deletingLastPathComponent)[.posixPermissions] as! NSNumber
                try expect(storedPermissions.intValue == 0o600 && directoryPermissions.intValue & 0o077 == 0,
                       "managed account file or directory is not owner-only")
                let backupExcluded = (try? URL(fileURLWithPath: accountsPath)
                    .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true
                try expect(backupExcluded, "managed account file is not excluded from backups")
                let rawStore = String(data: try Data(contentsOf: URL(fileURLWithPath: accountsPath)), encoding: .utf8) ?? ""
                // account_id 是请求头必需的凭据字段，照常落盘；用户标识与邮箱只存在于 JWT 内，不得出现明文
                try expect(!rawStore.contains("user-a") && !rawStore.contains("a@example.invalid"),
                       "account identity leaked into the store file")

                // 2) 选择与移除：选择落盘；指向不存在的账号被忽略；移除当前账号回落 Codex CLI
                guard let accountB = try store.upsert(tokens: accountTokens(idB, "b-1", "r-b"), now: now.addingTimeInterval(60)) else {
                    throw Failure(description: "second managed account was not stored")
                }
                try expect(store.setActive(.managed(accountB.key)), "failed to select an existing account")
                try expect(store.activeSource == .managed(accountB.key)
                           && ManagedAccountStore(path: accountsPath).activeSource == .managed(accountB.key),
                       "selected account was not persisted")
                store.setActive(.managed("missing"))
                try expect(store.activeSource == .managed(accountB.key), "missing managed account was selected")
                try expect(store.remove(key: accountB.key) && store.activeSource == .cli && !store.remove(key: accountB.key),
                       "removing the selected account must fall back to Codex CLI")

                let readOnly = ManagedAccountStore(path: accountsPath, writer: { _, _ in
                    throw NSError(domain: "CodexUsage.SelfTest", code: 1)
                })
                try expect(!readOnly.setActive(.managed(accountA.key)), "failed switch reported success")
                try expect(readOnly.activeSource == .cli, "failed switch changed the active account")
                try expect(!readOnly.remove(key: accountA.key) && readOnly.all == [accountA],
                           "failed removal changed the account list")

                let addPath = root.appendingPathComponent("managed/add-select.json").path
                let addAndSelect = ManagedAccountStore(path: addPath)
                let added = try addAndSelect.upsert(tokens: accountA.tokens, activate: true)
                let selected = ManagedAccountStore(path: addPath)
                try expect(added?.key == accountA.key && selected.activeSource == .managed(accountA.key) && selected.all.count == 1,
                           "add and select must succeed together")
                let diagnostic = selected.activeForDiagnostics()
                try expect(diagnostic.source == .managed(accountA.key) && diagnostic.store is ManagedAccountHandle
                           && diagnostic.snapshot.map { CodexAuth.sameAuth($0.tokens, accountA.tokens) } == true,
                           "diagnostics must follow the selected managed account")
                // 3) 重新登录：同身份覆盖凭据、保留添加时间、清除失效标记
                store.handle(key: accountA.key).refreshRejectedPermanently(expected: accountA.tokens)
                try expect(store.account(key: accountA.key)?.needsReauth == true, "rejected refresh was not recorded")
                guard let relogin = try store.upsert(tokens: accountTokens(idA, "a-2", "r-2"), now: now.addingTimeInterval(120)) else {
                    throw Failure(description: "re-login was not stored")
                }
                try expect(relogin.key == accountA.key && relogin.addedAt == accountA.addedAt && !relogin.needsReauth
                           && relogin.tokens.accessToken == "a-2", "re-login must replace credentials in place")
                store.handle(key: accountA.key).refreshRejectedPermanently(expected: accountA.tokens)
                try expect(store.account(key: accountA.key)?.needsReauth == false,
                           "stale invalid_grant must not invalidate re-login credentials")
                store.handle(key: accountA.key).refreshRejectedPermanently(expected: relogin.tokens)
                try expect(store.account(key: accountA.key)?.needsReauth == true,
                           "invalid_grant for current credentials must mark re-login required")
                _ = try store.upsert(tokens: relogin.tokens)

                // 4) 菜单行：Codex CLI 行固定第一；与 CLI 同身份的托管账号不单列；摘要取 5 小时/7 天剩余
                let cliSnapshot = CodexAuth.Snapshot(tokens: accountTokens(idA, "cli-access", "cli-refresh"))
                guard let accountC = try store.upsert(tokens: accountTokens(idC, "c-1", "r-c"), now: now.addingTimeInterval(300)) else {
                    throw Failure(description: "third managed account was not stored")
                }
                var summaryQuota = QuotaData()
                summaryQuota.fiveHour = QuotaWindow(usedPercent: 88, reset: now + 8_100)
                summaryQuota.sevenDay = QuotaWindow(usedPercent: 55, reset: now + 453_600)
                summaryQuota.resetCredits = 0
                summaryQuota.planType = "plus"
                var live = UsageData()
                live.fiveHour = QuotaWindow(usedPercent: 10, reset: nil)
                live.sevenDay = QuotaWindow(usedPercent: 90, reset: nil)
                let rows = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: store.all,
                                                     summaries: [accountC.key: AccountSummary(summaryQuota, now: now)],
                                                     active: .cli, live: AccountSummary(current: live), now: now)
                try expect(rows.map(\.title) == ["a@example.invalid", "c@example.invalid"]
                           && rows[0].tag == "CLI" && rows[0].isCurrent && rows[0].remaining5h == 90 && rows[0].remaining7d == 10
                           && rows[0].status == .ok, "Codex CLI row must come first with the panel's live values")
                try expect(rows[1].source == .managed(accountC.key) && rows[1].tag == nil && !rows[1].isCurrent
                           && rows[1].remaining5h == 12 && rows[1].remaining7d == 45 && rows[1].status == .ok,
                       "managed row must show its background summary")
                // 菜单打开时，对每个窗口分别判断是否已到重置时间，不能把上一轮报成当前余量。
                var resetting = live
                resetting.fiveHour?.reset = now
                resetting.sevenDay = QuotaWindow(usedPercent: 100, reset: now + 60)
                var background = summaryQuota
                background.sevenDay?.reset = now - 1
                let resetRows = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: [accountC],
                    summaries: [accountC.key: AccountSummary(background, now: now - 10)],
                    active: .cli, live: AccountSummary(current: resetting), now: now)
                for (row, expected) in zip(resetRows, ["5h 待确认 · 7d 0%", "5h 12% · 7d 待确认"]) {
                    try expect(AccountMenuLayout.plainSummary(row) == expected
                               && AccountMenuLayout.summary(row, highlighted: false).string == expected
                               && AccountMenuLayout.summary(row, highlighted: true).string == expected,
                               "account switcher displayed an expired percentage or hid a valid window")
                }
                try expect(resetRows[0].accessibilityTitle.contains("5 小时已到重置时间，等待确认")
                           && resetRows[0].accessibilityTitle.contains("7 天剩余 0%")
                           && !resetRows[1].accessibilityTitle.contains("45%")
                           && resetRows[1].background?.reset7d == now - 1,
                           "account switcher accessibility or background reset state was lost")
                let overview = QuotaOverview.build(rows: rows, live: [], liveCount: 2, now: now)
                try expect(overview.count == 2 && overview[0].cardsText == "重置卡 2 张"
                           && overview[1].cardsText == "重置卡 0 张"
                           && overview[1].quotas.compactMap(\.pace) == [0.45, 0.75],
                           "account card count or 5h/7d pace used the wrong account/window")
                let stale = QuotaOverview.build(rows: rows, live: [], liveCount: nil, now: now + 601)
                let expiredRows = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: [accountC],
                    summaries: [accountC.key: AccountSummary(summaryQuota, now: now)], active: .cli,
                    live: AccountSummary(current: live), liveStale: (true, false, false), now: now + 601)
                try expect(AccountMenuLayout.summary(expiredRows[0], highlighted: false).string == "5h 已过期 · 7d 10%"
                           && AccountMenuLayout.summary(expiredRows[1], highlighted: true).string == "5h 已过期 · 7d 已过期"
                           && expiredRows[0].accessibilityTitle.contains("5 小时额度已过期")
                           && !expiredRows[1].accessibilityTitle.contains("%")
                           && expiredRows[1].background?.remaining5h == 12,
                           "menu or accessibility announced stale data, or lost a fresh window or retained snapshot")
                let pendingRows = QuotaOverview.build(rows: rows, live: [], liveCount: 1, now: now) { _ in true }
                try expect(pendingRows[1].cardsText == "重置卡 未知" && pendingRows[0].cardsText == "重置卡 1 张",
                           "pending redemption must not expose a stale card count")
                var otherWorkspace = accountC
                otherWorkspace.tokens.email = cliSnapshot.tokens.email
                let sameEmail = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false,
                    managed: [otherWorkspace], summaries: [:], active: .cli, live: AccountSummary(current: live))
                try expect(sameEmail.count == 2 && sameEmail[0].title.hasSuffix("ct-a") && sameEmail[1].title.hasSuffix("ct-c"),
                           "same email in two workspaces needs distinct labels")
                try expect(QuotaOverview.resetText(now - 1, now: now) == "等待重置确认",
                           "an expired reset deadline should be marked pending")
                let nextMinute = QuotaOverview.resetPresentation(now + 1, now: now)
                let oneHour = QuotaOverview.resetPresentation(now + 3_600, now: now)
                let far = QuotaOverview.resetPresentation(now + 3_601, now: now)
                let expired = QuotaOverview.resetPresentation(now, now: now)
                try expect(nextMinute?.text.hasPrefix("1 分钟后重置 · ") == true
                           && oneHour?.text.hasPrefix("1 小时后重置 · ") == true && oneHour?.phase == .approaching
                           && oneHour?.text.hasSuffix(Fmt.time(now + 3_600)) == true
                           && far?.phase == .scheduled && expired?.phase == .elapsed
                           && QuotaOverview.resetPresentation(now + 30, now: now, fresh: false)?.phase == .scheduled
                           && QuotaOverview.resetPresentation(nil, now: now) == nil,
                           "reset presentation did not preserve scheduled, approaching, elapsed and missing states")
                try expect(overview[1].quotas.map(\.kind) == [.fiveHour, .sevenDay],
                           "account overview lost its quota window kinds")
                try checkQuotaDots(.fiveHour, count: 4)
                try checkQuotaDots(.sevenDay, count: 6)
                try checkQuotaDots(.fiveHour, count: 4, pace: 0.2, firstHidden: true)
                try checkQuotaDots(.fiveHour, count: 4, pace: 0.21, firstHidden: true)
                try checkQuotaDots(.fiveHour, count: 4, pace: 0.25)
                try checkQuotaDots(.fiveHour, count: 4, muted: true)
                try checkQuotaDots(nil, count: 0)
                try checkEmberQuotaBars()
                try PanelMotion.$simplified.withValue(true) {
                    let layer = CALayer()
                    PanelMotion.animate(layer, "opacity", from: 0, to: 1, duration: PanelMotion.travel, key: "test")
                    try expect(!PanelMotion.enabled && PanelMotion.contrast && PanelMotion.opaque &&
                               layer.animationKeys()?.isEmpty != false, "accessibility must suppress transitions")
                }
                let bridge = QuotaCycleUIState()
                let history = QuotaCyclePreviewFixture.make(count: 3)
                bridge.browser.update(history.state.closed)
                let early = bridge.browser.records[0], late = bridge.browser.records[1]
                try expect(QuotaCycleHistoryView.comparisonText(base: early, target: late).contains("已用 −19 个百分点")
                           && QuotaCycleHistoryView.comparisonText(base: late, target: early).contains("已用 +19 个百分点"),
                           "quota history must compare used percentages")
                bridge.baseline = early.id
                bridge.hover = late.id
                bridge.browser.update([])
                bridge.reconcile()
                try expect(bridge.baseline == nil && bridge.hover == nil, "invalid cycle selections survived refresh")
                let five = UsagePanelModel.Quota(title: "5 小时窗口", resetText: "", remaining: 19, notices: [], pace: 0.45)
                var waiting = five
                waiting.resetPresentation = expired
                var noData = five
                noData.remaining = nil
                var failed = five
                failed.notices = [.init(text: "数据已过期", level: .warning)]
                try expect(QuotaOverview.comparison(for: waiting) == nil
                           && QuotaOverview.comparison(for: failed) == nil
                           && QuotaOverview.comparison(for: noData) == nil,
                           "quota pace comparison used an unavailable value")
                let day: TimeInterval = 86_400
                func detail(_ kind: QuotaPace, _ used: Double, _ untilReset: Double,
                            fresh: Bool = true) -> String? {
                    guard let allowance = kind.allowance(usedPercent: used) else { return nil }
                    let quota = UsagePanelModel.Quota(title: "", resetText: "", remaining: Fmt.remaining(used),
                        notices: [], pace: kind.fraction(reset: now + untilReset, now: now, fresh: fresh),
                        allowance: allowance)
                    return QuotaOverview.comparison(for: quota)?.detail
                }
                try expect(detail(.sevenDay, 4, 7 * day - 6_167) == "还可用 6 天 17 小时 · 超前消耗 3%"
                           && detail(.sevenDay, 4, 0.96 * 7 * day) == "还可用 6 天 17 小时 · 进度正常"
                           && detail(.sevenDay, 13, 0.65 * 7 * day) == "还可用 6 天 2 小时 · 节余 22%"
                           && detail(.fiveHour, 6, 0.55 * 18_000) == "还可用 4 小时 42 分 · 节余 39%"
                           && detail(.fiveHour, 60, 9_000) == "还可用 2 小时 · 超前消耗 10%"
                           && detail(.fiveHour, 50, 9_000) == "还可用 2 小时 30 分 · 进度正常"
                           && detail(.fiveHour, 99.75, 9_000) == "还可用 不足 1 分钟 · 超前消耗 50%"
                           && detail(.sevenDay, 100, 0.50 * 7 * day) == "本轮额度已用完 · 超前消耗 50%"
                           && detail(.sevenDay, 0, 7 * day - 60) == "还可用 7 天 · 进度正常",
                           "quota time must reflect the remaining budget and comparison with the current pace marker")
                try expect(detail(.fiveHour, 30, 9_000, fresh: false) == nil
                           && detail(.sevenDay, 20, 0) == nil
                           && detail(.sevenDay, 20, 7 * day + 1) == nil
                           && detail(.fiveHour, .nan, 300) == nil
                           && stale[1].quotas.allSatisfy({ QuotaOverview.comparison(for: $0)?.detail == nil })
                           && overview[1].quotas.allSatisfy({ QuotaOverview.comparison(for: $0)?.detail != nil }),
                           "quota comparisons must reject stale and invalid data across accounts")
                try expect(stale[0].cardsText == "重置卡 未知" && stale[1].cardsText == "重置卡 未知"
                           && stale[1].quotas.compactMap(\.pace).isEmpty && stale[1].statusText != nil,
                           "old quotas must not drive pace or imply zero credits")
                for kind in [QuotaPace.fiveHour, .sevenDay] {
                    for reset in [nil, now, now - 1, now + 604_801] as [Date?] {
                        try expect(kind.fraction(reset: reset, now: now, fresh: true) == nil,
                                   "invalid reset produced a marker")
                    }
                    try expect(kind.fraction(reset: now + 600, now: now, fresh: false) == nil,
                               "a stale window produced a marker")
                }
                let managedActive = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: [accountC],
                    summaries: ["cli": AccountSummary(summaryQuota, cliIdentity: identityA)], active: .managed(accountC.key), live: AccountSummary(current: live), now: now)
                try expect(managedActive.map(\.title) == ["a@example.invalid", "c@example.invalid"]
                           && managedActive[0].isCurrent == false && managedActive[0].remaining7d == 45
                           && managedActive[1].isCurrent && managedActive[1].remaining5h == 90,
                       "managed account selection must move the live values to its row")
                let changedCLI = AccountSwitcherRows.build(cliSnapshot: accountB.snapshot, cliUsesAPIKey: false, managed: [accountC],
                    summaries: ["cli": AccountSummary(summaryQuota, cliIdentity: identityA)],
                    active: .managed(accountC.key), live: AccountSummary(current: UsageData()))
                try expect(changedCLI[0].status == .loading && changedCLI[0].remaining7d == nil && changedCLI[0].background == nil
                           && changedCLI[1].status == .loading, "new account displayed stale or empty quota as loaded")
                // 与 CLI 同身份的托管账号是当前账号时仍单列（带勾选），否则菜单里没有当前行
                let sameIdentity = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: [accountA, accountC],
                    summaries: [:], active: .managed(accountA.key), live: AccountSummary(current: live))
                try expect(sameIdentity.map(\.source) == [.cli, .managed(accountA.key), .managed(accountC.key)]
                           && sameIdentity[1].isCurrent && !sameIdentity[0].isCurrent && sameIdentity[0].status == .loading,
                       "selected managed account must stay listed even when Codex CLI logs into the same account")
                let deduplicated = QuotaOverview.build(rows: sameIdentity, live: [], liveCount: 1, now: now)
                try expect(deduplicated.map(\.source) == [.managed(accountA.key), .managed(accountC.key)],
                           "the overview must show only one row for the same account")
                try expect(QuotaOverview.build(rows: [rows[0]], live: [], liveCount: 0, now: now).isEmpty,
                           "one account should not repeat the header")
                let signedOut = AccountSwitcherRows.build(cliSnapshot: nil, cliUsesAPIKey: false, managed: [], summaries: [:], active: .cli,
                                                          live: AccountSummary(current: UsageData()))
                let apiKey = AccountSwitcherRows.build(cliSnapshot: nil, cliUsesAPIKey: true, managed: [], summaries: [:], active: .cli,
                                                       live: AccountSummary(current: UsageData()))
                try expect(signedOut[0].title == "未登录 Codex" && signedOut[0].status == .unavailable
                           && apiKey[0].title == "API Key 登录" && apiKey[0].status == .unavailable,
                       "Codex CLI row must explain a missing or API-key login")
                try expect(AccountMenuLayout.plainSummary(rows[0]) == "5h 90% · 7d 10%"
                           && AccountMenuLayout.plainSummary(AccountRowModel(source: .cli, title: "t", tag: nil, isCurrent: true,
                               remaining5h: nil, remaining7d: 7, status: .ok)) == "7d 7%",
                       "summary text must list only the applicable windows")
                let longTitle = String(repeating: "very.long.email", count: 6) + "@example.invalid"
                let metrics = AccountMenuMetrics.current
                let wideRow = AccountRowModel(source: .managed("k"), title: longTitle, tag: nil,
                                              isCurrent: false, remaining5h: 100, remaining7d: 100, status: .ok)
                let wideContent = AccountMenuLayout.contentWidth(for: [wideRow], metrics: metrics)
                let wideTitle = AccountMenuLayout.attributedTitle(wideRow, contentWidth: wideContent, highlighted: false)
                let wideStyle = wideTitle.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
                try expect(AccountMenuLayout.truncated(longTitle, to: 80, attributes: [.font: AccountMenuLayout.titleFont]).hasSuffix("…")
                           && wideContent == AccountMenuLayout.maxWidth - metrics.titleX - metrics.trailingInset
                           && wideStyle?.tabStops.first?.location == wideContent
                           && wideStyle?.tabStops.first?.alignment == .right
                           && wideTitle.string.hasPrefix("very.long.email") && wideTitle.string.contains("…\t")
                           && wideTitle.string.hasSuffix("5h 100% · 7d 100%"),
                       "over-long account title must truncate inside the maximum menu width")
                try expect(metrics.rowHeight >= 16 && metrics.titleX == metrics.textInset + metrics.stateColumn,
                       "native menu metrics were not measured")

                // 其它时长的额度窗口（实测 Free 套餐：30 天窗口、secondary_window 为 null）
                let freeQuota = Fetcher.parseUsage(["plan_type": "free", "rate_limit": [
                    "primary_window": ["used_percent": 0, "limit_window_seconds": 2_592_000, "reset_after_seconds": 2_592_000],
                    "secondary_window": NSNull()
                ]], now: now, email: "free@example.invalid")
                try expect(freeQuota.error == nil && freeQuota.fiveHourError == nil && freeQuota.sevenDayError == nil
                           && freeQuota.fiveHour == nil && freeQuota.sevenDay == nil
                           && freeQuota.fiveHourNotApplicable && !freeQuota.fiveHourUnavailable && !freeQuota.sevenDayUnavailable
                           && freeQuota.otherWindow?.seconds == 2_592_000 && freeQuota.otherWindow?.usedPercent == 0
                           && freeQuota.otherWindow?.title == "30 天窗口" && freeQuota.otherWindow?.barLabel == "30D"
                           && freeQuota.otherWindow?.rowLabel == "30d" && freeQuota.otherWindow?.reset != nil,
                           "a plan whose only window is not 5h/7d must not be reported as a parse failure")
                let other: [String: Any] = ["used_percent": 10, "limit_window_seconds": 2_592_000]
                let previousSeven = QuotaMerge.sevenDay(freeQuota, old: previousWindow, oldLastOK: now, now: now)
                try expect(previousSeven.0 == nil && previousSeven.1 == nil, "plan change kept a stale 7d window")
                for invalid in [0.0, -1.0, 1e100] {
                    let parsed = Fetcher.parseUsage(["rate_limit": ["primary_window": [
                        "used_percent": 10.0, "limit_window_seconds": invalid]]], now: now, email: nil)
                    try expect(parsed.error != nil && parsed.otherWindow == nil, "invalid duration treated as a quota")
                }
                for extra: Any in [other, ["used_percent": -1, "limit_window_seconds": 7200], "invalid"] as [Any] {
                    let parsed = Fetcher.parseUsage(["rate_limit": [
                        "primary_window": other, "secondary_window": extra]], now: now, email: nil)
                    try expect(parsed.error != nil && parsed.otherWindow == nil, "ambiguous quota silently picked one window")
                }
                // 已有已知窗口时未知时长仍按未知报错；已知窗口自身损坏时不被其它窗口兜底掩盖
                try expect(badDuration.fiveHour == nil && badDuration.fiveHourError != nil && badDuration.otherWindow == nil,
                           "unknown window duration next to a known window must stay an error")
                let brokenKnown = Fetcher.parseUsage(["rate_limit": [
                    "primary_window": ["used_percent": "bad", "limit_window_seconds": 18_000],
                    "secondary_window": ["used_percent": 30, "limit_window_seconds": 2_592_000]
                ]], now: now, email: nil)
                try expect(brokenKnown.error != nil && brokenKnown.otherWindow == nil,
                           "a malformed known window must not be masked by an unknown one")
                try expect(OtherQuotaWindow(seconds: 3_600, usedPercent: 1, reset: nil).barLabel == "1H"
                           && OtherQuotaWindow(seconds: 5_400, usedPercent: 1, reset: nil).title == "90 分钟窗口"
                           && OtherQuotaWindow(seconds: 12_345, usedPercent: 1, reset: nil).barLabel == "12345S"
                           && OtherQuotaWindow(seconds: 0, usedPercent: 1, reset: nil).barLabel == "额度",
                           "other-window labels must follow the duration")
                var freeSummaryQuota = QuotaData()
                freeSummaryQuota.otherWindow = OtherQuotaWindow(seconds: 2_592_000, usedPercent: 12, reset: nil)
                let freeRows = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: [], summaries: [:],
                                                         active: .cli, live: AccountSummary(freeSummaryQuota))
                try expect(freeRows.count == 1 && freeRows[0].status == .ok && freeRows[0].otherLabel == "30d"
                           && freeRows[0].otherRemaining == 88 && AccountMenuLayout.plainSummary(freeRows[0]) == "30d 88%"
                           && freeRows[0].accessibilityTitle.contains("30d 剩余 88%"),
                           "account row must show the plan's own window")
                freeSummaryQuota.otherWindow?.reset = now
                let expiredFree = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: [], summaries: [:],
                    active: .cli, live: AccountSummary(freeSummaryQuota), now: now)[0]
                try expect(AccountMenuLayout.plainSummary(expiredFree) == "30d 待确认"
                           && expiredFree.accessibilityTitle.contains("30d 已到重置时间，等待确认"),
                           "account switcher reported the previous 30d balance")

                // 5) 托管账号 401 续期：轮换只写进托管存储，~/.codex/auth.json 夹具逐字节不变
                let cliAuthPath = root.appendingPathComponent("switch-auth.json").path
                let cliDocument = try JSONSerialization.data(withJSONObject: authDocument("cli-a", "cli-r", "cli-i", "untouched"))
                try cliDocument.write(to: URL(fileURLWithPath: cliAuthPath))
                let mock = URLSessionConfiguration.ephemeral
                mock.protocolClasses = [FetcherFixtureProtocol.self]
                let usageBody = Data("{\"rate_limit\":{\"primary_window\":{\"used_percent\":12,\"limit_window_seconds\":18000},\"secondary_window\":{\"used_percent\":34,\"limit_window_seconds\":604800}}}".utf8)
                func fetchQuota(_ snapshot: CodexAuth.Snapshot?, store: CredentialStore) -> QuotaData {
                    let response = FixtureResponse<QuotaData>()
                    Fetcher.fetchQuota(auth: snapshot, store: store, configuration: mock) { response.resolve($0) }
                    return response.wait() ?? QuotaData(error: "fixture timeout")
                }
                let rotationCount = OSAllocatedUnfairLock(initialState: 0)
                FetcherFixtureProtocol.handler = { request in
                    if request.url?.absoluteString == Fetcher.refreshURL {
                        rotationCount.withLock { $0 += 1 }
                        return (200, [:], Data("{\"access_token\":\"a-3\",\"refresh_token\":\"r-3\"}".utf8))
                    }
                    return request.value(forHTTPHeaderField: "Authorization") == "Bearer a-3" ? (200, [:], usageBody) : (401, [:], Data())
                }
                let beforeRotation = store.account(key: accountA.key)!.snapshot
                // 模拟用卡后补刷新与原请求重叠。只允许一次续期，两个读请求均须取得新额度。
                let concurrentReads = DispatchGroup()
                let responses = OSAllocatedUnfairLock(initialState: [QuotaData]())
                for _ in 0..<2 {
                    concurrentReads.enter()
                    Fetcher.fetchQuota(auth: beforeRotation, store: store.handle(key: accountA.key), configuration: mock) { value in
                        responses.withLock { $0.append(value) }
                        concurrentReads.leave()
                    }
                }
                let finished = concurrentReads.wait(timeout: .now() + 5) == .success
                let quotaResponses = responses.withLock { $0 }
                guard finished, rotationCount.withLock({ $0 }) == 1,
                      quotaResponses.count == 2, quotaResponses.allSatisfy({ $0.error == nil && $0.sevenDay?.usedPercent == 34 }),
                      let rotatedResult = quotaResponses.first(where: { $0.credentialEvidence?.rotatedByRequest == true }) else {
                    throw Failure(description: "overlapping 401 requests lost a successful response or attempted duplicate rotation")
                }
                try expect(rotatedResult.error == nil && rotatedResult.fiveHour?.usedPercent == 12 && rotatedResult.sevenDay?.usedPercent == 34,
                       "managed account 401 refresh failed (error=\(rotatedResult.error ?? "nil"))")
                let rotated = store.account(key: accountA.key)
                try expect(rotated?.tokens.accessToken == "a-3" && rotated?.tokens.refreshToken == "r-3" && rotated?.identity == identityA
                           && rotated?.needsReauth == false, "rotation was not stored for the managed account")
                let rotatedSnapshot = rotated!.snapshot
                try expect(rotatedResult.acceptsBackgroundCredentials(captured: beforeRotation, current: rotatedSnapshot),
                           "background summary rejected its own successful credential rotation")
                var changedAfterRotation = rotatedSnapshot
                changedAfterRotation.tokens.accessToken = "replacement-after-response"
                try expect(!rotatedResult.acceptsBackgroundCredentials(captured: beforeRotation, current: changedAfterRotation)
                           && !rotatedResult.acceptsBackgroundCredentials(captured: rotatedSnapshot, current: rotatedSnapshot)
                           && !rotatedResult.acceptsBackgroundCredentials(captured: beforeRotation, current: beforeRotation),
                           "background summary accepted replacement or mismatched request credentials")
                var unstableOld = beforeRotation
                unstableOld.tokens.idToken = nil; unstableOld.tokens.accountID = nil
                var unstableNew = rotatedSnapshot
                unstableNew.tokens.idToken = nil; unstableNew.tokens.accountID = nil
                var unstableResult = QuotaData()
                unstableResult.credentialEvidence = .init(requested: unstableOld.tokens, used: unstableNew.tokens, rotatedByRequest: true)
                try expect(!unstableResult.acceptsBackgroundCredentials(captured: unstableOld, current: unstableNew),
                           "background summary accepted rotation without a stable account identity")
                let unchangedResult = fetchQuota(rotatedSnapshot, store: store.handle(key: accountA.key))
                try expect(unchangedResult.acceptsBackgroundCredentials(captured: rotatedSnapshot, current: rotatedSnapshot),
                           "unchanged background credentials were rejected")
                // 在 401 返回前由另一来源更新同身份凭据：即使后续 GET 使用了新凭据，也不能冒认本次续期。
                let otherStore = ManagedAccountStore(path: root.appendingPathComponent("managed/external-rotation.json").path)
                let otherAccount = try otherStore.upsert(tokens: accountTokens(idB, "before-other", "before-refresh"))!
                let otherSnapshot = otherAccount.snapshot
                FetcherFixtureProtocol.handler = { request in
                    if request.value(forHTTPHeaderField: "Authorization") == "Bearer before-other" {
                        _ = try? otherStore.upsert(tokens: accountTokens(idB, "after-other", "after-refresh"))
                        return (401, [:], Data())
                    }
                    return (200, [:], usageBody)
                }
                let otherResult = fetchQuota(otherSnapshot, store: otherStore.handle(key: otherAccount.key))
                let otherCurrent = otherStore.account(key: otherAccount.key)!.snapshot
                try expect(otherResult.error == nil && !otherResult.acceptsBackgroundCredentials(captured: otherSnapshot, current: otherCurrent),
                           "background summary accepted credentials rotated by another source")
                let cliDocumentAfter = try Data(contentsOf: URL(fileURLWithPath: cliAuthPath))
                try expect(cliDocumentAfter == cliDocument, "managed account refresh touched the Codex CLI auth file")
                let wrongOwnerPath = root.appendingPathComponent("managed/rotation-identity.json")
                let wrongOwnerStore = ManagedAccountStore(path: wrongOwnerPath.path)
                let original = try wrongOwnerStore.upsert(tokens: accountTokens(idB, "old-b", "refresh-b"))!
                let before = try Data(contentsOf: wrongOwnerPath)
                FetcherFixtureProtocol.handler = { request in
                    if request.url?.absoluteString == Fetcher.refreshURL {
                        return (200, [:], Data("{\"access_token\":\"new-a\",\"id_token\":\"\(idA)\"}".utf8))
                    }
                    return (401, [:], Data())
                }
                let mismatch = fetchQuota(original.snapshot, store: wrongOwnerStore.handle(key: original.key))
                let after = try Data(contentsOf: wrongOwnerPath)
                try expect(mismatch.error?.contains("账号不一致") == true && before == after
                           && wrongOwnerStore.all == [original], "mismatched rotation changed stored credentials")
                var newWorkspace = original.tokens
                newWorkspace.idToken = try jwt(["sub": "user-b", "https://api.openai.com/auth": ["chatgpt_account_id": "acct-a"]])
                var replaced = original.tokens
                replaced.accessToken = idB
                var differentUser = replaced
                differentUser.accessToken = try jwt(["sub": "user-a", "https://api.openai.com/auth": ["chatgpt_account_id": "acct-b"]])
                try expect(!CodexAuth.rotationMatches(original.tokens, newWorkspace)
                           && !CodexAuth.rotationMatches(replaced, differentUser)
                           && CodexAuth.rotationMatches(original.tokens, replaced),
                           "a retained id_token or account_id masked conflicting renewal claims")

                // 6) 续期被服务端明确拒绝 → 标记需重新登录；额度报错换成可操作的提示
                FetcherFixtureProtocol.handler = { request in
                    if request.url?.absoluteString == Fetcher.refreshURL {
                        return (400, [:], Data("{\"error\":\"invalid_grant\"}".utf8))
                    }
                    return (401, [:], Data())
                }
                let rejectedResult = fetchQuota(store.account(key: accountC.key)?.snapshot, store: store.handle(key: accountC.key))
                try expect(rejectedResult.error != nil && store.account(key: accountC.key)?.needsReauth == true,
                       "invalid_grant must mark the managed account as needing re-login")
                let needsReauthRows = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: store.all,
                                                                summaries: [:], active: .cli, live: AccountSummary(current: live))
                try expect(needsReauthRows.last?.status == .needsReauth, "re-login row must show the needs-reauth state")
                try expect(Fetcher.refreshRejectedPermanently(status: 400, data: Data("{\"error\":\"invalid_grant\"}".utf8))
                           && Fetcher.refreshRejectedPermanently(status: 403, data: Data("{\"error\":\"invalid_grant\"}".utf8))
                           && !Fetcher.refreshRejectedPermanently(status: 400, data: Data("{\"error\":\"other\"}".utf8))
                           && !Fetcher.refreshRejectedPermanently(status: 500, data: Data("{\"error\":\"invalid_grant\"}".utf8))
                           && !Fetcher.refreshRejectedPermanently(status: 200, data: Data())
                           && !Fetcher.refreshRejectedPermanently(status: 400, data: nil),
                       "refresh rejection classification wrong")

                // 7) 授权码换 token：email 与 workspace 取自 id_token
                FetcherFixtureProtocol.handler = { _ in (200, [:], Data("{\"access_token\":\"x\",\"refresh_token\":\"y\",\"id_token\":\"\(idC)\"}".utf8)) }
                let exchangeResponse = FixtureResponse<(CodexAuth.Tokens?, String?)>()
                let exchangeRequest = AccountLogin.exchangeRequest(code: "c-1", pending: AccountLogin.Pending(verifier: "v", state: "s", port: 1457),
                                                                  clientID: Fetcher.clientID)
                Fetcher.exchangeLoginCode(exchangeRequest, configuration: mock) { exchangeResponse.resolve(($0, $1)) }
                guard let (exchangedTokens, exchangeError) = exchangeResponse.wait() else {
                    throw Failure(description: "login exchange fixture timed out")
                }
                try expect(exchangeError == nil && exchangedTokens?.accessToken == "x" && exchangedTokens?.refreshToken == "y"
                           && exchangedTokens?.email == "c@example.invalid" && exchangedTokens?.accountID == "acct-c",
                       "login token exchange did not derive email and workspace from the id_token")

                // 8) 登录协议：PKCE（RFC 7636 测试向量）、authorize 参数、回调判定、换 token 请求
                guard let verifier = AccountLogin.randomBase64URL(count: 32) else { throw Failure(description: "random generator failed") }
                try expect(verifier.count == 43 && AccountLogin.challenge(for: verifier).count == 43
                           && AccountLogin.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
                       "PKCE S256 challenge wrong")
                let pending = AccountLogin.Pending(verifier: verifier, state: "st-123", port: 1457)
                guard let authorizeURL = pending.authorizeURL(clientID: "app_test"),
                      let authorizeQuery = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?.queryItems else {
                    throw Failure(description: "authorize URL could not be built")
                }
                func query(_ items: [URLQueryItem], _ name: String) -> String? { items.first { $0.name == name }?.value }
                try expect(authorizeURL.absoluteString.hasPrefix(AccountLogin.authorizeEndpoint + "?")
                           && query(authorizeQuery, "redirect_uri") == "http://127.0.0.1:1457/auth/callback"
                           && query(authorizeQuery, "code_challenge") == AccountLogin.challenge(for: verifier)
                           && query(authorizeQuery, "code_challenge_method") == "S256" && query(authorizeQuery, "state") == "st-123"
                           && query(authorizeQuery, "scope")?.contains("offline_access") == true
                           && query(authorizeQuery, "client_id") == "app_test" && query(authorizeQuery, "response_type") == "code",
                       "authorize URL is missing required parameters")
                let callbackQuery = AccountLogin.callbackTarget(requestLine: "GET /auth/callback?code=abc%2Bdef&state=st-123 HTTP/1.1")
                try expect(callbackQuery?.path == "/auth/callback" && query(callbackQuery?.query ?? [], "code") == "abc+def"
                           && AccountLogin.callbackTarget(requestLine: "POST /auth/callback HTTP/1.1") == nil,
                       "callback request line not parsed")
                let validCallback = [URLQueryItem(name: "state", value: "st-123"), URLQueryItem(name: "code", value: "c-1")]
                try expect(AccountLogin.evaluate(path: "/auth/callback", query: validCallback, state: "st-123") == .code("c-1")
                           && AccountLogin.evaluate(path: "/auth/callback", query: validCallback, state: "other") == .ignore
                           && AccountLogin.evaluate(path: "/auth/callback", query: [URLQueryItem(name: "state", value: "st-123")], state: "st-123") == .ignore
                           && AccountLogin.evaluate(path: "/favicon.ico", query: validCallback, state: "st-123") == .ignore,
                       "callback must be ignored unless state and code match")
                try expect(AccountLogin.evaluate(path: "/auth/callback", query: [URLQueryItem(name: "error", value: "access_denied")],
                                                 state: "st-123") == .denied("access_denied"), "authorization error not surfaced")
                guard let tokenRequest = AccountLogin.exchangeRequest(code: "c+1", pending: pending, clientID: "app_test"),
                      let tokenBody = tokenRequest.httpBody else { throw Failure(description: "token request could not be built") }
                let tokenForm = String(data: tokenBody, encoding: .utf8) ?? ""
                try expect(tokenRequest.httpMethod == "POST" && tokenRequest.url?.absoluteString == Fetcher.refreshURL
                           && tokenForm.components(separatedBy: "&").sorted() == [
                               "client_id=app%5Ftest", "code=c%2B1",
                               "code_verifier=\(verifier.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? verifier)",
                               "grant_type=authorization%5Fcode",
                               "redirect_uri=http%3A%2F%2F127%2E0%2E0%2E1%3A1457%2Fauth%2Fcallback"].sorted(),
                       "token exchange request malformed")

                // 9) 存储保护：更新版本写的文件只读；损坏文件按空处理；写盘失败不留下半截状态
                let futurePath = root.appendingPathComponent("accounts-future.json").path
                let futureData = Data("{\"schema\":2,\"active\":\"cli\",\"accounts\":[]}".utf8)
                try futureData.write(to: URL(fileURLWithPath: futurePath))
                let future = ManagedAccountStore(path: futurePath)
                var newerFormatRejected = false
                do { _ = try future.upsert(tokens: accountTokens(idB, "b", "r")) } catch ManagedAccountStore.StoreError.newerFormat { newerFormatRejected = true }
                let futureDataAfter = try Data(contentsOf: URL(fileURLWithPath: futurePath))
                try expect(future.all.isEmpty && future.knownAccountCount == nil && future.activeSource == .cli && newerFormatRejected && futureDataAfter == futureData,
                       "store written by a newer version must stay read-only")
                let corruptPath = root.appendingPathComponent("accounts-corrupt.json").path
                try Data("{not json".utf8).write(to: URL(fileURLWithPath: corruptPath))
                let corrupt = ManagedAccountStore(path: corruptPath)
                try expect(corrupt.knownAccountCount == nil,
                       "unreadable managed account list must suppress local fill")
                try expect(corrupt.all.isEmpty && corrupt.activeSource == .cli,
                       "corrupt store must behave as empty")
                var rejected = false
                do { _ = try corrupt.upsert(tokens: accountA.tokens, activate: true) }
                catch ManagedAccountStore.StoreError.unreadable { rejected = true }
                let kept = try Data(contentsOf: URL(fileURLWithPath: corruptPath))
                try expect(rejected && corrupt.loginBlocker == .unreadable && kept == Data("{not json".utf8),
                           "new login overwrote a damaged account file")
                let inconsistentPath = root.appendingPathComponent("accounts-inconsistent.json")
                try Data(rawStore.replacingOccurrences(of: accountA.key, with: "different-key").utf8).write(to: inconsistentPath)
                let inconsistent = ManagedAccountStore(path: inconsistentPath.path)
                try expect(inconsistent.knownAccountCount == nil && inconsistent.loginBlocker == .unreadable,
                           "inconsistent account identity was loaded")
                let failing = ManagedAccountStore(path: accountsPath, writer: { _, _ in
                    throw NSError(domain: "CodexUsage.SelfTest", code: 1)
                })
                var writeFailed = false
                do { _ = try failing.upsert(tokens: accountTokens(idB, "b-9", "r-9"), activate: true) } catch { writeFailed = true }
                try expect(writeFailed && failing.activeSource == .cli && !failing.all.contains { $0.identity == "account:user-b|acct-b" }
                           && ManagedAccountStore(path: accountsPath).all.count == 2,
                       "failed store write must not leave a half-added account")

                // 10) 端到端（仅 loopback）：端口被占则回退；state 不符的请求被拒且不打断登录；
                //     真实回调经换 token 请求带回与浏览器所见一致的 PKCE；回调与超时都只生效一次
                func pump(_ seconds: TimeInterval, _ done: () -> Bool) -> Bool {
                    let deadline = Date().addingTimeInterval(seconds)
                    while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                    return done()
                }
                func requestLoopback(_ url: URL) -> (Int, String) {
                    let result = FixtureResponse<(Int, String)>()
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 5
                    URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, _ in
                        result.resolve(((response as? HTTPURLResponse)?.statusCode ?? 0,
                                        String(data: data ?? Data(), encoding: .utf8) ?? ""))
                    }.resume()
                    return result.wait(seconds: 8) ?? (0, "")
                }
                let ready = DispatchSemaphore(value: 0)
                let blockerParameters = NWParameters.tcp
                blockerParameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
                let blocker = try NWListener(using: blockerParameters)
                blocker.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
                blocker.newConnectionHandler = { $0.cancel() }
                blocker.start(queue: DispatchQueue(label: "CodexUsage-self-test.blocker"))
                defer { blocker.cancel() }
                guard ready.wait(timeout: .now() + 3) == .success, let blockedPort = blocker.port?.rawValue else {
                    throw Failure(description: "could not occupy a loopback port for the fallback check")
                }
                var opened: URL?
                var tokenExchangeRequest: URLRequest?
                var loginCalls = 0
                var loginResult: Result<CodexAuth.Tokens, AccountLogin.Failure>?
                AccountLoginFlow.start(clientID: Fetcher.clientID, ports: [blockedPort, 0], timeout: 8,
                                       exchange: { request, completion in
                    tokenExchangeRequest = request
                    completion(accountTokens(idC, "new-access", "new-refresh"), nil)
                }, openBrowser: { opened = $0; return true }) { loginCalls += 1; loginResult = $0 }
                guard pump(4, { opened != nil }), let opened, loginCalls == 0 else {
                    throw Failure(description: "login flow did not reach the browser step")
                }
                let openedQuery = URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let redirect = query(openedQuery, "redirect_uri") ?? ""
                guard var callback = URLComponents(string: redirect), let loginPort = callback.port,
                      loginPort != blockedPort else { throw Failure(description: "login listener did not fall back from the occupied port") }
                callback.queryItems = [URLQueryItem(name: "state", value: "bogus"), URLQueryItem(name: "code", value: "evil")]
                let bogus = requestLoopback(callback.url!)
                try expect(bogus.0 == 400 && loginCalls == 0, "callback with a wrong state must be rejected without ending the login")
                let shownChallenge = query(openedQuery, "code_challenge") ?? ""
                callback.queryItems = [URLQueryItem(name: "state", value: query(openedQuery, "state") ?? ""),
                                       URLQueryItem(name: "code", value: "the-code")]
                let accepted = requestLoopback(callback.url!)
                try expect(accepted.0 == 200 && accepted.1.contains("已收到授权") && !accepted.1.contains("登录成功") && pump(4, { loginCalls > 0 }) && loginCalls == 1,
                       "valid callback was not accepted")
                guard let tokenExchangeRequest, let exchangeBody = tokenExchangeRequest.httpBody else {
                    throw Failure(description: "login callback did not produce a token exchange request")
                }
                let exchangeForm = String(data: exchangeBody, encoding: .utf8) ?? ""
                let sentVerifier = exchangeForm.components(separatedBy: "&").first { $0.hasPrefix("code_verifier=") }
                    .flatMap { String($0.dropFirst("code_verifier=".count)).removingPercentEncoding } ?? ""
                try expect(sentVerifier.count == 43 && AccountLogin.challenge(for: sentVerifier) == shownChallenge
                           && exchangeForm.contains("code=the%2Dcode") && exchangeForm.contains("redirect_uri=http%3A%2F%2F127%2E0%2E0%2E1%3A\(loginPort)%2Fauth%2Fcallback"),
                       "token exchange must carry the PKCE verifier and redirect shown to the browser")
                guard case .success(let loginTokens)? = loginResult, loginTokens.accessToken == "new-access" else {
                    throw Failure(description: "login flow did not deliver the exchanged tokens")
                }
                _ = pump(0.3, { loginCalls > 1 })
                try expect(loginCalls == 1, "login completion fired more than once")

                var timeoutResult: Result<CodexAuth.Tokens, AccountLogin.Failure>?
                var timeoutCalls = 0
                AccountLoginFlow.start(clientID: Fetcher.clientID, ports: [0], timeout: 0.3,
                                       exchange: { _, completion in completion(nil, "unexpected exchange") },
                                       openBrowser: { _ in true }) { timeoutCalls += 1; timeoutResult = $0 }
                guard pump(4, { timeoutCalls > 0 }) else { throw Failure(description: "login timeout never fired") }
                guard case .failure(.timedOut)? = timeoutResult else { throw Failure(description: "login timeout was not reported") }
                var browserResult: Result<CodexAuth.Tokens, AccountLogin.Failure>?
                AccountLoginFlow.start(clientID: Fetcher.clientID, ports: [0], timeout: 5,
                                       exchange: { _, completion in completion(nil, "unexpected exchange") },
                                       openBrowser: { _ in false }) { browserResult = $0 }
                guard pump(4, { browserResult != nil }) else { throw Failure(description: "browser failure never surfaced") }
                guard case .failure(.browserUnavailable)? = browserResult else { throw Failure(description: "browser failure was not reported") }

                // 监听器结束即释放：既不被自身回调持有，也不留下连接
                weak var weakListener: AccountLoginListener?
                var listenerFinished = false
                autoreleasepool {
                    let owned = AccountLoginListener(state: "st", onReady: { _ in }, onFinish: { _ in listenerFinished = true })
                    weakListener = owned
                    owned.start(ports: [0])
                    _ = pump(2, { false })
                    owned.cancel()
                    _ = pump(2, { listenerFinished })
                }
                try expect(listenerFinished && weakListener == nil, "login listener outlived its completion")

                // 11) 账号切换只推进一次代次；旧代次的迟到响应被拒绝
                var currentIdentity: String? = "account:a"
                var generation = 3
                try expect(AccountIsolation.reconcile(identity: "account:b", current: &currentIdentity, generation: &generation)
                           && currentIdentity == "account:b" && generation == 4, "account switch must advance the generation")
                try expect(!AccountIsolation.reconcile(identity: "account:b", current: &currentIdentity, generation: &generation)
                           && generation == 4, "repeated reconciliation must not advance the generation again")
                try expect(!AccountIsolation.accepts(capturedGeneration: 3, currentGeneration: generation,
                                                    capturedIdentity: "account:a", currentIdentity: currentIdentity),
                       "late response from the previous account was accepted")
                try expect(AccountIsolation.reconcile(identity: "account:b", current: &currentIdentity,
                                                       generation: &generation, sourceChanged: true)
                           && generation == 5 && !AccountIsolation.accepts(capturedGeneration: 4, currentGeneration: generation,
                                capturedIdentity: "account:b", currentIdentity: currentIdentity),
                           "same-account source switch accepted stale cards or official usage")
                try expect(AccountSource(encoded: AccountSource.managed("k1").encoded) == .managed("k1")
                           && AccountSource(encoded: "managed:") == .cli && AccountSource(encoded: "garbage") == .cli
                           && AccountSource.cli.summaryKey == "cli" && AccountSource.managed("k1").summaryKey == "k1",
                       "account source encoding round-trip failed")
            }

            // Batch 2 UI/Updater/Accessibility 离线回归：
            // 1) UpdateCheck.latestDownloadableRelease 按语义版本选最高，不因旧分支后发补丁降级
            do {
                let newerCreatedOldPatch: [String: Any] = ["tag_name": "v1.4.2", "draft": false, "prerelease": false, "body": "patch", "assets": releaseAssets("v1.4.2")]
                let higherSemver: [String: Any] = ["tag_name": "v1.5.0", "draft": false, "prerelease": false, "body": "minor", "assets": releaseAssets("v1.5.0")]
                let chosen = UpdateCheck.latestDownloadableRelease(in: [newerCreatedOldPatch, higherSemver])
                try expect(chosen?.tag == "v1.5.0" && chosen?.notes == "minor",
                           "latestDownloadableRelease did not pick highest semver (got \(chosen?.tag ?? "nil"))")

                // 2) UpdateProgressController.parsePhase 锚定匹配与无 v 前缀标签
                let noVDownload = UpdateProgressController.parsePhase(log: "==> 1/5 查找\n==> 下载 1.2.3（https://example.com）", progress: String(repeating: "#", count: 600) + " 42.5%\r")
                try expect(noVDownload?.phase == .downloading && noVDownload?.fraction == 42.5,
                           "parsePhase did not handle non-v tag or tail percentage")
                try expect(UpdateProgressController.parsePhase(log: "==> 下载 v2.0.1", progress: "150%")?.fraction == nil,
                           "progress outside the display range was accepted")
                let bareNoise = UpdateProgressController.parsePhase(log: "downloaded 4/5 chunks\n3/5 done\n2/5 ok", progress: nil)
                try expect(bareNoise == nil, "parsePhase falsely matched unanchored 4/5 noise")
                let anchoredInstall = UpdateProgressController.parsePhase(log: "==> 1/5 开始\n==> 下载 1.2.3\n==> 4/5 停止并切换版本", progress: nil)
                try expect(anchoredInstall?.phase == .installing, "parsePhase did not match anchored ==> 4/5 ")

                // 3) QuotaCardSectionView 含 notice 时高度自然展开（不被 24pt 固定高裁切）
                let plainQuota = UsagePanelModel.Quota(title: "5 小时窗口", resetText: "10:00", remaining: 80, notices: [])
                let noticedQuota = UsagePanelModel.Quota(title: "5 小时窗口", resetText: "10:00", remaining: 80,
                    notices: [UsagePanelModel.Notice(text: "⚠️ 5 小时额度已过期 · 最后成功 11-25 09:00", level: .warning)])
                let plainCard = QuotaCardSectionView(quotas: [plainQuota])
                let noticedCard = QuotaCardSectionView(quotas: [noticedQuota])
                plainCard.widthAnchor.constraint(equalToConstant: 298).isActive = true
                noticedCard.widthAnchor.constraint(equalToConstant: 298).isActive = true
                plainCard.layoutSubtreeIfNeeded()
                noticedCard.layoutSubtreeIfNeeded()
                let plainRow = descendants(plainCard).compactMap { $0 as? QuotaWindowView }.first
                let noticedRow = descendants(noticedCard).compactMap { $0 as? QuotaWindowView }.first
                let baseHeight = plainRow?.fittingSize.height ?? 0
                try expect(baseHeight >= 24 + UsageBarMetrics.height,
                           "a full-width progress bar must fit below the 24pt title row")
                try expect((noticedRow?.fittingSize.height ?? 0) > baseHeight && noticedCard.fittingSize.height > plainCard.fittingSize.height,
                           "noticed QuotaWindowView clipped its content")

                // 4) UsagePanelModel Equatable 无反射 diff 检测变化
                let emptySection = UsagePanelModel.TokenSection(title: "用量情况", accent: .codex, buckets: [], notices: [])
                let emptyHistory = QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: false, isSaved: true)
                let mkModel: (Int?, [UsagePanelModel.ToolEntry], String) -> UsagePanelModel = { rem, tools, refreshTitle in
                    let refresh = NSMenuItem(title: refreshTitle, action: nil, keyEquivalent: "r")
                    let login = NSMenuItem(title: "开机自启", action: nil, keyEquivalent: "")
                    return UsagePanelModel(
                        updateItem: nil, title: "Codex 用量", plan: "plus", email: "a@b.com",
                        quotas: [UsagePanelModel.Quota(title: "7 天窗口", resetText: "11-30", remaining: rem, notices: [])],
                        resetCards: nil, tibo: nil,
                        codexTokens: emptySection, responseSection: emptySection, cacheSection: emptySection,
                        official: nil, officialError: nil, quotaHistory: emptyHistory, quotaHistoryAvailable: true,
                        accountEstimate: nil, tools: [tools], notices: [], version: "v1.6.0",
                        refreshItem: refresh, loginItem: login)
                }
                let entryA = UsagePanelModel.ToolEntry(name: "Codex", total: 100, input: 80, output: 20, status: .available)
                let entryB = UsagePanelModel.ToolEntry(name: "Codex", total: 200, input: 160, output: 40, status: .available)
                let m1 = mkModel(80, [entryA], "数据刷新")
                let m2 = mkModel(80, [entryA], "数据刷新")
                let m3 = mkModel(75, [entryA], "数据刷新")
                let m4 = mkModel(80, [entryB], "数据刷新")
                let m5 = mkModel(80, [entryA], "刷新中…")
                try expect(m1 == m2 && m1 != m3 && m1 != m4 && m1 != m5,
                           "UsagePanelModel Equatable failed to compare distinct instances/changes")

                // 普通刷新出错只展示一次；面板折叠提示不能把缓存当成实时读数，也不能吞掉用卡警告。
                var offline = m1
                let last = Date(timeIntervalSince1970: 1_700_000_000)
                let reason = UsagePanelModel.Notice.refreshFailure("刷新失败：测试超时", last: last)
                offline.quotas[0].notices = [reason]
                offline.notices = [.init(text: "额度错误：测试超时", level: .error)]
                let single = offline.presentingFailures(quotaVisible: true)
                try expect(!UsagePanelModel.RefreshFailure.needsSummary(offline.refreshFailures)
                           && single.quotas[0].notices == [reason] && single.notices.isEmpty
                           && offline.presentingFailures(quotaVisible: false).notices == offline.notices,
                           "visible quota repeated its failure or hidden quota lost the cause")
                offline.quotas.append(.init(title: "5 小时窗口", resetText: "暂无数据", remaining: nil,
                                             notices: [.refreshFailure("刷新失败：另一窗口", last: nil)]))
                try expect(UsagePanelModel.RefreshFailure.needsSummary(offline.refreshFailures)
                           && offline.refreshFailures.count == 1 && offline.refreshFailures[0].details.count == 2,
                           "a shared quota failure needs one entry with both window details")
                let pending = UsagePanelModel.Notice(text: "待核对的用卡记录", level: .warning)
                offline.resetCards = .init(count: nil, emptyText: nil, rows: [], notices: [pending, .stale(last), reason])
                offline.quotaAccounts = [.init(source: .cli, title: "CLI", isCurrent: true,
                                                cardsText: "未知", statusText: "需重新登录", quotas: [])]
                let compact = offline.presentingFailures(quotaVisible: true)
                try expect(compact.quotas[0].notices == [.stale(last)] && compact.quotas[0].liveRemaining == nil
                           && compact.quotas[1].notices.isEmpty && compact.quotaAccounts[0].quotas.isEmpty
                           && compact.resetCards?.notices == [pending, .stale(last)] && compact.notices.isEmpty
                           && offline.refreshFailures.count == 2 && offline.resetCards?.notices.last == reason,
                           "quiet display lost freshness, safety warning, account status or diagnostic detail")

                // 5) PanelActionButton 禁用态不画 hover 高亮；TokenBucketRow 短列标题不崩溃
                let disabledBtn = PanelActionButton(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
                disabledBtn.wantsLayer = true
                disabledBtn.style = .plain
                disabledBtn.isEnabled = false
                disabledBtn.setHoveredForPreview(true)
                try expect((disabledBtn.layer?.backgroundColor?.alpha ?? 0) == 0,
                           "disabled PanelActionButton drew hover highlight")
                let dummyTarget = NSObject()
                let shortBucket = UsagePanelModel.TokenBucket(summaryLabel: "今天", detailLabel: "今天",
                    total: "10", input: "8", output: "2", models: [], hasData: true)
                let shortColRow = TokenBucketRow(bucket: shortBucket, accent: .codex, expanded: false,
                    columnTitles: ["周期"], tag: 0, target: dummyTarget, action: #selector(NSObject.description))
                try expect(shortColRow.accessibilityLabel()?.contains("今天") == true,
                           "TokenBucketRow with short columnTitles failed safely")
            }

            // Batch 3 生命周期、磁盘 I/O、LaunchAgent 与面板状态不变式离线回归：
            do {
                // 1) launchAgentPlistContent 对 XML 特殊字符（& / < / >）安全转义并可 PropertyListSerialization 往返解析
                let specialExec = "/Applications/R&D <Test>/CodexUsage.app/Contents/MacOS/CodexUsage"
                let specialPlist = AppDelegate.launchAgentPlistContent(label: "com.local.codex-usage", executablePath: specialExec)
                try expect(specialPlist.contains("&amp;") && specialPlist.contains("&lt;") && specialPlist.contains("&gt;"),
                           "launchAgentPlistContent did not XML-escape special characters")
                let roundTripped = try PropertyListSerialization.propertyList(
                    from: Data(specialPlist.utf8), options: [], format: nil) as? [String: Any]
                let rtKeepAlive = roundTripped?["KeepAlive"] as? [String: Any]
                try expect(roundTripped?["Label"] as? String == "com.local.codex-usage"
                           && (roundTripped?["ProgramArguments"] as? [String]) == [specialExec]
                           && roundTripped?["RunAtLoad"] as? Bool == true
                           && rtKeepAlive?["SuccessfulExit"] as? Bool == false,
                           "launchAgentPlistContent round-trip mismatch")

                // 2) isLaunchAgentEnabled 路径校验
                let agentPlistPath = root.path + "/com.local.codex-usage.plist"
                try expect(!AppDelegate.isLaunchAgentEnabled(plistPath: agentPlistPath, executablePath: specialExec),
                           "missing plist should report disabled")
                try specialPlist.write(toFile: agentPlistPath, atomically: true, encoding: .utf8)
                try expect(AppDelegate.isLaunchAgentEnabled(plistPath: agentPlistPath, executablePath: specialExec),
                           "matching plist should report enabled")
                try expect(!AppDelegate.isLaunchAgentEnabled(plistPath: agentPlistPath, executablePath: "/Applications/Other/CodexUsage"),
                           "mismatched ProgramArguments[0] should report disabled")
                try Data("not-a-plist".utf8).write(to: URL(fileURLWithPath: agentPlistPath))
                try expect(AppDelegate.isLaunchAgentEnabled(plistPath: agentPlistPath, executablePath: specialExec),
                           "unreadable existing plist should fall back to enabled")

                // 2b) 对抗审查回归：近 24h 活跃文件原地等长同 mtime 同 inode 覆写须被边界校验检出（TokenScanner + ExternalTokenScanner）
                let inPlaceRoot = root.path + "/inplace-overwrite"
                try FileManager.default.createDirectory(atPath: inPlaceRoot, withIntermediateDirectories: true)
                let activeCodexFile = inPlaceRoot + "/rollout-\(sesStamp(now))-inplace.jsonl"
                let lineA = runCount(now, 100)
                let lineB = runCount(now, 500)
                try expect(lineA.utf8.count == lineB.utf8.count, "test fixture lines must have identical byte length")
                try lineA.write(toFile: activeCodexFile, atomically: false, encoding: .utf8)
                let fixedMtime = now.addingTimeInterval(-60)
                try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: activeCodexFile)
                let inPlaceState = root.path + "/inplace-codex-state.json"
                let ip1 = TokenScanner.scan(root: inPlaceRoot, statePath: inPlaceState, now: now)
                try expect(ip1.today.total == 101, "initial active scan failed (got \(ip1.today.total))")
                // 原地覆写保持同一 inode、同一字节长度、同一 mtime
                let fhC = FileHandle(forWritingAtPath: activeCodexFile)!
                try fhC.seek(toOffset: 0)
                try fhC.write(contentsOf: Data(lineB.utf8))
                try fhC.close()
                try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: activeCodexFile)
                let ip2 = TokenScanner.scan(root: inPlaceRoot, statePath: inPlaceState, now: now)
                try expect(ip2.today.total == 501, "TokenScanner missed in-place same-size same-mtime overwrite (got \(ip2.today.total))")

                let inPlaceExtRoot = root.path + "/inplace-ext"
                try FileManager.default.createDirectory(atPath: inPlaceExtRoot, withIntermediateDirectories: true)
                let activeExtFile = inPlaceExtRoot + "/active.jsonl"
                let extA = extLine("gpt-5.6-sol", extBase, inTok: 100, outTok: 10) + "\n"
                let extB = extLine("gpt-5.6-sol", extBase, inTok: 400, outTok: 20) + "\n"
                try expect(extA.utf8.count == extB.utf8.count, "ext fixture lines must have identical byte length")
                try extA.write(toFile: activeExtFile, atomically: false, encoding: .utf8)
                let fixedExtMtime = extBase.addingTimeInterval(-60)
                try FileManager.default.setAttributes([.modificationDate: fixedExtMtime], ofItemAtPath: activeExtFile)
                let inPlaceExtState = root.path + "/inplace-ext-state.json"
                let ipe1 = ExternalTokenScanner.scan(roots: [inPlaceExtRoot], hermesDB: nil, statePath: inPlaceExtState, now: extBase)
                try expect(ipe1.today.total == 110, "initial active ext scan failed (got \(ipe1.today.total))")
                let fhE = FileHandle(forWritingAtPath: activeExtFile)!
                try fhE.seek(toOffset: 0)
                try fhE.write(contentsOf: Data(extB.utf8))
                try fhE.close()
                try FileManager.default.setAttributes([.modificationDate: fixedExtMtime], ofItemAtPath: activeExtFile)
                let ipe2 = ExternalTokenScanner.scan(roots: [inPlaceExtRoot], hermesDB: nil, statePath: inPlaceExtState, now: extBase)
                try expect(ipe2.today.total == 420, "ExternalTokenScanner missed in-place same-size same-mtime overwrite (got \(ipe2.today.total))")

                // 3) CodexAuth.loadWithMode 单次读盘与 load/usesAPIKey 一致性
                let oauthPath = root.path + "/mode-oauth.json"
                try Data("{\"auth_mode\":\"chatgpt\",\"tokens\":{\"access_token\":\"tok-1\",\"account_id\":\"acct-1\"}}".utf8)
                    .write(to: URL(fileURLWithPath: oauthPath))
                let oauthMode = CodexAuth.loadWithMode(at: oauthPath)
                try expect(oauthMode.snapshot?.tokens.accessToken == "tok-1" && !oauthMode.usesAPIKey,
                           "loadWithMode failed for chatgpt oauth auth")
                let explicitKeyPath = root.path + "/mode-apikey.json"
                try Data("{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"sk-1\",\"tokens\":{\"access_token\":\"stale\"}}".utf8)
                    .write(to: URL(fileURLWithPath: explicitKeyPath))
                let explicitKeyMode = CodexAuth.loadWithMode(at: explicitKeyPath)
                try expect(explicitKeyMode.snapshot == nil && explicitKeyMode.usesAPIKey,
                           "loadWithMode failed for explicit apikey auth")
                let legacyKeyPath = root.path + "/mode-legacy-key.json"
                try Data("{\"OPENAI_API_KEY\":\"sk-legacy\"}".utf8).write(to: URL(fileURLWithPath: legacyKeyPath))
                let legacyKeyMode = CodexAuth.loadWithMode(at: legacyKeyPath)
                try expect(legacyKeyMode.snapshot == nil && legacyKeyMode.usesAPIKey,
                           "loadWithMode failed for legacy OPENAI_API_KEY auth")
                let missingMode = CodexAuth.loadWithMode(at: root.path + "/does-not-exist.json")
                try expect(missingMode.snapshot == nil && !missingMode.usesAPIKey,
                           "loadWithMode failed for missing file")

                // 4) panelHoverClickOutcome 与 openPanel 失败回滚状态不变式
                try expect(panelHoverClickOutcome(isShown: false, presentedByHover: true) == .present,
                           "closed panel must present even if stale hover flag was true")
                let detachedController = UsagePanelController()
                let detachedButton = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
                detachedController.presentedByHover = true
                detachedController.show(anchoredTo: detachedButton)
                if !detachedController.isOpen {
                    detachedController.presentedByHover = false
                }
                try expect(!detachedController.isOpen && !detachedController.presentedByHover,
                           "detached status button show must not leave panel open or presentedByHover stuck true")
            }

            print("CodexUsage --self-test: PASS (strict/partial quota parsing, independent freshness, menu bar color tiers/light-dark images, card expiry, tibo reset parsing/display/merge, token scan windows/per-model attribution/model switching/.zst archives/real-frame decode/tail-read, external usage model/parse/per-model scan/hermes-diff/failure-surface/7-30-calendar-day windows, refresh gate/schedule, temp auth merge/permissions/failure, update check release version compare/assets, tibo link scheme allowlist, panel card layout/normalize/persist-fallback, Ember layout and quota states, daily reading and comparison, account estimates and isolation, panel visuals geometry/symbols, panel hover geometry/intent/click-outcome/preference, login-item preference/plist template, batch1 stability/perf/security regressions, batch2 ui/updater/a11y regressions, batch3 lifecycle/io/launchagent regressions, account switcher store/login/refresh-isolation/rows)")
            return 0
        } catch {
            fputs("CodexUsage --self-test: FAIL: \(error)\n", stderr)
            return 1
        }
    }

    private static func checkEmberQuotaBars() throws {
        for primary in [true, false] {
            let height: CGFloat = primary ? 7 : 6
            for (remaining, pace) in [(0, 1.0), (1, 0.2), (100, 0.0), (40, 0.4)] {
                let quota = UsagePanelModel.Quota(title: "5 小时窗口", resetText: "", remaining: remaining,
                                                   notices: [], pace: pace, kind: .fiveHour)
                let bar = QuotaProgressView(model: quota, remaining: remaining, muted: false,
                                            style: primary ? .emberPrimary : .emberSecondary)
                bar.frame = NSRect(x: 0, y: 0, width: 288, height: ExplorerQuotaBarMetrics.canvasHeight)
                bar.setRowHovered(true)
                bar.layout()
                guard let layers = bar.layer?.sublayers, layers.count == 3,
                      let contents = layers[0].sublayers, contents.count == 5 else {
                    throw Failure(description: "Ember quota layers missing")
                }
                let track = layers[0], gap = layers[1], marker = layers[2], fill = contents[0]
                try expect(track.frame.height == height && track.cornerRadius == height / 2 &&
                           fill.frame.height == height && fill.cornerRadius == height / 2 &&
                           abs(fill.frame.width - 288 * CGFloat(remaining) / 100) < 0.001,
                           "Ember quota track or continuous fill")
                try expect(!marker.isHidden && marker.frame.size == CGSize(width: 4, height: 16) &&
                           marker.borderWidth == 1 && bar.bounds.contains(marker.frame) &&
                           abs(marker.frame.midY - track.frame.midY) <= 0.5 &&
                           gap.isHidden == (remaining == 40), "Ember reference and equal pace")
                if !gap.isHidden {
                    try expect(gap.frame.height == 2 && gap.frame.maxY < marker.frame.minY,
                               "Ember comparison line must clear the marker")
                }
                try expect(contents.dropFirst().allSatisfy { abs($0.frame.width - 3.2) < 0.001 } &&
                           contents[1].isHidden == (pace == 0.2), "Ember tick size or collision")
            }
        }
    }

    private static func checkQuotaDots(_ kind: QuotaPace?, count: Int, pace: Double? = nil,
                                       firstHidden: Bool = false, muted: Bool = false) throws {
        let model = UsagePanelModel.Quota(title: "测试窗口", resetText: "", remaining: 40,
                                          notices: [], pace: pace, kind: kind)
        let bar = QuotaProgressView(model: model, remaining: model.remaining, muted: muted)
        bar.frame = NSRect(x: 0, y: 0, width: 280, height: 16)
        bar.layout()
        guard let layers = bar.layer?.sublayers, let track = layers.first,
              let trackLayers = track.sublayers, let fill = trackLayers.first else {
            throw Failure(description: "quota bar layers missing")
        }
        let dots = trackLayers.dropFirst()
        try expect(dots.count == count && abs(track.frame.height - 8) < 0.001 &&
                   abs(fill.frame.width - 112) < 0.001,
                   "quota dots or continuous track/fill incorrect")
        for (index, dot) in dots.enumerated() {
            let expectedX = 280 * CGFloat(index + 1) / CGFloat(count + 1)
            try expect(abs(dot.frame.midX - expectedX) < 0.001 && abs(dot.frame.width - 3.2) < 0.001
                       && abs(dot.frame.midY - 4) < 0.001
                       && dot.isHidden == (index == 0 && firstHidden),
                       "quota dot position or marker avoidance incorrect")
        }
        if muted {
            try expect(dots.allSatisfy { $0.sublayers?.first == nil },
                       "muted gray fill must keep the same dots as the gray track")
        } else if kind == .fiveHour {
            let boundary = dots.first { abs($0.frame.midX - fill.frame.maxX) < 0.001 }
            guard let overlay = boundary?.sublayers?.first else {
                throw Failure(description: "quota dot fill overlay missing")
            }
            try expect(abs(overlay.frame.width - 1.6) < 0.001,
                       "a dot crossing the fill boundary must retain contrast on both sides")
        }
        try expect(bar.accessibilityLabel()?.contains("剩余 40%") == true,
                   "quota bar lost its accessibility label")
        if pace != nil && !muted {
            bar.setRowHovered(true)
            bar.layout()
            try expect(bar.acceptsFirstResponder && bar.showsComparison
                       && layers.count >= 3 && !layers[1].isHidden,
                       "quota comparison interaction disappeared")
            bar.setRowHovered(false)
            try expect(!bar.showsComparison, "quota comparison remained after hover")
        }
        guard let dot = dots.first else { return }
        func hasContrast(_ color: CGColor?, white: Bool) -> Bool {
            guard let color, let rgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return false }
            return rgb.alphaComponent > 0 && rgb.alphaComponent < 1 && (rgb.redComponent > 0.5) == white
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            bar.appearance = NSAppearance(named: name)
            bar.updateLayer()
            let dark = name == .darkAqua
            try expect(hasContrast(dot.backgroundColor, white: dark),
                       "quota dots must contrast with the gray track in both appearances")
            try expect(muted || hasContrast(dot.sublayers?.first?.backgroundColor, white: !dark),
                       "quota dots must contrast with the active fill in both appearances")
        }
    }
}
