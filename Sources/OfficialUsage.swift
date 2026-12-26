import Foundation
import os

struct OfficialUsageSnapshot: Equatable {
    enum SparsePolicy: Equatable { case unknown, officialActivity }
    enum Day: Equatable { case reported(Double), inferredZero, missing }
    var lifetime: Double?
    var days: [String: Double] {
        didSet {
            minDay = days.keys.min()
            maxDay = days.keys.max()
        }
    }
    var fetchedAt: Date
    var sparsePolicy: SparsePolicy = .unknown
    private(set) var minDay: String?
    private(set) var maxDay: String?

    init(lifetime: Double?, days: [String: Double], fetchedAt: Date, sparsePolicy: SparsePolicy = .unknown) {
        self.lifetime = lifetime
        self.days = days
        self.fetchedAt = fetchedAt
        self.sparsePolicy = sparsePolicy
        self.minDay = days.keys.min()
        self.maxDay = days.keys.max()
    }

    /// The official client renders absent dates as zero. Restrict that behavior to
    /// the range bounded by actual returned dates; never extrapolate beyond it.
    func day(_ date: String) -> Day {
        if let value = days[date] { return .reported(value) }
        guard sparsePolicy == .officialActivity, let first = minDay, let last = maxDay,
              date >= first, date <= last else { return .missing }
        return .inferredZero
    }
}

enum OfficialUsageReader {
    enum Failure: Error { case unavailable, unsupported, timeout, invalid, identityMismatch, unauthorized }
    static let endpoint = URL(string: "https://chatgpt.com/backend-api/wham/profiles/me")!

    // The profile backend uses snake_case; app-server exposes the same fields in camelCase.
    static func parse(_ result: [String: Any], now: Date = Date()) -> OfficialUsageSnapshot? {
        if let metadata = result["metadata"] as? [String: Any], let error = metadata["stats_error"], !(error is NSNull) { return nil }
        guard let stats = (result["stats"] as? [String: Any]) ?? (result["summary"] as? [String: Any]) else { return nil }
        let lifetime = CodexNumber.finite(stats["lifetime_tokens"] ?? stats["lifetimeTokens"]).flatMap { $0 >= 0 && $0.rounded(.towardZero) == $0 ? $0 : nil }
        let rawBuckets = stats["daily_usage_buckets"] ?? result["dailyUsageBuckets"]
        var days: [String: Double] = [:]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)!; formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
        // 日期缺口会被视作零用量，不能跳过损坏的元素，也不能把类型错误当成缺少日图。
        if let rawBuckets, !(rawBuckets is NSNull) {
            guard let buckets = rawBuckets as? [[String: Any]] else { return nil }
            for bucket in buckets {
                guard let key = (bucket["start_date"] ?? bucket["startDate"]) as? String, key.count == 10,
                      let date = formatter.date(from: key), formatter.string(from: date) == key,
                      let value = CodexNumber.finite(bucket["tokens"]), value >= 0, value.rounded(.towardZero) == value, days[key] == nil else { return nil }
                days[key] = value
            }
        }
        guard lifetime != nil || !days.isEmpty else { return nil }
        return OfficialUsageSnapshot(lifetime: lifetime, days: days, fetchedAt: now,
                                     sparsePolicy: days.isEmpty ? .unknown : .officialActivity)
    }

    static func request(expected: CodexAuth.Snapshot?) -> URLRequest? {
        guard let expected = expected, let identity = CodexAuth.identity(expected), identity.hasPrefix("account:"),
              let accountID = expected.tokens.accountID, !accountID.isEmpty, identity.hasSuffix("|" + accountID) else { return nil }
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("Bearer " + expected.tokens.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
        request.setValue("CodexUsage/1.0", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// current 返回同一账号的最新凭据，用于请求前后两次复核（默认读 authPath）；
    /// App 托管账号传自己存储的读取闭包，不经过 ~/.codex/auth.json。
    static func read(expected: CodexAuth.Snapshot?, timeout: TimeInterval = 15,
                     authPath: String = CodexAuth.authPath,
                     current: (() -> CodexAuth.Snapshot?)? = nil,
                     configuration: URLSessionConfiguration = .ephemeral) -> Result<OfficialUsageSnapshot, Failure> {
        let latest = current ?? { CodexAuth.load(at: authPath) }
        guard let expected = expected, let identity = CodexAuth.identity(expected),
              let request = request(expected: expected),
              let before = latest(), CodexAuth.sameAuth(expected.tokens, before.tokens),
              CodexAuth.identity(before) == identity else { return .failure(.identityMismatch) }
        let delegate = BoundedProfileDelegate()
        configuration.timeoutIntervalForRequest = timeout; configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request); task.resume()
        let waited = delegate.finished.wait(timeout: .now() + timeout)
        if waited != .success { task.cancel(); session.invalidateAndCancel(); return .failure(.timeout) }
        session.finishTasksAndInvalidate()
        guard let after = latest(), CodexAuth.sameAuth(expected.tokens, after.tokens),
              CodexAuth.identity(after) == identity else { return .failure(.identityMismatch) }
        let response = delegate.snapshot()
        guard !response.failed, !response.overflow else { return .failure(.unavailable) }
        if response.status == 401 { return .failure(.unauthorized) }
        if response.status == 403 || response.status == 404 { return .failure(.unsupported) }
        guard response.status == 200,
              let object = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any],
              let result = parse(object) else { return .failure(.invalid) }
        return .success(result)
    }
}

private final class BoundedProfileDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    struct Response: Sendable {
        var data = Data()
        var failed = false
        var overflow = false
        var status = 0
    }

    private static let limit = 2 * 1024 * 1024
    private let state = OSAllocatedUnfairLock(initialState: Response())
    let finished = DispatchSemaphore(value: 0)
    func snapshot() -> Response { state.withLock { $0 } }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        state.withLock { $0.status = status }
        completionHandler(response.expectedContentLength > Self.limit ? .cancel : .allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = state.withLock { response in
            if response.data.count + data.count > Self.limit {
                response.overflow = true
                return true
            }
            response.data.append(data)
            return false
        }
        if exceeded { dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        state.withLock { $0.failed = error != nil }
        finished.signal()
    }
}
