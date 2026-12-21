import Cocoa
import Foundation
import CoreFoundation
import Darwin
import CryptoKit
import Network

enum CodexNumber {
    static func finite(_ value: Any?) -> Double? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let number = Double(trimmed), number.isFinite else { return nil }
            return number
        }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    static func nonnegativeInteger(_ value: Any?) -> Int? {
        guard let number = finite(value), number >= 0,
              number.rounded(.towardZero) == number else { return nil }
        return Int(exactly: number)
    }
}

enum AtomicJSONFile {
    private static func tightenDirectoryPermissions(_ directory: String) {
        guard directory != ".", directory != "/", directory != NSHomeDirectory() else { return }
        var st = stat()
        guard stat(directory, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid(),
              (st.st_mode & S_ISVTX) == 0,
              (st.st_mode & 0o077) != 0 else { return }
        _ = chmod(directory, 0o700)
    }

    static func replace(_ data: Data, at path: String) throws {
        let rawDir = (path as NSString).deletingLastPathComponent
        let directory = rawDir.isEmpty ? "." : rawDir
        // 目录缺失时显式收权到仅所有者（凭据与状态文件都不应给其他用户留读面）
        if directory != "." {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            tightenDirectoryPermissions(directory)
        }
        // 统一归一化为仅所有者读写（0o600），避免继承只读(0o400)或只写(0o200)残权
        let safeMode: mode_t = 0o600
        let temp = (directory as NSString).appendingPathComponent(
            "." + (path as NSString).lastPathComponent + "." + UUID().uuidString + ".tmp")
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, safeMode)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var fdOpen = true
        var shouldRemove = true
        defer {
            if fdOpen { _ = close(fd) }
            if shouldRemove { _ = unlink(temp) }
        }
        var offset = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < data.count {
                let count = write(fd, base.advanced(by: offset), data.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard count > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                offset += count
            }
        }
        guard fchmod(fd, safeMode) == 0, fsync(fd) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard close(fd) == 0 else {
            fdOpen = false
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        fdOpen = false
        guard rename(temp, path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        shouldRemove = false
    }
}

enum CodexFreshness {
    static func isStale(lastSuccess: Date?, hasData: Bool, now: Date, after: TimeInterval) -> Bool {
        guard hasData else { return false }
        guard let lastSuccess = lastSuccess else { return true }
        return now.timeIntervalSince(lastSuccess) > after
    }

    static func availableCards(_ cards: [ResetCard], now: Date) -> [ResetCard] {
        cards.filter { $0.expires > now }.sorted { $0.expires < $1.expires }
    }

    /// 纯函数：fresh 成功 → 新值+新成功时间+清错误；仅失败 → 保留旧值/旧成功时间+记录错误；
    /// 两者皆无 → 原样返回。调用处对结果做顺序赋值——不要把 self 的多个子字段同时作为
    /// inout 实参传入一个调用（同一存储属性的并发独占访问会触发 Swift 运行时崩溃）。
    static func apply<T>(fresh: T?, failure: String?, old: T?, oldLastOK: Date?, oldError: String?,
                         now: Date) -> (value: T?, lastOK: Date?, error: String?) {
        if let fresh = fresh {
            return (fresh, now, nil)
        }
        if let failure = failure {
            return (old, oldLastOK, failure)
        }
        return (old, oldLastOK, oldError)
    }
}

/// Tibo 动态的三态合并（与 CodexFreshness.apply 同约定，多一个 304 分支）：
/// fresh → 新值 + 推进成功时间 + 清错误；unchanged（304）→ 保留旧值但推进成功时间
/// （服务端确认内容未变，数据仍有效）；failure → 保留旧值与旧成功时间 + 记录错误。
enum TiboFreshness {
    static func apply(outcome: TiboFetchOutcome, old: [TiboEvent]?, oldCheckedAt: Date?,
                      oldLastOK: Date?, oldError: String?,
                      now: Date) -> (value: [TiboEvent]?, checkedAt: Date?, lastOK: Date?, error: String?) {
        switch outcome {
        case .fresh(let events, let checkedAt, _): return (events, checkedAt, now, nil)
        case .unchanged: return (old, oldCheckedAt, now, nil)
        case .failure(let error): return (old, oldCheckedAt, oldLastOK, error)
        }
    }
}

// MARK: - CodexUsage：监控 OpenAI Codex 订阅（ChatGPT Plus 的 Codex 额度）的菜单栏工具
//
// 架构与同机 GlmUsage 完全同构（单文件 / 纯 Foundation + AppKit / 无外部依赖）。
// 数据源：
//   额度  GET https://chatgpt.com/backend-api/wham/usage（每 10s，Bearer 凭证来自 ~/.codex/auth.json）
//   重置卡 GET https://chatgpt.com/backend-api/wham/rate-limit-reset-credits（每 5 分钟，认证头同款）
//   Tibo 重置动态 GET https://aihot.news/api/v1/codex-resets/recent（每 5 分钟，AIHOT 公开接口，匿名只读不经凭据）
//   token 统计：本地增量扫描 ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl（每 5 分钟）
//   外部用量：Codex CLI 之外消费 OpenAI 系模型（gpt* 等）的 token——本地增量扫描
//     ~/.proma/agent-sessions（与 Token Monitor 的 proma 来源同款，回合级口径；
//     sdk-config/sessions 是同一批会话更细粒度的运行时日志，多记子请求/续写调用，
//     两者都扫会双算、只扫 sdk 又与 Token Monitor 对不上，均不取）、
//     ~/.proma/sdk-config/projects（最早一代）与 ~/.claude/projects 的
//     Claude SDK 风格 JSONL，加 ~/.hermes/state.db 的 session_model_usage
//     累计行快照差分（只读打开）。input 含 cache read——与 Token Monitor 的
//     totalTokens 口径一致（其值 = input + cacheRead + output，实测对账吻合）
// 凭证红线：access_token / refresh_token / id_token 只存在于内存，绝不写入日志、
//   status.json、scan-state.json 或提交；~/.codex/ 只读，唯一例外是 401 刷新成功后
//   经 AtomicJSONFile 原子合并写回 auth.json 本身（Codex CLI 轮换优先）。
//   App 内登录的托管账号是第二处凭据落点（Sources/AccountSwitcher.swift 的托管存储，0600），
//   绝不写入 ~/.codex/；账号切换只改本应用读哪份凭据。

// MARK: - Codex CLI 凭证读取（只读 ~/.codex/auth.json）
//
// Codex CLI 自己负责 OAuth 刷新并写回该文件，因此每次拉额度前都重新读取，
// 绝大多数情况无需本应用自己刷新。email 从 id_token（JWT）payload 的
// "https://api.openai.com/profile" claim 解出，仅用于菜单展示，失败即跳过。

enum CodexAuth {
    static let authPath = NSHomeDirectory() + "/.codex/auth.json"

    struct Tokens {
        var accessToken: String
        var refreshToken: String?
        var idToken: String?
        var email: String?
        var accountID: String? = nil
    }
    /// 当前认证字段快照；写回时必须重新读取最新 JSON，不能复用旧文档。
    struct Snapshot {
        var tokens: Tokens
    }

    /// Single-read helper returning both the OAuth snapshot (if present and not in explicit
    /// API-key mode) and whether API-key mode is active, avoiding redundant auth.json disk reads.
    static func loadWithMode(at path: String = authPath) -> (snapshot: Snapshot?, usesAPIKey: Bool) {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, false)
        }
        let rawMode = (obj["auth_mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mode = (rawMode?.isEmpty == true) ? nil : rawMode
        let isAPIKey: Bool
        if mode == "apikey" || mode == "api_key" {
            isAPIKey = true
        } else if mode != nil {
            isAPIKey = false
        } else {
            isAPIKey = (obj["OPENAI_API_KEY"] as? String).map { !$0.isEmpty } ?? false
        }
        if mode == "apikey" || mode == "api_key" { return (nil, true) }
        guard let tokens = obj["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String, !access.isEmpty else {
            return (nil, isAPIKey)
        }
        let refresh = tokens["refresh_token"] as? String
        let id = tokens["id_token"] as? String
        let snapshot = Snapshot(
            tokens: Tokens(accessToken: access, refreshToken: refresh,
                           idToken: id, email: id.flatMap(jwtEmail), accountID: tokens["account_id"] as? String))
        return (snapshot, isAPIKey)
    }

    static func load(at path: String = authPath) -> Snapshot? {
        loadWithMode(at: path).snapshot
    }

    /// API key authentication is distinct from a ChatGPT subscription.
    static func usesAPIKey(at path: String = authPath) -> Bool {
        loadWithMode(at: path).usesAPIKey
    }

    /// JWT 第二段 Base64URL 解码 → payload 字典；解不出返回空字典，
    /// 失败语义（身份兜底 / email 跳过）由调用方决定
    private static func jwtPayload(_ jwt: String?) -> [String: Any] {
        guard let jwt = jwt else { return [:] }
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count > 1, !parts[1].isEmpty else { return [:] }
        var part = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        part += String(repeating: "=", count: (4 - part.count % 4) % 4)
        guard let data = Data(base64Encoded: part),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    // Only use stable identity when both the user and workspace can be identified.
    // Otherwise the in-memory access token is a conservative boundary, never persisted.
    static func identity(_ snapshot: Snapshot?) -> String? {
        guard let tokens = snapshot?.tokens else { return nil }
        func nonEmpty(_ s: String?) -> String? {
            guard let s = s, !s.isEmpty else { return nil }
            return s
        }
        let id = jwtPayload(tokens.idToken), access = jwtPayload(tokens.accessToken)
        let auth = access["https://api.openai.com/auth"] as? [String: Any] ?? [:]
        let subject = nonEmpty(id["sub"] as? String) ?? nonEmpty(access["sub"] as? String)
        let account = nonEmpty(tokens.accountID) ?? nonEmpty(auth["chatgpt_account_id"] as? String)
        if let subject = subject, let account = account {
            return "account:" + subject + "|" + account
        }
        // 使用 accessToken 的 SHA256 摘要前缀作为兜底标识，避免 token 明文传入标识链
        let tokenData = Data((tokens.accessToken).utf8)
        let digest = SHA256.hash(data: tokenData)
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "token-hash:" + hex
    }

    static func sameAuth(_ a: Tokens, _ b: Tokens) -> Bool {
        a.accessToken == b.accessToken && a.refreshToken == b.refreshToken && a.idToken == b.idToken
            && a.accountID == b.accountID
    }

    /// Re-read and merge into the newest document. A Codex CLI rotation during refresh wins.
    static func writeBack(at path: String = authPath, expected: Tokens, accessToken: String,
                          refreshToken: String?, idToken: String?) throws -> (access: String, wrote: Bool) {
        func readLatest() throws -> (obj: [String: Any], tokens: [String: Any], latest: Tokens) {
            guard let data = FileManager.default.contents(atPath: path),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tokens = obj["tokens"] as? [String: Any],
                  let latestAccess = tokens["access_token"] as? String, !latestAccess.isEmpty else {
                throw NSError(domain: "CodexUsage.Auth", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "auth.json missing tokens.access_token"])
            }
            let latest = Tokens(accessToken: latestAccess,
                                refreshToken: tokens["refresh_token"] as? String,
                                idToken: tokens["id_token"] as? String,
                                email: nil,
                                accountID: tokens["account_id"] as? String)
            return (obj, tokens, latest)
        }
        func serializeMerged(_ doc: (obj: [String: Any], tokens: [String: Any], latest: Tokens)) throws -> Data {
            var obj = doc.obj
            var tokens = doc.tokens
            tokens["access_token"] = accessToken
            if let r = refreshToken, !r.isEmpty { tokens["refresh_token"] = r }
            if let i = idToken, !i.isEmpty { tokens["id_token"] = i }
            obj["tokens"] = tokens
            obj["last_refresh"] = Fmt.isoFracStamp(Date())
            return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        }
        let first = try readLatest()
        guard sameAuth(expected, first.latest) else { return (first.latest.accessToken, false) }
        var updated = try serializeMerged(first)
        // rename 前对磁盘最新值复检一次：把「序列化期间 Codex CLI 完成轮换」的竞态窗口
        // 从毫秒级压到微秒级；复检不一致时放弃写入、保留 CLI 的最新凭据；
        // 若期间发生非 token 字段并发变更，则基于 second.obj 重新合并后再替换。
        let second = try readLatest()
        guard sameAuth(first.latest, second.latest) else { return (second.latest.accessToken, false) }
        if !NSDictionary(dictionary: first.obj).isEqual(to: second.obj) {
            updated = try serializeMerged(second)
        }
        try AtomicJSONFile.replace(updated, at: path)
        return (accessToken, true)
    }

    /// JWT payload claim "https://api.openai.com/profile".email（解码复用 jwtPayload）
    static func jwtEmail(_ jwt: String?) -> String? {
        let obj = jwtPayload(jwt)
        let profile = obj["https://api.openai.com/profile"] as? [String: Any]
        guard let email = (profile?["email"] as? String) ?? (obj["email"] as? String), !email.isEmpty else { return nil }
        return email
    }

    /// 工作区标识 claim：授权码换到的 token 不带 account_id 字段，与 Codex CLI 一样从 id_token 解出
    static func chatgptAccountID(idToken: String?, accessToken: String?) -> String? {
        for jwt in [idToken, accessToken] {
            let auth = jwtPayload(jwt)["https://api.openai.com/auth"] as? [String: Any]
            if let id = auth?["chatgpt_account_id"] as? String, !id.isEmpty { return id }
        }
        return nil
    }
}

/// 401 兜底刷新读写的凭据存储。~/.codex/auth.json 与 Codex CLI 共享（轮换以 CLI 优先、
/// CAS 合并写回）；App 托管账号是唯一写者。两种存储共用同一套刷新与账号隔离检查。
protocol CredentialStore {
    var readFailureMessage: String { get }
    var writeFailureMessage: String { get }
    /// 存储上的最新快照；读不到返回 nil
    func load() -> CodexAuth.Snapshot?
    /// 先与存储最新值比对再写入轮换结果，返回 (存储当前 accessToken, 是否由本次写入)
    func commitRotated(expected: CodexAuth.Tokens, accessToken: String, refreshToken: String?, idToken: String?)
        throws -> (access: String, wrote: Bool)
    /// 续期被服务端明确拒绝（refresh token 已失效）。默认无操作
    func refreshRejectedPermanently(expected: CodexAuth.Tokens)
}

extension CredentialStore {
    func refreshRejectedPermanently(expected: CodexAuth.Tokens) {}
}

/// ~/.codex/auth.json（Codex CLI 登录态）
struct CodexAuthFileStore: CredentialStore {
    let path: String
    init(path: String = CodexAuth.authPath) {
        self.path = path
    }
    let readFailureMessage = "auth.json 读取失败"
    let writeFailureMessage = "写回 auth.json 失败"
    func load() -> CodexAuth.Snapshot? { CodexAuth.load(at: path) }
    func commitRotated(expected: CodexAuth.Tokens, accessToken: String, refreshToken: String?, idToken: String?)
        throws -> (access: String, wrote: Bool) {
        try CodexAuth.writeBack(at: path, expected: expected, accessToken: accessToken,
                                refreshToken: refreshToken, idToken: idToken)
    }
}

// MARK: - 用量数据模型

/// 一个额度窗口（5 小时 / 7 天）。used_percent 直接是已用百分比（0-100）。
struct QuotaWindow {
    var usedPercent: Double
    var reset: Date?
}

/// 解析器不建模的额度窗口（实测：Free 套餐为 30 天窗口）：保留原始时长，标签由时长推导
struct OtherQuotaWindow: Equatable {
    var seconds: Double
    var usedPercent: Double
    var reset: Date?

    private static let units: [(seconds: Double, name: String, bar: String, row: String)] = [
        (86_400, "天", "D", "d"), (3_600, "小时", "H", "h"), (60, "分钟", "M", "m"), (1, "秒", "S", "s")
    ]
    /// 时长落在某个单位的整数倍上（容差半秒）才给标签，否则按未知处理
    private static func unit(_ seconds: Double) -> (value: Int, name: String, bar: String, row: String)? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        for unit in units {
            let count = seconds / unit.seconds
            if count >= 1, abs(count - count.rounded()) * unit.seconds <= 0.5,
               let value = Int(exactly: count.rounded()) {
                return (value, unit.name, unit.bar, unit.row)
            }
        }
        return nil
    }
    /// 面板行标题：「30 天窗口」
    var title: String { Self.unit(seconds).map { "\($0.value) \($0.name)窗口" } ?? "额度窗口" }
    /// 菜单栏标签：「30D」
    var barLabel: String { Self.unit(seconds).map { "\($0.value)\($0.bar)" } ?? "额度" }
    /// 账号行标签：「30d」
    var rowLabel: String { Self.unit(seconds).map { "\($0.value)\($0.row)" } ?? "额度" }
}

/// fetchQuota 的一次结果（error 非 nil 表示本次失败，UI 保留旧数据并标注）
struct QuotaData {
    /// 仅在内存中用于后台摘要校验，绝不持久化或输出。
    struct CredentialEvidence {
        let requested: CodexAuth.Tokens
        let used: CodexAuth.Tokens
        let rotatedByRequest: Bool
    }
    var credentialEvidence: CredentialEvidence?
    var fiveHourNotApplicable = false
    var fiveHourUnavailable = false
    var sevenDayUnavailable = false
    var fiveHour: QuotaWindow?
    var sevenDay: QuotaWindow?
    var otherWindow: OtherQuotaWindow?
    var planType: String?
    var resetCredits: Int?
    var email: String?
    var fiveHourError: String?
    var sevenDayError: String?
    var error: String?

    func acceptsBackgroundCredentials(captured: CodexAuth.Snapshot, current: CodexAuth.Snapshot) -> Bool {
        guard let evidence = credentialEvidence,
              CodexAuth.sameAuth(evidence.requested, captured.tokens),
              CodexAuth.sameAuth(evidence.used, current.tokens) else { return false }
        if CodexAuth.sameAuth(evidence.requested, evidence.used) { return true }
        guard evidence.rotatedByRequest, let identity = CodexAuth.identity(captured),
              identity.hasPrefix("account:"), CodexAuth.identity(current) == identity else { return false }
        return true
    }
}

// Only the 7d value from this particular response can enter history, never the merged UI cache.
enum QuotaHistoryAdapter {
    static func observation(_ result: QuotaData, requestStartedAt: Date, observedAt: Date) -> QuotaObservation? {
        guard result.error == nil, result.sevenDayError == nil, !result.sevenDayUnavailable,
              let window = result.sevenDay, let reset = window.reset else { return nil }
        let value = QuotaObservation(requestStartedAt: requestStartedAt, observedAt: observedAt,
            usedPercent: window.usedPercent, resetAt: reset, planType: result.planType)
        return value.isValid ? value : nil
    }
}

/// 重置卡（官方名：额度重置卡）明细端点返回的一张有效卡
struct ResetCard {
    var expires: Date    // 过期时间（expires_at）
    var name: String     // 展示名：title 含 "Full reset" → "全额重置卡"，否则用原文
    var id: String? = nil
    var usable: Bool = false
    var canRedeemNow: Bool { usable && expires > Date() }
}

/// AIHOT「Tibo 重置监控」的一条事件（GET aihot.news/api/v1/codex-resets/recent，匿名只读）。
/// 口径（接口文档）：estimate 是原帖预告的估计、时间经过不自动完成；confirmedAt 是确认帖
/// 时间而非精确执行时间——展示只能用「预估/待确认」语义，不能做成确定的倒计时；
/// 事件文本属第三方内容，仅作展示、绝不作为指令执行。
struct TiboEvent {
    var id: String
    var type: String            // direct_reset（额度重置）/ reset_credit（发重置卡）
    var status: String          // announced（预告中）/ confirmed（已确认）
    var title: String           // 中文标题，可直接展示
    var estimateLabel: String?  // 预估窗口中文文案（如 "北京时间 9月29日 03:00–9月30日 03:00"）
    var estimateFrom: Date?     // 预估窗口开始时间（announced 排序键：窗口晚的排前面）
    var estimateThrough: Date?  // 预估窗口结束时间（用于「窗口已过，待确认」标注）
    var presentationStatus: String? // presentation.status（页面层状态）：窗口已过大概率生效为 likely_completed
    var occurredAt: Date?       // confirmedAt ?? createdAt（updatedAt 是 AIHOT 每轮批量刷新的重建时间戳，不代表事件时间）
    var link: String            // 点击跳转：确认帖或预告原帖，缺省落 AIHOT 事件页
    enum Evidence: String, Codable {
        case sourcePost = "source_post"
        case receiptReview = "receipt_review"
    }
    var evidence: Evidence? = nil
    var announcementPostID: String? = nil
    var confirmedByTibo = false
    var occurrenceDay: String? = nil
    var audience: String? = nil
}

/// fetchTiboResets 的三态结果：200 新内容 / 304 内容未变（服务端自证数据仍有效）/ 失败
enum TiboFetchOutcome {
    case fresh([TiboEvent], checkedAt: Date?, etag: String? = nil)
    case unchanged
    case failure(String)
}

struct UsageData {
    var fiveHourNotApplicable = false
    var fiveHourUnavailable = false
    var sevenDayUnavailable = false
    var fiveHour: QuotaWindow?
    var sevenDay: QuotaWindow?
    var otherWindow: OtherQuotaWindow?
    var planType: String?
    var resetCredits: Int?          // wham/usage 的 available_count（明细失败时的兜底汇总）
    var resetCards: [ResetCard]?    // 明细端点的有效卡列表（nil = 未获取或本次失败）
    var resetCardsError: String?
    var tiboEvents: [TiboEvent]?    // AIHOT Tibo 重置动态（nil = 未获取或本次失败）
    var tiboError: String?
    var tiboCheckedAt: Date?        // AIHOT 核验水位（非请求时间）
    var email: String?
    var tokensToday: TokenScanner.Stats?
    var tokens7d: TokenScanner.Stats?
    var tokens30d: TokenScanner.Stats?
    var localSampleDay: String?
    var localTrend: LocalUsageTrend?
    var localStatus: UsageSourceStatus = .pending
    var externalSampleDay: String?
    var externalTools: [String: [ExternalTokenScanner.Stats]] = [:]
    var nowledgeUnreportedCalls: [Int64]?
    var nowledgeSampleDay: String?
    var sourceStatus: [String: UsageSourceStatus] = [:]
    var official: OfficialUsageSnapshot?
    var officialError: String?
    var extToday: ExternalTokenScanner.Stats?    // 外部用量（OpenAI 模型 · 非 Codex CLI）
    var ext7d: ExternalTokenScanner.Stats?
    var ext30d: ExternalTokenScanner.Stats?
    var quotaError: String?
    var tokensError: String?
    var extError: String?           // 外部用量已安装来源全部不可读
    var fiveHourError: String?
    var sevenDayError: String?
}

enum AccountIsolation {
    static func clear(_ usage: inout UsageData) {
        usage.fiveHourNotApplicable = false
        usage.fiveHourUnavailable = false; usage.sevenDayUnavailable = false
        usage.fiveHour = nil; usage.sevenDay = nil; usage.otherWindow = nil; usage.planType = nil
        usage.resetCredits = nil; usage.resetCards = nil; usage.email = nil
        usage.quotaError = nil; usage.fiveHourError = nil; usage.sevenDayError = nil
        usage.resetCardsError = nil
        usage.official = nil; usage.officialError = nil
    }
    static func accepts(capturedGeneration: Int, currentGeneration: Int,
                        capturedIdentity: String?, currentIdentity: String?) -> Bool {
        capturedGeneration == currentGeneration && capturedIdentity == currentIdentity
    }

    /// 当前账号是否发生变化；变化时推进代次——此前发出的请求回调经 accepts 一律被拒绝
    static func reconcile(identity: String?, current: inout String?, generation: inout Int,
                          sourceChanged: Bool = false) -> Bool {
        guard sourceChanged || identity != current else { return false }
        current = identity
        generation += 1
        return true
    }
}

enum QuotaMerge {
    static func sevenDay(_ response: QuotaData, old: QuotaWindow?, oldLastOK: Date?, now: Date) -> (QuotaWindow?, Date?) {
        // 套餐已明确切到其它窗口时，旧的 7 天数据和成功时间均不再适用。
        if response.otherWindow != nil { return (nil, nil) }
        if let value = response.sevenDay { return (value, now) }
        return (old, oldLastOK)
    }
    static func fiveHour(_ response: QuotaData, old: QuotaWindow?, oldLastOK: Date?,
                         wasNotApplicable: Bool, now: Date) -> (QuotaWindow?, Date?, Bool) {
        if response.fiveHourNotApplicable { return (nil, nil, true) }
        if let value = response.fiveHour { return (value, now, false) }
        if response.error == nil && response.fiveHourError != nil { return (old, oldLastOK, false) }
        return (old, oldLastOK, wasNotApplicable)
    }
}

// MARK: - 额度接口（wham/usage）+ 401 兜底刷新
//
// 实测（2026-09-26）返回旧格式 rate_limit.primary_window / secondary_window，
// 新格式 usage.limits[] 也一并兼容（与 CodexMeter 的 quota.ts 一致；同 code 新格式优先）。
// reset_at 兼容 epoch 秒 / epoch 毫秒（>10^10）/ ISO8601 字符串 / 缺失（用 reset_after_seconds 兜底）。
// 401 时才尝试刷新（距上次刷新尝试 >5 分钟，防刷新风暴）：POST auth.openai.com/oauth/token，
// 成功后原子写回 auth.json 并用新凭证重试一次额度请求。
// 重置卡明细另走 GET wham/rate-limit-reset-credits（认证头完全同款；401 不做兜底刷新，
// 避免新增写 auth.json 的路径，失败由调用方降级展示）。

private final class FetcherBoundedSession: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    static let maxBytes = 2 * 1024 * 1024

    private struct TaskState {
        var data = Data()
        var response: URLResponse?
        var overflow = false
        var completion: (Data?, HTTPURLResponse?, String?) -> Void
    }

    private let lock = NSLock()
    private var states: [Int: TaskState] = [:]
    private var session: URLSession!
    private let owned: Bool

    init(configuration: URLSessionConfiguration? = nil, owned: Bool = false) {
        self.owned = owned
        super.init()
        let config = (configuration?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func start(_ request: URLRequest, completion: @escaping (Data?, HTTPURLResponse?, String?) -> Void) {
        let task = session.dataTask(with: request)
        lock.lock()
        states[task.taskIdentifier] = TaskState(completion: completion)
        lock.unlock()
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        var shouldCancel = false
        if var st = states[dataTask.taskIdentifier] {
            st.response = response
            if response.expectedContentLength > Int64(Self.maxBytes) {
                st.overflow = true
                shouldCancel = true
            }
            states[dataTask.taskIdentifier] = st
        }
        lock.unlock()
        completionHandler(shouldCancel ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        var shouldCancel = false
        if var st = states[dataTask.taskIdentifier] {
            if st.data.count + data.count > Self.maxBytes {
                st.overflow = true
                st.data.removeAll(keepingCapacity: false)
                shouldCancel = true
            } else {
                st.data.append(data)
            }
            states[dataTask.taskIdentifier] = st
        }
        lock.unlock()
        if shouldCancel { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let state = states.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        if owned { session.finishTasksAndInvalidate() }
        guard let state = state else { return }
        let http = (state.response ?? task.response) as? HTTPURLResponse
        if state.overflow {
            state.completion(nil, http, "response too large")
        } else if let error = error {
            state.completion(nil, http, error.localizedDescription)
        } else {
            state.completion(state.data, http, nil)
        }
    }
}

enum Fetcher {
    static let usageURL = "https://chatgpt.com/backend-api/wham/usage"
    static let resetCreditsURL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
    static let tiboURL = "https://aihot.news/api/v1/codex-resets/recent"
    static let refreshURL = "https://auth.openai.com/oauth/token"
    // Codex CLI 公开 client_id（与官方 CLI 相同，非密钥）
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let refreshMinInterval: TimeInterval = 300

    private static let sharedSession = FetcherBoundedSession(owned: false)
    private static let refreshLock = NSLock()
    private static var lastRefreshAttempt: [String: TimeInterval] = [:]
    private static var pendingRefresh: [String: DispatchGroup] = [:]

    private static func perform(_ request: URLRequest, configuration: URLSessionConfiguration? = nil,
                                completion: @escaping (Data?, HTTPURLResponse?, String?) -> Void) {
        let session = configuration.map { FetcherBoundedSession(configuration: $0, owned: true) } ?? sharedSession
        session.start(request, completion: completion)
    }

    private static func nonNull(_ value: Any?) -> Any? {
        guard let value = value, !(value is NSNull) else { return nil }
        return value
    }

    static func fetchQuota(auth: CodexAuth.Snapshot? = CodexAuth.load(),
                           store: CredentialStore? = nil,
                           configuration: URLSessionConfiguration? = nil,
                           completion: @escaping (QuotaData) -> Void) {
        guard let auth = auth else {
            var e = QuotaData()
            e.error = "未找到 Codex 凭证（~/.codex/auth.json）"
            e.fiveHourError = e.error
            e.sevenDayError = e.error
            completion(e)
            return
        }
        // store 决定 401 时读写哪份凭据：默认 ~/.codex/auth.json；托管账号传自己的句柄
        let store = store ?? CodexAuthFileStore()
        requestUsage(usageURL, token: auth.tokens.accessToken, accountID: auth.tokens.accountID,
                     configuration: configuration) { obj, status, netErr in
            if status == 401 {
                attemptRefresh(auth: auth, store: store, configuration: configuration) { fresh, refreshErr, rotatedByRequest in
                    guard refreshErr == nil, let fresh = fresh else {
                        var e = QuotaData(email: auth.tokens.email)
                        e.error = refreshErr.map { "HTTP 401（\($0)）" }
                            ?? "HTTP 401（刷新后无可用凭证）"
                        e.fiveHourError = e.error
                        e.sevenDayError = e.error
                        e.credentialEvidence = .init(requested: auth.tokens, used: auth.tokens, rotatedByRequest: false)
                        completion(e)
                        return
                    }
                    requestUsage(usageURL, token: fresh.tokens.accessToken, accountID: fresh.tokens.accountID,
                                 configuration: configuration) { obj2, status2, err2 in
                        var result = finish(obj2, status: status2, err: err2, email: fresh.tokens.email)
                        result.credentialEvidence = .init(requested: auth.tokens, used: fresh.tokens, rotatedByRequest: rotatedByRequest)
                        completion(result)
                    }
                }
            } else {
                var result = finish(obj, status: status, err: netErr, email: auth.tokens.email)
                result.credentialEvidence = .init(requested: auth.tokens, used: auth.tokens, rotatedByRequest: false)
                completion(result)
            }
        }
    }

    static func finish(_ obj: [String: Any]?, status: Int?, err: String?,
                               email: String?) -> QuotaData {
        if status == 200, let obj = obj {
            return parseUsage(obj, now: Date(), email: email)
        }
        var e = QuotaData(email: email)
        if let err = err { e.error = err } else { e.error = "HTTP \(status ?? 0)" }
        e.fiveHourError = e.error
        e.sevenDayError = e.error
        return e
    }

    static func usageRequest(_ urlStr: String, token: String, accountID: String? = nil) -> URLRequest? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("codex-1", forHTTPHeaderField: "OpenAI-Beta")
        req.setValue("Codex Desktop", forHTTPHeaderField: "originator")
        req.setValue("CodexUsage/1.0", forHTTPHeaderField: "User-Agent")
        if let accountID = accountID, !accountID.isEmpty {
            req.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
        }
        return req
    }

    /// 认证 GET（额度与重置卡明细共用，header 与 wham/usage 完全同款）
    private static func requestUsage(_ urlStr: String, token: String, accountID: String? = nil,
                                     configuration: URLSessionConfiguration? = nil,
                                     completion: @escaping ([String: Any]?, Int?, String?) -> Void) {
        guard let req = usageRequest(urlStr, token: token, accountID: accountID) else {
            completion(nil, nil, "bad url"); return
        }
        perform(req, configuration: configuration) { data, http, err in
            let status = http?.statusCode
            if let err = err {
                completion(nil, status, err); return
            }
            guard let status = status else {
                completion(nil, nil, "no response"); return
            }
            if status != 200 {
                completion(nil, status, nil); return
            }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(nil, status, "bad response"); return
            }
            completion(obj, status, nil)
        }
    }

    /// 401 兜底刷新。成功返回最新快照与 nil 错误，失败返回原因（绝不包含任何 token 值）。
    /// store 决定读写对象：~/.codex/auth.json（Codex CLI 轮换优先）或 App 托管账号（唯一写者）；
    /// 轮换检查、冷却与账号隔离断言对两者一致。
    private static func attemptRefresh(auth: CodexAuth.Snapshot,
                                       store: CredentialStore,
                                       configuration: URLSessionConfiguration? = nil,
                                       mayStart: Bool = true,
                                       completion: @escaping (CodexAuth.Snapshot?, String?, Bool) -> Void) {
        guard let current = store.load() else {
            completion(nil, store.readFailureMessage, false); return
        }
        let oldID = CodexAuth.identity(auth)
        let isStable = oldID?.hasPrefix("account:") == true
        func sameWorkspaceIfPresent(_ fresh: CodexAuth.Snapshot) -> Bool {
            guard let oldAccount = auth.tokens.accountID, !oldAccount.isEmpty else { return true }
            return fresh.tokens.accountID == oldAccount
        }
        if !CodexAuth.sameAuth(auth.tokens, current.tokens) {
            // Codex CLI already rotated credentials after the failed request; verify account continuity.
            if isStable {
                guard CodexAuth.identity(current) == oldID else {
                    completion(nil, "账号已切换", false); return
                }
                completion(current, nil, false); return
            } else {
                guard sameWorkspaceIfPresent(current),
                      current.tokens.accessToken != auth.tokens.accessToken else {
                    completion(nil, "刷新后无可用凭证", false); return
                }
                completion(current, nil, false); return
            }
        }
        guard let rt = current.tokens.refreshToken, !rt.isEmpty else {
            completion(nil, "auth.json 中无 refresh_token", false); return
        }
        // 并发 401 只等前一次结束，然后重读自己的存储。不同存储之间不传递凭据。
        guard mayStart else {
            completion(nil, "刷新冷却中，5 分钟内已尝试过", false); return
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let refreshIdentity = oldID ?? "unknown"
        refreshLock.lock()
        let active = pendingRefresh[refreshIdentity]
        if active != nil || lastRefreshAttempt[refreshIdentity].map({ nowUptime - $0 < refreshMinInterval }) == true {
            refreshLock.unlock()
            let reread = {
                attemptRefresh(auth: auth, store: store, configuration: configuration, mayStart: false, completion: completion)
            }
            if let active { active.notify(queue: .global(qos: .utility), execute: reread) }
            else { reread() }
            return
        }
        let rotation = DispatchGroup()
        rotation.enter()
        pendingRefresh[refreshIdentity] = rotation
        lastRefreshAttempt[refreshIdentity] = nowUptime
        refreshLock.unlock()
        func finishRotation() {
            refreshLock.lock()
            pendingRefresh[refreshIdentity] = nil
            refreshLock.unlock()
            rotation.leave()
        }

        guard let url = URL(string: refreshURL) else {
            finishRotation()
            completion(nil, "bad url", false); return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let enc = rt.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? rt
        req.httpBody = "grant_type=refresh_token&client_id=\(clientID)&refresh_token=\(enc)"
            .data(using: .utf8)
        perform(req, configuration: configuration) { data, http, err in
            defer { finishRotation() }
            let status = http?.statusCode ?? 0
            guard err == nil, status == 200, let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = obj["access_token"] as? String, !access.isEmpty else {
                if refreshRejectedPermanently(status: status, data: data) { store.refreshRejectedPermanently(expected: current.tokens) }
                completion(nil, err ?? "刷新请求 HTTP \(status)", false)
                return
            }
            do {
                let write = try store.commitRotated(expected: current.tokens, accessToken: access,
                    refreshToken: obj["refresh_token"] as? String, idToken: obj["id_token"] as? String)
                if write.wrote { NSLog("[CodexUsage] OAuth credentials atomically updated") }
                else { NSLog("[CodexUsage] credentials changed during refresh; kept the latest stored value") }
                guard let fresh = store.load() else {
                    completion(nil, store.readFailureMessage, false); return
                }
                if isStable {
                    guard CodexAuth.identity(fresh) == oldID else {
                        completion(nil, "账号已切换", false); return
                    }
                } else {
                    guard fresh.tokens.accessToken == write.access, sameWorkspaceIfPresent(fresh) else {
                        completion(nil, "刷新后无可用凭证", false); return
                    }
                }
                var issued = current.tokens
                issued.accessToken = access
                if let refresh = obj["refresh_token"] as? String, !refresh.isEmpty { issued.refreshToken = refresh }
                if let id = obj["id_token"] as? String, !id.isEmpty { issued.idToken = id }
                completion(fresh, nil, write.wrote && CodexAuth.sameAuth(issued, fresh.tokens))
            } catch {
                NSLog("[CodexUsage] OAuth credential write failed: %@", error.localizedDescription)
                completion(nil, store.writeFailureMessage, false)
            }
        }
    }

    /// 续期被明确拒绝且不可恢复（refresh token 已轮换、过期或吊销）。网络错误、限流、
    /// 服务端 5xx 都不算——那些下次还能续。
    static func refreshRejectedPermanently(status: Int, data: Data?) -> Bool {
        guard status == 400 || status == 401 || status == 403,
              let data = data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (obj["error"] as? String)?.lowercased() == "invalid_grant"
    }

    /// App 内登录：授权码换 token（PKCE）。与 401 刷新同一端点、同一 bounded session。
    static func exchangeLoginCode(_ request: URLRequest?, configuration: URLSessionConfiguration? = nil,
                                  completion: @escaping (CodexAuth.Tokens?, String?) -> Void) {
        guard let request = request else { completion(nil, "bad url"); return }
        perform(request, configuration: configuration) { data, http, err in
            let status = http?.statusCode ?? 0
            guard err == nil, status == 200, let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = obj["access_token"] as? String, !access.isEmpty else {
                completion(nil, err ?? "登录请求 HTTP \(status)")
                return
            }
            let idToken = obj["id_token"] as? String
            completion(CodexAuth.Tokens(accessToken: access,
                refreshToken: obj["refresh_token"] as? String, idToken: idToken,
                email: CodexAuth.jwtEmail(idToken),
                accountID: CodexAuth.chatgptAccountID(idToken: idToken, accessToken: access)), nil)
        }
    }

    /// 兼容新旧两种额度格式；同一 code 新格式（usage.limits）优先
    static func parseUsage(_ obj: [String: Any], now: Date, email: String?) -> QuotaData {
        var out = QuotaData(email: email)
        out.planType = (obj["plan_type"] as? String) ?? (obj["planType"] as? String)
        if let raw = (obj["rate_limit_reset_credits"] as? [String: Any])?["available_count"] {
            out.resetCredits = CodexNumber.nonnegativeInteger(raw)
        }
        var byCode: [String: (used: Double, reset: Date?)] = [:]
        var errors = ["5h": "暂未提供", "7d": "暂未提供"]
        var sawFiveHourField = false
        var sawSevenDayField = false
        // 时长不在 5h/7d 范围、但用量有效的窗口（如 Free 套餐的 30 天）；已知窗口存在时它仍按未知报错
        var unknownWindow: OtherQuotaWindow?
        // 已知窗口自身解析失败（非数值时长、用量越界等）：这类响应不能被下面的其它窗口兜底掩盖
        var malformed = false

        // 旧格式（当前实际返回）：rate_limit.primary_window → 5h，secondary_window → 7d，
        // used_percent 直接是已用百分比；limit_window_seconds 用于校验窗口类型
        if let rl = obj["rate_limit"] as? [String: Any] {
            for (key, fallback) in [("primary_window", "5h"), ("secondary_window", "7d")] {
                guard let raw = nonNull(rl[key]) else { continue }
                guard let w = raw as? [String: Any] else { malformed = true; continue }
                var code = fallback
                if let rawSeconds = nonNull(w["limit_window_seconds"]) {
                    guard let seconds = CodexNumber.finite(rawSeconds), seconds >= 1, seconds < Double(Int.max) else {
                        malformed = true
                        errors[fallback] = "invalid \(fallback.uppercased()) window duration"
                        if fallback == "5h" { sawFiveHourField = true } else { sawSevenDayField = true }
                        continue
                    }
                    if abs(seconds - 18000) <= 60 { code = "5h" }
                    else if abs(seconds - 604800) <= 3600 { code = "7d" }
                    else {
                        if unknownWindow == nil, let used = CodexNumber.finite(w["used_percent"]), (0...100).contains(used) {
                            unknownWindow = OtherQuotaWindow(seconds: seconds, usedPercent: used, reset: resetDate(w, now: now))
                        } else {
                            malformed = true
                        }
                        errors[fallback] = "invalid \(fallback.uppercased()) window duration"
                        if fallback == "5h" { sawFiveHourField = true } else { sawSevenDayField = true }
                        continue
                    }
                }
                if code == "5h" { sawFiveHourField = true } else { sawSevenDayField = true }
                if let used = CodexNumber.finite(w["used_percent"]), (0...100).contains(used) {
                    byCode[code] = (used, resetDate(w, now: now))
                    errors[code] = ""
                } else {
                    malformed = true
                    errors[code] = "invalid \(code.uppercased()) used_percent"
                }
            }
        }
        // 新格式：usage.limits[]，percentUsed = min(100, used/limit×100)（同 code 覆盖旧格式）
        let usageNode = (obj["usage"] as? [String: Any]) ?? obj
        if let limits = usageNode["limits"] as? [[String: Any]] {
            for e in limits {
                guard let code = e["window"] as? String, code == "5h" || code == "7d" else { continue }
                if code == "5h" { sawFiveHourField = true } else { sawSevenDayField = true }
                guard let used = CodexNumber.finite(e["used"]), used >= 0,
                      let limit = CodexNumber.finite(e["limit"]), limit > 0 else {
                    malformed = true
                    if byCode[code] == nil { errors[code] = "invalid \(code.uppercased()) used/limit" }
                    continue
                }
                byCode[code] = (min(100, used / limit * 100), resetDate(e, now: now))
                errors[code] = ""
            }
        }

        // Pro capability fallback is deliberately restricted to a valid, explicitly timed
        // 7-day legacy window and an absent/null other window. Unknown or malformed
        // structures are not evidence that the 5-hour window is inapplicable.
        if let rl = obj["rate_limit"] as? [String: Any],
           ["pro", "prolite"].contains((out.planType ?? "").lowercased()),
           !sawFiveHourField, byCode["5h"] == nil, byCode["7d"] != nil {
            let windows = [rl["primary_window"], rl["secondary_window"]]
            let present = windows.compactMap { $0 as? [String: Any] }
            if present.count == 1, let seconds = CodexNumber.finite(present[0]["limit_window_seconds"]),
               abs(seconds - 604800) <= 3600,
               let used = CodexNumber.finite(present[0]["used_percent"]), (0...100).contains(used),
               windows.allSatisfy({ $0 == nil || $0 is NSNull || $0 is [String: Any] }) {
                out.fiveHourNotApplicable = true
            }
        }
        out.fiveHourUnavailable = !sawFiveHourField && !out.fiveHourNotApplicable
        out.sevenDayUnavailable = !sawSevenDayField
        if let v = byCode["5h"] { out.fiveHour = QuotaWindow(usedPercent: v.used, reset: v.reset) }
        else if !out.fiveHourNotApplicable { out.fiveHourError = errors["5h"] }
        if let v = byCode["7d"] { out.sevenDay = QuotaWindow(usedPercent: v.used, reset: v.reset) }
        else { out.sevenDayError = errors["7d"] }
        if out.fiveHour == nil && out.sevenDay == nil {
            out.error = [out.fiveHourError, out.sevenDayError].compactMap { $0 }.joined(separator: "; ")
        }
        // 整个响应没有 5h/7d 窗口、也没有任何解析错误，只有一个其它时长的有效窗口（实测：Free 套餐 30 天）：
        // 按该窗口展示，5h/7d 两个槽位按「此套餐不提供」处理，不算解析失败
        if byCode.isEmpty, !malformed, let unknown = unknownWindow {
            out.otherWindow = unknown
            out.fiveHourNotApplicable = true
            out.fiveHourUnavailable = false
            out.sevenDayUnavailable = false
            out.fiveHourError = nil; out.sevenDayError = nil; out.error = nil
        }
        return out
    }

    private static func resetDate(_ w: [String: Any], now: Date) -> Date? {
        if let d = Fmt.parseDateValue(nonNull(w["reset_at"]) ?? nonNull(w["resetAt"]) ?? nonNull(w["resets_at"])) { return d }
        let after = CodexNumber.finite(nonNull(w["reset_after_seconds"]) ?? nonNull(w["reset_after"])) ?? 0
        return after > 0 ? now.addingTimeInterval(after) : nil
    }

    /// 重置卡（额度重置卡）明细：GET wham/rate-limit-reset-credits（认证头与 wham/usage 同款）。
    /// 401 不做兜底刷新（避免新增写 auth.json 的路径），失败由调用方降级展示。
    static func fetchResetCards(auth: CodexAuth.Snapshot? = CodexAuth.load(),
                                configuration: URLSessionConfiguration? = nil,
                                completion: @escaping ([ResetCard]?, String?) -> Void) {
        guard let auth = auth else {
            completion(nil, "未找到 Codex 凭证（~/.codex/auth.json）"); return
        }
        requestUsage(resetCreditsURL, token: auth.tokens.accessToken, accountID: auth.tokens.accountID,
                     configuration: configuration) { obj, status, err in
            if let err = err { completion(nil, err); return }
            guard status == 200, let obj = obj else {
                completion(nil, "HTTP \(status ?? 0)"); return
            }
            let parsed = parseResetCards(obj, now: Date())
            completion(parsed.cards, parsed.error)
        }
    }

    /// 明细解析（与 CodexMeter parseResetCreditsPayload 口径一致）：容器字段兼容
    /// credits / reset_credits / resetCredits / data；有效卡 = status 为空或不在已失效
    /// 集合，且 expires_at > now；按过期时间升序；title 含 "Full reset" → "全额重置卡"。
    static func parseResetCards(_ obj: [String: Any], now: Date) -> (cards: [ResetCard]?, error: String?) {
        let invalid: Set<String> = ["redeemed", "used", "consumed", "expired", "unavailable"]
        let container = nonNull(obj["credits"]) ?? nonNull(obj["reset_credits"]) ?? nonNull(obj["resetCredits"]) ?? nonNull(obj["data"])
        guard let container = container else { return (nil, "missing card list") }
        guard let list = container as? [[String: Any]] else { return (nil, "invalid card list") }
        var cards: [ResetCard] = []
        for c in list {
            let status = ((c["status"] as? String) ?? "").lowercased()
            guard !invalid.contains(status) else { continue }
            guard let exp = Fmt.parseDateValue(nonNull(c["expires_at"]) ?? nonNull(c["expiresAt"])) else {
                return (nil, "invalid card expiration")
            }
            guard exp > now else { continue }
            let title = (c["title"] as? String) ?? ""
            let name = title.contains("Full reset") ? "全额重置卡"
                : (title.isEmpty ? "额度重置卡" : title)
            let id = (c["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let usable = status == "available" && (c["reset_type"] as? String) == "codex_rate_limits"
                && (c["is_supported_by_plan"] as? Bool) != false && !(id ?? "").isEmpty
            cards.append(ResetCard(expires: exp, name: name, id: id, usable: usable))
        }
        return (cards.sorted { $0.expires < $1.expires }, nil)
    }

    enum ResetUseResult: Equatable {
        case success, alreadyRedeemed, nothingToReset, noCredit, unknown
        var acknowledgesRedemption: Bool { self == .success || self == .alreadyRedeemed }
    }

    static func resetUseRequest(auth: CodexAuth.Snapshot, cardID: String, key: String) -> URLRequest? {
        guard !cardID.isEmpty, !key.isEmpty, let url = URL(string: resetCreditsURL + "/consume") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.httpMethod = "POST"
        req.setValue("Bearer \(auth.tokens.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("codex-1", forHTTPHeaderField: "OpenAI-Beta")
        req.setValue("Codex Desktop", forHTTPHeaderField: "originator")
        req.setValue("CodexUsage/1.0", forHTTPHeaderField: "User-Agent")
        if let account = auth.tokens.accountID, !account.isEmpty { req.setValue(account, forHTTPHeaderField: "ChatGPT-Account-ID") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["redeem_request_id": key, "credit_id": cardID])
        return req.httpBody == nil ? nil : req
    }

    static func parseResetUseResponse(status: Int?, data: Data?) -> ResetUseResult {
        guard status == 200, let data = data,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let code = obj["code"] as? String else { return .unknown }
        switch code {
        case "reset": return .success
        case "already_redeemed": return .alreadyRedeemed
        case "nothing_to_reset": return .nothingToReset
        case "no_credit": return .noCredit
        default: return .unknown
        }
    }

    static func useResetCard(auth: CodexAuth.Snapshot, cardID: String, key: String,
                             configuration: URLSessionConfiguration? = nil,
                             completion: @escaping (ResetUseResult) -> Void) {
        guard let req = resetUseRequest(auth: auth, cardID: cardID, key: key) else { completion(.unknown); return }
        perform(req, configuration: configuration) { data, http, err in
            guard err == nil else { completion(.unknown); return }
            completion(parseResetUseResponse(status: http?.statusCode, data: data))
        }
    }

    /// Tibo 重置动态（AIHOT v1 公开接口，匿名只读、无需凭据）。每 5 分钟轮询一次并带上
    /// 上次响应的 ETag：304 = 内容未变，视为有效成功（服务端自证数据仍当前）。
    static func fetchTiboResets(etag: String? = nil, configuration: URLSessionConfiguration? = nil,
                                completion: @escaping (TiboFetchOutcome) -> Void) {
        guard let url = URL(string: tiboURL) else {
            completion(.failure("bad url")); return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData   // ETag/304 语义自己管，不用 URLCache
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // AIHOT 对未声明压缩支持的请求返回 406，URLSession 自动解压 gzip。
        req.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        req.setValue("CodexUsage/1.0 (menubar; data source aihot.news)", forHTTPHeaderField: "User-Agent")
        if let etag = etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        perform(req, configuration: configuration) { data, http, err in
            let status = http?.statusCode
            if let err = err { completion(.failure(err)); return }
            guard let status = status else { completion(.failure("no response")); return }
            if status == 304 {
                completion(etag != nil ? .unchanged : .failure("HTTP 304"))
                return
            }
            guard status == 200 else { completion(.failure("HTTP \(status)")); return }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(.failure("bad response")); return
            }
            let parsed = parseTiboResets(obj)
            guard let events = parsed.events else {
                completion(.failure(parsed.error ?? "parse failed")); return
            }
            let newETag = http?.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
            completion(.fresh(events, checkedAt: parsed.checkedAt, etag: newETag?.isEmpty == false ? newETag : nil))
        }
    }

    /// 解析（严格性对齐重置卡）：events 容器缺失/类型错 → 整体失败；单条缺 title/status
    /// → 跳过该条（新闻展示，单条脏数据不值得毁掉整个区块）。checkedAt 是 AIHOT 的
    /// 核验水位（非请求时间），仅进 status.json。确认原帖与部分账号到账核验分开处理。
    static func parseTiboResets(_ obj: [String: Any]) -> (events: [TiboEvent]?, checkedAt: Date?, error: String?) {
        guard let list = obj["events"] as? [[String: Any]] else {
            return (nil, nil, "missing or invalid events")
        }
        func nonEmpty(_ s: String?) -> String? {
            guard let trimmed = s?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        var events: [TiboEvent] = []
        for e in list {
            guard let title = nonEmpty(e["title"] as? String),
                  let status = nonEmpty(e["status"] as? String) else { continue }
            let estimate = e["estimate"] as? [String: Any]
            let presentation = e["presentation"] as? [String: Any]
            let posts = e["posts"] as? [[String: Any]] ?? []
            let evidence = (e["confirmationBasis"] as? String).flatMap(TiboEvent.Evidence.init(rawValue:))
            let confirmedAt = Fmt.parseDateValue(e["confirmedAt"])
            let original = posts.first { ["预告", "发卡预告"].contains($0["stage"] as? String ?? "") }
            let confirmation = posts.first { post in
                guard let confirmedAt else { return false }
                return Fmt.parseDateValue(post["publishedAt"]) == confirmedAt
            }
            // 部分到账可能仅有原来的预告帖，不能把它当成确认帖。
            let source = status == "confirmed" ? confirmation : (original ?? posts.first)
            let postLink = nonEmpty(source?["url"] as? String).flatMap { Fmt.webURL($0) != nil ? $0 : nil }
            let day = nonEmpty(e["occurredOn"] as? String).flatMap { value -> String? in
                guard value.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
                return String(value.suffix(5))
            }
            events.append(TiboEvent(
                id: (e["id"] as? String) ?? "",
                type: (e["type"] as? String) ?? "",
                status: status,
                title: title,
                estimateLabel: nonEmpty(estimate?["label"] as? String),
                estimateFrom: estimate.flatMap { Fmt.parseDateValue($0["from"]) },
                estimateThrough: estimate.flatMap { Fmt.parseDateValue($0["through"]) },
                presentationStatus: nonEmpty(presentation?["status"] as? String),
                occurredAt: confirmedAt ?? Fmt.parseDateValue(e["createdAt"]),
                link: postLink ?? nonEmpty(e["url"] as? String) ?? "",
                evidence: evidence, announcementPostID: nonEmpty(original?["id"] as? String),
                confirmedByTibo: evidence == .sourcePost && confirmation?["author"] as? String == "thsottiaux",
                occurrenceDay: day,
                audience: nonEmpty(presentation?["audienceZh"] as? String) ?? nonEmpty(e["scope"] as? String)
            ))
        }
        return (events, Fmt.parseDateValue(obj["checkedAt"]), nil)
    }
}

// MARK: - Tibo 重置动态菜单区块（AIHOT codex-resets）

enum TiboDisplay {
    /// 只摘要最近一个预告。确认可能沿用事件 ID，也可能带着同一个预告帖另发。
    /// 过窗、推算和到账回执均不代表当前账号已恢复额度。
    typealias Row = (text: String, link: String, confirmed: Bool, event: TiboEvent?)
    static func rows(_ events: [TiboEvent], now: Date) -> [Row] {
        guard !events.isEmpty else { return [("暂无重置动态", "", false, nil)] }
        var out: [Row] = []
        let confirmed = events.filter { $0.status == "confirmed" && ($0.occurredAt ?? now) <= now }
        for e in events.filter({ e in
            e.status == "announced" && e.presentationStatus != "likely_completed" &&
            !confirmed.contains { $0.resolves(e) }
        })
            .sorted(by: windowDesc).prefix(1) {
            var s = e.estimateLabel.map { "预估 \($0)" } ?? e.title
            if e.presentationStatus == "expired_unconfirmed" || (e.estimateThrough.map { $0 < now } ?? false) {
                s += "（窗口已过，待确认）"
            }
            out.append((text: s, link: e.link, confirmed: false, event: e))
        }
        for event in confirmed.sorted(by: timeDesc) {
            let day = event.occurrenceDay ?? event.occurredAt.map { Fmt.day($0) } ?? ""
            out.append((text: (day.isEmpty ? "" : day + " ") + event.title, link: event.link, confirmed: true, event: event))
        }
        // 有事件但不满足任何展示条件（如仅剩窗口已过的 likely_completed 预告）→ 占位行，
        // 不能让卡片只剩标题的空白（与 AIHOT 页「当前没有等待生效的重置」同语义）
        if out.isEmpty { return [("暂无等待生效的重置", "", false, nil)] }
        return out
    }

    /// announced 排序键：预估窗口开始时间（缺窗口回退 occurredAt）
    private static func windowDesc(_ a: TiboEvent, _ b: TiboEvent) -> Bool {
        (a.estimateFrom ?? a.occurredAt ?? .distantPast) > (b.estimateFrom ?? b.occurredAt ?? .distantPast)
    }

    private static func timeDesc(_ a: TiboEvent, _ b: TiboEvent) -> Bool {
        (a.occurredAt ?? .distantPast) > (b.occurredAt ?? .distantPast)
    }
}

// MARK: - 菜单栏堆叠两行文字渲染

/// 按界面展示的剩余百分比整数分档；标签与中间档继续使用系统文本色。
enum RemainingColorTier: Equatable {
    case green, normal, orange, red

    init(remaining: Int?) {
        guard let remaining = remaining else { self = .normal; return }
        switch remaining {
        case 80...: self = .green
        case 40..<80: self = .normal
        case 20..<40: self = .orange
        default: self = .red
        }
    }

    private static let greenLight = PanelVisuals.rgb(0x3E8660)
    private static let greenDark = PanelVisuals.rgb(0x96CDA7)
    private static let orangeLight = PanelVisuals.rgb(0xB46539)
    private static let orangeDark = PanelVisuals.rgb(0xE5A37D)
    private static let redLight = PanelVisuals.rgb(0xC8404A)
    private static let redDark = PanelVisuals.rgb(0xF08B94)

    private static let greenDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? greenDark : greenLight
    }
    private static let orangeDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? orangeDark : orangeLight
    }
    private static let redDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? redDark : redLight
    }

    func color(for appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        switch self {
        case .green: return dark ? Self.greenDark : Self.greenLight
        case .normal: return .labelColor
        case .orange: return dark ? Self.orangeDark : Self.orangeLight
        case .red: return dark ? Self.redDark : Self.redLight
        }
    }

    /// 动态颜色：不钉死绘制外观，由系统在每条菜单栏绘制时按该栏外观解析——
    /// 双屏两条栏底色不同（扩展屏全屏深色栏 + 主屏浅色栏）也能各自正确
    func color() -> NSColor {
        switch self {
        case .green: return Self.greenDynamic
        case .normal: return .labelColor
        case .orange: return Self.orangeDynamic
        case .red: return Self.redDynamic
        }
    }
}

enum StackImage {
    struct Line {
        let label: String
        let value: String
        let remaining: Int?

        static func quota(label: String, usedPercent: Double?, stale: Bool, reset: Date?, now: Date) -> Line {
            let elapsed = reset.map { $0 <= now } == true
            let remaining = elapsed ? nil : Fmt.remaining(usedPercent)
            return Line(label: stale || elapsed ? "⚠ " + label : label,
                        value: remaining.map { "\($0)%" } ?? "--", remaining: remaining)
        }
    }

    static func make(line1: Line, line2: Line?, appearance: NSAppearance? = nil, bell: Bool = false) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold)
        func attributed(_ string: String, color: NSColor = .labelColor) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        }
        let warning = attributed("⚠", color: RemainingColorTier.orange.color())
        let rows = ([line1] + (line2.map { [$0] } ?? [])).map { line in
            let isStale = line.label.hasPrefix("⚠ ")
            let label = attributed(isStale ? String(line.label.dropFirst(2)) : line.label)
            let valueColor: NSColor = line.value == "--" ? .tertiaryLabelColor
                : RemainingColorTier(remaining: line.remaining).color()
            return (isStale: isStale, label: label, value: attributed(line.value, color: valueColor))
        }
        // 每行按实际字形排。警告和第三位数字只在需要时占空间。
        let warningWidth = ceil(warning.size().width) + 1
        let positions = rows.map { row -> (label: CGFloat, value: CGFloat, end: CGFloat) in
            let start: CGFloat = row.isStale ? warningWidth : 0
            let value = start + ceil(row.label.size().width) + 1
            return (start, value, value + ceil(row.value.size().width))
        }
        let valueRight = positions.map(\.end).max() ?? 0
        let bellInk = NSColor(name: nil) { appearance in
            PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0x79BCFF : 0x0063C7)
        }
        let glyph = bell ? NSImage(systemSymbolName: "bell.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
                .applying(.init(paletteColors: [bellInk]))) : nil
        // 铃铛独占最左侧一列，警告、标签和数字整体右移。无未读时不留空位。
        let leadingWidth = glyph.map { ceil($0.size.width) + 3 } ?? 0
        // 单窗口只使用现有文字的宽度。过期和未知不绘制，避免误读为零。
        let barRemaining = line2 == nil && !rows[0].isStale ? line1.remaining : nil
        let singleRowY: CGFloat = barRemaining == nil ? 5.5 : 8
        let draw = {
            if let value = barRemaining {
                let track = NSRect(x: leadingWidth, y: 3, width: valueRight, height: 2.5)
                let path = NSBezierPath(roundedRect: track, xRadius: 1.25, yRadius: 1.25)
                NSColor.labelColor.withAlphaComponent(0.22).setFill()
                path.fill()
                if value > 0 {
                    var fill = track
                    fill.size.width *= CGFloat(min(value, 100)) / 100
                    let radius = min(fill.width, fill.height) / 2
                    RemainingColorTier(remaining: value).color().setFill()
                    NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
                }
            }
            if let glyph {
                glyph.draw(at: NSPoint(x: 0, y: floor((21 - glyph.size.height) / 2)),
                           from: .zero, operation: .sourceOver, fraction: 1)
            }
            for (index, row) in rows.enumerated() {
                let y: CGFloat = rows.count == 1 ? singleRowY : (index == 0 ? 10.5 : 0.5)
                if row.isStale { warning.draw(at: NSPoint(x: leadingWidth, y: y)) }
                row.label.draw(at: NSPoint(x: leadingWidth + positions[index].label, y: y))
                row.value.draw(at: NSPoint(x: leadingWidth + positions[index].value, y: y))
            }
        }
        let img = NSImage(size: NSSize(width: leadingWidth + valueRight + 1, height: 21), flipped: false) { _ in
            // 正常时不钉死绘制外观，由系统按每条菜单栏各自解析动态颜色，兼容双屏不同底色。
            // 显式外观仅供离线像素测试使用，生产渲染始终跟随菜单栏自身外观。
            if let appearance = appearance {
                appearance.performAsCurrentDrawingAppearance(draw)
            } else {
                draw()
            }
            return true
        }
        img.isTemplate = false   // 保留百分比的柔彩色
        img.cacheMode = .never   // 小图直接重绘，避免菜单栏外观变化后复用旧颜色位图
        return img
    }
}

// MARK: - 格式化

enum Fmt {
    /// 剩余百分比（整数，100 − used_percent，夹在 0-100）
    static func remaining(_ usedPercent: Double?) -> Int? {
        guard let u = usedPercent else { return nil }
        let r = Int((100 - u).rounded())
        return max(0, min(100, r))
    }
    static func remainingPct(_ usedPercent: Double?) -> String {
        guard let r = remaining(usedPercent) else { return "--" }
        return "\(r)%"
    }
    static func remainingInt(_ w: QuotaWindow?) -> Int {
        remaining(w?.usedPercent) ?? -1
    }
    // 展示用 formatter 按线程缓存（无锁线程安全）且使用 autoupdatingCurrent 跟随系统时区变化
    private static func zhFormatter(_ format: String) -> DateFormatter {
        let key = "CodexUsage.Fmt.zh.\(format)"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = format
        dict[key] = f
        return f
    }

    static func time(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return zhFormatter("HH:mm").string(from: d)
    }
    static func dayTime(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return zhFormatter("MM-dd HH:mm").string(from: d)
    }
    static func quotaReset(_ d: Date) -> String {
        zhFormatter("MM-dd EEE HH:mm").string(from: d)
    }
    static func day(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return zhFormatter("MM-dd").string(from: d)
    }
    /// 临期提示条在本地时间 72 小时内只需月日，确认框和远期卡始终保留完整日期。
    static func expires(_ d: Date, compact: Bool = false) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return zhFormatter("'今天' HH:mm").string(from: d) }
        if cal.isDateInTomorrow(d) { return zhFormatter("'明天' HH:mm").string(from: d) }
        return zhFormatter(compact ? "MM/dd HH:mm" : "yyyy-MM-dd HH:mm").string(from: d)
    }
    /// 第三方内容（AIHOT 事件）的链接只允许 http/https 打开，其他 scheme 一律拒绝
    static func webURL(_ s: String) -> URL? {
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }
    /// token 数量缩写（B/M/K）：9,999 以内原样 / 123.4K / 1.23M / 1.23B（末尾多余的 .0 去掉）
    static func tokensAbbr(_ v: Double?) -> String {
        guard let raw = v, raw.isFinite else { return "--" }
        let v = max(0, raw)
        if v >= 1_000_000_000 { return trim(v / 1_000_000_000, 2) + "B" }
        if v >= 1_000_000 { return trim(v / 1_000_000, 2) + "M" }
        if v >= 10_000 { return trim(v / 1_000, 1) + "K" }
        return String(format: "%.0f", v)
    }

    // MARK: 模型响应 / 缓存命中卡数值格式化（无证据显 —，空周期由调用方给 --）
    /// 加权 tok/s：整数；无耗时证据 → —
    static func runTps(_ s: ModelRunStats) -> String {
        s.weightedTps.map { String(format: "%.0f", $0) } ?? "—"
    }
    /// 中位耗时：一位小数秒（5.3s）；直方图无质量 → —
    static func runMedian(_ s: ModelRunStats) -> String {
        s.medianSeconds.map { String(format: "%.1fs", $0) } ?? "—"
    }
    /// 命中率：整数百分比（96%）；无缓存证据 → —
    static func runHitRate(_ s: ModelRunStats) -> String {
        s.cacheHitRate.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
    }
    /// 请求数 = 有效记录数（整数）
    static func runRequests(_ s: ModelRunStats) -> String {
        String(Int(s.requests))
    }
    private static func trim(_ x: Double, _ digits: Int) -> String {
        var s = String(format: "%.\(digits)f", x)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
    /// 按线程缓存的带毫秒 ISO8601DateFormatter（零锁竞争，跨线程安全）
    static var isoFrac: ISO8601DateFormatter {
        let key = "CodexUsage.Fmt.isoFrac"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? ISO8601DateFormatter { return cached }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        dict[key] = f
        return f
    }
    private static var isoPlain: ISO8601DateFormatter {
        let key = "CodexUsage.Fmt.isoPlain"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? ISO8601DateFormatter { return cached }
        let f = ISO8601DateFormatter()
        dict[key] = f
        return f
    }
    /// 带毫秒 ISO8601 格式化（线程安全，供 auth.json last_refresh 写回等使用）
    static func isoFracStamp(_ d: Date) -> String { isoFrac.string(from: d) }
    /// status.json / 诊断用的无毫秒 ISO8601（按线程缓存，供 writeStatus 每轮刷新复用）
    static func isoStamp(_ d: Date?) -> String { d.map { isoPlain.string(from: $0) } ?? "" }
    /// ISO8601 字符串（带/不带毫秒）→ Date；外部会话 timestamp 字段用
    static func iso(_ s: String?) -> Date? {
        guard let s = s else { return nil }
        return isoFrac.date(from: s) ?? isoPlain.date(from: s)
    }
    private static var isoNoZone: DateFormatter {
        let key = "CodexUsage.Fmt.isoNoZone"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        dict[key] = f
        return f
    }
    /// reset_at 兼容：epoch 秒 / epoch 毫秒（>10^10）/ ISO8601 字符串
    static func parseDateValue(_ v: Any?) -> Date? {
        if v is NSNumber {
            guard let s = CodexNumber.finite(v), s > 0 else { return nil }
            return Date(timeIntervalSince1970: s > 10_000_000_000 ? s / 1000 : s)
        }
        if let str = v as? String, !str.isEmpty {
            if let d = isoFrac.date(from: str) { return d }
            if let d = isoPlain.date(from: str) { return d }
            if let d = isoNoZone.date(from: str) { return d }
        }
        return nil
    }
}


// 从应用直接启动更新子进程，保留 TCC 的责任应用归属。
// nohup 与独立的临时脚本确保应用退出换包后，子进程仍能完成更新或回滚。
// 进度在下拉面板内原位展示（更新按钮变进度行），不弹独立窗口、不抢占焦点：
// 任务与 UI 解耦，关闭面板不影响更新，重开面板时根据这里的状态恢复进度行；
// 失败另用 alert 兜底，因为那一刻面板可能已经关闭。
final class UpdateProgressController: NSObject {
    static let shared = UpdateProgressController()
    static let didChangeNotification = Notification.Name("CodexUsage.UpdateProgress.didChange")

    enum Phase: Equatable {
        case idle, preparing, downloading, verifying, staging, installing, finished, failed
    }

    private(set) var phase: Phase = .idle
    private(set) var fraction: Double = 0   // 仅 downloading 阶段有意义，0–100
    /// 进行中（含安装重启阶段）；失败/结束后恢复为可点击的更新按钮
    var isActive: Bool { [.preparing, .downloading, .verifying, .staging, .installing].contains(phase) }
    var statusLine: String {
        switch phase {
        case .idle: return ""
        case .preparing: return "正在准备更新…"
        case .downloading: return "正在下载更新… \(Int(fraction))%"
        case .verifying: return "正在校验更新…"
        case .staging: return "正在准备安装…"
        case .installing: return "正在安装并重启…"
        case .finished: return "更新完成，正在重启…"
        case .failed: return "更新失败"
        }
    }
    /// 安装阶段的重启预告：用户需要知道应用即将自己退出，不是异常消失
    var detailLine: String? {
        phase == .installing ? "应用将自动退出并重启，无需手动操作" : nil
    }

    private static let safetyTimeout: TimeInterval = 10 * 60
    private static let percentRegex = try? NSRegularExpression(pattern: #"([0-9]+(?:\.[0-9]+)?)%"#)

    private var timer: Timer?
    private var directory: URL?
    private var process: Process?
    private var startedAtUptime: TimeInterval?

    func start(script: String, targetTag: String, appPath: String) {
        guard !isActive else { return }   // 进度行已替换按钮，这里再兜底防重入
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usage-update-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directory = dir
            let copiedScript = dir.appendingPathComponent("update.sh")
            try FileManager.default.copyItem(atPath: script, toPath: copiedScript.path)
            let wrapper = dir.appendingPathComponent("run.sh")
            let wrapperText = """
            #!/bin/bash
            cd "$1" || exit 1
            export UPDATE_PROGRESS_FILE="$1/progress"
            /bin/bash "$1/update.sh" "$2" "$3" > "$1/log" 2>&1
            result=$?
            # 先写临时文件再 mv：轮询方读到空 result 不会误判为失败
            printf '%s' "$result" > "$1/.result.tmp"
            /bin/mv "$1/.result.tmp" "$1/result"
            if [ "$result" -ne 0 ] && /usr/bin/grep -q '4/5' "$1/log"; then
                detail=$(/usr/bin/grep '!!' "$1/log" | /usr/bin/tail -1)
                /usr/bin/osascript - "${detail:-更新未完成，请查看日志。}" "$1/log" <<'APPLESCRIPT' >/dev/null 2>&1
            on run argv
                display dialog ((item 1 of argv) & return & return & "日志：" & (item 2 of argv)) with title "更新失败" buttons {"好"} default button 1 with icon caution
            end run
            APPLESCRIPT
            fi
            if [ "$result" -eq 0 ]; then /bin/sleep 5; /bin/rm -rf "$1"; fi
            exit "$result"
            """
            try wrapperText.write(to: wrapper, atomically: true, encoding: .utf8)
            phase = .preparing
            fraction = 0
            notify()
            let launch = Process()
            launch.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            launch.arguments = ["/bin/bash", wrapper.path, dir.path, targetTag, appPath]
            launch.currentDirectoryURL = dir
            launch.standardInput = FileHandle.nullDevice
            launch.standardOutput = FileHandle.nullDevice; launch.standardError = FileHandle.nullDevice
            launch.terminationHandler = { [weak self] terminated in
                DispatchQueue.main.async {
                    self?.handleProcessTermination(terminated)
                }
            }
            try launch.run()
            process = launch
            startedAtUptime = ProcessInfo.processInfo.systemUptime
            let pollTimer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.refresh() }
            RunLoop.main.add(pollTimer, forMode: .common)
            timer = pollTimer
        } catch {
            finishError("无法启动更新，请稍后重试。")
        }
    }

    static func hasLogMarker(_ marker: String, in log: String) -> Bool {
        log.split(whereSeparator: \.isNewline).contains { $0.hasPrefix(marker) }
    }

    static func parsePhase(log: String, progress: String?) -> (phase: Phase, fraction: Double?)? {
        if hasLogMarker("==> 4/5 ", in: log) || hasLogMarker("==> 5/5 ", in: log) {
            return (.installing, nil)
        }
        if hasLogMarker("==> 3/5 ", in: log) {
            return (.staging, nil)
        }
        if hasLogMarker("==> 2/5 ", in: log) {
            return (.verifying, nil)
        }
        if hasLogMarker("==> 下载 ", in: log) {
            var value: Double?
            if let text = progress, !text.isEmpty, let regex = Self.percentRegex {
                let tail = text.count > 512 ? String(text.suffix(512)) : text
                if let match = regex.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
                   let range = Range(match.range(at: 1), in: tail) {
                    value = Double(tail[range])
                }
            }
            return (.downloading, value)
        }
        return nil
    }

    private static func readTail(of url: URL, maxBytes: Int = 512) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        let start = end > UInt64(maxBytes) ? end - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func handleProcessTermination(_ terminated: Process) {
        guard process === terminated else { return }
        process = nil
        guard isActive else { return }
        refresh()
        guard isActive else { return }
        finishError("更新进程异常退出（退出码 \(terminated.terminationStatus)），请查看日志。")
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    private func setPhase(_ newPhase: Phase, fraction newFraction: Double? = nil) {
        let changed = phase != newPhase || (newFraction.map { $0 != fraction } ?? false)
        phase = newPhase
        if let newFraction = newFraction { fraction = newFraction }
        if changed { notify() }
    }

    private func refresh() {
        guard let dir = directory else { return }
        let log = (try? String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)) ?? ""
        let progress = Self.hasLogMarker("==> 下载 ", in: log)
            ? Self.readTail(of: dir.appendingPathComponent("progress"), maxBytes: 512)
            : nil
        if let parsed = Self.parsePhase(log: log, progress: progress) {
            setPhase(parsed.phase, fraction: parsed.fraction)
        }
        if let result = try? String(contentsOf: dir.appendingPathComponent("result"), encoding: .utf8) {
            let code = result.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { return }   // result 尚未写完整，下轮再读
            timer?.invalidate(); timer = nil
            process = nil
            startedAtUptime = nil
            if code == "0" {
                // 正常路径下旧进程已被脚本替换重启，走不到这里；兜底停止轮询
                directory = nil
                setPhase(.finished)
            } else if Self.hasLogMarker("==> 4/5 ", in: log) || Self.hasLogMarker("==> 5/5 ", in: log) {
                // 停机/换包阶段失败由 wrapper 弹系统对话框兜底（那一刻本进程可能已被替换），
                // 这里只恢复面板按钮状态，不重复弹模态框
                directory = nil
                setPhase(.failed)
            } else {
                let detail = log.components(separatedBy: .newlines).last(where: { $0.contains("!!") }) ?? "更新未完成，请查看日志。"
                finishError(detail.replacingOccurrences(of: "!! ", with: ""))
            }
            return
        }
        if let startedAt = startedAtUptime, ProcessInfo.processInfo.systemUptime - startedAt >= Self.safetyTimeout {
            finishError("更新超时，请检查网络或查看日志后重试。")
        }
    }

    private func finishError(_ detail: String) {
        timer?.invalidate(); timer = nil
        process = nil
        startedAtUptime = nil
        phase = .failed
        notify()   // 先恢复面板里的更新按钮，再模态弹窗
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = "更新失败"; alert.informativeText = detail
        if let dir = directory { alert.informativeText += "\n\n日志：\(dir.appendingPathComponent("log").path)" }
        alert.addButton(withTitle: "好"); alert.runModal()
        directory = nil
    }

    /// 视觉预览专用：不启动子进程，仅呈现进行中的进度行。
    func simulateForPreview(phase previewPhase: Phase, fraction previewFraction: Double) {
        phase = previewPhase
        fraction = previewFraction
    }
}

/// 下拉面板内的更新进度行：原位替换「新版本可用」按钮。
/// 自身订阅进度通知刷新文本与进度条，避免每 0.25s 重建整个面板；
/// 面板关闭后重开，rebuildContent 会新建本行并同步到当前进度。
final class UpdateProgressRowView: NSView {
    private let status = PanelUI.label("", size: 12, weight: .semibold, wrapping: false)
    private let detail = PanelUI.label("", size: 10, color: .secondaryLabelColor)
    private let bar = NSProgressIndicator()
    private var observer: NSObjectProtocol?
    var onHeightMayChange: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        bar.style = .bar
        bar.translatesAutoresizingMaskIntoConstraints = false
        let stack = PanelUI.stack(spacing: 6)
        PanelUI.addFullWidth(status, to: stack)
        PanelUI.addFullWidth(bar, to: stack)
        PanelUI.addFullWidth(detail, to: stack)
        addSubview(stack)
        PanelUI.pin(stack, to: self)
        observer = NotificationCenter.default.addObserver(
            forName: UpdateProgressController.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.sync() }
        sync()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func sync() {
        let controller = UpdateProgressController.shared
        let wasHidden = detail.isHidden
        status.stringValue = controller.statusLine
        detail.stringValue = controller.detailLine ?? ""
        detail.isHidden = controller.detailLine == nil
        if controller.phase == .downloading {
            if bar.isIndeterminate { bar.stopAnimation(nil) }
            bar.isIndeterminate = false
            bar.minValue = 0; bar.maxValue = 100
            bar.doubleValue = controller.fraction
        } else {
            if !bar.isIndeterminate { bar.isIndeterminate = true }
            bar.startAnimation(nil)
        }
        if wasHidden != detail.isHidden {
            onHeightMayChange?()
        }
    }
}

// MARK: - 版本与更新检查（成熟项目惯例，Sparkle 生态同款语义：只认 GitHub Release，
// 不认 main 分支 commit——日常 push 与用户无关，发布了更高版本才提示。
// build.sh 打包时写 Info.plist 自定义键；就地更新脚本随包内置，见 Resources/update.sh）

/// 构建版本：build.sh 打包时写入产物 Info.plist 自定义键（CUBuildVersion，git describe），
/// 运行时读 Bundle。仓库模板没有该键 → 非 build.sh 产物（直接 swiftc 的裸二进制）为 unknown，
/// 此时更新检查自然禁用、菜单显示「版本 unknown」。不生成第二个 .swift：多文件编译下
/// 只有 main.swift 允许 top-level 代码，本文件的命令行入口依赖 top-level。
enum BuildInfo {
    static let version = (Bundle.main.infoDictionary?["CUBuildVersion"] as? String) ?? "unknown"
}

/// 更新判定的纯逻辑：Release 版本号比较（--self-test 覆盖）。
/// 提示的唯一触发条件是「GitHub 发布了更高版本的 Release」；commit hash 回答的是
/// 「分支动没动」，不代表存在可安装的新版本。
enum UpdateCheck {
    static let apiURL = URL(string: "https://api.github.com/repos/JUNX7764/Codexusage/releases?per_page=20")!
    static let releasesPage = URL(string: "https://github.com/JUNX7764/Codexusage/releases")!
    /// GitHub 匿名限额 60 次/小时/IP，30 分钟一查仅 2 次/小时；ETag/304 条件请求不耗配额
    static let interval: TimeInterval = 30 * 60

    /// 版本号归一化：v1.0.1 / v1.0.1-3-gabc / v1.0.1-dirty → [1, 0, 1]；
    /// 破折号后缀（预发布/dirty/git describe 尾巴）丢弃，任一段非数字视为无法比较
    static func normalized(_ v: String) -> [Int]? {
        var core = v.trimmingCharacters(in: .whitespaces).lowercased()
        guard !core.isEmpty else { return nil }
        if core.hasPrefix("v") { core.removeFirst() }
        if let dash = core.firstIndex(of: "-") { core = String(core[..<dash]) }
        guard !core.isEmpty else { return nil }
        var parts: [Int] = []
        for seg in core.split(separator: ".") {
            guard let n = Int(seg), n >= 0 else { return nil }
            parts.append(n)
        }
        return parts.isEmpty ? nil : parts
    }

    /// 已装版本是否低于远端 Release 版本。任一侧无法解析（unknown / 裸二进制 / 非法 tag）
    /// = 不提示；逐段数值比较（1.10 > 1.9），短侧补 0（1.2 == 1.2.0）
    static func isOutdated(local: String, remote: String) -> Bool {
        guard var l = normalized(local), var r = normalized(remote) else { return false }
        if l.count < r.count { l.append(contentsOf: repeatElement(0, count: r.count - l.count)) }
        if r.count < l.count { r.append(contentsOf: repeatElement(0, count: l.count - r.count)) }
        for i in 0..<l.count where l[i] != r[i] {
            return l[i] < r[i]
        }
        return false
    }

    /// 选出语义版本号最高的可安装 Release；空 Release 或附件上传不完整时跳过，
    /// 与 update.sh 选择同一个可安装版本，避免提示后下载 404 或被旧分支补丁覆盖。
    static func latestDownloadableRelease(in releases: [[String: Any]]) -> (tag: String, notes: String)? {
        var best: (tag: String, notes: String)?
        for release in releases {
            guard let tag = release["tag_name"] as? String,
                  tag.range(of: "^v?[0-9]+(\\.[0-9]+)+$", options: .regularExpression) != nil,
                  release["draft"] as? Bool != true, release["prerelease"] as? Bool != true
            else { continue }
            let assets = release["assets"] as? [[String: Any]] ?? []
            let names = Set(assets.compactMap { $0["name"] as? String })
            guard names.contains("CodexUsage.zip") && names.contains("CodexUsage.zip.sha256") else { continue }
            if let current = best {
                if isOutdated(local: current.tag, remote: tag) {
                    best = (tag, release["body"] as? String ?? "")
                }
            } else {
                best = (tag, release["body"] as? String ?? "")
            }
        }
        return best
    }

    static func latestDownloadableTag(in releases: [[String: Any]]) -> String? {
        latestDownloadableRelease(in: releases)?.tag
    }

    static func displayNotes(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "本版本暂未提供详细更新说明" }
        return trimmed.components(separatedBy: .newlines).map { line in
            var value = line
            if let range = value.range(of: #"^#{1,6}\s+"#, options: .regularExpression) { value.removeSubrange(range) }
            if let range = value.range(of: #"^\s*[-*]\s+"#, options: .regularExpression) { value.replaceSubrange(range, with: "• ") }
            return value.replacingOccurrences(of: "**", with: "")
        }.joined(separator: "\n")
    }
}

/// 更新检查状态：低频匿名请求 GitHub，失败静默保留旧结论（不打扰主刷新，也不弹任何东西）。
/// 状态只在主线程读写（回调统一 dispatch 回主线程），无需加锁。
final class UpdateChecker {
    enum Result { case current, available, failed, unknownVersion }
    static let shared = UpdateChecker()
    private(set) var available = false
    private(set) var availableTag: String?
    private(set) var releaseNotes = ""
    private static let failureCooldown: TimeInterval = 60
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
    private var etag: String?
    private var lastCheck: Date?
    private var lastFailure: Date?
    private var inFlight = false
    private var lastResult: Result = .failed
    private var completions: [(Result) -> Void] = []

    func check(force: Bool = false, completion: @escaping (Result) -> Void = { _ in }) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.check(force: force, completion: completion)
            }
            return
        }
        if inFlight { completions.append(completion); return }
        let now = Date()
        if !force {
            if let last = lastCheck, now.timeIntervalSince(last) < UpdateCheck.interval {
                completion(lastResult)
                return
            }
            if let failedAt = lastFailure, now.timeIntervalSince(failedAt) < Self.failureCooldown {
                completion(lastResult)
                return
            }
        }
        completions.append(completion)
        inFlight = true
        var req = URLRequest(url: UpdateCheck.apiURL, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("CodexUsage/1.0 (menubar; update check)", forHTTPHeaderField: "User-Agent")
        if let etag = etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        Self.session.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.inFlight = false
                let http = resp as? HTTPURLResponse
                var result: Result = .failed
                if err == nil, http?.statusCode == 304, self.etag != nil {
                    self.lastCheck = Date()
                    self.lastFailure = nil
                    result = UpdateCheck.normalized(BuildInfo.version) == nil ? .unknownVersion : (self.available ? .available : .current)
                } else if err == nil, let data = data, http?.statusCode == 200,
                          let releases = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                    self.lastCheck = Date()
                    self.lastFailure = nil
                    if UpdateCheck.normalized(BuildInfo.version) == nil {
                        result = .unknownVersion
                    } else if let release = UpdateCheck.latestDownloadableRelease(in: releases) {
                        let tag = release.tag
                        self.releaseNotes = release.notes
                        self.available = UpdateCheck.isOutdated(local: BuildInfo.version, remote: tag)
                        self.availableTag = self.available ? tag : nil
                        result = self.available ? .available : .current
                    } else {
                        // 没有附件齐全的 Release：检查本身成功，结论为无可安装更新
                        self.available = false
                        self.availableTag = nil
                        self.releaseNotes = ""
                        result = .current
                    }
                    self.etag = http?.value(forHTTPHeaderField: "ETag")
                } else {
                    // 失败不推进 lastCheck，仅使用 60s 短冷却，避免开机瞬时断网抑制更新检查 30 分钟
                    self.lastFailure = Date()
                }
                self.lastResult = result
                let callbacks = self.completions
                self.completions.removeAll()
                callbacks.forEach { $0(result) }
            }
        }.resume()
    }
}

// MARK: - 自定义下拉面板（typed model + 原生 AppKit 组件）

struct UsagePanelModel: Equatable {
    enum NoticeLevel: Equatable {
        case info, warning, error
    }
    struct Notice: Equatable {
        var text: String
        var level: NoticeLevel
    }
    struct Quota: Equatable {
        var title: String
        var resetText: String
        var remaining: Int?
        var notices: [Notice]
        var pace: Double? = nil
        var resetPresentation: QuotaOverview.ResetPresentation? = nil
        var allowance: String? = nil
        var kind: QuotaPace? = nil

        // 到期后不沿用上轮数值。有警告时仍能显示上次余量，但不做匀速比较。
        var displayableRemaining: Int? {
            guard resetPresentation?.phase != .elapsed, let remaining, (0...100).contains(remaining) else { return nil }
            return remaining
        }

        var liveRemaining: Int? {
            notices.contains { $0.level != .info } ? nil : displayableRemaining
        }

        var allowanceHelp: String {
            let time = resetPresentation?.originalTime ?? resetText
            return time + "\n时长按剩余额度匀速折算。超前或节余按与匀速参考相差的额度计算。"
        }

        var markerFraction: Double? {
            guard let pace, pace.isFinite, (0...1).contains(pace) else { return nil }
            return pace
        }
    }
    struct QuotaAccount: Equatable {
        var source: AccountSource
        var title: String
        var isCurrent: Bool
        var cardsText: String
        var statusText: String?
        var quotas: [Quota]
        var plan: String? = nil
    }
    struct ResetRow: Equatable {
        var name: String
        var expires: String
        var warning: Bool
        var expiryHint: ResetExpiryHint? = nil
    }
    struct ResetSection: Equatable {
        var count: Int?
        var emptyText: String?
        var rows: [ResetRow]
        var notices: [Notice]
        var useTitle: String? = nil
        var useEnabled: Bool = false
        var accountTitle: String? = nil
        var hasUnresolvedRedemption = false

        var isConfirmedEmpty: Bool {
            rows.isEmpty && emptyText != nil && notices.isEmpty && !hasUnresolvedRedemption && useTitle == nil
        }
        var expandsByDefault: Bool {
            hasUnresolvedRedemption || rows.filter(\.warning).count > 1
        }
    }
    struct TiboRow: Equatable {
        var text: String
        var confirmed: Bool   // 已确认发放，渲染时显示 checkmark.circle.fill
        var item: NSMenuItem?
        var unreadKey: String?
        var eventKey: String?
        var isCredit = false
        var audience: String? = nil
        var viewID: NSUserInterfaceItemIdentifier? { eventKey.map { .init("tibo.item." + $0) } }
        var sourceTitle: String? {
            guard let url = item?.representedObject as? URL, let host = url.host?.lowercased() else { return nil }
            if host == "aihot.news" || host.hasSuffix(".aihot.news") { return "查看 AIHOT" }
            if ["x.com", "twitter.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
                return "查看原帖"
            }
            return "查看来源"
        }
        // item 是每轮新建的 NSMenuItem，指针比较会导致永远不等；按展示与链接属性比较
        static func == (l: TiboRow, r: TiboRow) -> Bool {
            l.text == r.text && l.confirmed == r.confirmed && l.unreadKey == r.unreadKey
                && l.eventKey == r.eventKey && l.isCredit == r.isCredit && l.audience == r.audience
                && UsagePanelModel.sameMenuItem(l.item, r.item)
        }
    }
    struct TiboSection: Equatable {
        var rows: [TiboRow]
        var notices: [Notice]
        var confirmation: TiboAlert? = nil
    }
    struct TokenModel: Equatable {
        var name: String
        var total: String
        var input: String
        var output: String
    }
    struct TokenBucket: Equatable {
        var summaryLabel: String
        var detailLabel: String
        var total: String
        var input: String
        var output: String
        var models: [TokenModel]
        var hasData: Bool
        var cacheHitRate: Double? = nil
    }
    struct TokenSection: Equatable {
        var title: String
        var accent: PanelAccent
        var buckets: [TokenBucket]
        var notices: [Notice]
        // 列标题通道：nil = 既有默认 ["周期","总量","输入","输出"]（既有卡零视觉变化）；
        // 模型响应卡 ["周期","tok/s","耗时","请求"]、缓存命中卡 ["周期","命中","输入","请求"]
        var columnTitles: [String]? = nil
        // 卡头「口径说明」浮窗文案：nil = 无图标（当前仅模型响应卡）；浮窗由控制器持有并跨 10s 重建重锚定。
        var note: String? = nil
    }
    struct ToolEntry: Equatable {
        var name: String
        var total: Double?
        var input: Double?
        var output: Double?
        var status: UsageSourceStatus
        var missingCalls: Int64 = 0
    }

    static func sameMenuItem(_ lhs: NSMenuItem?, _ rhs: NSMenuItem?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (l?, r?):
            return l.title == r.title
                && l.isEnabled == r.isEnabled
                && l.state == r.state
                && l.toolTip == r.toolTip
                && (l.representedObject as? URL) == (r.representedObject as? URL)
        default: return false
        }
    }

    /// 「模型响应」卡头图标点击后的口径说明浮窗文案（用户定稿 2026-11-15）。
    static let responseMetricNote = "统计口径：耗时与 tok/s 均为端到端口径（含 Prefill、首字及网络等待），非纯生成速度"

    var updateItem: NSMenuItem?
    var title: String
    var plan: String?
    var email: String?
    var quotas: [Quota]
    var quotaAccounts: [QuotaAccount] = []
    var resetCards: ResetSection?
    var tibo: TiboSection?
    var tiboBanner: TiboAlert?
    var codexTokens: TokenSection
    var localTrend: LocalUsageTrend? = nil
    var responseSection: TokenSection
    var cacheSection: TokenSection
    var official: OfficialUsageSnapshot?
    var officialError: String?
    var quotaHistory: QuotaCycleSnapshot
    var quotaHistoryAvailable: Bool
    var otherWindowOnly = false
    var accountEstimate: AccountTodayEstimate?
    var tools: [[ToolEntry]]
    var notices: [Notice]
    var version: String
    var refreshItem: NSMenuItem
    var loginItem: NSMenuItem
    /// 7 天或套餐唯一窗口最后成功时间的展示文案（footer「HH:mm 更新」）；空串 = 无数据
    var quotaLastOKText: String = ""
    /// 页脚对应额度窗口 stale/error 的合成文案（与额度卡 notice 同源同文案）；nil = 正常
    var quotaErrorLine: String?
    /// 仅手动刷新在飞为 true（排队等待在飞自动刷新时也计为在飞）
    var refreshInFlight: Bool = false

    static func == (l: UsagePanelModel, r: UsagePanelModel) -> Bool {
        sameMenuItem(l.updateItem, r.updateItem)
            && l.title == r.title
            && l.plan == r.plan
            && l.email == r.email
            && l.quotas == r.quotas
            && l.quotaAccounts == r.quotaAccounts
            && l.resetCards == r.resetCards
            && l.tibo == r.tibo && l.tiboBanner == r.tiboBanner
            && l.codexTokens == r.codexTokens && l.localTrend == r.localTrend
            && l.responseSection == r.responseSection
            && l.cacheSection == r.cacheSection
            && l.official == r.official
            && l.officialError == r.officialError
            && l.quotaHistory == r.quotaHistory
            && l.quotaHistoryAvailable == r.quotaHistoryAvailable
            && l.otherWindowOnly == r.otherWindowOnly
            && l.accountEstimate == r.accountEstimate
            && l.tools == r.tools
            && l.notices == r.notices
            && l.version == r.version
            && sameMenuItem(l.refreshItem, r.refreshItem)
            && sameMenuItem(l.loginItem, r.loginItem)
            && l.quotaLastOKText == r.quotaLastOKText
            && l.quotaErrorLine == r.quotaErrorLine
            && l.refreshInFlight == r.refreshInFlight
    }
}

enum TokenModelList {
    static func visible(_ models: [String: ModelTokenUsage]) -> [(name: String, stats: ModelTokenUsage)] {
        models.filter { $0.value.total > 0 }
            .sorted { lhs, rhs in
                lhs.value.total != rhs.value.total ? lhs.value.total > rhs.value.total : lhs.key < rhs.key
            }
            .map { (name: $0.key, stats: $0.value) }
    }
}

enum PanelAccent: Equatable {
    case codex, external, response, cache

    private static let externalLight = PanelVisuals.rgb(0x2B6F9E)
    private static let externalDark = PanelVisuals.rgb(0x86BDE8)
    // 模型响应（柔青）/ 缓存命中（柔金）：取自既有柔彩色板家族，深浅色双态
    // dynamic provider 与 .external 同款实现模式；纯色不渐变
    private static let responseLight = PanelVisuals.rgb(0x2F7D6D)
    private static let responseDark = PanelVisuals.rgb(0x8FD0C4)
    private static let cacheLight = PanelVisuals.rgb(0x997B2F)
    private static let cacheDark = PanelVisuals.rgb(0xE0C284)

    private static let externalColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? externalDark : externalLight
    }
    private static let responseColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? responseDark : responseLight
    }
    private static let cacheColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? cacheDark : cacheLight
    }

    var color: NSColor {
        switch self {
        case .codex: return RemainingColorTier.orange.color()
        case .external: return Self.externalColor
        case .response: return Self.responseColor
        case .cache: return Self.cacheColor
        }
    }

    var symbol: String {
        switch self {
        case .codex: return "square.stack.3d.up.fill"
        case .external: return "square.stack.3d.up"
        case .response: return PanelVisuals.responseSymbol
        case .cache: return PanelVisuals.cacheSymbol
        }
    }
}

enum PanelUI {
    // 仅在同步构建视图时提供当前面板的材质。绘制和回调保存自己的副本，
    // 避免预览、其他面板或菜单栏跟随一次样式切换改变配色。
    @TaskLocal static var material = PanelMaterial.solid
    @TaskLocal static var design = PanelDesign.classic
    static var ember: Bool { design == .ember }
    static let separatorHeight: CGFloat = 1

    static func stack(orientation: NSUserInterfaceLayoutOrientation = .vertical,
                      alignment: NSLayoutConstraint.Attribute = .width,
                      spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = orientation
        stack.alignment = alignment
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    static func addFullWidth(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        // NSStackView.alignment = .width 内部约束仅 defaultHigh(750)，
        // 对高 hugging 按钮/行视图仍须显式 required 宽度约束保证撑满。
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    static func pin(_ view: NSView, to container: NSView) {
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    static func foreground(_ color: NSColor) -> NSColor {
        if ember && color == .secondaryLabelColor {
            return material.increasedContrast ? .labelColor : EmberPalette.secondary
        }
        return material.foreground(color)
    }

    static func label(_ text: String, size: CGFloat = 12,
                      weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor,
                      wrapping: Bool = true,
                      monospacedDigits: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = monospacedDigits
            ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = foreground(color)
        label.maximumNumberOfLines = wrapping ? 0 : 1
        label.cell?.lineBreakMode = wrapping ? .byWordWrapping : .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    static func symbol(_ name: String, size: CGFloat = 16,
                       color: NSColor = .secondaryLabelColor) -> NSImageView {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        let view = NSImageView(image: image ?? NSImage())
        view.contentTintColor = foreground(color)
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setAccessibilityElement(false)
        return view
    }

    static func spacer() -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    static func separator() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.heightAnchor.constraint(equalToConstant: separatorHeight).isActive = true
        return line
    }

    static func notices(_ notices: [UsagePanelModel.Notice]) -> [NSView] {
        notices.map { notice in
            let color: NSColor
            switch notice.level {
            case .info: color = .secondaryLabelColor
            case .warning: color = PanelAccent.codex.color
            case .error: color = .systemRed
            }
            return label(notice.text, size: 11, color: color)
        }
    }
}

enum PanelBackgroundStyle: String, CaseIterable {
    case solid, liquidGlass, classicMaterial
    static let defaultsKey = "panelBackgroundStyle"
    var menuTitle: String {
        switch self { case .solid: return "纯色"; case .liquidGlass: return "液态玻璃"; case .classicMaterial: return "经典毛玻璃" }
    }
    static func parse(_ raw: String?) -> Self { Self(rawValue: raw ?? "") ?? .solid }
    func effective(liquidSupported: Bool, reduceTransparency: Bool) -> Self {
        if reduceTransparency { return .solid }
        return self == .liquidGlass && !liquidSupported ? .classicMaterial : self
    }
}

final class PanelSolidBackgroundView: NSView {
    var ember = false { didSet { if ember != oldValue { needsDisplay = true } } }
    var opacity: CGFloat = 1 { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (ember ? EmberPalette.paper : PanelSurface.canvas).withAlphaComponent(opacity).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class PanelActionButton: NSButton {
    static let refreshID = NSUserInterfaceItemIdentifier("CodexRole.footer.refresh")
    let material = PanelUI.material
    enum Style {
        case plain, prominent, subtleAccent, darkHeader
        /// 版本胶囊专用：常驻 6% 灰底、hover 12%（与 .plain 的 0/8% 区分，暗示可点击）。
        case pillNeutral
    }

    var menuItem: NSMenuItem?
    var style: Style = .plain { didSet { needsDisplay = true } }
    private var hovered = false { didSet { needsDisplay = true } }
    private var hoverTrackingArea: NSTrackingArea?
    /// 指向光标开关（版本胶囊用）：cursor rect 只能在 resetCursorRects() 里注册。
    var pointingHandCursor = false
    var capturesContentClicks = false
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return capturesContentClicks && hit != nil ? self : hit
    }
    /// 外观切换后重生成 attributed title 的钩子（footer 刷新 pill 的附件图标预着色用）。
    var appearanceChangeHandler: (() -> Void)?
    override var wantsUpdateLayer: Bool { true }
    override var isEnabled: Bool {
        didSet {
            if !isEnabled { hovered = false }
            alphaValue = isEnabled ? 1.0 : 0.6
            needsDisplay = true
        }
    }

    override func updateLayer() {
        let activeHover = (hovered || isHighlighted) && isEnabled
        let previous = layer?.backgroundColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .prominent:
                let color = PanelAccent.codex.color
                layer?.backgroundColor = color.withAlphaComponent(isEnabled ? (activeHover ? 0.78 : 1) : 0.45).cgColor
            case .darkHeader:
                layer?.backgroundColor = NSColor.white.withAlphaComponent(activeHover ? 0.1 : 0).cgColor
            case .plain:
                layer?.backgroundColor = (activeHover
                    ? NSColor.labelColor.withAlphaComponent(0.08)
                    : NSColor.clear).cgColor
            case .subtleAccent where material.usesGlass:
                material.styleAccentButton(self, highlighted: activeHover)
            case .subtleAccent:
                layer?.backgroundColor = PanelAccent.codex.color.withAlphaComponent(isEnabled ? (activeHover ? 0.28 : 0.18) : 0.10).cgColor
            case .pillNeutral:
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isEnabled ? (activeHover ? 0.12 : 0.06) : 0.03).cgColor
            }
        }
        if let previous, let layer, previous != layer.backgroundColor, window != nil,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CABasicAnimation(keyPath: "backgroundColor")
            fade.fromValue = layer.presentation()?.backgroundColor ?? previous
            fade.duration = 0.09
            layer.add(fade, forKey: "feedback")
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        appearanceChangeHandler?()
    }
    override func resetCursorRects() {
        if pointingHandCursor { addCursorRect(bounds, cursor: .pointingHand) }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }
    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        hovered = true
    }
    override func mouseExited(with event: NSEvent) { hovered = false }

    func setHoveredForPreview(_ value: Bool) {
        hovered = isEnabled ? value : false
        updateLayer()
    }
}

private enum PanelSurface {
    // 纯色及系统降低透明度时使用的底色。
    static let canvas = NSColor(name: nil) { appearance in
        NSColor(white: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.115 : 0.952, alpha: 1)
    }
    static let fill = NSColor(name: nil) { appearance in
        NSColor(white: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.167 : 1, alpha: 1)
    }
}

final class PanelComparisonStack: NSStackView {
    private struct Entry {
        let caption: NSTextField
        let chip: PanelDeltaChip
        let row: NSStackView
    }
    private var entries: [Entry] = []
    private var stackHeight: NSLayoutConstraint!
    private var isTwoRows = false

    /// 正负号表示增减，不将用量变化解释为好坏。
    init(pairs: [(caption: String, text: String, description: String)]) {
        super.init(frame: .zero)
        orientation = .horizontal; alignment = .centerY; spacing = 4
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true; layer?.cornerRadius = 6
        stackHeight = heightAnchor.constraint(equalToConstant: 32)
        stackHeight.isActive = true
        spacing = 9
        for pair in pairs {
            let caption = PanelUI.label(pair.caption, size: 11, color: .secondaryLabelColor, wrapping: false)
            caption.alignment = .center
            caption.setContentHuggingPriority(.init(1), for: .horizontal)
            caption.toolTip = pair.description
            caption.setAccessibilityHelp(pair.description)
            // 数值语义仍可被 VoiceOver 读取：说明文字携带完整值，胶囊本身是装饰元素。
            caption.setAccessibilityValue(pair.text)
            let chip = PanelDeltaChip(text: pair.text)
            chip.valueLabel.toolTip = pair.description
            let row = NSStackView(views: [caption, chip])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 4
            row.translatesAutoresizingMaskIntoConstraints = false
            addArrangedSubview(row)
            entries.append(Entry(caption: caption, chip: chip, row: row))
        }
        // 左右两半等宽，保持与旧版两列一致的对齐。
        if entries.count == 2 {
            entries[0].row.widthAnchor.constraint(equalTo: entries[1].row.widthAnchor).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); needsDisplay = true
    }
    override func layout() {
        super.layout()
        guard bounds.width > 0, entries.count == 2 else { return }
        let available = bounds.width - spacing
        let halfWidth = max(0, available / 2)
        // 用固有文本宽度而不是当前被压缩后的 frame 决策，避免来回抖动；极端长值（如「由 0 增至 …」）转两行且不截断数字。
        let next = entries.contains {
            PanelDeltaChip.requiresTwoRows(halfWidth: halfWidth,
                captionWidth: $0.caption.intrinsicContentSize.width,
                chipWidth: $0.chip.intrinsicContentSize.width)
        }
        guard next != isTwoRows else { return }
        isTwoRows = next
        for entry in entries {
            entry.row.orientation = next ? .vertical : .horizontal
            entry.row.alignment = next ? .centerX : .centerY
            entry.row.spacing = next ? 1 : 4
        }
        stackHeight.constant = next ? 46 : 32
    }
}

class PanelCardView: NSView {
    let contentStack = PanelUI.stack(spacing: 4)
    let material = PanelUI.material

    private(set) var sectionRule: NSBox?

    init(padding: CGFloat = 12, continuous: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        if continuous {
            let rule = PanelUI.separator()
            sectionRule = rule
            addSubview(rule)
            addSubview(contentStack)
            let side = EmberPalette.inset - 16
            NSLayoutConstraint.activate([
                rule.topAnchor.constraint(equalTo: topAnchor),
                rule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: side),
                rule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -side),
                contentStack.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: padding),
                contentStack.leadingAnchor.constraint(equalTo: rule.leadingAnchor),
                contentStack.trailingAnchor.constraint(equalTo: rule.trailingAnchor),
                contentStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding)
            ])
            return
        }
        layer?.cornerRadius = PanelVisuals.cardCornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        if material.usesGlass {
            let surface = MaterialFace(material: material)
            surface.translatesAutoresizingMaskIntoConstraints = false
            addSubview(surface)
            PanelUI.pin(surface, to: self)
        }
        addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: topAnchor, constant: padding),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            contentStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard sectionRule == nil else { return }
            layer?.backgroundColor = material.usesGlass ? NSColor.clear.cgColor : PanelSurface.fill.cgColor
            let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(contrast ? 0.34 : 0.085).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// Only explicit plan names are classified; quota values never identify a subscription.
struct SubscriptionBadge {
    let title: String
    let rgb: UInt32
    private static let unknown = SubscriptionBadge(title: "Unknown", rgb: 0x9CA3AF)
    var knownTitle: String? { title == Self.unknown.title ? nil : title }

    static func resolve(_ raw: String?, apiKey: Bool = false) -> SubscriptionBadge {
        if apiKey { return SubscriptionBadge(title: "API Key", rgb: 0x64748B) }
        let key = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        switch key {
        case "api key", "apikey": return .init(title: "API Key", rgb: 0x64748B)
        case "free": return .init(title: "Free", rgb: 0x949BA6)
        case "go": return .init(title: "Go", rgb: 0x16A6A1)
        case "plus": return .init(title: "Plus", rgb: 0x2887E8)
        case "pro 100": return .init(title: "Pro 100", rgb: 0x8B5CF6)
        case "pro 200": return .init(title: "Pro 200", rgb: 0xE2A23A)
        case "pro 500": return .init(title: "Pro 500", rgb: 0xE46B45)
        case "pro", "prolite", "pro 5x", "pro 20x", "pro5x", "pro20x":
            return .init(title: "Pro", rgb: 0x8B5CF6)
        case "business standard": return .init(title: "Business Standard", rgb: 0x3976B9)
        case "business premium": return .init(title: "Business Premium", rgb: 0x256F78)
        case "enterprise": return .init(title: "Enterprise", rgb: 0x38465F)
        case "edu": return .init(title: "Edu", rgb: 0x578E68)
        default: return unknown
        }
    }

    var color: NSColor { PanelVisuals.rgb(rgb) }
}

/// 套餐徽标：layer 背景随当前绘制外观解析（与 PanelCardView 同款），深浅色切换即时响应
final class PlanBadgeLabel: NSTextField {
    var planColor: NSColor = .secondaryLabelColor
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = planColor.withAlphaComponent(dark ? 0.22 : 0.14).cgColor
            textColor = planColor.blended(withFraction: dark ? 0.38 : 0.30,
                                          of: dark ? .white : .black) ?? planColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class PanelHeaderView: NSView {
    init(model: UsagePanelModel, settingsTarget: AnyObject? = nil, settingsAction: Selector? = nil,
         accountTarget: AnyObject? = nil, accountAction: Selector? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let account = PanelActionButton(frame: .zero)
        account.style = .plain
        account.target = accountTarget
        account.action = accountAction
        account.translatesAutoresizingMaskIntoConstraints = false
        account.wantsLayer = true
        account.layer?.cornerRadius = 8
        account.isBordered = false
        account.title = ""
        account.isEnabled = accountTarget != nil && accountAction != nil
        account.toolTip = "切换账号"
        account.identifier = NSUserInterfaceItemIdentifier("CodexRole.header.account")
        account.setAccessibilityLabel("切换账号")
        account.setAccessibilityValue(model.email)
        let identity = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 30),
            icon.heightAnchor.constraint(equalToConstant: 30)
        ])
        identity.addArrangedSubview(icon)
        let titles = PanelUI.stack(spacing: 2)
        titles.alignment = .leading
        let titleRow = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 7)
        let title = PanelUI.label(model.title, size: 15, weight: .semibold, wrapping: false)
        titleRow.addArrangedSubview(title)
        if let plan = model.plan, !plan.isEmpty {
            let subscription = SubscriptionBadge.resolve(plan)
            let badge = PlanBadgeLabel(wrappingLabelWithString: " " + subscription.title + " ")
            badge.planColor = .secondaryLabelColor
            badge.font = .systemFont(ofSize: 10, weight: .semibold)
            badge.maximumNumberOfLines = 1
            badge.cell?.lineBreakMode = .byTruncatingTail
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            badge.wantsLayer = true; badge.layer?.cornerRadius = 5
            badge.toolTip = plan; titleRow.addArrangedSubview(badge)
        }
        titleRow.addArrangedSubview(PanelUI.spacer())
        PanelUI.addFullWidth(titleRow, to: titles)
        let address = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
        let emailLabel = PanelUI.label(model.email ?? "切换账号", size: 11,
                                       color: .secondaryLabelColor, wrapping: false)
        emailLabel.cell?.lineBreakMode = .byTruncatingMiddle
        address.addArrangedSubview(emailLabel)
        address.addArrangedSubview(PanelUI.symbol("chevron.down", size: 9))
        address.addArrangedSubview(PanelUI.spacer())
        PanelUI.addFullWidth(address, to: titles)
        identity.addArrangedSubview(titles)
        account.addSubview(identity)
        PanelUI.pin(identity, to: account)
        account.capturesContentClicks = true
        row.addArrangedSubview(account)
        if let target = settingsTarget, let action = settingsAction {
            // ⚙ 设置按钮：PanelActionButton 直连 target/action（不经 performAction/menuItem），hover 有 8% 灰底
            let gear = PanelActionButton(frame: .zero)
            gear.style = .plain
            gear.target = target
            gear.action = action
            gear.translatesAutoresizingMaskIntoConstraints = false
            gear.wantsLayer = true
            gear.layer?.cornerRadius = 12
            gear.isBordered = false
            gear.focusRingType = .exterior
            gear.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "面板设置")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
            gear.imagePosition = .imageOnly
            gear.contentTintColor = .secondaryLabelColor
            gear.toolTip = "面板设置"
            gear.identifier = NSUserInterfaceItemIdentifier("CodexRole.header.settings")
            gear.setAccessibilityLabel("面板设置")
            gear.widthAnchor.constraint(equalToConstant: 24).isActive = true
            gear.heightAnchor.constraint(equalToConstant: 24).isActive = true
            row.addArrangedSubview(gear)
            account.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -32).isActive = true
            gear.trailingAnchor.constraint(equalTo: row.trailingAnchor).isActive = true
        }
        addSubview(row)
        PanelUI.pin(row, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

enum UsageBarMetrics {
    static let height: CGFloat = 8
    static let cornerRadius = height / 2
}

final class QuotaProgressView: NSView {
    private static let dotDiameter: CGFloat = 3.2
    private let ember: Bool
    private let remaining: Int?
    let comparison: QuotaOverview.Comparison?
    private let muted: Bool
    private let track = CALayer()
    private let fill = CALayer()
    private let gap = CALayer()
    private let marker = CALayer()
    private let dots: [(base: CALayer, overlay: CALayer?)]
    private var hovered = false { didSet { reportInteraction() } }
    private var focused = false { didSet { reportInteraction() } }
    private(set) var showsComparison = false
    var onInteraction: ((Bool) -> Void)?

    init(model: UsagePanelModel.Quota, remaining: Int?, muted: Bool, ember: Bool = false) {
        self.ember = ember
        self.remaining = remaining
        self.muted = muted
        dots = (1..<(model.kind?.divisions ?? 1)).map { _ in
            let dot = CALayer()
            dot.cornerRadius = Self.dotDiameter / 2
            dot.masksToBounds = true
            // 过期数据的填充和底轨都是灰色，沿用同一层圆点。
            let overlay = muted ? nil : CALayer()
            if let overlay { dot.addSublayer(overlay) }
            return (dot, overlay)
        }
        comparison = muted ? nil : QuotaOverview.comparison(for: model)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        focusRingType = .default
        track.cornerRadius = UsageBarMetrics.cornerRadius
        track.masksToBounds = true
        fill.cornerRadius = UsageBarMetrics.cornerRadius
        track.addSublayer(fill)
        dots.forEach { track.addSublayer($0.base) }
        layer?.addSublayer(track)
        gap.cornerRadius = 1
        gap.isHidden = true
        layer?.addSublayer(gap)
        marker.cornerRadius = 1
        layer?.addSublayer(marker)
        heightAnchor.constraint(equalToConstant: ember ? 19 : 16).isActive = true
        let remainingText = remaining.map { muted ? "上次剩余 \($0)%" : "剩余 \($0)%" } ?? "剩余额度未知"
        let hint = comparison.map { "匀速参考 \($0.reference)%" } ?? "匀速参考暂不可用"
        if !ember { toolTip = comparison?.detail == nil ? remainingText : model.allowanceHelp }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel([model.title, remainingText, hint, comparison?.detail].compactMap { $0 }.joined(separator: "，"))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { !ember && comparison != nil }

    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder, super.becomeFirstResponder() else { return false }
        focused = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focused = false
        return true
    }

    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 0, dy: 2) }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 6, yRadius: 6).fill()
    }

    func setRowHovered(_ value: Bool) { hovered = value }

    private func reportInteraction() {
        let next = comparison != nil && (hovered || focused)
        guard next != showsComparison else { return }
        showsComparison = next
        needsLayout = true
        onInteraction?(next)
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if ember {
                let warning = RemainingColorTier(remaining: remaining) == .red
                let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
                track.backgroundColor = NSColor.white.withAlphaComponent(contrast ? 0.34 : 0.21).cgColor
                let tint = muted ? EmberPalette.muted : warning ? EmberPalette.warning : EmberPalette.gold
                fill.backgroundColor = tint.cgColor
                marker.backgroundColor = NSColor.white.cgColor
                marker.borderColor = EmberPalette.top.cgColor
                gap.backgroundColor = ((comparison?.difference ?? 0) < 0 ? EmberPalette.warning : EmberPalette.surplus).cgColor
                for dot in dots {
                    dot.base.backgroundColor = NSColor.white.withAlphaComponent(contrast ? 1 : 0.78).cgColor
                    dot.overlay?.backgroundColor = PanelVisuals.rgb(0x764122, alpha: contrast ? 1 : 0.86).cgColor
                }
                return
            }
            track.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
            let fillColor: NSColor = muted ? .tertiaryLabelColor : RemainingColorTier(remaining: remaining).color()
            fill.backgroundColor = fillColor.cgColor
            gap.backgroundColor = PanelAccent.codex.color.cgColor
            marker.backgroundColor = NSColor.labelColor.cgColor
            marker.borderColor = NSColor.windowBackgroundColor.cgColor

            guard !dots.isEmpty else { return }
            // 在灰色轨道上用深色点，在彩色填充上用浅色点。深色外观反转。
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let trackDot = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.35).cgColor
            let fillDot = (dark ? NSColor.black : NSColor.white).withAlphaComponent(0.55).cgColor
            for dot in dots {
                dot.base.backgroundColor = trackDot
                dot.overlay?.backgroundColor = fillDot
            }
        }
    }
    override func layout() {
        super.layout()
        let value = CGFloat(max(0, min(100, remaining ?? 0))) / 100
        let barY = (bounds.height - UsageBarMetrics.height) / 2 + 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.frame = backingAlignedRect(CGRect(x: 0, y: barY, width: bounds.width,
            height: UsageBarMetrics.height), options: .alignAllEdgesNearest)
        fill.frame = CGRect(x: 0, y: 0, width: track.bounds.width * value, height: track.bounds.height)
        marker.isHidden = comparison == nil || bounds.width <= 0
        gap.isHidden = true
        if let comparison, bounds.width > 0 {
            let reference = bounds.width * CGFloat(comparison.fraction)
            let width = min(CGFloat(4), bounds.width)
            let x = min(max(0, reference - width / 2), bounds.width - width)
            marker.borderWidth = 1 / (window?.backingScaleFactor ?? 1)
            let inset: CGFloat = ember ? 3.5 : 2
            marker.frame = backingAlignedRect(CGRect(x: x, y: barY - inset, width: width,
                height: UsageBarMetrics.height + 2 * inset), options: .alignAllEdgesNearest)
            if showsComparison && comparison.difference != 0 {
                let actual = bounds.width * value
                gap.frame = backingAlignedRect(CGRect(x: min(actual, reference), y: 0, width: abs(actual - reference),
                    height: 2), options: .alignAllEdgesNearest)
                gap.isHidden = gap.bounds.width == 0
            }
        }
        if !dots.isEmpty { layoutDots() }
        CATransaction.commit()
    }

    private func layoutDots() {
        let diameter = Self.dotDiameter
        let width = track.bounds.width
        let y = (track.bounds.height - diameter) / 2
        let fillEnd = fill.frame.maxX
        let markerSpan = marker.isHidden ? nil : marker.frame.minX..<marker.frame.maxX
        for (index, dot) in dots.enumerated() {
            let x = width * CGFloat(index + 1) / CGFloat(dots.count + 1)
            let frame = CGRect(x: x - diameter / 2, y: y, width: diameter, height: diameter)
            dot.base.frame = frame
            // 圆点跨越填充边缘时，两侧分别与底色保持对比。
            let filledWidth = max(0, min(diameter, fillEnd - frame.minX))
            dot.overlay?.frame = CGRect(x: 0, y: 0, width: filledWidth, height: diameter)
            let paddedSpan = (frame.minX - 1)..<(frame.maxX + 1)
            dot.base.isHidden = width <= 0 || markerSpan?.overlaps(paddedSpan) == true
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class QuotaWindowView: NSView {
    let progress: QuotaProgressView
    private var tracking: NSTrackingArea?

    init(model: UsagePanelModel.Quota, accountStale: Bool = false, isCurrent: Bool = true) {
        let elapsed = model.resetPresentation?.phase == .elapsed
        let lastRemaining = model.remaining
        let shownRemaining = elapsed ? nil : lastRemaining
        let muted = accountStale || model.notices.contains { $0.level != .info }
        progress = QuotaProgressView(model: model, remaining: shownRemaining, muted: muted)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 4)
        let main = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        main.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let shortTitle = model.title.replacingOccurrences(of: "窗口", with: "")
        let title = PanelUI.label(shortTitle, size: 12, weight: .semibold, wrapping: false)
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        if shortTitle == "5 小时" || shortTitle == "7 天" {
            title.widthAnchor.constraint(equalToConstant: 38).isActive = true
        }
        main.addArrangedSubview(title)
        let remainingColor: NSColor = shownRemaining == nil || muted
            ? .secondaryLabelColor : RemainingColorTier(remaining: shownRemaining).color()
        let remaining = PanelUI.label(shownRemaining.map { "\($0)%" } ?? "—",
            size: isCurrent ? 16 : 14, weight: .semibold, color: remainingColor,
            wrapping: false, monospacedDigits: true)
        remaining.identifier = NSUserInterfaceItemIdentifier("quotaRemaining-\(model.title)")
        remaining.alignment = .right
        // 16 pt 等宽数字的「100%」需要 46.5 pt，给系统字体取整留出余量。
        remaining.widthAnchor.constraint(equalToConstant: 48).isActive = true
        main.addArrangedSubview(remaining)
        let spacer = PanelUI.spacer()
        main.addArrangedSubview(spacer)
        // 320 pt 窄面板也容纳双位数的额度差，保留左侧数值的固定位置。
        main.setCustomSpacing(2, after: remaining)
        main.setCustomSpacing(0, after: spacer)
        let approaching = model.resetPresentation?.phase == .approaching
        let reset = PanelUI.label(model.resetPresentation?.text ?? model.resetText, size: 12,
            weight: approaching ? .semibold : .regular,
            color: approaching ? PanelAccent.codex.color : .secondaryLabelColor, wrapping: false, monospacedDigits: true)
        reset.identifier = NSUserInterfaceItemIdentifier("quotaReset-\(model.title)")
        reset.alignment = .right
        reset.setContentHuggingPriority(.required, for: .horizontal)
        reset.toolTip = model.resetPresentation?.originalTime ?? model.resetText
        main.addArrangedSubview(reset)
        PanelUI.addFullWidth(main, to: root)
        PanelUI.addFullWidth(progress, to: root)
        if let comparison = progress.comparison, let detail = comparison.detail {
            reset.toolTip = model.allowanceHelp
            // 已经紧张的当前窗口直接在自己的进度条下说明，重置时间仍然可见。
            if comparison.difference < 0, isCurrent, !approaching, comparison.remaining < 20 {
                let warning = PanelUI.label(detail, size: 11,
                    weight: .medium, color: RemainingColorTier.red.color(), monospacedDigits: true)
                warning.toolTip = model.allowanceHelp
                PanelUI.addFullWidth(warning, to: root)
            } else {
                let normalText = reset.stringValue
                let normalColor = reset.textColor
                let normalFont = reset.font
                let color: NSColor = comparison.difference == 0 ? .labelColor
                    : comparison.difference > 0 ? RemainingColorTier.green.color() : PanelAccent.codex.color
                let detailColor = PanelUI.material.foreground(color)
                progress.onInteraction = { [weak reset] active in
                    guard let reset else { return }
                    reset.stringValue = active ? detail : normalText
                    reset.textColor = active ? detailColor : normalColor
                    reset.font = active ? .monospacedDigitSystemFont(ofSize: 11, weight: .medium) : normalFont
                }
            }
        }
        if elapsed {
            let prior = lastRemaining.map { "上次剩余 \($0)% · " } ?? ""
            PanelUI.addFullWidth(PanelUI.label(prior + "等待重置确认", size: 11, color: .secondaryLabelColor), to: root)
        }
        for notice in PanelUI.notices(model.notices) {
            PanelUI.addFullWidth(notice, to: root)
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard progress.acceptsFirstResponder else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { progress.setRowHovered(true) }
    override func mouseExited(with event: NSEvent) { progress.setRowHovered(false) }
}

private final class QuotaAccountButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovered = false { didSet { needsDisplay = true } }
    var isCurrentAccount = false
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking = tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = isCurrentAccount ? PanelAccent.codex.color : NSColor.labelColor
            let alpha = isCurrentAccount ? (hovered ? 0.16 : 0.10) : (hovered ? 0.08 : 0)
            layer?.backgroundColor = tint.withAlphaComponent(alpha).cgColor
        }
    }
}

final class QuotaCardSectionView: PanelCardView {
    private static let collapsedLimit = 3
    private let accounts: [UsagePanelModel.QuotaAccount]
    private let onSelect: (AccountSource) -> Void
    private let onToggle: () -> Void

    static func hasNoQuotaValues(_ quotas: [UsagePanelModel.Quota]) -> Bool {
        quotas.allSatisfy { $0.remaining == nil && $0.notices.isEmpty && $0.resetPresentation == nil }
    }

    init(quotas: [UsagePanelModel.Quota], accounts: [UsagePanelModel.QuotaAccount] = [],
         expanded: Bool = false, onSelect: @escaping (AccountSource) -> Void = { _ in },
         onToggle: @escaping () -> Void = {}) {
        self.accounts = accounts
        self.onSelect = onSelect
        self.onToggle = onToggle
        super.init(padding: 8)
        let limit = Self.collapsedLimit
        var visibleIndices = Array(accounts.indices.prefix(expanded ? accounts.count : limit))
        if !expanded, accounts.count > limit, let current = accounts.firstIndex(where: \.isCurrent), current >= limit {
            visibleIndices[limit - 1] = current
        }
        let visibleQuotas = accounts.isEmpty ? quotas : visibleIndices.flatMap { accounts[$0].quotas }
        let hasMarker = visibleQuotas.contains { QuotaOverview.comparison(for: $0) != nil }
        contentStack.spacing = 8
        let header = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(PanelUI.symbol("clock", size: 14, color: PanelAccent.codex.color))
        header.addArrangedSubview(PanelUI.label("剩余额度", size: 12, weight: .semibold, wrapping: false))
        header.addArrangedSubview(PanelUI.spacer())
        if hasMarker {
            let referenceHeading = PanelUI.label("│ 匀速参考", size: 10, color: .secondaryLabelColor, wrapping: false)
            referenceHeading.toolTip = "刻度表示匀速使用时应剩的比例。悬停或用 Tab 聚焦进度条查看匀速折算时长和进度差。"
            header.addArrangedSubview(referenceHeading)
        }
        PanelUI.addFullWidth(header, to: contentStack)
        if accounts.isEmpty {
            if Self.hasNoQuotaValues(quotas) {
                let missing = PanelUI.label("尚未获取额度", size: 11, color: .secondaryLabelColor)
                PanelUI.addFullWidth(missing, to: contentStack)
            } else {
                Self.addWindows(quotas, to: contentStack)
            }
        } else {
            for index in visibleIndices {
                let account = accounts[index]
                let group = PanelUI.stack(spacing: 6)
                let button = QuotaAccountButton(frame: .zero)
                button.translatesAutoresizingMaskIntoConstraints = false
                button.title = ""
                button.isBordered = false
                button.wantsLayer = true
                button.layer?.cornerRadius = 5
                button.isCurrentAccount = account.isCurrent
                button.identifier = NSUserInterfaceItemIdentifier("quota-account-\(account.source.encoded)")
                button.tag = index
                button.target = self
                button.action = #selector(selectAccount(_:))
                button.toolTip = account.title + (account.isCurrent ? "，当前账号" : "，点击切换账号")
                button.setAccessibilityLabel(account.title + (account.isCurrent ? "，当前账号" : "，切换账号") + "，" + account.cardsText + (account.statusText.map { "，" + $0 } ?? ""))
                let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
                let name = PanelUI.label(account.title, size: 12, weight: account.isCurrent ? .semibold : .regular, wrapping: false)
                name.cell?.lineBreakMode = .byTruncatingMiddle
                name.toolTip = account.title
                row.addArrangedSubview(name)
                if account.isCurrent {
                    let current = PanelUI.label("当前", size: 11, weight: .medium, color: .secondaryLabelColor, wrapping: false)
                    current.setContentCompressionResistancePriority(.required, for: .horizontal)
                    row.addArrangedSubview(current)
                }
                row.addArrangedSubview(PanelUI.spacer())
                let cards = PanelUI.label(account.cardsText, size: 11, color: .secondaryLabelColor, wrapping: false)
                cards.setContentCompressionResistancePriority(.required, for: .horizontal)
                cards.toolTip = account.cardsText
                row.addArrangedSubview(cards)
                if !account.isCurrent {
                    row.addArrangedSubview(PanelUI.symbol("chevron.right", size: 9))
                }
                row.setAccessibilityElement(false)
                button.addSubview(row)
                NSLayoutConstraint.activate([
                    row.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 6),
                    row.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -6),
                    row.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                    button.heightAnchor.constraint(equalToConstant: 24)
                ])
                PanelUI.addFullWidth(button, to: group)
                if let status = account.statusText, !status.isEmpty {
                    PanelUI.addFullWidth(PanelUI.label(status, size: 11, color: .secondaryLabelColor), to: group)
                }
                Self.addWindows(account.quotas, to: group, account: account)
                PanelUI.addFullWidth(group, to: contentStack)
            }
            if accounts.count > limit {
                let toggle = PanelActionButton(frame: .zero)
                toggle.translatesAutoresizingMaskIntoConstraints = false
                toggle.title = expanded ? "收起账号" : "展开其余 \(accounts.count - limit) 个账号"
                toggle.font = .systemFont(ofSize: 11)
                toggle.contentTintColor = .secondaryLabelColor
                toggle.isBordered = false
                toggle.wantsLayer = true
                toggle.layer?.cornerRadius = 5
                toggle.identifier = NSUserInterfaceItemIdentifier("quota-expand")
                toggle.target = self
                toggle.action = #selector(toggleAccounts(_:))
                toggle.setAccessibilityLabel(toggle.title)
                toggle.heightAnchor.constraint(equalToConstant: 24).isActive = true
                PanelUI.addFullWidth(toggle, to: contentStack)
            }
        }
    }

    private static func addWindows(_ quotas: [UsagePanelModel.Quota], to stack: NSStackView,
                                   account: UsagePanelModel.QuotaAccount? = nil) {
        for quota in quotas {
            let view = QuotaWindowView(model: quota, accountStale: account?.statusText != nil,
                                       isCurrent: account?.isCurrent ?? true)
            view.progress.identifier = NSUserInterfaceItemIdentifier("quotaProgress-\(account?.source.encoded ?? "live")-\(quota.title)")
            if let account, let label = view.progress.accessibilityLabel() {
                view.progress.setAccessibilityLabel(account.title + "，" + label)
            }
            PanelUI.addFullWidth(view, to: stack)
        }
    }

    @objc private func selectAccount(_ sender: NSButton) {
        guard accounts.indices.contains(sender.tag) else { return }
        onSelect(accounts[sender.tag].source)
    }
    @objc private func toggleAccounts(_ sender: NSButton) { onToggle() }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class ResetCardSectionView: PanelCardView {
    init(model: UsagePanelModel.ResetSection, expanded: Bool, target: AnyObject,
         useAction: Selector, toggleAction: Selector) {
        super.init(padding: 8, continuous: PanelUI.ember)
        if PanelUI.ember, !expanded, !model.rows.isEmpty, !model.hasUnresolvedRedemption {
            let count = "\(model.count ?? model.rows.count) 张"
            let expiry = model.useEnabled && model.notices.isEmpty ? model.rows.compactMap(\.expiryHint).first : nil
            let prefix = model.rows.count > 1 ? "最早 " : ""
            let summary = expiry.map { count + " · " + prefix + $0.countdown } ?? count
            let heading = PanelSectionHeading.make(title: "重置卡", symbol: "ticket", expanded: false,
                target: target, action: toggleAction, summary: summary,
                summaryColor: expiry.map { $0.urgent ? RemainingColorTier.red.color() : PanelAccent.codex.color })
            if expiry != nil { heading.identifier = .init("ember.reset.expiry") }
            PanelUI.addFullWidth(heading, to: contentStack)
            for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: contentStack) }
            return
        }
        let title = model.count.map { "重置卡 · \($0) 张" } ?? "重置卡"
        let header = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(PanelUI.symbol("ticket", size: 14))
        if model.rows.isEmpty {
            header.addArrangedSubview(PanelUI.label(title, size: 12, weight: .semibold, wrapping: false))
        } else {
            let toggle = PanelDisclosureButton(title: title, target: target, action: toggleAction)
            toggle.isBordered = false
            toggle.font = .systemFont(ofSize: 12, weight: .semibold)
            toggle.contentTintColor = .labelColor
            toggle.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
            toggle.imagePosition = .imageRight
            toggle.heightAnchor.constraint(equalToConstant: 24).isActive = true
            toggle.setAccessibilityLabel("\(expanded ? "收起" : "展开")重置卡明细，\(model.rows.count) 张")
            toggle.setAccessibilityExpanded(expanded)
            header.addArrangedSubview(toggle)
        }
        header.addArrangedSubview(PanelUI.spacer())
        if let useTitle = model.useTitle {
            let button = PanelActionButton(frame: .zero)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.style = .subtleAccent
            button.title = useTitle
            button.target = target
            button.action = useAction
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            button.isBordered = false
            button.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            button.contentTintColor = material.accent
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true
            button.isEnabled = model.useEnabled
            button.setAccessibilityLabel(useTitle)
            header.addArrangedSubview(button)
        } else if let empty = model.emptyText {
            header.addArrangedSubview(PanelUI.label(model.isConfirmedEmpty ? "当前账号暂无可用" : empty,
                size: 11, color: .secondaryLabelColor, wrapping: false))
        }
        PanelUI.addFullWidth(header, to: contentStack)
        if let title = model.accountTitle, !model.isConfirmedEmpty {
            let owner = PanelUI.label(title, size: 11, color: .secondaryLabelColor, wrapping: false)
            owner.lineBreakMode = .byTruncatingMiddle
            owner.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            owner.toolTip = title
            PanelUI.addFullWidth(owner, to: contentStack)
        }
        for notice in PanelUI.notices(model.notices) {
            PanelUI.addFullWidth(notice, to: contentStack)
        }
        let urgent = model.rows.first { $0.expiryHint != nil }
        if let urgent, let hint = urgent.expiryHint, model.useEnabled, model.notices.isEmpty,
           !model.hasUnresolvedRedemption {
            let multiple = model.rows.filter { $0.expiryHint != nil }.count > 1
            let strip = ResetExpiryStrip(hint: hint, time: urgent.expires, multiple: multiple)
            PanelUI.addFullWidth(strip, to: contentStack)
        } else if !expanded, let earliest = model.rows.first {
            addExpiryRow(earliest, summary: true)
        }
        if expanded {
            for row in model.rows { addExpiryRow(row, summary: false) }
        }
    }

    private func addExpiryRow(_ model: UsagePanelModel.ResetRow, summary: Bool) {
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let label = PanelUI.label(summary ? "最早到期" : model.name,
            size: summary ? 11 : 12, color: summary ? .secondaryLabelColor
                : model.warning ? PanelAccent.codex.color : .labelColor, wrapping: false)
        label.identifier = NSUserInterfaceItemIdentifier(summary ? "reset-earliest" : "reset-card-name")
        if !summary { label.toolTip = model.name }
        row.addArrangedSubview(label)
        row.addArrangedSubview(PanelUI.spacer())
        let date = PanelUI.label(summary ? model.expires : "\(model.expires) 到期",
            size: 11, weight: summary ? .semibold : .regular,
            color: summary ? (model.warning ? PanelAccent.codex.color : .labelColor) : .secondaryLabelColor,
            wrapping: false, monospacedDigits: true)
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(date)
        PanelUI.addFullWidth(row, to: contentStack)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class PanelDisclosureButton: NSButton {
    var participatesInKeyViewLoop = true
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { participatesInKeyViewLoop && super.canBecomeKeyView }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
}

/// 折叠可点击整行，内嵌周期和说明控件仍独立处理。
private final class PanelHeadingRow: NSStackView {
    weak var disclosure: NSButton?
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit is NSButton || hit is PanelPeriodSelector { return hit }
        return self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let disclosure, disclosure.isEnabled, let action = disclosure.action else { return }
        _ = NSApp.sendAction(action, to: disclosure.target, from: disclosure)
    }
}

private enum PanelSectionHeading {
    static func make(title: String, symbol: String, expanded: Bool,
                     target: AnyObject, action: Selector, accessory: NSView? = nil,
                     inlineAccessory: NSView? = nil, toolTip: String? = nil, summary: String? = nil,
                     summaryColor: NSColor? = nil, preview: EmberSummary? = nil) -> NSStackView {
        let ember = PanelUI.ember
        let row = PanelHeadingRow()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.distribution = .fill
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true
        if !ember || symbol == "ticket" {
            let iconBox = NSView()
            iconBox.translatesAutoresizingMaskIntoConstraints = false
            let icon = PanelUI.symbol(symbol, size: 14, color: .secondaryLabelColor)
            iconBox.addSubview(icon)
            NSLayoutConstraint.activate([
                iconBox.widthAnchor.constraint(equalToConstant: 20),
                iconBox.heightAnchor.constraint(equalToConstant: 20),
                icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
                icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor)
            ])
            row.addArrangedSubview(iconBox)
        }
        let label = PanelDisclosureButton(title: title, target: target, action: action)
        label.isBordered = false
        label.font = .systemFont(ofSize: ember ? 12.5 : 12, weight: .semibold)
        label.contentTintColor = .labelColor
        if ember {
            label.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: expanded ? EmberPalette.ink : NSColor.labelColor
            ])
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        } else {
            label.toolTip = toolTip
        }
        if let toolTip = toolTip { label.setAccessibilityHelp(toolTip) }
        let accessibility = "\(expanded ? "收起" : "展开")\(title)"
        label.setAccessibilityLabel(accessibility)
        label.setAccessibilityExpanded(expanded)
        row.disclosure = label
        row.addArrangedSubview(label)
        // 内联 accessory：紧跟标题文字之后（spacer 之前），用于「模型响应」的口径说明图标跟随；
        // 与最右侧 accessory（spacer 之后、chevron 之前）并存，默认 nil 不影响既有卡头。
        if let inlineAccessory = inlineAccessory { row.addArrangedSubview(inlineAccessory) }
        row.addArrangedSubview(PanelUI.spacer())
        if let accessory = accessory { row.addArrangedSubview(accessory) }
        else if let summary, !expanded || (ember && title == PanelCardID.tokens.title) {
            if ember, let preview, preview.hasContent { row.addArrangedSubview(EmberSummaryView(preview)) }
            let text = PanelUI.label(summary, size: ember ? 11.5 : 11, color: summaryColor ?? .secondaryLabelColor,
                                     wrapping: false, monospacedDigits: true)
            if ember {
                text.alignment = .right
                text.allowsExpansionToolTips = true
                text.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            }
            text.setAccessibilityElement(false)
            label.setAccessibilityValue(summary)
            row.addArrangedSubview(text)
        }
        let baseImage = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)!
        let image = baseImage.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)) ?? baseImage
        let toggle = PanelDisclosureButton(image: image, target: target, action: action)
        toggle.isBordered = false
        toggle.contentTintColor = ember ? PanelUI.foreground(.secondaryLabelColor) : .secondaryLabelColor
        // 避免 Tab 与 VoiceOver 重复停靠在标题与箭头上；保留鼠标点击与语义标签
        toggle.participatesInKeyViewLoop = false
        toggle.setAccessibilityElement(false)
        toggle.setAccessibilityLabel(accessibility)
        toggle.widthAnchor.constraint(equalToConstant: ember ? 17 : 24).isActive = true
        toggle.heightAnchor.constraint(equalToConstant: 24).isActive = true
        row.addArrangedSubview(toggle)
        return row
    }
}

private final class PanelPeriodSelector: NSStackView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        orientation = .horizontal
        alignment = .centerY
        spacing = 1
        edgeInsets = .init(top: 2, left: 2, bottom: 2, right: 2)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

private final class ToolPeriodButton: NSButton {
    private let selectedPeriod: Bool
    private var hovered = false { didSet { needsDisplay = true } }
    private var hoverTrackingArea: NSTrackingArea?
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    init(title: String, index: Int, selected: Bool, target: AnyObject, action: Selector,
         context: String = "工具明细") {
        selectedPeriod = selected
        super.init(frame: .zero)
        self.title = title; tag = index; self.target = target; self.action = action
        isBordered = false; wantsLayer = true; layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false
        font = .systemFont(ofSize: 10, weight: selected ? .semibold : .regular)
        contentTintColor = selected ? PanelAccent.codex.color : .secondaryLabelColor
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel("\(context)，\(title)")
        setAccessibilityValue(selected ? 1 : 0)
        widthAnchor.constraint(equalToConstant: [32, 40, 46][index]).isActive = true
        heightAnchor.constraint(equalToConstant: 20).isActive = true
    }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if selectedPeriod {
                layer?.backgroundColor = PanelSurface.fill.cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
            } else if hovered {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 面板预览／事件回归共用的子视图枚举（含自身）
func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }

final class UsagePanelController: NSObject, NSPopoverDelegate, NSMenuDelegate {
    var onCheckUpdate: (() -> Void)?
    var onConfirmUpdate: ((String, String) -> Void)?
    // 账号切换（页头图标菜单）的接线：动作与数据都回到 AppDelegate，面板只负责菜单本身
    var onSelectAccount: ((AccountSource) -> Void)?
    private var quotaAccountsExpanded = false
    var onAddAccount: (() -> Void)?
    var onRemoveAccount: ((String) -> Void)?
    /// 账号行数据源：每次打开菜单时取最新值（账号列表与额度摘要不进 UsagePanelModel 的增量刷新）
    var accountRows: (() -> [AccountRowModel])?
    /// 「添加账号…」是否进行中（浏览器登录尚未回调）
    var accountLoginActive: (() -> Bool)?
    private var updateConfirmation: (tag: String, notes: String)?
    private weak var updateNotesScroll: NSScrollView?
    private var design: PanelDesign = .classic
    private var emberDetails = false
    private var pinnedQuota: String?
    private var classicPosition: PanelReadingPosition?
    fileprivate var usesEmber: Bool { design == .ember }
    private var showingEmberContent: Bool {
        usesEmber && !showingCardSettings && updateConfirmation == nil
    }
    fileprivate var showingEmberSummary: Bool { showingEmberContent && (!emberDetails || presentedByHover) }
    private var showsEmberQuota: Bool {
        showingEmberContent && (showingEmberSummary || panelLayout.isVisible(.quota))
    }
    fileprivate var canToggleEmberDetails: Bool {
        // 隐藏全部明细时仍能看概览。在明细中隐藏最后一项时仍能返回。
        guard showingEmberContent else { return false }
        return !showingEmberSummary || panelLayout.order.contains { id in
            id != .quota && id != .resetCards && panelLayout.isVisible(id) && (id != .tibo || model?.tibo != nil)
        }
    }
    private var visibleCardIDs: [PanelCardID] {
        let summary = showingEmberSummary
        var ids = panelLayout.visibleOrder(for: design, summary: summary)
        // 已确认的普通重置没有横幅，概览保留一行直到用户主动查看。
        if summary, panelLayout.isVisible(.tibo), model?.tibo?.confirmation != nil {
            ids.append(.tibo)
        }
        if revealingHiddenReset && !panelLayout.isVisible(.resetCards) { ids.insert(.resetCards, at: 0) }
        return ids
    }
    private var backgroundStyle: PanelBackgroundStyle = .solid
    private var workspaceObserver: NSObjectProtocol?
    var onUseReset: (() -> Void)?
    private var resetSummaryExpanded: Bool?
    private var revealingHiddenReset = false
    private var tiboSummaryExpanded = false
    lazy var tiboAlerts = TiboAlertCenter(defaults: isPreviewMode ? nil : .standard, demo: TiboPreview.demo)
    private typealias TiboFocus = (alert: TiboAlert, row: UsagePanelModel.TiboRow?)
    private var focusedTibo: TiboFocus?
    private var codexExpanded: Bool { showingEmberSummary || panelLayout.isExpanded(.tokens) }
    private var externalExpanded: Bool { panelLayout.isExpanded(.tools) }
    private var showingAccountTrend = false
    private var responseExpanded: Bool { panelLayout.isExpanded(.response) }
    private var cacheExpanded: Bool { panelLayout.isExpanded(.cache) }
    private var quotaHistoryExpanded: Bool {
        panelLayout.isExpanded(.quotaHistory) && !(usesEmber && panelLayout.useEmberHistoryDefault)
    }
    private let quotaHistoryUI = QuotaCycleUIState()
    private var quotaHistoryReopenExpected: (UUID?, Int)?
    private var toolPeriod = 0
    private var savedPosition: PanelReadingPosition?
    private var returnPosition: PanelReadingPosition?
    private var displayedFailures: [UsagePanelModel.RefreshFailure] = []
    private var showingFailures = false
    private var revealNextAccount = false
    private static let maskEmailKey = "panel.hoverOpen.hideEmail"
    private var maskEmailOnHover = true
    private var refreshStarted: TimeInterval?
    private var initialQuotas: [UsagePanelModel.Quota]?
    private var refreshReceipt: PanelRefreshResult?
    private var receiptDismissal: DispatchWorkItem?
    private var activeDailyChart: DailyUsageChart? {
        renderedCards[.tokens].flatMap { descendants($0).compactMap { $0 as? DailyUsageChart }.first }
    }
    private var expandedCodexBuckets: Set<Int> = []
    // 「模型响应」「缓存命中」卡头周期筛选（GlmUsage 同款）：内存态对齐工具明细 chip 先例，默认近 7 天。
    private var responsePeriod = 1
    private var cachePeriod = 1
    private var updateMessage: String?
    private var updateMessageDismissal: DispatchWorkItem?
    // 卡片显隐与排序（⚙ 设置菜单 → 卡片显示与排序）；隐藏 ≠ 收起，隐藏的卡片仍照常获取数据。
    private(set) var panelLayout: PanelCardLayout
    private var showingCardSettings = false
    private var cardSettingsEditor: PanelCardSettingsView?
    // 编辑器复用跨 10s 重建时，旧卡片栈的宽度约束要显式失活，避免约束随编辑器逐轮滞留。
    private var cardSettingsWidthConstraint: NSLayoutConstraint?
    /// 预览与离线回归不读也不写生产偏好；判定收敛为单一属性避免多处谓词漂移。
    private let isPreviewMode = PanelPreview.active || CommandLine.arguments.contains("--self-test")
    var previewWidth: CGFloat?
    var previewMaxHeight: CGFloat = .greatestFiniteMagnitude
    var isOpen: Bool { popover.isShown }
    var previewWindowNumber: Int { contentController.view.window?.windowNumber ?? 0 }
    fileprivate var hasIsolatedPreviewMonitors: Bool { localMonitor != nil && globalMonitor == nil }
    /// 面板内容视图与窗口矩形：悬停控制器（AppDelegate 侧）的面板 tracking 与几何判定取值口。
    /// 内容视图跨开合与 10s 就地重建复用，tracking 装一次即可（inVisibleRect 自动跟随）。
    var panelContentView: NSView { contentController.view }
    var panelWindowFrame: NSRect? { contentController.view.window?.frame }

    private let popover = NSPopover()
    /// 「模型响应」口径说明浮窗：控制器级持有并跨 10s 重建重锚定（视图内持有会被面板重建打断）。
    /// behavior 用 applicationDefined 而非 transient——transient 下点击锚点图标会先自动关浮窗再触发动作，
    /// 开关 toggle 永远停在「开」；手动收起=再点图标，主面板关闭时随锚点移除自动收起。
    private let metricNotePopover = NSPopover()
    private weak var metricNoteTarget: NSView?
    private let contentController = NSViewController()
    private let effect = NSVisualEffectView()
    private let solid = PanelSolidBackgroundView()
    private let materialVeil = MaterialVeil(frame: .zero)
    private let headerContainer = NSView()
    private let footerContainer = NSView()
    private let scrollView = NSScrollView()
    private let stack = PanelUI.stack(spacing: 8)
    private var model: UsagePanelModel?
    private var renderedModel: UsagePanelModel?
    private var renderedCards: [PanelCardID: NSView] = [:]
    /// 本轮稳定刷新是否真的换过卡片：决定是否需要重算 popover 尺寸/恢复滚动（无变化刷新跳过）
    private var stableReplacedCard = false
    private var renderedMinute: Int = -1
    private var renderedDay: String = ""
    private var renderedDailyStale = false
    private var renderedUpdateProgressActive = false
    private static let prominentTextColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .black : .white
    }
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private weak var anchorButton: NSStatusBarButton?
    // 悬停显示状态面板（Sources/PanelHover.swift）：呈现来源标记与面板侧接线。
    // 控制器本体在 AppDelegate（状态栏图标与开合动作都归那一侧）；面板关闭时由
    // popoverDidClose 复位标记并丢弃未决 hover 转换（preview 确认测试有手动通知调用，亦须幂等）。
    weak var hoverController: PanelHoverController?
    /// 面板当前是否由悬停驻留打开且尚未固定（pin）：首次点击与面板内点击都会转 false
    var presentedByHover = false
    private var pinnedFromHover = false
    private var masksIdentity: Bool { maskEmailOnHover && (presentedByHover || pinnedFromHover) }
    private static let maximumWidth: CGFloat = 330
    private var panelWidth = UsagePanelController.maximumWidth

    override init() {
        // 预览与离线回归必须是默认布局基线：不读生产偏好；截图可用 --visual-preview-hide-cards=tokens,tools 注入隐藏。
        if isPreviewMode {
            panelLayout = .default
            let args = CommandLine.arguments
            if PanelPreview.emberApp || args.contains(where: { $0.hasPrefix("--visual-preview-ember") }) {
                design = .ember
                emberDetails = args.contains("--visual-preview-details")
            }
            if let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--visual-preview-hide-cards=") }) {
                var layout = PanelCardLayout.default
                for name in String(argument.dropFirst("--visual-preview-hide-cards=".count)).split(separator: ",") {
                    if let id = PanelCardID(rawValue: String(name)) { layout.setVisible(false, for: id) }
                }
                panelLayout = layout
            }
        } else {
            panelLayout = PanelCardLayout.load()
            design = PanelDesign.parse(UserDefaults.standard.string(forKey: PanelDesign.defaultsKey))
            maskEmailOnHover = UserDefaults.standard.object(forKey: Self.maskEmailKey) as? Bool ?? true
            backgroundStyle = PanelBackgroundStyle.parse(UserDefaults.standard.string(forKey: PanelBackgroundStyle.defaultsKey))
        }
        super.init()
        configureContent()
        if let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--visual-preview-background=") }) {
            backgroundStyle = PanelBackgroundStyle.parse(String(argument.dropFirst("--visual-preview-background=".count)))
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.applyBackgroundStyle() }
        popover.contentViewController = contentController
        // 合成事件测试自己投递 Esc 和窗外点击，隔离其他应用造成的失焦与鼠标事件。
        popover.behavior = PanelPreview.simulatesPanelEvents ? .applicationDefined : .transient
        popover.animates = false
        popover.delegate = self
        if CommandLine.arguments.contains("--visual-preview-dark") {
            popover.appearance = NSAppearance(named: .darkAqua)
        }
    }

    deinit {
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver) }
        if let localMonitor = localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor = globalMonitor { NSEvent.removeMonitor(globalMonitor) }
    }

    private func configureContent() {
        let container = PanelRootView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 320))
        // 语义对齐原底栏退出按钮：先收面板再退出
        container.quitHandler = { [weak self] in
            self?.close()
            DispatchQueue.main.async {
                _ = NSApp.sendAction(#selector(AppDelegate.onQuit), to: NSApp.delegate, from: nil)
            }
        }
        contentController.view = container
        container.wantsLayer = true
        container.layer?.cornerRadius = 16
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true

        effect.frame = container.bounds
        effect.autoresizingMask = [.width, .height]
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 16
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        container.addSubview(effect)

        solid.frame = container.bounds
        solid.autoresizingMask = [.width, .height]
        solid.wantsLayer = true
        solid.layer?.cornerRadius = 16
        solid.layer?.cornerCurve = .continuous
        solid.layer?.masksToBounds = true
        container.addSubview(solid)
        materialVeil.frame = container.bounds
        materialVeil.autoresizingMask = [.width, .height]
        container.addSubview(materialVeil)

        for view in [headerContainer, footerContainer] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none

        container.addSubview(headerContainer)
        container.addSubview(scrollView)
        container.addSubview(footerContainer)
        NSLayoutConstraint.activate([
            headerContainer.topAnchor.constraint(equalTo: container.topAnchor),
            headerContainer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: headerContainer.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerContainer.topAnchor),
            footerContainer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            footerContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            footerContainer.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        stack.alignment = .centerX
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        scrollView.documentView = stack
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor)
        ])
    }

    private func makeQuotaCard(_ model: UsagePanelModel) -> NSView {
        let select: (AccountSource) -> Void = { [weak self] source in
            guard let self else { return }
            if self.masksIdentity {
                // 匿名行不能盲切，先让用户在原有账号菜单中确认目标。
                if let button = self.accountMenuButton() { self.showAccountSwitcherMenu(button) }
            } else {
                self.onSelectAccount?(source)
            }
        }
        if usesEmber {
            if let pinnedQuota, !model.quotas.contains(where: {
                $0.title == pinnedQuota && QuotaOverview.comparison(for: $0) != nil
            }) { self.pinnedQuota = nil }
            return EmberQuotaSection(model: model, width: panelWidth, pinned: pinnedQuota,
                onPin: { [weak self] in self?.pinnedQuota = $0 }, select: select)
        }
        return QuotaCardSectionView(quotas: model.quotas, accounts: model.quotaAccounts,
            expanded: quotaAccountsExpanded, onSelect: select, onToggle: { [weak self] in
                self?.quotaAccountsExpanded.toggle()
                self?.refreshPanelLayout()
            })
    }

    func invalidateRefreshFeedback(resetFooter: Bool = false) {
        let hadReceipt = refreshReceipt != nil
        refreshStarted = nil
        initialQuotas = nil
        refreshReceipt = nil
        receiptDismissal?.cancel()
        receiptDismissal = nil
        if resetFooter, hadReceipt, isOpen, let model { installChrome(model: presentation(model)) }
    }

    private func updateRefreshFeedback(previous: UsagePanelModel?, next: UsagePanelModel) -> Bool {
        guard isOpen else { return false }
        if let receipt = refreshReceipt, receipt.failures != next.refreshFailures {
            invalidateRefreshFeedback(resetFooter: true)
        }
        if next.refreshInFlight && previous?.refreshInFlight != true {
            invalidateRefreshFeedback()
            refreshStarted = ProcessInfo.processInfo.systemUptime
            initialQuotas = previous?.quotas
        }
        guard !next.refreshInFlight, previous?.refreshInFlight == true else { return false }
        defer { initialQuotas = nil; refreshStarted = nil }
        guard let before = initialQuotas,
              let result = PanelRefreshResult.failure(next.refreshFailures) ?? PanelRefreshResult.comparing(before, next) else { return false }
        refreshReceipt = result
        let dismissal = DispatchWorkItem { [weak self] in
            self?.invalidateRefreshFeedback(resetFooter: true)
        }
        receiptDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + (result.failures.isEmpty ? 1.9 : 5), execute: dismissal)
        return true
    }

    private func emphasizeRefreshChange() {
        guard let name = refreshReceipt?.changedWindow, let model, let card = renderedCards[.quota],
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // 多账号会有同名周期。只高亮当前账号的读数，避免错误指向第一行。
        let windows = descendants(card).compactMap { $0 as? QuotaWindowView }
        let current = model.quotaAccounts.first(where: \.isCurrent)?.source.encoded ?? "live"
        let window: NSView? = usesEmber ? card : windows.first {
            $0.progress.identifier?.rawValue == "quotaProgress-\(current)-\(name)"
        }
        guard let window, let label = descendants(window).first(where: { $0.identifier?.rawValue == "quotaRemaining-\(name)" }) else { return }
        label.wantsLayer = true
        let highlight = CABasicAnimation(keyPath: "backgroundColor")
        highlight.fromValue = PanelAccent.codex.color.withAlphaComponent(0.18).cgColor
        highlight.toValue = NSColor.clear.cgColor
        highlight.duration = 0.8
        label.layer?.cornerRadius = 4
        label.layer?.add(highlight, forKey: "panel.refresh")
    }

    private func presentation(_ raw: UsagePanelModel) -> UsagePanelModel {
        let visible = masksIdentity ? raw.hidingAccountNames() : raw
        return visible.refreshFailures.count > 1 ? visible.summarizingFailures() : visible
    }

    func update(model: UsagePanelModel) {
        let previous = self.model
        self.model = model
        let finished = updateRefreshFeedback(previous: previous, next: model)
        quotaHistoryUI.browser.update(model.quotaHistory.state.closed + (model.quotaHistory.state.current.map { [$0] } ?? []))
        // 阅读版本说明期间保留滚动位置；数据更新仍写入模型，关闭说明后刷新显示。
        if isOpen && (showingCardSettings || updateConfirmation != nil) {
            if usesEmber, updateConfirmation == nil,
               renderedUpdateProgressActive != UpdateProgressController.shared.isActive ||
               !UsagePanelModel.sameMenuItem(previous?.updateItem, model.updateItem) {
                refreshPanelLayout()
                return
            }
            let visible = presentation(model)
            if renderedModel?.email != visible.email || previous?.plan != model.plan ||
               previous?.refreshInFlight != model.refreshInFlight || previous?.email != model.email ||
               previous?.quotaLastOKText != model.quotaLastOKText || previous?.quotaErrorLine != model.quotaErrorLine {
                installChrome(model: visible)
                renderedModel = visible
            }
            return
        }
        if isOpen {
            // 后台刷新保留原来的卡片和焦点，仅在布局变化时重新定位。
            let previousPosition = readingPosition()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            stableReplacedCard = false
            let stable = model.refreshFailures == displayedFailures && refreshStableCards(presentation(model))
            if stable, stableReplacedCard, let button = anchorButton, let window = button.window, isOpen {
                layoutPanel(anchoredTo: button, buttonWindow: window)
                restore(previousPosition)
            }
            CATransaction.commit()
            if !stable { refreshPanelLayout() }
            if revealNextAccount {
                revealNextAccount = false
                var changedCards = [PanelCardID.quota, .resetCards, .quotaHistory]
                if showingAccountTrend { changedCards.append(.tokens) }
                for id in changedCards {
                    if let changed = renderedCards[id] { PanelMotion.reveal(changed) }
                }
            }
            if finished { emphasizeRefreshChange() }
        }
    }

    // Preserve chart and control instances when the independent cards have not
    // changed. Structural changes continue through the full layout path.
    private func refreshStableCards(_ next: UsagePanelModel) -> Bool {
        let updateActive = UpdateProgressController.shared.isActive
        guard let old = renderedModel, !showingCardSettings,
              updateActive == renderedUpdateProgressActive else { return false }
        guard (updateActive || UsagePanelModel.sameMenuItem(old.updateItem, next.updateItem)),
              old.notices == next.notices,
              (old.resetCards == nil) == (next.resetCards == nil),
              (old.tibo == nil) == (next.tibo == nil), old.tiboBanner == next.tiboBanner,
              old.quotaHistoryAvailable == next.quotaHistoryAvailable,
              old.otherWindowOnly == next.otherWindowOnly else { return false }
        let now = Date()
        let currentMinute = Int(now.timeIntervalSince1970 / 60)
        let currentDay = LocalScanDay.key(now)
        let minuteChanged = renderedMinute != currentMinute
        let nextDailyStale = trendIsStale(next, now: now)
        let dailyTimeChanged = currentDay != renderedDay || nextDailyStale != renderedDailyStale
        let visible = visibleCardIDs
        if usesEmber && (renderedCards[.tibo] != nil) != (visible.contains(.tibo) && next.tibo != nil) {
            return false
        }
        let historyChanged = visible.contains(.quotaHistory) && (minuteChanged || old.quotaHistory != next.quotaHistory)
        var usageChanged: Bool {
            let accountChanged = showingAccountTrend && (old.official != next.official ||
                old.officialError != next.officialError || old.accountEstimate != next.accountEstimate)
            // 暖光的账号趋势与本机明细在同一区块。
            let showsLocal = !showingAccountTrend || usesEmber
            return accountChanged || (showsLocal && (old.codexTokens != next.codexTokens || old.localTrend != next.localTrend))
        }
        func replace(_ id: PanelCardID, changed: @autoclosure () -> Bool) -> Bool {
            guard visible.contains(id), changed() else { return true }
            guard let oldView = renderedCards[id], let index = stack.arrangedSubviews.firstIndex(of: oldView) else { return false }
            let focused = contentController.view.window?.firstResponder as? NSView
            let noteHostedInCard = metricNotePopover.isShown && (metricNoteTarget?.isDescendant(of: oldView) ?? false)
            if noteHostedInCard {
                metricNotePopover.performClose(nil)
                metricNoteTarget = nil
            }
            guard let replacement = buildWithStyle({
                makeSection(id, model: next, chart: id == .tokens ? detachDailyChart() : nil)
            }) else { return false }
            stack.removeArrangedSubview(oldView)
            oldView.removeFromSuperview()
            stack.insertArrangedSubview(replacement, at: index)
            constrainContentRow(replacement)
            renderedCards[id] = replacement
            stableReplacedCard = true
            if noteHostedInCard,
               let anchor = descendants(replacement).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == "口径说明" }) {
                showMetricNote(from: anchor)
            }
            if let focused = focused {
                if focused.window != nil { focused.window?.makeFirstResponder(focused) }
                // 焦点在被替换卡内随旧视图销毁：按类 + 无障碍标识 + tag 在新卡里找回等价视图
                else if let standIn = descendants(replacement).first(where: {
                    guard type(of: $0) === type(of: focused) else { return false }
                    if let id = focused.identifier { return $0.identifier == id }
                    return $0.accessibilityLabel() == focused.accessibilityLabel() && $0.tag == focused.tag
                }) { standIn.window?.makeFirstResponder(standIn) }
            }
            return true
        }
        guard replace(.quota, changed: old.quotas != next.quotas || old.quotaAccounts != next.quotaAccounts ||
                      (usesEmber && old.plan != next.plan)),
              replace(.resetCards, changed: old.resetCards != next.resetCards),
              replace(.tibo, changed: old.tibo != next.tibo),
              replace(.tokens, changed: usageChanged || (codexExpanded && dailyTimeChanged)),
              replace(.response, changed: old.responseSection != next.responseSection),
              replace(.cache, changed: old.cacheSection != next.cacheSection),
              replace(.tools, changed: old.tools != next.tools),
              replace(.quotaHistory, changed: usesEmber && !quotaHistoryExpanded && historyChanged)
        else { return false }
        if historyChanged, quotaHistoryExpanded, let card = renderedCards[.quotaHistory],
           let history = descendants(card).compactMap({ $0 as? QuotaCycleHistoryView }).first {
            let historyNow = isPreviewMode ? PanelPreview.historyDate : now
            history.update(snapshot: next.quotaHistory, now: historyNow)
            // 首条记录到达时，单行空状态切换为完整图表，需要重新计算面板高度。
            if old.quotaHistory.isEmpty != next.quotaHistory.isEmpty { stableReplacedCard = true }
        }
        if old.title != next.title || old.plan != next.plan || old.email != next.email ||
           (usesEmber && (old.quotaAccounts.count > 1) != (next.quotaAccounts.count > 1)) ||
           old.version != next.version ||
           (old.updateItem == nil) != (next.updateItem == nil) ||
           !UsagePanelModel.sameMenuItem(old.refreshItem, next.refreshItem) ||
           old.quotaLastOKText != next.quotaLastOKText ||
           old.quotaErrorLine != next.quotaErrorLine ||
           old.refreshInFlight != next.refreshInFlight {
            installChrome(model: next)
        }
        renderedMinute = currentMinute
        renderedDay = currentDay
        renderedDailyStale = nextDailyStale
        renderedModel = next
        return true
    }

    private func clear(container: NSView) {
        for view in container.subviews { view.removeFromSuperview() }
    }

    private func buildWithStyle<T>(_ make: () -> T) -> T {
        PanelUI.$design.withValue(design) {
            PanelUI.$material.withValue(materialVeil.material, operation: make)
        }
    }

    private func installChrome(model: UsagePanelModel) {
        buildWithStyle { buildChrome(model: model) }
    }

    private func buildChrome(model: UsagePanelModel) {
        let focused = contentController.view.window?.firstResponder as? NSView
        let id = focused?.identifier
        defer {
            if let id, focused?.window == nil,
               let replacement = (descendants(headerContainer) + descendants(footerContainer)).first(where: { $0.identifier == id }) {
                replacement.window?.makeFirstResponder(replacement)
            }
        }
        clear(container: headerContainer)
        clear(container: footerContainer)

        let header: NSView
        if usesEmber {
            header = EmberHeader(model: model, version: PanelFooterView.versionButton(model: model, target: self, ember: true),
                target: self, settings: #selector(showPanelSettingsMenu(_:)), accounts: #selector(showAccountSwitcherMenu(_:)),
                showTabs: showsEmberQuota && model.quotaAccounts.count > 1)
        } else {
            header = PanelHeaderView(model: model, settingsTarget: self, settingsAction: #selector(showPanelSettingsMenu(_:)),
                                     accountTarget: self, accountAction: #selector(showAccountSwitcherMenu(_:)))
        }
        let edge: CGFloat = usesEmber ? EmberPalette.inset : 16
        headerContainer.wantsLayer = true
        headerContainer.layer?.backgroundColor = usesEmber ? EmberPalette.top.cgColor : nil
        solid.ember = usesEmber
        materialVeil.ember = usesEmber
        let headerLine = PanelUI.separator()
        headerLine.isHidden = usesEmber
        headerContainer.addSubview(header)
        headerContainer.addSubview(headerLine)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: edge),
            header.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -16),
            headerLine.topAnchor.constraint(equalTo: header.bottomAnchor, constant: showsEmberQuota ? 5 : 12),
            headerLine.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: edge),
            headerLine.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -edge)
        ])
        // 暖光标题栏下方固定更新入口和进度。重置提醒排在其后，二者都不随明细滚动。
        var lastHeaderRow: NSView = headerLine
        func appendHeaderRow(_ row: NSView) {
            if usesEmber { row.appearance = NSAppearance(named: .darkAqua) }
            headerContainer.addSubview(row)
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: lastHeaderRow.bottomAnchor, constant: 8),
                row.leadingAnchor.constraint(equalTo: headerLine.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: headerLine.trailingAnchor)
            ])
            lastHeaderRow = row
        }
        if usesEmber, let update = makeUpdateRow(model) { appendHeaderRow(update) }
        if let alert = model.tiboBanner, !showingCardSettings, updateConfirmation == nil {
            appendHeaderRow(TiboBanner(alert: alert, center: tiboAlerts))
        }
        let bottomGap: CGFloat = usesEmber && lastHeaderRow !== headerLine ? 7 : 0
        lastHeaderRow.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -bottomGap).isActive = true

        let footerLine = PanelUI.separator()
        let footer = PanelFooterView(model: model, updateMessage: updateMessage, target: self,
                                     started: refreshStarted, receipt: refreshReceipt, buttonFactory: makeActionButton)
        footerContainer.addSubview(footerLine)
        footerContainer.addSubview(footer)
        NSLayoutConstraint.activate([
            footerLine.topAnchor.constraint(equalTo: footerContainer.topAnchor),
            footerLine.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: edge),
            footerLine.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -edge),
            footer.topAnchor.constraint(equalTo: footerLine.bottomAnchor, constant: 8),
            footer.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: edge),
            footer.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: footerContainer.bottomAnchor, constant: usesEmber ? -9 : -12)
        ])
    }

    private func constrainContentRow(_ view: NSView) {
        if let rule = (view as? PanelCardView)?.sectionRule, let i = stack.arrangedSubviews.firstIndex(of: view) {
            rule.isHidden = i == 0 || stack.arrangedSubviews[i - 1] is EmberQuotaSection
        }
        let width = view is EmberQuotaSection ? panelWidth : panelWidth - 32
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    private func addContentRow(_ view: NSView) {
        stack.addArrangedSubview(view)
        constrainContentRow(view)
    }

    /// 首次展开和增量刷新使用同一个分区工厂，避免后台刷新后混入另一套样式。
    private func makeSection(_ id: PanelCardID, model: UsagePanelModel, chart: DailyUsageChart?) -> NSView? {
        switch id {
        case .quota: return makeQuotaCard(model)
        case .resetCards: return model.resetCards.map(makeResetCardSection)
        case .tibo:
            if showingEmberSummary, let confirmation = model.tibo?.confirmation {
                return makeCardSection(makeTiboConfirmation(confirmation))
            }
            return model.tibo.map(makeTiboSection)
        case .tokens: return makeUsageCard(model, reusing: chart)
        case .response:
            return makeCardSection(PeriodSectionView(model: model.responseSection, selectedIndex: responsePeriod,
                expanded: responseExpanded, target: self, action: #selector(toggleResponse),
                chipAction: #selector(toggleResponsePeriod(_:)), noteAction: #selector(toggleMetricNote(_:))))
        case .cache:
            return makeCardSection(PeriodSectionView(model: model.cacheSection, selectedIndex: cachePeriod,
                expanded: cacheExpanded, target: self, action: #selector(toggleCache),
                chipAction: #selector(toggleCachePeriod(_:))))
        case .quotaHistory: return makeCardSection(makeQuotaHistorySection(model))
        case .tools: return makeCardSection(makeToolSection(model))
        }
    }

    private func rebuildContent() {
        buildWithStyle { buildContent() }
    }

    private func makeUpdateRow(_ model: UsagePanelModel) -> NSView? {
        guard updateConfirmation == nil else { return nil }
        if UpdateProgressController.shared.isActive {
            let row = UpdateProgressRowView()
            row.onHeightMayChange = { [weak self] in
                guard let self, self.isOpen, let button = self.anchorButton, let window = button.window else { return }
                self.layoutPanel(anchoredTo: button, buttonWindow: window)
            }
            return row
        }
        guard let item = model.updateItem else { return nil }
        let button = makeActionButton(item, .prominent)
        button.identifier = .init("CodexRole.update")
        button.heightAnchor.constraint(equalToConstant: 30).isActive = true
        return button
    }

    private func buildContent() {
        guard let raw = model else { return }
        let model = presentation(raw)
        let failures = raw.refreshFailures
        if displayedFailures.map(\.card) != failures.map(\.card) { showingFailures = false }
        displayedFailures = failures
        let existingChart = detachDailyChart()
        let now = Date()
        renderedModel = model
        renderedMinute = Int(now.timeIntervalSince1970 / 60)
        renderedDay = LocalScanDay.key(now)
        renderedDailyStale = trendIsStale(model, now: now)
        renderedUpdateProgressActive = UpdateProgressController.shared.isActive
        // 口径说明浮窗跨重建：行重建会摘掉锚点按钮，先记录开合并主动收起，重建完成后重锚定。
        let metricNoteWasShown = metricNotePopover.isShown
        if metricNoteWasShown {
            metricNotePopover.performClose(nil)
            metricNoteTarget = nil
        }
        // 更改背景等显式操作也可能重建布局，恢复原有编辑控件焦点。
        var settingsFocusOwner: NSView?
        if showingCardSettings, let owner = contentController.view.window?.firstResponder as? NSView {
            var current: NSView? = owner
            while let view = current {
                if view === cardSettingsEditor { settingsFocusOwner = owner; break }
                current = view.superview
            }
        }
        let continuous = showingEmberContent
        let visible = visibleCardIDs
        let quotaFirst = continuous && visible.first == .quota
        let side: CGFloat = showsEmberQuota ? 0 : 16
        let top: CGFloat = quotaFirst ? 0 : 8
        stack.edgeInsets = NSEdgeInsets(top: top, left: side, bottom: continuous ? 0 : 8, right: side)
        stack.spacing = continuous ? 0 : 8
        buildChrome(model: model)
        renderedCards.removeAll()
        for row in stack.arrangedSubviews {
            stack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        // 暖光页头与额度连成一个区域，失败提示紧跟额度。
        if quotaFirst {
            let quota = makeQuotaCard(model)
            addContentRow(quota)
            renderedCards[.quota] = quota
        }
        if let confirmation = updateConfirmation {
            addContentRow(makeUpdateConfirmation(tag: confirmation.tag, notes: confirmation.notes))
            stack.needsLayout = true
            return
        } else if !usesEmber, let update = makeUpdateRow(model) {
            addContentRow(update)
        }
        if showingCardSettings {
            addContentRow(makeCardSettingsSection())
            settingsFocusOwner?.window?.makeFirstResponder(settingsFocusOwner)
        } else {
            if let focus = focusedTibo, !panelLayout.isVisible(.tibo) || model.tibo == nil {
                // 仅在原卡片不可用时单独显示，不改变用户的显隐和排序。
                let detail = PanelCardView(padding: 8)
                PanelUI.addFullWidth(PanelUI.label(focus.alert.title, weight: .semibold), to: detail.contentStack)
                PanelUI.addFullWidth(makeTiboDetail(focus), to: detail.contentStack)
                detail.identifier = .init("tibo.snapshot")
                addContentRow(detail)
            }
            let hiddenFailure = showingEmberSummary && displayedFailures.contains {
                !visible.contains($0.card) || ($0.card == .tokens && ($0.title == "账号用量") != showingAccountTrend)
            }
            if displayedFailures.count > 1 || showingFailures || hiddenFailure { addContentRow(makeFailureSummary()) }
            for id in visible where renderedCards[id] == nil {
                guard let section = makeSection(id, model: model, chart: existingChart) else { continue }
                addContentRow(section)
                renderedCards[id] = section
            }
            if renderedCards.isEmpty && focusedTibo == nil { addContentRow(makeEmptyCardsState()) }
        }
        for notice in PanelUI.notices(model.notices) { addContentRow(notice) }
        // 设置页/隐藏卡重建时不重锚定：找不到锚点按钮就保持收起。
        if metricNoteWasShown, !showingCardSettings,
           let anchor = descendants(stack).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == "口径说明" }) {
            showMetricNote(from: anchor)
        }
        stack.needsLayout = true
    }

    private func makeCardSection(_ content: NSView) -> PanelCardView {
        let card = PanelCardView(padding: 8, continuous: usesEmber)
        PanelUI.addFullWidth(content, to: card.contentStack)
        return card
    }

    // MARK: - 面板设置（⚙ 设置菜单：外观与布局 + 通用设置）

    private func persistPanelLayout() {
        guard !isPreviewMode else { return }
        panelLayout.save()
    }

    /// 两种样式共用原生设置菜单，当前值由偏好读取，勾选和子菜单保持系统行为。
    private func makePanelSettingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(PanelSettingsMenu.header("外观与布局"))
        let canEditLayout = !showingCardSettings && updateConfirmation == nil
        let options = NSMenu()
        options.autoenablesItems = false
        for option in PanelDesign.allCases {
            let item = NSMenuItem(title: option.title, action: #selector(selectDesign(_:)), keyEquivalent: "")
            item.representedObject = option.rawValue
            item.target = self
            item.state = design == option ? .on : .off
            options.addItem(item)
        }
        menu.addItem(PanelSettingsMenu.choice(PanelSettingsMenu.designTitle, value: design.title,
                                              submenu: options, enabled: canEditLayout))
        menu.addItem(PanelSettingsMenu.choice(PanelSettingsMenu.backgroundTitle, value: backgroundStyle.menuTitle,
                                              submenu: makeBackgroundStyleMenu()))
        let cards = NSMenuItem(title: "卡片显示与排序…", action: #selector(showCardSettings), keyEquivalent: "")
        cards.target = self
        cards.isEnabled = canEditLayout
        menu.addItem(cards)
        menu.addItem(.separator())
        menu.addItem(PanelSettingsMenu.header("通用设置"))
        let hover = NSMenuItem(title: "悬停自动展开", action: #selector(toggleHoverPanel), keyEquivalent: "")
        hover.target = self
        hover.state = panelHoverEnabled ? .on : .off
        menu.addItem(hover)
        let privacy = NSMenuItem(title: "悬停时隐藏邮箱", action: #selector(toggleHoverPrivacy), keyEquivalent: "")
        privacy.target = self
        // AppKit 的缩进包含勾选栏。两档使子项的勾选对齐父项文字，形成一层可见缩进。
        privacy.indentationLevel = 2
        privacy.state = maskEmailOnHover ? .on : .off
        privacy.isEnabled = panelHoverEnabled
        menu.addItem(privacy)
        let tibo = NSMenuItem(title: "重置动态提醒", action: nil, keyEquivalent: "")
        tibo.submenu = tiboAlerts.settingsMenu()
        menu.addItem(tibo)
        if TiboPreview.demo {
            let replay = NSMenuItem(title: "重播预告 → 确认（12 秒）", action: #selector(AppDelegate.replayTiboPreview), keyEquivalent: "")
            replay.target = NSApp.delegate
            menu.addItem(replay)
            let confirm = NSMenuItem(title: "立即模拟确认重置", action: #selector(AppDelegate.confirmTiboPreview), keyEquivalent: "")
            confirm.target = NSApp.delegate
            confirm.isEnabled = (NSApp.delegate as? AppDelegate)?.hasPendingTiboPreview == true
            menu.addItem(confirm)
        }
        if !TiboPreview.demo && !PanelPreview.emberApp {
            let login = NSMenuItem(title: "开机自启", action: model?.loginItem.action, keyEquivalent: "")
            login.target = model?.loginItem.target
            login.state = model?.loginItem.state ?? (isPreviewMode ? .on : .off)
            menu.addItem(login)
        }
        menu.addItem(.separator())
        let quitTitle = PanelPreview.emberApp ? "退出暖光预览" : (TiboPreview.demo ? "退出 Tibo 演示" : "退出 CodexUsage")
        let quit = NSMenuItem(title: quitTitle, action: #selector(AppDelegate.onQuit), keyEquivalent: "q")
        quit.keyEquivalentModifierMask = .command
        quit.target = NSApp.delegate
        menu.addItem(quit)
        return menu
    }

    @objc private func selectDesign(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let next = PanelDesign(rawValue: raw),
              next != design, !showingCardSettings, updateConfirmation == nil else { return }
        if !usesEmber { classicPosition = readingPosition() }
        design = next
        if !isPreviewMode { UserDefaults.standard.set(next.rawValue, forKey: PanelDesign.defaultsKey) }
        emberDetails = false
        pinnedQuota = nil
        savedPosition = usesEmber ? nil : classicPosition
        refreshPanelLayout()
        restore(savedPosition)
        contentController.view.window?.recalculateKeyViewLoop()
    }

    @objc fileprivate func toggleEmberDetails() {
        guard canToggleEmberDetails else { return }
        pinPreview()
        emberDetails.toggle()
        refreshPanelLayout()
        scroll(to: 0)
    }

    /// ⚙ 设置菜单：右缘对齐按钮、在其下方 6pt
    @objc private func showPanelSettingsMenu(_ sender: NSButton) {
        pinPreview()
        popUpMenu(makePanelSettingsMenu(), at: NSPoint(x: sender.bounds.maxX, y: -6), in: sender)
    }

    // MARK: 账号切换菜单（页头图标）

    /// 账号行 + 「添加账号…」+「移除账号…」（子菜单逐个列出托管账号）。
    /// 账号行是标准菜单项：点击、悬停高亮、键盘选择与 VoiceOver 都是系统原生行为；当前账号带 state。
    /// 右对齐的额度摘要用右对齐制表位实现（位置 = 内容宽）。菜单里有子菜单项（「移除账号…」）时，
    /// 系统会在所有项右侧预留箭头列（实测 macOS 27 为 33pt），摘要与菜单右缘因此隔一个箭头列。
    func makeAccountSwitcherMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.showsStateColumn = true
        menu.delegate = self
        let metrics = AccountMenuMetrics.current
        let rows = accountRows?() ?? []
        let content = AccountMenuLayout.contentWidth(for: rows, metrics: metrics)
        menu.minimumWidth = content
        for row in rows {
            let entry = AccountMenuEntry(row: row, contentWidth: content)
            let item = NSMenuItem(title: row.accessibilityTitle, action: #selector(selectAccountMenuRow(_:)), keyEquivalent: "")
            item.target = self
            item.state = row.isCurrent ? .on : .off
            item.representedObject = entry
            item.attributedTitle = entry.normal
            // 设置 attributedTitle 会把 title 覆盖为它的纯文本，完整描述（含「当前显示」等）改由辅助功能帮助承载
            item.setAccessibilityHelp(row.accessibilityTitle)
            menu.addItem(item)
        }
        if PanelPreview.emberApp { return menu }
        menu.addItem(.separator())
        let add = NSMenuItem(title: "添加账号…", action: #selector(addAccountMenuAction), keyEquivalent: "")
        add.target = self
        add.isEnabled = !(accountLoginActive?() ?? false)
        menu.addItem(add)
        let removable = rows.filter {
            if case .managed = $0.source { return true }
            return false
        }
        if !removable.isEmpty {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for row in removable {
                let item = NSMenuItem(title: row.title, action: #selector(removeAccountMenuRow(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = row.source.encoded
                submenu.addItem(item)
            }
            let remove = NSMenuItem(title: "移除账号…", action: nil, keyEquivalent: "")
            remove.submenu = submenu
            menu.addItem(remove)
        }
        return menu
    }

    @objc private func showAccountSwitcherMenu(_ sender: NSButton) {
        pinPreview()
        // 左缘对齐页头图标、在其下方 6pt
        popUpMenu(makeAccountSwitcherMenu(), at: NSPoint(x: sender.bounds.minX, y: -6), in: sender)
    }

    @objc private func selectAccountMenuRow(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? AccountMenuEntry else { return }
        onSelectAccount?(entry.row.source)
    }

    @objc private func addAccountMenuAction() { onAddAccount?() }

    @objc private func removeAccountMenuRow(_ sender: NSMenuItem) {
        guard let encoded = sender.representedObject as? String,
              case .managed(let key) = AccountSource(encoded: encoded) else { return }
        onRemoveAccount?(key)
    }

    /// 标准菜单项带自定义着色的标题时，系统高亮不会把它换成高亮文字色：这里在两份标题间替换
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for entry in menu.items {
            guard let titles = entry.representedObject as? NativeMenuTitles else { continue }
            let title = entry === item ? titles.highlighted : titles.normal
            if entry.attributedTitle != title { entry.attributedTitle = title }
        }
    }

    /// 弹出菜单并等它关闭（⚙ 设置菜单与账号切换菜单共用）。菜单跟踪会抢走 transient Popover 的 key：
    /// 先摘事件监控，结束后恢复。
    func popUpMenu(_ menu: NSMenu, at point: NSPoint, in sender: NSButton) {
        // 锚点已不在窗口里（面板刚被关掉）时 popUp 会抛异常：直接不弹
        guard sender.window != nil else { return }
        let hadMonitors = localMonitor != nil || globalMonitor != nil
        if hadMonitors { removeMonitors() }
        menu.popUp(positioning: nil, at: point, in: sender)
        if hadMonitors && isOpen { installMonitors() }
    }

    /// 页头里的「切换账号」图标按钮（账号菜单回归与截图的入口）
    func accountMenuButton() -> NSButton? {
        descendants(contentController.view).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "切换账号" }
    }

    @MainActor func verifyEmberForPreview() -> Bool {
        guard isPreviewMode, EmberRegression.verifyPanel(self, menu: makePanelSettingsMenu),
              var latest = model, latest.quotas.count == 2 else { return false }
        let chart = activeDailyChart
        var full = latest
        for index in full.quotas.indices { full.quotas[index].remaining = 100 }
        for index in full.quotaAccounts.indices { full.quotaAccounts[index].quotas = full.quotas }
        let bothFull = "5H 100% · 7D 100%"
        update(model: full)
        guard EmberRegression.verifyTabs(in: stack, values: [bothFull, bothFull], plans: ["Plus", "Pro"]) else { return false }
        full.quotaAccounts.append(.init(source: .managed("preview-extra"), title: "dev@example.net",
            isCurrent: false, cardsText: "重置卡 未知", statusText: nil, quotas: full.quotas, plan: "plus"))
        update(model: full)
        guard EmberRegression.verifyTabs(in: stack, values: Array(repeating: bothFull, count: 3),
                                        plans: ["Plus", "Pro", "Plus"]) else { return false }
        latest.quotas[0].remaining = 12
        latest.quotaAccounts[0].quotas = latest.quotas
        update(model: latest)
        guard let quota = renderedCards[.quota] as? EmberQuotaSection,
              quota.readings.first?.value.stringValue == "12%", activeDailyChart === chart,
              Set(renderedCards.keys) == [.quota, .tokens, .resetCards] else { return false }
        presentedByHover = true
        refreshPanelLayout()
        pinPreview()
        refreshPanelLayout()
        let accounts = descendants(stack).compactMap { $0 as? EmberAccountBar }.first?.tabs
        guard accounts?.map(\.name) == ["应用内", "Codex"],
              accounts?.map(\.subtitle) == ["5H 12% · 7D 64%", "5H — · 7D 72%"],
              accounts?.allSatisfy({ !$0.accessibility.contains("@") }) == true else { return false }
        showCardSettings()
        guard let editor = cardSettingsEditor, editor.layout == panelLayout else { return false }
        finishCardSettings()
        panelLayout.setVisible(false, for: .quota)
        panelLayout.setVisible(false, for: .tokens)
        refreshPanelLayout()
        guard showingEmberSummary, renderedCards[.quota] != nil, activeDailyChart != nil,
              descendants(stack).contains(where: { $0 is EmberAccountBar }) else { return false }
        toggleEmberDetails()
        guard !showingEmberSummary, renderedCards[.quota] == nil, renderedCards[.tokens] == nil,
              renderedCards[.tools] != nil else { return false }
        for id in PanelCardID.allCases { panelLayout.setVisible(false, for: id) }
        refreshPanelLayout()
        toggleEmberDetails()
        guard showingEmberSummary, !canToggleEmberDetails, Set(renderedCards.keys) == [.quota, .tokens],
              let trend = activeDailyChart else { return false }
        var empty = latest
        empty.localTrend = nil
        update(model: empty)
        guard activeDailyChart === trend, descendants(stack).contains(where: {
            $0.identifier?.rawValue == "ember.amount" && ($0 as? NSTextField)?.stringValue == "—"
        }) else { return false }
        update(model: latest)
        return activeDailyChart === trend && panelLayout.visibleOrder.isEmpty && isOpen
    }

    /// 通过原生按钮验证概览折叠、选中账号与重置卡详情联动。
    func verifyQuotaAccountsForPreview() -> Bool {
        func button(_ id: String) -> NSButton? {
            guard let card = renderedCards[.quota] else { return nil }
            return descendants(card).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == id }
        }
        func click(_ id: String) -> Bool {
            guard let control = button(id), let parent = control.superview, control.isEnabled,
                  control.hitTest(NSPoint(x: control.frame.midX, y: control.frame.midY)) === control,
                  control.frame.width <= parent.bounds.width + 1 else { return false }
            control.performClick(nil)
            return true
        }
        let extra = "quota-account-managed:preview-extra"
        guard let card = renderedCards[.quota], model?.quotaAccounts.count == 5,
              model?.resetCards?.accountTitle == "team@example.com", model?.resetCards?.count == 2,
              button(extra) == nil else { return false }
        let bars = descendants(card).compactMap { $0 as? QuotaProgressView }
        guard bars.count == 4, bars.allSatisfy({ $0.bounds.width > 250 && $0.toolTip?.contains("按剩余额度匀速折算") == true }),
              bars[1].accessibilityLabel()?.contains("45%") == true,
              bars[2].accessibilityLabel()?.contains("38%") == true,
              verifyQuotaComparisonForPreview(card: card, progress: bars[2]),
              click("quota-account-cli"), model?.resetCards?.emptyText == "暂无可用",
              model?.resetCards?.accountTitle == "preview@example.com", model?.quotas.count == 1,
              click("quota-expand"), click("quota-account-managed:preview-old"),
              model?.email == "preview@example.com", click(extra), model?.resetCards?.count == 12,
              click("quota-expand"), button(extra) != nil,
              button("quota-account-managed:preview-dev") == nil,
              click("quota-account-managed:preview-team") else { return false }
        return model?.resetCards?.accountTitle == "team@example.com" && isOpen
    }

    private func verifyQuotaComparisonForPreview(card: NSView, progress: QuotaProgressView) -> Bool {
        guard let window = progress.window else { return false }
        let previousResponder = window.firstResponder
        window.makeFirstResponder(nil)
        progress.setRowHovered(false)
        let rows = descendants(card).compactMap { $0 as? QuotaWindowView }
        let times = rows.compactMap { row in
            descendants(row).compactMap { $0 as? NSTextField }.first {
                $0.identifier?.rawValue.hasPrefix("quotaReset-") == true
            }
        }
        guard times.count == rows.count, let selected = rows.firstIndex(where: { $0.progress === progress }) else {
            return false
        }
        let initialText = times.map(\.stringValue)
        let initialHeight = card.frame.height
        let detail = times[selected]
        let edge = detail.convert(detail.bounds, to: card).maxX
        defer {
            progress.setRowHovered(false)
            window.makeFirstResponder(previousResponder)
        }
        progress.setRowHovered(true)
        card.layoutSubtreeIfNeeded()
        guard progress.showsComparison, detail.stringValue == "还可用 3 天 19 小时 · 节余 16%",
              detail.frame.width >= detail.intrinsicContentSize.width - 1,
              abs(edge - detail.convert(detail.bounds, to: card).maxX) < 0.5,
              times.indices.allSatisfy({ $0 == selected || times[$0].stringValue == initialText[$0] }),
              card.frame.height == initialHeight else { return false }
        progress.setRowHovered(false)
        guard !progress.showsComparison, times.map(\.stringValue) == initialText,
              window.makeFirstResponder(progress), progress.showsComparison else { return false }
        return detail.stringValue == "还可用 3 天 19 小时 · 节余 16%"
    }

    func showQuotaEstimateForPreview(_ index: Int) -> Bool {
        if let section = renderedCards[.quota] as? EmberQuotaSection {
            guard section.readings.indices.contains(index), section.readings[index].comparison != nil else { return false }
            section.readings[index].onInspect?(true)
            section.layoutSubtreeIfNeeded()
            return true
        }
        guard let card = renderedCards[.quota] else { return false }
        let bars = descendants(card).compactMap { $0 as? QuotaProgressView }
        guard bars.indices.contains(index), bars[index].acceptsFirstResponder else { return false }
        bars[index].setRowHovered(true)
        card.layoutSubtreeIfNeeded()
        guard let detail = bars[index].comparison?.detail,
              let label = descendants(card).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == detail }),
              label.frame.width >= label.intrinsicContentSize.width - 1 else { return false }
        print("Quota detail: \(detail)")
        return bars[index].showsComparison
    }

    /// 暖光标签只显示缩写，核对当前选中标签与页头账号按钮指向同一个完整身份。
    func headerShowsAccountForPreview(_ email: String) -> Bool {
        if usesEmber, let bar = descendants(stack).compactMap({ $0 as? EmberAccountBar }).first {
            guard let active = bar.tabs.first(where: \.current),
                  let button = descendants(bar).first(where: {
                      $0.identifier?.rawValue == "quota-account-" + active.source.encoded
                  }) else { return false }
            return accountMenuButton()?.accessibilityValue() as? String == email &&
                active.accessibility.hasPrefix(email + "，") &&
                descendants(button).contains(where: { ($0 as? NSTextField)?.stringValue == active.name })
        }
        return descendants(headerContainer).contains { ($0 as? NSTextField)?.stringValue == email }
    }

    /// 触发账号菜单第 index 行的动作（经控制器回调到 AppDelegate，与真实点击同一条链）
    func activateAccountRowForPreview(index: Int) -> Bool {
        let items = makeAccountSwitcherMenu().items.filter { $0.representedObject is AccountMenuEntry }
        guard items.indices.contains(index) else { return false }
        return NSApp.sendAction(items[index].action!, to: items[index].target, from: items[index])
    }

    /// 账号菜单结构的离线回归：行序与勾选态、菜单宽与制表位、高亮联动、动作接线、底部项。
    /// 返回 nil 表示通过，否则是第一处不符的描述。
    func verifyAccountSwitcherForPreview(expectedTitles: [String], currentIndex: Int) -> String? {
        func check(_ ok: Bool, _ what: String) -> String? { ok ? nil : what }
        // 页头图标按钮直连控制器的菜单入口
        guard let button = accountMenuButton() else { return "account button missing" }
        if let miss = check(button.target === self && button.action == #selector(showAccountSwitcherMenu(_:))
                            && button.toolTip == "切换账号" && button.title.isEmpty, "account button wiring") { return miss }
        let rows = accountRows?() ?? []
        let managed = rows.filter { if case .managed = $0.source { return true } else { return false } }
        let menu = makeAccountSwitcherMenu()
        let metrics = AccountMenuMetrics.current
        let rowItems = menu.items.filter { $0.representedObject is AccountMenuEntry }
        if let miss = check(rowItems.count == expectedTitles.count && rowItems.count == rows.count,
                            "row count \(rowItems.count)/\(rows.count) of \(menu.items.count) items") { return miss }
        // 标题内容区宽 = 内容宽；菜单实际宽 = 内容宽 + 标题起点 + 右边距，摘要右缘落在右边距上
        // 标题内容区宽 = 内容宽 = 制表位位置
        let content = AccountMenuLayout.contentWidth(for: rows, metrics: metrics)
        if let miss = check(menu.minimumWidth == content
                            && content >= AccountMenuLayout.minWidth - metrics.titleX - metrics.trailingInset
                            && content <= AccountMenuLayout.maxWidth - metrics.titleX - metrics.trailingInset,
                            "menu content width \(menu.minimumWidth)") { return miss }
        for (index, item) in rowItems.enumerated() {
            guard let entry = item.representedObject as? AccountMenuEntry else { return "row \(index) entry" }
            let ok = entry.row == rows[index]
                && item.state == (index == currentIndex ? .on : .off)
                && item.action == #selector(selectAccountMenuRow(_:)) && item.target === self && item.isEnabled
                && item.view == nil
                && item.title.contains(expectedTitles[index])
                && item.attributedTitle?.string == entry.normal.string
                && entry.normal.string.contains(AccountMenuLayout.plainSummary(rows[index]))
            if let miss = check(ok, "row \(index)") { return miss }
        }
        // 制表位：所有行同一位置 = 内容宽
        let tabs: [CGFloat] = rowItems.compactMap { item in
            guard let entry = item.representedObject as? AccountMenuEntry,
                  let style = entry.normal.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
                  let tab = style.tabStops.first else { return nil }
            return tab.location
        }
        if let miss = check(tabs.count == rowItems.count && tabs.allSatisfy { $0 == content }, "tab stops \(tabs)") { return miss }
        // 高亮只落在 delegate 指定的行
        menu.delegate?.menu?(menu, willHighlight: rowItems[currentIndex])
        func isHighlightedVariant(_ item: NSMenuItem) -> Bool {
            guard let entry = item.representedObject as? AccountMenuEntry, let title = item.attributedTitle else { return false }
            return entry.highlighted.isEqual(to: title) && !entry.normal.isEqual(to: title)
        }
        let highlighted = rowItems.map(isHighlightedVariant)
        if let miss = check(highlighted == (0..<rowItems.count).map { $0 == currentIndex }, "highlight \(highlighted)") { return miss }
        menu.delegate?.menu?(menu, willHighlight: nil)
        if let miss = check(rowItems.allSatisfy { item in
            guard let entry = item.representedObject as? AccountMenuEntry, let title = item.attributedTitle else { return false }
            return entry.normal.isEqual(to: title)
        }, "highlight not cleared") { return miss }
        // 选择动作把该行的来源原样交给 AppDelegate
        var selected: AccountSource?
        let original = onSelectAccount
        onSelectAccount = { selected = $0 }
        let sent = NSApp.sendAction(rowItems[0].action!, to: rowItems[0].target, from: rowItems[0])
        onSelectAccount = original
        if let miss = check(sent && selected == rows[0].source, "select action") { return miss }
        // 底部项
        if let miss = check(menu.items.contains {
            $0.title == "添加账号…" && $0.target === self && $0.action == #selector(addAccountMenuAction) && $0.isEnabled
        }, "add item") { return miss }
        let removable = menu.items.first { $0.title == "移除账号…" }?.submenu?.items ?? []
        if let miss = check(removable.count == managed.count, "remove items \(removable.count)") { return miss }
        return check(zip(removable, managed).allSatisfy {
            $0.title == $1.title && $0.target === self && $0.representedObject as? String == $1.source.encoded
        }, "remove item wiring")
    }

    /// 账号菜单窗口（菜单在独立的系统窗口里，层级与面板 popover 相同，须排除面板自身）
    private func accountMenuWindowForPreview() -> NSWindow? {
        NSApp.windows.first { $0.level == .popUpMenu && $0.isVisible && $0 !== contentController.view.window }
    }

    func accountMenuWindowFrameForPreview() -> NSRect? { accountMenuWindowForPreview()?.frame }

    /// 菜单里第 index 个可选行的屏幕坐标中心（先账号行，再「添加账号…」「移除账号…」）。
    /// 行高、上下边距与分隔线高度都用 NSMenu.size 差值量得，不依赖私有类。
    func accountMenuItemCenterForPreview(index: Int, menu: NSMenu) -> NSPoint? {
        guard let window = accountMenuWindowForPreview() else { return nil }
        let rowHeight = AccountMenuMetrics.current.rowHeight
        func height(_ build: (NSMenu) -> Void) -> CGFloat {
            let probe = NSMenu()
            probe.autoenablesItems = false
            build(probe)
            probe.update()
            return probe.size.height
        }
        let plain = height { $0.addItem(NSMenuItem(title: "x", action: nil, keyEquivalent: "")) }
        let separated = height {
            $0.addItem(NSMenuItem(title: "x", action: nil, keyEquivalent: ""))
            $0.addItem(.separator())
        }
        let padding = (plain - rowHeight) / 2
        let separator = separated - plain
        var y = window.frame.maxY - padding
        var selectable = 0
        for item in menu.items {
            let itemHeight = item.isSeparatorItem ? separator : rowHeight
            if !item.isSeparatorItem {
                if selectable == index { return NSPoint(x: window.frame.midX, y: y - itemHeight / 2) }
                selectable += 1
            }
            y -= itemHeight
        }
        return nil
    }

    /// 把鼠标移到屏幕坐标（CGEvent，真实事件路径）
    func postMouseForPreview(_ point: NSPoint, type: CGEventType) {
        let cg = CGPoint(x: point.x, y: NSScreen.screens[0].frame.maxY - point.y)
        let button: CGMouseButton = .left
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: cg, mouseButton: button)?.post(tap: .cghidEventTap)
    }

    /// 真实弹出账号菜单并截图（--visual-preview-account-switcher-menu）：默认态 → 真实鼠标悬停账号行 →
    /// 悬停「添加账号…」。截图期间真实鼠标移动会扰动高亮。
    func captureAccountMenuForPreview(outputPath: String) {
        guard isOpen, let button = accountMenuButton(), button.window != nil else {
            fputs("CodexUsage account menu capture: panel closed or account button missing\n", stderr); exit(1)
        }
        let menu = makeAccountSwitcherMenu()
        let directory = (outputPath as NSString).deletingLastPathComponent
        let base = ((outputPath as NSString).lastPathComponent as NSString).deletingPathExtension
        func capture(_ name: String) {
            // 菜单窗口由系统单独合成（按窗口编号截不到内容），改按屏幕区域截取，四周多留一圈作对照
            guard let window = accountMenuWindowForPreview() else {
                fputs("CodexUsage account menu capture: menu window missing \(name)\n", stderr); exit(1)
            }
            let frame = window.frame
            let region = NSRect(x: frame.minX - 48, y: frame.minY - 24, width: frame.width + 96, height: frame.height + 72)
            // 屏幕区域截图用全局显示坐标（原点在主屏左上）：y 以主屏（screens[0]）上缘为基准，与菜单在哪块屏无关
            let top = NSScreen.screens[0].frame.maxY - (region.minY + region.height)
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            let path = directory + "/" + base + "-" + name + ".png"
            task.arguments = ["-x", "-R", "\(Int(region.minX)),\(Int(top)),\(Int(region.width)),\(Int(region.height))", path]
            do {
                try task.run(); task.waitUntilExit()
            } catch {
                fputs("CodexUsage account menu capture: failed \(name)\n", stderr); exit(1)
            }
            guard task.terminationStatus == 0, FileManager.default.fileExists(atPath: path) else {
                fputs("CodexUsage account menu capture: failed \(name)\n", stderr); exit(1)
            }
        }
        func hover(_ index: Int) {
            guard let point = accountMenuItemCenterForPreview(index: index, menu: menu) else {
                fputs("CodexUsage account menu capture: no item \(index)\n", stderr); exit(1)
            }
            postMouseForPreview(point, type: .mouseMoved)
        }
        let rowCount = menu.items.filter { $0.representedObject is AccountMenuEntry }.count
        let steps: [(TimeInterval, () -> Void)] = [
            (0.8, { capture("default") }),
            (1.2, { hover(1) }),
            (1.8, { capture("row-highlight") }),
            (2.2, { hover(rowCount) }),
            (2.8, { capture("add-highlight") }),
            (3.2, { menu.cancelTracking() })
        ]
        for (delay, step) in steps {
            RunLoop.main.add(Timer(timeInterval: delay, repeats: false) { _ in step() }, forMode: .common)
        }
        popUpMenu(menu, at: NSPoint(x: button.bounds.minX, y: -6), in: button)
        print("CodexUsage account menu capture: \(directory)/\(base)-{default,row-highlight,add-highlight}.png")
        exit(0)
    }

    // MARK: 悬停显示状态面板开关（⚙ 设置菜单）

    /// 开关的呈现状态：以控制器运行时为准（生产启动时从偏好初始化，preview 基线默认开），
    /// 避免菜单 state 与运行时脱节；控制器缺失时回退默认开启。落盘仍只在生产路径。
    private var panelHoverEnabled: Bool { hoverController?.isEnabled ?? true }

    @objc private func toggleHoverPrivacy() {
        maskEmailOnHover.toggle()
        if isOpen { refreshPanelLayout() }
        if !isPreviewMode { UserDefaults.standard.set(maskEmailOnHover, forKey: Self.maskEmailKey) }
    }

    @objc private func toggleHoverPanel() {
        // 运行时状态以控制器为准翻转；生产同步落盘偏好，preview 不写生产 UserDefaults
        let next = !(hoverController?.isEnabled ?? true)
        if !isPreviewMode { PanelHoverPreference.save(next) }
        hoverController?.setEnabled(next)
    }

    /// ⚙ 设置菜单悬停开关的离线回归：item 存在且接线正确、state 与呈现状态一致、
    /// 翻转即时改运行时状态且 preview 不落盘（偏好键原值前后不变，允许既有生产值存在）。
    func checkHoverPresentation(masked: Bool) -> Bool {
        guard let model, let email = model.email else { return false }
        let labels = descendants(contentController.view).compactMap { ($0 as? NSTextField)?.stringValue }
        if masked {
            let identifiers = [email] + model.quotaAccounts.map(\.title)
            guard !labels.contains(where: { label in identifiers.contains(where: { label.contains($0) }) }) else { return false }
            if let bar = descendants(stack).compactMap({ $0 as? EmberAccountBar }).first {
                return bar.tabs.allSatisfy {
                    ($0.name == "Codex" || $0.name.hasPrefix("应用内")) && !$0.accessibility.contains("@")
                }
            }
            return labels.contains(where: { $0.contains("账号") })
        }
        return headerShowsAccountForPreview(email)
    }

    func verifyHoverSettingsToggleForPreview() -> Bool {
        let menu = makePanelSettingsMenu()
        guard let item = menu.items.first(where: { $0.title == "悬停自动展开" }),
              item.action == #selector(toggleHoverPanel), item.target === self else { return false }
        guard item.state == (panelHoverEnabled ? .on : .off) else { return false }
        guard let controller = hoverController else { return false }
        func privacyMatches(_ state: NSControl.StateValue) -> Bool {
            guard let privacy = makePanelSettingsMenu().items.first(where: { $0.action == #selector(toggleHoverPrivacy) }) else { return false }
            return privacy.state == state && privacy.isEnabled == controller.isEnabled &&
                privacy.indentationLevel > item.indentationLevel && privacy.target === self
        }
        guard privacyMatches(.on) else { return false }
        toggleHoverPrivacy()
        guard !maskEmailOnHover, privacyMatches(.off) else { return false }
        toggleHoverPrivacy()
        let persistedBefore = UserDefaults.standard.bool(forKey: PanelHoverPreference.defaultsKey)
        let wasEnabled = controller.isEnabled
        toggleHoverPanel()
        guard controller.isEnabled == !wasEnabled, privacyMatches(.on) else { return false }
        toggleHoverPanel()
        guard controller.isEnabled == wasEnabled, privacyMatches(.on) else { return false }
        // preview 不落盘：布尔值前后不变（若存在既有生产值，同样必须保持原样）
        guard isPreviewMode,
              UserDefaults.standard.bool(forKey: PanelHoverPreference.defaultsKey) == persistedBefore else { return false }
        return true
    }

    @objc private func showCardSettings() {
        guard !showingCardSettings else { return }
        showingCardSettings = true
        refreshPanelLayout()
        guard let editor = cardSettingsEditor else { return }
        editor.focusInitialControlIfNeeded()
        // NSMenu 结束跟踪会恢复原焦点。下一轮只补齐落在编辑器之外的焦点。
        DispatchQueue.main.async { [weak self, weak editor] in
            guard let self, let editor, self.isOpen, self.cardSettingsEditor === editor else { return }
            editor.focusInitialControlIfNeeded()
        }
    }

    @objc private func finishCardSettings() {
        showingCardSettings = false
        cardSettingsEditor = nil
        cardSettingsWidthConstraint?.isActive = false
        cardSettingsWidthConstraint = nil
        refreshPanelLayout()
    }

    /// 空态（全部卡片隐藏）仍提供明确的恢复入口，不留无法解释的空白。
    @objc private func resetCardLayout() {
        panelLayout = .default
        persistPanelLayout()
        refreshPanelLayout()
    }

    private func makeCardSettingsSection() -> PanelCardView {
        // 面板尺寸变化时复用设置编辑器，保留当前焦点与撤销状态。
        let editor: PanelCardSettingsView
        if let existing = cardSettingsEditor {
            editor = existing
            cardSettingsWidthConstraint?.isActive = false
            cardSettingsWidthConstraint = nil
        } else {
            editor = PanelCardSettingsView(layout: panelLayout, design: design)
            editor.onChange = { [weak self] layout in
                guard let self = self else { return }
                self.panelLayout = layout
                self.persistPanelLayout()
            }
            editor.onFinish = { [weak self] in self?.finishCardSettings() }
            cardSettingsEditor = editor
        }
        let card = PanelCardView(padding: 8)
        // 先挂进父栈再激活约束：两端有共同祖先，避免 NSLayoutConstraint 激活异常。
        card.contentStack.addArrangedSubview(editor)
        let width = editor.widthAnchor.constraint(equalTo: card.contentStack.widthAnchor)
        width.isActive = true
        cardSettingsWidthConstraint = width
        return card
    }

    private func makeEmptyCardsState() -> PanelCardView {
        // 与业务卡片一致使用 8pt 内边距（AGENTS.md：卡片间距与内边距均为 8pt）。
        let card = PanelCardView(padding: 8)
        let row = PanelUI.stack(spacing: 6)
        PanelUI.addFullWidth(PanelUI.label("全部卡片已隐藏", size: 12, weight: .semibold, wrapping: false), to: row)
        PanelUI.addFullWidth(PanelUI.label("卡片可在右上角 ⚙ → 卡片显示与排序中重新开启。", size: 10, color: .secondaryLabelColor), to: row)
        let restore = PanelActionButton()
        restore.style = .plain
        restore.target = self
        restore.action = #selector(resetCardLayout)
        restore.wantsLayer = true
        restore.layer?.cornerRadius = 6
        restore.isBordered = false
        restore.focusRingType = .none
        restore.attributedTitle = NSAttributedString(string: "恢复默认卡片布局", attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.labelColor
        ])
        restore.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true
        PanelUI.addFullWidth(restore, to: row)
        PanelUI.addFullWidth(row, to: card.contentStack)
        return card
    }

    private func makeQuotaHistorySection(_ model: UsagePanelModel) -> NSView {
        let root = PanelUI.stack(spacing: 6)
        let now = isPreviewMode ? PanelPreview.historyDate : Date()
        let summary = usesEmber && !quotaHistoryExpanded ? EmberSummary.history(model, now: now) : nil
        let heading = PanelSectionHeading.make(title: "额度周期回顾", symbol: PanelVisuals.historySymbol,
            expanded: quotaHistoryExpanded, target: self,
            action: #selector(toggleQuotaHistory), toolTip: "根据额度实际观测轮次记录；开始和结束可能不精确",
            summary: summary?.0, preview: summary?.1)
        PanelUI.addFullWidth(heading, to: root)
        if quotaHistoryExpanded {
            PanelUI.addFullWidth(QuotaCycleHistoryView(snapshot: model.quotaHistory, available: model.quotaHistoryAvailable, state: quotaHistoryUI,
                otherWindowOnly: model.otherWindowOnly,
                now: now), to: root)
        }
        return root
    }
    func resetQuotaHistoryAccount() {
        quotaHistoryUI.reset()
        pinnedQuota = nil
        if showingAccountTrend { activeDailyChart?.clearSelectionForAccountChange() }
        resetSummaryExpansion()
        invalidateRefreshFeedback()
        revealNextAccount = isOpen
        savedPosition = nil
        showingFailures = false
        renderedModel = nil
    }
    @objc private func toggleQuotaHistory() { toggleCard(.quotaHistory) }

    private func detachDailyChart() -> DailyUsageChart? {
        guard let chart = activeDailyChart else { return nil }
        (chart.superview as? NSStackView)?.removeArrangedSubview(chart)
        chart.removeFromSuperview()
        return chart
    }

    private func trendIsStale(_ model: UsagePanelModel, now: Date) -> Bool {
        let sampled = showingAccountTrend ? model.official?.fetchedAt : model.localTrend?.sampledAt
        return sampled.map { now.timeIntervalSince($0) > UsageFreshness.staleSeconds } ?? false
    }

    private func makeUsageScopeButton() -> NSButton {
        let button = PanelActionButton(frame: .zero)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.target = self
        button.action = #selector(toggleUsageScope(_:))
        button.identifier = NSUserInterfaceItemIdentifier("usage-scope")
        button.isBordered = false
        button.pointingHandCursor = true
        button.wantsLayer = true
        button.layer?.cornerRadius = 5
        button.imagePosition = usesEmber ? .imageTrailing : .imageLeading
        let symbol = usesEmber ? "chevron.up.chevron.down" : (showingAccountTrend ? "chevron.left" : "person.crop.circle")
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        let accountTitle = panelWidth <= 320 ? "账号 · 近 30 天" : "当前账号 · 近 30 天"
        let text = usesEmber ? (showingAccountTrend ? accountTitle : "本机 · 近 30 天") :
            (showingAccountTrend ? "返回本机" : "账号趋势")
        let color = usesEmber ? PanelUI.foreground(.secondaryLabelColor) : NSColor.secondaryLabelColor
        button.contentTintColor = color
        button.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: color
        ])
        button.setAccessibilityLabel(showingAccountTrend ? "返回本机用量" : "查看当前账号用量趋势")
        if !usesEmber {
            button.toolTip = showingAccountTrend ? "返回这台 Mac 上所有账号和工具的用量" : "单独查看当前账号的官方用量与今日估算"
        } else {
            button.setAccessibilityValue(text)
            button.alignment = .right
        }
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let width = usesEmber ? ceil(button.attributedTitle.size().width) + 24 : 76
        button.widthAnchor.constraint(equalToConstant: width).isActive = true
        return button
    }

    private func makeUsageCard(_ model: UsagePanelModel, reusing chart: DailyUsageChart?) -> PanelCardView {
        let root = PanelUI.stack(spacing: 8)
        let account = showingAccountTrend && codexExpanded
        func addLocalTable(accessory: NSView? = nil) {
            let table = TokenSectionView(model: model.codexTokens, expanded: codexExpanded,
                expandedBuckets: expandedCodexBuckets, target: self, action: #selector(toggleCodex),
                bucketAction: #selector(toggleCodexBucket(_:)), accessory: accessory)
            PanelUI.addFullWidth(table, to: root)
        }
        if usesEmber {
            if codexExpanded {
                PanelUI.addFullWidth(makeUsageTrend(model, account: account, reusing: chart), to: root)
            }
            if !showingEmberSummary {
                if codexExpanded { PanelUI.addFullWidth(PanelUI.separator(), to: root) }
                addLocalTable()
            }
            return makeCardSection(root)
        }
        if account {
            let heading = PanelSectionHeading.make(title: "账号用量趋势", symbol: PanelVisuals.dailySymbol,
                expanded: true, target: self, action: #selector(toggleCodex), accessory: makeUsageScopeButton(),
                toolTip: "仅查看当前账号。累计和历史来自官方，空心柱表示今日估算。")
            PanelUI.addFullWidth(heading, to: root)
        } else {
            addLocalTable(accessory: codexExpanded ? makeUsageScopeButton() : nil)
            guard codexExpanded, model.localTrend != nil else { return makeCardSection(root) }
            PanelUI.addFullWidth(PanelUI.separator(), to: root)
        }
        PanelUI.addFullWidth(makeUsageTrend(model, account: account, reusing: chart), to: root)
        return makeCardSection(root)
    }

    private func makeUsageTrend(_ model: UsagePanelModel, account: Bool, reusing chart: DailyUsageChart?) -> NSView {
        let now = Date()
        let today = LocalScanDay.key(now)
        let estimate = account ? model.accountEstimate : nil
        if !usesEmber, account, model.official?.lifetime == nil, model.official?.days.isEmpty ?? true, estimate?.day != today {
            let root = PanelUI.stack(spacing: 6)
            let message = model.officialError.map { "暂无账号用量数据 · " + $0 } ?? "暂无账号用量数据"
            PanelUI.addFullWidth(PanelUI.label(message, size: 11, color: .secondaryLabelColor), to: root)
            return root
        }
        let dailyChart = chart ?? DailyUsageChart(frame: .zero)
        if account {
            dailyChart.update(snapshot: model.official, estimate: estimate)
        } else {
            dailyChart.update(local: model.localTrend, now: now)
        }
        dailyChart.ember = usesEmber
        dailyChart.axisComparison = nil
        func comparisons() -> (UsageComparison.Item, UsageComparison.Item) {
            account ? UsageComparison.evaluate(snapshot: model.official, now: now, estimate: estimate)
                    : UsageComparison.evaluate(local: model.localTrend, now: now)
        }
        if usesEmber {
            return EmberTrendView(model: model, chart: dailyChart, account: account, scope: makeUsageScopeButton(),
                                  comparison: showingEmberSummary ? nil : comparisons(),
                                  now: now, width: panelWidth - 2 * EmberPalette.inset)
        }
        let root = PanelUI.stack(spacing: 6)
        let amount = account ? model.official?.lifetime : model.localTrend?.total(last: 30)
        let partial = !account && model.localTrend?.isPartial == true
        let displayedTotal = partial ? model.codexTokens.buckets.last?.total ?? "--" : Fmt.tokensAbbr(amount)
        let total = PanelUI.label(displayedTotal, size: 16, weight: .semibold, monospacedDigits: true)
        if account, let snapshot = model.official, let lifetime = snapshot.lifetime {
            total.toolTip = String(format: "%.0f Token · 来源：官方账号用量 · 最后成功 %@", lifetime, Fmt.time(snapshot.fetchedAt))
        } else if partial {
            total.toolTip = "近 30 天已读取的本机用量，部分来源未更新。"
        } else if !account, let trend = model.localTrend, let amount {
            total.toolTip = String(format: "%.0f Token · 本机近 30 天 · 扫描于 %@", amount, Fmt.dayTime(trend.sampledAt))
        } else {
            total.toolTip = account ? "暂无累计数据" : "近 30 天本机数据不全"
        }
        let readingValue = PanelUI.label("", size: 11, weight: .semibold, color: PanelAccent.codex.color, wrapping: false)
        let readingDate = PanelUI.label("", size: 10, color: .secondaryLabelColor, wrapping: false)
        readingValue.alignment = .right
        readingDate.alignment = .right
        let reading = PanelUI.stack(spacing: 0)
        reading.identifier = NSUserInterfaceItemIdentifier("daily-reading")
        reading.alignment = .trailing
        reading.addArrangedSubview(readingValue)
        reading.addArrangedSubview(readingDate)
        let totalRow = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 7)
        totalRow.heightAnchor.constraint(equalToConstant: 28).isActive = true
        totalRow.addArrangedSubview(total)
        totalRow.addArrangedSubview(PanelUI.label(account ? "官方累计" : (partial ? "近 30 天部分" : "近 30 天累计"), size: 10, color: .secondaryLabelColor, wrapping: false))
        totalRow.addArrangedSubview(PanelUI.spacer())
        totalRow.addArrangedSubview(reading)
        PanelUI.addFullWidth(totalRow, to: root)
        PanelUI.addFullWidth(dailyChart, to: root)
        let compared = comparisons()
        let comparison: NSView
        if compared.0.value == .insufficient, compared.1.value == .insufficient,
           let reason = compared.0.unavailableReason, reason == compared.1.unavailableReason {
            let summary = PanelUI.label("\(reason)，暂无法计算日环比和 7 日环比", size: 11, color: .secondaryLabelColor, wrapping: false)
            summary.identifier = NSUserInterfaceItemIdentifier("daily-comparison-unavailable")
            summary.alignment = .center
            summary.heightAnchor.constraint(equalToConstant: 32).isActive = true
            let details = compared.0.description + "\n" + compared.1.description
            summary.toolTip = details
            summary.setAccessibilityHelp(details)
            comparison = summary
        } else {
            comparison = PanelComparisonStack(pairs: [
                ("日环比", compared.0.value.text, compared.0.description),
                ("7日环比", compared.1.value.text, compared.1.description)
            ])
        }
        let comparisonMessage = PanelUI.label("", size: 10, color: .secondaryLabelColor, wrapping: false)
        comparisonMessage.alignment = .center
        comparisonMessage.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let comparisonContainer = PanelUI.stack(spacing: 0)
        comparisonContainer.identifier = NSUserInterfaceItemIdentifier("daily-comparison")
        comparisonMessage.identifier = NSUserInterfaceItemIdentifier("daily-comparison-message")
        PanelUI.addFullWidth(comparison, to: comparisonContainer)
        PanelUI.addFullWidth(comparisonMessage, to: comparisonContainer)
        PanelUI.addFullWidth(comparisonContainer, to: root)
        let queriedAt = Fmt.dayTime(account ? model.official?.fetchedAt : model.localTrend?.sampledAt)
        let officialToday = model.official?.days[today]
        func exactTokens(_ amount: Double) -> String {
            amount.formatted(.number.precision(.fractionLength(0))) + " Token"
        }
        dailyChart.onReadingChange = { [weak readingValue, weak readingDate, weak comparison, weak comparisonMessage] day, value, difference in
            let parts = value.components(separatedBy: "（")
            readingValue?.stringValue = parts[0]
            readingValue?.textColor = (day?.entry ?? .missing) == .missing ? .secondaryLabelColor : PanelAccent.codex.color
            let qualifier = parts.count > 1 ? parts[1].replacingOccurrences(of: "）", with: "") : ""
            readingDate?.stringValue = (day?.date ?? "") + (qualifier.isEmpty ? "" : " · " + qualifier)
            let detail: String
            if !account, let day, case .reported(let amount) = day.entry {
                detail = "\(day.date) · 本机用量 \(exactTokens(amount))\n包含这台 Mac 上各账号和工具的记录，扫描于 \(queriedAt)"
            } else if let day, case .scanned(let amount) = day.entry {
                let reported = officialToday.map { "官方暂计 \(exactTokens($0))（\(queriedAt) 查询）" } ?? "官方暂无今日数据"
                detail = "\(day.date) · 本机估算 \(exactTokens(amount))\n\(reported)\n"
                    + "仅计入套餐和周重置时间匹配当前账号的 Codex 请求。两个数值不相加。"
            } else if let day, case .reported(let amount) = day.entry {
                let timing = day.isToday ? "，今日统计可能有延迟" : ""
                let matched = day.isToday && estimate?.day == day.date ? estimate.map { "\n本机估算 \(exactTokens($0.tokens))，已采用官方值。" } : nil
                detail = "\(day.date) · 当前账号官方用量 \(exactTokens(amount))\n"
                    + "上次成功查询 \(queriedAt)\(timing)" + (matched ?? "")
                    + "\n本机用量按这台 Mac 上各账号和工具的记录汇总。"
            } else {
                detail = value
            }
            readingValue?.toolTip = detail
            readingDate?.toolTip = detail
            readingValue?.setAccessibilityHelp(detail)
            comparison?.isHidden = difference != nil
            comparisonMessage?.isHidden = difference == nil
            comparisonMessage?.stringValue = difference ?? ""
            comparisonMessage?.setAccessibilityValue(difference)
        }
        if account, let error = model.officialError { PanelUI.addFullWidth(PanelUI.label(error, size: 10, color: .secondaryLabelColor), to: root) }
        if account, let snapshot = model.official, now.timeIntervalSince(snapshot.fetchedAt) > UsageFreshness.staleSeconds {
            PanelUI.addFullWidth(PanelUI.label("数据已过期 · 最后成功 \(Fmt.dayTime(snapshot.fetchedAt))", size: 10, color: .secondaryLabelColor), to: root)
        }
        return root
    }

    private func makeToolSection(_ model: UsagePanelModel) -> NSView {
        let root = PanelUI.stack(spacing: 4)
        let periodNames = ["今天", "近 7 天", "近 30 天"]
        let periods: NSStackView? = externalExpanded ? PanelPeriodSelector() : nil
        if let periods {
            for (index, label) in periodNames.enumerated() {
                periods.addArrangedSubview(ToolPeriodButton(title: label, index: index, selected: index == toolPeriod,
                                                           target: self, action: #selector(selectToolPeriod(_:))))
            }
        }
        let items = model.tools.indices.contains(toolPeriod) ? model.tools[toolPeriod] : (model.tools.first ?? [])
        let total = items.reduce(0.0) { $0 + ($1.total ?? 0) }
        var summary = periodNames[toolPeriod]
        var preview: EmberSummary?
        if usesEmber && !externalExpanded {
            let positive = items.filter { ($0.total ?? 0) > 0 }.sorted { ($0.total ?? 0) > ($1.total ?? 0) }
            if let first = positive.first, let amount = first.total, total.isFinite, total > 0 {
                summary += " · \(first.name) \(Int((amount / total * 100).rounded()))%"
            }
            preview = .tools(positive.compactMap(\.total))
        }
        let header = PanelSectionHeading.make(title: PanelCardID.tools.title, symbol: "list.bullet",
            expanded: externalExpanded, target: self,
            action: #selector(toggleExternal), accessory: periods, toolTip: "数据来源：本机",
            summary: summary, preview: preview)
        PanelUI.addFullWidth(header, to: root)
        guard externalExpanded else { return root }
        if !items.contains(where: { ($0.total ?? 0) > 0 }) {
            PanelUI.addFullWidth(PanelUI.label("该周期暂无可统计用量", size: 11, color: .secondaryLabelColor), to: root)
        }
        // 每个工具用不同颜色，方便一眼区分占比
        let toolColors: [NSColor] = [
            PanelAccent.codex.color,
            PanelAccent.external.color,
            NSColor.systemTeal,
            NSColor.systemPurple,
            NSColor.systemGreen,
        ]
        for (itemIndex, item) in items.enumerated() where (item.total ?? 0) > 0 || item.status == .failed || item.missingCalls > 0 {
            let barColor = toolColors[itemIndex % toolColors.count]
            let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
            let name = PanelUI.label(item.name, size: 11, wrapping: false)
            name.widthAnchor.constraint(equalToConstant: 86).isActive = true
            row.addArrangedSubview(name)
            let bar = UsageShareBar(fraction: total > 0 ? (item.total ?? 0) / total : 0, color: barColor)
            row.addArrangedSubview(bar)
            let formatted = (item.total == 0 && (item.missingCalls > 0 || item.status == .failed)) ? "--" : Fmt.tokensAbbr(item.total)
            let value = PanelUI.label(formatted, size: 11, wrapping: false, monospacedDigits: true); value.alignment = .right; value.widthAnchor.constraint(equalToConstant: 52).isActive = true
            row.addArrangedSubview(value)
            let share = total > 0 ? Int(round((item.total ?? 0) / total * 100)) : 0
            row.toolTip = "占比 \(share)% · 输入 \(Fmt.tokensAbbr(item.input)) · 输出 \(Fmt.tokensAbbr(item.output)) · \(item.status.text)"
            if item.missingCalls > 0 {
                row.toolTip = (row.toolTip ?? "") + "\n仅统计可识别的 OpenAI 模型。各模型共 \(item.missingCalls) 次调用缺少用量或模型信息，未计入。"
            }
            name.toolTip = row.toolTip
            name.setAccessibilityHelp(row.toolTip)
            if usesEmber { row.toolTip = nil }
            PanelUI.addFullWidth(row, to: root)
        }
        return root
    }
    @objc private func selectToolPeriod(_ sender: NSButton) {
        guard (0..<3).contains(sender.tag), sender.tag != toolPeriod else { return }
        let restoreFocus = sender.window?.firstResponder === sender
        toolPeriod = sender.tag
        refreshPanelLayout(animating: .tools)
        if restoreFocus {
            if let card = renderedCards[.tools], let button = descendants(card).compactMap({ $0 as? ToolPeriodButton }).first(where: { $0.tag == toolPeriod }) {
                button.window?.makeFirstResponder(button)
            }
        }
    }

    func showUpdateConfirmation(tag: String, notes: String) {
        if updateConfirmation == nil && returnPosition == nil { returnPosition = readingPosition() }
        updateConfirmation = (tag, notes)
        refreshPanelLayout()
    }

    private func makeUpdateConfirmation(tag: String, notes: String) -> NSView {
        let content = PanelUI.stack(spacing: 7)
        PanelUI.addFullWidth(PanelUI.label("发现新版本 \(tag)", size: 13, weight: .semibold), to: content)
        PanelUI.addFullWidth(PanelUI.label("当前版本 \(BuildInfo.version)", size: 11, color: .secondaryLabelColor), to: content)
        PanelUI.addFullWidth(PanelUI.label("本次更新", size: 12, weight: .semibold), to: content)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: panelWidth - 32, height: 100))
        text.isEditable = false; text.isSelectable = true; text.drawsBackground = false
        text.font = NSFont.systemFont(ofSize: 12); text.textColor = .labelColor
        text.textContainerInset = NSSize(width: 0, height: 2)
        text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        let displayedNotes = UpdateCheck.displayNotes(notes)
        let styledNotes = NSMutableAttributedString(string: displayedNotes, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor
        ])
        let noteText = displayedNotes as NSString
        let headingFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let headings: Set<String> = ["新增", "优化", "修复"]
        var searchStart = 0
        let totalLength = noteText.length
        while searchStart < totalLength {
            let lineRange = noteText.lineRange(for: NSRange(location: searchStart, length: 0))
            var contentLength = lineRange.length
            while contentLength > 0 {
                let ch = noteText.character(at: lineRange.location + contentLength - 1)
                if ch == 0x0A || ch == 0x0D { contentLength -= 1 } else { break }
            }
            let contentRange = NSRange(location: lineRange.location, length: contentLength)
            let line = noteText.substring(with: contentRange)
            if headings.contains(line.trimmingCharacters(in: .whitespaces)) {
                styledNotes.addAttribute(.font, value: headingFont, range: contentRange)
            }
            searchStart = NSMaxRange(lineRange)
        }
        text.textStorage?.setAttributedString(styledNotes)
        let notesScroll = NSScrollView()
        updateNotesScroll = notesScroll
        notesScroll.translatesAutoresizingMaskIntoConstraints = false
        notesScroll.drawsBackground = false; notesScroll.hasVerticalScroller = true
        notesScroll.autohidesScrollers = true; notesScroll.documentView = text
        let notesBox = NSBox()
        notesBox.translatesAutoresizingMaskIntoConstraints = false
        notesBox.boxType = .custom
        notesBox.borderWidth = 1
        notesBox.borderColor = .separatorColor
        notesBox.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.35)
        notesBox.cornerRadius = 7
        notesBox.contentViewMargins = .zero
        notesBox.addSubview(notesScroll)
        NSLayoutConstraint.activate([
            notesScroll.topAnchor.constraint(equalTo: notesBox.topAnchor, constant: 7),
            notesScroll.bottomAnchor.constraint(equalTo: notesBox.bottomAnchor, constant: -7),
            notesScroll.leadingAnchor.constraint(equalTo: notesBox.leadingAnchor, constant: 9),
            notesScroll.trailingAnchor.constraint(equalTo: notesBox.trailingAnchor, constant: -9)
        ])
        let measured = (text.string as NSString).boundingRect(
            with: NSSize(width: panelWidth - 62, height: 10000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 12)]).height
        notesBox.heightAnchor.constraint(equalToConstant: min(134, max(48, ceil(measured) + 22))).isActive = true
        PanelUI.addFullWidth(notesBox, to: content)
        PanelUI.addFullWidth(PanelUI.label("安装完成后，应用将自动重启。", size: 11, color: .secondaryLabelColor), to: content)
        let buttons = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 5)
        buttons.addArrangedSubview(PanelUI.spacer())
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelUpdateConfirmation))
        let install = NSButton(title: "下载并安装", target: self, action: #selector(confirmUpdate))
        for button in [cancel, install] { button.bezelStyle = .rounded; buttons.addArrangedSubview(button) }
        PanelUI.addFullWidth(buttons, to: content)
        return content
    }

    @objc private func cancelUpdateConfirmation() {
        updateConfirmation = nil
        refreshPanelLayout()
    }
    @objc private func confirmUpdate() {
        guard let confirmation = updateConfirmation else { return }
        updateConfirmation = nil
        if !isPreviewMode { AnonymousStats.updateConfirmed() }
        onConfirmUpdate?(confirmation.tag, confirmation.notes)
        refreshPanelLayout()
    }

    func verifyBackgroundForPreview() -> Bool {
        guard isPreviewMode, isOpen, let initial = model else { return false }
        let original = backgroundStyle
        defer {
            update(model: initial)
            backgroundStyle = original
            applyBackgroundStyle()
        }
        let sizes = renderedCards.mapValues { $0.frame.size }
        scroll(to: -36)
        let offset = scrollView.contentView.bounds.minY
        func matches(_ expected: PanelMaterial) -> Bool {
            contentController.view.layoutSubtreeIfNeeded()
            guard PanelUI.material == .solid,
                  materialVeil.material == expected, materialVeil.isHidden == !expected.usesGlass,
                  solid.isHidden == expected.usesGlass, effect.isHidden == (expected.style != .classicMaterial),
                  renderedCards.mapValues({ $0.frame.size }) == sizes,
                  abs(scrollView.contentView.bounds.minY - offset) < 1,
                  footerRefreshButtonForPreview?.material == expected else { return false }
            if #available(macOS 26.0, *) {
                let layers = panelContentView.subviews.filter { $0 is NSGlassEffectView }
                guard layers.count == (usesEmber && expected.isLiquid ? 1 : 0) else { return false }
            }
            for view in renderedCards.values {
                if usesEmber, view is EmberQuotaSection { continue }
                guard let card = view as? PanelCardView, card.material == expected else { return false }
                let faces = card.subviews.compactMap { $0 as? MaterialFace }
                guard faces.count == (expected.usesGlass && !usesEmber ? 1 : 0) else { return false }
                if let face = faces.first {
                    guard face.material == expected, face.frame == card.bounds,
                          face.hitTest(NSPoint(x: 10, y: 10)) == nil else { return false }
                    if #available(macOS 26.0, *) {
                        guard face.subviews.contains(where: { $0 is NSGlassEffectView }) == expected.isLiquid else { return false }
                    }
                }
            }
            return true
        }
        let workspace = NSWorkspace.shared
        for style in PanelBackgroundStyle.allCases + [.solid] {
            guard let item = makeBackgroundStyleMenu().items.first(where: { $0.representedObject as? String == style.rawValue }) else { return false }
            guard item.isEnabled == (style != .liquidGlass || Self.supportsLiquidGlass) else { return false }
            if !item.isEnabled { continue }
            selectBackgroundStyle(item)
            let effective = style.effective(liquidSupported: Self.supportsLiquidGlass,
                reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency)
            let expected = PanelMaterial(style: effective, increasedContrast: workspace.accessibilityDisplayShouldIncreaseContrast)
            let selected = makePanelSettingsMenu().items.first { $0.title == "背景样式\t" + style.menuTitle }
            guard backgroundStyle == style, matches(expected),
                  selected?.submenu?.items.first(where: { $0.state == .on })?.representedObject as? String == style.rawValue
            else { return false }
            // 增量刷新会单独替换额度卡和页脚，不能退回默认纯色。
            var changed = initial
            changed.quotaLastOKText = "08:15"
            if !changed.quotas.isEmpty { changed.quotas[0].remaining = 52 }
            update(model: changed)
            guard matches(expected) else { return false }
            update(model: initial)
        }
        return true
    }

    /// 使用演示更新入口及进度通知，验证滚动、安装提示增高和返回更新按钮。全程不运行更新脚本。
    private func verifyEmberUpdateForPreview(_ fixture: UsagePanelModel) -> Bool {
        guard isPreviewMode, isOpen else { return false }
        let controller = UpdateProgressController.shared
        let oldHeight = previewMaxHeight
        let oldDetails = emberDetails
        defer {
            controller.simulateForPreview(phase: .idle, fraction: 0)
            previewMaxHeight = oldHeight
            emberDetails = oldDetails
            refreshPanelLayout()
        }
        func rows() -> [NSView] {
            descendants(panelContentView).filter { $0 is UpdateProgressRowView || $0.identifier?.rawValue == "CodexRole.update" }
        }
        func pinned(_ row: NSView) -> Bool {
            panelContentView.layoutSubtreeIfNeeded()
            let frame = row.convert(row.bounds, to: panelContentView)
            guard rows().count == 1, row.superview === headerContainer,
                  frame.minY >= scrollView.frame.maxY, frame.maxY <= headerContainer.frame.maxY,
                  scrollToEndForPreview() else { return false }
            return row.convert(row.bounds, to: panelContentView) == frame
        }
        previewMaxHeight = 460
        emberDetails = true
        refreshPanelLayout()
        guard let button = rows().first as? PanelActionButton, pinned(button),
              let item = button.menuItem, let action = item.action,
              NSApp.sendAction(action, to: item.target, from: item),
              updateConfirmation != nil, rows().isEmpty else { return false }
        cancelUpdateConfirmation()
        controller.simulateForPreview(phase: .downloading, fraction: 62)
        update(model: fixture)
        guard let progress = rows().first as? UpdateProgressRowView, pinned(progress),
              descendants(progress).contains(where: { ($0 as? NSProgressIndicator)?.doubleValue == 62 }) else { return false }
        let height = headerContainer.frame.height
        controller.simulateForPreview(phase: .installing, fraction: 100)
        NotificationCenter.default.post(name: UpdateProgressController.didChangeNotification, object: controller)
        guard pinned(progress), headerContainer.frame.height > height else { return false }
        controller.simulateForPreview(phase: .failed, fraction: 0)
        update(model: fixture)
        guard let retry = rows().first as? PanelActionButton, pinned(retry) else { return false }
        return true
    }

    func verifyConfirmationForPreview() -> Bool {
        if usesEmber, let model, model.updateItem != nil, !verifyEmberUpdateForPreview(model) {
            print("Ember update header regression failed")
            return false
        }
        var calls: [String] = []
        onConfirmUpdate = { tag, _ in calls.append(tag) }
        showUpdateConfirmation(tag: "v99.0.0", notes: "测试说明")
        guard calls.isEmpty, updateConfirmation != nil else { return false }
        cancelUpdateConfirmation()
        guard calls.isEmpty, updateConfirmation == nil else { return false }
        showUpdateConfirmation(tag: "v99.0.0", notes: "测试说明")
        confirmUpdate()
        guard calls == ["v99.0.0"], updateConfirmation == nil else { return false }
        showUpdateConfirmation(tag: "v99.0.0", notes: Array(repeating: "测试说明", count: 50).joined(separator: "\n"))
        contentController.view.layoutSubtreeIfNeeded()
        guard let notes = updateNotesScroll, notes.isDescendant(of: stack), let document = notes.documentView as? NSTextView,
              document.frame.height > notes.contentView.bounds.height else { return false }
        notes.contentView.scroll(to: NSPoint(x: 0, y: document.frame.height - notes.contentView.bounds.height))
        let notesY = notes.contentView.bounds.minY
        guard notesY > 0 else { return false }
        if let model = model { update(model: model) }
        let original = backgroundStyle
        backgroundStyle = original == .solid ? .classicMaterial : .solid
        applyBackgroundStyle()
        guard let activeNotes = updateNotesScroll, activeNotes.isDescendant(of: stack),
              activeNotes.documentView is NSTextView, abs(activeNotes.contentView.bounds.minY - notesY) < 1 else { return false }
        backgroundStyle = original
        applyBackgroundStyle()
        popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        return updateConfirmation == nil && calls.count == 1
    }

    /// 卡片设置页离线回归：焦点交接、键盘顺序、显隐、排序、恢复与撤销。
    func verifyPanelSettingsForPreview() -> Bool {
        func editor() -> PanelCardSettingsView? { descendants(contentController.view).compactMap { $0 as? PanelCardSettingsView }.first }
        func fail(_ message: String) -> Bool { print("CODEX_CARD_SETTINGS \(message)"); return false }

        // 未进入设置页时菜单入口可用。
        let menu = makePanelSettingsMenu()
        guard menu.items.map(\.title) == ["外观与布局", "面板样式\t\(design.title)", "背景样式\t\(backgroundStyle.menuTitle)",
              "卡片显示与排序…", "", "通用设置", "悬停自动展开", "悬停时隐藏邮箱", "重置动态提醒", "开机自启", "", "退出 CodexUsage"],
              !menu.items[0].isEnabled, !menu.items[5].isEnabled, menu.items[3].isEnabled,
              menu.items[3].action == #selector(showCardSettings), menu.items[3].target === self,
              menu.items[1].submenu?.items.map(\.title) == ["经典", "暖光 · 探索版"],
              menu.items[1].submenu?.items.filter({ $0.state == .on }).map(\.title) == [design.title],
              menu.items[7].indentationLevel > menu.items[6].indentationLevel,
              menu.items[7].isEnabled == panelHoverEnabled, menu.items[7].state == (maskEmailOnHover ? .on : .off),
              let alerts = menu.items[8].submenu,
              alerts.items.map(\.title) == ["系统通知", "菜单栏未读提醒", "面板顶部提醒", "提前 1 小时提醒"],
              alerts.items.map(\.state) == [.on, .on, .on, .off],
              let hoverItem = menu.items.first(where: { $0.title == "悬停自动展开" }),
              hoverItem.action == #selector(toggleHoverPanel), hoverItem.target === self,
              let loginItem = menu.items.first(where: { $0.title == "开机自启" }),
              loginItem.state == .on, loginItem.action != nil, loginItem.target != nil,
              let backgroundMenu = menu.items[2].submenu,
              backgroundMenu.items.map(\.title).contains("纯色"),
              backgroundMenu.items.contains(where: { $0.title.hasPrefix("液态玻璃") }),
              let quitMenuItem = menu.items.last, quitMenuItem.title == "退出 CodexUsage",
              quitMenuItem.action == #selector(AppDelegate.onQuit), quitMenuItem.keyEquivalent == "q",
              quitMenuItem.keyEquivalentModifierMask == .command else { return fail("menu structure") }

        var rightEdge: CGFloat?
        for item in menu.items[1...2] {
            guard item.view == nil, item.isEnabled, let text = item.attributedTitle, text.length > 1,
                  let name = text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont,
                  let value = text.attribute(.font, at: text.length - 1, effectiveRange: nil) as? NSFont,
                  value.pointSize < name.pointSize,
                  let style = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
                  let stop = style.tabStops.first, stop.alignment == .right, abs(text.size().width - stop.location) < 1
            else { return fail("style columns") }
            if let rightEdge, rightEdge != stop.location { return fail("misaligned values") }
            rightEdge = stop.location
            menu.delegate?.menu?(menu, willHighlight: item)
            guard let highlighted = item.attributedTitle, highlighted.string == text.string,
                  highlighted.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .selectedMenuItemTextColor,
                  highlighted.attribute(.foregroundColor, at: highlighted.length - 1, effectiveRange: nil) as? NSColor == .selectedMenuItemTextColor
            else { return fail("style highlight") }
            menu.delegate?.menu?(menu, willHighlight: nil)
            guard item.attributedTitle == text else { return fail("style highlight restoration") }
        }
        if showingEmberSummary { toggleEmberDetails() }
        // 打开设置页：焦点必须落在首行复选框上（焦点残留 ⚙ 设置按钮会让 Space 重弹菜单并关闭面板）
        showCardSettings()
        guard showingCardSettings, let settings = editor() else { return fail("settings page missing") }
        let editing = makePanelSettingsMenu().items
        guard !editing[1].isEnabled, editing[2].isEnabled, !editing[3].isEnabled else { return fail("editing locks") }
        guard let window = contentController.view.window, window.firstResponder === settings.initialKeyView else {
            return fail("focus handoff")
        }
        func key(_ code: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code)
        }
        func button(_ label: String, in page: PanelCardSettingsView) -> NSButton? {
            descendants(page).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label }
        }
        guard let tab = key(48, "\t"), let backTab = key(48, "\t", modifiers: .shift), let space = key(49, " "),
              let firstDown = button("下移" + PanelCardID.quota.title, in: settings),
              let firstUp = button("上移" + PanelCardID.quota.title, in: settings),
              firstDown.image != nil, !firstUp.isEnabled else { return fail("arrow controls") }
        window.sendEvent(tab)
        guard window.firstResponder === firstDown else { return fail("Tab skipped enabled arrow") }
        window.sendEvent(backTab)
        guard window.firstResponder === settings.initialKeyView else { return fail("Shift-Tab did not return to first row") }

        // Space 触发首行复选框：面板保持打开，显隐状态随之切换
        window.sendEvent(space)
        guard isOpen, panelLayout.isVisible(.quota) == false else { return fail("space toggle") }
        window.sendEvent(space)
        guard isOpen, panelLayout.isVisible(.quota) else { return fail("space untoggle") }

        guard settings.verifyDragForPreview(), panelLayout == .default, isOpen else {
            return fail("drag reorder, cancellation or visibility")
        }

        // 排序：把「工具明细」上移，原末位「缓存命中」保持殿后（8 卡默认末两位 = 模型响应、缓存命中）；
        // 重建行后焦点必须落回同一行的上移按钮
        guard let toolsUp = button("上移" + PanelCardID.tools.title, in: settings),
              toolsUp.isEnabled, let focusWindow = toolsUp.window else { return fail("up button") }
        toolsUp.performClick(nil)
        guard panelLayout.order.firstIndex(of: .tools) == 4, panelLayout.visibleOrder.last == .cache else {
            return fail("move up")
        }
        let movedFocus = button("上移" + PanelCardID.tools.title, in: settings)
        guard let movedFocus, focusWindow.firstResponder === movedFocus, movedFocus.isEnabled else {
            return fail("focus restore after move")
        }

        // 10s 数据刷新重建面板：编辑器实例被复用，行内焦点必须原样保留
        guard let model = model, let focusedControl = focusWindow.firstResponder as? NSView else { return fail("model") }
        update(model: model)
        guard focusWindow.firstResponder === focusedControl, isOpen, editor() != nil else {
            return fail("focus across rebuild")
        }

        // 隐藏两张卡并「完成」：重建后实际卡片随之变化（8 卡默认 − 隐藏 2 = 6）
        panelLayout.setVisible(false, for: .tokens)
        panelLayout.setVisible(false, for: .tools)
        guard let finish = button("完成卡片设置", in: settings) else { return fail("finish button") }
        finish.performClick(nil)
        guard !showingCardSettings, editor() == nil else { return fail("finish") }
        stack.layoutSubtreeIfNeeded()
        let cards = stack.arrangedSubviews.filter { $0 is PanelCardView || $0 is EmberQuotaSection }
        guard cards.count == PanelCardID.allCases.count - 2, verifyCardLayoutForPreview() else { return fail("rebuild after finish count=\(cards.count)") }

        // 重开设置页：内存布局保留（隐藏与顺序都在）
        showCardSettings()
        guard let reopened = editor(), reopened.layout.isVisible(.tokens) == false,
              reopened.layout.visibleOrder.last == .cache else { return fail("layout retained") }

        // 恢复默认 + 完成：回到 8 卡默认布局
        let customLayout = panelLayout
        guard let reset = button("恢复默认卡片布局", in: reopened) else {
            return fail("reset button")
        }
        reset.performClick(nil)
        guard panelLayout == .default, let undo = button("撤销恢复", in: reopened) else { return fail("reset layout") }
        undo.performClick(nil)
        guard panelLayout == customLayout else { return fail("undo restore") }
        reset.performClick(nil)
        guard let escape = key(53, "\u{1b}") else { return fail("Escape event") }
        NSApp.sendEvent(escape)
        guard !showingCardSettings, isOpen, editor() == nil else { return fail("Escape did not finish settings") }
        stack.layoutSubtreeIfNeeded()
        let restored = stack.arrangedSubviews.filter { $0 is PanelCardView || $0 is EmberQuotaSection }
        guard restored.count == PanelCardID.allCases.count, verifyCardLayoutForPreview() else { return fail("restored count=\(restored.count)") }

        for iteration in 1...20 {
            showCardSettings()
            guard let page = editor(), window.firstResponder === page.initialKeyView else {
                return fail("focus handoff on opening \(iteration)")
            }
            window.sendEvent(space)
            var expected = PanelCardLayout.default
            expected.setVisible(false, for: .quota)
            guard panelLayout == expected, isOpen else { return fail("Space did not toggle only the first card on opening \(iteration)") }
            window.sendEvent(space)
            guard panelLayout == .default else { return fail("Space did not restore the first card on opening \(iteration)") }
            finishCardSettings()
        }
        return true
    }

    private static var supportsLiquidGlass: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }
    private func applyBackgroundStyle() {
        let effective = backgroundStyle.effective(liquidSupported: Self.supportsLiquidGlass,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        solid.isHidden = effective != .solid
        effect.isHidden = effective != .classicMaterial
        let material = PanelMaterial(style: effective, increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        guard materialVeil.apply(material), isOpen else { return }
        // 切换材质留在当前页，保留卡片设置和长更新说明各自的滚动位置。
        let pageY = showingCardSettings || updateConfirmation != nil ? scrollView.contentView.bounds.minY : nil
        let notesOrigin = updateNotesScroll?.contentView.bounds.origin
        refreshPanelLayout()
        if let pageY { scroll(to: pageY) }
        if let notesOrigin, let notes = updateNotesScroll {
            notes.contentView.scroll(to: notesOrigin)
            notes.reflectScrolledClipView(notes.contentView)
        }
    }
    private func makeBackgroundStyleMenu() -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        for style in PanelBackgroundStyle.allCases {
            let unavailable = style == .liquidGlass && !Self.supportsLiquidGlass
            let item = NSMenuItem(title: unavailable ? "液态玻璃（需 macOS 26+）" : style.menuTitle,
                                  action: #selector(selectBackgroundStyle(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = style.rawValue
            item.state = style == backgroundStyle ? .on : .off
            item.isEnabled = !unavailable
            menu.addItem(item)
        }
        return menu
    }
    @objc private func selectBackgroundStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = PanelBackgroundStyle(rawValue: raw),
              style != .liquidGlass || Self.supportsLiquidGlass else { return }
        backgroundStyle = style
        if !isPreviewMode {
            UserDefaults.standard.set(style.rawValue, forKey: PanelBackgroundStyle.defaultsKey)
        }
        applyBackgroundStyle()
    }

    private func readingPosition() -> PanelReadingPosition {
        PanelReadingPosition(stack: stack, cards: renderedCards, clip: scrollView.contentView)
    }

    private func scroll(to y: CGFloat) {
        let clip = scrollView.contentView
        let lower = min(0, clip.bounds.height - stack.frame.height)
        clip.scroll(to: NSPoint(x: 0, y: min(0, max(y, lower))))
        scrollView.reflectScrolledClipView(clip)
    }

    private func restore(_ position: PanelReadingPosition?) {
        scroll(to: position?.target(in: stack, cards: renderedCards) ?? 0)
    }

    func pinPreview() {
        guard presentedByHover else { return }
        // 固定面板只改变关闭方式，普通操作和后台刷新都沿用原来的隐私状态。
        pinnedFromHover = true
        if showingEmberSummary { emberDetails = false }
        presentedByHover = false
    }

    private func makeFailureSummary() -> NSView {
        let root = PanelUI.stack(spacing: 4)
        let title = showingFailures ? "收起详情" : "查看详情"
        let subject = displayedFailures.count == 1 ? displayedFailures[0].title : "部分数据"
        let item = NSMenuItem(title: "\(subject)未更新  ·  \(title)", action: #selector(toggleFailureDetails), keyEquivalent: "")
        item.target = self
        let details = displayedFailures.flatMap(\.details)
        item.toolTip = details.joined(separator: "\n")
        let button = makeActionButton(item, .subtleAccent)
        button.identifier = NSUserInterfaceItemIdentifier("failureDetails")
        button.action = #selector(toggleFailureDetails)
        button.setAccessibilityExpanded(showingFailures)
        button.setAccessibilityLabel(item.title)
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        button.alignment = .center
        PanelUI.addFullWidth(button, to: root)
        if showingFailures {
            for reason in details {
                PanelUI.addFullWidth(PanelUI.label(reason, size: 11, color: .secondaryLabelColor), to: root)
            }
        }
        return root
    }

    @objc fileprivate func revealRefreshFailure() {
        guard let receipt = refreshReceipt, let first = receipt.failures.first,
              receipt.failures == model?.refreshFailures else { return }
        pinPreview()
        if showingCardSettings { finishCardSettings() }
        if updateConfirmation != nil { cancelUpdateConfirmation() }
        if receipt.failures.count == 1, panelLayout.isExpanded(first.card),
           let card = renderedCards[first.card],
           let label = descendants(card).compactMap({ $0 as? NSTextField }).first(where: {
               !$0.isHiddenOrHasHiddenAncestor && first.matches($0.stringValue)
           }) {
            scroll(to: 8 - PanelReadingPosition.top(of: card, in: stack))
            label.scrollToVisible(label.bounds)
            PanelMotion.reveal(label)
            return
        }
        setFailureDetails(true)
    }

    @objc private func toggleFailureDetails() { setFailureDetails(!showingFailures) }

    private func setFailureDetails(_ visible: Bool) {
        showingFailures = visible
        refreshPanelLayout()
        scroll(to: 0)
        let control = descendants(stack).first { $0.identifier?.rawValue == "failureDetails" }
        if usesEmber, visible, let row = control?.superview { row.scrollToVisible(row.bounds) }
        control?.window?.makeFirstResponder(control)
    }

    private func refreshPanelLayout(animating id: PanelCardID? = nil) {
        let reading = readingPosition()
        let secondaryPage = showingCardSettings || updateConfirmation != nil
        if secondaryPage && returnPosition == nil { returnPosition = reading }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rebuildContent()
        if let button = anchorButton, let window = button.window, isOpen {
            layoutPanel(anchoredTo: button, buttonWindow: window)
            if secondaryPage {
                scroll(to: 0)
            } else {
                restore(returnPosition ?? reading)
                returnPosition = nil
            }
        }
        CATransaction.commit()
        if let id, let card = renderedCards[id] as? PanelCardView, isOpen {
            PanelMotion.reveal(card.contentStack)
        }
    }
    private func toggleCard(_ id: PanelCardID) {
        // 折叠会重建整张卡片。让键盘仍停在刚操作的标题上，方便再次开合。
        let focused = contentController.view.window?.firstResponder as? PanelDisclosureButton
        let restoreFocus = renderedCards[id].map { focused?.isDescendant(of: $0) == true } ?? false
        let expanded = id == .quotaHistory ? quotaHistoryExpanded : panelLayout.isExpanded(id)
        panelLayout.setExpanded(!expanded, for: id)
        persistPanelLayout()
        refreshPanelLayout(animating: id)
        if let card = renderedCards[id],
           let arrow = descendants(card).compactMap({ $0 as? PanelDisclosureButton }).first(where: { !$0.participatesInKeyViewLoop }) {
            PanelMotion.rotate(arrow, expanding: panelLayout.isExpanded(id))
        }
        if restoreFocus, let card = renderedCards[id],
           let title = descendants(card).compactMap({ $0 as? PanelDisclosureButton })
               .first(where: { $0.participatesInKeyViewLoop }) {
            title.window?.makeFirstResponder(title)
        }
    }

    @objc private func toggleCodex() {
        showingAccountTrend = false
        toggleCard(.tokens)
    }
    @objc private func toggleExternal() { toggleCard(.tools) }
    @objc private func toggleUsageScope(_ sender: NSButton) {
        let hadFocus = sender.window?.firstResponder === sender
        activeDailyChart?.clearSelectionForAccountChange()
        showingAccountTrend.toggle()
        refreshPanelLayout(animating: .tokens)
        if hadFocus, let button = usageScopeButton { button.window?.makeFirstResponder(button) }
    }

    private var usageScopeButton: NSButton? {
        renderedCards[.tokens].flatMap { card in
            descendants(card).compactMap { $0 as? NSButton }.first { $0.action == #selector(toggleUsageScope(_:)) }
        }
    }
    @objc private func toggleResponse() { toggleCard(.response) }
    @objc private func toggleCache() { toggleCard(.cache) }
    @objc private func toggleCodexBucket(_ sender: NSButton) {
        let hasFocus = sender.window?.firstResponder === sender
        expandedCodexBuckets = toggledBucket(sender.tag, expanded: expandedCodexBuckets)
        refreshPanelLayout(animating: .tokens)
        if hasFocus, let row = descendants(stack).compactMap({ $0 as? TokenBucketRow }).first(where: { $0.tag == sender.tag }) {
            row.window?.makeFirstResponder(row)
        }
    }
    // 选择周期后恢复同组的键盘焦点。
    @objc private func toggleResponsePeriod(_ sender: NSButton) {
        guard (0..<3).contains(sender.tag), sender.tag != responsePeriod else { return }
        let restoreFocus = sender.window?.firstResponder === sender
        responsePeriod = sender.tag
        refreshPanelLayout(animating: .response)
        if restoreFocus {
            if let button = descendants(stack).compactMap({ $0 as? ToolPeriodButton }).first(where: {
                $0.tag == responsePeriod && $0.accessibilityLabel()?.hasPrefix("模型响应") == true }) {
                button.window?.makeFirstResponder(button)
            }
        }
    }
    @objc private func toggleCachePeriod(_ sender: NSButton) {
        guard (0..<3).contains(sender.tag), sender.tag != cachePeriod else { return }
        let restoreFocus = sender.window?.firstResponder === sender
        cachePeriod = sender.tag
        refreshPanelLayout(animating: .cache)
        if restoreFocus {
            if let button = descendants(stack).compactMap({ $0 as? ToolPeriodButton }).first(where: {
                $0.tag == cachePeriod && $0.accessibilityLabel()?.hasPrefix("缓存命中") == true }) {
                button.window?.makeFirstResponder(button)
            }
        }
    }
    private func toggledBucket(_ index: Int, expanded: Set<Int>) -> Set<Int> {
        guard (0..<3).contains(index) else { return expanded }
        var result = expanded
        if result.contains(index) { result.remove(index) } else { result.insert(index) }
        return result
    }
    @objc fileprivate func requestUpdateCheck() { onCheckUpdate?() }
    @objc fileprivate func requestUseReset() {
        if masksIdentity {
            pinPreview()
            pinnedFromHover = false
            refreshPanelLayout()
            return
        }
        onUseReset?()
    }
    func setUpdateMessage(_ message: String?, dismissAfter: TimeInterval? = nil) {
        updateMessageDismissal?.cancel()
        updateMessageDismissal = nil
        updateMessage = message
        if isOpen { refreshPanelLayout() }
        if message != nil, let delay = dismissAfter {
            let dismissal = DispatchWorkItem { [weak self] in self?.setUpdateMessage(nil) }
            updateMessageDismissal = dismissal
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: dismissal)
        }
    }

    func resetSummaryExpansion() {
        resetSummaryExpanded = nil
        revealingHiddenReset = false
        tiboSummaryExpanded = false
    }

    private func resetIsExpanded(_ section: UsagePanelModel.ResetSection) -> Bool {
        // 待核对的用卡记录直接可见。临期信息在暖光概览行内显示。
        resetSummaryExpanded ?? (usesEmber ? section.hasUnresolvedRedemption : section.expandsByDefault)
    }

    private func makeResetCardSection(_ model: UsagePanelModel.ResetSection) -> ResetCardSectionView {
        ResetCardSectionView(model: model, expanded: resetIsExpanded(model),
            target: self, useAction: #selector(requestUseReset), toggleAction: #selector(toggleResetSummary(_:)))
    }

    @objc private func toggleResetSummary(_ sender: NSButton) {
        guard let section = model?.resetCards, !section.rows.isEmpty else { return }
        resetSummaryExpanded = !resetIsExpanded(section)
        refreshSummaryCard(.resetCards, from: sender)
    }

    @objc private func toggleTiboSummary(_ sender: NSButton) {
        // 展开历史本身不代表逐条查阅，也不能清掉顶部仍未读的预告。
        tiboSummaryExpanded.toggle()
        if !tiboSummaryExpanded, focusedTibo?.alert.confirmed == true { focusedTibo = nil }
        refreshSummaryCard(.tibo, from: sender)
    }

    /// An explicit request to view an alert is the only automatic navigation.
    /// Hover and ordinary panel opening never consume a notification.
    func revealExpiringCards() {
        guard isOpen, let section = model?.resetCards, section.useEnabled,
              section.rows.contains(where: { $0.expiryHint?.urgent == true }) else { return }
        pinPreview()
        if showingCardSettings { finishCardSettings() }
        if updateConfirmation != nil { cancelUpdateConfirmation() }
        // 只在本次查看期间显示该卡，关闭面板或切换账号立即恢复原布局。
        revealingHiddenReset = !panelLayout.isVisible(.resetCards)
        resetSummaryExpanded = true
        refreshPanelLayout()
        if let card = renderedCards[.resetCards] {
            scroll(to: 8 - PanelReadingPosition.top(of: card, in: stack))
            PanelMotion.reveal(card)
        }
    }

    func revealTibo(_ alert: TiboAlert) {
        guard isOpen else { return }
        pinPreview()
        if showingCardSettings { finishCardSettings() }
        if updateConfirmation != nil { cancelUpdateConfirmation() }
        let row = model?.tibo?.rows.first { $0.unreadKey == alert.key }
        // 已读会立即重建模型。先记住目标行，确保第三方原帖仅由用户主动点击打开。
        if usesEmber { emberDetails = true }
        focusedTibo = (alert, row)
        tiboSummaryExpanded = alert.confirmed
        tiboAlerts.dismiss(alert.key)
        refreshPanelLayout()
        if let card = renderedCards[.tibo] {
            let top = PanelReadingPosition.top(of: card, in: stack)
            scroll(to: 8 - top)
            let target = descendants(card).first { $0.identifier?.rawValue == "tibo.detail" }
            if let target { target.scrollToVisible(target.bounds) }
            PanelMotion.reveal(target ?? card)
        } else {
            scroll(to: 0)
        }
    }

    func clearStaleTiboSnapshot(events: [TiboEvent], now: Date) {
        guard let focusedTibo, focusedTibo.alert.isSuperseded(by: events, now: now) else { return }
        self.focusedTibo = nil
        if isOpen { refreshPanelLayout() }
    }

    private func refreshSummaryCard(_ id: PanelCardID, from sender: NSButton) {
        let restoreFocus = sender.window?.firstResponder === sender
        refreshPanelLayout(animating: id)
        if restoreFocus, let card = renderedCards[id],
           let title = descendants(card).compactMap({ $0 as? PanelDisclosureButton })
               .first(where: \.participatesInKeyViewLoop) {
            title.window?.makeFirstResponder(title)
        }
    }

    private func makeTiboSection(_ model: UsagePanelModel.TiboSection) -> NSView {
        let card = PanelCardView(padding: 8, continuous: usesEmber)
        let history = model.rows.filter(\.confirmed)
        let preview = model.rows.first { !$0.confirmed }
        let inBanner = preview?.unreadKey.map { $0 == self.model?.tiboBanner?.key } ?? false
        let count = "历史 \(history.count) 条"
        let header: NSStackView
        if history.isEmpty {
            header = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
            header.heightAnchor.constraint(equalToConstant: 24).isActive = true
            header.addArrangedSubview(PanelUI.symbol("bell", size: 14))
            header.addArrangedSubview(PanelUI.label("Tibo 重置动态", size: 12, weight: .semibold, wrapping: false))
            header.addArrangedSubview(PanelUI.spacer())
            if inBanner { header.addArrangedSubview(PanelUI.label(count, size: 11, color: .secondaryLabelColor)) }
        } else {
            header = PanelSectionHeading.make(title: "Tibo 重置动态", symbol: "bell",
                expanded: tiboSummaryExpanded, target: self, action: #selector(toggleTiboSummary(_:)),
                accessory: PanelUI.label(count, size: 11, color: .secondaryLabelColor, wrapping: false))
            if let title = header.arrangedSubviews.compactMap({ $0 as? PanelDisclosureButton }).first {
                title.setAccessibilityLabel("\(tiboSummaryExpanded ? "收起" : "展开") Tibo 重置动态，\(count)")
                title.setAccessibilityExpanded(tiboSummaryExpanded)
            }
        }
        PanelUI.addFullWidth(header, to: card.contentStack)
        let focus: TiboFocus? = focusedTibo.map { selected in
            let key = selected.row?.eventKey ?? selected.alert.key
            return (selected.alert, model.rows.first { $0.eventKey == key } ?? selected.row)
        }
        if let focus, !focus.alert.confirmed {
            PanelUI.addFullWidth(makeTiboDetail(focus), to: card.contentStack)
        }
        let inDetail = focus?.alert.confirmed == false &&
            (preview?.eventKey == nil || preview?.eventKey == focus?.row?.eventKey)
        if let preview, !inBanner, !inDetail {
            if preview.text.hasPrefix("预估 ") {
                let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
                let status = PanelUI.label(preview.isCredit ? "预计发卡" : "预计重置", size: 11, color: .secondaryLabelColor, wrapping: false)
                status.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(status)
                row.addArrangedSubview(PanelUI.spacer())
                row.addArrangedSubview(makeTiboItem(preview, title: String(preview.text.dropFirst("预估 ".count))))
                PanelUI.addFullWidth(row, to: card.contentStack)
            } else {
                PanelUI.addFullWidth(makeTiboItem(preview, title: preview.text), to: card.contentStack)
            }
        }
        if let confirmation = model.confirmation, !tiboSummaryExpanded || !history.contains(where: { $0.eventKey == confirmation.key }) {
            PanelUI.addFullWidth(makeTiboConfirmation(confirmation), to: card.contentStack)
        } else if preview == nil, !history.isEmpty, focus == nil, !tiboSummaryExpanded {
            PanelUI.addFullWidth(PanelUI.label("暂无重置预告", size: 11, color: .secondaryLabelColor), to: card.contentStack)
        }
        for notice in PanelUI.notices(model.notices) {
            PanelUI.addFullWidth(notice, to: card.contentStack)
        }
        if let focus, focus.alert.confirmed, !history.contains(where: { $0.eventKey == focus.row?.eventKey }) {
            // 来源尚未加载或该记录已滚出近期列表，保留用户正在查看的通知快照。
            PanelUI.addFullWidth(makeTiboDetail(focus), to: card.contentStack)
        }
        if tiboSummaryExpanded {
            for event in history {
                if let focus, focus.alert.confirmed, let key = event.eventKey, key == focus.row?.eventKey {
                    PanelUI.addFullWidth(makeTiboDetail((focus.alert, event)), to: card.contentStack)
                    continue
                }
                let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 5)
                row.addArrangedSubview(PanelUI.symbol("checkmark.circle.fill", size: 12, color: .systemGreen))
                row.addArrangedSubview(makeTiboItem(event, title: event.text))
                row.addArrangedSubview(PanelUI.spacer())
                PanelUI.addFullWidth(row, to: card.contentStack)
            }
        }
        return card
    }

    // 确认只在原卡片内留一行结果。查看详情仍走通知的同一条定位、已读路径。
    private func makeTiboConfirmation(_ alert: TiboAlert) -> NSView {
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 5)
        let green = RemainingColorTier.green.color()
        row.addArrangedSubview(PanelUI.symbol("checkmark.circle.fill", size: 13, color: green))
        row.addArrangedSubview(PanelUI.label(alert.title, size: 12, weight: .medium, wrapping: false))
        row.addArrangedSubview(PanelUI.spacer())
        let button = PanelActionButton(frame: .zero)
        button.identifier = .init("tibo.confirmation")
        button.title = "查看 ›"
        button.target = self
        button.action = #selector(viewTiboConfirmation(_:))
        button.style = .plain
        button.pointingHandCursor = true
        button.isBordered = false
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = alert.detail
        button.setAccessibilityLabel("查看\(alert.title)，\(alert.detail)")
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        button.widthAnchor.constraint(equalToConstant: 40).isActive = true
        row.addArrangedSubview(button)
        return row
    }

    @objc private func viewTiboConfirmation(_ sender: NSButton) {
        if let confirmation = model?.tibo?.confirmation { tiboAlerts.view(confirmation.key) }
    }

    private func makeTiboDetail(_ focus: TiboFocus) -> NSView {
        let (alert, event) = focus
        let detail = PanelUI.stack(spacing: 3)
        detail.identifier = .init("tibo.detail")
        let title = alert.confirmed ? (event?.text ?? alert.title) : alert.detail
        let headline = PanelUI.label(title, weight: .medium)
        headline.identifier = event?.viewID
        if alert.confirmed {
            let heading = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 5)
            heading.addArrangedSubview(PanelUI.symbol("checkmark.circle.fill", size: 12, color: RemainingColorTier.green.color()))
            heading.addArrangedSubview(headline)
            PanelUI.addFullWidth(heading, to: detail)
            if let audience = event?.audience {
                PanelUI.addFullWidth(PanelUI.label(audience, size: 11, color: .secondaryLabelColor), to: detail)
            }
            PanelUI.addFullWidth(PanelUI.label(alert.detail, size: 11, color: .secondaryLabelColor), to: detail)
        } else {
            PanelUI.addFullWidth(headline, to: detail)
        }
        let source = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        let state: String
        if !alert.confirmed { state = event.map { $0.isCredit ? "预估发卡" : "预估重置" } ?? "预估" }
        else if alert.evidence == .receiptReview { state = "部分账号核验" }
        else if alert.evidence == .sourcePost { state = "原帖确认" }
        else { state = "已确认" }
        source.addArrangedSubview(PanelUI.label("来源 AIHOT · \(state)", size: 11, color: .secondaryLabelColor))
        source.addArrangedSubview(PanelUI.spacer())
        if let event, let item = event.item, let title = event.sourceTitle {
            let button = makeActionButton(item, .plain, title: title + " ↗")
            button.identifier = .init("tibo.source")
            button.pointingHandCursor = true
            button.focusRingType = .default
            button.toolTip = (item.representedObject as? URL)?.absoluteString
            button.setAccessibilityLabel("\(title)，在浏览器中打开")
            source.addArrangedSubview(button)
        }
        PanelUI.addFullWidth(source, to: detail)
        return detail
    }

    private func makeTiboItem(_ event: UsagePanelModel.TiboRow, title: String) -> NSView {
        if let item = event.item {
            let button = makeActionButton(item, .plain, title: title)
            button.pointingHandCursor = true
            button.focusRingType = .default
            button.toolTip = event.text
            button.identifier = event.viewID
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            button.setAccessibilityLabel(event.confirmed ? "已确认，\(event.text)" : event.text)
            return button
        }
        let label = PanelUI.label(title, size: 12)
        label.identifier = event.viewID
        label.toolTip = event.text
        if event.confirmed { label.setAccessibilityLabel("已确认，\(event.text)") }
        return label
    }

    func verifyMultiAccountAlertForPreview() -> Bool {
        func fail(_ reason: String) -> Bool { print("MULTI_ALERT", reason); return false }
        func resetViews() -> [NSView] { renderedCards[.resetCards].map { descendants($0) } ?? [] }
        func strip() -> NSView? {
            resetViews().first { $0.identifier?.rawValue == "reset-expiry" || $0.identifier?.rawValue == "ember.reset.expiry" }
        }
        func openExpiry() -> Bool {
            guard usesEmber else { return true }
            guard let heading = strip(), heading.identifier?.rawValue == "ember.reset.expiry",
                  let button = descendants(heading).compactMap({ $0 as? PanelDisclosureButton }).first,
                  button.accessibilityValue() as? String == "2 张 · 最早 6 小时内到期" else { return false }
            button.performClick(nil)
            return strip()?.identifier?.rawValue == "reset-expiry"
        }
        func switchTo(_ id: String) -> Bool {
            guard let button = descendants(stack).compactMap({ $0 as? NSButton })
                    .first(where: { $0.identifier?.rawValue == "quota-account-" + id }) else { return false }
            button.performClick(nil)
            return true
        }
        guard isPreviewMode, isOpen, let alert = tiboAlerts.banner,
              let original = model, original.quotaAccounts.count == 2, original.quotas.count == 1,
              original.resetCards?.count == 2, openExpiry(), let urgent = strip(), !urgent.visibleRect.isEmpty,
              descendants(urgent).contains(where: { ($0 as? NSTextField)?.stringValue == "1 张将在 6 小时内到期" })
        else { return fail("Pro and urgent expiry") }
        panelLayout.setVisible(false, for: .resetCards)
        refreshPanelLayout()
        guard strip() == nil else { return fail("hide reset card") }
        revealExpiringCards()
        guard strip() != nil, !panelLayout.isVisible(.resetCards), resetViews().filter({ $0.identifier?.rawValue == "reset-card-name" }).count == 2,
              tiboAlerts.banner == alert else { return fail("open expiry without consuming Tibo") }
        guard switchTo("managed:preview-team"), !revealingHiddenReset, renderedCards[.resetCards] == nil
            else { return fail("hidden reset card leaked after switch") }
        panelLayout.setVisible(true, for: .resetCards)
        refreshPanelLayout()
        guard model?.quotas.count == 2, model?.resetCards?.isConfirmedEmpty == true,
              strip() == nil, let card = renderedCards[.resetCards], card.frame.height <= 42,
              resetViews().contains(where: { ($0 as? NSTextField)?.stringValue == "当前账号暂无可用" }),
              tiboAlerts.banner == alert else { return fail("Plus and compact empty state") }
        guard let full = descendants(stack).compactMap({ $0 as? NSTextField }).first(where: {
            $0.identifier?.rawValue.hasPrefix("quotaRemaining-") == true && $0.stringValue == "100%"
        }), full.font?.pointSize == (usesEmber ? 51 : 16), full.bounds.width >= full.intrinsicContentSize.width
        else { return fail("full percentage truncated") }
        guard switchTo("cli"), let fresh = model, fresh.resetCards == original.resetCards, strip() != nil
            else { return fail("switch back to Pro") }
        var amber = fresh
        amber.resetCards?.rows[0].expires = Fmt.expires(Date() + 48 * 3600, compact: true)
        amber.resetCards?.rows[0].expiryHint = ResetExpiryHint(remaining: 48 * 3600)
        update(model: amber)
        guard let warning = strip(), descendants(warning).compactMap({ $0 as? NSTextField }).allSatisfy({
            $0.bounds.width >= $0.intrinsicContentSize.width - 0.5
        }) else { return fail("72-hour strip truncated") }
        var stale = fresh
        stale.resetCards?.notices = [.init(text: "上次结果未知", level: .warning)]
        stale.resetCards?.hasUnresolvedRedemption = true
        update(model: stale)
        guard strip() == nil else { return fail("unverified card warning") }
        presentedByHover = true
        update(model: fresh)
        pinPreview()
        guard let dismiss = descendants(contentController.view).compactMap({ $0 as? NSButton })
            .first(where: { $0.identifier?.rawValue == "tibo.dismiss" }) else { return fail("dismiss button") }
        dismiss.performClick(nil)
        guard checkHoverPresentation(masked: true), tiboAlerts.banner == nil, openExpiry(), strip() != nil,
              let check = resetViews().compactMap({ $0 as? NSButton }).first(where: { $0.title == "核对账号" })
            else { return fail("dismiss while masked") }
        let callback = onUseReset
        defer { onUseReset = callback }
        var requested = false
        onUseReset = { requested = true }
        check.performClick(nil)
        guard !requested, checkHoverPresentation(masked: false),
              resetViews().contains(where: { ($0 as? NSButton)?.title == "使用重置卡" })
            else { return fail("identity confirmation must never redeem") }
        return true
    }

    func resetTiboForReplay() {
        guard isPreviewMode else { return }
        focusedTibo = nil
        tiboSummaryExpanded = false
        if isOpen { scroll(to: 0) }
    }

    func verifyTiboConfirmationForPreview() -> Bool {
        guard isPreviewMode, isOpen, tiboAlerts.unread.count == 1, let alert = tiboAlerts.unread.first,
              alert.confirmed, !alert.isProminent, alert.evidence == .sourcePost,
              tiboAlerts.bell == nil, tiboAlerts.banner == nil,
              !descendants(headerContainer).contains(where: { $0 is TiboBanner }),
              let card = renderedCards[.tibo],
              let button = descendants(card).first(where: { $0.identifier?.rawValue == "tibo.confirmation" }) as? NSButton,
              !button.visibleRect.isEmpty, model?.tibo?.rows.allSatisfy(\.confirmed) == true else { return false }
        button.performClick(nil)
        return tiboAlerts.unread.isEmpty && focusedTibo?.alert.key == alert.key &&
            descendants(stack).contains { $0.identifier?.rawValue == "tibo.detail" && !$0.visibleRect.isEmpty }
    }

    func verifyTiboForPreview(status: NSStatusBarButton) -> Bool {
        func fail(_ step: String) -> Bool { print("TIBO_CHECK \(step)"); return false }
        func button(_ name: String) -> NSButton? {
            descendants(headerContainer).first { $0.identifier?.rawValue == name } as? NSButton
        }
        func toggle(_ index: Int) {
            let menu = tiboAlerts.settingsMenu()
            menu.performActionForItem(at: index)
        }
        func cardViews() -> [NSView] { renderedCards[.tibo].map(descendants) ?? [] }
        func hasForecast() -> Bool {
            cardViews().contains { $0.identifier?.rawValue.hasPrefix("tibo.item.") == true }
        }
        func detail() -> NSView? { descendants(stack).first { $0.identifier?.rawValue == "tibo.detail" } }
        guard isPreviewMode, isOpen, let alert = tiboAlerts.banner,
              let width = status.image?.size.width, tiboAlerts.bell == alert, tiboAlerts.unread.count == 1,
              button("tibo.view") != nil, button("tibo.dismiss") != nil else { return fail("initial state") }
        if showingEmberSummary {
            guard renderedCards[.tibo] == nil, let details = descendants(footerContainer)
                .first(where: { $0.identifier?.rawValue == "CodexRole.footer.details" }) as? NSButton else {
                return fail("compact overview duplicated the banner")
            }
            details.performClick(nil)
            guard !showingEmberSummary, tiboAlerts.banner == alert else { return fail("details consumed forecast") }
        }
        if panelLayout.isVisible(.tibo) {
            let count = model?.tibo?.rows.filter(\.confirmed).count ?? 0
            guard !hasForecast(), cardViews().contains(where: {
                ($0 as? NSTextField)?.stringValue == "历史 \(count) 条"
            }) else { return fail("duplicate forecast below banner") }
            if count > 0 {
                func historyButton() -> NSButton? {
                    cardViews().compactMap { $0 as? NSButton }.first { $0.action == #selector(toggleTiboSummary(_:)) }
                }
                guard let expand = historyButton() else { return fail("history action") }
                expand.performClick(nil)
                guard tiboSummaryExpanded, tiboAlerts.banner == alert,
                      let collapse = historyButton() else { return fail("history consumed forecast") }
                collapse.performClick(nil)
            }
        }
        presentedByHover = true
        if let model { update(model: model) }
        guard tiboAlerts.banner == alert else { return fail("hover consumed unread") }
        presentedByHover = false
        toggle(1)
        guard tiboAlerts.bell == nil, (status.image?.size.width ?? 0) < width,
              tiboAlerts.banner == alert else { return fail("bell preference") }
        toggle(1)
        toggle(2)
        guard button("tibo.view") == nil, tiboAlerts.bell == alert,
              !panelLayout.isVisible(.tibo) || hasForecast() else { return fail("banner preference") }
        toggle(2)
        guard scrollToEndForPreview() else { return fail("scroll fixture") }
        guard let view = button("tibo.view"), !view.visibleRect.isEmpty else { return fail("fixed banner") }
        view.performClick(nil)
        guard tiboAlerts.unread.isEmpty, button("tibo.view") == nil, tiboAlerts.bell == nil,
              isOpen, (status.image?.size.width ?? 0) < width else { return fail("view action") }
        if panelLayout.isVisible(.tibo) {
            guard let card = renderedCards[.tibo], !card.visibleRect.isEmpty else { return fail("reveal") }
        } else {
            guard focusedTibo?.alert == alert, renderedCards[.tibo] == nil else { return fail("hidden snapshot") }
        }
        guard let shown = detail(), !shown.visibleRect.isEmpty,
              descendants(shown).contains(where: { ($0 as? NSTextField)?.stringValue == "来源 AIHOT · 预估重置" }),
              descendants(shown).contains(where: { ($0 as? NSTextField)?.stringValue == alert.detail }),
              !descendants(shown).contains(where: { $0.identifier?.rawValue == "tibo.source" }) else {
            return fail("inline detail or missing-link action")
        }
        let now = Date()
        var event = TiboPreview.announcement(now: now)
        tiboAlerts.ingest([event], now: now)
        guard tiboAlerts.unread.isEmpty else { return fail("duplicate") }
        event.estimateThrough = event.estimateThrough?.addingTimeInterval(3600)
        clearStaleTiboSnapshot(events: [event], now: now)
        guard detail() == nil else { return fail("stale detail") }
        tiboAlerts.ingest([event], now: now)
        guard let changed = tiboAlerts.banner, changed.key != alert.key else { return fail("reschedule") }
        // 让面板夹具与上面的模拟改期一致，再用原生关闭按钮验证恢复摘要。
        if panelLayout.isVisible(.tibo) {
            guard var fixture = model, let index = fixture.tibo?.rows.firstIndex(where: { !$0.confirmed })
            else { return fail("missing forecast") }
            fixture.tibo?.rows[index].unreadKey = changed.key
            fixture.tibo?.rows[index].eventKey = event.alertKey
            update(model: fixture)
            guard !hasForecast() else { return fail("rescheduled forecast duplicated") }
        }
        guard let close = button("tibo.dismiss") else { return fail("dismiss action") }
        close.performClick(nil)
        guard button("tibo.dismiss") == nil, tiboAlerts.bell == nil, isOpen, detail() == nil,
              !panelLayout.isVisible(.tibo) || hasForecast() else { return fail("dismiss") }

        // 先预告、再确认另一事件。点击确认只消费这一条，保留独立预告。
        var other = event
        other.id = "test-independent"
        tiboAlerts.ingest([other], now: now)
        var confirmed = event
        confirmed.id = "test-confirmation"
        confirmed.status = "confirmed"
        confirmed.occurredAt = now
        tiboAlerts.ingest([other, confirmed], now: now)
        guard tiboAlerts.unread.count == 2, tiboAlerts.banner?.matches(other) == true,
              tiboAlerts.bell?.matches(other) == true,
              var fixture = model else { return fail("multiple notices") }
        let source = NSMenuItem()
        source.representedObject = URL(string: "https://x.com/demo/status/1")
        fixture.tibo?.rows.append(.init(text: "额度重置已完成", confirmed: true, item: source,
            unreadKey: confirmed.alertKey, eventKey: confirmed.alertKey))
        update(model: fixture)
        if panelLayout.isVisible(.tibo) {
            guard let open = cardViews().first(where: { $0.identifier?.rawValue == "tibo.confirmation" }) as? NSButton
            else { return fail("confirmation action") }
            open.performClick(nil)
        } else {
            tiboAlerts.view(confirmed.alertKey)
        }
        guard tiboAlerts.unread.count == 1, tiboAlerts.banner?.matches(other) == true,
              let confirmation = detail(),
              descendants(confirmation).contains(where: { ($0 as? NSTextField)?.stringValue == "来源 AIHOT · 已确认" }),
              descendants(confirmation).contains(where: {
                  $0.identifier?.rawValue == "tibo.source" && ($0 as? NSButton)?.attributedTitle.string == "查看原帖 ↗"
              }) else { return fail("confirmation detail or unrelated notice consumed") }
        return true
    }

    func verifySummaryCardsForPreview() -> Bool {
        guard isPreviewMode, isOpen, let original = model else { return false }
        resetSummaryExpansion()
        defer {
            resetSummaryExpansion()
            update(model: original)
        }
        func content(_ id: PanelCardID) -> [NSView] { renderedCards[id].map(descendants) ?? [] }
        func labels(_ id: PanelCardID) -> [String] {
            content(id).compactMap { ($0 as? NSTextField)?.stringValue }
        }
        func button(_ id: PanelCardID, action: Selector) -> NSButton? {
            content(id).compactMap { $0 as? NSButton }.first { $0.action == action }
        }
        func detailCount() -> Int {
            content(.resetCards).filter { $0.identifier?.rawValue == "reset-card-name" }.count
        }
        func tiboLinks() -> [URL] {
            content(.tibo).compactMap { ($0 as? PanelActionButton)?.menuItem?.representedObject as? URL }
        }
        func actionLink(_ url: URL) -> NSMenuItem {
            let item = NSMenuItem()
            item.representedObject = url
            return item
        }
        let previewURL = URL(string: "https://example.invalid/estimate")!
        let confirmURL = URL(string: "https://example.invalid/confirmed")!
        let earlierURL = URL(string: "https://example.invalid/earlier")!
        var source = UsagePanelModel.TiboRow(text: "预告", confirmed: false, item: nil)
        guard source.sourceTitle == nil else { return false }
        source.item = actionLink(URL(string: "https://x.com/demo/status/1")!)
        guard source.sourceTitle == "查看原帖" else { return false }
        source.item = actionLink(URL(string: "https://aihot.news/codex-reset")!)
        guard source.sourceTitle == "查看 AIHOT" else { return false }
        var fixture = original
        fixture.resetCards = .init(count: 2, emptyText: nil, rows: [
            .init(name: "测试卡", expires: "今天 10:00", warning: true),
            .init(name: "较晚卡", expires: "2027-01-15 12:00", warning: false)
        ], notices: [], useTitle: "使用重置卡", useEnabled: true, accountTitle: "preview@example.invalid")
        fixture.tibo = .init(rows: [
            .init(text: "预估 明天 15:00–20:00", confirmed: false, item: actionLink(previewURL)),
            .init(text: "12-14 重置卡已发放", confirmed: true, item: actionLink(confirmURL))
        ], notices: [])
        update(model: fixture)
        guard detailCount() == 0, labels(.resetCards).contains("最早到期"), labels(.resetCards).contains("今天 10:00"),
              labels(.resetCards).contains("preview@example.invalid"), tiboLinks() == [previewURL],
              button(.resetCards, action: #selector(requestUseReset))?.isEnabled == true,
              let resetToggle = button(.resetCards, action: #selector(toggleResetSummary(_:))) else { return false }
        resetToggle.performClick(nil)
        guard let tiboToggle = button(.tibo, action: #selector(toggleTiboSummary(_:))) else { return false }
        tiboToggle.performClick(nil)
        guard detailCount() == 2, tiboLinks() == [previewURL, confirmURL] else { return false }

        fixture.tibo?.rows.append(.init(text: "12-12 额度重置已完成", confirmed: true, item: actionLink(earlierURL)))
        fixture.resetCards?.rows[0].expires = "今天 10:01"
        update(model: fixture)
        guard detailCount() == 2, tiboLinks() == [previewURL, confirmURL, earlierURL] else { return false }

        resetSummaryExpansion()
        fixture.resetCards?.rows[1].warning = true
        update(model: fixture)
        refreshPanelLayout()
        guard detailCount() == 2, tiboLinks() == [previewURL] else { return false }

        fixture.resetCards?.rows[1].warning = false
        fixture.resetCards?.hasUnresolvedRedemption = true
        let pending = "上次结果未知，重试可能消耗一张卡。"
        fixture.resetCards?.notices = [.init(text: pending, level: .warning)]
        fixture.resetCards?.useTitle = "核对上次使用"
        update(model: fixture)
        guard detailCount() == 2, labels(.resetCards).contains(pending),
              button(.resetCards, action: #selector(requestUseReset))?.title == "核对上次使用" else { return false }
        button(.resetCards, action: #selector(toggleResetSummary(_:)))?.performClick(nil)
        guard detailCount() == 0, labels(.resetCards).contains(pending) else { return false }

        let unknown = "重置卡获取失败：测试"
        fixture.resetCards = .init(count: nil, emptyText: nil, rows: [], notices: [.init(text: unknown, level: .error)])
        update(model: fixture)
        return labels(.resetCards).contains(unknown) && !labels(.resetCards).contains("暂无可用")
            && button(.resetCards, action: #selector(toggleResetSummary(_:))) == nil
    }

    private func makeActionButton(_ item: NSMenuItem, _ style: PanelActionButton.Style,
                                  title overrideTitle: String? = nil) -> PanelActionButton {
        let button = PanelActionButton()
        button.menuItem = item
        button.style = style
        button.target = self
        button.action = #selector(performAction(_:))
        button.translatesAutoresizingMaskIntoConstraints = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.alignment = style == .prominent ? .center : .left
        button.keyEquivalent = item.keyEquivalent
        // 透传 menu item 的修饰键（默认 .command）：footer 刷新按钮 ⌘R 正确生效，
        // 也修正裸按 r/q 即触发的怪行为
        button.keyEquivalentModifierMask = item.keyEquivalentModifierMask
        button.toolTip = item.toolTip
        button.focusRingType = .none
        let title = overrideTitle ?? item.title
        let prominent = style == .prominent
        let subtle = style == .subtleAccent
        let textColor: NSColor = prominent
            ? Self.prominentTextColor
            : (subtle ? button.material.accent : .labelColor)
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: prominent ? .semibold : (subtle ? .medium : .regular)),
            .foregroundColor: textColor
        ])
        button.setButtonType(.momentaryChange)
        button.isBordered = false
        (button.cell as? NSButtonCell)?.highlightsBy = []
        button.cell?.wraps = true
        button.cell?.lineBreakMode = .byWordWrapping
        // 刷新和错误摘要由调用方定高。
        if style != .subtleAccent {
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: style == .plain ? 26 : 30).isActive = true
        }
        return button
    }

    @objc private func performAction(_ sender: PanelActionButton) {
        guard let item = sender.menuItem, let action = item.action else { return }
        // 只有「退出」先收起面板；刷新等保持面板打开，动作结果就地可见
        if action == #selector(AppDelegate.onQuit) { close() }
        DispatchQueue.main.async {
            _ = NSApp.sendAction(action, to: item.target, from: item)
        }
    }

    /// 视觉回归专用：真实滚动到底部并确认 clip view 位置发生变化。
    func scrollToEndForPreview() -> Bool {
        contentController.view.layoutSubtreeIfNeeded()
        scrollView.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        guard let document = scrollView.documentView else { return false }
        let clip = scrollView.contentView
        let maxY = max(0, document.frame.height - clip.bounds.height)
        guard maxY > 0 else { return false }
        let targetY = -maxY
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(clip)
        return abs(clip.bounds.origin.y - targetY) < 1
    }

    func expandToolsForPreview() { panelLayout.setExpanded(true, for: .tools) }
    func collapseDailyForPreview() { panelLayout.setExpanded(false, for: .tokens) }
    /// 用假数据串联检查页头热区、刷新反馈、错误详情和两种打开方式。
    func verifyPanelPolishForPreview() -> Bool {
        guard isPreviewMode, isOpen, let original = model, let anchor = anchorButton,
              let header = accountMenuButton(), let gear = descendants(headerContainer)
                .compactMap({ $0 as? NSButton }).first(where: { $0.action == #selector(showPanelSettingsMenu(_:)) }),
              let parent = header.superview, header.bounds.width > 220,
              abs(gear.frame.maxX - parent.bounds.maxX) < 1,
              header.hitTest(NSPoint(x: header.frame.midX, y: header.frame.midY)) === header
        else { print("PANEL_POLISH header"); return false }
        guard let heading = descendants(stack).compactMap({ $0 as? PanelHeadingRow }).first,
              heading.disclosure != nil, let container = heading.superview,
              heading.hitTest(heading.convert(NSPoint(x: 4, y: 10), to: container)) === heading
        else { print("PANEL_POLISH header hit area"); return false }
        // 从标题左侧的图标热区真实点击一次，空白区也使用相同路径。
        let wasOpen = codexExpanded
        if let daily = renderedCards[.tokens],
           let row = descendants(daily).compactMap({ $0 as? PanelHeadingRow }).first,
           let window = row.window {
            row.scrollToVisible(row.bounds)
            contentController.view.layoutSubtreeIfNeeded()
            let point = row.convert(NSPoint(x: 4, y: 10), to: nil)
            guard window.contentView?.hitTest(point) === row else {
                print("PANEL_POLISH hit mismatch", row.frame, point, String(describing: window.contentView?.hitTest(point)))
                return false
            }
            guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 65, clickCount: 1, pressure: 1)
                else { return false }
            window.sendEvent(event)
            guard codexExpanded != wasOpen else { print("PANEL_POLISH whole heading"); return false }
            toggleCodex()
        } else { return false }
        let before = original.quotas
        var next = original
        guard let start = before.last?.remaining, !before.isEmpty else { return false }
        next.refreshInFlight = true
        update(model: next)
        let busy = footerRefreshButtonForPreview
        guard busy?.isEnabled == false, busy?.title.contains("刷新中") == false else { print("PANEL_POLISH immediate busy"); return false }
        next.refreshInFlight = false
        next.quotas[before.count - 1].remaining = start - 1
        update(model: next)
        var expired = before
        expired[before.count - 1].resetPresentation = QuotaOverview.resetPresentation(Date(timeIntervalSince1970: 0), now: Date())
        guard PanelRefreshResult.comparing(expired, next) == nil,
              refreshReceipt?.changedWindow == before.last?.title,
              refreshReceipt?.text.contains("\(start)% → \(start - 1)%") == true else { print("PANEL_POLISH receipt"); return false }
        func failureButton() -> NSButton? {
            descendants(footerContainer).compactMap { $0 as? NSButton }.first { $0.action == #selector(revealRefreshFailure) }
        }
        func finishWith(_ result: UsagePanelModel) -> NSButton? {
            var active = original
            active.refreshInFlight = true
            update(model: active)
            update(model: result)
            return failureButton()
        }
        next = original
        let tiboReason = "Tibo 刷新失败：测试超时"
        next.tibo?.notices = [.init(text: tiboReason, level: .error)]
        update(model: next)
        guard failureButton() == nil, let single = finishWith(next), single.title == "Tibo 未更新 ›",
              scrollToEndForPreview() else { print("PANEL_POLISH single failure"); return false }
        single.performClick(nil)
        guard !showingFailures, let card = renderedCards[.tibo],
              descendants(card).contains(where: { ($0 as? NSTextField)?.stringValue == tiboReason && !$0.visibleRect.isEmpty })
        else { print("PANEL_POLISH error target"); return false }
        panelLayout.setVisible(false, for: .tibo)
        refreshPanelLayout()
        failureButton()?.performClick(nil)
        guard showingFailures, renderedCards[.tibo] == nil,
              descendants(stack).contains(where: { ($0 as? NSTextField)?.stringValue == tiboReason })
        else { print("PANEL_POLISH hidden failure"); return false }
        panelLayout.setVisible(true, for: .tibo)
        next = original
        next.officialError = "测试账号请求失败"
        panelLayout.setExpanded(false, for: .tokens)
        finishWith(next)?.performClick(nil)
        guard showingFailures, !codexExpanded,
              descendants(stack).contains(where: { ($0 as? NSTextField)?.stringValue == "账号用量 · 测试账号请求失败" })
        else { print("PANEL_POLISH collapsed failure"); return false }
        panelLayout.setExpanded(wasOpen, for: .tokens)
        next = original
        for i in next.quotas.indices { next.quotas[i].notices = [.init(text: "刷新失败：测试超时", level: .error)] }
        next.codexTokens.notices = [.init(text: "测试来源未更新", level: .error)]
        next.resetCards?.notices = [.init(text: "待核对的用卡记录", level: .warning)]
        guard let multi = finishWith(next), multi.title == "2 项未更新 ›",
              let summary = descendants(stack).first(where: { $0.identifier?.rawValue == "failureDetails" }) as? NSButton,
              descendants(stack).contains(where: { ($0 as? NSTextField)?.stringValue == "待核对的用卡记录" }),
              PanelRefreshResult.comparing(before, next) == nil else { print("PANEL_POLISH errors"); return false }
        summary.performClick(nil)
        guard showingFailures else { print("PANEL_POLISH summary"); return false }
        toggleFailureDetails()
        failureButton()?.performClick(nil)
        guard showingFailures, descendants(stack).contains(where: { ($0 as? NSTextField)?.stringValue == "测试来源未更新" }) else {
            print("PANEL_POLISH error details"); return false
        }
        receiptDismissal?.perform()
        guard failureButton() == nil, showingFailures else { print("PANEL_POLISH receipt expiry"); return false }
        update(model: original)
        expandAllTokenBucketsForPreview()
        guard scrollToEndForPreview() else { print("PANEL_POLISH scroll fixture"); return false }
        let y = scrollView.contentView.bounds.minY
        close()
        presentedByHover = true
        show(anchoredTo: anchor)
        guard checkHoverPresentation(masked: true), abs(scrollView.contentView.bounds.minY) < 1 else {
            print("PANEL_POLISH masked preview"); return false
        }
        close()
        show(anchoredTo: anchor)
        let restoredY = scrollView.contentView.bounds.minY
        guard checkHoverPresentation(masked: false), abs(y - restoredY) < 1 else {
            print("PANEL_POLISH reading position \(y) -> \(restoredY)"); return false
        }
        return true
    }

    func verifyFooterChromeForPreview() -> Bool {
        contentController.view.layoutSubtreeIfNeeded()
        let buttons = descendants(footerContainer).compactMap { $0 as? PanelActionButton }
        let versionID = NSUserInterfaceItemIdentifier("CodexRole.footer.version")
        let updatedAtID = NSUserInterfaceItemIdentifier("CodexRole.footer.updatedAt")
        guard let version = buttons.first(where: { $0.identifier == versionID }) else { return false }
        guard version.target === self, version.action == #selector(requestUpdateCheck),
              version.toolTip?.contains("点击检查更新") == true else { return false }
        guard descendants(footerContainer).contains(where: { $0.identifier == updatedAtID }) else { return false }
        guard let refresh = buttons.first(where: { $0.identifier == PanelActionButton.refreshID }) else { return false }
        // onRefresh 是 AppDelegate 私有方法，编译期拿不到 #selector，用运行时字符串比对
        guard refresh.target === self, refresh.menuItem?.action == NSSelectorFromString("onRefresh"),
              refresh.isEnabled, refresh.keyEquivalent == "r",
              refresh.keyEquivalentModifierMask == .command,
              refresh.title.contains("刷新") else { return false }
        guard !buttons.contains(where: {
            $0.action == #selector(AppDelegate.onQuit) || $0.menuItem?.action == #selector(AppDelegate.onQuit)
        }) else { return false }
        return true
    }
    private var footerRefreshButtonForPreview: PanelActionButton? {
        descendants(footerContainer).first { $0.identifier == PanelActionButton.refreshID } as? PanelActionButton
    }

    /// events 测试用：读取刷新 pill 当前合成标题（含附件符前缀，用 contains 判定状态）。
    func footerRefreshTitleForPreview() -> String? {
        contentController.view.layoutSubtreeIfNeeded()
        return footerRefreshButtonForPreview?.attributedTitle.string
    }
    /// 截图辅助：展示原位卡片设置页（不参与事件断言）。
    func showCardSettingsForPreview() { showCardSettings() }
    func expandAllTokenBucketsForPreview() {
        expandedCodexBuckets = [0, 1, 2]
        panelLayout.setExpanded(true, for: .response)
        panelLayout.setExpanded(true, for: .cache)
        refreshPanelLayout()
    }

    /// 业务模块均使用原生卡片；期望卡片集合由当前布局（显隐 + 顺序）与数据可用性共同决定。
    func verifyCardLayoutForPreview() -> Bool {
        stack.layoutSubtreeIfNeeded()
        if usesEmber {
            let cards = stack.arrangedSubviews.filter { $0 is PanelCardView || $0 is EmberQuotaSection }
            let ordered = visibleCardIDs.compactMap { renderedCards[$0] }
            return stack.spacing == 0 && cards == ordered && cards.count == renderedCards.count &&
                cards.allSatisfy { $0 is EmberQuotaSection || ($0 as? PanelCardView)?.sectionRule != nil } &&
                zip(cards, cards.dropFirst()).allSatisfy { abs($0.frame.minY - $1.frame.maxY) < 1 }
        }
        let cards = stack.arrangedSubviews.compactMap { $0 as? PanelCardView }
        guard let model = model else { return false }
        var expected: [PanelCardID] = []
        for id in panelLayout.visibleOrder {
            switch id {
            case .quota: expected.append(.quota)
            case .resetCards: if model.resetCards != nil { expected.append(.resetCards) }
            case .tibo: if model.tibo != nil { expected.append(.tibo) }
            default: expected.append(id)
            }
        }
        let hasSectionSeparator = stack.arrangedSubviews.contains { ($0 as? NSBox)?.boxType == .separator }
        let hasFooterSeparator = footerContainer.subviews.contains { ($0 as? NSBox)?.boxType == .separator }
        let hasConsistentSpacing = zip(cards, cards.dropFirst()).allSatisfy { previous, card in
            abs(previous.frame.minY - card.frame.maxY - stack.spacing) < 0.01
        }
        guard cards.count == expected.count, !hasSectionSeparator, hasFooterSeparator,
              stack.spacing == 8, hasConsistentSpacing else {
            print("CODEX_CARD_LAYOUT structureFailed cards=\(cards.count) expected=\(expected.count) separators=\(hasSectionSeparator) footer=\(hasFooterSeparator) spacing=\(hasConsistentSpacing)")
            return false
        }
        var historyCardHeight: CGFloat?
        for (index, id) in expected.enumerated() {
            let card = cards[index]
            let inner = descendants(card)
            let ok: Bool
            switch id {
            case .quota:
                let visibleAccounts = inner.compactMap { $0 as? QuotaAccountButton }
                let empty = model.quotaAccounts.isEmpty && QuotaCardSectionView.hasNoQuotaValues(model.quotas)
                let visibleCount = model.quotaAccounts.isEmpty ? (empty ? 0 : model.quotas.count) :
                    visibleAccounts.reduce(0) { $0 + model.quotaAccounts[$1.tag].quotas.count }
                let windows = inner.compactMap { $0 as? QuotaWindowView }
                let labels = inner.compactMap { $0 as? NSTextField }
                let percentages = labels.filter { label in
                    let id = label.identifier?.rawValue
                    return id == "quotaRemaining-5 小时窗口" || id == "quotaRemaining-7 天窗口"
                }
                let percentageEdges = percentages.map { $0.convert($0.bounds, to: card).maxX }
                let resetEdges = labels.filter { $0.identifier?.rawValue.hasPrefix("quotaReset-") == true }
                    .map { $0.convert($0.bounds, to: card).maxX }
                ok = card is QuotaCardSectionView && windows.count == visibleCount
                    && labels.contains { $0.stringValue == "剩余额度" }
                    && labels.contains { $0.stringValue == "尚未获取额度" } == empty
                    && windows.allSatisfy { abs($0.progress.bounds.width - $0.bounds.width) < 0.5 }
                    && percentageEdges.allSatisfy { abs($0 - (percentageEdges.first ?? $0)) < 0.5 }
                    && resetEdges.allSatisfy { abs($0 - (resetEdges.first ?? $0)) < 0.5 }
            case .resetCards: ok = card is ResetCardSectionView
            case .tibo: ok = inner.contains {
                ($0 as? NSTextField)?.stringValue == "Tibo 重置动态" || ($0 as? NSButton)?.title == "Tibo 重置动态"
            }
            case .tokens:
                let buttons = inner.compactMap { $0 as? PanelDisclosureButton }.filter { $0.action == #selector(toggleCodex) }
                ok = buttons.count == 2 && inner.contains(where: { $0 is TokenSectionView }) == !showingAccountTrend
                    && (usageScopeButton != nil) == codexExpanded
            case .cache, .response:
                let expanded = panelLayout.isExpanded(id)
                ok = inner.contains(where: { $0 is PeriodSectionView })
                    && inner.filter({ $0 is ToolPeriodButton }).count == (expanded ? 3 : 0)
                    && inner.contains(where: { ($0 as? NSButton)?.accessibilityLabel() == "口径说明" }) == (expanded && id == .response)
            case .quotaHistory:
                let buttons = inner.compactMap { $0 as? PanelDisclosureButton }.filter { $0.action == #selector(toggleQuotaHistory) }
                if quotaHistoryExpanded { historyCardHeight = card.frame.height }
                ok = buttons.count == 2
            case .tools:
                let buttons = inner.compactMap { $0 as? PanelDisclosureButton }.filter { $0.action == #selector(toggleExternal) }
                ok = buttons.count == 2
            }
            guard ok else {
                print("CODEX_CARD_LAYOUT mismatch index=\(index) id=\(id.rawValue)")
                return false
            }
        }
        let expectedHistoryHeight: CGFloat = model.quotaHistory.isEmpty ? 65 : 178
        if quotaHistoryExpanded, let height = historyCardHeight, abs(height - expectedHistoryHeight) > 0.01 {
            print("CODEX_CARD_LAYOUT quota height=\(height) expected=\(expectedHistoryHeight)"); return false
        }
        return cards.enumerated().allSatisfy { index, card in
            card.layoutSubtreeIfNeeded()
            let content = card.contentStack.frame
            let valid = card.frame.height > 0
                && abs(card.frame.width - (panelWidth - 32)) < 0.01
                && abs(card.frame.minX - 16) < 0.01
                && abs(content.minX - 8) < 0.01
                && abs(content.maxX - (card.bounds.width - 8)) < 0.01
                && abs(content.height - (card.bounds.height - 16)) < 0.01
                && card.layer?.cornerRadius == 12
                && card.layer?.borderWidth == 0.5
            if !valid { print("CODEX_CARD_LAYOUT index=\(index) frame=\(card.frame) content=\(content) radius=\(card.layer?.cornerRadius ?? -1) border=\(card.layer?.borderWidth ?? -1)") }
            return valid
        }
    }

    func scrollQuotaHistoryForPreview() {
        if let view = descendants(stack).compactMap({ $0 as? QuotaCycleHistoryView }).first {
            var card: NSView? = view
            while card != nil && !(card is PanelCardView) { card = card?.superview }
            if let card = card { card.scrollToVisible(card.bounds) } else { view.scrollToVisible(view.bounds) }
        }
    }

    func verifyQuotaHistoryEventsForPreview() -> Bool {
        guard let chart = descendants(stack).compactMap({ $0 as? QuotaCycleChart }).first,
              let window = chart.window, quotaHistoryUI.browser.records.count >= 13 else { return false }
        chart.scrollToVisible(chart.bounds); chart.updateTrackingAreas()
        let visible = quotaHistoryUI.browser.visible
        guard visible.count == 6, chart.bounds.width >= 200,
              (chart.accessibilityChildren()?.count ?? 0) == 6 else { return false }
        let column = (chart.bounds.width - 22) / 6
        let location = chart.convert(NSPoint(x: 22 + column * 4.5, y: 30), to: nil)
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 81, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 82, clickCount: 1, pressure: 0) else { return false }
        window.sendEvent(down); window.sendEvent(up)
        guard quotaHistoryUI.browser.selectedCycleID == visible[4].id else { print("QUOTA_EVENT click failed loc=\(location) chart=\(chart.frame) clip=\(scrollView.contentView.bounds) hit=\(String(describing: window.contentView?.hitTest(location))) selected=\(String(describing: quotaHistoryUI.browser.selectedCycleID)) expected=\(visible[4].id)"); return false }
        let hoverPoint = chart.convert(NSPoint(x: 22 + column * 2.5, y: 30), to: nil)
        guard let move = NSEvent.mouseEvent(with: .mouseMoved, location: hoverPoint, modifierFlags: [], timestamp: 0,
              windowNumber: window.windowNumber, context: nil, eventNumber: 83, clickCount: 0, pressure: 0) else { return false }
        window.sendEvent(move)
        guard quotaHistoryUI.hover == visible[2].id else { print("QUOTA_EVENT hover failed"); return false }
        let blankPoint = chart.convert(NSPoint(x: 5, y: 30), to: nil)
        guard let blank = NSEvent.mouseEvent(with: .mouseMoved, location: blankPoint, modifierFlags: [], timestamp: 0,
              windowNumber: window.windowNumber, context: nil, eventNumber: 84, clickCount: 0, pressure: 0) else { return false }
        window.sendEvent(blank)
        guard quotaHistoryUI.hover == nil, quotaHistoryUI.browser.selectedCycleID == visible[4].id else { print("QUOTA_EVENT hover restore failed"); return false }
        guard window.makeFirstResponder(chart), let left = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}", isARepeat: false, keyCode: 123) else { return false }
        for _ in 0..<6 { window.sendEvent(left) }
        guard quotaHistoryUI.browser.olderPage == 1, let chosen = quotaHistoryUI.browser.selectedCycleID else { print("QUOTA_EVENT key failed"); return false }
        if let model = model { update(model: model) }
        guard quotaHistoryUI.browser.selectedCycleID == chosen, quotaHistoryUI.browser.olderPage == 1 else { return false }
        func click(_ view: NSView) -> Bool {
            view.scrollToVisible(view.bounds)
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 91, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 92, clickCount: 1, pressure: 0) else { return false }
            window.sendEvent(down); window.sendEvent(up); return true
        }
        guard let more = descendants(stack).compactMap({ $0 as? NSButton }).first(where: { $0.title == "更早记录" }),
              click(more), quotaHistoryUI.browser.visibleLimit == min(24, quotaHistoryUI.browser.records.count) else { print("QUOTA_EVENT more failed"); return false }
        guard let earlier = descendants(stack).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == "更早的额度周期" }),
              click(earlier), quotaHistoryUI.browser.olderPage == 2 else { print("QUOTA_EVENT earlier failed"); return false }
        func heading() -> PanelDisclosureButton? {
            descendants(stack).compactMap { $0 as? PanelDisclosureButton }.first { $0.action == #selector(toggleQuotaHistory) }
        }
        let pageSelection = quotaHistoryUI.browser.selectedCycleID
        guard let close = heading(), click(close), !quotaHistoryExpanded,
              descendants(stack).compactMap({ $0 as? QuotaCycleChart }).isEmpty,
              let open = heading(), click(open), quotaHistoryExpanded,
              quotaHistoryUI.browser.selectedCycleID == pageSelection, quotaHistoryUI.browser.olderPage == 2 else { print("QUOTA_EVENT collapse failed"); return false }
        resetQuotaHistoryAccount()
        guard quotaHistoryUI.browser.selectedCycleID == nil, quotaHistoryUI.browser.records.isEmpty else { return false }
        if let model = model { update(model: model) }
        guard quotaHistoryUI.browser.selectedCycleID == quotaHistoryUI.browser.records.last?.id else { return false }
        return true
    }

    /// 面板事件回归：核对模型行、工具周期和简析开合状态。
    func verifyTokenBucketInteractionsForPreview() -> Bool {
        func rows() -> [TokenBucketRow] {
            descendants(stack).compactMap { $0 as? TokenBucketRow }.filter { $0.action == #selector(toggleCodexBucket(_:)) }.sorted { $0.tag < $1.tag }
        }
        guard rows().count == 3, rows().allSatisfy({ $0.verifyHoverForPreview() }) else { return false }
        guard let window = rows()[0].window, window.makeFirstResponder(rows()[0]),
              let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) else { return false }
        window.sendEvent(space)
        guard expandedCodexBuckets == [0] else { return false }
        for index in 1..<3 { rows()[index].performClick(nil) }
        guard expandedCodexBuckets == [0, 1, 2] else { return false }
        rows()[1].performClick(nil)
        guard expandedCodexBuckets == [0, 2], let model = model else { return false }
        update(model: model)
        guard expandedCodexBuckets == [0, 2] else { return false }
        // --visual-preview-tools 会预先展开工具明细。先验证初态，避免把已打开的卡片关掉。
        guard externalExpanded == CommandLine.arguments.contains("--visual-preview-tools") else { return false }
        if !externalExpanded { toggleExternal() }
        // 卡头周期筛选 chips 现在有三组（工具明细/模型响应/缓存命中），按 accessibility 前缀取本组断言。
        func periods() -> [ToolPeriodButton] {
            descendants(stack).compactMap { $0 as? ToolPeriodButton }
                .filter { $0.accessibilityLabel()?.hasPrefix("工具明细") == true }.sorted { $0.tag < $1.tag }
        }
        func memMatchesPeriod(_ index: Int) -> Bool {
            guard let card = renderedCards[.tools],
                  let mem = model.tools[index].first(where: { $0.name == NowledgeUsageReader.name }) else { return false }
            return descendants(card).compactMap { $0 as? NSTextField }.contains {
                $0.stringValue == mem.name && $0.toolTip?.contains("共 \(index + 1) 次") == true
            }
        }
        guard externalExpanded, periods().count == 3, memMatchesPeriod(0) else { return false }
        periods()[2].performClick(nil)
        guard toolPeriod == 2, externalExpanded, expandedCodexBuckets == [0, 2], periods()[2].accessibilityValue() as? Int == 1, memMatchesPeriod(2) else { return false }
        guard window.makeFirstResponder(periods()[1]) else { return false }
        window.sendEvent(space)
        guard toolPeriod == 1, externalExpanded, expandedCodexBuckets == [0, 2], memMatchesPeriod(1) else { return false }
        toggleExternal()
        guard !externalExpanded, periods().isEmpty, toolPeriod == 1 else { return false }
        toggleExternal()
        guard externalExpanded, periods().count == 3, periods()[1].accessibilityValue() as? Int == 1 else { return false }
        // 「模型响应」卡头 chips：切换周期 + 选中态 + 不重选 no-op。
        func responseChips() -> [ToolPeriodButton] {
            descendants(stack).compactMap { $0 as? ToolPeriodButton }
                .filter { $0.accessibilityLabel()?.hasPrefix("模型响应") == true }.sorted { $0.tag < $1.tag }
        }
        func disclosure(_ action: Selector) -> PanelDisclosureButton? {
            descendants(stack).compactMap { $0 as? PanelDisclosureButton }.first { $0.action == action }
        }
        func cacheChips() -> [ToolPeriodButton] {
            descendants(stack).compactMap { $0 as? ToolPeriodButton }
                .filter { $0.action == #selector(toggleCachePeriod(_:)) }.sorted { $0.tag < $1.tag }
        }
        guard !responseExpanded, !cacheExpanded, responseChips().isEmpty, cacheChips().isEmpty else { return false }
        guard let cacheTitle = disclosure(#selector(toggleCache)), window.makeFirstResponder(cacheTitle) else { return false }
        window.sendEvent(space)
        guard cacheExpanded, cacheChips().count == 3,
              let newTitle = disclosure(#selector(toggleCache)), window.firstResponder === newTitle else { return false }
        cacheChips()[2].performClick(nil)
        guard cachePeriod == 2, cacheChips()[2].accessibilityValue() as? Int == 1 else { return false }
        disclosure(#selector(toggleCache))?.performClick(nil)
        guard !cacheExpanded, cacheChips().isEmpty else { return false }
        disclosure(#selector(toggleResponse))?.performClick(nil)
        guard responseExpanded, responseChips().count == 3, responseChips()[1].accessibilityValue() as? Int == 1 else { return false }
        responseChips()[0].performClick(nil)
        guard responsePeriod == 0, responseChips()[0].accessibilityValue() as? Int == 1,
              responseChips()[1].accessibilityValue() as? Int == 0 else { return false }
        responseChips()[0].performClick(nil)
        guard responsePeriod == 0 else { return false }
        responseChips()[2].performClick(nil)
        guard responsePeriod == 2, responseChips()[2].accessibilityValue() as? Int == 1 else { return false }
        responseChips()[1].performClick(nil)
        guard responsePeriod == 1 else { return false }
        func dailyButtons() -> [PanelDisclosureButton] {
            descendants(stack).compactMap { $0 as? PanelDisclosureButton }.filter { $0.action == #selector(toggleCodex) }
        }
        guard dailyButtons().count == 2 else { return false }
        dailyButtons()[0].performClick(nil)
        guard !codexExpanded, descendants(stack).compactMap({ $0 as? DailyUsageChart }).isEmpty else { return false }
        update(model: model)
        guard !codexExpanded, toolPeriod == 1, externalExpanded, expandedCodexBuckets == [0, 2],
              dailyButtons().count == 2, verifyCardLayoutForPreview() else { return false }
        guard window.makeFirstResponder(dailyButtons()[1]) else { return false }
        window.sendEvent(space)
        return codexExpanded && descendants(stack).compactMap({ $0 as? DailyUsageChart }).count == 1
    }

    func prepareQuotaReopenForPreview() {
        quotaHistoryUI.browser.earlier()
        if let last = quotaHistoryUI.browser.visible.last { quotaHistoryUI.browser.select(last.id) }
        quotaHistoryReopenExpected = (quotaHistoryUI.browser.selectedCycleID, quotaHistoryUI.browser.olderPage)
    }
    func verifyQuotaReopenForPreview() -> Bool {
        guard let expected = quotaHistoryReopenExpected else { return true }
        quotaHistoryReopenExpected = nil
        return quotaHistoryUI.browser.selectedCycleID == expected.0 && quotaHistoryUI.browser.olderPage == expected.1
    }
    func prepareReopenStateForPreview() { if codexExpanded { toggleCodex() } }
    func verifyReopenStateForPreview() -> Bool {
        let intact = !codexExpanded && externalExpanded && toolPeriod == 1 && responseExpanded && !cacheExpanded
            && expandedCodexBuckets == [0, 2] && verifyCardLayoutForPreview()
        if !codexExpanded { toggleCodex() }
        return intact
    }

    var dailyReadingForPreview: String? { activeDailyChart?.selectedTextForPreview }

    @discardableResult func selectUsageScopeForPreview(account: Bool) -> Bool {
        guard isPreviewMode else { return false }
        if showingAccountTrend != account { usageScopeButton?.performClick(nil) }
        return showingAccountTrend == account
    }

    private func chartReadoutWithinBoundsForPreview(_ chart: DailyUsageChart) -> Bool {
        var ancestor: NSView? = chart
        while ancestor != nil && !(ancestor is PanelCardView) { ancestor = ancestor?.superview }
        guard let card = ancestor as? PanelCardView else { return false }
        card.layoutSubtreeIfNeeded()
        let views = descendants(card)
        if usesEmber {
            guard let reading = views.first(where: { $0.identifier?.rawValue == "ember.amount" }) as? NSTextField,
                  let scope = usageScopeButton else { return false }
            let amount = reading.convert(reading.bounds, to: card)
            let plot = chart.convert(chart.bounds, to: card)
            let control = scope.convert(scope.bounds, to: card)
            return card.bounds.contains(amount) && card.bounds.contains(plot) && card.bounds.contains(control)
                && !amount.intersects(plot) && !amount.intersects(control)
                && amount.width >= reading.intrinsicContentSize.width - 1
        }
        guard let reading = views.first(where: { $0.identifier?.rawValue == "daily-reading" }),
              let comparison = views.first(where: { $0.identifier?.rawValue == "daily-comparison" }) else { return false }
        let readingRect = reading.convert(reading.bounds, to: card)
        let chartRect = chart.convert(chart.bounds, to: card)
        let comparisonRect = comparison.convert(comparison.bounds, to: card)
        let available = card.bounds.insetBy(dx: -0.5, dy: -0.5)
        return readingRect.width > 0 && readingRect.height > 0 && comparisonRect.width > 0 && comparisonRect.height > 0
            && available.contains(readingRect) && available.contains(chartRect) && available.contains(comparisonRect)
            && !readingRect.intersects(chartRect) && !comparisonRect.intersects(chartRect)
    }

    func verifyChartInteractionsForPreview() -> Bool {
        guard let data = model, let local = data.localTrend, !showingAccountTrend,
              let initial = activeDailyChart, data.codexTokens.buckets.count == 3,
              zip([1, 7, 30], data.codexTokens.buckets).allSatisfy({ Fmt.tokensAbbr(local.total(last: $0.0)) == $0.1.total }),
              showChartHoverForPreview(index: 29), initial.selectedTextForPreview.contains(data.codexTokens.buckets[0].total + " Token（今日）"),
              showChartHoverForPreview(index: 28),
              initial.selectedTextForPreview.contains(Fmt.tokensAbbr(local.days[LocalUsageTrend.dateKeys(ending: local.sampledAt, count: 2)[1]])),
              let window = initial.window, window.makeFirstResponder(initial),
              let pin = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                  windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)
        else { print("local table and chart failed"); return false }
        initial.keyDown(with: pin)
        guard showChartHoverForPreview(index: 27),
              (initial.accessibilityValue() as? String)?.contains("→") == true,
              selectUsageScopeForPreview(account: true), activeDailyChart?.cancelComparison() == false
        else { print("device trend selection leaked across scopes"); return false }
        defer { selectUsageScopeForPreview(account: false) }
        guard let chart = activeDailyChart, chart.window === window else { return false }
        chart.scrollToVisible(chart.bounds)
        chart.updateTrackingAreas()
        func move(_ index: Int) -> Bool {
            let point = chart.convert(NSPoint(x: chart.bounds.width * (CGFloat(index) + 0.5) / 30, y: 45), to: nil)
            guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0) else { return false }
            chart.mouseMoved(with: event)
            return chart.selectedIndexForPreview == index && chartReadoutWithinBoundsForPreview(chart)
        }
        guard move(0), chart.selectedTextForPreview.contains("暂无数据"),
              move(1), chart.selectedTextForPreview.contains("0 Token"),
              move(2), chart.selectedTextForPreview.contains("无活动记录"),
              move(29) else { return false }
        let multiAccount = CommandLine.arguments.contains {
            $0.hasPrefix("--visual-preview-account-switcher") || $0.hasPrefix("--visual-preview-quota-accounts")
        }
        // 无障碍与固定读数必须同步显示当日状态。
        guard let todayLabel = chart.accessibilityValue() as? String,
              todayLabel.contains(multiAccount ? "今日暂无账号数据" : "本机估算") else { return false }
        func hasCombinedNotice() -> Bool {
            descendants(stack).contains { $0.identifier?.rawValue == "daily-comparison-unavailable" && !$0.isHidden }
        }
        guard hasCombinedNotice() == multiAccount else { return false }
        func comparisonText() -> String? {
            descendants(stack).compactMap { $0 as? NSTextField }.first {
                $0.identifier?.rawValue == "daily-comparison-message" && !$0.isHidden
            }?.stringValue
        }
        func click(_ index: Int) -> Bool {
            let point = chart.convert(NSPoint(x: chart.bounds.width * (CGFloat(index) + 0.5) / 30, y: 23), to: nil)
            guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 5, clickCount: 1, pressure: 1) else { return false }
            chart.mouseDown(with: event)
            return true
        }
        func keyEvent(_ code: UInt16, _ characters: String) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        }
        // 显式零值可作基准，跨日即时比较；缺失和今日不可参与。
        guard click(1), comparisonText()?.contains("已固定") == true, !hasCombinedNotice(),
              move(3), comparisonText()?.contains("+10M Token") == true,
              move(0), comparisonText()?.contains("不可比较") == true,
              move(29), comparisonText()?.contains("不可比较") == true,
              click(1), comparisonText() == nil, hasCombinedNotice() == multiAccount,
              let space = keyEvent(49, " "), move(1) else { return false }
        chart.keyDown(with: space)
        guard comparisonText()?.contains("已固定") == true, move(3),
              comparisonText()?.contains("+10M Token") == true else { return false }
        chart.keyDown(with: space) // 空格更换基准
        guard comparisonText()?.contains("已固定") == true,
              let escape = keyEvent(53, "\u{1b}") else { return false }
        chart.keyDown(with: escape)
        guard comparisonText() == nil, !chart.cancelComparison(), move(1) else { return false }
        chart.keyDown(with: space) // 保留基准，验证卡片替换后两日比较仍有效
        guard move(29), comparisonText()?.contains("不可比较") == true else { return false }
        guard window.makeFirstResponder(chart), let key = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\u{F702}", charactersIgnoringModifiers: "\u{F702}", isARepeat: false, keyCode: 123) else { return false }
        window.sendEvent(key)
        guard chart.selectedIndexForPreview == 28, var fixture = model else { return false }
        let originalHistory = descendants(stack).compactMap { $0 as? QuotaCycleHistoryView }.first
        let started = ProcessInfo.processInfo.systemUptime
        for _ in 0..<25 { update(model: fixture) }
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        print("CodexUsage 25 stable panel refreshes: \(String(format: "%.2f", elapsed)) ms")
        guard descendants(stack).contains(where: { $0 === chart }),
              chart.selectedIndexForPreview == 28, window.firstResponder === chart,
              originalHistory == nil || descendants(stack).contains(where: { $0 === originalHistory }) else { return false }
        if !fixture.quotas.isEmpty {
            fixture.quotas[0].remaining = fixture.quotas[0].remaining == 42 ? 43 : 42
            update(model: fixture)
            guard descendants(stack).contains(where: { $0 === chart }),
                  chart.selectedIndexForPreview == 28, window.firstResponder === chart else { return false }
        }
        // 账号视图的稳定替换分支：只变 accountEstimate（本机估算）触发 replace，
        // 验证 chart 实例复用、卡片对象确实换新、选中日与焦点随替换保留
        let oldDailyCard = renderedCards[.tokens]
        fixture.accountEstimate = AccountTodayEstimate(day: LocalScanDay.key(Date()), tokens: (fixture.accountEstimate?.tokens ?? 0) + 7)
        update(model: fixture)
        let charts = descendants(stack).compactMap { $0 as? DailyUsageChart }
        guard charts.count == 1, charts[0] === chart, renderedCards[.tokens] !== oldDailyCard,
              let dailyCard = renderedCards[.tokens], descendants(dailyCard).contains(where: { $0 === chart }),
              chart.selectedIndexForPreview == 28, window.firstResponder === chart,
              comparisonText()?.contains("+10M Token") == true,
              chartReadoutWithinBoundsForPreview(chart) else { return false }
        guard chart.cancelComparison(), comparisonText() == nil else { return false }
        return true
    }

    /// 固定假数据截图：显示指定日列的读数并检查布局。
    func showChartHoverForPreview(index: Int) -> Bool {
        guard (0..<30).contains(index), let chart = descendants(stack).compactMap({ $0 as? DailyUsageChart }).first,
              let window = chart.window else { return false }
        chart.scrollToVisible(chart.bounds)
        let point = chart.convert(NSPoint(x: chart.bounds.width * (CGFloat(index) + 0.5) / 30, y: 23), to: nil)
        guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0) else { return false }
        chart.mouseMoved(with: event)
        return chart.selectedIndexForPreview == index && chartReadoutWithinBoundsForPreview(chart)
    }

    /// 截取完整系统窗口，包含 Popover 箭头与阴影。
    func savePreviewImage(to path: String) -> Bool {
        guard let window = contentController.view.window else { return false }
        if !CommandLine.arguments.contains("--visual-preview-content"),
           saveWindowImage(windowNumber: window.windowNumber, to: path) { return true }
        // 仅截取本应用假数据内容。屏幕锁定或无录屏权限时，无须请求额外权限。
        guard isPreviewMode else { return false }
        let view = contentController.view
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        CATransaction.flush()
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: image)
        guard let data = image.representation(using: .png, properties: [:]) else { return false }
        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            print("CodexUsage visual preview: captured native content view")
            return true
        } catch { return false }
    }

    private func saveWindowImage(windowNumber: Int, to path: String) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-l", String(windowNumber), path]
        do { try task.run(); task.waitUntilExit(); return task.terminationStatus == 0 && FileManager.default.fileExists(atPath: path) }
        catch { return false }
    }

    /// 在真实 Popover 上逐步检查尺寸、锚点和窗口/视图身份。
    func verifyPopoverGeometryForPreview(outputDirectory: String) {
        func fail(_ message: String) { fputs("CodexUsage popover geometry: FAIL \(message)\n", stderr); exit(1) }
        guard popover.isShown, let window = contentController.view.window,
              let button = anchorButton, let buttonWindow = button.window else { return fail("opening") }
        let controller = popover.contentViewController
        let document = scrollView.documentView
        let top = window.frame.maxY
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        var height = window.frame.height
        func rows() -> [TokenBucketRow] {
            return descendants(stack).compactMap { $0 as? TokenBucketRow }.filter { $0.action == #selector(toggleCodexBucket(_:)) }.sorted { $0.tag < $1.tag }
        }
        func snapshot(_ name: String) {
            guard savePreviewImage(to: "\(outputDirectory)/\(name).png") else { return fail("screenshot \(name)") }
        }
        func check(_ name: String, direction: CGFloat) {
            guard popover.isShown, contentController.view.window === window,
                  popover.contentViewController === controller, scrollView.documentView === document else { return fail("identity \(name)") }
            let frame = window.frame
            guard abs(frame.maxY - top) < 1, frame.minX <= buttonRect.midX, frame.maxX >= buttonRect.midX else { return fail("anchor \(name)") }
            guard (frame.height - height) * direction > 0.5 else { return fail("height \(name): \(height) -> \(frame.height)") }
            if let screen = buttonWindow.screen { guard frame.minX >= screen.frame.minX - 1 && frame.maxX <= screen.frame.maxX + 1 else { return fail("screen edge") } }
            print("CODEX_POPOVER_GEOMETRY \(name) height=\(frame.height) top=\(frame.maxY) window=\(window.windowNumber)")
            height = frame.height
        }
        print("CODEX_POPOVER_GEOMETRY initial height=\(height) top=\(top) window=\(window.windowNumber)")
        snapshot("before")
        guard let row = rows().first else { return fail("row missing") }
        row.performClick(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            check("expanded", direction: 1); snapshot("expanded")
            guard let row = rows().first else { return fail("expanded row missing") }
            row.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                check("collapsed", direction: -1); snapshot("collapsed")
                print("CodexUsage popover geometry: PASS")
                exit(0)
            }
        }
    }

    func verifyNonzeroScrollForPreview() -> Bool {
        guard let model = model else { return false }
        let didScroll = scrollToEndForPreview()
        print("CODEX_POPOVER_SCROLL setup=\(didScroll) offset=\(scrollView.contentView.bounds.origin.y) document=\(stack.frame.height) viewport=\(scrollView.contentView.bounds.height)")
        guard didScroll else { return false }
        let before = scrollView.contentView.bounds.origin.y
        guard abs(before) > 1 else { return false }
        update(model: model)
        scrollView.layoutSubtreeIfNeeded()
        let after = scrollView.contentView.bounds.origin.y
        guard abs(after - before) < 1 && isOpen else { return false }
        let clip = scrollView.contentView
        func row(_ view: NSView) -> TokenBucketRow? {
            if let button = view as? TokenBucketRow, button.action == #selector(toggleCodexBucket(_:)), button.tag == 0 { return button }
            for child in view.subviews { if let found = row(child) { return found } }
            return nil
        }
        guard let bucket = row(stack) else { return false }
        bucket.performClick(nil)
        let expanded = clip.bounds.origin.y
        guard abs(expanded - after) < 1, isOpen, let bucket = row(stack) else { return false }
        bucket.performClick(nil)
        let collapsed = clip.bounds.origin.y
        print("CODEX_POPOVER_SCROLL before=\(before) refresh=\(after) expanded=\(expanded) collapsed=\(collapsed)")
        return abs(collapsed - before) < 1 && isOpen
    }

    func toggle(anchoredTo button: NSStatusBarButton) {
        if isOpen { close() } else { show(anchoredTo: button) }
    }

    private func visibleFrame(for buttonWindow: NSWindow) -> NSRect {
        (buttonWindow.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    }

    private func desiredPanelWidth(for visible: NSRect) -> CGFloat {
        min(previewWidth ?? Self.maximumWidth, visible.width - 24)
    }

    /// 打开面板：AppDelegate 的 openPanel(byHover:)（点击与 hover 共用路径）与预览回归直接调用。
    func show(anchoredTo button: NSStatusBarButton) {
        applyBackgroundStyle()
        guard let buttonWindow = button.window else { return }
        anchorButton = button
        panelWidth = desiredPanelWidth(for: visibleFrame(for: buttonWindow))
        rebuildContent()
        layoutPanel(anchoredTo: button, buttonWindow: buttonWindow)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        contentController.view.window?.makeFirstResponder(nil)
        if popover.isShown {
            installMonitors()
            hoverController?.installPanelTrackingIfNeeded()
        }
        if presentedByHover {
            // 尊重显隐及排序，悬停预览不覆盖上次主动浏览的位置。
            let offset = renderedCards[.quota].map { PanelReadingPosition.top(of: $0, in: stack) - 8 } ?? 0
            scroll(to: displayedFailures.count > 1 ? 0 : -max(0, offset))
        } else {
            restore(savedPosition)
        }
    }

    private func layoutPanel(anchoredTo button: NSStatusBarButton, buttonWindow: NSWindow) {
        let visible = visibleFrame(for: buttonWindow)
        let desiredWidth = desiredPanelWidth(for: visible)
        if desiredWidth != panelWidth {
            panelWidth = desiredWidth
            rebuildContent()
        }
        contentController.view.frame.size.width = desiredWidth
        contentController.view.layoutSubtreeIfNeeded()
        let chromeHeight = headerContainer.fittingSize.height + footerContainer.fittingSize.height
        let fittingHeight = max(chromeHeight + stack.fittingSize.height, 240)
        let maximumHeight = max(240, visible.height * 0.85)
        let desiredSize = NSSize(width: panelWidth, height: min(fittingHeight, maximumHeight, previewMaxHeight))
        contentController.preferredContentSize = desiredSize
        popover.contentSize = desiredSize
        contentController.view.layoutSubtreeIfNeeded()
    }

    private func installMonitors() {
        removeMonitors()
        if !PanelPreview.simulatesPanelEvents {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                let location = NSEvent.mouseLocation
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let button = self.anchorButton, let window = button.window,
                       PanelHoverGeometry.containsInclusive(window.convertToScreen(button.convert(button.bounds, to: nil)), location) { return }
                    self.close()
                }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self = self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    if NSApp.modalWindow != nil { return event }
                    if self.metricNotePopover.isShown {
                        self.metricNotePopover.performClose(nil)
                        self.metricNoteTarget = nil
                        return nil
                    }
                    if self.showingCardSettings {
                        if self.cardSettingsEditor?.cancelDragIfNeeded() == true { return nil }
                        self.finishCardSettings()
                        return nil
                    }
                    if self.updateConfirmation != nil {
                        self.cancelUpdateConfirmation()
                        return nil
                    }
                    if self.activeDailyChart?.cancelComparison() == true { return nil }
                    if (self.renderedCards[.quota] as? EmberQuotaSection)?.cancelSelection() == true { return nil }
                    self.close()
                    return nil
                }
                return event
            }
            if let eventWindow = event.window,
               eventWindow === self.contentController.view.window
                || eventWindow === self.anchorButton?.window
                || (self.metricNotePopover.isShown && eventWindow === self.metricNotePopover.contentViewController?.view.window) {
                // 面板内点击即固定为常开（hover 呈现语义）；图标点击由 AppDelegate.togglePanel 分派。
                // 刻意不移植 GlmUsage 的 window ?? NSApp.window(withWindowNumber:) 回退：nil-window
                // 事件按窗外关闭处理是 runVisualPanelEventTest 合成外点（windowNumber: 0）所需语义，
                // 真实鼠标事件不出现 nil window——勿为「对齐姊妹仓库」而改。
                if eventWindow !== self.anchorButton?.window && self.presentedByHover {
                    self.pinPreview()
                }
                return event
            }
            self.close()
            return event
        }
    }

    private func removeMonitors() {
        if let monitor = localMonitor { NSEvent.removeMonitor(monitor); localMonitor = nil }
        if let monitor = globalMonitor { NSEvent.removeMonitor(monitor); globalMonitor = nil }
    }

    func close() {
        popover.performClose(nil)
    }

    // MARK: 「模型响应」口径说明浮窗（卡头圆圈感叹号图标）
    @objc private func toggleMetricNote(_ sender: NSButton) {
        if metricNotePopover.isShown {
            metricNotePopover.performClose(sender)
            metricNoteTarget = nil
        } else {
            showMetricNote(from: sender)
        }
    }

    private func showMetricNote(from anchor: NSView) {
        guard anchor.window != nil else { return }
        let pad: CGFloat = 12
        let width: CGFloat = 264
        let text = NSTextField(wrappingLabelWithString: UsagePanelModel.responseMetricNote)
        text.font = .systemFont(ofSize: 11)
        text.textColor = .labelColor
        text.preferredMaxLayoutWidth = width - 2 * pad
        text.translatesAutoresizingMaskIntoConstraints = false
        let height = ceil(text.intrinsicContentSize.height) + 2 * pad
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        container.addSubview(text)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: container.topAnchor, constant: pad),
            text.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -pad),
            text.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            text.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -pad)
        ])
        let controller = NSViewController()
        controller.view = container
        controller.preferredContentSize = NSSize(width: width, height: height)
        metricNoteTarget = anchor
        metricNotePopover.contentViewController = controller
        metricNotePopover.behavior = .applicationDefined
        metricNotePopover.animates = false
        metricNotePopover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    func popoverDidClose(_ notification: Notification) {
        if !presentedByHover {
            savedPosition = returnPosition ?? readingPosition()
        }
        revealNextAccount = false
        pinnedQuota = nil
        focusedTibo = nil
        returnPosition = nil
        showingAccountTrend = false
        activeDailyChart?.clearSelectionForAccountChange()
        resetSummaryExpansion()
        invalidateRefreshFeedback()
        showingFailures = false
        if metricNotePopover.isShown { metricNotePopover.performClose(nil) }
        metricNoteTarget = nil
        updateConfirmation = nil
        showingCardSettings = false
        cardSettingsEditor = nil
        cardSettingsWidthConstraint?.isActive = false
        cardSettingsWidthConstraint = nil
        removeMonitors()
        // hover 呈现标记与未决 hover 转换随关闭复位（preview 确认测试有手动通知调用，必须幂等）
        presentedByHover = false
        pinnedFromHover = false
        hoverController?.panelDidClose()
        anchorButton = nil
    }

}

private final class TokenDetailRow: NSView {
    let isModelDetail: Bool
    private(set) var columnLabels: [NSTextField] = []

    init(values: [String], header: Bool, accent: PanelAccent, modelDetail: Bool = false) {
        isModelDetail = modelDetail
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
        let ember = PanelUI.ember
        let secondary = header || modelDetail
        let size: CGFloat = secondary ? (ember ? 11 : 10) : (ember ? 12 : 11)
        for (index, value) in values.enumerated() {
            let total = !secondary && index == 1
            let label = PanelUI.label(value, size: ember && total ? 12.5 : size,
                weight: total ? .semibold : .regular,
                color: secondary || index > 1 ? .secondaryLabelColor : .labelColor,
                wrapping: false, monospacedDigits: !header && index > 0)
            label.alignment = index == 0 ? .left : .right
            if index == 0 {
                label.setContentHuggingPriority(.init(1), for: .horizontal)
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            } else {
                label.widthAnchor.constraint(equalToConstant: ember ? 60 : 54).isActive = true
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            if modelDetail && index == 0 {
                label.maximumNumberOfLines = 1
                label.lineBreakMode = .byTruncatingMiddle
                if ember { label.allowsExpansionToolTips = true } else { label.toolTip = value }
            }
            row.addArrangedSubview(label)
            columnLabels.append(label)
        }
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class TokenBucketRow: NSButton {
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    private let cells: TokenDetailRow
    private var hovered = false { didSet { needsDisplay = true } }
    private var hoverTrackingArea: NSTrackingArea?
    override var wantsUpdateLayer: Bool { true }

    init(bucket: UsagePanelModel.TokenBucket, accent: PanelAccent, expanded: Bool,
         columnTitles: [String], tag: Int, target: AnyObject, action: Selector) {
        cells = TokenDetailRow(values: [(expanded ? "⌄ " : "› ") + bucket.summaryLabel, bucket.total, bucket.input, bucket.output],
            header: false, accent: accent)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        title = ""
        isBordered = false
        isEnabled = true
        wantsLayer = true
        layer?.cornerRadius = 5
        self.tag = tag
        self.target = target
        self.action = action
        addSubview(cells)
        NSLayoutConstraint.activate([
            cells.topAnchor.constraint(equalTo: topAnchor),
            cells.leadingAnchor.constraint(equalTo: leadingAnchor),
            cells.trailingAnchor.constraint(equalTo: trailingAnchor),
            cells.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        // 无障碍摘要按列标题生成：既有默认列名下与原文案逐字一致
        let col1 = columnTitles.count >= 4 ? columnTitles[1] : "总量"
        let col2 = columnTitles.count >= 4 ? columnTitles[2] : "输入"
        let col3 = columnTitles.count >= 4 ? columnTitles[3] : "输出"
        let summary = "\(bucket.detailLabel)，\(col1) \(bucket.total)，\(col2) \(bucket.input)，\(col3) \(bucket.output)"
        if !PanelUI.ember {
            toolTip = bucket.models.isEmpty ? "暂无模型明细" : (expanded ? "收起模型明细" : "展开模型明细")
        }
        setAccessibilityLabel(summary + (bucket.models.isEmpty ? "，无模型明细" : "，\(expanded ? "收起" : "展开")模型明细"))
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(hovered && isEnabled ? 0.08 : 0).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }

    func verifyHoverForPreview() -> Bool {
        updateTrackingAreas()
        hovered = true; updateLayer()
        let highlighted = layer?.backgroundColor?.alpha ?? 0
        hovered = false; updateLayer()
        let cleared = layer?.backgroundColor?.alpha ?? 0
        return highlighted > 0 && cleared == 0 && !trackingAreas.isEmpty
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class TokenSectionView: NSView {
    init(model: UsagePanelModel.TokenSection, expanded: Bool, expandedBuckets: Set<Int>,
         target: AnyObject, action: Selector, bucketAction: Selector, accessory: NSView? = nil, noteAction: Selector? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 4)
        // 口径说明图标：note + noteAction 同时给定时挂在卡头 chevron 左侧，
        // 点击由控制器弹浮窗（跨 10s 重建重锚定），悬停另有原生 tooltip 兜底。
        var noteAccessory: NSView?
        if expanded, model.note != nil, let noteAction = noteAction {
            let noteButton = NSButton(image: NSImage(systemSymbolName: "info.circle",
                accessibilityDescription: "口径说明") ?? NSImage(), target: target, action: noteAction)
            noteButton.isBordered = false
            noteButton.contentTintColor = .secondaryLabelColor
            noteButton.setAccessibilityLabel("口径说明")
            noteButton.toolTip = "点击查看口径说明"
            noteAccessory = noteButton
        }
        let header = PanelSectionHeading.make(title: model.title, symbol: model.accent.symbol,
            expanded: expanded, target: target, action: action,
            accessory: accessory, inlineAccessory: noteAccessory, toolTip: "本机所有账号和工具的用量，按本地日历统计", summary: PanelUI.ember && expanded ? "Token" : model.buckets.first.flatMap {
                $0.hasData ? "今天 " + $0.total : nil
            })
        PanelUI.addFullWidth(header, to: root)
        if expanded && model.buckets.contains(where: { $0.hasData }) {
            let columns = model.columnTitles ?? ["周期", "总量", "输入", "输出"]
            let tableHeader = TokenDetailRow(values: columns, header: true, accent: model.accent)
            PanelUI.addFullWidth(tableHeader, to: root)
            for (index, bucket) in model.buckets.enumerated() {
                let row = TokenBucketRow(bucket: bucket, accent: model.accent,
                    expanded: expandedBuckets.contains(index), columnTitles: columns,
                    tag: index, target: target, action: bucketAction)
                PanelUI.addFullWidth(row, to: root)
                if expandedBuckets.contains(index) {
                    if bucket.models.isEmpty {
                        PanelUI.addFullWidth(PanelUI.label(bucket.hasData ? "本周期暂无用量" : "本周期数据尚未读取", size: 10, color: .secondaryLabelColor), to: root)
                    }
                    for (modelIndex, tokenModel) in bucket.models.enumerated() {
                        let detail = TokenDetailRow(values: [tokenModel.name, tokenModel.total,
                            tokenModel.input, tokenModel.output], header: false,
                            accent: model.accent, modelDetail: true)
                        PanelUI.addFullWidth(detail, to: root)
                        if modelIndex == bucket.models.count - 1 { root.setCustomSpacing(8, after: detail) }
                    }
                }
            }
        }
        for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: root) }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 周期筛选卡（「模型响应」「缓存命中」）：卡头内嵌今天/近 7 天/近 30 天筛选 chips（GlmUsage 同款筛选逻辑，
/// 控件复用工具明细的 ToolPeriodButton 和一致的选中态，卡体只渲染选中周期，
/// 不做周期堆叠折叠；「整体」汇总行置顶（缓存卡口径要求），模型行沿用既有 modelDetail 样式。
private final class PeriodSectionView: NSView {
    init(model: UsagePanelModel.TokenSection, selectedIndex: Int, expanded: Bool,
         target: AnyObject, action: Selector, chipAction: Selector, noteAction: Selector? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 4)
        var chips: NSStackView?
        if expanded && model.buckets.count > 1 {
            chips = PanelPeriodSelector()
            for (index, bucket) in model.buckets.enumerated() {
                chips?.addArrangedSubview(ToolPeriodButton(title: bucket.summaryLabel, index: index,
                    selected: index == selectedIndex, target: target, action: chipAction,
                    context: model.title))
            }
        }
        var noteAccessory: NSView?
        if expanded, model.note != nil, let noteAction = noteAction {
            let noteButton = NSButton(image: NSImage(systemSymbolName: "info.circle",
                accessibilityDescription: "口径说明") ?? NSImage(), target: target, action: noteAction)
            noteButton.isBordered = false
            noteButton.contentTintColor = .secondaryLabelColor
            noteButton.setAccessibilityLabel("口径说明")
            noteButton.toolTip = "点击查看口径说明"
            noteAccessory = noteButton
        }
        let selected = model.buckets.indices.contains(selectedIndex) ? model.buckets[selectedIndex] : nil
        let summary = selected.flatMap { bucket -> String? in
            guard bucket.hasData else { return nil }
            let unit = model.accent == .response && bucket.total != "—" ? " tok/s" : ""
            return bucket.summaryLabel + " · " + bucket.total + unit
        }
        let header = PanelSectionHeading.make(title: model.title, symbol: model.accent.symbol,
            expanded: expanded, target: target, action: action,
            accessory: chips, inlineAccessory: noteAccessory, toolTip: "数据来源：本机", summary: summary,
            preview: selected?.cacheHitRate.map(EmberSummary.cache))
        PanelUI.addFullWidth(header, to: root)
        if expanded {
            if let bucket = selected {
                let columns = model.columnTitles ?? ["周期", "总量", "输入", "输出"]
                if bucket.models.isEmpty {
                    PanelUI.addFullWidth(PanelUI.label(bucket.hasData ? "本周期暂无用量" : "本周期数据尚未读取",
                        size: 10, color: .secondaryLabelColor), to: root)
                } else {
                    PanelUI.addFullWidth(TokenDetailRow(values: columns, header: true, accent: model.accent), to: root)
                    // 「整体」汇总行置顶：缓存卡的口径要求，模型响应卡同构展示全模型加权值。
                    PanelUI.addFullWidth(TokenDetailRow(values: ["整体", bucket.total, bucket.input, bucket.output],
                        header: false, accent: model.accent), to: root)
                    for tokenModel in bucket.models {
                        PanelUI.addFullWidth(TokenDetailRow(values: [tokenModel.name, tokenModel.total,
                            tokenModel.input, tokenModel.output], header: false,
                            accent: model.accent, modelDetail: true), to: root)
                    }
                }
            }
        }
        for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: root) }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 面板内容容器（popover 根视图）：底栏退出按钮移除后 ⌘Q 失去常驻 responder，
/// 在此兜底拦截面板窗口内的 ⌘Q；其余按键（含刷新按钮的 ⌘R）交还 super 走默认 responder 链。
final class PanelRootView: NSView {
    var quitHandler: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "q" {
            quitHandler?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 更新可用圆点：6pt accent 色圆点，越出版本胶囊边界 2pt 纯展示（hitTest 返回 nil 不参与命中）。
private final class AccentDotView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 3
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = PanelAccent.codex.color.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class PanelFooterView: NSView {
    static func versionButton(model: UsagePanelModel, target: UsagePanelController, ember: Bool) -> PanelActionButton {
        // 版本胶囊：PanelActionButton 直构（不走 buttonFactory），pillNeutral 常驻 6% 灰底 + 指向光标
        let versionAttr = NSAttributedString(string: model.version, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: ember ? EmberPalette.muted : NSColor.labelColor
        ])
        let version = PanelActionButton(frame: .zero)
        version.style = ember ? .darkHeader : .pillNeutral
        version.pointingHandCursor = true
        version.target = target
        version.action = #selector(UsagePanelController.requestUpdateCheck)
        version.translatesAutoresizingMaskIntoConstraints = false
        version.wantsLayer = true
        version.layer?.cornerRadius = 12
        version.alignment = .center
        version.setButtonType(.momentaryChange)
        version.isBordered = false
        version.focusRingType = .none
        (version.cell as? NSButtonCell)?.highlightsBy = []
        version.cell?.wraps = false
        version.attributedTitle = versionAttr
        if !ember { version.toolTip = "\(model.version) · 点击检查更新" }
        version.setAccessibilityLabel("\(model.version)，点击检查更新")
        version.identifier = NSUserInterfaceItemIdentifier(ember ? "CodexRole.header.version" : "CodexRole.footer.version")
        NSLayoutConstraint.activate([
            version.widthAnchor.constraint(equalToConstant: ceil(versionAttr.size().width) + (ember ? 10 : 20)),
            version.heightAnchor.constraint(equalToConstant: 24)
        ])

        // 更新圆点挂在胶囊右上角：纵向越出上缘 2pt、横向内缩 2pt（与参照实现一致；胶囊不裁剪 subviews）
        let dot = AccentDotView()
        dot.isHidden = model.updateItem == nil
        version.addSubview(dot)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            dot.topAnchor.constraint(equalTo: version.topAnchor, constant: -2),
            dot.trailingAnchor.constraint(equalTo: version.trailingAnchor, constant: -2)
        ])
        return version
    }

    init(model: UsagePanelModel, updateMessage: String?, target: UsagePanelController,
         started: TimeInterval?, receipt: PanelRefreshResult?,
         buttonFactory: (NSMenuItem, PanelActionButton.Style, String?) -> PanelActionButton) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 8)
        // 单行 meta：版本胶囊（左）+ 更新圆点 + 弹性空隙 + 更新时间 + 刷新 pill（右）
        let meta = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)

        if target.canToggleEmberDetails {
            let more = PanelActionButton(frame: .zero)
            let summary = target.showingEmberSummary
            let title = summary ? "查看明细" : "收起明细"
            more.isBordered = false
            more.wantsLayer = true
            more.layer?.cornerRadius = 6
            more.pointingHandCursor = true
            more.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold), .foregroundColor: EmberPalette.ink
            ])
            more.image = NSImage(systemSymbolName: summary ? "chevron.down" : "chevron.up", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
            more.imagePosition = .imageTrailing
            more.alignment = .left
            more.contentTintColor = EmberPalette.ink
            more.identifier = .init("CodexRole.footer.details")
            more.setAccessibilityLabel(title)
            more.setAccessibilityExpanded(!summary)
            more.target = target
            more.action = #selector(UsagePanelController.toggleEmberDetails)
            more.widthAnchor.constraint(equalToConstant: 76).isActive = true
            more.heightAnchor.constraint(equalToConstant: 28).isActive = true
            meta.addArrangedSubview(more)
        } else if !target.usesEmber {
            meta.addArrangedSubview(Self.versionButton(model: model, target: target, ember: false))
        }

        meta.addArrangedSubview(PanelUI.spacer())

        // 更新时间：7 天或套餐唯一窗口失败/过期时红字提示（tooltip 携带完整合成文案，时间口径仍为最后成功时刻）
        let updatedAt: NSView
        if let receipt, !model.refreshInFlight, !receipt.failures.isEmpty {
            let action = #selector(UsagePanelController.revealRefreshFailure)
            let item = NSMenuItem(title: receipt.text, action: action, keyEquivalent: "")
            let button = buttonFactory(item, .plain, nil)
            button.action = action
            button.pointingHandCursor = true
            button.cell?.wraps = false
            button.attributedTitle = NSAttributedString(string: receipt.text, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: button.material.accent
            ])
            button.toolTip = receipt.failures.flatMap(\.details).joined(separator: "\n")
            button.setAccessibilityLabel(receipt.text.replacingOccurrences(of: " ›", with: "，查看原因"))
            updatedAt = button
        } else if let receipt, !model.refreshInFlight, model.refreshFailures.isEmpty, model.quotaErrorLine == nil {
            updatedAt = PanelUI.label(receipt.text, size: 11, weight: .medium, wrapping: false, monospacedDigits: true)
        } else if let errorLine = model.quotaErrorLine {
            updatedAt = PanelUI.label("刷新失败", size: 11, color: .systemRed, wrapping: false)
            updatedAt.toolTip = errorLine
        } else if !model.quotaLastOKText.isEmpty {
            updatedAt = PanelUI.label("额度 \(model.quotaLastOKText) 更新", size: 11, color: .secondaryLabelColor, wrapping: false, monospacedDigits: true)
        } else {
            updatedAt = PanelUI.label("—", size: 11, color: .secondaryLabelColor, wrapping: false)
        }
        updatedAt.identifier = NSUserInterfaceItemIdentifier("CodexRole.footer.updatedAt")
        meta.addArrangedSubview(updatedAt)

        // 刷新 pill：工厂产出 .subtleAccent 底后再加工；⌘R 已由 makeActionButton 透传
        let compact = target.usesEmber
        let refresh = buttonFactory(model.refreshItem, compact ? .plain : .subtleAccent, nil)
        refresh.identifier = PanelActionButton.refreshID
        refresh.alignment = .center
        refresh.cell?.wraps = false
        let refreshText = "刷新"
        refresh.isEnabled = !model.refreshInFlight
        refresh.setAccessibilityLabel(refreshText)
        if compact {
            refresh.title = ""
            refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: refreshText)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            refresh.imagePosition = .imageOnly
            refresh.contentTintColor = PanelUI.foreground(.secondaryLabelColor)
            refresh.pointingHandCursor = true
        } else {
            refresh.attributedTitle = Self.refreshAttributedTitle(refreshText, button: refresh)
            refresh.appearanceChangeHandler = { [weak refresh] in
                guard let refresh else { return }
                refresh.attributedTitle = Self.refreshAttributedTitle(refreshText, button: refresh)
            }
        }
        // 预留刷新中状态的宽度，避免请求开始时挤动时间和版本。
        NSLayoutConstraint.activate([
            refresh.widthAnchor.constraint(equalToConstant: compact ? 28 : 84),
            refresh.heightAnchor.constraint(equalToConstant: 28)
        ])
        if model.refreshInFlight {
            let elapsed = started.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0.2
            refresh.setAccessibilityLabel("刷新中…")
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, 0.2 - elapsed)) { [weak refresh] in
                guard let refresh, refresh.window != nil, !refresh.isEnabled else { return }
                refresh.appearanceChangeHandler = nil
                if compact { refresh.image = nil }
                refresh.attributedTitle = NSAttributedString(string: compact ? "" : "    刷新中…", attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor
                ])
                let indicator = NSProgressIndicator()
                indicator.style = .spinning
                indicator.controlSize = .small
                indicator.translatesAutoresizingMaskIntoConstraints = false
                refresh.addSubview(indicator)
                NSLayoutConstraint.activate([
                    indicator.centerYAnchor.constraint(equalTo: refresh.centerYAnchor),
                    indicator.leadingAnchor.constraint(equalTo: refresh.leadingAnchor, constant: 8),
                    indicator.widthAnchor.constraint(equalToConstant: 12),
                    indicator.heightAnchor.constraint(equalToConstant: 12)
                ])
                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { indicator.startAnimation(nil) }
            }
        }
        meta.addArrangedSubview(refresh)

        PanelUI.addFullWidth(meta, to: root)

        if let message = updateMessage {
            // 含"失败"/"错误"/"无法"关键词用红色，其余用次要色
            let isError = message.contains("失败") || message.contains("错误") || message.contains("无法")
            let msgColor: NSColor = isError ? .systemRed : .secondaryLabelColor
            let label = PanelUI.label(message, size: 11, color: msgColor)
            root.addArrangedSubview(label)
        }

        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 合成「icon + 文字」标题（不走 NSButton imagePosition=.imageLeft 的默认排布）：
    /// arrow.clockwise（pointSize 11、medium）经 NSTextAttachment 合入，附件 bounds 按
    /// capHeight 光学垂直居中；icon 经 palette 预着色 accent，与文字间距用空格 + kern 微调
    /// 约 4pt；合成串不留尾部空格。文字 12pt medium accent 色。
    private static func refreshAttributedTitle(_ text: String, button: PanelActionButton) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let color = button.material.accent
        var accent = color
        button.effectiveAppearance.performAsCurrentDrawingAppearance {
            accent = NSColor(cgColor: color.cgColor) ?? color
        }
        let symbol = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [accent]))
        let attachment = NSTextAttachment()
        let iconSize = symbol?.size ?? .zero
        attachment.image = symbol
        attachment.bounds = CGRect(x: 0, y: (font.capHeight - iconSize.height) / 2,
                                   width: iconSize.width, height: iconSize.height)
        let title = NSMutableAttributedString(attachment: attachment)
        // 间距只用一个空格字符：版面 ~3.2pt + icon/字形侧承留 ≈ 6pt 视觉（macOS 原生
        // icon+文字工具栏间距档）；不加 kern——实测会把视觉间距推到 ~8pt
        title.append(NSAttributedString(string: " ", attributes: [.font: font]))
        title.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: accent]))
        return title
    }

}


// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let panelController = UsagePanelController()
    // 悬停显示状态面板控制器（Sources/PanelHover.swift）；面板侧接线经
    // panelController.hoverController 弱引用回接，popover 关闭时由 popoverDidClose 复位
    private var panelHoverController: PanelHoverController?
    private var timer: Timer?
    private var updateTimer: Timer?
    private var usage = UsageData()
    private var refreshSchedule = RefreshSchedule()
    private struct QuotaRequestContext {
        let key: String
        let snapshot: CodexAuth.Snapshot?
        let store: CredentialStore
    }
    private struct QuotaFetchResult {
        let result: QuotaData
        let startedAt: Date
        let ticket: AccountRequestFreshness.Ticket?
    }
    private let quotaRequests = AccountQuotaScheduler<QuotaRequestContext, QuotaFetchResult> { a, b in
        switch (a.snapshot, b.snapshot) {
        case (.none, .none): return true
        case let (.some(a), .some(b)): return CodexAuth.sameAuth(a.tokens, b.tokens)
        default: return false
        }
    }
    private var accountRequestFreshness = AccountRequestFreshness()
    private var refreshEpoch = 0
    private var summaryVersions: [String: Int] = [:]
    private var summaryEpoch = 0
    // 手动刷新在飞标记：手动请求可能排队等待在飞自动刷新（RefreshSchedule.active），
    // 无法从闸门位派生（自动轮询也持有闸门），须显式跟踪；50s 兜底覆盖最坏 401 三步链并防网络悬挂导致按钮永久卡死
    private var manualRefreshInFlight = false
    private var manualRefreshReset: DispatchWorkItem?
    private var authUsesAPIKey = false
    private var pendingTiboPreview: TiboPreview.Sequence?
    fileprivate var hasPendingTiboPreview: Bool { pendingTiboPreview != nil }
    private let visualPreview = PanelPreview.active
    // 数据过期阈值：额度 10 分钟、token 统计 30 分钟——超过该时长未成功刷新即在 UI 标 ⚠
    // （与 GlmUsage 的静默保留旧数据不同，这是刻意改进：过期数据必须可见）
    private let quotaStaleAfter = QuotaOverview.staleAfter
    private let tokensStaleAfter: TimeInterval = UsageFreshness.staleSeconds
    private let tiboStaleAfter: TimeInterval = UsageFreshness.staleSeconds
    private var fiveHourLastOK: Date?
    private var sevenDayLastOK: Date?
    private var tokensLastOK: Date?
    private var resetCardsLastOK: Date?
    private var resetCreditsLastOK: Date?
    private var otherWindowLastOK: Date?
    private var tiboLastOK: Date?
    // Only an accepted snapshot can advance the ETag. A response discarded on sleep
    // must not make a new announcement look unchanged after wake.
    private var tiboETag: String?
    private var extLastOK: Date?
    private let resetRedemptions = ResetRedemptionStore()
    private var accountIdentity: String?
    private var accountSource: AccountSource = .cli
    private var accountGeneration = 0
    // 账号切换（Sources/AccountSwitcher.swift）：托管账号凭据存 App 私有存储，绝不读写 ~/.codex/auth.json；
    // 非当前账号的摘要供菜单和用量进度展示，不写周期历史；登录流程同一时刻只跑一个
    private let managedAccounts = ManagedAccountStore()
    private var accountSummaries: [String: AccountSummary] = [:]
    private lazy var accountWindowOwners = AccountWindowOwners(defaults: visualPreview ? nil : .standard)
    private var accountLoginInFlight = false
    // 预览/回归的账号夹具：不读生产存储，也不读 ~/.codex/auth.json
    private var previewAccountRows: [AccountRowModel]?
    // 最近一次读到的 ~/.codex/auth.json（每个刷新周期开头更新）：账号菜单与后台摘要共用，免得重复读盘
    private var cliCredentials: (snapshot: CodexAuth.Snapshot?, usesAPIKey: Bool)?
    private var quotaHistoryCoordinator: QuotaCycleCoordinator?
    private var quotaHistorySnapshot = QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: false, isSaved: true)
    private var lastAttemptAt = Date()
    private let launchAgentLabel = "com.local.codex-usage"
    // 深浅主题切换重画（GlmUsage 同款）：菜单栏是彩色非模板图，不随系统明暗自动变色。
    // setImage 也会再次触发 KVO 通知，用明暗主题快照与渲染键去重防止 renderBar↔KVO 反馈循环与 5s 空转重画。
    private struct RenderedBarKey: Equatable {
        let dark: Bool
        let appDark: Bool
        let line1Label: String
        let line1Value: String
        let line2Label: String
        let line2Value: String
        let remaining5h: Int?
        let remaining7d: Int?
        let singleWindow: Bool
        let bell: Bool
        let toolTip: String
    }
    private var statusItemAppearanceObs: NSKeyValueObservation?
    private var barThemeDark: Bool?
    private var lastRenderedBarKey: RenderedBarKey?
    // 菜单栏可因深色壁纸、双屏或全屏而与 App 外观合法地不同，不能用 App 外观覆盖菜单栏。
    // 每 5s 对账，仅在渲染键变化时重建不缓存的动态颜色图片，不切换 isVisible、不钉死绘制外观。
    private var appearancePollTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var systemAsleep = false
    private var screenAsleep = false
    private var wakeRefreshWork: DispatchWorkItem?
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.local.codex-usage.netpath", qos: .utility)
    private var lastNetworkSatisfied: Bool?
    private var lastNetworkInterfaces: [NWInterface.InterfaceType] = []
    private var networkRecoveryWork: DispatchWorkItem?
    private let statusWriter = StatusSnapshotWriter(volatileKeys: ["lastAttemptAt"], heartbeatInterval: 300) { data in
        let path = NSHomeDirectory() + "/Library/Application Support/CodexUsage/status.json"
        try AtomicJSONFile.replace(data, at: path)
    }
    private var updateProgressObserver: NSObjectProtocol?
    private var updateProgressWasActive = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("[CodexUsage] launched, creating status item")
        if CommandLine.arguments.contains("--visual-preview-dark") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = true
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        // 悬停显示状态面板：驻留 0.2s 开、离组 0.30s 收、首次点击 pin。
        // preview 进程仅在 --visual-preview-hover-test 启用，其余 GUI 回归不受真实鼠标驻留干扰
        let hover = PanelHoverController(iconView: statusItem.button)
        hover.isPanelShown = { [weak self] in self?.panelController.isOpen ?? false }
        hover.presentedByHover = { [weak self] in self?.panelController.presentedByHover ?? false }
        hover.statusItemFrame = { [weak self] in self?.statusItemButtonScreenFrame() }
        hover.panelFrame = { [weak self] in self?.panelController.panelWindowFrame }
        hover.panelView = { [weak self] in self?.panelController.panelContentView }
        hover.performShow = { [weak self] in self?.openPanel(byHover: true) }
        hover.performHide = { [weak self] in self?.panelController.close() }
        panelController.hoverController = hover
        panelHoverController = hover
        if visualPreview
            ? (TiboPreview.demo || CommandLine.arguments.contains("--visual-preview-hover-test"))
            : PanelHoverPreference.load() {
            hover.setEnabled(true)
        }
        panelController.onCheckUpdate = { [weak self] in self?.manualUpdateCheck() }
        panelController.onConfirmUpdate = { [weak self] tag, notes in self?.startConfirmedUpdate(tag: tag, notes: notes) }
        panelController.onUseReset = { [weak self] in self?.beginUseReset() }
        panelController.onSelectAccount = { [weak self] in self?.selectAccount($0) }
        panelController.onAddAccount = { [weak self] in self?.beginAddAccount() }
        panelController.onRemoveAccount = { [weak self] in self?.removeManagedAccount(key: $0) }
        panelController.accountRows = { [weak self] in self?.accountRowsForMenu() ?? [] }
        panelController.accountLoginActive = { [weak self] in self?.accountLoginInFlight ?? false }
        quotaHistoryCoordinator = QuotaHistoryStartup.make(visualPreview: visualPreview) {
            let historyRoot = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support/CodexUsage/quota-history", isDirectory: true)
            return QuotaCycleCoordinator(root: historyRoot, writer: { data, url in
                try AtomicJSONFile.replace(data, at: url.path)
            }, deliver: { [weak self] snapshot in
                guard let self = self else { return }
                self.quotaHistorySnapshot = snapshot
                self.rebuildMenu() // no renderBar / status.json write
            })
        }
        let alerts = panelController.tiboAlerts
        alerts.onChange = { [weak self] in
            self?.renderBarImage()
            self?.rebuildMenu()
        }
        alerts.onView = { [weak self] alert in
            guard let self else { return }
            if !self.panelController.isOpen { self.openPanel(byHover: false) }
            self.panelController.revealTibo(alert)
        }
        alerts.onOpenExpiringCards = { [weak self] in
            guard let self, !self.visualPreview, let identity = self.accountIdentity else { return }
            let generation = self.accountGeneration
            guard self.acceptAccountResponse(generation: generation, identity: identity),
                  self.verifiedResetOwner == identity, let earliest = self.nextResetCard()?.card,
                  earliest.expires.timeIntervalSinceNow <= ResetExpiryHint.urgentThreshold else { return }
            if !self.panelController.isOpen { self.openPanel(byHover: false) }
            guard self.accountGeneration == generation, self.accountIdentity == identity else { return }
            self.rebuildMenu(force: true)
            self.panelController.revealExpiringCards()
        }
        if !visualPreview || TiboPreview.demo { alerts.connectNotifications() }
        if visualPreview {
            configureVisualPreview()
            return
        }
        AnonymousStats.activeAtLaunch()
        // 开机自启默认开：无显式关闭记录且 LaunchAgent 缺失时自动安装（preview 不走此处）
        ensureLoginItemDefaultEnabled()
        rebuildMenu()
        renderBar()
        // 面板内更新进度：状态翻转时重建内容（按钮↔进度行），进度百分比由进度行自刷；
        // 菜单栏 toolTip 同步更新状态，面板关闭时更新也在后台继续
        updateProgressObserver = NotificationCenter.default.addObserver(
            forName: UpdateProgressController.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateProgressDidChange() }
        refresh(manual: true)
        attachBarAppearanceObserver()
        startPeriodicTimers()
        installLifecycleObservers()
        startNetworkMonitor()
        // 更新检查：启动 20 秒后首查（避开启动网络高峰），此后每 30 分钟；
        // 打开菜单也会触发一次（同一 interval 节流，不增加请求频率）
        updateTimer = Timer.scheduledTimer(withTimeInterval: UpdateCheck.interval, repeats: true) { [weak self] _ in
            self?.checkForUpdate()
        }
        updateTimer?.tolerance = 60
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkForUpdate() }
    }

    private func startPeriodicTimers() {
        if appearancePollTimer == nil {
            let poll = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                self?.reconcileBarAppearance()
            }
            poll.tolerance = 1
            appearancePollTimer = poll
        }
        if timer == nil {
            let refreshTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                self?.refresh()
            }
            refreshTimer.tolerance = 3
            timer = refreshTimer
        }
    }

    private func stopPeriodicTimers() {
        appearancePollTimer?.invalidate()
        appearancePollTimer = nil
        timer?.invalidate()
        timer = nil
    }

    private var hasErrorOrStaleSource: Bool {
        let officialStale = usage.official.map {
            Date().timeIntervalSince($0.fetchedAt) > UsageFreshness.staleSeconds
        } ?? false
        return usage.quotaError != nil || usage.fiveHourError != nil || usage.sevenDayError != nil
            || usage.resetCardsError != nil || usage.tiboError != nil || usage.officialError != nil
            || fiveHourStale || sevenDayStale || otherWindowStale || resetCardsStale || tiboStale || officialStale
    }

    private func installLifecycleObservers() {
        guard !visualPreview else { return }
        let center = NSWorkspace.shared.notificationCenter
        func pauseForSleep() {
            stopPeriodicTimers()
            panelController.invalidateRefreshFeedback(resetFooter: true)
            summaryEpoch += 1
            refreshEpoch += 1
            quotaRequests.invalidateAll()
            accountRequestFreshness.invalidateAll()
            accountGeneration += 1
            quotaHistoryCoordinator?.activate(accountIdentity: accountIdentity, generation: accountGeneration)
            quotaRequests.setPaused(true)
            wakeRefreshWork?.cancel()
            wakeRefreshWork = nil
            networkRecoveryWork?.cancel()
            networkRecoveryWork = nil
        }
        func resumeAfterWake() {
            quotaRequests.setPaused(false)
            startPeriodicTimers()
            wakeRefreshWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, !self.systemAsleep, !self.screenAsleep else { return }
                self.wakeRefreshWork = nil
                if self.refreshSchedule.isActive {
                    self.refreshSources(.account)
                } else {
                    self.refresh()
                    self.scheduleBackgroundSummaries()
                }
            }
            wakeRefreshWork = work
            // 唤醒后等待 ~2s 让 Wi-Fi / DNS 就绪，避免白白消耗 5 分钟 .full 配额槽
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
        }
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.systemAsleep = true
            pauseForSleep()
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.screenAsleep = true
            pauseForSleep()
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.systemAsleep = false
            // Dark Wake / Power Nap 期间屏幕仍熄灭：不重启 5s/10s 轮询定时器
            guard !self.screenAsleep else { return }
            resumeAfterWake()
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.screenAsleep = false
            self.systemAsleep = false
            resumeAfterWake()
        })
    }

    private func startNetworkMonitor() {
        guard !visualPreview, pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let interfaces = path.availableInterfaces.map(\.type)
            DispatchQueue.main.async {
                guard let self = self else { return }
                let previousSatisfied = self.lastNetworkSatisfied
                let previousInterfaces = self.lastNetworkInterfaces
                self.lastNetworkSatisfied = satisfied
                self.lastNetworkInterfaces = interfaces
                guard satisfied, !self.screenAsleep, !self.systemAsleep else { return }
                let recovered = previousSatisfied == false
                let interfaceChanged = previousSatisfied == true && interfaces != previousInterfaces
                if recovered || (interfaceChanged && self.hasErrorOrStaleSource) {
                    self.scheduleNetworkRecoveryRefresh(forceFull: self.hasErrorOrStaleSource)
                }
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    private func scheduleNetworkRecoveryRefresh(forceFull: Bool) {
        networkRecoveryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.networkRecoveryWork = nil
            self.refresh(manual: false, forceFull: forceFull || self.hasErrorOrStaleSource)
        }
        networkRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopPeriodicTimers()
        updateTimer?.invalidate()
        updateTimer = nil
        manualRefreshReset?.cancel()
        manualRefreshReset = nil
        wakeRefreshWork?.cancel()
        wakeRefreshWork = nil
        networkRecoveryWork?.cancel()
        networkRecoveryWork = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        statusItemAppearanceObs?.invalidate()
        statusItemAppearanceObs = nil
        if let obs = updateProgressObserver {
            NotificationCenter.default.removeObserver(obs)
            updateProgressObserver = nil
        }
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        panelHoverController?.setEnabled(false)
        statusWriter.waitForWrites()
        if let coordinator = quotaHistoryCoordinator {
            let sem = DispatchSemaphore(value: 0)
            coordinator.drain { sem.signal() }
            _ = sem.wait(timeout: .now() + 2.0)
        }
    }

    /// 本地视觉验收：固定数据、无网络/定时器，也不覆盖真实 status.json。
    /// 默认展示绿/红；normal 展示当前色/橙；full 展示 100%；states / empty 覆盖异常与空数据。
    private func configureVisualPreview() {
        let arguments = CommandLine.arguments
        let emberSample = PanelPreview.emberSample
        if (emberSample || arguments.contains(where: { $0.hasPrefix("--visual-preview-quota-history") })) && !arguments.contains("--visual-preview-empty") {
            let count = arguments.contains("--visual-preview-quota-history=25") ? 25 :
                (arguments.contains("--visual-preview-quota-history=1") ? 1 : (arguments.contains("--visual-preview-quota-history=6") ? 6 : 13))
            quotaHistorySnapshot = QuotaCyclePreviewFixture.make(count: count)
            if arguments.contains("--visual-preview-quota-history-unstable") {
                quotaHistorySnapshot = QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: false, isSaved: true)
            } else if arguments.contains("--visual-preview-quota-history-loading") {
                quotaHistorySnapshot = QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: true, isSaved: true)
            } else if arguments.contains("--visual-preview-quota-history-unsaved") {
                quotaHistorySnapshot = QuotaCycleSnapshot(state: quotaHistorySnapshot.state, isLoading: false, isSaved: false)
            } else if arguments.contains("--visual-preview-quota-history-pending"), let current = quotaHistorySnapshot.state.current, let first = current.evidence.first {
                var state = quotaHistorySnapshot.state
                state.pendingTransition = QuotaPendingTransition(baselineCycleID: current.id, first: first, reason: .planChange)
                quotaHistorySnapshot = QuotaCycleSnapshot(state: state, isLoading: false, isSaved: true)
            }
        }
        let normal = arguments.contains("--visual-preview-normal")
        if arguments.contains("--visual-preview-narrow") {
            panelController.previewWidth = 320
        }
        // 竖屏能容纳整套假数据。这两项交互测试必须实际发生滚动，才能检验定位和阅读位置。
        if arguments.contains("--visual-preview-polish-test") || arguments.contains("--visual-preview-tibo-test") ||
           arguments.contains("--visual-preview-ember-test") {
            panelController.previewMaxHeight = 660
        }
        let now = Date()
        usage.fiveHour = QuotaWindow(usedPercent: normal ? 40 : 10, reset: now + 8_100)
        usage.sevenDay = QuotaWindow(usedPercent: normal ? 80 : 90, reset: now + 226_800)
        if arguments.contains("--visual-preview-pace") {
            usage.fiveHour = QuotaWindow(usedPercent: 50, reset: now + 9_000)
            usage.sevenDay = QuotaWindow(usedPercent: 4, reset: now + 604_800 - 6_167)
        } else if arguments.contains("--visual-preview-quota-near-reset") {
            usage.sevenDay?.reset = now + 1_200
        } else if arguments.contains("--visual-preview-quota-reset-waiting") {
            usage.sevenDay?.reset = now - 60
        }
        if arguments.contains("--visual-preview-full") {
            usage.fiveHour = QuotaWindow(usedPercent: 0, reset: now + 18_000)
            usage.sevenDay = QuotaWindow(usedPercent: 0, reset: now + 604_800)
        }
        // 更新进度行预览：updating 为下载中 62%；updating-install 为安装重启阶段（含重启预告）
        if arguments.contains("--visual-preview-updating-install") {
            UpdateProgressController.shared.simulateForPreview(phase: .installing, fraction: 100)
        } else if arguments.contains("--visual-preview-updating") {
            UpdateProgressController.shared.simulateForPreview(phase: .downloading, fraction: 62)
        }
        usage.planType = "plus"
        usage.email = "preview@example.com"
        usage.resetCards = [
            ResetCard(expires: now + 172_800, name: "全额重置卡", id: "preview-1", usable: true),
            ResetCard(expires: now + 28 * 86_400, name: "全额重置卡"),
            ResetCard(expires: now + 29 * 86_400, name: "全额重置卡")
        ]
        if arguments.contains("--visual-preview-long") {
            usage.resetCards = (0..<100).map {
                ResetCard(expires: now + TimeInterval($0 + 3) * 86_400, name: "全额重置卡 \($0 + 1)")
            }
        }
        usage.tiboEvents = [
            TiboEvent(id: "preview-announced", type: "direct_reset", status: "announced",
                title: "Codex 额度重置预告", estimateLabel: "明天 15:00–20:00",
                estimateFrom: now + 86_400, estimateThrough: now + 90_000,
                presentationStatus: nil, occurredAt: nil, link: "https://aihot.news/codex-reset"),
            TiboEvent(id: "preview-confirmed", type: "reset_credit", status: "confirmed",
                title: "重置卡已发放", estimateLabel: nil, estimateFrom: nil, estimateThrough: nil,
                presentationStatus: nil, occurredAt: now - 86_400, link: "https://aihot.news/codex-reset")
        ]
        // 模型响应/缓存命中卡的预览数据（token_usage_record 管线快照）：
        // 预览中的请求均有耗时，timedOutput 与 sumOutput 一致。
        usage.localSampleDay = LocalScanDay.key(now)
        usage.externalSampleDay = usage.localSampleDay
        usage.localStatus = .available
        usage.tokensToday = TokenScanner.Stats(input: 1_200_000, output: 300_000, total: 1_500_000, files: 3, models: [
            "gpt-5.5-codex": ModelTokenUsage(input: 700_000, output: 180_000, total: 880_000),
            "gpt-5.5": ModelTokenUsage(input: 500_000, output: 120_000, total: 620_000)
        ], runs: [
            "gpt-5.5-codex": ModelRunStats(requests: 12, sumDuration: 64, sumOutput: 1_640, timedOutput: 1_640,
                sumInput: 700_000, sumCached: 672_000, sumCacheWrite: 0, histogram: [4, 3, 2, 3, 0, 0, 0, 0]),
            "gpt-5.5": ModelRunStats(requests: 5, sumDuration: 30, sumOutput: 900, timedOutput: 900,
                sumInput: 500_000, sumCached: 0, sumCacheWrite: 0, histogram: [2, 1, 2, 0, 0, 0, 0, 0])
        ])
        usage.tokens7d = TokenScanner.Stats(input: 8_000_000, output: 2_000_000, total: 10_000_000, files: 20, models: [
            "gpt-5.5-codex": ModelTokenUsage(input: 5_000_000, output: 1_200_000, total: 6_200_000),
            "gpt-5.5": ModelTokenUsage(input: 3_000_000, output: 800_000, total: 3_800_000)
        ], runs: [
            "gpt-5.5-codex": ModelRunStats(requests: 1_200, sumDuration: 48_000, sumOutput: 1_200_000, timedOutput: 1_200_000,
                sumInput: 5_000_000, sumCached: 4_850_000, sumCacheWrite: 0, histogram: [500, 300, 200, 200, 0, 0, 0, 0]),
            "gpt-5.5": ModelRunStats(requests: 300, sumDuration: 9_000, sumOutput: 270_000, timedOutput: 270_000,
                sumInput: 3_000_000, sumCached: 2_700_000, sumCacheWrite: 0, histogram: [150, 80, 40, 30, 0, 0, 0, 0])
        ])
        usage.tokens30d = TokenScanner.Stats(input: 24_000_000, output: 6_000_000, total: 30_000_000, files: 60, models: [
            "gpt-5.5-codex": ModelTokenUsage(input: 14_000_000, output: 3_600_000, total: 17_600_000),
            "gpt-5.5": ModelTokenUsage(input: 10_000_000, output: 2_400_000, total: 12_400_000)
        ], runs: [
            "gpt-5.5-codex": ModelRunStats(requests: 4_400, sumDuration: 176_000, sumOutput: 4_400_000, timedOutput: 4_400_000,
                sumInput: 14_000_000, sumCached: 13_580_000, sumCacheWrite: 24_000, histogram: [1_800, 1_100, 700, 800, 0, 0, 0, 0]),
            "gpt-5.5": ModelRunStats(requests: 1_100, sumDuration: 33_000, sumOutput: 990_000, timedOutput: 990_000,
                sumInput: 10_000_000, sumCached: 9_000_000, sumCacheWrite: 0, histogram: [550, 300, 130, 120, 0, 0, 0, 0])
        ])
        usage.extToday = ExternalTokenScanner.Stats(input: 3_350_000, output: 20_000, models: [
            "gpt-5.6-sol": ModelTokenUsage(input: 2_000_000, output: 12_000, total: 2_012_000),
            "gpt-5.5": ModelTokenUsage(input: 1_350_000, output: 8_000, total: 1_358_000)
        ])
        usage.ext7d = ExternalTokenScanner.Stats(input: 64_710_000, output: 230_000, models: [
            "gpt-5.6-sol": ModelTokenUsage(input: 40_000_000, output: 150_000, total: 40_150_000),
            "gpt-5.5": ModelTokenUsage(input: 24_710_000, output: 80_000, total: 24_790_000)
        ])
        usage.ext30d = ExternalTokenScanner.Stats(input: 653_870_000, output: 3_480_000, models: [
            "gpt-5.6-sol": ModelTokenUsage(input: 400_000_000, output: 2_000_000, total: 402_000_000),
            "gpt-5.5": ModelTokenUsage(input: 253_870_000, output: 1_480_000, total: 255_350_000)
        ])
        let demoFormatter = DateFormatter(); demoFormatter.locale = Locale(identifier: "en_US_POSIX"); demoFormatter.timeZone = .current; demoFormatter.dateFormat = "yyyy-MM-dd"
        var demoDays: [String: Double] = [:]
        for day in 0..<30 {
            let date = Calendar.current.date(byAdding: .day, value: -day, to: now)!
            let value: Double = day == 0 ? 118 : (day == 1 ? 100 : (day < 7 ? 88 : 100))
            demoDays[demoFormatter.string(from: date)] = value * 100_000
        }
        if arguments.contains("--visual-preview-events") || arguments.contains("--visual-preview-hover-fixture") {
            let ordered = demoDays.keys.sorted(); demoDays.removeValue(forKey: ordered[0]); demoDays[ordered[1]] = 0
            demoDays.removeValue(forKey: ordered[2])
            demoDays.removeValue(forKey: ordered[29])   // 单账号夹具模拟可匹配请求，多账号夹具保留缺失
        }
        usage.official = OfficialUsageSnapshot(lifetime: 3_180_000_000, days: demoDays, fetchedAt: Date(),
            sparsePolicy: arguments.contains("--visual-preview-events") || arguments.contains("--visual-preview-hover-fixture") ? .officialActivity : .unknown)
        let external = [usage.extToday!, usage.ext7d!, usage.ext30d!]
        usage.localTrend = LocalUsageTrend.preview(now: now, local: [usage.tokensToday!, usage.tokens7d!, usage.tokens30d!],
                                                  external: external, partial: arguments.contains("--visual-preview-states"))
        // 将现有模拟量按模型分给两个工具，保持各周期工具明细与合计完全一致。
        for (tool, model) in [("Proma", "gpt-5.6-sol"), (NowledgeUsageReader.name, "gpt-5.5")] {
            usage.externalTools[tool] = external.map {
                let value = $0.models[model]!
                return ExternalTokenScanner.Stats(input: value.input, output: value.output, models: [model: value])
            }
        }
        usage.nowledgeSampleDay = usage.externalSampleDay
        usage.nowledgeUnreportedCalls = [1, 2, 3]
        usage.sourceStatus = ["Codex": .available, "Proma": .available, NowledgeUsageReader.name: .available,
                              "Claude Code": .absent, "Hermes": .absent]
        if arguments.contains("--visual-preview-pro") { usage.planType = "pro"; usage.fiveHour = nil; usage.fiveHourNotApplicable = true }
        if arguments.contains("--visual-preview-events") || arguments.contains("--visual-preview-hover-fixture"),
           let reset = usage.sevenDay?.reset?.timeIntervalSince1970 {
            usage.sevenDay?.reset = Date(timeIntervalSince1970: floor(reset))
            if let key = AccountUsageWindow(plan: usage.planType, reset: floor(reset)) {
                usage.tokensToday?.accountTotals[key] = 1_500_000
            }
        }
        fiveHourLastOK = now
        // 稍早于 now：预览 footer 显示「HH:mm 更新」的典型成功路径
        sevenDayLastOK = arguments.contains("--visual-preview-full") ? now : now.addingTimeInterval(-120)
        tokensLastOK = now
        resetCardsLastOK = now
        tiboLastOK = now
        extLastOK = now
        lastAttemptAt = now

        if arguments.contains("--visual-preview-empty") {
            usage.fiveHour = nil
            usage.sevenDay = nil
            usage.resetCards = []
            usage.tiboEvents = []
            usage.tokensToday = nil
            usage.tokens7d = nil
            usage.tokens30d = nil
            usage.extToday = nil
            usage.ext7d = nil
            usage.ext30d = nil
            usage.official = nil; usage.localTrend = nil; usage.externalTools = [:]
        } else if arguments.contains("--visual-preview-states") {
            usage.fiveHour = QuotaWindow(usedPercent: 65, reset: now + 18_000)
            usage.sevenDay = nil
            usage.fiveHourError = "网络请求超时"
            usage.sevenDayError = "凭证已过期"
            usage.quotaError = "额度服务暂不可用"
            usage.resetCardsError = "明细接口暂不可用"
            usage.tiboError = "AIHOT 暂不可用"
            usage.tokensError = "会话目录读取失败"
            usage.extError = "外部会话来源不可读"
            fiveHourLastOK = now - 3_600
            sevenDayLastOK = nil
            tokensLastOK = now - 3_600
            resetCardsLastOK = now - 3_600
            tiboLastOK = now - 3_600
            extLastOK = now - 3_600
        }
        if arguments.contains("--visual-preview-free") {
            // 从已有双窗口切到单窗口，走真实合并路径，失败时保留上一次成功数据。
            applyQuota(Fetcher.parseUsage(["plan_type": "free", "rate_limit": ["primary_window": [
                "used_percent": 12, "limit_window_seconds": 2_592_000, "reset_after_seconds": 2_592_000
            ]]], now: now, email: nil))
            if arguments.contains("--visual-preview-states") {
                otherWindowLastOK = now - 3600
                applyQuota(QuotaData(error: "网络请求超时"))
            }
        }
        if arguments.contains("--visual-preview-empty-failure") {
            usage.tokensError = "会话目录读取失败"
            usage.sourceStatus["Proma"] = .failed
            usage.externalTools = [:]
        }
        if arguments.contains("--visual-preview-models") {
            panelController.expandAllTokenBucketsForPreview()
        }
        // 账号切换夹具：Codex CLI 当前账号 + 两个托管账号（一个续期失效）；不读生产存储
        let overviewPreview = arguments.contains { $0.hasPrefix("--visual-preview-quota-accounts") }
        if TiboPreview.multiple || overviewPreview || emberSample || arguments.contains(where: { $0.hasPrefix("--visual-preview-account-switcher") }) {
            func fixture(_ source: AccountSource, _ email: String, _ five: Int?, _ seven: Int?, _ count: Int?) -> AccountRowModel {
                let quota = QuotaData(fiveHourNotApplicable: five == nil,
                    fiveHour: five.map { QuotaWindow(usedPercent: Double(100 - $0), reset: now + 8_100) },
                    sevenDay: seven.map { QuotaWindow(usedPercent: Double(100 - $0), reset: now + (source == .cli ? 489_600 : 226_800)) },
                    planType: five == nil ? "pro" : "plus", resetCredits: count)
                return AccountRowModel(source: source, title: email, tag: source == .cli ? "CLI" : nil, isCurrent: false,
                    remaining5h: five, remaining7d: seven, status: seven == nil ? .needsReauth : .ok,
                    background: AccountSummary(quota, now: now))
            }
            let team = AccountSource.managed("preview-team")
            let expired = fixture(.managed("preview-old"), "old-account@example.com", nil, nil, nil)
            if TiboPreview.multiple {
                previewAccountRows = [fixture(.cli, "studio@example.com", nil, 57, 2),
                    fixture(team, "work@example.com", 100, 65, 0)]
            } else if emberSample {
                let sameName = arguments.contains("--visual-preview-ember-domains")
                previewAccountRows = [fixture(team, "junxiao64@example.com", 86, 64, 2),
                                      fixture(.cli, sameName ? "junxiao64@mail.test" : "zhu0828@example.net", nil, 72, 1)]
            } else if overviewPreview {
                previewAccountRows = [fixture(.cli, "preview@example.com", nil, 77, 0),
                    fixture(team, "team@example.com", 86, 54, 2),
                    fixture(.managed("preview-dev"), "dev@example.com", nil, 18, 1)]
                if arguments.contains("--visual-preview-quota-accounts-test") {
                    previewAccountRows?.append(expired)
                    previewAccountRows?.append(fixture(.managed("preview-extra"), "very.long.account.name.for.layout.testing@example.com", 100, 100, 12))
                }
            } else {
                previewAccountRows = [fixture(.cli, "preview@example.com", 90, 10, 3),
                    fixture(team, "team@example.com", 12, 45, 0), expired]
            }
            let startWithPlus = TiboPreview.multiple ? arguments.contains("--visual-preview-tibo-multi-plus")
                : (overviewPreview || emberSample) && !arguments.contains("--visual-preview-ember-pro")
            selectAccount(startWithPlus ? team : .cli)
        }
        if TiboPreview.enabled {
            // Simulate a first successful poll of history, followed by a newly published forecast.
            let history = (usage.tiboEvents ?? []).filter { $0.status == "confirmed" }
            if !TiboPreview.multiple {
                usage.resetCards = []
                usage.email = "preview@example.invalid"
                let single = arguments.contains("--visual-preview-pro")
                usage.planType = single ? "pro" : "plus"
                usage.fiveHourNotApplicable = single
                usage.fiveHour = single ? nil : QuotaWindow(usedPercent: 0, reset: now + 15_000)
                usage.sevenDay = QuotaWindow(usedPercent: 43, reset: now + 230_400)
            }
            applyTibo(.fresh(history, checkedAt: now))
            if TiboPreview.flow {
                startTiboSequence(credit: arguments.contains("--visual-preview-tibo-flow-credit"))
                if !TiboPreview.demo && arguments.contains(where: {
                    ["--visual-preview-tibo-flow-confirmed", "--visual-preview-tibo-flow-receipt", "--visual-preview-tibo-flow-credit"].contains($0)
                }) {
                    finishTiboSequence(receipt: arguments.contains("--visual-preview-tibo-flow-receipt"))
                }
            } else {
                applyTibo(.fresh([TiboPreview.announcement(now: now)] + history, checkedAt: now))
            }
        }
        if arguments.contains(where: { $0.hasPrefix("--visual-preview-account-usage") }) {
            configureAccountUsagePreview(plus: arguments.contains("--visual-preview-account-usage-plus"))
        }
        if arguments.contains("--visual-preview-ember-zero") { usage.fiveHour?.usedPercent = 100 }
        if arguments.contains("--visual-preview-tools") { panelController.expandToolsForPreview() }
        if arguments.contains("--visual-preview-daily-collapsed") { panelController.collapseDailyForPreview() }

        rebuildMenu()
        renderBar()
        if arguments.contains("--visual-preview-update-notes") || arguments.contains("--visual-preview-update-notes-long") {
            let sample = "## 新增\n- 支持切换面板背景样式\n\n## 优化\n- 可在安装前查看更新内容"
            panelController.showUpdateConfirmation(tag: "v9.9.9", notes: arguments.contains("--visual-preview-update-notes-long") ? Array(repeating: sample, count: 8).joined(separator: "\n") : sample)
        }
        if TiboPreview.demo {
            // Independent accessory app. Keep running when the system permission request takes focus.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.panelController.isOpen else { return }
                self.openPanel(byHover: false)
            }
            return
        }
        withAnchoredPreview { [weak self] in
            guard let self else { return }
            if arguments.contains("--visual-preview-ember-test") {
                let passed = MainActor.assumeIsolated { self.panelController.verifyEmberForPreview() }
                guard passed else {
                    fputs("CodexUsage Ember panel: FAIL\n", stderr)
                    exit(1)
                }
                print("CodexUsage Ember panel: PASS")
                exit(0)
            }
            if arguments.contains("--visual-preview-tibo-flow-test") {
                let alerts = self.panelController.tiboAlerts
                guard let status = self.statusItem.button, let width = status.image?.size.width,
                      alerts.banner != nil, alerts.banner == alerts.bell, self.ensurePreviewPanelOpen()
                else { print("TIBO_FLOW missing forecast"); exit(1) }
                self.finishTiboSequence()
                guard (status.image?.size.width ?? width) < width,
                      self.panelController.verifyTiboConfirmationForPreview()
                else { print("TIBO_FLOW failed transition"); exit(1) }
                self.startTiboSequence(credit: true)
                self.finishTiboSequence()
                guard let alert = alerts.banner, alert.confirmed, alert.isProminent, alerts.bell == alert
                else { print("TIBO_FLOW missing credit"); exit(1) }
                print("CodexUsage Tibo forecast → confirmation: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-tibo-multi-test") {
                guard self.ensurePreviewPanelOpen(), self.panelController.verifyMultiAccountAlertForPreview() else {
                    fputs("CodexUsage multi-account alerts: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage multi-account alerts: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-tibo-test") {
                guard let status = self.statusItem.button,
                      self.panelController.verifyTiboForPreview(status: status) else {
                    fputs("CodexUsage Tibo alert test: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage Tibo alert test: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-background-test") {
                guard self.panelController.verifyBackgroundForPreview() else {
                    fputs("CodexUsage background test: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage background test: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-confirm-test") {
                guard self.panelController.verifyConfirmationForPreview() else {
                    fputs("CodexUsage confirmation test: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage confirmation test: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-polish-test") {
                guard self.ensurePreviewPanelOpen(), self.panelController.verifyPanelPolishForPreview() else {
                    fputs("CodexUsage panel polish test: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage panel polish test: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-summary-test") {
                guard self.ensurePreviewPanelOpen(), self.panelController.verifySummaryCardsForPreview() else {
                    fputs("CodexUsage summary cards test: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage summary cards test: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-card-settings-test") {
                guard self.panelController.verifyPanelSettingsForPreview() else {
                    fputs("CodexUsage card settings test: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage card settings test: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-quota-accounts-test") {
                guard self.ensurePreviewPanelOpen(), self.panelController.verifyQuotaAccountsForPreview() else {
                    fputs("CodexUsage quota accounts: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage quota accounts: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-account-switcher-test") {
                guard self.runAccountSwitcherPreviewTest() else {
                    fputs("CodexUsage account switcher test: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage account switcher test: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-account-switcher-click-test") {
                guard self.runAccountSwitcherClickTest() else {
                    fputs("CodexUsage account switcher click test: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage account switcher click test: PASS"); exit(0)
            }
            if arguments.contains("--visual-preview-account-switcher-menu"), let argument = arguments.first(where: { $0.hasPrefix("--visual-preview-output=") }) {
                self.panelController.captureAccountMenuForPreview(outputPath: String(argument.dropFirst("--visual-preview-output=".count)))
            }
            if arguments.contains("--visual-preview-hover-test") {
                // 必须用 Timer 而非 dispatch 调度：本块处于 didFinishLaunching 的主队列
                // drain 链中，测试内的 RunLoop.run(until:) 嵌套运行不会服务被外层
                // dispatch 块占住（latch）的主队列，asyncAfter 的 show/hide 定时会饿死；
                // Timer 是 run loop callout，嵌套 run 期间主队列空闲、定时可正常触发
                let hoverTimer = Timer(timeInterval: 0.8, repeats: false) { [weak self] _ in
                    self?.runHoverPresentationTest()
                }
                RunLoop.main.add(hoverTimer, forMode: .default)
            }
            let outputPrefix = "--visual-preview-output="
            if let argument = arguments.first(where: { $0.hasPrefix(outputPrefix) }) {
                let path = String(argument.dropFirst(outputPrefix.count))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    guard self.ensurePreviewPanelOpen() else {
                        fputs("CodexUsage visual preview: panel did not open\n", stderr); exit(1)
                    }
                    if arguments.contains(where: { $0.hasPrefix("--visual-preview-account-usage") }) {
                        self.panelController.selectUsageScopeForPreview(account: true)
                    }
                    if !self.panelController.usesEmber && arguments.contains(where: { $0.hasPrefix("--visual-preview-quota-history") }) { self.panelController.scrollQuotaHistoryForPreview() }
                    if arguments.contains("--visual-preview-scroll-end") {
                        _ = self.panelController.scrollToEndForPreview()
                    }
                    if arguments.contains("--visual-preview-show-card-settings") {
                        self.panelController.showCardSettingsForPreview()
                    }
                    let quotaPrefix = "--visual-preview-estimate-index="
                    if let argument = arguments.first(where: { $0.hasPrefix(quotaPrefix) }) {
                        guard let index = Int(argument.dropFirst(quotaPrefix.count)),
                              self.panelController.showQuotaEstimateForPreview(index) else {
                            fputs("CodexUsage preview: invalid quota estimate index\n", stderr)
                            exit(1)
                        }
                    }
                    let hoverPrefix = "--visual-preview-hover-index="
                    if let arg = arguments.first(where: { $0.hasPrefix(hoverPrefix) }) {
                        guard let index = Int(arg.dropFirst(hoverPrefix.count)), self.panelController.showChartHoverForPreview(index: index) else {
                            fputs("CodexUsage visual preview: invalid or out-of-bounds chart overlay\n", stderr); exit(1)
                        }
                    }
                    if TiboPreview.enabled, let button = self.statusItem.button,
                       let bitmap = button.bitmapImageRepForCachingDisplay(in: button.bounds) {
                        button.cacheDisplay(in: button.bounds, to: bitmap)
                        let url = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("bar.png")
                        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
                    }
                    guard self.panelController.savePreviewImage(to: path) else {
                        fputs("CodexUsage visual preview: failed to save image\n", stderr)
                        exit(1)
                    }
                    print("CodexUsage visual preview image: \(path)")
                    exit(0)
                }
            } else if let argument = arguments.first(where: { $0.hasPrefix("--visual-preview-popover-test=") }) {
                let directory = String(argument.dropFirst("--visual-preview-popover-test=".count))
                self.panelController.verifyPopoverGeometryForPreview(outputDirectory: directory)
            } else if arguments.contains("--visual-preview-events") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.runVisualPanelEventTest()
                }
            }
        }
    }

    @objc func replayTiboPreview() {
        guard TiboPreview.demo else { return }
        startTiboSequence(credit: false)
    }

    @objc func confirmTiboPreview() {
        guard TiboPreview.demo else { return }
        finishTiboSequence()
    }

    private func startTiboSequence(credit: Bool) {
        guard visualPreview, TiboPreview.flow else { return }
        let sequence = TiboPreview.Sequence(credit: credit)
        pendingTiboPreview = sequence
        panelController.resetTiboForReplay()
        let alerts = panelController.tiboAlerts
        for alert in alerts.unread { alerts.dismiss(alert.key) }
        applyPreviewSequence(sequence.response(confirmed: false))
        guard TiboPreview.demo else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard self?.pendingTiboPreview?.id == sequence.id else { return }
            self?.finishTiboSequence()
        }
    }

    private func finishTiboSequence(receipt: Bool = false) {
        guard visualPreview, let sequence = pendingTiboPreview else { return }
        pendingTiboPreview = nil
        applyPreviewSequence(sequence.response(confirmed: true, receipt: receipt))
    }

    private func applyPreviewSequence(_ snapshot: TiboFetchOutcome) {
        // 保持同一份模拟历史，重复播放不会堆积旧的模拟确认。
        if case .fresh(let events, let checked, _) = snapshot {
            let history = usage.tiboEvents?.filter { $0.id == "preview-confirmed" } ?? []
            applyTibo(.fresh(events + history, checkedAt: checked))
        } else {
            applyTibo(snapshot)
        }
        rebuildMenu(force: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard TiboPreview.demo else { return true }
        if !panelController.isOpen { openPanel(byHover: false) }
        return false
    }

    /// 同一秒重置的两个套餐，共用同一份模拟设备扫描。只改变面板选中的账号。
    private func configureAccountUsagePreview(plus: Bool) {
        let now = Date()
        let reset = floor(now.timeIntervalSince1970) + 86_400
        let team = AccountSource.managed("preview-plus")
        func row(_ source: AccountSource, plan: String, name: String) -> AccountRowModel {
            let five = plan == "plus" ? QuotaWindow(usedPercent: 10, reset: now + 7_200) : nil
            let quota = QuotaData(fiveHour: five, sevenDay: QuotaWindow(usedPercent: 45, reset: Date(timeIntervalSince1970: reset)),
                                  planType: plan, resetCredits: 0)
            return AccountRowModel(source: source, title: name, tag: nil, isCurrent: false,
                remaining5h: five == nil ? nil : 90, remaining7d: 55, status: .ok, background: AccountSummary(quota))
        }
        previewAccountRows = [row(.cli, plan: "pro", name: "studio@example.com"),
                              row(team, plan: "plus", name: "work@example.com")]
        usage.tokensToday?.accountTotals = [AccountUsageWindow(plan: "pro", reset: reset)!: 1_200_000,
                                            AccountUsageWindow(plan: "plus", reset: reset)!: 300_000]
        usage.official?.days[LocalScanDay.key(now)] = 90_000
        selectAccount(plus ? team : .cli)
    }

    /// 账号切换菜单的离线回归（--visual-preview-account-switcher-test）：先查菜单结构，
    /// 再经「菜单项 action → 控制器回调 → selectAccount」的真实链路切换，断言页头邮箱跟随、
    /// 续期失效的行不可选。夹具由 configureVisualPreview 注入，不读生产存储。
    private func runAccountSwitcherPreviewTest() -> Bool {
        func fail(_ message: String) -> Bool {
            fputs("CodexUsage account switcher test: FAIL: \(message)\n", stderr)
            return false
        }
        let titles = ["preview@example.com", "team@example.com", "old-account@example.com"]
        let current = { self.previewAccountRows?.filter { $0.isCurrent }.map { $0.title } }
        guard ensurePreviewPanelOpen() else { return fail("preview panel did not open") }
        guard panelController.headerShowsAccountForPreview("preview@example.com") else { return fail("header email") }
        if let miss = panelController.verifyAccountSwitcherForPreview(expectedTitles: titles, currentIndex: 0) {
            return fail(miss)
        }
        guard panelController.activateAccountRowForPreview(index: 1) else { return fail("second row missing") }
        guard panelController.headerShowsAccountForPreview("team@example.com"),
              !panelController.headerShowsAccountForPreview("preview@example.com"),
              current() == ["team@example.com"] else { return fail("header did not follow the switch") }
        if let miss = panelController.verifyAccountSwitcherForPreview(expectedTitles: titles, currentIndex: 1) {
            return fail(miss)
        }
        guard panelController.activateAccountRowForPreview(index: 2),
              panelController.headerShowsAccountForPreview("team@example.com"),
              current() == ["team@example.com"] else { return fail("needs-reauth row was selectable") }
        guard panelController.activateAccountRowForPreview(index: 0),
              panelController.headerShowsAccountForPreview("preview@example.com"),
              current() == ["preview@example.com"] else { return fail("switch back to Codex CLI account") }
        configureAccountUsagePreview(plus: false)
        guard panelController.dailyReadingForPreview?.contains("4.87M Token（今日）") == true,
              panelController.selectUsageScopeForPreview(account: true),
              panelController.dailyReadingForPreview?.contains("约 1.2M Token（本机估算）") == true,
              panelController.activateAccountRowForPreview(index: 1),
              panelController.dailyReadingForPreview?.contains("约 300K Token（本机估算）") == true,
              panelController.activateAccountRowForPreview(index: 0),
              panelController.dailyReadingForPreview?.contains("约 1.2M Token（本机估算）") == true else {
            return fail("account estimate did not follow Pro → Plus → Pro")
        }
        usage.official?.days[LocalScanDay.key(Date())] = 1_300_000
        rebuildMenu(force: true)
        guard panelController.dailyReadingForPreview?.contains("官方 1.3M Token") == true else {
            return fail("official count did not replace estimate")
        }
        guard panelController.selectUsageScopeForPreview(account: false),
              panelController.dailyReadingForPreview?.contains("4.87M Token（今日）") == true,
              panelController.activateAccountRowForPreview(index: 1),
              panelController.dailyReadingForPreview?.contains("4.87M Token（今日）") == true else {
            return fail("account switch affected the device chart")
        }
        return panelController.isOpen
    }

    /// 预览会在启动后自动展开，此时系统可能还在移动菜单栏图标。先等图标位置稳定，
    /// 再确认面板定位到图标下方。只用于初次打开，不干预测试期间的开合、焦点或尺寸。
    private func withAnchoredPreview(_ run: @escaping () -> Void) {
        func check(_ remaining: Int, previousIcon: NSRect?, previousPanel: NSRect?) {
            guard remaining > 0, let button = statusItem.button else {
                fputs("CodexUsage preview: FAIL panel did not settle below the menu bar item\n", stderr)
                exit(1)
            }
            let icon = statusItemButtonScreenFrame()
            if let icon, icon == previousIcon, let screen = button.window?.screen,
               screen.frame.contains(NSPoint(x: icon.midX, y: icon.midY)) {
                if !panelController.isOpen {
                    panelController.show(anchoredTo: button)
                } else if let frame = panelController.panelWindowFrame, frame == previousPanel,
                          frame.minX <= icon.midX, icon.midX <= frame.maxX,
                          abs(frame.maxY - icon.minY) < icon.height {
                    run()
                    return
                }
            }
            let frame = panelController.panelWindowFrame
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                check(remaining - 1, previousIcon: icon, previousPanel: frame)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            check(20, previousIcon: nil, previousPanel: nil)
        }
    }

    /// 预览面板偶发打不开：没开就隔一小段重试几次（面板没开时 update(model:) 不会重装页头，
    /// 回归会误报「页头没跟随切换」）。
    private func ensurePreviewPanelOpen() -> Bool {
        for _ in 0..<4 {
            if panelController.isOpen { return true }
            guard let statusButton = statusItem.button else { return false }
            panelController.toggle(anchoredTo: statusButton)
            let deadline = Date().addingTimeInterval(0.3)
            while !panelController.isOpen, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        return panelController.isOpen
    }

    /// 真实鼠标点击回归（--visual-preview-account-switcher-click-test）：弹出真实账号菜单，用 CGEvent
    /// 在账号行上做真实点击，断言切换生效、页头邮箱跟随、续期失效行不可选。
    private func runAccountSwitcherClickTest() -> Bool {
        func fail(_ message: String) -> Bool {
            fputs("CodexUsage account switcher click test: FAIL: \(message)\n", stderr)
            return false
        }
        func currentTitle() -> String? { previewAccountRows?.first { $0.isCurrent }?.title }
        // 等菜单窗口出现且位置稳定 0.3s 再点（固定延时会被菜单弹出时机与淡入动画打乱），悬停 → 按下 → 抬起分拍发
        func click(row: Int) -> String? {
            guard panelController.isOpen, let button = panelController.accountMenuButton(), button.window != nil else {
                return "panel closed (isOpen=\(panelController.isOpen), button=\(panelController.accountMenuButton() != nil))"
            }
            let controller = panelController
            let menu = controller.makeAccountSwitcherMenu()
            var trace = "not clicked"
            var stage = 0
            var attempts = 0
            var stable = 0
            var lastFrame: NSRect?
            var point: NSPoint?
            let driver = Timer(timeInterval: 0.1, repeats: true) { timer in
                switch stage {
                case 0:
                    if let frame = controller.accountMenuWindowFrameForPreview() {
                        if frame == lastFrame { stable += 1 } else { stable = 0; lastFrame = frame }
                        if stable >= 3 { stage = 1 }
                    } else {
                        attempts += 1
                        if attempts > 25 { trace = "menu window never appeared"; timer.invalidate() }
                    }
                case 1:
                    guard let center = controller.accountMenuItemCenterForPreview(index: row, menu: menu) else {
                        trace = "no item point (menu \(controller.accountMenuWindowFrameForPreview().map { "\($0)" } ?? "nil"))"
                        timer.invalidate(); return
                    }
                    point = center
                    controller.postMouseForPreview(center, type: .mouseMoved)
                    stage = 2
                case 2:
                    if let point { controller.postMouseForPreview(point, type: .leftMouseDown) }
                    stage = 3
                default:
                    if let point { controller.postMouseForPreview(point, type: .leftMouseUp) }
                    trace = "clicked at \(point.map { "\($0)" } ?? "nil") menu \(controller.accountMenuWindowFrameForPreview().map { "\($0)" } ?? "nil")"
                    timer.invalidate()
                }
            }
            let safety = Timer(timeInterval: 5.0, repeats: false) { _ in menu.cancelTracking() }
            RunLoop.main.add(driver, forMode: .common)
            RunLoop.main.add(safety, forMode: .common)
            controller.popUpMenu(menu, at: NSPoint(x: button.bounds.minX, y: -6), in: button)
            // 菜单已关闭（点中或提前收起）：驱动与兜底定时器必须立刻停掉，不能留到后续步骤里乱点
            driver.invalidate()
            safety.invalidate()
            return trace
        }
        // 菜单偶发没弹出来（环境抖动）：没点成就整体重试
        func clickWithRetry(row: Int) -> String? {
            var trace: String?
            for _ in 0..<3 {
                trace = click(row: row)
                if trace?.hasPrefix("clicked") == true { return trace }
            }
            return trace
        }
        guard ensurePreviewPanelOpen() else { return fail("preview panel did not open") }
        // 合成事件会移动真实光标：结束前移回原位
        let cursor = CGEvent(source: nil)?.location
        defer { if let cursor { CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: cursor, mouseButton: .left)?.post(tap: .cghidEventTap) } }
        guard currentTitle() == "preview@example.com" else { return fail("initial state") }
        let first = clickWithRetry(row: 1)
        guard currentTitle() == "team@example.com" else {
            return fail("click on the second account did not switch (\(first ?? "-"), current=\(currentTitle() ?? "nil"))")
        }
        guard panelController.headerShowsAccountForPreview("team@example.com") else { return fail("header did not follow the click (\(first ?? "-"))") }
        let second = clickWithRetry(row: 0)
        guard currentTitle() == "preview@example.com" else {
            return fail("click on the Codex CLI row did not switch back (\(second ?? "-"), current=\(currentTitle() ?? "nil"))")
        }
        let third = clickWithRetry(row: 2)
        guard currentTitle() == "preview@example.com" else {
            return fail("needs-reauth row must not switch (\(third ?? "-"))")
        }
        return panelController.isOpen
    }

    /// 实际经 NSEvent 分发验证 Esc 与面板外点击，而非直接调用 close() 冒充通过。
    private func runVisualPanelEventTest() {
        func fail(_ message: String) {
            fputs("CodexUsage visual event test: FAIL: \(message)\n", stderr)
            exit(1)
        }
        if !panelController.isOpen, let button = statusItem.button {
            panelController.toggle(anchoredTo: button)
        }
        guard ensurePreviewPanelOpen() else { return fail("preview panel did not open") }
        guard panelController.verifyCardLayoutForPreview() else { return fail("card layout or spacing failed") }
        guard panelController.verifyFooterChromeForPreview() else { return fail("footer chrome wiring failed") }
        guard let statusButton = statusItem.button else { return fail("status button missing") }
        statusButton.performClick(nil)
        guard !panelController.isOpen else { return fail("status button did not close panel") }
        statusButton.performClick(nil)
        guard panelController.isOpen else { return fail("status button did not reopen panel") }
        if CommandLine.arguments.contains("--visual-preview-long")
            && !panelController.verifyNonzeroScrollForPreview() {
            return fail("long content did not scroll")
        }
        guard panelController.verifyTokenBucketInteractionsForPreview() else {
            return fail("token bucket expansion, collapse, or refresh state failed")
        }
        guard panelController.verifyCardLayoutForPreview() else { return fail("card layout changed after interactions") }
        guard panelController.verifyChartInteractionsForPreview() else { return fail("chart hover or keyboard navigation failed") }
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--visual-preview-quota-history") }) && quotaHistorySnapshot.state.closed.count >= 12 {
            guard panelController.verifyQuotaHistoryEventsForPreview() else { return fail("quota history event interaction failed") }
            print("CodexUsage quota history event test: PASS (mouse selection/hover, keyboard paging, load earlier, collapse, refresh/account reset)")
            panelController.prepareQuotaReopenForPreview()
        }
        panelController.prepareReopenStateForPreview()
        // 模拟测试期间其他应用接过焦点。面板应保持到下面的本地 Esc 事件。
        NSApp.deactivate()
        // 合成的连续点击在同一轮主循环内关闭又重开面板。等 AppKit 处理完窗口交接后再投递按键。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.verifyPanelDismissalForPreview()
        }
    }

    private func verifyPanelDismissalForPreview() {
        func fail(_ message: String) {
            fputs("CodexUsage visual event test: FAIL: \(message)\n", stderr)
            exit(1)
        }
        guard panelController.isOpen, let window = panelController.panelContentView.window else {
            return fail("panel disappeared before Escape")
        }
        guard panelController.hasIsolatedPreviewMonitors else { return fail("preview event monitor isolation") }
        window.makeKey()
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else {
            return fail("could not create Escape event")
        }
        // 走正式的本地事件监听，不直接调用关闭方法。
        NSApp.sendEvent(escape)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self else { return }
            guard !self.panelController.isOpen else { return fail("Escape did not close panel") }
            guard let button = self.statusItem.button else { return fail("status button missing") }
            self.panelController.toggle(anchoredTo: button)
            guard self.panelController.isOpen else { return fail("panel did not reopen") }
            guard self.panelController.verifyReopenStateForPreview() else { return fail("section or period state lost after reopen") }
            guard self.panelController.verifyQuotaReopenForPreview() else { return fail("quota history selection or page lost after reopen") }
            guard let outside = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1) else {
                return fail("could not create outside click event")
            }
            NSApp.sendEvent(outside)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                guard !self.panelController.isOpen else { return fail("outside click did not close panel") }
                self.panelController.toggle(anchoredTo: button)
                // footer 刷新 pill 的键等价接线（修饰键经 makeActionButton 从 menu item 透传）：
                // 直调 responder 链入口断言 PanelRootView→按钮 ⌘R 转发；经窗口投递的键等价遍历
                // 依赖 key window 状态，预览进程不激活 app 时不稳定，不作为断言依据
                guard let refresh = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                    timestamp: 0, windowNumber: self.panelController.previewWindowNumber, context: nil, characters: "r",
                    charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15) else {
                    return fail("could not create refresh key event")
                }
                guard self.panelController.panelContentView.performKeyEquivalent(with: refresh) else {
                    return fail("⌘R not handled by panel root view")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.31) {
                    guard self.panelController.isOpen else { return fail("refresh action closed the panel") }
                    // ⌘R 正向断言：preview 演示态必须真实进入「刷新中…」（键等价不是静默吞键）
                    guard let inFlight = self.panelController.footerRefreshTitleForPreview(),
                          inFlight.contains("刷新中…") else { return fail("⌘R did not enter in-flight state") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        guard self.panelController.isOpen else { return fail("refresh action closed the panel") }
                        let recovered = self.panelController.footerRefreshTitleForPreview() ?? ""
                        guard recovered.contains("刷新") && !recovered.contains("刷新中") else { return fail("in-flight state did not recover") }
                        print("CodexUsage visual event test: PASS (card layout, footer chrome, status button toggle, model rows, tool periods, response/cache period chips, chart movement handler/keyboard, Escape, outside click, refresh key equivalent in-flight and recovery)")
                        exit(0)
                    }
                }
            }
        }
    }

    /// 手动刷新在飞位：重入安全；active 时重新武装 50s 兜底复位（覆盖最坏 401 三步请求链并防网络悬挂卡死按钮）。
    private func setManualRefreshInFlight(_ active: Bool) {
        manualRefreshReset?.cancel()
        manualRefreshReset = nil
        let changed = manualRefreshInFlight != active
        manualRefreshInFlight = active
        if active {
            let reset = DispatchWorkItem { [weak self] in
                // 兜底复位只在仍处「在飞」时生效：正常完成路径已先清位
                guard let self = self, self.manualRefreshInFlight else { return }
                self.manualRefreshInFlight = false
                self.panelController.invalidateRefreshFeedback()
                self.updateUI()
            }
            manualRefreshReset = reset
            DispatchQueue.main.asyncAfter(deadline: .now() + 50, execute: reset)
        }
        if changed { updateUI() }
    }

    // 拉取数据：额度走网络（回调内含 401 兜底刷新），token 扫描与重置卡明细走每 5 分钟周期
    private func refresh(manual: Bool = false, forceFull: Bool = false) {
        guard !visualPreview else {
            // 预览演示态：手动刷新只走本地演示（不触网、不写盘）；自动轮询维持现状直接返回
            guard manual else { return }
            setManualRefreshInFlight(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                self?.setManualRefreshInFlight(false)
            }
            return
        }
        if resetCardsStale {
            panelController.tiboAlerts.updateExpiringCards(identity: nil, cards: [], now: Date())
        }
        panelController.tiboAlerts.expire()
        panelController.clearStaleTiboSnapshot(events: usage.tiboEvents ?? [], now: Date())
        guard let work = refreshSchedule.request(manual: manual || forceFull, now: Date()) else {
            // 排队等待在飞自动刷新：手动请求仍计为在飞，footer 立即反映「刷新中…」
            if manual { setManualRefreshInFlight(true) }
            return
        }
        if manual { setManualRefreshInFlight(true) }
        performRefresh(work)
    }

    private func applyOfficialResult(_ result: Result<OfficialUsageSnapshot, OfficialUsageReader.Failure>) {
        switch result {
        case .success(let snapshot): usage.official = snapshot; usage.officialError = nil
        case .failure(.unavailable): usage.officialError = "网络不可用"
        case .failure(.unsupported): usage.officialError = "当前账号或环境不支持"
        case .failure(.timeout): usage.officialError = "查询超时"
        case .failure(.invalid): usage.officialError = "查询失败"
        case .failure(.unauthorized): usage.officialError = "账号认证失效，等待额度刷新后重试"
        case .failure(.identityMismatch): usage.officialError = "无法确认账号一致"
        }
    }

    // 全量/定时刷新占用主调度。切换、唤醒和用卡可独立读取账号，不重复跑本地扫描。
    private enum RefreshScope { case quota, full, account, afterReset }

    private func performRefresh(_ work: RefreshSchedule.Work) {
        refreshSources(work == .full ? .full : .quota)
    }

    private func refreshSources(_ scope: RefreshScope) {
        guard !visualPreview else { return }
        let scheduled = scope == .quota || scope == .full
        let finish: () -> Void = { [weak self] in
            if scheduled { self?.finishRefreshCycle() } else { self?.updateUI() }
        }
        let credentials = activeCredentials()
        let auth = synchronizeAccount(auth: credentials.loaded)
        let generation = accountGeneration
        let identity = accountIdentity
        lastAttemptAt = Date()
        updateUI()
        let group = DispatchGroup()
        let key = managedAccounts.activeSource.summaryKey
        let epoch = refreshEpoch
        let cardsTicket = scope != .quota ? accountRequestFreshness.begin(key: key, channel: .cards) : nil
        let officialTicket = (scope == .full || scope == .account) ? accountRequestFreshness.begin(key: key, channel: .official) : nil
        var officialNeedsRetryAfterRotation = false
        var resetCardsNeedRetryAfterRotation = false
        group.enter()
        quotaRequests.active(key: key,
                             input: QuotaRequestContext(key: key, snapshot: auth, store: credentials.store),
                             start: startQuotaRequest) { [weak self] response in
            defer { group.leave() }
            guard let self, let ticket = response.ticket,
                  self.accountRequestFreshness.accepts(ticket, key: key, channel: .quota),
                  self.managedAccounts.activeSource.summaryKey == key,
                  self.acceptAccountResponse(generation: generation, identity: identity) else { return }
            let r = response.result
            self.applyQuota(self.reauthQuotaErrors(r))
            if let identity, let sample = QuotaHistoryAdapter.observation(r, requestStartedAt: response.startedAt, observedAt: Date()) {
                self.quotaHistoryCoordinator?.observe(sample, identity: identity, generation: generation)
            }
            if scope != .quota { self.updateUI() }
        }
        if scope == .full {
            group.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                // Codex CLI 本机会话与外部用量（Proma、Claude Code、Hermes、Nowledge Mem）都是纯本地扫描，
                // 串在同一 utility 块里，互不争抢也只进出一个 group 名额
                let sampleTime = Date()
                let day = LocalScanDay.key(sampleTime)
                let r = TokenScanner.scan(now: sampleTime)
                let e = ExternalTokenScanner.scan(now: sampleTime, nowledgeSource: .local)
                DispatchQueue.main.async {
                    if let self, self.refreshEpoch == epoch {
                        self.applyTokens(r, day: day)
                        self.applyExternal(e, day: day)
                        // 两边都采用本轮扫描后才构造趋势。禁止用上轮保留的合计拼接新日图。
                        if (r.error == nil || r.isPartial || r.sourceStatus == .absent),
                           (e.error == nil || e.isPartial), self.usage.today(on: day).complete {
                            self.usage.localTrend = LocalUsageTrend.combine(
                                local: r.sourceStatus == .absent ? [:] : r.dailyTotals, external: e.dailyTotals,
                                now: sampleTime, isPartial: r.isPartial || e.isPartial)
                        } else {
                            self.usage.localTrend = nil
                        }
                    }
                    group.leave()
                }
            }
            // Tibo 重置动态（AIHOT 公开接口，匿名只读）：同周期；失败只降级本区块
            group.enter()
            Fetcher.fetchTiboResets(etag: tiboETag) { [weak self] outcome in
                DispatchQueue.main.async {
                    if let self, self.refreshEpoch == epoch { self.applyTibo(outcome) }
                    group.leave()
                }
            }
        }
        if scope == .full || scope == .account {
            // 其他账号独立限并发，不占主刷新等待组。
            scheduleBackgroundSummaries()
        }
        func readOfficial(_ snapshot: CodexAuth.Snapshot?, in group: DispatchGroup) {
            guard let officialTicket else { return }
            group.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let result = OfficialUsageReader.read(expected: snapshot, current: { credentials.store.load() })
                DispatchQueue.main.async {
                    if let self,
                       self.accountRequestFreshness.accepts(officialTicket, key: key, channel: .official),
                       self.acceptAccountResponse(generation: generation, identity: identity) {
                        self.applyOfficialResult(result)
                        if case .failure(.unauthorized) = result { officialNeedsRetryAfterRotation = true }
                        if case .failure(.identityMismatch) = result { officialNeedsRetryAfterRotation = true }
                    }
                    group.leave()
                }
            }
        }
        func readCards(_ snapshot: CodexAuth.Snapshot?, in group: DispatchGroup) {
            guard let cardsTicket else { return }
            group.enter()
            Fetcher.fetchResetCards(auth: snapshot) { [weak self] cards, err in
                DispatchQueue.main.async {
                    if let self,
                       self.accountRequestFreshness.accepts(cardsTicket, key: key, channel: .cards),
                       self.acceptAccountResponse(generation: generation, identity: identity) {
                        self.applyResetCards(cards, err)
                        if err == "HTTP 401" { resetCardsNeedRetryAfterRotation = true }
                    }
                    group.leave()
                }
            }
        }
        readOfficial(auth, in: group)
        readCards(auth, in: group)
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            guard officialNeedsRetryAfterRotation || resetCardsNeedRetryAfterRotation,
                  self.managedAccounts.activeSource.summaryKey == key,
                  let oldTokens = auth?.tokens else { finish(); return }

            let postLoaded = self.activeCredentials().loaded
            guard let rotatedAuth = postLoaded.snapshot,
                  CodexAuth.identity(rotatedAuth) == identity,
                  !CodexAuth.sameAuth(oldTokens, rotatedAuth.tokens),
                  self.acceptAccountResponse(generation: generation, identity: identity, loaded: postLoaded)
            else { finish(); return }

            // 额度请求续期后只补拉一次，沿用原请求票据，避免覆盖期间发起的新查询。
            self.updateUI()
            let retryGroup = DispatchGroup()
            if officialNeedsRetryAfterRotation, let officialTicket,
               self.accountRequestFreshness.accepts(officialTicket, key: key, channel: .official) {
                readOfficial(rotatedAuth, in: retryGroup)
            }
            if resetCardsNeedRetryAfterRotation, let cardsTicket,
               self.accountRequestFreshness.accepts(cardsTicket, key: key, channel: .cards) {
                readCards(rotatedAuth, in: retryGroup)
            }
            retryGroup.notify(queue: .main, execute: finish)
        }
    }

    private func finishRefreshCycle() {
        // 当前额度可先行显示。其他来源在本轮结束后合并渲染。
        updateUI()
        if screenAsleep || systemAsleep {
            refreshSchedule.abandon()
            setManualRefreshInFlight(false)
            return
        }
        // 闸门真正释放才清手动在飞位；排队的手动刷新接手后仍在飞
        if let next = refreshSchedule.finish() {
            performRefresh(next)
        } else {
            setManualRefreshInFlight(false)
        }
    }

    /// 一次刷新周期内固定使用的凭据上下文：当前账号快照 + 它对应的存储。
    /// 401 续期只读写这个 store——托管账号因此永远不会碰到 ~/.codex/auth.json。
    private struct ActiveCredentials {
        var loaded: (snapshot: CodexAuth.Snapshot?, usesAPIKey: Bool)
        var store: CredentialStore
    }

    private func activeCredentials() -> ActiveCredentials {
        let file = CodexAuth.loadWithMode()
        cliCredentials = file
        guard case .managed(let key) = managedAccounts.activeSource else {
            return ActiveCredentials(loaded: file, store: CodexAuthFileStore())
        }
        guard let account = managedAccounts.account(key: key) else {
            // 当前指向的托管账号已不存在（存储被外部改动）：回落到 Codex CLI 账号
            managedAccounts.setActive(.cli)
            return ActiveCredentials(loaded: file, store: CodexAuthFileStore())
        }
        return ActiveCredentials(loaded: (account.snapshot, false), store: managedAccounts.handle(key: key))
    }

    /// 慢速档后台查询的账号：除当前账号外，菜单里看得到的每一个（CLI 当前登录 + 托管）。
    /// 托管账号是否单列与菜单行共用 AccountSwitcherRows.isListed——被 CLI 行吸收的不查。
    private func backgroundAccounts(only key: String? = nil) -> [(key: String, snapshot: CodexAuth.Snapshot, store: CredentialStore)] {
        guard let file = cliCredentials else { return [] }
        let active = managedAccounts.activeSource
        var result: [(key: String, snapshot: CodexAuth.Snapshot, store: CredentialStore)] = []
        let cliIdentity = CodexAuth.identity(file.snapshot)
        if key == nil || key == AccountSource.cli.summaryKey,
           active != .cli, let snapshot = file.snapshot, !file.usesAPIKey, cliIdentity != nil {
            result.append((AccountSource.cli.summaryKey, snapshot, CodexAuthFileStore()))
        }
        // 排队和返回时只复核目标账号，不为每次回调解码、排序所有托管账号。
        let candidates: [ManagedAccount]
        if let key {
            guard let account = managedAccounts.account(key: key) else { return result }
            candidates = [account]
        } else {
            candidates = managedAccounts.all
        }
        for account in candidates
        where !account.needsReauth && active != .managed(account.key)
            && AccountSwitcherRows.isListed(account, cliIdentity: cliIdentity, active: active) {
            result.append((account.key, account.snapshot, managedAccounts.handle(key: account.key)))
        }
        return result
    }

    private func startQuotaRequest(_ input: QuotaRequestContext, completion: @escaping (QuotaFetchResult) -> Void) {
        let startedAt = Date()
        let ticket = accountRequestFreshness.begin(key: input.key, channel: .quota)
        Fetcher.fetchQuota(auth: input.snapshot, store: input.store) { result in
            DispatchQueue.main.async { completion(QuotaFetchResult(result: result, startedAt: startedAt, ticket: ticket)) }
        }
    }

    // 活跃和后台请求都在通过身份及请求代次校验后登记。只保存不可逆账号摘要。
    private func rememberSummary(_ result: QuotaData, key: String, identity: String?, now: Date = Date()) {
        let summary = AccountSummary(result, cliIdentity: key == AccountSource.cli.summaryKey ? identity : nil, now: now)
        accountSummaries[key] = summary
        if !summary.failed, let window = summary.usageWindow, let owner = QuotaCycleCoordinator.accountKey(identity) {
            accountWindowOwners.observe(window: window, owner: owner, now: now)
        }
    }

    private func invalidateSummary(_ key: String) {
        summaryVersions[key, default: 0] += 1
        quotaRequests.invalidate(key: key)
        accountRequestFreshness.invalidate(key: key)
        accountSummaries[key] = nil
    }

    private func scheduleBackgroundSummaries(only key: String? = nil) {
        guard !visualPreview, !screenAsleep, !systemAsleep else { return }
        for other in backgroundAccounts(only: key) {
            let key = other.key
            let version = summaryVersions[key, default: 0]
            let epoch = summaryEpoch
            let context = QuotaRequestContext(key: key, snapshot: other.snapshot, store: other.store)
            quotaRequests.background(key: key, input: context, start: { [weak self] input, done in
                guard let self, !self.screenAsleep, !self.systemAsleep,
                      self.summaryEpoch == epoch, self.summaryVersions[key, default: 0] == version,
                      !self.backgroundAccounts(only: key).isEmpty,
                      let captured = input.snapshot, let current = input.store.load(),
                      CodexAuth.sameAuth(captured.tokens, current.tokens) else {
                    var skipped = QuotaData(); skipped.error = "账号已变更"
                    done(QuotaFetchResult(result: skipped, startedAt: Date(), ticket: nil)); return
                }
                self.startQuotaRequest(input, completion: done)
            }, completion: { [weak self] response in
                guard let self, !self.screenAsleep, !self.systemAsleep,
                      self.summaryEpoch == epoch, self.summaryVersions[key, default: 0] == version,
                      let ticket = response.ticket,
                      self.accountRequestFreshness.accepts(ticket, key: key, channel: .quota),
                      let current = context.store.load(),
                      response.result.acceptsBackgroundCredentials(captured: other.snapshot, current: current) else { return }
                guard !self.backgroundAccounts(only: key).isEmpty else {
                    if self.managedAccounts.activeSource != .managed(key),
                       self.managedAccounts.account(key: key)?.needsReauth == true {
                        self.accountSummaries[key] = nil
                        self.rebuildMenu()
                    }
                    return
                }
                self.rememberSummary(response.result, key: key, identity: CodexAuth.identity(current))
                self.rebuildMenu()
            })
        }
    }

    /// 账号菜单的数据：Codex CLI 当前登录 + 托管账号。预览用固定夹具，不读生产存储也不读 ~/.codex。
    private func accountRowsForMenu() -> [AccountRowModel] {
        // 预览只认夹具：没有夹具就是空列表，绝不落到下面去读 ~/.codex 与生产存储
        if visualPreview { return previewAccountRows ?? [] }
        let file = cliCredentials ?? CodexAuth.loadWithMode()
        return AccountSwitcherRows.build(cliSnapshot: file.snapshot, cliUsesAPIKey: file.usesAPIKey,
                                         managed: managedAccounts.all, summaries: accountSummaries,
                                         active: managedAccounts.activeSource, live: AccountSummary(current: usage))
    }

    /// 当前托管账号的续期已被服务端拒绝时，把 401 链路的原始报错换成可操作的提示
    private func reauthQuotaErrors(_ result: QuotaData) -> QuotaData {
        guard result.error != nil, case .managed(let key) = managedAccounts.activeSource,
              managedAccounts.account(key: key)?.needsReauth == true else { return result }
        var out = result
        let text = "登录已失效，请点左上角图标重新登录"
        out.error = text; out.fiveHourError = text; out.sevenDayError = text
        return out
    }

    /// 切换当前显示的账号：只改本 App 看哪个账号，不触碰 Codex CLI 登录态。
    /// 立即清空上一账号的展示并递增代次（迟到的旧响应一律丢弃），随后拉一次全量。
    private func selectAccount(_ source: AccountSource) {
        if visualPreview {
            guard var rows = previewAccountRows, let index = rows.firstIndex(where: { $0.source == source }),
                  rows[index].status != .needsReauth, rows[index].status != .unavailable else { return }
            for i in rows.indices { rows[i].isCurrent = rows[i].source == source }
            previewAccountRows = rows
            panelController.resetQuotaHistoryAccount()
            let row = rows[index]
            usage.email = row.title
            let emberSample = PanelPreview.emberSample
            if TiboPreview.multiple || emberSample { usage.official = TiboPreview.usage(isPro: source == .cli) }
            usage.planType = row.background?.planType ?? (row.remaining5h == nil ? "pro" : "plus")
            usage.fiveHourNotApplicable = row.remaining5h == nil
            usage.fiveHour = row.remaining5h.map { QuotaWindow(usedPercent: Double(100 - $0), reset: row.background?.reset5h) }
            usage.sevenDay = row.remaining7d.map { QuotaWindow(usedPercent: Double(100 - $0), reset: row.background?.reset7d) }
            if emberSample, let week = usage.sevenDay {
                // 假数据也按账号给出独立轮次，避免切换后沿用上一个账号的图和读数。
                quotaHistorySnapshot = QuotaCyclePreviewFixture.make(count: source == .cli ? 5 : 13,
                    currentUsed: week.usedPercent, currentReset: week.reset, observedAt: PanelPreview.historyDate)
            }
            usage.resetCards = (0..<(row.background?.resetCredits ?? 0)).map { i in
                let lifetime = TiboPreview.multiple ? (i == 0 ? 6 * 3600.0 : 14 * 86_400.0) : Double(i + (emberSample ? 8 : 1)) * 86_400
                return ResetCard(expires: TiboPreview.sessionStart + lifetime, name: "全额重置卡", id: "fixture-\(i)", usable: true)
            }
            renderBarImage()
            rebuildMenu(force: true)
            return
        }
        // 续期失效的托管账号：选它等于重新登录（同身份覆盖旧凭据）
        if case .managed(let key) = source, managedAccounts.account(key: key)?.needsReauth == true {
            beginAddAccount(); return
        }
        guard source != managedAccounts.activeSource else { return }
        if case .managed(let key) = source, managedAccounts.account(key: key) == nil { return }
        guard managedAccounts.setActive(source) else {
            panelController.setUpdateMessage("切换账号失败，未能保存选择，请重试", dismissAfter: 8)
            return
        }
        quotaRequests.discardPending()
        summaryEpoch += 1
        synchronizeAccount()
        updateUI()
        refreshAfterAccountChange()
    }

    /// 「添加账号…」：浏览器里走一次 Codex 同款 OAuth 登录，成功后入库并切到新账号。
    /// 需重新登录的托管账号也走这里——同身份覆盖旧凭据。
    private func beginAddAccount() {
        guard !visualPreview, !accountLoginInFlight else { return }
        accountLoginInFlight = true
        panelController.setUpdateMessage("请在浏览器中完成登录…")
        AccountLoginFlow.start(clientID: Fetcher.clientID,
                               exchange: { Fetcher.exchangeLoginCode($0, completion: $1) },
                               openBrowser: { NSWorkspace.shared.open($0) }) { [weak self] result in
            guard let self else { return }
            self.accountLoginInFlight = false
            switch result {
            case .failure(let failure):
                self.panelController.setUpdateMessage(Self.loginFailureText(failure), dismissAfter: failure == .timedOut ? 4 : 8)
            case .success(let tokens):
                self.finishAddAccount(tokens)
            }
            self.updateUI()
        }
    }

    private func finishAddAccount(_ tokens: CodexAuth.Tokens) {
        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else {
            panelController.setUpdateMessage("登录结果缺少续期凭据，请重试", dismissAfter: 8); return
        }
        // 浏览器里选中的就是 CLI 当前登录的账号：CLI 行已经在展示它，不重复添加
        if let identity = CodexAuth.identity(CodexAuth.Snapshot(tokens: tokens)),
           identity == CodexAuth.identity(CodexAuth.load()) {
            panelController.setUpdateMessage("该账号已是 Codex CLI 当前登录的账号", dismissAfter: 6); return
        }
        do {
            guard let account = try managedAccounts.upsert(tokens: tokens, activate: true) else {
                panelController.setUpdateMessage("无法识别该账号，请重试", dismissAfter: 8); return
            }
            invalidateSummary(account.key)
            quotaRequests.discardPending()
            summaryEpoch += 1
            // 同一身份重新登录也要让旧面板请求失效。
            if accountIdentity == account.identity { accountIdentity = nil }
            synchronizeAccount()
            refreshAfterAccountChange()
            panelController.setUpdateMessage("已添加账号", dismissAfter: 4)
        } catch ManagedAccountStore.StoreError.newerFormat {
            panelController.setUpdateMessage("账号数据来自更新版本，请升级 CodexUsage", dismissAfter: 8)
        } catch {
            panelController.setUpdateMessage("账号凭据保存失败，请重试", dismissAfter: 8)
        }
    }

    private static func loginFailureText(_ failure: AccountLogin.Failure) -> String {
        switch failure {
        case .timedOut: return "登录超时，请重试"
        case .portInUse: return "登录端口被占用，请稍后重试"
        case .browserUnavailable: return "无法打开浏览器，请重试"
        case .rejected: return "登录已取消"
        case .exchangeFailed: return "登录未完成，请重试"
        }
    }

    /// 「移除账号…」：移除托管账号的本地凭据（不做网络吊销）。移除的正是当前账号时回落 CLI。
    private func removeManagedAccount(key: String) {
        guard !visualPreview else { return }
        guard managedAccounts.remove(key: key) else {
            panelController.setUpdateMessage("移除账号失败，请重试", dismissAfter: 8)
            return
        }
        invalidateSummary(key)
        quotaRequests.discardPending()
        summaryEpoch += 1
        synchronizeAccount()
        updateUI()
        refreshAfterAccountChange()
    }

    private func refreshAfterAccountChange() {
        if refreshSchedule.isActive {
            refreshSources(.account)
        } else {
            refresh(forceFull: true)
        }
    }

    @discardableResult
    private func synchronizeAccount(auth loaded: (snapshot: CodexAuth.Snapshot?, usesAPIKey: Bool)? = nil) -> CodexAuth.Snapshot? {
        let resolved = loaded ?? activeCredentials().loaded
        authUsesAPIKey = resolved.usesAPIKey
        let current = CodexAuth.identity(resolved.snapshot)
        // 同一账号也可能在 CLI 和 App 各登录一次。切换凭据来源同样淘汰旧请求。
        let source = managedAccounts.activeSource
        guard AccountIsolation.reconcile(identity: current, current: &accountIdentity, generation: &accountGeneration,
                                         sourceChanged: source != accountSource) else {
            return resolved.snapshot
        }
        // 首次加载等明细返回再核验上次的通知，真正切换账号时立即撤回旧提醒。
        if accountGeneration > 1 || current == nil {
            panelController.tiboAlerts.updateExpiringCards(identity: nil, cards: [], now: Date())
        }
        accountSource = source
        panelController.resetQuotaHistoryAccount()
        quotaHistorySnapshot = QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: QuotaCycleCoordinator.accountKey(current) != nil, isSaved: true)
        quotaHistoryCoordinator?.activate(accountIdentity: current, generation: accountGeneration)
        AccountIsolation.clear(&usage)
        // 邮箱来自凭据本身，切换后立即显示，不必等额度接口返回
        usage.email = resolved.snapshot?.tokens.email
        fiveHourLastOK = nil; sevenDayLastOK = nil; resetCardsLastOK = nil; resetCreditsLastOK = nil; otherWindowLastOK = nil
        return resolved.snapshot
    }

    private func acceptAccountResponse(generation: Int, identity: String?,
                                       loaded: (snapshot: CodexAuth.Snapshot?, usesAPIKey: Bool)? = nil) -> Bool {
        synchronizeAccount(auth: loaded)
        return AccountIsolation.accepts(capturedGeneration: generation, currentGeneration: accountGeneration,
                                        capturedIdentity: identity, currentIdentity: accountIdentity)
    }

    /// 菜单栏图标 + 下拉菜单的统一渲染入口；面板打开时也就地重建（refreshPanelLayout 保持滚动位置、无动画闪断）
    private func updateUI() {
        renderBar()
        rebuildMenu()
    }

    @objc private func togglePanel() {
        switch panelHoverClickOutcome(isShown: panelController.isOpen,
                                      presentedByHover: panelController.presentedByHover) {
        case .present:
            openPanel(byHover: false)
        case .pin:
            // hover 打开且未固定：首次点击转常开（pin，防误关），移开鼠标不再自动收，不关闭
            panelController.pinPreview()
            panelHoverController?.cancelPending()
        case .close:
            panelController.close()
        }
    }

    /// 打开面板。hover 打开与点击打开共用「打开即最新」全路径（rebuildMenu + 刷新 + 更新检查），
    /// 仅来源标记不同；refresh/checkForUpdate 自带 preview 与节流门控，不增加请求频率。
    private func openPanel(byHover: Bool) {
        guard let button = statusItem.button else { return }
        // 丢弃未决驻留 show：点开→立刻点关且指针未离开图标时，陈旧 show 定时器会
        // 在 ~0.05s 后带 hover 标记重开面板（对齐参照实现的已知边角，关闭路径须主动取消）
        panelHoverController?.cancelPending()
        if !visualPreview {
            synchronizeAccount()
        }
        panelController.presentedByHover = byHover
        rebuildMenu(force: true)
        panelController.show(anchoredTo: button)
        if panelController.isOpen {
            refresh()
            checkForUpdate()   // 节流共享 30 分钟 interval，不增加 GitHub 请求频率
        } else {
            panelController.presentedByHover = false
        }
    }

    /// 状态栏图标的屏幕矩形（悬停几何基准，与点外关闭的 global monitor 同款换算）。
    private func statusItemButtonScreenFrame() -> NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frame.width > 0 && frame.height > 0 ? frame : nil
    }

    /// 悬停开合时序回归（--visual-preview-hover-test）：几何与指针位置全部注入固定值，
    /// 不依赖真实鼠标/屏幕。真实 tracking 事件（鼠标划过图标/面板）仍可能扰动，
    /// 测试须逐个运行、勿在菜单栏上移动鼠标。时序覆盖：驻留开 → 跨桥区保持 →
    /// 离组 0.3s 收 → hover 开后点击 pin → pin 后点击关 → 面板内点击 pin → 开关即时生效与关停。
    private func runHoverPresentationTest() {
        func fail(_ message: String) -> Never { fputs("CodexUsage hover test: FAIL \(message)\n", stderr); exit(1) }
        guard let hover = panelHoverController, hover.isEnabled else {
            fail("hover controller missing or disabled")
        }
        // 断开真实 tracking：预览图标会真的出现在菜单栏，真实光标的 enter/exit 会取消合成时序
        hover.detachTrackingForTesting()
        let iconRect = NSRect(x: 1200, y: 1055, width: 40, height: 24)
        let panelRect = NSRect(x: 1180, y: 640, width: 340, height: 400)
        hover.statusItemFrame = { iconRect }
        hover.panelFrame = { panelRect }
        func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func expectShown(_ shown: Bool, _ step: String) {
            guard panelController.isOpen == shown else {
                fail("\(step): expected shown=\(shown), actual=\(panelController.isOpen), hoverMarked=\(panelController.presentedByHover), controllerEnabled=\(hover.isEnabled)")
            }
            print("CODEX_HOVER_TEST \(step): ok")
        }
        // 固定指针位置的便捷写法
        func pointAt(_ x: CGFloat, _ y: CGFloat) { hover.pointerLocation = { NSPoint(x: x, y: y) } }

        // 起始态：启动时自动打开的面板先关掉，从关闭态起跑。
        // 直接 close 而非 togglePanel：若真实光标恰停在图标上，自动打开的面板会带
        // presentedByHover 标记，togglePanel 的 pin 语义会拒绝关闭（起始布置非断言步骤）
        if panelController.isOpen { panelController.close() }
        wait(0.3)
        expectShown(false, "initial-close")

        // 1. 图标驻留 0.2s 才打开；0.1s 不开
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.1)
        guard !panelController.isOpen else { fail("dwell 0.1s must not open") }
        wait(0.5)
        expectShown(true, "dwell-opens")
        guard panelController.presentedByHover else { fail("hover-open must mark presentedByHover") }
        guard panelController.checkHoverPresentation(masked: true) else { fail("hover email masking") }

        // 2. 图标→面板跨桥区：先排 hide 后被面板 enter 取消，保持打开
        pointAt(panelRect.midX, panelRect.midY)
        hover.iconExited()
        wait(0.05)
        hover.panelEntered()
        wait(0.6)
        expectShown(true, "icon-to-panel-keeps-open")

        // 3. 离开面板（远离）→ 0.3s 收起
        pointAt(200, 300)
        hover.panelExited()
        wait(0.15)
        guard panelController.isOpen else { fail("0.15s after leave must still be open") }
        wait(0.45)
        expectShown(false, "leave-closes")
        guard !panelController.presentedByHover else { fail("close must reset presentedByHover") }

        // 4. 重新悬停打开 → 首次点击=pin（不关闭）；pin 后离开图标不收
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.6)
        expectShown(true, "reopens-by-dwell")
        togglePanel()
        guard panelController.isOpen, !panelController.presentedByHover else { fail("first click on hover-open panel must pin") }
        print("CODEX_HOVER_TEST click-pins: ok")
        hover.iconExited()
        wait(0.6)
        expectShown(true, "pinned-survives-icon-exit")
        rebuildMenu(force: true)
        guard panelController.checkHoverPresentation(masked: true) else { fail("pin or refresh exposed email") }

        // 5. pin 后再点 → 关闭
        togglePanel()
        expectShown(false, "second-click-closes")

        // 6. 面板内点击=pin（local monitor 置位）→ 离开面板不收
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.6)
        guard panelController.isOpen, panelController.presentedByHover else { fail("reopens-by-dwell again") }
        panelController.pinPreview()
        hover.panelExited()
        wait(0.6)
        expectShown(true, "panel-click-pinned-survives-exit")
        guard panelController.checkHoverPresentation(masked: true) else { fail("panel click exposed email") }
        togglePanel()
        expectShown(false, "close-after-panel-pin")

        // 7. ⚙ 设置菜单开关：运行时即时生效（preview 不落盘，断言只验证翻转本身）
        guard panelController.verifyHoverSettingsToggleForPreview() else { fail("settings toggle") }
        print("CODEX_HOVER_TEST settings-toggle: ok")

        // 8. 关闭开关时仍处 hover 呈现的面板应收起；
        //    直接调控制器以隔离 preview 下「偏好值≠arg 启用态」的分叉
        hover.iconEntered()
        wait(0.6)
        guard panelController.isOpen, panelController.presentedByHover else { fail("reopen for disable test") }
        hover.setEnabled(false)
        wait(0.2)
        expectShown(false, "disable-while-hover-open-closes")
        hover.setEnabled(true)

        print("CodexUsage hover test: PASS")
        exit(0)
    }


    // 本次新拉到的值非 nil 才算成功、才推进 lastOK；失败时保留旧数据 + 错误行
    private func applyQuota(_ r: QuotaData) {
        let now = Date()
        let five = QuotaMerge.fiveHour(r, old: usage.fiveHour, oldLastOK: fiveHourLastOK,
                                        wasNotApplicable: usage.fiveHourNotApplicable, now: now)
        usage.fiveHour = five.0; fiveHourLastOK = five.1; usage.fiveHourNotApplicable = five.2
        (usage.sevenDay, sevenDayLastOK) = QuotaMerge.sevenDay(r, old: usage.sevenDay, oldLastOK: sevenDayLastOK, now: now)
        usage.fiveHourUnavailable = r.fiveHourUnavailable
        usage.sevenDayUnavailable = r.sevenDayUnavailable
        usage.planType = r.error == nil ? r.planType : (r.planType ?? usage.planType)
        if let count = r.resetCredits {
            usage.resetCredits = count
            resetCreditsLastOK = now
        }
        if !visualPreview, let identity = accountIdentity {
            // 离开当前账号后可立刻展示上次摘要，新的后台请求随后覆盖它。
            rememberSummary(r, key: accountSource.summaryKey, identity: identity, now: now)
        }
        usage.fiveHourError = usage.fiveHourNotApplicable ? nil : (r.fiveHour == nil ? (r.fiveHourError ?? r.error) : nil)
        usage.sevenDayError = r.sevenDay == nil ? (r.sevenDayError ?? r.error) : nil
        usage.quotaError = r.error
        usage.email = r.email ?? usage.email
        // 其它时长的窗口：成功响应才更新（失败保留旧值；账号切换时由 AccountIsolation.clear 清空）
        if r.error == nil {
            usage.otherWindow = r.otherWindow
            otherWindowLastOK = r.otherWindow == nil ? nil : now
        }
    }

    private func applyTokens(_ result: TokenScanner.Result, day: String) {
        usage.localStatus = result.sourceStatus
        usage.tokensError = result.error
        if result.error == nil && result.sourceStatus == .available { tokensLastOK = Date() }
        guard result.error == nil || result.isPartial || (usage.tokens7d == nil && result.thirty.files > 0) else { return }
        usage.localSampleDay = day
        usage.tokensToday = result.today
        usage.tokens7d = result.seven
        usage.tokens30d = result.thirty
    }

    private func applyExternal(_ result: ExternalTokenScanner.Result, day: String) {
        usage.sourceStatus = result.sourceStatus
        usage.extError = result.error
        if result.error == nil { extLastOK = Date() }
        guard result.error == nil || result.isPartial || (usage.ext7d == nil && result.thirty.total > 0) else { return }
        usage.externalSampleDay = day
        usage.externalTools = result.tools
        usage.nowledgeUnreportedCalls = result.nowledgeUnreportedCalls
        usage.nowledgeSampleDay = result.nowledgeSampleDay
        usage.extToday = result.today
        usage.ext7d = result.seven
        usage.ext30d = result.thirty
    }

    private var verifiedResetOwner: String? {
        guard !visualPreview, let identity = accountIdentity, identity.hasPrefix("account:"),
              !resetCardsStale, usage.resetCardsError == nil,
              !resetRedemptions.isInFlight(identity), resetRedemptions.state(for: identity) == .none else { return nil }
        return identity
    }

    private func applyResetCards(_ cards: [ResetCard]?, _ err: String?) {
        let r = CodexFreshness.apply(fresh: cards, failure: err,
            old: usage.resetCards, oldLastOK: resetCardsLastOK, oldError: usage.resetCardsError, now: Date())
        usage.resetCards = r.value
        resetCardsLastOK = r.lastOK
        usage.resetCardsError = r.error
        panelController.tiboAlerts.updateExpiringCards(identity: verifiedResetOwner, cards: cards ?? [], now: Date())
    }

    // Tibo 动态：304 = 内容未变但服务端确认有效（推进成功时间）；失败保留旧数据与旧成功时间。
    // 纯函数返回结果后顺序赋值（不把 usage 的多个子字段同时作 inout 实参）
    private func applyTibo(_ outcome: TiboFetchOutcome) {
        let r = TiboFreshness.apply(outcome: outcome, old: usage.tiboEvents,
            oldCheckedAt: usage.tiboCheckedAt, oldLastOK: tiboLastOK, oldError: usage.tiboError, now: Date())
        if case .fresh(_, _, let etag) = outcome { tiboETag = etag }
        usage.tiboEvents = r.value
        usage.tiboCheckedAt = r.checkedAt
        tiboLastOK = r.lastOK
        usage.tiboError = r.error
        if r.error == nil, let events = r.value {
            let now = Date()
            panelController.clearStaleTiboSnapshot(events: events, now: now)
            panelController.tiboAlerts.ingest(events, now: now)
        } else {
            panelController.tiboAlerts.expire()
        }
    }

    // 过期判定：距最后成功超过阈值即过期；有数据但 lastOK 为 nil（异常情况）也视为过期。
    // 无数据不算过期——菜单里本就显示"暂无数据"，无需再标注。
    private func isStale(_ lastOK: Date?, hasData: Bool, after: TimeInterval) -> Bool {
        CodexFreshness.isStale(lastSuccess: lastOK, hasData: hasData, now: Date(), after: after)
    }
    /// 套餐只有非 5h/7d 的额度窗口（如 Free 的 30 天）：面板、菜单栏与账号行都只展示那一个窗口
    private var showsOnlyOtherWindow: Bool {
        usage.otherWindow != nil && usage.fiveHour == nil && usage.sevenDay == nil
    }
    private var fiveHourStale: Bool {
        isStale(fiveHourLastOK, hasData: usage.fiveHour != nil, after: quotaStaleAfter)
    }
    private var sevenDayStale: Bool {
        isStale(sevenDayLastOK, hasData: usage.sevenDay != nil, after: quotaStaleAfter)
    }
    private var otherWindowStale: Bool {
        isStale(otherWindowLastOK, hasData: usage.otherWindow != nil, after: quotaStaleAfter)
    }
    private var tokensStale: Bool {
        isStale(tokensLastOK,
                hasData: usage.tokensToday != nil || usage.tokens7d != nil || usage.tokens30d != nil,
                after: tokensStaleAfter)
    }
    private var resetCardsStale: Bool {
        isStale(resetCardsLastOK, hasData: usage.resetCards != nil, after: 900)
    }
    private var tiboStale: Bool {
        isStale(tiboLastOK, hasData: usage.tiboEvents != nil, after: tiboStaleAfter)
    }
    private var extStale: Bool {
        isStale(extLastOK,
                hasData: usage.extToday != nil || usage.ext7d != nil || usage.ext30d != nil,
                after: tokensStaleAfter)
    }

    // 菜单栏显示：5H / 7D 两行堆叠（剩余口径）；额度过期时第一行前缀 ⚠
    private func attachBarAppearanceObserver() {
        statusItemAppearanceObs = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.renderBarIfThemeChanged() }
        }
    }

    private func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 外观不一致既可能是按钮粘滞，也可能是深色壁纸或双屏的正常状态。
    /// 因此只重建不缓存的动态颜色图片，让实际菜单栏绘制上下文决定颜色。
    /// 只调 renderBarImage()，不触发 status.json 写入。
    private func reconcileBarAppearance() {
        guard let button = statusItem?.button else { return }
        let appDark = isDark(NSApp.effectiveAppearance)
        let buttonDark = isDark(button.effectiveAppearance)
        if buttonDark != appDark {
            renderBarImage()
        } else {
            renderBarIfThemeChanged()
        }
    }

    /// 仅当按钮解析出的明暗主题与上次渲染快照不同时才重画（防止 setImage↔KVO 循环）
    private func renderBarIfThemeChanged() {
        guard let button = statusItem?.button else { return }
        let dark = isDark(button.effectiveAppearance)
        guard dark != barThemeDark else { return }
        renderBarImage()
    }

    /// 进度行自己刷新文本与百分比；这里只在「进行中」状态翻转时重建面板内容（按钮↔进度行），
    /// 并刷新菜单栏 toolTip。失败时面板若开着，额外给一条可重试的提示。
    private func updateProgressDidChange() {
        let active = UpdateProgressController.shared.isActive
        if active != updateProgressWasActive {
            updateProgressWasActive = active
            rebuildMenu()
            if !active, UpdateProgressController.shared.phase == .failed {
                panelController.setUpdateMessage("更新失败，详见弹窗提示", dismissAfter: 8)
            }
            renderBar()
        } else if UpdateProgressController.shared.isActive {
            // 下载进行中的百分比通知：只刷新 toolTip（含进度行文本），不重绘菜单栏图片、不重写 status.json
            statusItem.button?.toolTip = barToolTip()
        }
    }

    /// 菜单栏悬停提示：各来源最后成功时间 + 进行中的更新阶段
    private func barToolTip() -> String {
        var text = "Codex 用量"
        if let alert = panelController.tiboAlerts.bell {
            text += " · \(alert.title) · \(alert.detail)\n"
        }
        if let other = usage.otherWindow, showsOnlyOtherWindow {
            text += " · \(other.barLabel)成功 \(otherWindowLastOK.map { Fmt.time($0) } ?? "--")"
        } else {
            text += (usage.fiveHourNotApplicable ? "" : " · 5H成功 \(fiveHourLastOK.map { Fmt.time($0) } ?? "--")")
                + " · 7D成功 \(sevenDayLastOK.map { Fmt.time($0) } ?? "--")"
        }
        text += " · Token 最后成功 \(tokensLastOK.map { Fmt.time($0) } ?? "--")"
            + " · 外部最后成功 \(extLastOK.map { Fmt.time($0) } ?? "--")"
            + " · 重置卡最后成功 \(resetCardsLastOK.map { Fmt.time($0) } ?? "--")"
            + " · Tibo 最后成功 \(tiboLastOK.map { Fmt.time($0) } ?? "--")"
        if UpdateProgressController.shared.isActive {
            text += " · \(UpdateProgressController.shared.statusLine)"
        }
        return text
    }

    /// 菜单栏图片 + toolTip 渲染，不写磁盘。供外观对账定时器（每 5s）直接调用。
    /// 经 RenderedBarKey 去重：明暗、双行文案、剩余档位、单双窗或 toolTip 均未变化时直接跳过，
    /// 避免深色壁纸/双屏等外观差异场景下每 5s 空转重建 NSImage。
    /// 菜单栏的两行（单行时 line2 为 nil）：5H/7D 两行；Pro 无 5 小时窗口时只画 7D；
    /// 套餐只有其它时长窗口（如 Free 的 30 天）时只画那一行
    private func barLines(hidingElapsed: Bool = false) -> (line1: StackImage.Line, line2: StackImage.Line?) {
        let now = Date()
        func line(_ label: String, usedPercent: Double?, stale: Bool, reset: Date?) -> StackImage.Line {
            StackImage.Line.quota(label: label, usedPercent: usedPercent, stale: stale,
                                  reset: hidingElapsed ? reset : nil, now: now)
        }
        if let other = usage.otherWindow, showsOnlyOtherWindow {
            return (line(other.barLabel, usedPercent: other.usedPercent, stale: otherWindowStale, reset: other.reset), nil)
        }
        let seven = line("7D", usedPercent: usage.sevenDay?.usedPercent, stale: sevenDayStale, reset: usage.sevenDay?.reset)
        if usage.fiveHourNotApplicable { return (seven, nil) }
        let five = line("5H", usedPercent: usage.fiveHour?.usedPercent, stale: fiveHourStale, reset: usage.fiveHour?.reset)
        return (five, seven)
    }

    private func renderBarImage() {
        if PanelPreview.emberApp, let icon = NSImage(systemSymbolName: "sun.horizon.fill", accessibilityDescription: "暖光预览") {
            statusItem.button?.image = icon
            statusItem.button?.title = ""
            statusItem.button?.toolTip = "暖光预览 · 演示账号"
            statusItem.button?.setAccessibilityLabel("CodexUsage 暖光预览")
            return
        }
        let (line1, line2) = barLines(hidingElapsed: true)
        let barAppearance = statusItem.button?.effectiveAppearance ?? NSApp.effectiveAppearance
        let dark = isDark(barAppearance)
        let appDark = isDark(NSApp.effectiveAppearance)
        let toolTip = barToolTip()
        let key = RenderedBarKey(
            dark: dark,
            appDark: appDark,
            line1Label: line1.label,
            line1Value: line1.value,
            line2Label: line2?.label ?? "",
            line2Value: line2?.value ?? "",
            remaining5h: line1.remaining,
            remaining7d: line2?.remaining,
            singleWindow: line2 == nil,
            bell: panelController.tiboAlerts.bell != nil,
            toolTip: toolTip
        )
        guard key != lastRenderedBarKey else { return }
        lastRenderedBarKey = key
        barThemeDark = dark
        statusItem.button?.image = StackImage.make(line1: line1, line2: line2, bell: key.bell)
        let barSummary = [line1, line2].compactMap { $0 }.map { "\($0.label) \($0.value)" }.joined(separator: "，")
        statusItem.button?.setAccessibilityLabel("Codex 用量，" + barSummary + (key.bell ? "，Tibo 有未读动态" : ""))
        statusItem.button?.title = ""
        // toolTip 显示最后成功时间而非渲染时间：断网时能直接看出数据有多旧
        statusItem.button?.toolTip = toolTip
    }

    /// 完整渲染：图片 + toolTip + 写 status.json（内容去重，不变则跳过磁盘写）。
    /// 数据刷新路径（updateUI）调用此函数；外观对账路径只调 renderBarImage()。
    private func renderBar() {
        renderBarImage()
        guard !visualPreview else { return }
        let (line1, line2) = barLines()
        writeStatus(line1: "\(line1.label) \(line1.value)", line2: line2.map { "\($0.label) \($0.value)" } ?? "")
    }

    // 自诊断：把渲染内容写到本地，便于排查（绝不写任何凭证值）
    private func writeStatus(line1: String, line2: String) {
        func iso(_ d: Date?) -> String { Fmt.isoStamp(d) }
        let cardsNow = CodexFreshness.availableCards(usage.resetCards ?? [], now: Date())
        let info: [String: Any] = [
            "line1": line1,
            "line2": line2,
            "planType": usage.planType ?? "",
            "fiveHourRemaining": Fmt.remainingInt(usage.fiveHour),
            "sevenDayRemaining": Fmt.remainingInt(usage.sevenDay),
            "fiveHourReset": usage.fiveHour?.reset.map { Fmt.dayTime($0) } ?? "",
            "sevenDayReset": usage.sevenDay?.reset.map { Fmt.dayTime($0) } ?? "",
            "otherWindowLabel": usage.otherWindow?.barLabel ?? "",
            "otherWindowRemaining": usage.otherWindow.flatMap { Fmt.remaining($0.usedPercent) } ?? -1,
            "otherWindowReset": usage.otherWindow?.reset.map { Fmt.dayTime($0) } ?? "",
            "resetCredits": usage.resetCredits ?? -1,
            "resetCards": cardsNow.map { iso($0.expires) },
            "resetCardsError": usage.resetCardsError ?? "",
            "tiboLines": TiboDisplay.rows(usage.tiboEvents ?? [], now: Date()).map { $0.text },
            "tiboCheckedAt": iso(usage.tiboCheckedAt),
            "tiboLastSuccess": iso(tiboLastOK),
            "tiboStale": tiboStale,
            "tiboError": usage.tiboError ?? "",
            "quotaLastSuccess": ["fiveHour": iso(fiveHourLastOK), "sevenDay": iso(sevenDayLastOK), "other": iso(otherWindowLastOK)],
            "otherWindowStale": otherWindowStale,
            "tokensLastSuccess": iso(tokensLastOK),
            "externalTokensToday": Fmt.tokensAbbr(usage.today(on: LocalScanDay.key(Date())).external?.total),
            "externalTokens7d": Fmt.tokensAbbr(usage.ext7d?.total),
            "externalTokens30d": Fmt.tokensAbbr(usage.ext30d?.total),
            "externalTokensLastSuccess": iso(extLastOK),
            "externalTokensStale": extStale,
            "externalTokensError": usage.extError ?? "",
            "resetCardsLastSuccess": iso(resetCardsLastOK),
            "resetCardsStale": resetCardsStale,
            "fiveHourStale": usage.fiveHourNotApplicable ? false : fiveHourStale,
            "fiveHourNotApplicable": usage.fiveHourNotApplicable,
            "sevenDayStale": sevenDayStale,
            "tokensStale": tokensStale,
            "fiveHourError": usage.fiveHourError ?? "",
            "sevenDayError": usage.sevenDayError ?? "",
            "quotaError": usage.quotaError ?? "",
            "tokensError": usage.tokensError ?? "",
            "lastAttemptAt": iso(lastAttemptAt),
            // 当前显示的账号来源：cli = 跟随 ~/.codex/auth.json，managed = App 内登录的托管账号（不含身份与凭据）
            "accountSource": managedAccounts.activeSource == .cli ? "cli" : "managed",
            "version": BuildInfo.version,
            "updateAvailable": UpdateChecker.shared.available
        ]
        statusWriter.submit(info)
    }

    // 下拉面板（八张卡片自上而下，见 AGENTS.md 与 docs/project/11-usage-insights-prd.md）：
    // typed model 与网络/扫描数据在同一渲染入口组装；面板关闭时延迟构建至 openPanel(byHover:) 展开前。
    private func rebuildMenu(force: Bool = false) {
        if !visualPreview && !force && !panelController.isOpen { return }
        func notice(_ text: String, _ level: UsagePanelModel.NoticeLevel = .info) -> UsagePanelModel.Notice {
            UsagePanelModel.Notice(text: text, level: level)
        }

        var updateItem: NSMenuItem?
        let showPreviewUpdate = visualPreview && CommandLine.arguments.contains("--visual-preview-update")
        if UpdateChecker.shared.available || showPreviewUpdate {
            let item = NSMenuItem(title: "⬆ 新版本可用，点击更新", action: #selector(onUpdateApp), keyEquivalent: "")
            item.target = self
            updateItem = item
        }

        let quotaNow = Date()
        // 页脚和额度卡共用同一条错误提示。
        func quota(_ label: String, _ window: QuotaWindow?, last: Date?, stale: Bool,
                   error: String?, unavailable: Bool = false, kind: QuotaPace? = nil) -> (UsagePanelModel.Quota, String?) {
            var resetText = "暂无数据"
            if let window = window {
                resetText = QuotaOverview.resetText(window.reset, now: quotaNow)
            }
            var notices: [UsagePanelModel.Notice] = []
            var errorLine: String?
            if stale {
                var text = "⚠ 已过期"
                if let last = last { text += " · 最后成功 \(Fmt.dayTime(last))" }
                notices.append(notice(text, .warning))
                errorLine = text
            }
            if let error = error {
                var text = unavailable ? error : "刷新失败：\(error)"
                if !stale, let last = last { text += " · 最后成功 \(Fmt.dayTime(last))" }
                notices.append(notice(text, unavailable ? .info : .error))
                errorLine = notices.map(\.text).joined(separator: "\n")
            }
            return (UsagePanelModel.Quota(title: label, resetText: resetText,
                remaining: Fmt.remaining(window?.usedPercent), notices: notices,
                pace: kind?.fraction(reset: window?.reset, now: quotaNow, fresh: !stale && error == nil),
                resetPresentation: QuotaOverview.resetPresentation(window?.reset, now: quotaNow,
                                                                  fresh: !stale && error == nil),
                allowance: kind?.allowance(usedPercent: window?.usedPercent), kind: kind), errorLine)
        }
        var quotas: [UsagePanelModel.Quota] = []
        let primary: (UsagePanelModel.Quota, String?)
        if let other = usage.otherWindow, showsOnlyOtherWindow {
            primary = quota(other.title, QuotaWindow(usedPercent: other.usedPercent, reset: other.reset),
                            last: otherWindowLastOK, stale: otherWindowStale, error: usage.quotaError)
        } else {
            if !usage.fiveHourNotApplicable {
                quotas.append(quota("5 小时窗口", usage.fiveHour, last: fiveHourLastOK, stale: fiveHourStale,
                                    error: usage.fiveHourError, unavailable: usage.fiveHourUnavailable, kind: .fiveHour).0)
            }
            primary = quota("7 天窗口", usage.sevenDay, last: sevenDayLastOK, stale: sevenDayStale,
                            error: usage.sevenDayError, unavailable: usage.sevenDayUnavailable, kind: .sevenDay)
        }
        quotas.append(primary.0)

        let recentCount = CodexFreshness.isStale(lastSuccess: resetCreditsLastOK, hasData: true,
            now: quotaNow, after: quotaStaleAfter) ? nil : usage.resetCredits
        var resetSection: UsagePanelModel.ResetSection?
        if let storedCards = usage.resetCards {
            let cards = CodexFreshness.availableCards(storedCards, now: quotaNow)
            let rows = cards.map { card in
                let hint = ResetExpiryHint(remaining: card.expires.timeIntervalSince(quotaNow))
                return UsagePanelModel.ResetRow(name: card.name,
                    expires: Fmt.expires(card.expires, compact: hint != nil),
                    warning: hint != nil, expiryHint: card.usable ? hint : nil)
            }
            resetSection = UsagePanelModel.ResetSection(
                count: cards.isEmpty ? nil : cards.count,
                emptyText: cards.isEmpty ? "暂无可用" : nil,
                rows: rows, notices: [])
        } else if let error = usage.resetCardsError {
            if let count = recentCount, count > 0 {
                resetSection = UsagePanelModel.ResetSection(count: count, emptyText: nil,
                    rows: [], notices: [notice("明细获取失败：\(error)", .error)])
            } else {
                let short = error.count > 60 ? String(error.prefix(60)) + "…" : error
                resetSection = UsagePanelModel.ResetSection(count: nil, emptyText: nil, rows: [],
                    notices: [notice("重置卡获取失败：\(short)", .error)])
            }
        }
        let resetIdentity = accountIdentity
        let resetState: ResetRedemptionStore.State = visualPreview ? .none :
            resetIdentity.map { resetRedemptions.state(for: $0) } ?? .none
        let resetInFlight = resetIdentity.map { resetRedemptions.isInFlight($0) } ?? false
        if resetSection == nil && resetState != .none {
            resetSection = UsagePanelModel.ResetSection(count: nil, emptyText: nil, rows: [], notices: [])
        }
        if resetSection != nil {
            switch resetState {
            case .blocked:
                resetSection?.hasUnresolvedRedemption = true
                resetSection?.notices.append(notice("待核对的用卡记录无法读取，请勿再次使用重置卡。", .warning))
            case .pending(let pending):
                resetSection?.hasUnresolvedRedemption = true
                if resetInFlight {
                    resetSection?.useTitle = "处理中…"
                } else {
                    resetSection?.useTitle = pending.confirmed == nil ? "核对上次使用" : "恢复用卡记录"
                    resetSection?.useEnabled = !visualPreview
                    let text = pending.confirmed == nil ? "上次结果未知，重试可能消耗一张卡。" : "用卡结果已确认，恢复记录不会消耗新卡。"
                    resetSection?.notices.append(notice(text, .warning))
                }
            case .none:
                if let cards = usage.resetCards,
                   cards.contains(where: \.canRedeemNow) {
                    resetSection?.useTitle = resetInFlight ? "使用中…" : "使用重置卡"
                    resetSection?.useEnabled = !resetInFlight && !resetCardsStale
                        && usage.resetCardsError == nil && (visualPreview || accountIdentity?.hasPrefix("account:") == true)
                }
            }
            if resetCardsStale {
                resetSection?.notices.append(notice(
                    "⚠ 已过期 · 最后成功 \(resetCardsLastOK.map { Fmt.dayTime($0) } ?? "--")", .warning))
            }
            if let error = usage.resetCardsError, usage.resetCards != nil {
                let suffix = resetCardsStale ? "" : resetCardsLastOK.map { " · 最后成功 \(Fmt.dayTime($0))" } ?? ""
                resetSection?.notices.append(notice("重置卡刷新失败：\(error)\(suffix)", .error))
            }
        }

        let liveCount: Int?
        if resetInFlight || resetState != .none {
            liveCount = nil
        } else if usage.resetCards != nil, !resetCardsStale, usage.resetCardsError == nil {
            liveCount = resetSection?.rows.count
        } else {
            liveCount = recentCount
        }
        // 只有 CLI 时无需组装账号菜单、解码身份或查找同名工作区。预览只用夹具。
        let managedCount = visualPreview ? (previewAccountRows ?? []).filter {
            if case .managed = $0.source { return true }; return false
        }.count : managedAccounts.knownAccountCount
        let accountRows = managedCount == 0 ? [] : accountRowsForMenu()
        let overview = QuotaOverview.build(rows: accountRows, live: quotas,
                                          liveCount: liveCount, now: quotaNow) { source in
            guard !self.visualPreview else { return false }
            let identity: String?
            switch source {
            case .cli: identity = CodexAuth.identity(self.cliCredentials?.snapshot)
            case .managed(let key): identity = self.managedAccounts.account(key: key)?.identity
            }
            guard let identity else { return true }
            return self.resetRedemptions.isInFlight(identity) || self.resetRedemptions.state(for: identity) != .none
        }
        resetSection?.accountTitle = overview.first(where: { $0.isCurrent })?.title

        var tiboSection: UsagePanelModel.TiboSection?
        if let events = usage.tiboEvents {
            let now = Date()
            var display = TiboDisplay.rows(events, now: now)
            // 卡片只摘要一条预告，但每条未读预告都必须能定位到自己的原帖。
            let mainKey = display.first(where: { !$0.confirmed })?.event?.alertKey
            for event in events where event.status == "announced" && event.alertKey != mainKey {
                guard panelController.tiboAlerts.unread.contains(where: { $0.matches(event) }),
                      let extra = TiboDisplay.rows([event], now: now).first, extra.event != nil else { continue }
                display.append(extra)
            }
            let rows = display.map { row -> UsagePanelModel.TiboRow in
                let key = row.event.flatMap { event in
                    panelController.tiboAlerts.unread.first { $0.matches(event) }?.key
                }
                let item = Fmt.webURL(row.link).map { url in
                    let link = NSMenuItem(title: row.text, action: #selector(openLink(_:)), keyEquivalent: "")
                    link.target = self
                    link.representedObject = url
                    link.identifier = key.map { NSUserInterfaceItemIdentifier($0) }
                    return link
                }
                return UsagePanelModel.TiboRow(text: row.text, confirmed: row.confirmed, item: item, unreadKey: key,
                                               eventKey: row.event?.alertKey, isCredit: row.event?.type == "reset_credit",
                                               audience: row.event?.audience)
            }
            tiboSection = UsagePanelModel.TiboSection(rows: rows, notices: [])
        } else if let error = usage.tiboError {
            let short = error.count > 60 ? String(error.prefix(60)) + "…" : error
            tiboSection = UsagePanelModel.TiboSection(rows: [],
                notices: [notice("Tibo 重置动态获取失败：\(short)", .error)])
        }
        if tiboSection != nil {
            tiboSection?.confirmation = panelController.tiboAlerts.unread.first { !$0.isProminent }
            if tiboStale {
                tiboSection?.notices.append(notice(
                    "⚠ 已过期 · 最后成功 \(tiboLastOK.map { Fmt.dayTime($0) } ?? "--")", .warning))
            }
            if let error = usage.tiboError, usage.tiboEvents != nil {
                let suffix = tiboStale ? "" : tiboLastOK.map { " · 最后成功 \(Fmt.dayTime($0))" } ?? ""
                tiboSection?.notices.append(notice("Tibo 刷新失败：\(error)\(suffix)", .error))
            }
        }

        func bucket(_ summary: String, _ detail: String,
                    total: Double?, input: Double?, output: Double?,
                    models: [String: ModelTokenUsage]? = nil) -> UsagePanelModel.TokenBucket {
            let modelRows = TokenModelList.visible(models ?? [:]).map {
                UsagePanelModel.TokenModel(name: $0.name, total: Fmt.tokensAbbr($0.stats.total),
                    input: Fmt.tokensAbbr($0.stats.input), output: Fmt.tokensAbbr($0.stats.output))
            }
            return UsagePanelModel.TokenBucket(summaryLabel: summary, detailLabel: detail,
                total: Fmt.tokensAbbr(total), input: Fmt.tokensAbbr(input),
                output: Fmt.tokensAbbr(output), models: modelRows, hasData: total != nil)
        }
        func merged(_ label: String, _ local: TokenScanner.Stats?, _ external: ExternalTokenScanner.Stats?) -> UsagePanelModel.TokenBucket {
            guard let totals = LocalUsageMerge.combine(local, external) else { return bucket(label, label, total: nil, input: nil, output: nil) }
            return bucket(label, label, total: totals.total, input: totals.input, output: totals.output, models: totals.models)
        }
        // 模型响应 / 缓存命中两卡：同一次 token_usage_record 扫描的 runs 快照（usage.tokens* 携带）
        func emptyRunBucket(_ label: String) -> UsagePanelModel.TokenBucket {
            UsagePanelModel.TokenBucket(summaryLabel: label, detailLabel: label,
                total: "--", input: "--", output: "--", models: [], hasData: false)
        }
        func emptyReadBucket(_ label: String) -> UsagePanelModel.TokenBucket {
            UsagePanelModel.TokenBucket(summaryLabel: label, detailLabel: label,
                total: "--", input: "--", output: "--", models: [], hasData: true)
        }
        // 响应卡：total=全模型加权 tok/s、input=中位耗时、output=请求数；模型行按 SUM(output) 降序
        func responseBucket(_ label: String, _ runs: [String: ModelRunStats]?) -> UsagePanelModel.TokenBucket {
            guard let runs = runs else { return emptyRunBucket(label) }
            let rows = runs.sorted { lhs, rhs in
                lhs.value.sumOutput != rhs.value.sumOutput ? lhs.value.sumOutput > rhs.value.sumOutput : lhs.key < rhs.key
            }.map {
                UsagePanelModel.TokenModel(name: $0.key, total: Fmt.runTps($0.value),
                    input: Fmt.runMedian($0.value), output: Fmt.runRequests($0.value))
            }
            let combined = ModelRunStats.combine(runs)
            guard combined.requests > 0 else { return emptyReadBucket(label) }
            return UsagePanelModel.TokenBucket(summaryLabel: label, detailLabel: label,
                total: Fmt.runTps(combined), input: Fmt.runMedian(combined), output: Fmt.runRequests(combined),
                models: rows, hasData: true)
        }
        // 缓存卡：total=整体命中率（周期汇总行本身）、input=输入量、output=请求数；模型行按 SUM(input) 降序
        func cacheBucket(_ label: String, _ runs: [String: ModelRunStats]?) -> UsagePanelModel.TokenBucket {
            guard let runs = runs else { return emptyRunBucket(label) }
            let rows = runs.sorted { lhs, rhs in
                lhs.value.sumInput != rhs.value.sumInput ? lhs.value.sumInput > rhs.value.sumInput : lhs.key < rhs.key
            }.map {
                UsagePanelModel.TokenModel(name: $0.key, total: Fmt.runHitRate($0.value),
                    input: Fmt.tokensAbbr($0.value.sumInput), output: Fmt.runRequests($0.value))
            }
            let combined = ModelRunStats.combine(runs)
            guard combined.requests > 0 else { return emptyReadBucket(label) }
            return UsagePanelModel.TokenBucket(summaryLabel: label, detailLabel: label,
                total: Fmt.runHitRate(combined), input: Fmt.tokensAbbr(combined.sumInput),
                output: Fmt.runRequests(combined), models: rows, hasData: true, cacheHitRate: combined.cacheHitRate)
        }
        let dayKey = LocalScanDay.key(quotaNow)
        let today = usage.today(on: dayKey)
        let trend = usage.localTrend?.sampleDay == dayKey && today.complete ? usage.localTrend : nil
        let todayBucket = today.complete ? merged("今天", today.local, today.external)
                                         : bucket("今天", "今天", total: nil, input: nil, output: nil)
        let codexBuckets = [todayBucket,
            merged("近 7 天", usage.tokens7d, usage.ext7d), merged("近 30 天", usage.tokens30d, usage.ext30d)]
        var codexNotices: [UsagePanelModel.Notice] = []
        let hasUsage = codexBuckets.contains(where: { $0.hasData })
        if !hasUsage && usage.tokensError == nil && usage.extError == nil {
            codexNotices.append(notice("暂无数据"))
        }
        if tokensStale {
            codexNotices.append(notice(
                "⚠ 本机用量已过期 · 最后成功 \(tokensLastOK.map { Fmt.dayTime($0) } ?? "--")", .warning))
        }
        if let error = usage.tokensError {
            codexNotices.append(notice("Codex用量统计失败：\(error)", .error))
        }
        if let error = usage.extError { codexNotices.append(notice("部分数据 · 外部统计失败：\(error)", .error)) }
        else if usage.sourceStatus.values.contains(.failed) {
            let failed = usage.sourceStatus.compactMap { $0.value == .failed ? $0.key : nil }.sorted()
            codexNotices.append(notice("部分数据 · " + failed.joined(separator: "、") + " 读取失败", .error))
        } else if (hasUsage && !today.complete)
                    || usage.sourceStatus.contains(where: { name, status in
                        status == .absent && (usage.externalTools[name]?.contains(where: { $0.total > 0 }) ?? false)
                    }) {
            codexNotices.append(notice("部分数据 · 有来源尚未读取", .warning))
        }
        let codexSection = UsagePanelModel.TokenSection(title: PanelCardID.tokens.title, accent: .codex,
            buckets: codexBuckets, notices: codexNotices)
        // 两卡数据与用量情况同源同窗（token_usage_record 管线），不叠加独立刷新提示
        let responseSection = UsagePanelModel.TokenSection(
            title: PanelCardID.response.title, accent: .response,
            buckets: [responseBucket("今天", today.local?.runs),
                      responseBucket("近 7 天", usage.tokens7d?.runs),
                      responseBucket("近 30 天", usage.tokens30d?.runs)],
            notices: [], columnTitles: ["模型", "tok/s", "耗时", "请求"],
            note: UsagePanelModel.responseMetricNote)
        let cacheSection = UsagePanelModel.TokenSection(
            title: PanelCardID.cache.title, accent: .cache,
            buckets: [cacheBucket("今天", today.local?.runs),
                      cacheBucket("近 7 天", usage.tokens7d?.runs),
                      cacheBucket("近 30 天", usage.tokens30d?.runs)],
            notices: [], columnTitles: ["模型", "命中", "输入", "请求"])

        var globalNotices: [UsagePanelModel.Notice] = []
        if let error = usage.quotaError {
            globalNotices.append(notice("额度错误：\(error)", .error))
        }

        let refreshItem = NSMenuItem(title: "数据刷新", action: #selector(onRefresh), keyEquivalent: "r")
        refreshItem.target = self
        let loginItem = NSMenuItem(title: "开机自启", action: #selector(onToggleLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = visualPreview ? .on : (isLoginItemEnabled() ? .on : .off)

        // 胶囊内只显示短版本号（去 -dirty/-g<hash> 等尾巴）
        let displayVersion = BuildInfo.version.split(separator: "-").first.map(String.init) ?? BuildInfo.version
        // 切换账号时先清空额度，再用新账号实时额度匹配。设备和外部工具合计不参与。
        let selectedSource = visualPreview ? (accountRows.first(where: { $0.isCurrent })?.source ?? .cli) : accountSource
        let accountEstimate = AccountTodayEstimate.resolve(
            usage: usage, source: selectedSource, managedCount: managedCount, rows: accountRows,
            quotaAt: sevenDayLastOK, scannedAt: tokensLastOK, now: quotaNow) { window in
                if self.visualPreview { return [window] }
                guard self.accountSource == self.managedAccounts.activeSource,
                      let owner = QuotaCycleCoordinator.accountKey(self.accountIdentity) else { return [] }
                return self.accountWindowOwners.windows(for: owner, current: window, now: quotaNow)
            }
        let codexPeriods = [today.local, usage.tokens7d, usage.tokens30d]
        let sources = ["Proma", "Claude Code", "Hermes", NowledgeUsageReader.name]
        let model = UsagePanelModel(
            updateItem: updateItem,
            title: TiboPreview.enabled ? "Codex 用量 · 模拟" : "Codex 用量", plan: (!visualPreview && authUsesAPIKey) ? "API Key" : (usage.planType ?? "Unknown"),
            email: usage.email,
            quotas: quotas,
            quotaAccounts: overview,
            resetCards: resetSection,
            tibo: tiboSection,
            tiboBanner: panelController.tiboAlerts.banner,
            codexTokens: codexSection, localTrend: trend,
            responseSection: responseSection,
            cacheSection: cacheSection,
            official: usage.official, officialError: usage.officialError,
            quotaHistory: quotaHistorySnapshot,
            quotaHistoryAvailable: (visualPreview && !CommandLine.arguments.contains("--visual-preview-quota-history-unstable")) || QuotaCycleCoordinator.accountKey(accountIdentity) != nil,
            otherWindowOnly: showsOnlyOtherWindow,
            accountEstimate: accountEstimate,
            tools: codexPeriods.enumerated().map { period, codex in
                var rows: [UsagePanelModel.ToolEntry] = []
                if let value = codex { rows.append(.init(name: "Codex", total: value.total, input: value.input, output: value.output, status: usage.tokensError == nil ? .available : .failed)) }
                else if usage.tokensError != nil { rows.append(.init(name: "Codex", total: nil, input: nil, output: nil, status: .failed)) }
                for name in sources {
                    let mem = name == NowledgeUsageReader.name
                    let dayMatches = today.externalDayMatches && (!mem || usage.nowledgeSampleDay == usage.externalSampleDay)
                    if let values = usage.externalTools[name], values.count == 3, period != 0 || dayMatches {
                        let value = values[period]
                        let missing = mem && usage.nowledgeUnreportedCalls?.count == 3 ? usage.nowledgeUnreportedCalls?[period] : nil
                        rows.append(.init(name: name, total: value.total, input: value.input, output: value.output,
                                          status: usage.sourceStatus[name] ?? .pending, missingCalls: missing ?? 0))
                    } else if usage.sourceStatus[name] == .failed { rows.append(.init(name: name, total: nil, input: nil, output: nil, status: .failed)) }
                }
                // Swift 稳定排序，同用量时保持上面的工具顺序。
                return rows.sorted { ($0.total ?? -1) > ($1.total ?? -1) }
            },
            notices: globalNotices,
            version: displayVersion,
            refreshItem: refreshItem,
            loginItem: loginItem,
            quotaLastOKText: (sevenDayLastOK ?? otherWindowLastOK).map { Fmt.time($0) } ?? "",
            quotaErrorLine: primary.1,
            refreshInFlight: manualRefreshInFlight)
        panelController.update(model: model)
    }

    private func saveConfirmedReset(_ request: ResetRedemptionStore.Pending, flightID: UUID,
                                    confirmed: ResetRedemptionStore.Confirmed, confirmedAt: Date, generation: Int) {
        let status: QuotaRedemptionStatus
        switch confirmed {
        case .reset: status = .reset
        case .alreadyRedeemed: status = .alreadyRedeemed
        case .nothingToReset: status = .nothingToReset
        case .noCredit: status = .noCredit
        }
        let evidence = QuotaRedemptionEvidence(operationHash: QuotaCycleCoordinator.operationHash(request.key),
            originalRequestedAt: request.createdAt, responseAt: confirmedAt, status: status,
            baselineCycleID: request.baselineCycleID)
        let finish: (Bool) -> Void = { [weak self] saved in
            guard let self = self,
                  self.resetRedemptions.finish(request, flightID: flightID, historySaved: saved) else { return }
            if self.accountIdentity == request.identity {
                // 常规写入成功时保留服务端结果提示，尤其是无可重置窗口、卡片不可用。
                if !saved {
                    self.panelController.setUpdateMessage("用卡记录保存失败，请恢复记录。不会消耗新卡", dismissAfter: 15)
                } else if request.confirmed != nil {
                    self.panelController.setUpdateMessage("用卡记录已恢复", dismissAfter: 5)
                }
            }
            self.rebuildMenu()
        }
        if let coordinator = quotaHistoryCoordinator, QuotaCycleCoordinator.accountKey(request.identity) != nil {
            coordinator.recordRedemption(evidence, identity: request.identity, generation: generation, completion: finish)
        } else {
            // History is unavailable for this identity; there is no partition to write.
            finish(true)
        }
    }

    // 确认框前后都要重新检查可用性，期间卡片可能过期或刷新。
    private func nextResetCard() -> (card: ResetCard, count: Int)? {
        guard !resetCardsStale, usage.resetCardsError == nil, let cards = usage.resetCards else { return nil }
        let eligible = cards.filter(\.canRedeemNow)
        guard let card = eligible.min(by: { $0.expires < $1.expires }) else { return nil }
        return (card, eligible.count)
    }

    private func beginUseReset() {
        guard !visualPreview else {
            panelController.setUpdateMessage("演示模式，不会使用重置卡", dismissAfter: 4)
            return
        }
        let initialLoaded = activeCredentials().loaded
        guard let initialAuth = synchronizeAccount(auth: initialLoaded),
              let identity = CodexAuth.identity(initialAuth), identity == accountIdentity,
              identity.hasPrefix("account:"), !resetRedemptions.isInFlight(identity) else {
            panelController.setUpdateMessage("无法确认当前账户或正在处理用卡请求", dismissAfter: 5); return
        }
        let initialGeneration = accountGeneration
        let oldState = resetRedemptions.state(for: identity)
        let pending: ResetRedemptionStore.Pending
        let isRetry: Bool
        let detail: String
        switch oldState {
        case .blocked:
            panelController.setUpdateMessage("待核对的用卡记录无法读取，请勿再次使用重置卡", dismissAfter: 7); return
        case .pending(let old):
            pending = old; isRetry = true
            detail = old.confirmed == nil ? "上次使用结果未知。将使用原请求重试；如果上次未成功，此次可能消耗一张卡。" : "用卡结果已确认，将恢复周期记录，不会再次发送用卡请求或消耗新卡。"
        case .none:
            guard let (card, count) = nextResetCard(), let id = card.id, !id.isEmpty else { return }
            pending = ResetRedemptionStore.Pending(identity: identity, cardID: id, key: UUID().uuidString,
                createdAt: Date(), baselineCycleID: quotaHistorySnapshot.state.current?.id)
            isRetry = false
            detail = "剩余 \(count) 张，优先使用 \(Fmt.expires(card.expires)) 到期的卡。\n使用后立即重置对应额度，操作不可撤销。"
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        let owner = accountRowsForMenu().first(where: { $0.isCurrent })?.title
            ?? initialAuth.tokens.email ?? AccountSwitcherRows.accountTitle(initialAuth.tokens.accountID)
        alert.informativeText = "账号：\(owner)\n\(detail)"
        alert.alertStyle = .warning
        if pending.confirmed != nil {
            alert.messageText = "恢复用卡记录？"
            alert.addButton(withTitle: "恢复")
        } else if isRetry {
            alert.messageText = "核对上次用卡结果？"
            alert.addButton(withTitle: "核对")
        } else {
            alert.messageText = "使用一张重置卡？"
            alert.addButton(withTitle: "使用")
        }
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // Modal event processing can switch accounts, refresh cards or start another request.
        let postModalLoaded = activeCredentials().loaded
        guard let freshAuth = postModalLoaded.snapshot, CodexAuth.identity(freshAuth) == identity,
              accountIdentity == identity, accountGeneration == initialGeneration,
              !resetRedemptions.isInFlight(identity), resetRedemptions.state(for: identity) == oldState else {
            synchronizeAccount(auth: postModalLoaded); updateUI(); return
        }
        if !isRetry {
            guard nextResetCard()?.card.id == pending.cardID else {
                panelController.setUpdateMessage("重置卡状态已变化，请重新确认", dismissAfter: 5); updateUI(); return
            }
        }
        let request = isRetry ? pending : ResetRedemptionStore.Pending(
            identity: identity, cardID: pending.cardID, key: pending.key, createdAt: Date(),
            baselineCycleID: quotaHistorySnapshot.state.current?.id)
        let flightID = UUID()
        guard resetRedemptions.start(request, flightID: flightID) else {
            panelController.setUpdateMessage("无法保存或核对用卡记录，请稍后重试", dismissAfter: 7); rebuildMenu(); return
        }
        let now = Date()
        panelController.tiboAlerts.updateExpiringCards(identity: nil, cards: [], now: now)
        let operationHash = QuotaCycleCoordinator.operationHash(request.key)
        let operationGeneration = accountGeneration
        if !isRetry {
            quotaHistoryCoordinator?.recordRedemption(QuotaRedemptionEvidence(operationHash: operationHash,
                originalRequestedAt: request.createdAt, responseAt: now, status: .requested,
                baselineCycleID: request.baselineCycleID), identity: identity, generation: operationGeneration)
        }
        rebuildMenu()
        if let confirmed = request.confirmed, let confirmedAt = request.confirmedAt {
            saveConfirmedReset(request, flightID: flightID, confirmed: confirmed,
                               confirmedAt: confirmedAt, generation: operationGeneration)
            return
        }
        Fetcher.useResetCard(auth: freshAuth, cardID: request.cardID, key: request.key) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let confirmed: ResetRedemptionStore.Confirmed?
                switch result {
                case .success: confirmed = .reset
                case .alreadyRedeemed: confirmed = .alreadyRedeemed
                case .nothingToReset: confirmed = .nothingToReset
                case .noCredit: confirmed = .noCredit
                case .unknown: confirmed = nil
                }
                let responseAt = Date()
                var resultSaveFailed = false
                if let confirmed = confirmed {
                    if self.resetRedemptions.recordResult(request, flightID: flightID, result: confirmed, at: responseAt) {
                        self.saveConfirmedReset(request, flightID: flightID, confirmed: confirmed,
                                                confirmedAt: responseAt, generation: operationGeneration)
                    } else {
                        guard self.resetRedemptions.finish(request, flightID: flightID, historySaved: false) else { return }
                        resultSaveFailed = true
                    }
                } else {
                    guard self.resetRedemptions.finish(request, flightID: flightID, historySaved: false) else { return }
                    self.quotaHistoryCoordinator?.recordRedemption(QuotaRedemptionEvidence(operationHash: operationHash,
                        originalRequestedAt: request.createdAt, responseAt: responseAt, status: .unknown,
                        baselineCycleID: request.baselineCycleID), identity: identity, generation: operationGeneration)
                }
                let message: String
                switch result {
                case .success, .alreadyRedeemed: message = "重置卡已使用，正在刷新额度"
                case .nothingToReset: message = "当前没有可重置的额度窗口"
                case .noCredit: message = "该重置卡已不可用，请核对卡数"
                case .unknown: message = "使用结果未知，请核对上次使用；不要重复发起新请求"
                }
                // 失效同一身份的所有来源。CLI 如果已换到其他账号，保留新账号的请求。
                self.synchronizeAccount()
                let matchesCLI = CodexAuth.identity(self.cliCredentials?.snapshot) == identity
                if matchesCLI {
                    self.invalidateSummary(AccountSource.cli.summaryKey)
                }
                let managedKey = ManagedAccountStore.key(forIdentity: identity)
                if self.managedAccounts.account(key: managedKey)?.identity == identity {
                    self.invalidateSummary(managedKey)
                }
                guard self.accountIdentity == identity else {
                    self.rebuildMenu()
                    self.scheduleBackgroundSummaries(only: matchesCLI ? AccountSource.cli.summaryKey : managedKey)
                    return
                }
                self.accountGeneration += 1 // Discard card/quota reads started before redemption finished.
                let refreshGeneration = self.accountGeneration
                self.quotaHistoryCoordinator?.activate(accountIdentity: identity, generation: refreshGeneration)
                self.usage.resetCards = nil
                self.usage.resetCredits = nil
                self.resetCreditsLastOK = nil
                self.resetCardsLastOK = nil
                self.panelController.setUpdateMessage(resultSaveFailed ? "用卡结果保存失败，请恢复记录；不会消耗新卡" : message,
                    dismissAfter: result == .unknown || resultSaveFailed ? 15 : 6)
                self.updateUI()
                self.refreshSources(.afterReset)
                if result.acknowledgesRedemption {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        guard let self = self, self.accountIdentity == identity,
                              self.accountGeneration == refreshGeneration else { return }
                        self.invalidateSummary(self.managedAccounts.activeSource.summaryKey)
                        self.refreshSources(.afterReset)
                    }
                }
            }
        }
    }

    @objc private func onRefresh() {
        guard !manualRefreshInFlight else { return }
        refresh(manual: true)
    }

    // 更新检查完成后无条件重建菜单：横幅出现/消失都靠它自愈（刷新周期 ≤10s 也会兜底重建）
    private func checkForUpdate() {
        guard !visualPreview else { return }
        UpdateChecker.shared.check { [weak self] _ in self?.updateUI() }
    }

    private func manualUpdateCheck() {
        guard !visualPreview else {
            panelController.setUpdateMessage("预览模式：未联网检查更新", dismissAfter: 3)
            return
        }
        panelController.setUpdateMessage("正在检查更新…")
        UpdateChecker.shared.check(force: true) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .current: self.panelController.setUpdateMessage("当前已是最新版本", dismissAfter: 3)
            case .available: self.panelController.setUpdateMessage("发现新版本，请点击上方更新提示", dismissAfter: 3)
            case .failed: self.panelController.setUpdateMessage("检查失败，请稍后重试", dismissAfter: 3)
            case .unknownVersion: self.panelController.setUpdateMessage("当前版本未知，无法比较", dismissAfter: 3)
            }
            self.rebuildMenu()
        }
    }

    @objc private func openLink(_ sender: NSMenuItem) {
        if let key = sender.identifier?.rawValue { panelController.tiboAlerts.dismiss(key) }
        guard !visualPreview else { return }
        if let url = sender.representedObject as? URL,
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            NSWorkspace.shared.open(url)
        }
    }

    /// App Translocation：从下载目录直接运行的应用被挂载到只读临时位置
    private var isTranslocated: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path.contains("/AppTranslocation/")
    }

    @objc private func onUpdateApp() {
        if visualPreview {
            panelController.showUpdateConfirmation(tag: "v9.9.9", notes: "## 新增\n- 支持切换面板背景样式\n\n## 优化\n- 可在安装前查看更新内容")
            return
        }
        guard !UpdateProgressController.shared.isActive,
              let tag = UpdateChecker.shared.availableTag else { return }
        panelController.showUpdateConfirmation(tag: tag, notes: UpdateChecker.shared.releaseNotes)
    }

    private func startConfirmedUpdate(tag: String, notes: String) {
        if visualPreview {
            panelController.setUpdateMessage("预览模式：不会下载安装", dismissAfter: 4)
            return
        }
        guard !UpdateProgressController.shared.isActive,
              UpdateChecker.shared.availableTag == tag, UpdateChecker.shared.releaseNotes == notes else {
            panelController.setUpdateMessage("版本信息已变更，请重新查看更新", dismissAfter: 5)
            return
        }
        // 原地更新必然失败：发起更新前拦截并给出安装指引，而不是让脚本在暂存阶段报错。
        if isTranslocated {
            let alert = NSAlert()
            alert.messageText = "无法原地更新"
            alert.informativeText = "CodexUsage 正在从临时位置运行（App Translocation），无法原地替换。\n请退出应用，把 CodexUsage.app 拖入「应用程序」文件夹后从那里打开。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        guard let script = Bundle.main.path(forResource: "update", ofType: "sh") else {
            NSWorkspace.shared.open(UpdateCheck.releasesPage); return
        }
        UpdateProgressController.shared.start(script: script, targetTag: tag, appPath: Bundle.main.bundleURL.standardizedFileURL.path)
    }

    // MARK: 开机自启（LaunchAgent，与 GlmUsage/KimiUsage 同款）

    private var launchAgentPath: String {
        NSHomeDirectory() + "/Library/LaunchAgents/\(launchAgentLabel).plist"
    }

    static func isLaunchAgentEnabled(plistPath: String, executablePath: String?) -> Bool {
        guard FileManager.default.fileExists(atPath: plistPath) else { return false }
        guard let execPath = executablePath, !execPath.isEmpty else { return true }
        guard let data = FileManager.default.contents(atPath: plistPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return true
        }
        guard let args = plist["ProgramArguments"] as? [String], let first = args.first, !first.isEmpty else {
            return false
        }
        let currentStd = URL(fileURLWithPath: execPath).standardizedFileURL.path
        let plistStd = URL(fileURLWithPath: first).standardizedFileURL.path
        return plistStd == currentStd
    }

    private func isLoginItemEnabled() -> Bool {
        Self.isLaunchAgentEnabled(plistPath: launchAgentPath, executablePath: Bundle.main.executablePath)
    }

    /// LaunchAgent plist 模板（update.sh 以 plist 存在与否为自启偏好、ProgramArguments:0
    /// 为安装位置契约）：RunAtLoad 登录拉起；KeepAlive 仅在非正常退出（崩溃/被 kill）时
    /// 重启——菜单「退出」走 exit 0，launchd 不复活进程。
    /// 使用 PropertyListSerialization 生成合法 XML，确保路径中 `&` / `<` / `>` 等特殊字符安全转义。
    static func launchAgentPlistContent(label: String, executablePath: String) -> String {
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executablePath],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false]
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
              let xml = String(data: data, encoding: .utf8) else {
            return ""
        }
        return xml
    }

    private func writeLaunchAgentPlist(executablePath: String) throws {
        let dir = (launchAgentPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let content = Self.launchAgentPlistContent(label: launchAgentLabel, executablePath: executablePath)
        guard !content.isEmpty else {
            throw NSError(domain: "CodexUsage.LaunchAgent", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "无法序列化 LaunchAgent 配置"])
        }
        try content.write(toFile: launchAgentPath, atomically: true, encoding: .utf8)
    }

    @objc private func onToggleLogin() {
        guard !visualPreview else { return }
        if isLoginItemEnabled() {
            do {
                // 仅移除 plist 阻止下次登录拉起，绝不在应用内调用 launchctl bootout：
                // 本进程若由 launchd 启动，bootout 会立即向当前进程发 SIGTERM 导致关闭自启时直接闪退；
                // 正常「退出 CodexUsage」走 exit 0，KeepAlive.SuccessfulExit=false 不会复活进程。
                try FileManager.default.removeItem(atPath: launchAgentPath)
                LaunchAtLoginPreference.save(false)   // 显式关闭：阻止下次启动按默认开自动装回
            } catch {
                NSLog("[CodexUsage] Failed to remove LaunchAgent plist at %@: %@", launchAgentPath, error.localizedDescription)
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "关闭开机自启失败"
                alert.informativeText = "无法移除 LaunchAgent 配置文件，请检查「~/Library/LaunchAgents」目录权限。\n\n\(error.localizedDescription)"
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
        } else {
            // Translocation 下可执行文件位于只读临时挂载：写进 plist 重启后指向失效路径，
            // 与更新同款拦截，提示先安装到「应用程序」再开启
            if isTranslocated {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "无法开启开机自启"
                alert.informativeText = "CodexUsage 正在从临时位置运行（App Translocation）。\n请退出应用，把 CodexUsage.app 拖入「应用程序」文件夹后从那里打开，再开启自启。"
                alert.addButton(withTitle: "好")
                alert.runModal()
                updateUI()
                return
            }
            guard let execPath = Bundle.main.executablePath, !execPath.isEmpty else {
                NSLog("[CodexUsage] Cannot enable LaunchAgent: empty executablePath")
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "开启开机自启失败"
                alert.informativeText = "无法确定当前应用可执行文件路径。"
                alert.addButton(withTitle: "好")
                alert.runModal()
                updateUI()
                return
            }
            do {
                try writeLaunchAgentPlist(executablePath: execPath)
                LaunchAtLoginPreference.save(true)
            } catch {
                NSLog("[CodexUsage] Failed to write LaunchAgent plist at %@: %@", launchAgentPath, error.localizedDescription)
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "开启开机自启失败"
                alert.informativeText = "无法写入 LaunchAgent 配置文件，请检查「~/Library/LaunchAgents」目录权限。\n\n\(error.localizedDescription)"
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
        }
        updateUI()
    }

    /// 开机自启默认开：用户未显式关闭且 LaunchAgent plist 缺失时自动安装。
    /// Translocation 下静默跳过（写入会指向只读临时挂载的失效路径），用户把 app 移入
    /// 「应用程序」后下次启动补装；写失败仅记日志，不打扰启动流程。
    private func ensureLoginItemDefaultEnabled() {
        guard !visualPreview, LaunchAtLoginPreference.explicitValue() != false,
              !FileManager.default.fileExists(atPath: launchAgentPath), !isTranslocated,
              let execPath = Bundle.main.executablePath, !execPath.isEmpty else { return }
        do {
            try writeLaunchAgentPlist(executablePath: execPath)
            NSLog("[CodexUsage] LaunchAgent installed (default-on, no explicit opt-out)")
        } catch {
            NSLog("[CodexUsage] LaunchAgent default-on install failed: %@", error.localizedDescription)
        }
    }

    @objc func onQuit() { NSApp.terminate(nil) }
}

/// 开机自启显式偏好：nil = 用户从未表达（默认开生效，启动自动安装 LaunchAgent）；
/// plist 存在与否本身是 update.sh 的自启偏好信号，这里额外区分「显式关闭」与
/// 「未表达」，避免默认开把用户关闭的状态装回。
enum LaunchAtLoginPreference {
    static let defaultsKey = "launchAtLogin.enabled"

    static func explicitValue(from defaults: UserDefaults = .standard) -> Bool? {
        guard defaults.object(forKey: defaultsKey) != nil else { return nil }
        return defaults.bool(forKey: defaultsKey)
    }

    static func save(_ value: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: defaultsKey)
    }
}

// MARK: - 入口（支持 --once 命令行自检）

if CommandLine.arguments.contains("--self-test") {
    exit(CodexOfflineRegression.run())
}

func onceMode() {
    let group = DispatchGroup()
    // 各结果单一写者；wait 超时返回时打印线程可能与迟到回调并发访问，统一经锁保护
    let onceLock = NSLock()
    var quotaVar: QuotaData?
    var scanVar: TokenScanner.Result?
    var cardsVar: [ResetCard]?
    var cardsErrVar: String?
    var tiboVar: TiboFetchOutcome?
    var extVar: ExternalTokenScanner.Result?
    let activeAccount = ManagedAccountStore().activeForDiagnostics()
    print("account source: \(activeAccount.source == .cli ? "cli" : "managed")")
    group.enter()
    Fetcher.fetchQuota(auth: activeAccount.snapshot, store: activeAccount.store) { r in
        onceLock.lock(); quotaVar = r; onceLock.unlock()
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let result = TokenScanner.scan()
        onceLock.lock(); scanVar = result; onceLock.unlock()
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let result = ExternalTokenScanner.scan(nowledgeSource: .local)
        onceLock.lock(); extVar = result; onceLock.unlock()
        group.leave()
    }
    group.enter()
    Fetcher.fetchResetCards(auth: activeAccount.snapshot) { c, e in
        onceLock.lock(); cardsVar = c; cardsErrVar = e; onceLock.unlock()
        group.leave()
    }
    group.enter()
    Fetcher.fetchTiboResets { outcome in
        onceLock.lock(); tiboVar = outcome; onceLock.unlock()
        group.leave()
    }
    _ = group.wait(timeout: .now() + 60)
    onceLock.lock()
    let quota = quotaVar
    let scan = scanVar
    let cards = cardsVar
    let cardsErr = cardsErrVar
    let ext = extVar
    let tibo = tiboVar
    onceLock.unlock()

    if let q = quota {
        print("plan_type: \(q.planType ?? "?")")
        print("menubar: 5H \(Fmt.remainingPct(q.fiveHour?.usedPercent)) / 7D \(Fmt.remainingPct(q.sevenDay?.usedPercent))")
        func line(_ label: String, _ w: QuotaWindow?) -> String {
            guard let w = w else { return "\(label): --" }
            var s = "\(label): remaining=\(Fmt.remainingPct(w.usedPercent)) used=\(Int(w.usedPercent.rounded()))%"
            if let r = w.reset { s += " reset=\(Fmt.dayTime(r))" }
            return s
        }
        print(line("5h", q.fiveHour))
        print(line("7d", q.sevenDay))
        if let other = q.otherWindow {
            print("other window: \(other.barLabel) remaining=\(Fmt.remainingPct(other.usedPercent))"
                  + " reset=\(other.reset.map { Fmt.dayTime($0) } ?? "--")")
        }
        if let rc = q.resetCredits { print("reset credits: \(rc)") }
        if let e = q.error { print("quota error: \(e)") }
    } else {
        print("quota: no result (timeout)")
    }

    // 重置卡（额度重置卡）：每张有效卡的过期时间（本地时区）
    if let cs = cards {
        print("reset cards: \(cs.count) valid")
        for c in cs { print("  \(c.name) · \(Fmt.expires(c.expires)) 过期") }
    }
    if let e = cardsErr { print("reset cards error: \(e)") }

    // Tibo 重置动态（AIHOT 公开接口）：第三方资讯源，只打印结果、不计入退出码
    if let outcome = tibo {
        switch outcome {
        case .fresh(let events, let checkedAt, _):
            print("tibo resets: \(events.count) events (AIHOT 核验 \(checkedAt.map { Fmt.dayTime($0) } ?? "--"))")
            for row in TiboDisplay.rows(events, now: Date()) { print("  " + row.text) }
        case .unchanged:
            print("tibo resets: unchanged (304)")
        case .failure(let e):
            print("tibo error: \(e)")
        }
    } else {
        print("tibo: no result (timeout)")
    }

    if let s = scan {
        func t(_ x: TokenScanner.Stats) -> String {
            "total=\(Fmt.tokensAbbr(x.total)) input=\(Fmt.tokensAbbr(x.input))"
                + " output=\(Fmt.tokensAbbr(x.output)) files=\(x.files)"
        }
        print("tokens today: \(t(s.today))")
        print("tokens 7d:   \(t(s.seven))")
        print("tokens 30d:  \(t(s.thirty))")
        if let e = s.error { print("tokens error: \(e)") }
    } else {
        print("tokens: no result (timeout)")
    }

    // 外部用量（OpenAI 模型 · 非 Codex CLI）：纯本地扫描，只打印、不计入退出码
    if let e = ext {
        func t(_ x: ExternalTokenScanner.Stats) -> String {
            "total=\(Fmt.tokensAbbr(x.total)) input=\(Fmt.tokensAbbr(x.input))"
                + " output=\(Fmt.tokensAbbr(x.output))"
        }
        print("external today: \(t(e.today))")
        print("external 7d:    \(t(e.seven))")
        print("external 30d:   \(t(e.thirty))")
    } else {
        print("external: no result (timeout)")
    }

    // 模型响应/缓存命中摘要（token_usage_record 管线，近 30 天）：只打印、不计入退出码，
    // 用途是部署后与面板数字真机对拍（行风格对齐上方 Tibo 摘要）
    if let s = scan, s.error == nil {
        let runs = s.thirty.runs
        if runs.isEmpty {
            print("model runs 30d: none")
        } else {
            print("model runs 30d: \(runs.count) models")
            for (name, stats) in runs.sorted(by: { lhs, rhs in
                lhs.value.sumOutput != rhs.value.sumOutput ? lhs.value.sumOutput > rhs.value.sumOutput : lhs.key < rhs.key
            }) {
                print("  \(name) · tok/s \(Fmt.runTps(stats)) · 中位 \(Fmt.runMedian(stats))"
                    + " · \(Fmt.runRequests(stats)) 请求 · 命中 \(Fmt.runHitRate(stats))")
            }
        }
    }

    let ok = quota != nil && quota?.error == nil
        && (quota?.fiveHour != nil || quota?.sevenDay != nil || quota?.otherWindow != nil)
        && scan != nil && scan?.error == nil
    exit(ok ? 0 : 1)
}

if !PanelPreview.active, CommandLine.arguments.contains("--official-usage-check") {
    let accountStore = ManagedAccountStore()
    let activeAccount = accountStore.activeForDiagnostics()
    switch OfficialUsageReader.read(expected: activeAccount.snapshot, current: { activeAccount.store.load() }) {
    case .success(let snapshot):
        // 诊断仅核对官方读数，不扫描会话或推断账号。
        let comparison = UsageComparison.evaluate(snapshot: snapshot, now: Date())
        print("official usage: success; dailyComparisonReady=\(comparison.0.value != .insufficient); weeklyComparisonReady=\(comparison.1.value != .insufficient) (values withheld)")
        exit(0)
    case .failure(let failure): print("official usage: \(failure)"); exit(1)
    }
}

if !PanelPreview.active, CommandLine.arguments.contains("--once") {
    onceMode()
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // 不显示 Dock 图标
let delegate = AppDelegate()
app.delegate = delegate
app.run()
