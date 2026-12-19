import Foundation
import CryptoKit

/// 仅保留本机今天的证据。每份文件独立配对，不按会话推断套餐，避免同会话换号串账。
struct AccountUsageScanner: Codable {
    private struct Usage: Codable, Equatable {
        let input, cached, output: Int

        init?(_ raw: Any?) {
            guard let values = raw as? [String: Any],
                  let input = CodexNumber.nonnegativeInteger(values["input_tokens"]),
                  let cached = CodexNumber.nonnegativeInteger(values["cached_input_tokens"]), cached <= input,
                  let output = CodexNumber.nonnegativeInteger(values["output_tokens"]),
                  let total = CodexNumber.nonnegativeInteger(values["total_tokens"]),
                  total > 0, total - output == input else { return nil }
            self.input = input
            self.cached = cached
            self.output = output
        }
    }

    private struct Request: Codable {
        let digest: Data
        let usage: Usage
        let time: Date
    }

    private struct Match: Codable {
        let request: Request
        let window: AccountUsageWindow
        let time: Date
    }

    let day: String
    private var pending: Request?
    private var matches: [Match] = []
    var awaitingCount: Bool { pending != nil }
    var hasEvidence: Bool { pending != nil || !matches.isEmpty }

    init(day: String) { self.day = day }

    mutating func cancelPending() { pending = nil }

    mutating func record(_ payload: [String: Any], at date: Date) {
        pending = nil
        guard let id = payload["response_id"] as? String, !id.isEmpty, id.utf8.count <= 512,
              !id.contains(where: \.isWhitespace), let usage = Usage(payload["usage"]) else { return }
        pending = Request(digest: Data(SHA256.hash(data: Data(id.utf8))), usage: usage, time: date)
    }

    // 下一个 token_count 即消耗候选，即便缺少套餐或数值不符，也不再与后续快照配对。
    mutating func count(_ payload: [String: Any], at date: Date?) {
        defer { pending = nil }
        guard let request = pending, let date,
              (0...60).contains(date.timeIntervalSince(request.time)),
              let info = payload["info"] as? [String: Any],
              Usage(info["last_token_usage"]) == request.usage,
              let limits = payload["rate_limits"] as? [String: Any] else { return }
        let weekly = [limits["primary"], limits["secondary"]].compactMap { $0 as? [String: Any] }
            .filter { CodexNumber.nonnegativeInteger($0["window_minutes"]) == 10_080 }
        guard weekly.count == 1, let reset = CodexNumber.finite(weekly[0]["resets_at"]),
              reset > date.timeIntervalSince1970, reset - request.time.timeIntervalSince1970 <= 7 * 86_400 + 60,
              let window = AccountUsageWindow(plan: limits["plan_type"] as? String, reset: reset) else { return }
        matches.append(Match(request: request, window: window, time: date))
    }

    /// 同一响应在复制/分叉文件里可能重复出现。套餐、周重置或用量冲突时，所有副本均弃用。
    static func totals<S: Sequence>(_ files: S, day: String, now: Date) -> [AccountUsageWindow: Double]
        where S.Element == AccountUsageScanner {
        var unique: [Data: Match] = [:]
        var conflicts = Set<Data>()
        for file in files where file.day == day {
            for match in file.matches where match.time <= now {
                let key = match.request.digest
                if let old = unique[key] {
                    if old.window != match.window || old.request.usage != match.request.usage { conflicts.insert(key) }
                } else {
                    unique[key] = match
                }
            }
        }
        var totals: [AccountUsageWindow: Double] = [:]
        for (key, match) in unique where !conflicts.contains(key) {
            let usage = match.request.usage
            totals[match.window, default: 0] += Double(usage.input) + Double(usage.output)
        }
        return totals
    }
}
