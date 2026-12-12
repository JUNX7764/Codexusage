import Cocoa
import Foundation
import SQLite3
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
    static func updated(_ previous: Date?, succeeded: Bool, at: Date) -> Date? {
        succeeded ? at : previous
    }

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
        case .fresh(let events, let checkedAt): return (events, checkedAt, now, nil)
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
    func refreshRejectedPermanently()
}

extension CredentialStore {
    func refreshRejectedPermanently() {}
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
            if count >= 1, abs(count - count.rounded()) * unit.seconds <= 0.5 {
                return (Int(count.rounded()), unit.name, unit.bar, unit.row)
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
    var link: String            // 点击跳转：最新原帖 URL，缺省落 AIHOT 事件页
}

/// fetchTiboResets 的三态结果：200 新内容 / 304 内容未变（服务端自证数据仍有效）/ 失败
enum TiboFetchOutcome {
    case fresh([TiboEvent], checkedAt: Date?)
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
    var localStatus: UsageSourceStatus = .pending
    var externalSampleDay: String?
    var externalTools: [String: [ExternalTokenScanner.Stats]] = [:]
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
    static func reconcile(identity: String?, current: inout String?, generation: inout Int) -> Bool {
        guard identity != current else { return false }
        current = identity
        generation += 1
        return true
    }
}

enum QuotaMerge {
    static func preferred(_ fresh: QuotaWindow?, old: QuotaWindow?) -> QuotaWindow? {
        fresh ?? old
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

    // Tibo 动态（AIHOT）：上次响应的 ETag，带 If-None-Match 轮询（接口要求同端点 ≥60s 间隔，5 分钟周期满足）
    private static let tiboLock = NSLock()
    private static var tiboETag: String?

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
                attemptRefresh(auth: auth, store: store, configuration: configuration) { fresh, refreshErr in
                    guard refreshErr == nil, let fresh = fresh else {
                        var e = QuotaData(email: auth.tokens.email)
                        e.error = refreshErr.map { "HTTP 401（\($0)）" }
                            ?? "HTTP 401（刷新后无可用凭证）"
                        e.fiveHourError = e.error
                        e.sevenDayError = e.error
                        completion(e)
                        return
                    }
                    requestUsage(usageURL, token: fresh.tokens.accessToken, accountID: fresh.tokens.accountID,
                                 configuration: configuration) { obj2, status2, err2 in
                        completion(finish(obj2, status: status2, err: err2, email: fresh.tokens.email))
                    }
                }
            } else {
                completion(finish(obj, status: status, err: netErr, email: auth.tokens.email))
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
                                       completion: @escaping (CodexAuth.Snapshot?, String?) -> Void) {
        guard let current = store.load() else {
            completion(nil, store.readFailureMessage); return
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
                    completion(nil, "账号已切换"); return
                }
                completion(current, nil); return
            } else {
                guard sameWorkspaceIfPresent(current),
                      current.tokens.accessToken != auth.tokens.accessToken else {
                    completion(nil, "刷新后无可用凭证"); return
                }
                completion(current, nil); return
            }
        }
        guard let rt = current.tokens.refreshToken, !rt.isEmpty else {
            completion(nil, "auth.json 中无 refresh_token"); return
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let refreshIdentity = oldID ?? "unknown"
        refreshLock.lock()
        if let last = lastRefreshAttempt[refreshIdentity], nowUptime - last < refreshMinInterval {
            refreshLock.unlock()
            completion(nil, "刷新冷却中，5 分钟内已尝试过"); return
        }
        lastRefreshAttempt[refreshIdentity] = nowUptime
        refreshLock.unlock()

        guard let url = URL(string: refreshURL) else {
            completion(nil, "bad url"); return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let enc = rt.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? rt
        req.httpBody = "grant_type=refresh_token&client_id=\(clientID)&refresh_token=\(enc)"
            .data(using: .utf8)
        perform(req, configuration: configuration) { data, http, err in
            let status = http?.statusCode ?? 0
            guard err == nil, status == 200, let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = obj["access_token"] as? String, !access.isEmpty else {
                if refreshRejectedPermanently(status: status, data: data) { store.refreshRejectedPermanently() }
                completion(nil, err ?? "刷新请求 HTTP \(status)")
                return
            }
            do {
                let write = try store.commitRotated(expected: current.tokens, accessToken: access,
                    refreshToken: obj["refresh_token"] as? String, idToken: obj["id_token"] as? String)
                if write.wrote { NSLog("[CodexUsage] OAuth credentials atomically updated") }
                else { NSLog("[CodexUsage] credentials changed during refresh; kept the latest stored value") }
                guard let fresh = store.load() else {
                    completion(nil, store.readFailureMessage); return
                }
                if isStable {
                    guard CodexAuth.identity(fresh) == oldID else {
                        completion(nil, "账号已切换"); return
                    }
                } else {
                    guard fresh.tokens.accessToken == write.access, sameWorkspaceIfPresent(fresh) else {
                        completion(nil, "刷新后无可用凭证"); return
                    }
                }
                completion(fresh, nil)
            } catch {
                NSLog("[CodexUsage] OAuth credential write failed: %@", error.localizedDescription)
                completion(nil, store.writeFailureMessage)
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
                guard let w = rl[key] as? [String: Any] else { continue }
                var code = fallback
                if let rawSeconds = nonNull(w["limit_window_seconds"]) {
                    guard let seconds = CodexNumber.finite(rawSeconds) else {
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
    static func fetchTiboResets(configuration: URLSessionConfiguration? = nil,
                                completion: @escaping (TiboFetchOutcome) -> Void) {
        guard let url = URL(string: tiboURL) else {
            completion(.failure("bad url")); return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData   // ETag/304 语义自己管，不用 URLCache
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("CodexUsage/1.0 (menubar; data source aihot.news)", forHTTPHeaderField: "User-Agent")
        tiboLock.lock()
        let etag = tiboETag
        tiboLock.unlock()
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
            tiboLock.lock()
            tiboETag = (newETag?.isEmpty == false) ? newETag : nil
            tiboLock.unlock()
            completion(.fresh(events, checkedAt: parsed.checkedAt))
        }
    }

    static func resetTiboETagForTesting() {
        tiboLock.lock()
        tiboETag = nil
        tiboLock.unlock()
    }

    /// 解析（严格性对齐重置卡）：events 容器缺失/类型错 → 整体失败；单条缺 title/status
    /// → 跳过该条（新闻展示，单条脏数据不值得毁掉整个区块）。checkedAt 是 AIHOT 的
    /// 核验水位（非请求时间），仅进 status.json；posts 最新在前，取首条原帖做点击链接。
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
            let rawPostLink = nonEmpty(((e["posts"] as? [[String: Any]])?.first)?["url"] as? String)
            let postLink = rawPostLink.flatMap { Fmt.webURL($0) != nil ? $0 : nil }
            events.append(TiboEvent(
                id: (e["id"] as? String) ?? "",
                type: (e["type"] as? String) ?? "",
                status: status,
                title: title,
                estimateLabel: nonEmpty(estimate?["label"] as? String),
                estimateFrom: estimate.flatMap { Fmt.parseDateValue($0["from"]) },
                estimateThrough: estimate.flatMap { Fmt.parseDateValue($0["through"]) },
                presentationStatus: nonEmpty(presentation?["status"] as? String),
                occurredAt: Fmt.parseDateValue(e["confirmedAt"])
                    ?? Fmt.parseDateValue(e["createdAt"]),
                link: postLink ?? nonEmpty(e["url"] as? String) ?? ""
            ))
        }
        return (events, Fmt.parseDateValue(obj["checkedAt"]), nil)
    }
}

// MARK: - Tibo 重置动态菜单区块（AIHOT codex-resets）

enum TiboDisplay {
    /// 区块行（纯函数，离线回归覆盖）：预告中（announced）按预估窗口开始时间倒序只
    /// 展示最近 1 条（AIHOT 确认只发新事件、不翻旧 status，不能等它翻转；缺窗口回退
    /// occurredAt；不能按 occurredAt 排——排序看窗口不看记录时间）——其中 presentation
    /// 标记 likely_completed（窗口已过、大概率已生效，AIHOT 页面按「已生效」渲染）的
    /// 预告不展示，与页面「当前没有等待生效的重置」口径一致；有预估窗口就只显示
    /// 「预估 <窗口文案>」（无预估时回退事件标题）；预估窗口已过但未确认 → 追加
    /// 「（窗口已过，待确认）」（schedule 不随时间自动完成）；已确认（confirmed）只展示
    /// 最近一条。空列表 → 「暂无重置动态」；有事件但全部被过滤（如仅剩窗口已过的
    /// likely_completed 预告）→ 「暂无等待生效的重置」，卡片不留空白。
    static func rows(_ events: [TiboEvent], now: Date) -> [(text: String, link: String, confirmed: Bool)] {
        guard !events.isEmpty else { return [("暂无重置动态", "", false)] }
        var out: [(text: String, link: String, confirmed: Bool)] = []
        for e in events.filter({ $0.status == "announced" && $0.presentationStatus != "likely_completed" })
            .sorted(by: windowDesc).prefix(1) {
            var s = e.estimateLabel.map { "预估 \($0)" } ?? e.title
            if let through = e.estimateThrough, through < now { s += "（窗口已过，待确认）" }
            out.append((text: s, link: e.link, confirmed: false))
        }
        if let latest = events.filter({ $0.status == "confirmed" }).sorted(by: timeDesc).first {
            let day = latest.occurredAt.map { Fmt.day($0) } ?? ""
            out.append((text: (day.isEmpty ? "" : day + " ") + latest.title, link: latest.link, confirmed: true))
        }
        // 有事件但不满足任何展示条件（如仅剩窗口已过的 likely_completed 预告）→ 占位行，
        // 不能让卡片只剩标题的空白（与 AIHOT 页「当前没有等待生效的重置」同语义）
        if out.isEmpty { return [("暂无等待生效的重置", "", false)] }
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

// MARK: - 本地会话 token 统计（增量扫描 ~/.codex/sessions）
//
// 扫描 rollout-*.jsonl 和 .jsonl.zst；累计 token 按事件本地日期做差分。
// 缺少时间的旧事件回退到文件名日期；明文追加按 offset 分块读取，压缩档变化时重解。
// 未变化文件复用缓存，明文和同名归档并存时只计一次；冷文件在文件名及修改日都过窗时跳过。

struct ModelTokenUsage {
    var input = 0.0
    var output = 0.0
    var total = 0.0
}

/// 模型响应 / 缓存命中卡的逐请求统计（token_usage_record 管线，与累计差分管线完全独立）。
/// 字段与 FileEntry.recordDaysByModel 的扁平 15 值布局一一对应：
/// requests, sumDur, sumOut, sumIn, sumCached, sumCacheWrite, hist[8], timedOut。
/// 口径（docs/plans/2026-11-15-model-response-cache-cards.md「口径定义」）：
/// usage 是逐请求终值，绝不求和 turn_token_usage/thread_token_usage 等累计值。
struct ModelRunStats: Equatable {
    var requests = 0.0
    var sumDuration = 0.0
    var sumOutput = 0.0
    var timedOutput = 0.0
    var sumInput = 0.0
    var sumCached = 0.0
    var sumCacheWrite = 0.0
    var histogram = [Double](repeating: 0, count: 8)

    /// 耗时直方图桶上界（秒）；dur ≤ 0 与 > 900 的记录在入桶前已被守卫剔除
    static let bucketUpperSeconds: [Double] = [1, 2, 4, 8, 16, 32, 64, 900]

    /// 加权 tok/s = SUM(output_tokens) / SUM(dur)（分母秒），按模型分组汇总口径；
    /// 无耗时证据（如整文件回退记录）→ nil（UI 显 —）
    var weightedTps: Double? {
        sumDuration > 0 ? timedOutput / sumDuration : nil
    }

    /// 中位耗时：8 桶直方图累积插值——累积计数跨过 n/2 的桶内按计数占比线性插值
    var medianSeconds: Double? {
        let timedRequests = histogram.reduce(0, +)
        guard timedRequests > 0 else { return nil }
        let target = timedRequests / 2
        var cumulative = 0.0
        var lower = 0.0
        for (index, count) in histogram.enumerated() {
            if cumulative + count >= target {
                guard count > 0 else { return lower }
                return lower + (target - cumulative) / count * (Self.bucketUpperSeconds[index] - lower)
            }
            cumulative += count
            lower = Self.bucketUpperSeconds[index]
        }
        return nil   // 直方图无质量：无耗时证据（回退记录）
    }

    /// 缓存证据：窗口内存在 cached > 0 或 cache_write > 0 的记录；
    /// 无证据 → 命中率 nil（区分「没有缓存数据」与「0% 命中」）
    var hasCacheEvidence: Bool { sumCached > 0 || sumCacheWrite > 0 }

    /// 命中率 = SUM(cached_input_tokens) / SUM(input_tokens)（input 为含缓存总输入）
    var cacheHitRate: Double? {
        hasCacheEvidence && sumInput > 0 ? sumCached / sumInput : nil
    }

    /// 周期汇总（跨模型合计）：响应卡/缓存卡的 bucket 行与 --once 摘要共用
    static func combine(_ runs: [String: ModelRunStats]) -> ModelRunStats {
        var result = ModelRunStats()
        for stats in runs.values {
            result.requests += stats.requests
            result.sumDuration += stats.sumDuration
            result.sumOutput += stats.sumOutput
            result.timedOutput += stats.timedOutput
            result.sumInput += stats.sumInput
            result.sumCached += stats.sumCached
            result.sumCacheWrite += stats.sumCacheWrite
            for i in 0..<8 { result.histogram[i] += stats.histogram[i] }
        }
        return result
    }
}

enum TokenScanner {
    struct FileEntry: Codable {
        var device: UInt64?
        var inode: UInt64?
        var boundary: Data?
        var size: Int64 = 0
        var mtime: Double = 0
        var offset: UInt64 = 0
        var previous: [Double] = [0, 0, 0]
        var currentModel: String?
        var days: [String: [Double]] = [:]
        var daysByModel: [String: [String: [Double]]] = [:]
        // v4：token_usage_record 双统计管线（与上方累计差分完全独立，绝不混算）。
        // turnStartTs/boundaryTs/usageSource 持久化保证 append 增量恢复正确；
        // recordDaysByModel: day → model → 15 值（requests, sumDur, sumOut, sumIn,
        // sumCached, sumCacheWrite, hist[8], timedOut），随 days 一起按 cutoff30 修剪。
        var turnStartTs: Double?
        var boundaryTs: Double?
        // 0=未定；1=record 源；2=整文件零 record 时回退 token_count.info.last_token_usage（先到先得）
        var usageSource: Int = 0
        var recordDaysByModel: [String: [String: [Double]]] = [:]
        // v4→v5 迁移标记：可读文件强制全量重建 timedOutput，暂不可读时保留旧总量直至恢复可读
        var needsRebuild: Bool? = nil
    }
    // Model dimensions require one rebuild; aggregate totals keep the original accounting rules.
    // v4：新增 recordDaysByModel 字段；v5 扩展为 15 值布局（补齐 timedOut）并支持增量迁移重建。
    struct State: Codable { var version: Int = 5; var files: [String: FileEntry] = [:]; var sampleDate: String? }
    struct Result {
        var today = Stats()
        var seven = Stats()
        var thirty = Stats()
        var error: String?
        var sourceStatus: UsageSourceStatus = .available
        var isPartial = false
        var sampleDate: String?
    }
    struct Stats {
        var input = 0.0
        var output = 0.0
        var total = 0.0
        var files = 0
        var models: [String: ModelTokenUsage] = [:]
        var runs: [String: ModelRunStats] = [:]   // 模型响应/缓存命中卡（token_usage_record 管线）
    }

    static let sessionsRoot = NSHomeDirectory() + "/.codex/sessions"
    static let defaultStatePath = NSHomeDirectory()
        + "/Library/Application Support/CodexUsage/scan-state-v5.json"
    private static let lock = NSLock()
    private static var cache: State?
    // 逐行预筛常量（提升为静态只读，避免每个文件扫描重复构造 Data）
    private static let needle = Data("\"total_token_usage\"".utf8)
    private static let contextNeedle = Data("\"turn_context\"".utf8)
    private static let recordNeedle = Data("\"token_usage_record\"".utf8)
    // call_output 不带引号：custom_tool_call_output / function_call_output 的
    // 值内部不含 "call_output" 字面（前置是 `_`），裸子串才能同时覆盖两种
    private static let callOutputNeedle = Data("call_output".utf8)
    private static let taskStartNeedle = Data("\"task_started\"".utf8)

    private static var dayFmt: DateFormatter {
        let key = "CodexUsage.TokenScanner.dayFmt"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd"   // 事件本地日；旧数据无时间时回退文件名
        dict[key] = f
        return f
    }

    private static func realPath(_ p: String, cache: inout [String: String]) -> String {
        if let hit = cache[p] { return hit }
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = realpath(p, &buf) != nil ? String(cString: buf) : p
        cache[p] = resolved
        return resolved
    }

    private static func mtimeFromStat(_ st: stat) -> Double {
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    }

    static func scan(root: String = sessionsRoot,
                     statePath: String = defaultStatePath,
                     now: Date = Date(),
                     legacyStatePath: String? = nil) -> Result {
        lock.lock(); defer { lock.unlock() }
        let loaded = loadState(at: statePath, legacyStatePath: legacyStatePath)
        var st = loaded.state
        var dirty = loaded.migrated
        var pathCache: [String: String] = [:]
        // 窗口口径：含今天共 7 / 30 个日历日（起算日 = 今天 −6 / −29 天）
        let df = dayFmt
        let todayKey = df.string(from: now)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let cutoff7 = df.string(from: calendar.date(byAdding: .day, value: -6, to: now) ?? now.addingTimeInterval(-6 * 86400))
        let cutoff30 = df.string(from: calendar.date(byAdding: .day, value: -29, to: now) ?? now.addingTimeInterval(-29 * 86400))
        var seen = Set<String>()
        var enumed = false
        var enumFailed = false
        var readFailed = false
        for path in Array(st.files.keys) {
            guard var entry = st.files[path] else { continue }
            let before = entry.days.count + entry.daysByModel.count + entry.recordDaysByModel.count
            entry.days = entry.days.filter { $0.key >= cutoff30 }
            entry.daysByModel = entry.daysByModel.filter { $0.key >= cutoff30 }
            entry.recordDaysByModel = entry.recordDaysByModel.filter { $0.key >= cutoff30 }
            if before != entry.days.count + entry.daysByModel.count + entry.recordDaysByModel.count { dirty = true; st.files[path] = entry }
        }
        var isDirectory: ObjCBool = false
        let rootExists = FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory)
        if !rootExists || !isDirectory.boolValue { enumFailed = true }
        let resolvedRoot = rootExists && isDirectory.boolValue ? realPath(root, cache: &pathCache) : root
        if rootExists && isDirectory.boolValue, let enumm = FileManager.default.enumerator(
            at: URL(fileURLWithPath: resolvedRoot),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in enumFailed = true; return true }) {
            enumed = true
            for case let url as URL in enumm {
                let name = url.lastPathComponent
                guard name.hasPrefix("rollout-"),
                      name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"),
                      let fallbackDay = dayFromFilename(name) else { continue }
                let compressed = name.hasSuffix(".zst")
                // During compression both representations may coexist; count the live file once.
                if compressed && FileManager.default.fileExists(atPath: String(url.path.dropLast(4))) { continue }
                let path = realPath(url.path, cache: &pathCache)
                guard seen.insert(path).inserted else { continue }
                var pathStat = stat()
                guard stat(path, &pathStat) == 0 else { readFailed = true; continue }
                // 仅处理普通文件，避免 FIFO/socket 等特殊文件阻塞 open
                guard (pathStat.st_mode & S_IFMT) == S_IFREG else { continue }
                let statSize = Int64(max(0, pathStat.st_size))
                let statMtime = mtimeFromStat(pathStat)
                let statDevice = UInt64(pathStat.st_dev)
                let statInode = UInt64(pathStat.st_ino)

                let cached = st.files[path]
                let valid = cached.map { entry in
                    entry.previous.count == 3 && entry.days.values.allSatisfy { $0.count == 3 }
                        && entry.daysByModel.values.allSatisfy { models in
                            models.values.allSatisfy { $0.count == 3 }
                        }
                        && entry.recordDaysByModel.values.allSatisfy { models in
                            models.values.allSatisfy { $0.count == 15 }
                        }
                        && (compressed || entry.offset <= UInt64(max(0, entry.size)))
                } ?? true
                if !valid { st.files.removeValue(forKey: path); dirty = true }
                let old = valid ? cached : nil
                // An old filename may still be active: only skip when its mtime is also outside the window.
                if old == nil && fallbackDay < cutoff30 && statMtime > 0 &&
                    df.string(from: Date(timeIntervalSince1970: statMtime)) < cutoff30 { continue }
                if let e = old, e.needsRebuild != true {
                    let isCold = e.days.isEmpty && e.recordDaysByModel.isEmpty
                        && statMtime > 0 && df.string(from: Date(timeIntervalSince1970: statMtime)) < cutoff30
                    if isCold && e.size == statSize && e.mtime == statMtime
                        && e.device == statDevice && e.inode == statInode {
                        continue
                    }
                    // 非活跃历史文件（24h 内未修改）仅凭 stat 跳过，避免每 5 分钟对数百个历史文件做 open+fstat+pread+close；
                    // 近 24h 活跃文件仍执行下方 boundary pread，确保同大小同 mtime 原地覆写也能被捕获。
                    let isInactive = statMtime > 0 && abs(now.timeIntervalSince1970 - statMtime) >= 86400
                    if isInactive && e.size == statSize && e.mtime == statMtime
                        && e.device == statDevice && e.inode == statInode
                        && (e.boundary != nil || (!compressed && e.offset == 0)) {
                        continue
                    }
                }
                // 单次 open 贯穿 fstat、边界校验、增量读取、收尾 fstat 与新边界 pread，消除三次 open TOCTOU
                guard let handle = FileHandle(forReadingAtPath: path) else { readFailed = true; continue }
                defer { try? handle.close() }
                var fileStat = stat()
                guard fstat(handle.fileDescriptor, &fileStat) == 0,
                      (fileStat.st_mode & S_IFMT) == S_IFREG else { readFailed = true; continue }
                let fdSize = Int64(max(0, fileStat.st_size))
                let fdMtime = mtimeFromStat(fileStat)
                let device = UInt64(fileStat.st_dev), inode = UInt64(fileStat.st_ino)
                var boundaryMatches = false
                if let e = old, e.needsRebuild != true, e.device == device, e.inode == inode, let boundary = e.boundary {
                    let boundaryEnd = compressed ? UInt64(max(0, e.size)) : e.offset
                    if boundaryEnd <= UInt64(max(0, fdSize)) && boundaryEnd >= UInt64(boundary.count) {
                        var bytes = [UInt8](repeating: 0, count: boundary.count)
                        let n = bytes.withUnsafeMutableBytes { pread(handle.fileDescriptor, $0.baseAddress, boundary.count, off_t(boundaryEnd - UInt64(boundary.count))) }
                        boundaryMatches = n == boundary.count && Data(bytes) == boundary
                    }
                }
                if let e = old, e.needsRebuild != true, e.size == fdSize, e.mtime == fdMtime, boundaryMatches { continue }
                var entry = old ?? FileEntry()
                let append = !compressed && old != nil && old?.needsRebuild != true && boundaryMatches && fdSize > entry.size
                if !append { entry = FileEntry() }
                entry.needsRebuild = nil
                var pending = Data()
                var consumed: UInt64 = 0
                // v4 record 管线的逐文件暂存：与 token_count 差分完全独立
                var sawRecord = false
                var fallback: (input: Double, cached: Double, write: Double,
                               output: Double, day: String, model: String)?
                func parseLine(_ line: Data) {
                    guard line.range(of: needle) != nil || line.range(of: contextNeedle) != nil
                        || line.range(of: recordNeedle) != nil || line.range(of: callOutputNeedle) != nil
                        || line.range(of: taskStartNeedle) != nil,
                          let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let payload = obj["payload"] as? [String: Any] else { return }
                    let type = obj["type"] as? String
                    let payloadType = payload["type"] as? String
                    if type == "turn_context" {
                        if let model = (payload["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !model.isEmpty {
                            entry.currentModel = model
                        }
                        return
                    }
                    // 请求起点：turn 内首请求取 task_started；跨 turn 边界不串（task_started 重置两者）
                    if type == "event_msg", payloadType == "task_started" {
                        if let ts = Fmt.parseDateValue(obj["timestamp"])?.timeIntervalSince1970 {
                            entry.turnStartTs = ts
                            entry.boundaryTs = ts
                        }
                        return
                    }
                    // 后续请求起点取最近一次 tool_call_output；早于 turn 起点的注入输出
                    //（environment_context 类）不推边界；乱序输出取较大者防止边界倒退
                    if type == "response_item",
                       payloadType == "custom_tool_call_output" || payloadType == "function_call_output" {
                        if let ts = Fmt.parseDateValue(obj["timestamp"])?.timeIntervalSince1970,
                           let start = entry.turnStartTs, ts >= start {
                            entry.boundaryTs = max(entry.boundaryTs ?? ts, ts)
                        }
                        return
                    }
                    if type == "token_usage_record" {
                        // usageSource==2：整文件已由 last_token_usage 回退取得所有权（先到先得），
                        // 不混入 record 防双计；record 源文件（0/1）正常写入
                        guard let usage = payload["usage"] as? [String: Any],
                              let date = Fmt.parseDateValue(obj["timestamp"]) else { return }
                        sawRecord = true
                        if entry.usageSource == 2 { entry.recordDaysByModel = [:] }
                        entry.usageSource = 1
                        let ts = date.timeIntervalSince1970
                        // 端到端耗时 = record 时刻 − max(最近边界, turn 起点)；无任何边界 → dur 0 被守卫剔除
                        var startCandidate = entry.boundaryTs
                        if let turnStart = entry.turnStartTs {
                            startCandidate = max(startCandidate ?? turnStart, turnStart)
                        }
                        let dur = ts - (startCandidate ?? ts)
                        let input = CodexNumber.finite(usage["input_tokens"]) ?? 0
                        let output = CodexNumber.finite(usage["output_tokens"]) ?? 0
                        let cached = CodexNumber.finite(usage["cached_input_tokens"]) ?? 0
                        let write = CodexNumber.finite(usage["cache_write_input_tokens"]) ?? 0
                        // 无效记录整条剔除（timing 与缓存都不进）：dur ≤ 0、dur > 900s（挂起/休眠污染）、input ≤ 0
                        if dur > 0, dur <= 900, input > 0 {
                            let dayKey = df.string(from: date)   // 事件本地日；时间戳已解析成功
                            let model = entry.currentModel ?? "未知模型"
                            var models = entry.recordDaysByModel[dayKey] ?? [:]
                            var bucket = models[model] ?? [Double](repeating: 0, count: 15)
                            bucket[0] += 1
                            bucket[1] += dur
                            bucket[2] += output
                            bucket[14] += output
                            bucket[3] += input
                            bucket[4] += cached
                            bucket[5] += write
                            if let index = ModelRunStats.bucketUpperSeconds.firstIndex(where: { dur <= $0 }) {
                                bucket[6 + index] += 1
                            }
                            models[model] = bucket
                            entry.recordDaysByModel[dayKey] = models
                        }
                        // 处理完置回退起点：连续无工具 record 的下一请求从上一 record 时刻起算
                        entry.boundaryTs = ts
                        return
                    }
                    guard type == "event_msg",
                          payloadType == "token_count",
                          let info = payload["info"] as? [String: Any] else { return }
                    var resolvedDay: String?
                    func eventDay() -> String {
                        if let d = resolvedDay { return d }
                        let d = Fmt.parseDateValue(obj["timestamp"]).map { df.string(from: $0) } ?? fallbackDay
                        resolvedDay = d
                        return d
                    }
                    // v4 回退候选：info.last_token_usage（逐请求口径，含 cached 字段）。
                    // 纯增量采集，不改下方差分语义；仅整文件零 record 时在文件级提交一次
                    if let last = info["last_token_usage"] as? [String: Any],
                       let lastInput = CodexNumber.finite(last["input_tokens"]), lastInput > 0 {
                        fallback = (lastInput,
                                    CodexNumber.finite(last["cached_input_tokens"]) ?? 0,
                                    CodexNumber.finite(last["cache_write_input_tokens"]) ?? 0,
                                    CodexNumber.finite(last["output_tokens"]) ?? 0,
                                    eventDay(),
                                    entry.currentModel ?? "未知模型")
                    }
                    guard let usage = info["total_token_usage"] as? [String: Any],
                          let input = CodexNumber.finite(usage["input_tokens"]), input >= 0,
                          let output = CodexNumber.finite(usage["output_tokens"]), output >= 0,
                          let total = CodexNumber.finite(usage["total_tokens"]), total >= 0 else { return }
                    let values = [input, output, total]
                    let day = eventDay()
                    let deltas = values.indices.map { max(0, values[$0] - entry.previous[$0]) }
                    var bucket = entry.days[day] ?? [0, 0, 0]
                    for i in 0..<3 { bucket[i] += deltas[i] }
                    entry.days[day] = bucket
                    let model = entry.currentModel ?? "未知模型"
                    var models = entry.daysByModel[day] ?? [:]
                    var modelBucket = models[model] ?? [0, 0, 0]
                    for i in 0..<3 { modelBucket[i] += deltas[i] }
                    models[model] = modelBucket
                    entry.daysByModel[day] = models
                    entry.previous = values
                }
                func consume(_ chunk: Data) {
                    var start = chunk.startIndex
                    while let newline = chunk[start...].firstIndex(of: 10) {
                        pending.append(contentsOf: chunk[start..<newline])
                        parseLine(pending)
                        consumed += UInt64(pending.count + 1)
                        if pending.count > 512 * 1024 {
                            pending = Data()
                        } else {
                            pending.removeAll(keepingCapacity: true)
                        }
                        start = chunk.index(after: newline)
                    }
                    pending.append(contentsOf: chunk[start...])
                }
                var readOK = true
                if compressed {
                    do {
                        try handle.seek(toOffset: 0)
                        readOK = streamZstd(handle: handle) { chunk in consume(chunk) }
                        if readOK && !pending.isEmpty { parseLine(pending); consumed += UInt64(pending.count) }
                    } catch { readOK = false }
                } else {
                    do {
                        try handle.seek(toOffset: entry.offset)
                        var eof = false
                        while !eof {
                            try autoreleasepool {
                                guard let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty else { eof = true; return }
                                consume(chunk)
                            }
                        }
                    } catch { readOK = false }
                }
                guard readOK else { readFailed = true; continue }
                // Pending bytes are intentionally reread when the writer finishes that line.
                entry.offset += consumed
                var postStat = fileStat
                if fstat(handle.fileDescriptor, &postStat) == 0 {
                    entry.size = max(Int64(max(0, postStat.st_size)), compressed ? fdSize : Int64(entry.offset))
                    entry.mtime = mtimeFromStat(postStat)
                } else {
                    entry.size = max(fdSize, compressed ? fdSize : Int64(entry.offset))
                    entry.mtime = fdMtime
                }
                entry.device = device; entry.inode = inode
                let boundaryEnd = compressed ? UInt64(max(0, entry.size)) : entry.offset
                let count = Int(min(boundaryEnd, 64))
                if count > 0 {
                    var bytes = [UInt8](repeating: 0, count: count)
                    let n = bytes.withUnsafeMutableBytes { pread(handle.fileDescriptor, $0.baseAddress, count, off_t(boundaryEnd - UInt64(count))) }
                    guard n == count else { readFailed = true; continue }
                    entry.boundary = Data(bytes)
                } else {
                    entry.boundary = Data()
                }
                // v4 统计源声明（先到先得）：文件内出现过 record → record 源；
                // 整文件零 record 且存在 last_token_usage 候选才整文件级回退一份
                //（旧格式只有累计 total 的贡献为 0；回退记录无耗时证据 → tok/s 与中位 —）
                if entry.usageSource != 1 {
                    if sawRecord {
                        entry.usageSource = 1
                    } else if let fb = fallback {
                        entry.recordDaysByModel = [:]
                        var models = entry.recordDaysByModel[fb.day] ?? [:]
                        var bucket = models[fb.model] ?? [Double](repeating: 0, count: 15)
                        bucket[0] += 1
                        bucket[2] += fb.output
                        bucket[3] += fb.input
                        bucket[4] += fb.cached
                        bucket[5] += fb.write
                        // sumDur 与 histogram 保持 0：无耗时证据
                        models[fb.model] = bucket
                        entry.recordDaysByModel[fb.day] = models
                        entry.usageSource = 2
                    }
                }
                entry.days = entry.days.filter { $0.key >= cutoff30 }
                entry.daysByModel = entry.daysByModel.filter { $0.key >= cutoff30 }
                entry.recordDaysByModel = entry.recordDaysByModel.filter { $0.key >= cutoff30 }
                st.files[path] = entry
                dirty = true
            }
        }
        // 枚举部分失败（子目录暂不可读）时不清理未见面：保留旧条目避免误删仍在窗口内的贡献，
        // 目录恢复可读后下一轮自然收敛（ExternalTokenScanner 同口径）
        if enumed && !enumFailed {
            for path in Array(st.files.keys) where !seen.contains(path) { st.files.removeValue(forKey: path); dirty = true }
        }
        if enumed && !enumFailed && !readFailed && st.sampleDate != todayKey { st.sampleDate = todayKey; dirty = true }
        if dirty { _ = saveState(st, to: statePath) }
        var r = Result()
        r.sourceStatus = (!enumed || enumFailed || readFailed) ? (!rootExists && st.sampleDate == nil && st.files.isEmpty ? .absent : .failed) : .available
        r.isPartial = (enumFailed || readFailed) && (st.sampleDate != nil || !st.files.isEmpty)
        r.sampleDate = st.sampleDate
        if !enumed || enumFailed || readFailed { r.error = "无法完整读取 \(root)" }
        for e in st.files.values {
            var today = [0.0, 0.0, 0.0], seven = today, thirty = today
            for (day, values) in e.days where day <= todayKey && values.count == 3 {
                for i in 0..<3 {
                    if day == todayKey { today[i] += values[i] }
                    if day >= cutoff7 { seven[i] += values[i] }
                    if day >= cutoff30 { thirty[i] += values[i] }
                }
            }
            add(&r.today, today); add(&r.seven, seven); add(&r.thirty, thirty)
            for (day, models) in e.daysByModel where day <= todayKey {
                for (model, values) in models {
                    if day == todayKey { addModel(&r.today.models, name: model, values: values) }
                    if day >= cutoff7 { addModel(&r.seven.models, name: model, values: values) }
                    if day >= cutoff30 { addModel(&r.thirty.models, name: model, values: values) }
                }
            }
            // v4 双统计：镜像 daysByModel 的窗口口径聚合 record 管线，绝不与累计差分混算
            for (day, models) in e.recordDaysByModel where day <= todayKey {
                for (model, values) in models {
                    if day == todayKey { addRun(&r.today.runs, name: model, values: values) }
                    if day >= cutoff7 { addRun(&r.seven.runs, name: model, values: values) }
                    if day >= cutoff30 { addRun(&r.thirty.runs, name: model, values: values) }
                }
            }
        }
        return r
    }

    private static func dayFromFilename(_ name: String) -> String? {
        guard name.count >= 18 else { return nil }
        let day = String(name.dropFirst("rollout-".count).prefix(10))
        return dayFmt.date(from: day) == nil ? nil : day
    }

    private static func add(_ s: inout Stats, _ values: [Double]) {
        guard values.count == 3, values[2] > 0 else { return }
        s.input += values[0]; s.output += values[1]; s.total += values[2]; s.files += 1
    }

    private static func addModel(_ models: inout [String: ModelTokenUsage], name: String, values: [Double]) {
        guard values.count == 3, values[2] > 0 else { return }
        var stats = models[name] ?? ModelTokenUsage()
        stats.input += values[0]; stats.output += values[1]; stats.total += values[2]
        models[name] = stats
    }

    /// record 管线窗口聚合：15 值布局 → ModelRunStats（requests>0 才计入）
    private static func addRun(_ runs: inout [String: ModelRunStats], name: String, values: [Double]) {
        guard values.count == 15, values[0] > 0 else { return }
        var stats = runs[name] ?? ModelRunStats()
        stats.requests += values[0]
        stats.sumDuration += values[1]
        stats.sumOutput += values[2]
        stats.timedOutput += values[14]
        stats.sumInput += values[3]
        stats.sumCached += values[4]
        stats.sumCacheWrite += values[5]
        for i in 0..<8 { stats.histogram[i] += values[6 + i] }
        runs[name] = stats
    }

    /// Decode incrementally; callers stage all changes until the complete frame is verified.
    static func streamZstd(path: String, consume: (Data) -> Void) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        return streamZstd(handle: handle, consume: consume)
    }

    private static func streamZstd(handle: FileHandle, consume: (Data) -> Void) -> Bool {
        guard let stream = cu_zstd_stream_create() else { return false }
        defer { cu_zstd_stream_free(stream) }
        let chunkSize = 256 * 1024
        var output = [UInt8](repeating: 0, count: chunkSize)
        var total = 0
        var remaining = 1
        var sawInput = false
        do {
            var eof = false
            while !eof {
                let ok: Bool = try autoreleasepool {
                    guard let input = try handle.read(upToCount: chunkSize), !input.isEmpty else {
                        eof = true
                        return true
                    }
                    sawInput = true
                    var position = 0
                    var drainedFull = false
                    while position < input.count || (drainedFull && remaining > 0) {
                        let drainingEOF = position == input.count
                        var shouldBreak = false
                        let stepOK: Bool = autoreleasepool {
                            var written = 0
                            let previous = position
                            let rc = input.withUnsafeBytes { src in
                                output.withUnsafeMutableBytes { dst in
                                    cu_zstd_stream_step(stream, src.baseAddress, input.count, &position,
                                                        dst.baseAddress, chunkSize, &written)
                                }
                            }
                            guard rc != UInt.max else { return false }
                            if !drainingEOF && position == previous && written == 0 && rc != 0 { return false }
                            total += written
                            guard total <= 256 * 1024 * 1024 else { return false }
                            if written > 0 {
                                let chunk = output.withUnsafeBytes { raw -> Data in
                                    guard let base = raw.baseAddress else { return Data() }
                                    return Data(bytes: base, count: written)
                                }
                                consume(chunk)
                            }
                            remaining = Int(rc)
                            drainedFull = (written == chunkSize)
                            if drainingEOF && written == 0 { shouldBreak = true }
                            return true
                        }
                        if !stepOK { return false }
                        if shouldBreak { break }
                    }
                    return true
                }
                if !ok { return false }
            }
            return sawInput && remaining == 0
        } catch { return false }
    }

    private static func loadState(at path: String, legacyStatePath: String? = nil) -> (state: State, migrated: Bool) {
        if path == defaultStatePath, let s = cache { return (s, false) }
        // v3 及更旧状态直接作废（整体重扫），不尝试迁移：record 管线字段必须全量重建
        if let data = FileManager.default.contents(atPath: path),
           let s = try? JSONDecoder().decode(State.self, from: data), s.version == 5 {
            if path == defaultStatePath { cache = s }
            return (s, false)
        }
        // Preserve the v4 snapshot for rollback. Mark migrated entries needsRebuild = true
        // so readable files rebuild timedOutput while unavailable files retain their old totals.
        let legacyPath = legacyStatePath ?? (path == defaultStatePath
            ? NSHomeDirectory() + "/Library/Application Support/CodexUsage/scan-state.json"
            : nil)
        if let legacyPath = legacyPath,
           let data = FileManager.default.contents(atPath: legacyPath),
           var legacy = try? JSONDecoder().decode(State.self, from: data), legacy.version == 4 {
            legacy.version = 5
            for key in Array(legacy.files.keys) {
                guard var entry = legacy.files[key] else { continue }
                for day in Array(entry.recordDaysByModel.keys) {
                    guard var models = entry.recordDaysByModel[day] else { continue }
                    for model in Array(models.keys) {
                        guard var values = models[model], values.count == 14 else { continue }
                        values[1] = 0
                        for i in 6..<14 { values[i] = 0 }
                        values.append(0)
                        models[model] = values
                    }
                    entry.recordDaysByModel[day] = models
                }
                entry.needsRebuild = true
                legacy.files[key] = entry
            }
            return (legacy, true)
        }
        return (State(), false)
    }

    private static func saveState(_ s: State, to path: String) -> Bool {
        guard let data = try? JSONEncoder().encode(s) else { return false }
        // 复用凭据链的原子写：UUID 临时名 + rename + 仅所有者权限
        // （状态文件含会话绝对路径与逐文件聚合，不应给其他用户留读面）
        do {
            try AtomicJSONFile.replace(data, at: path)
            if path == defaultStatePath { cache = s }
            return true
        } catch {
            NSLog("[CodexUsage] TokenScanner saveState failed at %@: %@", path, error.localizedDescription)
            return false
        }
    }
}

// MARK: - 外部用量（OpenAI 模型 · 非 Codex CLI，本地扫描）
//
// 统计 Codex CLI 之外消费 OpenAI 系模型的 token，两个来源（与 KimiUsage 的
// 「API 客户端」同构，参考其 TokenAggregator）：
//   1) Claude SDK 风格 JSONL：Proma agent-sessions（2026-10 实测与 Token Monitor
//      的 proma 来源一致，今日 sol 逐分位对账吻合；sdk-config/sessions 为并行双写
//      的运行时细粒度日志——重会话多记 ~30% 子请求/续写调用，取口径一致性、不扫；
//      其 08-26 前的独有历史在 30 天窗口外，无损失）+ sdk-config/projects（最早一代）
//      + ~/.claude/projects（Claude Code 本机，可经 ccswitch/Proma 接 OpenAI 模型）。
//      逐条 assistant 行 message.usage 计入；Proma result 行的 modelUsage/顶层 usage
//      是全会话累计汇总，跳过避免双算。甄别只看 model 字段（isOpenAIModel）。
//   2) hermes：~/.hermes/state.db 的 session_model_usage 是 (session,model,…) 级
//      累计行，只读查询后与持久化快照做差，delta 按行 last_seen 归日；首次运行把
//      存量累计值归入各自 last_seen 当天（自动回填近 30 天窗口）。
// 增量策略与 TokenScanner 同思路：offset 记已消费字节、未变化文件只 stat、追加只读
// 新增字节、只消费到最后一个完整换行；31 天外日聚合清理；~/.proma、~/.claude、
// ~/.hermes 全程只读，绝不写入。

enum ExternalTokenScanner {
    struct Stats {
        var input = 0.0
        var output = 0.0
        var total: Double { input + output }
        var models: [String: ModelTokenUsage] = [:]
    }
    struct Result {
        var today = Stats()
        var seven = Stats()
        var thirty = Stats()
        /// 已安装来源全部不可读（目录存在但枚举失败 / state.db 存在但查询失败）时置错；
        /// 未安装任何来源（目录/库均不存在）不算失败——没装对应工具时该来源自然为 0
        var error: String?
        var isPartial = false
        var tools: [String: [Stats]] = [:]
        var sourceStatus: [String: UsageSourceStatus] = [:]
    }

    /// 按文件增量扫描状态：offset 为已消费字节数，days 为按日聚合 [input, output]
    struct FileState: Codable, Equatable {
        var offset: UInt64 = 0
        var mtime: Double?
        var device: UInt64?
        var inode: UInt64?
        var boundary: UInt64?
        var days: [String: [Double]] = [:]
        var daysByModel: [String: [String: [Double]]] = [:]
    }
    /// hermes 快照：rows 存上次各累计行的值，days 存按 last_seen 归日的差分历史
    struct HermesState: Codable, Equatable {
        var rows: [String: [Double]] = [:]
        var days: [String: [Double]] = [:]
        var daysByModel: [String: [String: [Double]]] = [:]
    }
    struct State: Codable, Equatable {
        var files: [String: FileState] = [:]
        var hermes: HermesState?
        // root/Hermes 最近一次成功观测时间：来源消失后在 31 天保留窗内报 failed（沿用缓存值），
        // 超窗视为已移除（absent），卸载来源不再永久失败
        var knownRoots: [String: Date]?
        var knownHermes: Date?
    }

    static let fileRoots = [
        // Proma 只扫 agent-sessions：与 Token Monitor 的 proma 来源一致（对账基准）；
        // sdk-config/sessions 是同一批会话更细粒度的运行时双写（重会话多记子请求/
        // 续写调用），两者都扫会双算、只扫 sdk 会与 Token Monitor 对不上
        NSHomeDirectory() + "/.proma/agent-sessions",
        NSHomeDirectory() + "/.proma/sdk-config/projects",
        NSHomeDirectory() + "/.claude/projects",
    ]
    static let hermesDBPath = NSHomeDirectory() + "/.hermes/state.db"
    // 文件名带版本号：口径/来源变更后弃用旧缓存强制重建（v2 目录去重、v3 含 cache、
    // v4 proma 源切 agent-sessions 对齐 Token Monitor、v5 增加模型维度）
    static let defaultStatePath = NSHomeDirectory()
        + "/Library/Application Support/CodexUsage/external-scan-state-v6.json"

    // 与 TokenScanner.scan 同款互斥：状态读改写不是原子的，防止未来调用方并发进入
    private static let lock = NSLock()
    private static let usageNeedle = Data("\"usage\"".utf8)

    private struct FileFingerprint: Equatable {
        let sec: Int
        let nsec: Int
        let size: Int64
        let inode: UInt64
    }
    private struct CachedState {
        let fingerprint: FileFingerprint
        let state: State
    }
    private static var stateCache: [String: CachedState] = [:]

    // 只关心近 30 天窗口，日聚合保留 31 天余量
    private static let retainSeconds: TimeInterval = 31 * 86400

    static var dayFmt: DateFormatter {
        let key = "CodexUsage.ExternalTokenScanner.dayFmt"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd"   // 本地时区，与 TokenScanner 口径一致
        dict[key] = f
        return f
    }

    private static func fingerprint(at path: String) -> FileFingerprint? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileFingerprint(
            sec: Int(st.st_mtimespec.tv_sec),
            nsec: Int(st.st_mtimespec.tv_nsec),
            size: Int64(st.st_size),
            inode: UInt64(st.st_ino)
        )
    }

    private static func mtimeFromStat(_ st: stat) -> Double {
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    }

    /// 甄别 OpenAI 系模型（只看 model 字符串，本机外部工具实测值见 --self-test）：
    /// gpt*（gpt-5.6-sol / gpt-6.1-sol / gpt2）、codex*、chatgpt*（chatgpt-4o-latest）、
    /// o+数字（o1 / o3 / o4-mini）。非 OpenAI（glm/k3/mimo/claude/qwen/deepseek/ark…）
    /// 与缺失 model 一律不计——外部工具混接多家 API，宁可漏记不可错记。
    static func isOpenAIModel(_ model: String?) -> Bool {
        guard let m = model?.lowercased(), !m.isEmpty else { return false }
        if m.hasPrefix("gpt") || m.hasPrefix("codex") || m.hasPrefix("chatgpt") { return true }
        guard m.hasPrefix("o"), m.count > 1 else { return false }
        return m[m.index(after: m.startIndex)].isNumber
    }

    /// 全量刷新入口（GUI 每 5 分钟与 token 统计同周期调用；--once 单次）。
    /// roots/hermesDB/statePath/now 均可注入，--self-test 用临时目录做封闭回归。
    static func scan(roots: [String] = fileRoots,
                     hermesDB: String? = hermesDBPath,
                     statePath: String = defaultStatePath,
                     now: Date = Date(),
                     hermesFailAfterRows: Int? = nil,
                     legacyStatePath: String? = nil) -> Result {
        lock.lock(); defer { lock.unlock() }
        var pathCache: [String: String] = [:]
        let legacyPath = legacyStatePath ?? (statePath == defaultStatePath ? statePath.replacingOccurrences(of: "-v6.json", with: "-v5.json") : nil)
        let stateExists = FileManager.default.fileExists(atPath: statePath)
        let legacyExists = legacyPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        let legacyIsNewer: Bool = {
            guard let legacyPath = legacyPath,
                  let oldDate = (try? FileManager.default.attributesOfItem(atPath: legacyPath)[.modificationDate]) as? Date else { return false }
            guard let newDate = (try? FileManager.default.attributesOfItem(atPath: statePath)[.modificationDate]) as? Date else { return true }
            return oldDate > newDate
        }()
        var usedLegacy = false
        var primaryCorrupt = false
        var st: State
        if legacyIsNewer, let lp = legacyPath {
            if let decoded = loadStateDecoded(at: lp) {
                st = decoded
                usedLegacy = true
            } else if let decoded = loadStateDecoded(at: statePath) {
                st = decoded
            } else {
                primaryCorrupt = stateExists
                st = State()
            }
        } else {
            if let decoded = loadStateDecoded(at: statePath) {
                st = decoded
            } else {
                primaryCorrupt = stateExists
                if let lp = legacyPath, let decoded = loadStateDecoded(at: lp) {
                    st = decoded
                    usedLegacy = true
                } else {
                    st = State()
                }
            }
        }
        let original = st
        if usedLegacy {
            // 文件来源可重扫；Hermes 累计基线及按日差分不可重建，完整保留。
            for key in st.files.keys {
                st.files[key]?.device = nil; st.files[key]?.inode = nil; st.files[key]?.boundary = nil
            }
        }
        // Collapse old aliases before aggregation; keep the most advanced snapshot.
        var canonicalFiles: [String: FileState] = [:]
        for (path, entry) in st.files {
            let key = realPath(path, cache: &pathCache)
            if canonicalFiles[key] == nil || entry.offset > canonicalFiles[key]!.offset { canonicalFiles[key] = entry }
        }
        st.files = canonicalFiles
        let df = dayFmt
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let cutoff = calendar.date(byAdding: .day, value: -31, to: now) ?? now.addingTimeInterval(-retainSeconds)
        let cutoffKey = df.string(from: cutoff)
        let maxKeepKey = df.string(from: calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400))
        for key in st.files.keys {
            guard var file = st.files[key] else { continue }
            file.days = file.days.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
            file.daysByModel = file.daysByModel.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
            st.files[key] = file
        }
        if var hermes = st.hermes {
            hermes.days = hermes.days.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
            hermes.daysByModel = hermes.daysByModel.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
            st.hermes = hermes
        }
        let files = scanFiles(roots: roots, now: now, cutoff: cutoff, cutoffKey: cutoffKey, maxKeepKey: maxKeepKey,
                              pathCache: &pathCache, into: &st)
        var hermesOK: Bool?   // nil = 未安装（state.db 不存在），不算失败
        if let db = hermesDB, FileManager.default.fileExists(atPath: db) {
            hermesOK = scanHermes(path: db, cutoffKey: cutoffKey, maxKeepKey: maxKeepKey,
                                  into: &st, failAfterRows: hermesFailAfterRows)
        }
        var r = buckets(st, now: now)
        // File cache already stores contributions by path; derive tool totals without
        // rescanning or splitting pre-existing aggregate totals by guesswork.
        let sourceNames = ["Proma", "Proma", "Claude Code"]
        let canonicalRoots = roots.map { stableRootPath($0, cache: &pathCache) }
        var parts: [String: State] = [:]
        for (path, state) in st.files {
            guard let owner = UsageAttribution.owner(path: realPath(path, cache: &pathCache), roots: canonicalRoots) else { continue }
            let name = owner < sourceNames.count ? sourceNames[owner] : "Other"
            parts[name, default: State()].files[path] = state
        }
        for (name, part) in parts {
            let values = buckets(part, now: now)
            r.tools[name] = [values.today, values.seven, values.thirty]
        }
        var anyRootReadable = false
        for (index, root) in roots.enumerated() {
            let name = index < sourceNames.count ? sourceNames[index] : "Other"
            var status = files.status[root] ?? .absent
            let stable = canonicalRoots[index]
            if status == .absent {
                // 曾见过的 root 消失 → 保留窗内报 failed（缓存值继续沿用）；超窗视为已移除。
                // 近期日数据的缓存文件同样作为「曾见过」佐证（knownRoots 缺失时的兜底）
                let seenAt = st.knownRoots?[stable] ?? st.knownRoots?[root]
                let hasRecentFiles = st.files.contains(where: { $0.key.hasPrefix(stable + "/") && !$0.value.days.isEmpty })
                if seenAt.map({ $0 >= cutoff }) == true || hasRecentFiles { status = .failed }
            }
            if status == .available {
                anyRootReadable = true
                // 仅在缺失或距上次观测满 24h 时更新时间戳，避免每 5 分钟空扫重写双状态文件
                var known = st.knownRoots ?? [:]
                if known[stable].map({ now.timeIntervalSince($0) >= 86400 }) ?? true {
                    known[stable] = now
                }
                // 原始形式同写：root 指向可卸载目标（NAS/iCloud 符号链接）时，目标消失后
                // realpath 链断裂，stable 只能还原到链接自身路径，须用原始键命中
                if known[root].map({ now.timeIntervalSince($0) >= 86400 }) ?? true {
                    known[root] = now
                }
                st.knownRoots = known
            }
            let oldStatus = r.sourceStatus[name]
            if status == .failed || oldStatus == .failed { r.sourceStatus[name] = .failed }
            else if status == .available || oldStatus == .available { r.sourceStatus[name] = .available }
            else { r.sourceStatus[name] = .absent }
            if r.tools[name] == nil, status == .available { r.tools[name] = [Stats(), Stats(), Stats()] }
        }
        if let hermes = st.hermes {
            var part = State(); part.hermes = hermes
            let values = buckets(part, now: now)
            r.tools["Hermes"] = [values.today, values.seven, values.thirty]
        }
        if hermesOK == true {
            if st.knownHermes.map({ now.timeIntervalSince($0) >= 86400 }) ?? true {
                st.knownHermes = now
            }
        }
        // db 当前失败 → failed；db 消失 → 保留窗内报 failed，超窗视为已移除（同 root 规则）。
        // st.hermes != nil 不参与判定：首次扫入空结构后永真，起不到「曾见过」的限定作用
        r.sourceStatus["Hermes"] = hermesOK == true ? .available : (hermesOK == false ? .failed
            : (hermesDB != nil && (st.knownHermes ?? .distantPast) >= cutoff ? .failed : .absent))
        let failed = r.sourceStatus.values.contains(.failed)
        if failed {
            // 同一来源可挂多个 root（Proma 两条目录）：名字级状态任一失败即 degraded；
            // 但只要有可读 root（数据已在 r.buckets）或 Hermes 可读就不算「均不可读」，
            // 名字级 contains(.available) 会被同名后写 root 覆盖，不能作为部分可读依据
            r.isPartial = anyRootReadable || hermesOK == true
            r.error = r.isPartial ? "部分外部来源不可读" : "外部会话目录 / hermes state.db 均不可读"
        }
        if st != original || !stateExists || usedLegacy || primaryCorrupt {
            // 绝不用空重置状态覆写已存在的 v5 回滚快照
            let preserveLegacy = primaryCorrupt && !usedLegacy && legacyExists
            if let lp = legacyPath, !preserveLegacy {
                if saveState(st, at: lp) {
                    _ = saveState(st, at: statePath)
                }
            } else {
                _ = saveState(st, at: statePath)
            }
        }
        return r
    }

    /// realpath(3) 解析结果；路径不存在时返回 nil
    private static func resolvedPath(_ p: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(p, &buf) != nil else { return nil }
        return String(cString: buf)
    }

    /// 全解析符号链接的绝对路径（单次扫描内缓存）；路径不存在时原样返回
    private static func realPath(_ p: String, cache: inout [String: String]) -> String {
        if let hit = cache[p] { return hit }
        let resolved = resolvedPath(p) ?? p
        cache[p] = resolved
        return resolved
    }

    /// root 级归一化：realpath(3) 对不存在的路径返回 NULL，消失的 root 会从
    /// /private/var/... 漂回 /var/...，与 knownRoots / files 里已解析的键失配，
    /// 已观测来源被误判成从未安装。解析最长已存在祖先再拼回剩余分量，
    /// 使同一路径在存在与消失两个时刻归一到同一形式。
    private static func stableRootPath(_ p: String, cache: inout [String: String]) -> String {
        if let hit = cache["stable:" + p] { return hit }
        if let resolved = resolvedPath(p) {
            cache["stable:" + p] = resolved
            cache[p] = resolved
            return resolved
        }
        var dir = (p as NSString).deletingLastPathComponent
        var missing = [(p as NSString).lastPathComponent]
        while !dir.isEmpty && dir != "/" {
            if let resolved = resolvedPath(dir) {
                let result = resolved + "/" + missing.reversed().joined(separator: "/")
                cache["stable:" + p] = result
                return result
            }
            missing.append((dir as NSString).lastPathComponent)
            dir = (dir as NSString).deletingLastPathComponent
        }
        cache["stable:" + p] = p
        return p
    }

    /// 增量扫描 roots 下的 jsonl：未变化文件只 stat，追加文件只读新增字节；
    /// 已被删除的文件从状态中剔除（枚举失败的 root 不动，避免目录临时不可用时误清）。
    /// 返回 (已安装 root 数, 成功枚举 root 数)：目录不存在 = 未安装，不计入失败面。
    private static func scanFiles(roots: [String], now: Date, cutoff: Date, cutoffKey: String, maxKeepKey: String,
                                  pathCache: inout [String: String],
                                  into st: inout State) -> (installed: Int, enumerated: Int, status: [String: UsageSourceStatus]) {
        var seen = Set<String>()
        var enumedRoots: [String] = []
        var installed = 0
        var status: [String: UsageSourceStatus] = [:]

        for root in roots {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir) else { status[root] = .absent; continue }
            installed += 1
            status[root] = .failed
            // 不是目录（异常）或枚举失败都算该 root 不可读；未枚举成功不入 enumedRoots
            var rootFailed = false
            // 枚举走解析后的真实路径：enumerator 拒绝把根级符号链接本身当目录打开
            // （ENOTDIR），指向 NAS/iCloud 的符号链接 root 会被误标 failed；
            // /var 层级 root 的行为不变（枚举器本就产出 realpath 形式路径）
            let resolvedRoot = realPath(root, cache: &pathCache)
            guard isDir.boolValue, let enumerator = FileManager.default.enumerator(
                at: URL(fileURLWithPath: resolvedRoot),
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles], errorHandler: { _, _ in rootFailed = true; return true })
            else { continue }
            // 枚举器产出的 url.path 是 realpath 形式（/var → /private/var，URL 的
            // resolvingSymlinksInPath 不解析根级符号链接），前缀清理必须同口径，
            // 否则永不匹配、已删文件清不掉
            enumedRoots.append(resolvedRoot)

            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                let path = realPath(url.path, cache: &pathCache)
                guard seen.insert(path).inserted else { continue }
                var pathStat = stat()
                guard stat(path, &pathStat) == 0 else { rootFailed = true; continue }
                // 仅处理普通文件，避免 FIFO/socket 等特殊文件阻塞 open
                guard (pathStat.st_mode & S_IFMT) == S_IFREG else { continue }
                let sizeU = UInt64(max(0, pathStat.st_size))
                let mtimeU = mtimeFromStat(pathStat)
                let statDev = UInt64(pathStat.st_dev)
                let statIno = UInt64(pathStat.st_ino)
                var fs = st.files[path] ?? FileState()

                // 首次见到且 31 天未修改：旧内容不可能贡献近 30 天数据，记录元信息后跳过
                if (fs.offset == 0 || fs.device == nil), fs.days.isEmpty,
                   mtimeU > 0, Date(timeIntervalSince1970: mtimeU) < cutoff {
                    fs.offset = sizeU; fs.mtime = mtimeU; fs.device = statDev; fs.inode = statIno
                    st.files[path] = fs
                    continue
                }
                // 冷文件（超过 31 天无改动且无窗口内日桶）或非活跃历史文件（24h 内未修改）：仅凭 stat 跳过，零 open；
                // 近 24h 活跃文件仍执行下方 boundaryHash 校验，防止同大小同 mtime 原地覆写漏检。
                if fs.offset == sizeU, fs.mtime == mtimeU, fs.device == statDev, fs.inode == statIno {
                    let isCold = fs.days.isEmpty && fs.daysByModel.isEmpty
                        && mtimeU > 0 && Date(timeIntervalSince1970: mtimeU) < cutoff
                    let isInactive = mtimeU > 0 && abs(now.timeIntervalSince1970 - mtimeU) >= 86400
                    if isCold || (isInactive && (fs.offset == 0 || fs.boundary != nil)) {
                        continue
                    }
                }
                guard let fh = FileHandle(forReadingAtPath: path) else { rootFailed = true; continue }
                defer { try? fh.close() }
                var fileStat = stat()
                guard fstat(fh.fileDescriptor, &fileStat) == 0,
                      (fileStat.st_mode & S_IFMT) == S_IFREG else { rootFailed = true; continue }
                let fdSize = UInt64(max(0, fileStat.st_size))
                let fdMtime = mtimeFromStat(fileStat)
                let device = UInt64(fileStat.st_dev), inode = UInt64(fileStat.st_ino)
                func boundaryHash(_ offset: UInt64) -> UInt64? {
                    let start = offset > 128 ? offset - 128 : 0
                    do {
                        try fh.seek(toOffset: start)
                        guard let data = try fh.read(upToCount: Int(offset - start)), data.count == Int(offset - start) else { return nil }
                        return data.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
                    } catch { return nil }
                }
                let currentBoundary = fs.offset > 0 && fdSize >= fs.offset ? boundaryHash(fs.offset) : nil
                let changed = fdSize < fs.offset || (fs.device != nil && fs.device != device)
                    || (fs.inode != nil && fs.inode != inode)
                    || (fs.boundary != nil && fs.boundary != currentBoundary)
                    || (fs.offset == fdSize && fs.mtime != nil && fdMtime != 0 && fs.mtime != fdMtime)
                if changed || (fs.offset > 0 && (fs.device == nil || fs.inode == nil || fs.boundary == nil)) { fs = FileState() }
                if fs.offset == fdSize, fs.mtime == fdMtime, fs.device == device, fs.inode == inode {
                    continue
                }
                fs.device = device; fs.inode = inode
                do {
                    try fh.seek(toOffset: fs.offset)
                } catch {
                    rootFailed = true
                    continue
                }
                // 与 TokenScanner 同款分块读 + 行缓冲：首见的大文件不整份载入内存；
                // 只消费到最后一个完整换行，正在被写入的残缺行留给下次
                var pending = Data()
                var consumed = fs.offset
                var readError = false
                var eof = false
                while !eof {
                    autoreleasepool {
                        let chunk: Data
                        do {
                            // nil / empty = 已到文件末尾（offset 追平属正常状态）；抛错才置失败
                            guard let read = try fh.read(upToCount: 256 * 1024), !read.isEmpty else {
                                eof = true
                                return
                            }
                            chunk = read
                        } catch {
                            readError = true
                            eof = true
                            return
                        }
                        var start = chunk.startIndex
                        while let nl = chunk[start...].firstIndex(of: 10) {
                            pending.append(contentsOf: chunk[start..<nl])
                            parseLine(pending, cutoffKey: cutoffKey, maxKeepKey: maxKeepKey, into: &fs)
                            consumed += UInt64(pending.count) + 1
                            if pending.count > 512 * 1024 {
                                pending = Data()
                            } else {
                                pending.removeAll(keepingCapacity: true)
                            }
                            start = chunk.index(after: nl)
                        }
                        pending.append(contentsOf: chunk[start...])
                    }
                }
                if readError { rootFailed = true; continue }
                fs.boundary = boundaryHash(consumed)
                var postStat = fileStat
                let finalMtime = fstat(fh.fileDescriptor, &postStat) == 0 ? mtimeFromStat(postStat) : fdMtime
                if consumed > fs.offset {
                    fs.offset = consumed
                    fs.mtime = finalMtime
                    fs.days = fs.days.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
                    fs.daysByModel = fs.daysByModel.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
                    st.files[path] = fs
                } else if fs.mtime != finalMtime || st.files[path]?.device != device || st.files[path]?.inode != inode {
                    // EOF 无新字节：补记 mtime/device/inode 完成旧缓存条目迁移，
                    // 否则缺失元信息的条目每轮扫描都要空 open 一次
                    fs.mtime = finalMtime
                    st.files[path] = fs
                }
            }
            status[root] = rootFailed ? .failed : .available
            if rootFailed { enumedRoots.removeAll { $0 == resolvedRoot } }
        }

        // 先快照再删：迭代中变更字典可能跳过条目（TokenScanner 同款写法）
        let vanished = st.files.keys.filter { path in
            !seen.contains(path) && enumedRoots.contains(where: { path.hasPrefix($0 + "/") })
        }
        for path in vanished {
            st.files.removeValue(forKey: path)
        }
        return (installed, enumedRoots.count, status)
    }

    /// 解析一批完整行，把 OpenAI 系模型的 usage 按日累加进 days。
    /// 时间字段：_createdAt(ms, Proma) / timestamp(ISO8601, Claude SDK) / time(ms, 兜底)；
    /// usage 位置：event.usage / 顶层 usage / message.usage（与 KimiUsage 同序）；
    /// input 含 cache read/write：对齐外部中转/用量 monitor 的总量口径
    ///（cache_read 是长会话每轮上下文全额重读，量级远大于净 input，别误当虚高）。
    static func parseLines(_ text: String, cutoffKey: String, into st: inout FileState) {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            parseLine(Data(line.utf8), cutoffKey: cutoffKey, maxKeepKey: nil, into: &st)
        }
    }

    /// 解析单行字符串（兼容现有调用方，内部直走 Data 路径）
    static func parseLine(_ line: String, cutoffKey: String, into st: inout FileState) {
        parseLine(Data(line.utf8), cutoffKey: cutoffKey, maxKeepKey: nil, into: &st)
    }

    /// 解析单行字节：直接按 UTF-8 字节检索 `"usage"` 并喂给 JSONSerialization，免去 Data↔String 双重往返
    static func parseLine(_ data: Data, cutoffKey: String, maxKeepKey: String? = nil, into st: inout FileState) {
        guard data.range(of: usageNeedle) != nil,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        // Proma result 行的 modelUsage / 顶层 usage 是全会话累计汇总，
        // 逐条 assistant 行已含每次调用，跳过汇总行避免双算
        if obj["modelUsage"] != nil { return }
        let t: Date
        if let ms = CodexNumber.finite(obj["_createdAt"]) {
            t = Date(timeIntervalSince1970: ms / 1000)
        } else if let ts = Fmt.iso(obj["timestamp"] as? String) {
            t = ts
        } else if let ms = CodexNumber.finite(obj["time"]) {
            t = Date(timeIntervalSince1970: ms / 1000)
        } else { return }
        let usage = (obj["event"] as? [String: Any])?["usage"] as? [String: Any]
            ?? obj["usage"] as? [String: Any]
            ?? (obj["message"] as? [String: Any])?["usage"] as? [String: Any]
        guard let usage = usage else { return }
        let model = (obj["message"] as? [String: Any])?["model"] as? String
            ?? obj["model"] as? String
        guard let model = model, isOpenAIModel(model) else { return }
        // input 键名有 snake_case 与 camelCase 两套，分别来自不同产方；同一 usage 只出
        // 一套——任一主键 finite 命中即整套生效，缺失才回退别名，防止两套同名含义双算
        let inputKeys = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
        let inputAliases = ["input", "cacheRead", "cacheWrite"]
        var input: Double = 0
        for k in inputKeys.contains(where: { CodexNumber.finite(usage[$0]) != nil }) ? inputKeys : inputAliases {
            if let v = CodexNumber.finite(usage[k]), v >= 0 { input += v }
        }
        var output: Double = 0
        if let v = CodexNumber.finite(usage["output_tokens"]) { output = max(0, v) }
        else if let v = CodexNumber.finite(usage["output"]) { output = max(0, v) }
        let dayKey = dayFmt.string(from: t)
        if dayKey >= cutoffKey && (maxKeepKey == nil || dayKey <= maxKeepKey!) {
            var day = st.days[dayKey].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
            day[0] += input
            day[1] += output
            st.days[dayKey] = day
            var models = st.daysByModel[dayKey] ?? [:]
            var modelDay = models[model].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
            modelDay[0] += input
            modelDay[1] += output
            models[model] = modelDay
            st.daysByModel[dayKey] = models
        }
    }

    private static func sqliteImmutableURI(for path: String) -> String {
        let encoded = path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        return "file:\(encoded)?immutable=1"
    }

    /// hermes 用量库（sqlite，只读打开，绝不写入）。累计行与上次快照做差，
    /// delta 按 last_seen 归日；计数变小说明上游重置，rebase 不倒扣。
    /// 返回是否成功读取（库文件不存在由调用方先行排除，不算失败）。
    private static func scanHermes(path: String, cutoffKey: String, maxKeepKey: String,
                                   into st: inout State, failAfterRows: Int?) -> Bool {
        let sql = """
            SELECT session_id, model, billing_provider, billing_base_url, billing_mode, task,
                   input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, last_seen
            FROM session_model_usage
            """
        func openAndPrepare(target: String, flags: Int32) -> (OpaquePointer, OpaquePointer)? {
            var db: OpaquePointer?
            guard sqlite3_open_v2(target, &db, flags, nil) == SQLITE_OK, let db = db else {
                _ = db.map { sqlite3_close($0) }
                return nil
            }
            // 上游 hermes 写入中（WAL/锁）时等待而非整轮置败；只读打开绝不写入
            sqlite3_busy_timeout(db, 2000)
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else {
                sqlite3_close(db)
                return nil
            }
            return (db, stmt)
        }
        // 只读目录里的 WAL 库缺 -shm 时常规 READONLY 会失败；回退 immutable URI 只读查询
        let prepared = openAndPrepare(target: path, flags: SQLITE_OPEN_READONLY)
            ?? openAndPrepare(target: sqliteImmutableURI(for: path), flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
        guard let (db, stmt) = prepared else { return false }
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }

        var hs = st.hermes ?? HermesState()
        var alive = Set<String>()
        var rowsRead = 0
        let df = dayFmt
        var stepResult = sqlite3_step(stmt)
        while stepResult == SQLITE_ROW {
            defer {
                rowsRead += 1
                stepResult = rowsRead == failAfterRows ? SQLITE_IOERR : sqlite3_step(stmt)
            }
            func col(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            let cols = (0...5).map { col(Int32($0)) }
            let model = cols[1]
            guard isOpenAIModel(model) else { continue }
            // 行身份键：无 '|' 时沿用原 6 段拼接保持状态兼容；任一列含 '|' 时改用长度前缀防碰撞
            let key: String = cols.contains(where: { $0.contains("|") })
                ? "v2:" + cols.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
                : cols.joined(separator: "|")
            alive.insert(key)
            let cumIn = Double(sqlite3_column_int64(stmt, 6))
                + Double(sqlite3_column_int64(stmt, 8))
                + Double(sqlite3_column_int64(stmt, 9))
            let cumOut = Double(sqlite3_column_int64(stmt, 7))
            let rawLastSeen = sqlite3_column_double(stmt, 10)
            let lastSeen = rawLastSeen > 10_000_000_000 ? rawLastSeen / 1000.0 : rawLastSeen
            let old = hs.rows[key].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
            var dIn = cumIn - old[0], dOut = cumOut - old[1]
            if dIn < 0 || dOut < 0 { dIn = max(dIn, 0); dOut = max(dOut, 0) }
            hs.rows[key] = [cumIn, cumOut]
            guard dIn > 0 || dOut > 0, lastSeen > 0 else { continue }
            let dayKey = df.string(from: Date(timeIntervalSince1970: lastSeen))
            if dayKey >= cutoffKey && dayKey <= maxKeepKey {
                var day = hs.days[dayKey].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
                day[0] += dIn; day[1] += dOut
                hs.days[dayKey] = day
                var models = hs.daysByModel[dayKey] ?? [:]
                var modelDay = models[model].flatMap { $0.count == 2 ? $0 : nil } ?? [0, 0]
                modelDay[0] += dIn; modelDay[1] += dOut
                models[model] = modelDay
                hs.daysByModel[dayKey] = models
            }
        }
        guard stepResult == SQLITE_DONE else { return false }
        // 会话被 hermes 删除（ON DELETE CASCADE）的行：移出快照，停止差分
        hs.rows = hs.rows.filter { alive.contains($0.key) }
        hs.days = hs.days.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
        hs.daysByModel = hs.daysByModel.filter { $0.key >= cutoffKey && $0.key <= maxKeepKey }
        st.hermes = hs
        return true
    }

    /// 按日聚合 → 今日/近7天/近30天（含今天共 7/30 个日历日，与 TokenScanner 一致）
    private static func buckets(_ st: State, now: Date) -> Result {
        let df = dayFmt
        let todayKey = df.string(from: now)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let d7Key = df.string(from: calendar.date(byAdding: .day, value: -6, to: now) ?? now.addingTimeInterval(-6 * 86400))
        let d30Key = df.string(from: calendar.date(byAdding: .day, value: -29, to: now) ?? now.addingTimeInterval(-29 * 86400))
        var allDays: [String: [Double]] = [:]
        var allModels: [String: [String: [Double]]] = [:]
        func mergeModels(_ source: [String: [String: [Double]]]) {
            for (day, models) in source {
                var target = allModels[day] ?? [:]
                for (model, values) in models where values.count >= 2 {
                    var a = target[model] ?? [0, 0]
                    a[0] += values[0]; a[1] += values[1]
                    target[model] = a
                }
                allModels[day] = target
            }
        }
        for (_, f) in st.files {
            for (day, v) in f.days where v.count >= 2 {
                var a = allDays[day] ?? [0, 0]
                a[0] += v[0]; a[1] += v[1]
                allDays[day] = a
            }
            mergeModels(f.daysByModel)
        }
        if let hermes = st.hermes {
            for (day, v) in hermes.days where v.count >= 2 {
                var a = allDays[day] ?? [0, 0]
                a[0] += v[0]; a[1] += v[1]
                allDays[day] = a
            }
            mergeModels(hermes.daysByModel)
        }
        var r = Result()
        for (day, v) in allDays where v.count >= 2 && day >= d30Key && day <= todayKey {
            r.thirty.input += v[0]; r.thirty.output += v[1]
            if day >= d7Key { r.seven.input += v[0]; r.seven.output += v[1] }
            if day >= todayKey { r.today.input += v[0]; r.today.output += v[1] }
        }
        for (day, models) in allModels where day >= d30Key && day <= todayKey {
            for (model, values) in models {
                addModel(&r.thirty.models, name: model, values: values)
                if day >= d7Key { addModel(&r.seven.models, name: model, values: values) }
                if day >= todayKey { addModel(&r.today.models, name: model, values: values) }
            }
        }
        return r
    }

    private static func addModel(_ models: inout [String: ModelTokenUsage], name: String, values: [Double]) {
        guard values.count == 2, values[0] + values[1] > 0 else { return }
        var stats = models[name] ?? ModelTokenUsage()
        stats.input += values[0]; stats.output += values[1]; stats.total += values[0] + values[1]
        models[name] = stats
    }

    private static func loadStateDecoded(at path: String) -> State? {
        guard let fp = fingerprint(at: path) else {
            stateCache.removeValue(forKey: path)
            return nil
        }
        if let cached = stateCache[path], cached.fingerprint == fp {
            return cached.state
        }
        guard let data = FileManager.default.contents(atPath: path),
              let s = try? JSONDecoder().decode(State.self, from: data) else {
            stateCache.removeValue(forKey: path)
            return nil
        }
        stateCache[path] = CachedState(fingerprint: fp, state: s)
        return s
    }

    @discardableResult private static func saveState(_ s: State, at path: String) -> Bool {
        guard let data = try? JSONEncoder().encode(s) else { return false }
        // 复用凭据链的原子写：UUID 临时名 + rename + 仅所有者权限（与 TokenScanner 同口径）
        do {
            try AtomicJSONFile.replace(data, at: path)
            if let fp = fingerprint(at: path) {
                stateCache[path] = CachedState(fingerprint: fp, state: s)
            }
            return true
        } catch {
            NSLog("[CodexUsage] ExternalTokenScanner saveState failed at %@: %@", path, error.localizedDescription)
            return false
        }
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

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
    }

    private static let greenLight = rgb(0x3E8660)
    private static let greenDark = rgb(0x96CDA7)
    private static let orangeLight = rgb(0xB46539)
    private static let orangeDark = rgb(0xE5A37D)
    private static let redLight = rgb(0xC8404A)
    private static let redDark = rgb(0xF08B94)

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
    }

    private static func attributed(_ line: Line, font: NSFont) -> NSAttributedString {
        let result = NSMutableAttributedString(string: line.label + " ", attributes: [
            .font: font,
            .foregroundColor: NSColor.labelColor
        ])
        // 无数据时"--"用 tertiaryLabelColor，与正常值区分
        let valueColor: NSColor = line.value == "--"
            ? .tertiaryLabelColor
            : RemainingColorTier(remaining: line.remaining).color()
        result.append(NSAttributedString(string: line.value, attributes: [
            .font: font,
            .foregroundColor: valueColor
        ]))
        return result
    }

    static func make(line1: Line, line2: Line?, appearance: NSAppearance? = nil) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold)
        let s1 = attributed(line1, font: font)
        let s2 = line2.map { attributed($0, font: font) }
        let w = max(ceil(s1.size().width), ceil(s2?.size().width ?? 0)) + 2
        let draw = {
            s1.draw(at: NSPoint(x: 1, y: s2 == nil ? 5.5 : 10.5))
            s2?.draw(at: NSPoint(x: 1, y: 0.5))
        }
        let img = NSImage(size: NSSize(width: w, height: 21), flipped: false) { _ in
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
    /// 重置卡到期提示（本地时区）：今天内 → "今天 HH:mm"；明天 → "明天 HH:mm"；否则完整日期
    static func expires(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return zhFormatter("'今天' HH:mm").string(from: d) }
        if cal.isDateInTomorrow(d) { return zhFormatter("'明天' HH:mm").string(from: d) }
        return zhFormatter("yyyy-MM-dd HH:mm").string(from: d)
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
    }
    struct ResetRow: Equatable {
        var name: String
        var expires: String
        var warning: Bool
    }
    struct ResetSection: Equatable {
        var count: Int?
        var emptyText: String?
        var rows: [ResetRow]
        var notices: [Notice]
        var useTitle: String? = nil
        var useEnabled: Bool = false
    }
    struct TiboRow: Equatable {
        var text: String
        var confirmed: Bool   // 已确认发放，渲染时显示 checkmark.circle.fill
        var item: NSMenuItem?
        // item 是每轮新建的 NSMenuItem，指针比较会导致永远不等；按展示与链接属性比较
        static func == (l: TiboRow, r: TiboRow) -> Bool {
            l.text == r.text && l.confirmed == r.confirmed && UsagePanelModel.sameMenuItem(l.item, r.item)
        }
    }
    struct TiboSection: Equatable {
        var rows: [TiboRow]
        var notices: [Notice]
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
    var resetCards: ResetSection?
    var tibo: TiboSection?
    var codexTokens: TokenSection
    var responseSection: TokenSection
    var cacheSection: TokenSection
    var official: OfficialUsageSnapshot?
    var officialError: String?
    var quotaHistory: QuotaCycleSnapshot
    var quotaHistoryAvailable: Bool
    var officialTodayFill: Double?   // 官方日桶缺今日时以与用量情况同口径的本机合并今日用量补足（Codex+外部）
    var tools: [[ToolEntry]]
    var notices: [Notice]
    var version: String
    var refreshItem: NSMenuItem
    var loginItem: NSMenuItem
    /// 7 天窗口最后成功时间的展示文案（footer「HH:mm 更新」）；空串 = 无数据
    var quotaLastOKText: String = ""
    /// 7 天窗口 stale/error 的合成文案（与额度卡 notice 同源同文案）；nil = 正常
    var sevenDayErrorLine: String?
    /// 仅手动刷新在飞为 true（排队等待在飞自动刷新时也计为在飞）
    var refreshInFlight: Bool = false

    static func == (l: UsagePanelModel, r: UsagePanelModel) -> Bool {
        sameMenuItem(l.updateItem, r.updateItem)
            && l.title == r.title
            && l.plan == r.plan
            && l.email == r.email
            && l.quotas == r.quotas
            && l.resetCards == r.resetCards
            && l.tibo == r.tibo
            && l.codexTokens == r.codexTokens
            && l.responseSection == r.responseSection
            && l.cacheSection == r.cacheSection
            && l.official == r.official
            && l.officialError == r.officialError
            && l.quotaHistory == r.quotaHistory
            && l.quotaHistoryAvailable == r.quotaHistoryAvailable
            && l.officialTodayFill == r.officialTodayFill
            && l.tools == r.tools
            && l.notices == r.notices
            && l.version == r.version
            && sameMenuItem(l.refreshItem, r.refreshItem)
            && sameMenuItem(l.loginItem, r.loginItem)
            && l.quotaLastOKText == r.quotaLastOKText
            && l.sevenDayErrorLine == r.sevenDayErrorLine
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

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
    }

    private static let externalLight = rgb(0x2B6F9E)
    private static let externalDark = rgb(0x86BDE8)
    // 模型响应（柔青）/ 缓存命中（柔金）：取自既有柔彩色板家族，深浅色双态
    // dynamic provider 与 .external 同款实现模式；纯色不渐变
    private static let responseLight = rgb(0x2F7D6D)
    private static let responseDark = rgb(0x8FD0C4)
    private static let cacheLight = rgb(0x997B2F)
    private static let cacheDark = rgb(0xE0C284)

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

private enum PanelUI {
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

    static func label(_ text: String, size: CGFloat = 12,
                      weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor,
                      wrapping: Bool = true,
                      monospacedDigits: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = monospacedDigits
            ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = color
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
        view.contentTintColor = color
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
    var opacity: CGFloat = 1 { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(opacity).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class PanelActionButton: NSButton {
    enum Style {
        case plain, prominent, subtleAccent
        /// 版本胶囊专用：常驻 6% 灰底、hover 12%（与 .plain 的 0/8% 区分，暗示可点击）。
        case pillNeutral
    }

    var menuItem: NSMenuItem?
    var style: Style = .plain { didSet { needsDisplay = true } }
    private var hovered = false { didSet { needsDisplay = true } }
    private var hoverTrackingArea: NSTrackingArea?
    /// 指向光标开关（版本胶囊用）：cursor rect 只能在 resetCursorRects() 里注册。
    var pointingHandCursor = false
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
        let activeHover = hovered && isEnabled
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .prominent:
                let color = PanelAccent.codex.color
                layer?.backgroundColor = color.withAlphaComponent(isEnabled ? (activeHover ? 0.78 : 1) : 0.45).cgColor
            case .plain:
                layer?.backgroundColor = (activeHover
                    ? NSColor.labelColor.withAlphaComponent(0.08)
                    : NSColor.clear).cgColor
            case .subtleAccent:
                layer?.backgroundColor = PanelAccent.codex.color.withAlphaComponent(isEnabled ? (activeHover ? 0.28 : 0.18) : 0.10).cgColor
            case .pillNeutral:
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isEnabled ? (activeHover ? 0.12 : 0.06) : 0.03).cgColor
            }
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
    static var fill: NSColor { NSColor.labelColor.withAlphaComponent(0.035) }
    static var comparisonFill: NSColor { NSColor.labelColor.withAlphaComponent(0.06) }
}

private final class PanelComparisonStack: NSStackView {
    private struct Entry {
        let caption: NSTextField
        let chip: PanelDeltaChip
        let row: NSStackView
    }
    private var entries: [Entry] = []
    private var divider: NSBox?
    private var dividerHeight: NSLayoutConstraint?
    private var stackHeight: NSLayoutConstraint!
    private var isTwoRows = false

    /// pairs：(说明文字, 环比值, 对比口径说明)。值配色沿用方向动态色的调用方结果。
    init(pairs: [(caption: String, text: String, color: NSColor, description: String)]) {
        super.init(frame: .zero)
        orientation = .horizontal; alignment = .centerY; spacing = 4
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true; layer?.cornerRadius = 6
        stackHeight = heightAnchor.constraint(equalToConstant: 32)
        stackHeight.isActive = true
        for (index, pair) in pairs.enumerated() {
            if index > 0 {
                let separator = NSBox(); separator.boxType = .separator
                separator.translatesAutoresizingMaskIntoConstraints = false
                addArrangedSubview(separator)
                let height = separator.heightAnchor.constraint(equalToConstant: 18)
                divider = separator; dividerHeight = height
                NSLayoutConstraint.activate([separator.widthAnchor.constraint(equalToConstant: 1), height])
            }
            let caption = PanelUI.label(pair.caption, size: 11, color: .secondaryLabelColor, wrapping: false)
            caption.alignment = .center
            caption.setContentHuggingPriority(.init(1), for: .horizontal)
            caption.toolTip = pair.description
            caption.setAccessibilityHelp(pair.description)
            // 数值语义仍可被 VoiceOver 读取：说明文字携带完整值，胶囊本身是装饰元素。
            caption.setAccessibilityValue(pair.text)
            let chip = PanelDeltaChip(text: pair.text, foreground: pair.color)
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
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = PanelSurface.comparisonFill.cgColor }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); needsDisplay = true
    }
    override func layout() {
        super.layout()
        guard bounds.width > 0, entries.count == 2 else { return }
        let available = bounds.width - 8 - 1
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
        dividerHeight?.constant = next ? 34 : 18
    }
}

class PanelCardView: NSView {
    let contentStack = PanelUI.stack(spacing: 4)

    init(padding: CGFloat = 12) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5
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
            layer?.backgroundColor = PanelSurface.fill.cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// Only explicit plan names are classified; quota values never identify a subscription.
private struct SubscriptionBadge {
    let title: String
    let rgb: UInt32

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
        default: return .init(title: "Unknown", rgb: 0x9CA3AF)
        }
    }

    var color: NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

/// 套餐徽标：layer 背景随当前绘制外观解析（与 PanelCardView 同款），深浅色切换即时响应
private final class PlanBadgeLabel: NSTextField {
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
    /// accountTarget/accountAction：左上角图标是「切换账号」入口（点击弹出账号菜单）；两者缺一时退回静态图标
    init(model: UsagePanelModel, settingsTarget: AnyObject? = nil, settingsAction: Selector? = nil,
         accountTarget: AnyObject? = nil, accountAction: Selector? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 12)
        if let accountTarget, let accountAction {
            // 图标 28pt + 右侧下拉箭头；按钮高仍为 32（页头几何不变），四周余量留给 hover 底色（与 ⚙ 同款 8% 灰底）
            let account = PanelActionButton(frame: .zero)
            account.style = .plain
            account.target = accountTarget
            account.action = accountAction
            account.translatesAutoresizingMaskIntoConstraints = false
            account.wantsLayer = true
            account.layer?.cornerRadius = 9
            account.isBordered = false
            account.focusRingType = .none
            // 按钮内容全是子视图：必须清掉 NSButton 的默认标题「Button」，否则它会画在图标上
            account.title = ""
            account.toolTip = "切换账号"
            account.setAccessibilityLabel("切换账号")
            account.widthAnchor.constraint(equalToConstant: 44).isActive = true
            account.heightAnchor.constraint(equalToConstant: 32).isActive = true
            let icon = NSImageView(image: NSApp.applicationIconImage)
            icon.imageScaling = .scaleProportionallyDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.setAccessibilityElement(false)
            let chevron = PanelUI.symbol("chevron.down", size: 9, color: .tertiaryLabelColor)
            account.addSubview(icon)
            account.addSubview(chevron)
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 28),
                icon.heightAnchor.constraint(equalToConstant: 28),
                icon.leadingAnchor.constraint(equalTo: account.leadingAnchor, constant: 3),
                icon.centerYAnchor.constraint(equalTo: account.centerYAnchor),
                chevron.leadingAnchor.constraint(greaterThanOrEqualTo: icon.trailingAnchor, constant: 2),
                chevron.centerXAnchor.constraint(equalTo: account.trailingAnchor, constant: -5),
                chevron.centerYAnchor.constraint(equalTo: account.centerYAnchor, constant: 1)
            ])
            row.addArrangedSubview(account)
        } else {
            let icon = NSImageView(image: NSApp.applicationIconImage)
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.setAccessibilityElement(false)
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 32),
                icon.heightAnchor.constraint(equalToConstant: 32)
            ])
            row.addArrangedSubview(icon)
        }
        let titles = PanelUI.stack(spacing: 2)
        titles.alignment = .leading
        let titleRow = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 7)
        let title = PanelUI.label(model.title, size: 15, weight: .semibold, wrapping: false)
        titleRow.addArrangedSubview(title)
        if let plan = model.plan, !plan.isEmpty {
            let subscription = SubscriptionBadge.resolve(plan)
            let badge = PlanBadgeLabel(wrappingLabelWithString: " " + subscription.title + " ")
            badge.planColor = subscription.color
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
        if let email = model.email, !email.isEmpty {
            let emailLabel = PanelUI.label(email, size: 11, color: .secondaryLabelColor)
            PanelUI.addFullWidth(emailLabel, to: titles)
        }
        row.addArrangedSubview(titles)
        row.addArrangedSubview(PanelUI.spacer())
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
            gear.focusRingType = .none
            gear.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "面板设置")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
            gear.imagePosition = .imageOnly
            gear.contentTintColor = .secondaryLabelColor
            gear.toolTip = "面板设置"
            gear.setAccessibilityLabel("面板设置")
            gear.widthAnchor.constraint(equalToConstant: 24).isActive = true
            gear.heightAnchor.constraint(equalToConstant: 24).isActive = true
            row.addArrangedSubview(gear)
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
    var remaining: Int? { didSet { needsLayout = true; needsDisplay = true } }
    private let fill = CALayer()

    init(remaining: Int?) {
        self.remaining = remaining
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = UsageBarMetrics.cornerRadius
        layer?.masksToBounds = true
        fill.cornerRadius = UsageBarMetrics.cornerRadius
        layer?.addSublayer(fill)
        setAccessibilityElement(false)
        heightAnchor.constraint(equalToConstant: UsageBarMetrics.height).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
            fill.backgroundColor = RemainingColorTier(remaining: remaining).color(for: effectiveAppearance).cgColor
        }
    }
    override func layout() {
        super.layout()
        let value = CGFloat(max(0, min(100, remaining ?? 0))) / 100
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = CGRect(x: 0, y: 0, width: bounds.width * value, height: bounds.height)
        CATransaction.commit()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class QuotaWindowView: NSView {
    init(model: UsagePanelModel.Quota) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 4)
        let main = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        main.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let shortTitle = model.title.replacingOccurrences(of: "窗口", with: "")
        let title = PanelUI.label(shortTitle, size: 12, weight: .semibold, wrapping: false)
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        title.widthAnchor.constraint(equalToConstant: 43).isActive = true
        main.addArrangedSubview(title)
        let remainingColor = RemainingColorTier(remaining: model.remaining).color()
        let remaining = PanelUI.label(model.remaining.map { "\($0)%" } ?? "--",
            size: 14, weight: .semibold, color: remainingColor,
            wrapping: false, monospacedDigits: true)
        // 保留两位百分比时的对齐宽度；100% 按实际文字宽度扩展，避免百分号被截断。
        remaining.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        remaining.setContentHuggingPriority(.required, for: .horizontal)
        remaining.setContentCompressionResistancePriority(.required, for: .horizontal)
        main.addArrangedSubview(remaining)
        let progress = QuotaProgressView(remaining: model.remaining)
        progress.widthAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        progress.setContentHuggingPriority(.defaultLow, for: .horizontal)
        main.addArrangedSubview(progress)
        let reset = PanelUI.label(model.resetText, size: 12, weight: .semibold,
            wrapping: false, monospacedDigits: true)
        reset.alignment = .right
        reset.setContentHuggingPriority(.required, for: .horizontal)
        reset.setContentCompressionResistancePriority(.required, for: .horizontal)
        main.addArrangedSubview(reset)
        PanelUI.addFullWidth(main, to: root)
        for notice in PanelUI.notices(model.notices) {
            PanelUI.addFullWidth(notice, to: root)
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class QuotaCardSectionView: PanelCardView {
    init(quotas: [UsagePanelModel.Quota]) {
        super.init(padding: 8)
        contentStack.spacing = 6
        let header = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(PanelUI.symbol("stopwatch", size: 14, color: PanelAccent.codex.color))
        header.addArrangedSubview(PanelUI.label("用量进度", size: 12, weight: .semibold, wrapping: false))
        header.addArrangedSubview(PanelUI.spacer())
        let resetHeading = PanelUI.label("重置时间", size: 10, color: .secondaryLabelColor, wrapping: false)
        header.addArrangedSubview(resetHeading)
        PanelUI.addFullWidth(header, to: contentStack)
        for quota in quotas {
            let row = QuotaWindowView(model: quota)
            PanelUI.addFullWidth(row, to: contentStack)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class ResetCardSectionView: PanelCardView {
    init(model: UsagePanelModel.ResetSection, target: AnyObject, action: Selector) {
        super.init(padding: 8)
        let header = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        header.addArrangedSubview(PanelUI.symbol("calendar", size: 14, color: PanelAccent.codex.color))
        header.addArrangedSubview(PanelUI.label("重置卡", size: 12, weight: .semibold, wrapping: false))
        if let count = model.count {
            header.addArrangedSubview(PanelUI.label("×\(count)", size: 12, weight: .semibold,
                color: PanelAccent.codex.color, wrapping: false, monospacedDigits: true))
        } else if let empty = model.emptyText {
            header.addArrangedSubview(PanelUI.label(empty, size: 11, color: .secondaryLabelColor, wrapping: false))
        }
        header.addArrangedSubview(PanelUI.spacer())
        if let title = model.useTitle {
            let button = PanelActionButton(frame: .zero)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.style = .subtleAccent
            button.title = title
            button.target = target
            button.action = action
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            button.isBordered = false
            button.focusRingType = .none
            button.image = NSImage(systemSymbolName: "ticket.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
            button.imagePosition = .imageLeft
            button.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            button.contentTintColor = .secondaryLabelColor
            button.heightAnchor.constraint(equalToConstant: 20).isActive = true
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true
            button.isEnabled = model.useEnabled
            button.setAccessibilityLabel(title)
            header.addArrangedSubview(button)
        }
        contentStack.addArrangedSubview(header)
        for rowModel in model.rows {
            let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
            let color: NSColor = rowModel.warning ? PanelAccent.codex.color : .labelColor
            // 即将到期只用语义色区分，不加 ⚠ 前缀：长卡名（如"完全重置（每周 + 5 小时）"）会因此换行。
            // 卡名单行+尾部截断：这行余量仅 ~17pt，老版本 macOS 字体度量偏宽会把卡名挤到换行
            // （2026-11-12 Intel 用户实测），截断兜底保证任何系统上布局不破
            let name = PanelUI.label(rowModel.name, size: 12, color: color, wrapping: false)
            row.addArrangedSubview(name)
            row.addArrangedSubview(PanelUI.spacer())
            // 「过期」只是日期列的说明词（该时间即卡的过期时间），不是状态徽标：
            // 与日期同用次要色，不做语义色，避免被误读成卡片已失效（2026-11-14 用户反馈）。
            let dateLabel = PanelUI.label(rowModel.expires, size: 11,
                color: .secondaryLabelColor, wrapping: false, monospacedDigits: true)
            dateLabel.setContentHuggingPriority(.required, for: .horizontal)
            dateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(dateLabel)
            contentStack.addArrangedSubview(row)
        }
        for notice in PanelUI.notices(model.notices) {
            PanelUI.addFullWidth(notice, to: contentStack)
        }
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

private enum PanelSectionHeading {
    static func make(title: String, symbol: String, color: NSColor, expanded: Bool,
                     target: AnyObject, action: Selector, accessory: NSView? = nil,
                     inlineAccessory: NSView? = nil, toolTip: String? = nil) -> NSStackView {
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let iconBox = NSView()
        iconBox.translatesAutoresizingMaskIntoConstraints = false
        let icon = PanelUI.symbol(symbol, size: 14, color: color)
        iconBox.addSubview(icon)
        NSLayoutConstraint.activate([
            iconBox.widthAnchor.constraint(equalToConstant: 20),
            iconBox.heightAnchor.constraint(equalToConstant: 20),
            icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor)
        ])
        row.addArrangedSubview(iconBox)
        let label = PanelDisclosureButton(title: title, target: target, action: action)
        label.isBordered = false
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.contentTintColor = .labelColor
        label.toolTip = toolTip
        let accessibility = "\(expanded ? "收起" : "展开")\(title)"
        label.setAccessibilityLabel(accessibility)
        row.addArrangedSubview(label)
        // 内联 accessory：紧跟标题文字之后（spacer 之前），用于「模型响应」的口径说明图标跟随；
        // 与最右侧 accessory（spacer 之后、chevron 之前）并存，默认 nil 不影响既有卡头。
        if let inlineAccessory = inlineAccessory { row.addArrangedSubview(inlineAccessory) }
        row.addArrangedSubview(PanelUI.spacer())
        if let accessory = accessory { row.addArrangedSubview(accessory) }
        let baseImage = NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil)!
        let image = baseImage.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)) ?? baseImage
        let toggle = PanelDisclosureButton(image: image, target: target, action: action)
        toggle.isBordered = false
        toggle.contentTintColor = .secondaryLabelColor
        // 避免 Tab 与 VoiceOver 重复停靠在标题与箭头上；保留鼠标点击与语义标签
        toggle.participatesInKeyViewLoop = false
        toggle.setAccessibilityElement(false)
        toggle.setAccessibilityLabel(accessibility)
        toggle.widthAnchor.constraint(equalToConstant: 24).isActive = true
        toggle.heightAnchor.constraint(equalToConstant: 24).isActive = true
        row.addArrangedSubview(toggle)
        return row
    }
}

private final class ToolPeriodButton: NSButton {
    private let selectedPeriod: Bool
    private let accent: PanelAccent
    private var hovered = false { didSet { needsDisplay = true } }
    private var hoverTrackingArea: NSTrackingArea?
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    // accent/context 可参数化：工具明细保持默认（codex 橙 + 「工具明细」前缀），
    // 「模型响应」「缓存命中」卡头 chips 按本卡 accent 柔彩底（GlmUsage 同款筛选视觉）。
    init(title: String, index: Int, selected: Bool, target: AnyObject, action: Selector,
         accent: PanelAccent = .codex, context: String = "工具明细") {
        selectedPeriod = selected
        self.accent = accent
        super.init(frame: .zero)
        self.title = title; tag = index; self.target = target; self.action = action
        isBordered = false; wantsLayer = true; layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false
        font = .systemFont(ofSize: 10, weight: selected ? .semibold : .regular)
        contentTintColor = selected ? accent.color : .secondaryLabelColor
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel("\(context)，\(title)")
        setAccessibilityValue(selected ? 1 : 0)
        widthAnchor.constraint(equalToConstant: index == 2 ? 42 : 37).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if selectedPeriod {
                layer?.backgroundColor = accent.color.withAlphaComponent(0.14).cgColor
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
private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }

final class UsagePanelController: NSObject, NSPopoverDelegate, NSMenuDelegate {
    var onCheckUpdate: (() -> Void)?
    var onConfirmUpdate: ((String, String) -> Void)?
    // 账号切换（页头图标菜单）的接线：动作与数据都回到 AppDelegate，面板只负责菜单本身
    var onSelectAccount: ((AccountSource) -> Void)?
    var onAddAccount: (() -> Void)?
    var onRemoveAccount: ((String) -> Void)?
    /// 账号行数据源：每次打开菜单时取最新值（账号列表与额度摘要不进 UsagePanelModel 的增量刷新）
    var accountRows: (() -> [AccountRowModel])?
    /// 「添加账号…」是否进行中（浏览器登录尚未回调）
    var accountLoginActive: (() -> Bool)?
    private var updateConfirmation: (tag: String, notes: String)?
    private var backgroundStyle = PanelBackgroundStyle.parse(UserDefaults.standard.string(forKey: PanelBackgroundStyle.defaultsKey))
    private var workspaceObserver: NSObjectProtocol?
    var onUseReset: (() -> Void)?
    private var codexExpanded = true
    private var externalExpanded = false
    private var dailyExpanded = true
    private var responseExpanded = true
    private var cacheExpanded = true
    private let quotaHistoryUI = QuotaCycleUIState()
    private var quotaHistoryReopenExpected: (UUID?, Int)?
    private var toolPeriod = 0
    private var savedScrollOrigin = NSPoint.zero
    private var expandedCodexBuckets: Set<Int> = []
    // 模型响应/缓存命中卡的展开状态：与 tokens 卡 codexExpanded/expandedCodexBuckets 同款模式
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
    private let isPreviewMode = CommandLine.arguments.contains { $0.hasPrefix("--visual-preview") }
    var previewWidth: CGFloat?
    var isOpen: Bool { popover.isShown }
    var previewWindowNumber: Int { contentController.view.window?.windowNumber ?? 0 }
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
    private static let maximumWidth: CGFloat = 330
    private var panelWidth = UsagePanelController.maximumWidth

    override init() {
        // 预览与离线回归必须是默认布局基线：不读生产偏好；截图可用 --visual-preview-hide-cards=daily,tools 注入隐藏。
        if isPreviewMode {
            panelLayout = .default
            if let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--visual-preview-hide-cards=") }) {
                var layout = PanelCardLayout.default
                for name in String(argument.dropFirst("--visual-preview-hide-cards=".count)).split(separator: ",") {
                    if let id = PanelCardID(rawValue: String(name)) { layout.setVisible(false, for: id) }
                }
                panelLayout = layout
            }
        } else {
            panelLayout = PanelCardLayout.load()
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
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        // 悬停时序回归进程：改用 applicationDefined，避免测试期间的真实鼠标点击
        // （用户正在用机）把 transient Popover 关掉造成时序断言误报；生产与普通预览不变
        if CommandLine.arguments.contains("--visual-preview-hover-test") {
            popover.behavior = .applicationDefined
        }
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
        container.layer?.masksToBounds = true

        effect.frame = container.bounds
        effect.autoresizingMask = [.width, .height]
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 16
        effect.layer?.masksToBounds = true
        container.addSubview(effect)

        solid.frame = container.bounds
        solid.autoresizingMask = [.width, .height]
        solid.wantsLayer = true
        solid.layer?.cornerRadius = 16
        solid.layer?.masksToBounds = true
        container.addSubview(solid)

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

    func update(model: UsagePanelModel) {
        self.model = model
        quotaHistoryUI.browser.update(model.quotaHistory.state.closed + (model.quotaHistory.state.current.map { [$0] } ?? []))
        // 阅读版本说明期间保留滚动位置；数据更新仍写入模型，关闭说明后刷新显示。
        if isOpen && updateConfirmation == nil {
            // 稳定替换路径与全量重建同保护：禁隐式动画；真的换过卡片才重算 popover 尺寸
            // 并恢复滚动位置（无变化刷新零额外布局开销）
            let previousOrigin = scrollView.contentView.bounds.origin
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            stableReplacedCard = false
            let stable = refreshStableCards(model)
            if stable, stableReplacedCard, let button = anchorButton, let window = button.window, isOpen {
                layoutPanel(anchoredTo: button, buttonWindow: window)
                let clip = scrollView.contentView
                let desired = NSRect(origin: previousOrigin, size: clip.bounds.size)
                clip.scroll(to: clip.constrainBoundsRect(desired).origin)
                scrollView.reflectScrolledClipView(clip)
            }
            CATransaction.commit()
            if !stable { refreshPanelLayout() }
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
              (old.tibo == nil) == (next.tibo == nil),
              old.quotaHistoryAvailable == next.quotaHistoryAvailable else { return false }
        let now = Date()
        let currentMinute = Int(now.timeIntervalSince1970 / 60)
        let currentDay = LocalScanDay.key(now)
        let minuteChanged = renderedMinute != currentMinute
        let nextDailyStale = next.official.map { now.timeIntervalSince($0.fetchedAt) > UsageFreshness.staleSeconds } ?? false
        let dailyTimeChanged = currentDay != renderedDay || nextDailyStale != renderedDailyStale
        func replace(_ id: PanelCardID, changed: Bool, make: () -> NSView?) -> Bool {
            guard changed, panelLayout.visibleOrder.contains(id) else { return true }
            guard let oldView = renderedCards[id], let index = stack.arrangedSubviews.firstIndex(of: oldView) else { return false }
            let focused = contentController.view.window?.firstResponder as? NSView
            let noteHostedInCard = metricNotePopover.isShown && (metricNoteTarget?.isDescendant(of: oldView) ?? false)
            if noteHostedInCard {
                metricNotePopover.performClose(nil)
                metricNoteTarget = nil
            }
            guard let replacement = make() else { return false }
            stack.removeArrangedSubview(oldView)
            oldView.removeFromSuperview()
            stack.insertArrangedSubview(replacement, at: index)
            replacement.widthAnchor.constraint(equalToConstant: panelWidth - 32).isActive = true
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
                    type(of: $0) === type(of: focused)
                        && $0.accessibilityLabel() == focused.accessibilityLabel() && $0.tag == focused.tag
                }) { standIn.window?.makeFirstResponder(standIn) }
            }
            return true
        }
        guard replace(.quota, changed: old.quotas != next.quotas, make: { QuotaCardSectionView(quotas: next.quotas) }),
              replace(.resetCards, changed: old.resetCards != next.resetCards, make: {
                  next.resetCards.map { ResetCardSectionView(model: $0, target: self, action: #selector(requestUseReset)) }
              }),
              replace(.tibo, changed: old.tibo != next.tibo, make: { next.tibo.map { self.makeTiboSection($0) } }),
              replace(.tokens, changed: old.codexTokens != next.codexTokens, make: {
                  self.makeCardSection(TokenSectionView(model: next.codexTokens, expanded: self.codexExpanded,
                      expandedBuckets: self.expandedCodexBuckets, target: self, action: #selector(toggleCodex),
                      bucketAction: #selector(toggleCodexBucket(_:))))
              }),
              replace(.response, changed: old.responseSection != next.responseSection, make: {
                  self.makeCardSection(PeriodSectionView(model: next.responseSection, selectedIndex: self.responsePeriod,
                      expanded: self.responseExpanded, target: self, action: #selector(toggleResponse),
                      chipAction: #selector(toggleResponsePeriod(_:)), noteAction: #selector(toggleMetricNote(_:))))
              }),
              replace(.cache, changed: old.cacheSection != next.cacheSection, make: {
                  self.makeCardSection(PeriodSectionView(model: next.cacheSection, selectedIndex: self.cachePeriod,
                      expanded: self.cacheExpanded, target: self, action: #selector(toggleCache),
                      chipAction: #selector(toggleCachePeriod(_:))))
              }),
              replace(.daily, changed: old.official != next.official || old.officialError != next.officialError || old.officialTodayFill != next.officialTodayFill || (dailyExpanded && dailyTimeChanged), make: {
                  let chart = self.renderedCards[.daily].flatMap { descendants($0).compactMap { $0 as? DailyUsageChart }.first }
                  if let chart = chart, let parent = chart.superview as? NSStackView {
                      parent.removeArrangedSubview(chart)
                      chart.removeFromSuperview()
                  }
                  return self.makeCardSection(self.makeDailySection(next, reusing: chart))
              }),
              replace(.tools, changed: old.tools != next.tools, make: { self.makeCardSection(self.makeToolSection(next)) }) else { return false }
        if (old.quotaHistory != next.quotaHistory || minuteChanged),
           let history = descendants(stack).compactMap({ $0 as? QuotaCycleHistoryView }).first {
            let historyNow = isPreviewMode ? Date(timeIntervalSince1970: 1_793_897_600) : now
            history.update(snapshot: next.quotaHistory, now: historyNow)
        }
        if old.title != next.title || old.plan != next.plan || old.email != next.email ||
           old.version != next.version ||
           (old.updateItem == nil) != (next.updateItem == nil) ||
           !UsagePanelModel.sameMenuItem(old.refreshItem, next.refreshItem) ||
           old.quotaLastOKText != next.quotaLastOKText ||
           old.sevenDayErrorLine != next.sevenDayErrorLine ||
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

    private func installChrome(model: UsagePanelModel) {
        clear(container: headerContainer)
        clear(container: footerContainer)

        let header = PanelHeaderView(model: model, settingsTarget: self, settingsAction: #selector(showPanelSettingsMenu(_:)),
                                     accountTarget: self, accountAction: #selector(showAccountSwitcherMenu(_:)))
        let headerLine = PanelUI.separator()
        headerContainer.addSubview(header)
        headerContainer.addSubview(headerLine)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -16),
            headerLine.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            headerLine.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 16),
            headerLine.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -16),
            headerLine.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor)
        ])

        let footerLine = PanelUI.separator()
        let footer = PanelFooterView(model: model, updateMessage: updateMessage, target: self, buttonFactory: makeActionButton)
        footerContainer.addSubview(footerLine)
        footerContainer.addSubview(footer)
        NSLayoutConstraint.activate([
            footerLine.topAnchor.constraint(equalTo: footerContainer.topAnchor),
            footerLine.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 16),
            footerLine.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -16),
            footer.topAnchor.constraint(equalTo: footerLine.bottomAnchor, constant: 8),
            footer.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: footerContainer.bottomAnchor, constant: -12)
        ])
    }

    private func addContentRow(_ view: NSView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalToConstant: panelWidth - 32).isActive = true
    }

    private func rebuildContent() {
        guard let model = model else { return }
        let now = Date()
        renderedModel = model
        renderedMinute = Int(now.timeIntervalSince1970 / 60)
        renderedDay = LocalScanDay.key(now)
        renderedDailyStale = model.official.map { now.timeIntervalSince($0.fetchedAt) > UsageFreshness.staleSeconds } ?? false
        renderedUpdateProgressActive = UpdateProgressController.shared.isActive
        // 口径说明浮窗跨重建：行重建会摘掉锚点按钮，先记录开合并主动收起，重建完成后重锚定。
        let metricNoteWasShown = metricNotePopover.isShown
        if metricNoteWasShown {
            metricNotePopover.performClose(nil)
            metricNoteTarget = nil
        }
        // 设置页打开时的 10s 重建：编辑器实例被复用，但移窗会打断焦点，先记录、加回后恢复。
        var settingsFocusOwner: NSView?
        if showingCardSettings, let owner = contentController.view.window?.firstResponder as? NSView {
            var current: NSView? = owner
            while let view = current {
                if view === cardSettingsEditor { settingsFocusOwner = owner; break }
                current = view.superview
            }
        }
        installChrome(model: model)
        renderedCards.removeAll()
        for row in stack.arrangedSubviews {
            stack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        // 更新进行中：原按钮位置换成进度行（重开面板也在此恢复）；空闲时才显示更新按钮
        if UpdateProgressController.shared.isActive {
            let progressRow = UpdateProgressRowView()
            progressRow.onHeightMayChange = { [weak self] in
                guard let self = self, self.isOpen,
                      let button = self.anchorButton, let window = button.window else { return }
                self.layoutPanel(anchoredTo: button, buttonWindow: window)
            }
            addContentRow(progressRow)
        } else if let confirmation = updateConfirmation {
            addContentRow(makeUpdateConfirmation(tag: confirmation.tag, notes: confirmation.notes))
        } else if let update = model.updateItem {
            let button = makeActionButton(update, .prominent)
            button.heightAnchor.constraint(equalToConstant: 30).isActive = true
            addContentRow(button)
        }
        if showingCardSettings {
            addContentRow(makeCardSettingsSection())
            settingsFocusOwner?.window?.makeFirstResponder(settingsFocusOwner)
        } else {
            let visible = panelLayout.visibleOrder
            if visible.isEmpty {
                addContentRow(makeEmptyCardsState())
            } else {
                for id in visible {
                    let oldCount = stack.arrangedSubviews.count
                    switch id {
                    case .quota:
                        addContentRow(QuotaCardSectionView(quotas: model.quotas))
                    case .resetCards:
                        if let reset = model.resetCards {
                            addContentRow(ResetCardSectionView(model: reset, target: self, action: #selector(requestUseReset)))
                        }
                    case .tibo:
                        if let tibo = model.tibo {
                            addContentRow(makeTiboSection(tibo))
                        }
                    case .tokens:
                        addContentRow(makeCardSection(TokenSectionView(model: model.codexTokens, expanded: codexExpanded,
                            expandedBuckets: expandedCodexBuckets, target: self, action: #selector(toggleCodex),
                            bucketAction: #selector(toggleCodexBucket(_:)))))
                    case .response:
                        addContentRow(makeCardSection(PeriodSectionView(model: model.responseSection, selectedIndex: responsePeriod,
                            expanded: responseExpanded, target: self, action: #selector(toggleResponse),
                            chipAction: #selector(toggleResponsePeriod(_:)), noteAction: #selector(toggleMetricNote(_:)))))
                    case .cache:
                        addContentRow(makeCardSection(PeriodSectionView(model: model.cacheSection, selectedIndex: cachePeriod,
                            expanded: cacheExpanded, target: self, action: #selector(toggleCache),
                            chipAction: #selector(toggleCachePeriod(_:)))))
                    case .daily:
                        addContentRow(makeCardSection(makeDailySection(model)))
                    case .quotaHistory:
                        addContentRow(makeCardSection(makeQuotaHistorySection(model)))
                    case .tools:
                        addContentRow(makeCardSection(makeToolSection(model)))
                    }
                    if stack.arrangedSubviews.count > oldCount { renderedCards[id] = stack.arrangedSubviews.last }
                }
            }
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
        let card = PanelCardView(padding: 8)
        PanelUI.addFullWidth(content, to: card.contentStack)
        return card
    }

    // MARK: - 面板设置（⚙ 设置菜单：外观与布局 + 通用设置）

    private func persistPanelLayout() {
        guard !isPreviewMode else { return }
        panelLayout.save()
    }

    /// ⚙ 设置菜单：外观与布局（卡片显示与排序 + 背景样式）与通用设置（悬停自动展开 +
    /// 开机自启）两组，末项退出（⌘Q）。底栏退出按钮移除后的唯一退出入口之一。
    private func makePanelSettingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        // 分组标题：禁用、无 action，仅作视觉分组
        func groupHeader(_ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ])
            return item
        }
        menu.addItem(groupHeader("外观与布局"))
        let cards = NSMenuItem(title: "卡片显示与排序…", action: #selector(showCardSettings), keyEquivalent: "")
        cards.target = self
        cards.isEnabled = !showingCardSettings
        menu.addItem(cards)
        // 父项标题携带当前态；submenu 项由 makeBackgroundStyleMenu 提供（含当前勾选）
        let background = NSMenuItem(title: "背景样式（\(backgroundStyle.menuTitle)）", action: nil, keyEquivalent: "")
        background.submenu = makeBackgroundStyleMenu()
        menu.addItem(background)
        menu.addItem(.separator())
        menu.addItem(groupHeader("通用设置"))
        let hover = NSMenuItem(title: "悬停自动展开", action: #selector(toggleHoverPanel), keyEquivalent: "")
        hover.target = self
        hover.state = panelHoverEnabled ? .on : .off
        menu.addItem(hover)
        // 「开机自启」唯一入口（底部 checkbox 已移除）：model.loginItem 携带
        // title/action/state（preview 基线 .on，不触真实 LaunchAgent），点击由 AppDelegate.onToggleLogin 处理
        let login = NSMenuItem(title: "开机自启", action: nil, keyEquivalent: "")
        login.action = model?.loginItem.action
        login.target = model?.loginItem.target
        login.state = model?.loginItem.state ?? (isPreviewMode ? .on : .off)
        menu.addItem(login)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 CodexUsage", action: #selector(AppDelegate.onQuit), keyEquivalent: "q")
        quit.keyEquivalentModifierMask = .command
        quit.target = NSApp.delegate
        menu.addItem(quit)
        return menu
    }

    /// ⚙ 设置菜单：右缘对齐按钮、在其下方 6pt
    @objc private func showPanelSettingsMenu(_ sender: NSButton) {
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
            guard let account = entry.representedObject as? AccountMenuEntry else { continue }
            entry.attributedTitle = entry === item ? account.highlighted : account.normal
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
    func accountMenuButtonForPreview() -> NSButton? {
        descendants(contentController.view).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "切换账号" }
    }

    /// 页头里的文字（回归断言：切换账号后邮箱跟着变）
    func headerTextsForPreview() -> [String] {
        descendants(headerContainer).compactMap { ($0 as? NSTextField)?.stringValue }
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
        guard let button = accountMenuButtonForPreview() else { return "account button missing" }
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
        guard isOpen, let button = accountMenuButtonForPreview(), button.window != nil else {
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

    @objc private func toggleHoverPanel() {
        // 运行时状态以控制器为准翻转；生产同步落盘偏好，preview 不写生产 UserDefaults
        let next = !(hoverController?.isEnabled ?? true)
        if !isPreviewMode { PanelHoverPreference.save(next) }
        hoverController?.setEnabled(next)
    }

    /// ⚙ 设置菜单悬停开关的离线回归：item 存在且接线正确、state 与呈现状态一致、
    /// 翻转即时改运行时状态且 preview 不落盘（偏好键原值前后不变，允许既有生产值存在）。
    func verifyHoverSettingsToggleForPreview() -> Bool {
        let menu = makePanelSettingsMenu()
        guard let item = menu.items.first(where: { $0.title == "悬停自动展开" }),
              item.action == #selector(toggleHoverPanel), item.target === self else { return false }
        guard item.state == (panelHoverEnabled ? .on : .off) else { return false }
        guard let controller = hoverController else { return false }
        let persistedBefore = UserDefaults.standard.bool(forKey: PanelHoverPreference.defaultsKey)
        let wasEnabled = controller.isEnabled
        toggleHoverPanel()
        guard controller.isEnabled == !wasEnabled else { return false }
        toggleHoverPanel()
        guard controller.isEnabled == wasEnabled else { return false }
        // preview 不落盘：布尔值前后不变（若存在既有生产值，同样必须保持原样）
        guard isPreviewMode,
              UserDefaults.standard.bool(forKey: PanelHoverPreference.defaultsKey) == persistedBefore else { return false }
        return true
    }

    @objc private func showCardSettings() {
        showingCardSettings = true
        refreshPanelLayout()
        // 打开设置页必须接管焦点：否则焦点残留 ⚙ 设置按钮，Space 会再次弹菜单，
        // 菜单跟踪期间 transient Popover 失 key 被关闭（真实按键验收发现的缺陷）。
        func scan(_ view: NSView) -> PanelCardSettingsView? {
            if let editor = view as? PanelCardSettingsView { return editor }
            for subview in view.subviews {
                if let found = scan(subview) { return found }
            }
            return nil
        }
        if let editor = scan(contentController.view) {
            editor.initialKeyView.window?.makeFirstResponder(editor.initialKeyView)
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
        // 10s 数据刷新会整体重建面板；设置页打开期间复用同一编辑器，避免打断键盘操作。
        let editor: PanelCardSettingsView
        if let existing = cardSettingsEditor {
            editor = existing
            cardSettingsWidthConstraint?.isActive = false
            cardSettingsWidthConstraint = nil
        } else {
            editor = PanelCardSettingsView(layout: panelLayout)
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
        let heading = PanelSectionHeading.make(title: "额度周期回顾", symbol: PanelVisuals.historySymbol,
            color: PanelAccent.codex.color, expanded: quotaHistoryUI.expanded, target: self,
            action: #selector(toggleQuotaHistory), toolTip: "根据额度实际观测轮次记录；开始和结束可能不精确")
        PanelUI.addFullWidth(heading, to: root)
        if quotaHistoryUI.expanded {
            PanelUI.addFullWidth(QuotaCycleHistoryView(snapshot: model.quotaHistory, available: model.quotaHistoryAvailable, state: quotaHistoryUI,
                now: CommandLine.arguments.contains(where: { $0.hasPrefix("--visual-preview") }) ? Date(timeIntervalSince1970: 1_793_897_600) : Date()), to: root)
        }
        return root
    }
    func resetQuotaHistoryAccount() { quotaHistoryUI.reset(); renderedModel = nil }
    @objc private func toggleQuotaHistory() { quotaHistoryUI.expanded.toggle(); refreshPanelLayout() }

    private func makeDailySection(_ model: UsagePanelModel, reusing chart: DailyUsageChart? = nil) -> NSView {
        let root = PanelUI.stack(spacing: 6)
        let heading = PanelSectionHeading.make(title: "用量简析", symbol: PanelVisuals.dailySymbol,
            color: PanelAccent.codex.color, expanded: dailyExpanded, target: self,
            action: #selector(toggleDaily), toolTip: "官方账号累计和每日 Token；覆盖范围与源时区尚未确认")
        PanelUI.addFullWidth(heading, to: root)
        guard dailyExpanded else { return root }
        let total = PanelUI.label(Fmt.tokensAbbr(model.official?.lifetime), size: 19, weight: .semibold, monospacedDigits: true)
        // PRD 5.1：悬停可读未缩写总数、来源与最近成功查询时间
        if let snapshot = model.official, let lifetime = snapshot.lifetime {
            total.toolTip = String(format: "%.0f Token · 来源：官方账号用量 · 最后成功 %@", lifetime, Fmt.time(snapshot.fetchedAt))
        } else {
            total.toolTip = "暂无累计数据"
        }
        let totalRow = PanelUI.stack(orientation: .horizontal, alignment: .firstBaseline, spacing: 7)
        totalRow.heightAnchor.constraint(equalToConstant: 28).isActive = true
        totalRow.addArrangedSubview(total)
        totalRow.addArrangedSubview(PanelUI.label("累计 Token", size: 10, color: .secondaryLabelColor, wrapping: false))
        totalRow.addArrangedSubview(PanelUI.spacer())
        PanelUI.addFullWidth(totalRow, to: root)
        let dailyChart = chart ?? DailyUsageChart(snapshot: model.official, scannedToday: model.officialTodayFill)
        if chart != nil { dailyChart.update(snapshot: model.official, scannedToday: model.officialTodayFill) }
        PanelUI.addFullWidth(dailyChart, to: root)
        let compared = UsageComparison.evaluate(snapshot: model.official, now: Date(), todayFill: model.officialTodayFill)
        func comparisonColor(_ value: UsageComparison.Value) -> NSColor {
            if case .percent(let amount) = value { return amount < 0 ? RemainingColorTier.green.color() : PanelAccent.codex.color }
            if case .fromZero = value { return PanelAccent.codex.color }
            return .secondaryLabelColor
        }
        let comparison = PanelComparisonStack(pairs: [
            ("日环比", compared.0.value.text, comparisonColor(compared.0.value), compared.0.description),
            ("7日环比", compared.1.value.text, comparisonColor(compared.1.value), compared.1.description)
        ])
        PanelUI.addFullWidth(comparison, to: root)
        if let error = model.officialError { PanelUI.addFullWidth(PanelUI.label(error, size: 10, color: .secondaryLabelColor), to: root) }
        if let snapshot = model.official, Date().timeIntervalSince(snapshot.fetchedAt) > UsageFreshness.staleSeconds {
            PanelUI.addFullWidth(PanelUI.label("数据已过期 · 最后成功 \(Fmt.dayTime(snapshot.fetchedAt))", size: 10, color: .secondaryLabelColor), to: root)
        }
        return root
    }

    private func makeToolSection(_ model: UsagePanelModel) -> NSView {
        let root = PanelUI.stack(spacing: 4)
        let periods: NSStackView? = externalExpanded ? PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4) : nil
        if let periods = periods {
            for (index, label) in ["今天", "7天", "30天"].enumerated() {
                periods.addArrangedSubview(ToolPeriodButton(title: label, index: index, selected: index == toolPeriod,
                                                           target: self, action: #selector(selectToolPeriod(_:))))
            }
        }
        let header = PanelSectionHeading.make(title: "工具明细", symbol: "list.bullet",
            color: PanelAccent.codex.color, expanded: externalExpanded, target: self,
            action: #selector(toggleExternal), accessory: periods)
        PanelUI.addFullWidth(header, to: root)
        guard externalExpanded else { return root }
        let items = model.tools.indices.contains(toolPeriod) ? model.tools[toolPeriod] : (model.tools.first ?? [])
        let total = items.reduce(0.0) { $0 + ($1.total ?? 0) }
        if !items.contains(where: { ($0.total ?? 0) > 0 }) {
            PanelUI.addFullWidth(PanelUI.label("该周期暂无可统计用量", size: 11, color: .secondaryLabelColor), to: root)
        }
        // 每个工具用不同颜色，方便一眼区分占比
        let toolColors: [NSColor] = [
            PanelAccent.codex.color,
            PanelAccent.external.color,
            NSColor.systemTeal,
            NSColor.systemPurple,
        ]
        for (itemIndex, item) in items.enumerated() where (item.total ?? 0) > 0 || item.status == .failed {
            let barColor = toolColors[itemIndex % toolColors.count]
            let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
            let name = PanelUI.label(item.name, size: 11, wrapping: false); name.widthAnchor.constraint(equalToConstant: 76).isActive = true
            row.addArrangedSubview(name)
            let bar = UsageShareBar(fraction: total > 0 ? (item.total ?? 0) / total : 0, color: barColor)
            row.addArrangedSubview(bar)
            let value = PanelUI.label(Fmt.tokensAbbr(item.total), size: 11, wrapping: false, monospacedDigits: true); value.alignment = .right; value.widthAnchor.constraint(equalToConstant: 52).isActive = true
            row.addArrangedSubview(value)
            let share = total > 0 ? Int(round((item.total ?? 0) / total * 100)) : 0
            row.toolTip = "占比 \(share)% · 输入 \(Fmt.tokensAbbr(item.input)) · 输出 \(Fmt.tokensAbbr(item.output)) · \(item.status.text)"
            PanelUI.addFullWidth(row, to: root)
        }
        return root
    }
    @objc private func selectToolPeriod(_ sender: NSButton) {
        guard (0..<3).contains(sender.tag) else { return }
        let restoreFocus = sender.window?.firstResponder === sender
        toolPeriod = sender.tag
        refreshPanelLayout()
        if restoreFocus {
            if let button = descendants(stack).compactMap({ $0 as? ToolPeriodButton }).first(where: { $0.tag == toolPeriod }) {
                button.window?.makeFirstResponder(button)
            }
        }
    }

    func showUpdateConfirmation(tag: String, notes: String) {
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

    @objc private func cancelUpdateConfirmation() { updateConfirmation = nil; refreshPanelLayout() }
    @objc private func confirmUpdate() {
        guard let confirmation = updateConfirmation else { return }
        updateConfirmation = nil
        onConfirmUpdate?(confirmation.tag, confirmation.notes)
        refreshPanelLayout()
    }

    func verifyBackgroundForPreview() -> Bool {
        let original = backgroundStyle
        defer { backgroundStyle = original; applyBackgroundStyle() }
        // Preview mode never persists the selected value.
        for style in PanelBackgroundStyle.allCases {
            if style == .liquidGlass && !Self.supportsLiquidGlass { continue }
            let item = NSMenuItem(); item.representedObject = style.rawValue
            selectBackgroundStyle(item)
            let expected = style.effective(liquidSupported: Self.supportsLiquidGlass,
                reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
            guard backgroundStyle == style, solid.isHidden == (expected != .solid),
                  effect.isHidden == (expected != .classicMaterial) else { return false }
        }
        return true
    }

    func verifyConfirmationForPreview() -> Bool {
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
        func findTextScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView is NSTextView { return scroll }
            for subview in view.subviews { if let found = findTextScroll(subview) { return found } }
            return nil
        }
        contentController.view.layoutSubtreeIfNeeded()
        guard let notes = findTextScroll(stack), let document = notes.documentView,
              document.frame.height > notes.contentView.bounds.height else { return false }
        notes.contentView.scroll(to: NSPoint(x: 0, y: document.frame.height - notes.contentView.bounds.height))
        guard notes.contentView.bounds.origin.y > 0 else { return false }
        if let model = model { update(model: model) }
        guard notes.contentView.bounds.origin.y > 0 else { return false }
        popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        return updateConfirmation == nil && calls.count == 1
    }

    /// 卡片设置页离线回归：菜单结构、焦点交接、Space 键不关面板、显隐/排序/恢复默认与完成重建。
    func verifyPanelSettingsForPreview() -> Bool {
        func editor() -> PanelCardSettingsView? { descendants(contentController.view).compactMap { $0 as? PanelCardSettingsView }.first }
        func fail(_ message: String) -> Bool { print("CODEX_CARD_SETTINGS \(message)"); return false }

        // ⚙ 设置菜单：两组分组标题 + 九项结构；未进入设置页时入口可用
        let menu = makePanelSettingsMenu()
        guard menu.items.map(\.title) == ["外观与布局", "卡片显示与排序…", "背景样式（\(backgroundStyle.menuTitle)）", "", "通用设置", "悬停自动展开", "开机自启", "", "退出 CodexUsage"],
              !menu.items[0].isEnabled, !menu.items[4].isEnabled, menu.items[1].isEnabled,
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

        // 打开设置页：焦点必须落在首行复选框上（焦点残留 ⚙ 设置按钮会让 Space 重弹菜单并关闭面板）
        showCardSettings()
        guard showingCardSettings, let settings = editor() else { return fail("settings page missing") }
        guard let window = contentController.view.window, window.firstResponder === settings.initialKeyView else {
            return fail("focus handoff")
        }

        // Space 触发首行复选框：面板保持打开，显隐状态随之切换
        guard let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                isARepeat: false, keyCode: 49) else { return fail("space event") }
        window.sendEvent(space)
        guard isOpen, panelLayout.isVisible(.quota) == false else { return fail("space toggle") }
        window.sendEvent(space)
        guard isOpen, panelLayout.isVisible(.quota) else { return fail("space untoggle") }

        // 排序：把「工具明细」上移，原末位「缓存命中」保持殿后（9 卡默认末两位 = 模型响应、缓存命中）；
        // 重建行后焦点必须落回同一行的上移按钮
        guard let toolsUp = descendants(settings).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == "上移工具明细" }),
              toolsUp.isEnabled, let focusWindow = toolsUp.window else { return fail("up button") }
        toolsUp.performClick(nil)
        guard panelLayout.visibleOrder.last == .cache else { return fail("move up") }
        let movedFocus = descendants(settings).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == "上移工具明细" })
        guard let movedFocus, focusWindow.firstResponder === movedFocus, movedFocus.isEnabled else {
            return fail("focus restore after move")
        }

        // 10s 数据刷新重建面板：编辑器实例被复用，行内焦点必须原样保留
        guard let model = model, let focusedControl = focusWindow.firstResponder as? NSView else { return fail("model") }
        update(model: model)
        guard focusWindow.firstResponder === focusedControl, isOpen, editor() != nil else {
            return fail("focus across rebuild")
        }

        // 隐藏两张卡并「完成」：重建后实际卡片随之变化（9 卡默认 − 隐藏 2 = 7）
        panelLayout.setVisible(false, for: .daily)
        panelLayout.setVisible(false, for: .tools)
        finishCardSettings()
        guard !showingCardSettings, editor() == nil else { return fail("finish") }
        stack.layoutSubtreeIfNeeded()
        let cards = stack.arrangedSubviews.compactMap { $0 as? PanelCardView }
        guard cards.count == 7, verifyCardLayoutForPreview() else { return fail("rebuild after finish count=\(cards.count)") }

        // 重开设置页：内存布局保留（隐藏与顺序都在）
        showCardSettings()
        guard let reopened = editor(), reopened.layout.isVisible(.daily) == false,
              reopened.layout.visibleOrder.last == .cache else { return fail("layout retained") }

        // 恢复默认 + 完成：回到 9 卡默认布局
        guard let reset = descendants(reopened).compactMap({ $0 as? NSButton }).first(where: { $0.title == "恢复默认卡片布局" }) else {
            return fail("reset button")
        }
        reset.performClick(nil)
        guard panelLayout == .default else { return fail("reset layout") }
        finishCardSettings()
        stack.layoutSubtreeIfNeeded()
        let restored = stack.arrangedSubviews.compactMap { $0 as? PanelCardView }
        guard restored.count == 9, verifyCardLayoutForPreview() else { return fail("restored count=\(restored.count)") }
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
        if !CommandLine.arguments.contains(where: { $0.hasPrefix("--visual-preview") }) {
            UserDefaults.standard.set(style.rawValue, forKey: PanelBackgroundStyle.defaultsKey)
        }
        applyBackgroundStyle()
    }

    private func refreshPanelLayout() {
        // 就地重建时保持滚动位置并禁用隐式动画：每 10s 后台刷新重建面板内容不打扰阅读（KimiUsage 同款）
        let previousOrigin = scrollView.contentView.bounds.origin
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rebuildContent()
        if let button = anchorButton, let window = button.window, isOpen {
            layoutPanel(anchoredTo: button, buttonWindow: window)
            let clip = scrollView.contentView
            let desired = NSRect(origin: previousOrigin, size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(desired).origin)
            scrollView.reflectScrolledClipView(clip)
        }
        CATransaction.commit()
    }
    @objc private func toggleCodex() { codexExpanded.toggle(); refreshPanelLayout() }
    @objc private func toggleExternal() { externalExpanded.toggle(); refreshPanelLayout() }
    @objc private func toggleDaily() { dailyExpanded.toggle(); refreshPanelLayout() }
    @objc private func toggleResponse() { responseExpanded.toggle(); refreshPanelLayout() }
    @objc private func toggleCache() { cacheExpanded.toggle(); refreshPanelLayout() }
    @objc private func toggleCodexBucket(_ sender: NSButton) {
        expandedCodexBuckets = toggledBucket(sender.tag, expanded: expandedCodexBuckets)
        refreshPanelLayout()
    }
    // 卡头周期筛选 chips（GlmUsage 同款）：切换后重建并恢复同位置焦点（对齐工具明细 selectToolPeriod）。
    @objc private func toggleResponsePeriod(_ sender: NSButton) {
        guard (0..<3).contains(sender.tag), sender.tag != responsePeriod else { return }
        let restoreFocus = sender.window?.firstResponder === sender
        responsePeriod = sender.tag
        refreshPanelLayout()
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
        refreshPanelLayout()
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
    @objc fileprivate func requestUseReset() { onUseReset?() }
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

    private func makeTiboSection(_ model: UsagePanelModel.TiboSection) -> NSView {
        let card = PanelCardView(padding: 8)
        let header = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        header.addArrangedSubview(PanelUI.label("Tibo 重置动态", size: 12, weight: .semibold, wrapping: false))
        header.addArrangedSubview(PanelUI.spacer())
        PanelUI.addFullWidth(header, to: card.contentStack)
        for row in model.rows {
            // confirmed 行：checkmark.circle.fill + 文字横排，与面板 SF Symbol 体系一致
            if row.confirmed {
                let rowStack = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 5)
                let icon = PanelUI.symbol("checkmark.circle.fill", size: 12, color: .systemGreen)
                rowStack.addArrangedSubview(icon)
                if let item = row.item {
                    let btn = makeActionButton(item, .plain, title: row.text)
                    rowStack.addArrangedSubview(btn)
                } else {
                    rowStack.addArrangedSubview(PanelUI.label(row.text, size: 12))
                }
                PanelUI.addFullWidth(rowStack, to: card.contentStack)
            } else {
                let view: NSView
                if let item = row.item {
                    view = makeActionButton(item, .plain, title: row.text)
                } else {
                    view = PanelUI.label(row.text, size: 12)
                }
                PanelUI.addFullWidth(view, to: card.contentStack)
            }
        }
        for notice in PanelUI.notices(model.notices) {
            PanelUI.addFullWidth(notice, to: card.contentStack)
        }
        return card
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
            : (subtle ? PanelAccent.codex.color : .labelColor)
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: prominent ? .semibold : (subtle ? .medium : .regular)),
            .foregroundColor: textColor
        ])
        button.setButtonType(.momentaryChange)
        button.isBordered = false
        (button.cell as? NSButtonCell)?.highlightsBy = []
        button.cell?.wraps = true
        button.cell?.lineBreakMode = .byWordWrapping
        // subtleAccent 目前仅 footer 刷新 pill 使用，由调用方以相等约束定高（28）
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

    func expandToolsForPreview() { externalExpanded = true }
    func collapseDailyForPreview() { dailyExpanded = false }
    /// 底栏 chrome 离线回归：版本胶囊 / 更新时间 / 刷新 pill 三件套接线与文案；
    /// 退出已迁入 ⚙ 设置菜单，底栏不得残留任何直连 onQuit 的按钮。
    func verifyFooterChromeForPreview() -> Bool {
        contentController.view.layoutSubtreeIfNeeded()
        let buttons = descendants(footerContainer).compactMap { $0 as? PanelActionButton }
        let versionID = NSUserInterfaceItemIdentifier("CodexRole.footer.version")
        let updatedAtID = NSUserInterfaceItemIdentifier("CodexRole.footer.updatedAt")
        let refreshID = NSUserInterfaceItemIdentifier("CodexRole.footer.refresh")
        guard let version = buttons.first(where: { $0.identifier == versionID }) else { return false }
        guard version.target === self, version.action == #selector(requestUpdateCheck),
              version.toolTip?.contains("点击检查更新") == true else { return false }
        guard descendants(footerContainer).contains(where: { $0.identifier == updatedAtID }) else { return false }
        guard let refresh = buttons.first(where: { $0.identifier == refreshID }) else { return false }
        // onRefresh 是 AppDelegate 私有方法，编译期拿不到 #selector，用运行时字符串比对
        guard refresh.target === self, refresh.menuItem?.action == NSSelectorFromString("onRefresh"),
              refresh.isEnabled, refresh.keyEquivalent == "r",
              refresh.keyEquivalentModifierMask == .command,
              refresh.title.contains("数据刷新") else { return false }
        guard !buttons.contains(where: {
            $0.action == #selector(AppDelegate.onQuit) || $0.menuItem?.action == #selector(AppDelegate.onQuit)
        }) else { return false }
        return true
    }
    /// events 测试用：读取刷新 pill 当前合成标题（含附件符前缀，用 contains 判定状态）。
    func footerRefreshTitleForPreview() -> String? {
        contentController.view.layoutSubtreeIfNeeded()
        return descendants(footerContainer).compactMap { $0 as? PanelActionButton }
            .first(where: { $0.identifier?.rawValue == "CodexRole.footer.refresh" })?.attributedTitle.string
    }
    /// 截图辅助：展示原位卡片设置页（不参与事件断言）。
    func showCardSettingsForPreview() { showCardSettings() }
    func expandAllTokenBucketsForPreview() {
        expandedCodexBuckets = [0, 1, 2]
        responseExpanded = true
        cacheExpanded = true
        refreshPanelLayout()
    }

    /// 业务模块均使用原生卡片；期望卡片集合由当前布局（显隐 + 顺序）与数据可用性共同决定。
    func verifyCardLayoutForPreview() -> Bool {
        stack.layoutSubtreeIfNeeded()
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
                ok = card is QuotaCardSectionView
                    && inner.compactMap({ $0 as? QuotaWindowView }).count == model.quotas.count
            case .resetCards: ok = card is ResetCardSectionView
            case .tibo: ok = inner.contains(where: { ($0 as? NSTextField)?.stringValue == "Tibo 重置动态" })
            case .tokens: ok = inner.contains(where: { $0 is TokenSectionView })
            case .cache:
                ok = inner.contains(where: { $0 is PeriodSectionView })
                    && inner.filter({ $0 is ToolPeriodButton }).count == 3
            case .response:
                ok = inner.contains(where: { $0 is PeriodSectionView })
                    && inner.filter({ $0 is ToolPeriodButton }).count == 3
                    && inner.contains(where: { ($0 as? NSButton)?.accessibilityLabel() == "口径说明" })
            case .daily:
                let buttons = inner.compactMap { $0 as? PanelDisclosureButton }.filter { $0.action == #selector(toggleDaily) }
                ok = buttons.count == 2
            case .quotaHistory:
                let buttons = inner.compactMap { $0 as? PanelDisclosureButton }.filter { $0.action == #selector(toggleQuotaHistory) }
                if quotaHistoryUI.expanded { historyCardHeight = card.frame.height }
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
        if quotaHistoryUI.expanded, let height = historyCardHeight, abs(height - 178) > 0.01 {
            print("CODEX_CARD_LAYOUT quota height=\(height)"); return false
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
        guard let close = heading(), click(close), !quotaHistoryUI.expanded,
              descendants(stack).compactMap({ $0 as? QuotaCycleChart }).isEmpty,
              let open = heading(), click(open), quotaHistoryUI.expanded,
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
        toggleExternal()
        // 卡头周期筛选 chips 现在有三组（工具明细/模型响应/缓存命中），按 accessibility 前缀取本组断言。
        func periods() -> [ToolPeriodButton] {
            descendants(stack).compactMap { $0 as? ToolPeriodButton }
                .filter { $0.accessibilityLabel()?.hasPrefix("工具明细") == true }.sorted { $0.tag < $1.tag }
        }
        guard externalExpanded, periods().count == 3 else { return false }
        periods()[2].performClick(nil)
        guard toolPeriod == 2, externalExpanded, expandedCodexBuckets == [0, 2], periods()[2].accessibilityValue() as? Int == 1 else { return false }
        guard window.makeFirstResponder(periods()[1]) else { return false }
        window.sendEvent(space)
        guard toolPeriod == 1, externalExpanded, expandedCodexBuckets == [0, 2] else { return false }
        toggleExternal()
        guard !externalExpanded, periods().isEmpty, toolPeriod == 1 else { return false }
        toggleExternal()
        guard externalExpanded, periods().count == 3, periods()[1].accessibilityValue() as? Int == 1 else { return false }
        // 「模型响应」卡头 chips：切换周期 + 选中态 + 不重选 no-op。
        func responseChips() -> [ToolPeriodButton] {
            descendants(stack).compactMap { $0 as? ToolPeriodButton }
                .filter { $0.accessibilityLabel()?.hasPrefix("模型响应") == true }.sorted { $0.tag < $1.tag }
        }
        guard responseChips().count == 3, responseChips()[1].accessibilityValue() as? Int == 1 else { return false }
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
            descendants(stack).compactMap { $0 as? PanelDisclosureButton }.filter { $0.action == #selector(toggleDaily) }
        }
        guard dailyButtons().count == 2 else { return false }
        dailyButtons()[0].performClick(nil)
        guard !dailyExpanded, descendants(stack).compactMap({ $0 as? DailyUsageChart }).isEmpty else { return false }
        update(model: model)
        guard !dailyExpanded, toolPeriod == 1, externalExpanded, expandedCodexBuckets == [0, 2],
              dailyButtons().count == 2, verifyCardLayoutForPreview() else { return false }
        guard window.makeFirstResponder(dailyButtons()[1]) else { return false }
        window.sendEvent(space)
        return dailyExpanded && descendants(stack).compactMap({ $0 as? DailyUsageChart }).count == 1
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
    func prepareReopenStateForPreview() { if dailyExpanded { toggleDaily() } }
    func verifyReopenStateForPreview() -> Bool {
        let intact = !dailyExpanded && externalExpanded && toolPeriod == 1
            && expandedCodexBuckets == [0, 2] && verifyCardLayoutForPreview()
        if !dailyExpanded { toggleDaily() }
        return intact
    }

    func verifyChartInteractionsForPreview() -> Bool {
        guard let chart = descendants(stack).compactMap({ $0 as? DailyUsageChart }).first,
              let window = chart.window else { return false }
        chart.scrollToVisible(chart.bounds)
        chart.updateTrackingAreas()
        func move(_ index: Int) -> Bool {
            let point = chart.convert(NSPoint(x: chart.bounds.width * (CGFloat(index) + 0.5) / 30, y: 45), to: nil)
            guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0) else { return false }
            chart.mouseMoved(with: event)
            return chart.selectedIndexForPreview == index && chart.hoverWithinBoundsForPreview
        }
        guard move(0), chart.selectedTextForPreview.contains("暂无数据"),
              move(1), chart.selectedTextForPreview.contains("0 Token"),
              move(2), chart.selectedTextForPreview.contains("无活动记录"),
              move(29), chart.selectedTextForPreview.contains("Token") else { return false }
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
        // .daily 稳定替换分支：只变 officialTodayFill（本机补今日）触发 replace，
        // 验证 chart 实例复用、卡片对象确实换新、选中日与焦点随替换保留
        let oldDailyCard = renderedCards[.daily]
        fixture.officialTodayFill = (fixture.officialTodayFill ?? 0) + 7
        update(model: fixture)
        let charts = descendants(stack).compactMap { $0 as? DailyUsageChart }
        guard charts.count == 1, charts[0] === chart, renderedCards[.daily] !== oldDailyCard,
              let dailyCard = renderedCards[.daily], descendants(dailyCard).contains(where: { $0 === chart }),
              chart.selectedIndexForPreview == 28, window.firstResponder === chart else { return false }
        return true
    }

    /// 固定假数据截图：显示指定日列的浮层并检查其不越界。
    func showChartHoverForPreview(index: Int) -> Bool {
        guard (0..<30).contains(index), let chart = descendants(stack).compactMap({ $0 as? DailyUsageChart }).first,
              let window = chart.window else { return false }
        chart.scrollToVisible(chart.bounds)
        let point = chart.convert(NSPoint(x: chart.bounds.width * (CGFloat(index) + 0.5) / 30, y: 23), to: nil)
        guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0) else { return false }
        chart.mouseMoved(with: event)
        return chart.selectedIndexForPreview == index && chart.hoverWithinBoundsForPreview
    }

    /// 截取完整系统窗口，包含 Popover 箭头与阴影。
    func savePreviewImage(to path: String) -> Bool {
        guard let window = contentController.view.window else { return false }
        return saveWindowImage(windowNumber: window.windowNumber, to: path)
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
        let clip = scrollView.contentView
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: savedScrollOrigin, size: clip.bounds.size)).origin)
        scrollView.reflectScrolledClipView(clip)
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
        let desiredSize = NSSize(width: panelWidth, height: min(fittingHeight, maximumHeight))
        contentController.preferredContentSize = desiredSize
        popover.contentSize = desiredSize
        contentController.view.layoutSubtreeIfNeeded()
    }

    private func installMonitors() {
        removeMonitors()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let location = NSEvent.mouseLocation
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let button = self.anchorButton, let window = button.window,
                   PanelHoverGeometry.containsInclusive(window.convertToScreen(button.convert(button.bounds, to: nil)), location) { return }
                self.close()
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
                        self.finishCardSettings()
                        return nil
                    }
                    if self.updateConfirmation != nil {
                        self.cancelUpdateConfirmation()
                        return nil
                    }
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
                    self.presentedByHover = false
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
        savedScrollOrigin = scrollView.contentView.bounds.origin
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
        for (index, value) in values.enumerated() {
            let size: CGFloat = header ? 10 : (modelDetail ? 10 : 11)
            let label = PanelUI.label(value, size: size,
                weight: header || modelDetail ? .regular : (index == 0 ? .regular : .semibold),
                color: header || modelDetail ? .secondaryLabelColor : (index == 1 ? accent.color : .labelColor),
                wrapping: false, monospacedDigits: !header && index > 0)
            label.alignment = index == 0 ? .left : .right
            if index == 0 {
                label.setContentHuggingPriority(.init(1), for: .horizontal)
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            } else {
                label.widthAnchor.constraint(equalToConstant: 54).isActive = true
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            if modelDetail && index == 0 {
                label.maximumNumberOfLines = 1
                label.lineBreakMode = .byTruncatingMiddle
                label.toolTip = value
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

private final class TokenBucketRow: NSButton {
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    let cells: TokenDetailRow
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
        toolTip = bucket.models.isEmpty ? "暂无模型明细" : (expanded ? "收起模型明细" : "展开模型明细")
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
         target: AnyObject, action: Selector, bucketAction: Selector, noteAction: Selector? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 4)
        // 口径说明图标（圆圈内感叹号）：note + noteAction 同时给定时挂在卡头 chevron 左侧，
        // 点击由控制器弹浮窗（跨 10s 重建重锚定），悬停另有原生 tooltip 兜底。
        var noteAccessory: NSView?
        if model.note != nil, let noteAction = noteAction {
            let noteButton = NSButton(image: NSImage(systemSymbolName: "exclamationmark.circle",
                accessibilityDescription: "口径说明") ?? NSImage(), target: target, action: noteAction)
            noteButton.isBordered = false
            noteButton.contentTintColor = .secondaryLabelColor
            noteButton.setAccessibilityLabel("口径说明")
            noteButton.toolTip = "点击查看口径说明"
            noteAccessory = noteButton
        }
        let header = PanelSectionHeading.make(title: model.title, symbol: model.accent.symbol,
            color: model.accent.color, expanded: expanded, target: target, action: action,
            inlineAccessory: noteAccessory)
        PanelUI.addFullWidth(header, to: root)
        if expanded {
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
/// 控件复用工具明细的 ToolPeriodButton，选中项按本卡 accent 柔彩底），卡体只渲染选中周期，
/// 不做周期堆叠折叠；「整体」汇总行置顶（缓存卡口径要求），模型行沿用既有 modelDetail 样式。
private final class PeriodSectionView: NSView {
    init(model: UsagePanelModel.TokenSection, selectedIndex: Int, expanded: Bool,
         target: AnyObject, action: Selector, chipAction: Selector, noteAction: Selector? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 4)
        var chips: NSStackView?
        if model.buckets.count > 1 {
            chips = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
            for (index, bucket) in model.buckets.enumerated() {
                chips?.addArrangedSubview(ToolPeriodButton(title: bucket.summaryLabel, index: index,
                    selected: index == selectedIndex, target: target, action: chipAction,
                    accent: model.accent, context: model.title))
            }
        }
        var noteAccessory: NSView?
        if model.note != nil, let noteAction = noteAction {
            let noteButton = NSButton(image: NSImage(systemSymbolName: "exclamationmark.circle",
                accessibilityDescription: "口径说明") ?? NSImage(), target: target, action: noteAction)
            noteButton.isBordered = false
            noteButton.contentTintColor = .secondaryLabelColor
            noteButton.setAccessibilityLabel("口径说明")
            noteButton.toolTip = "点击查看口径说明"
            noteAccessory = noteButton
        }
        let header = PanelSectionHeading.make(title: model.title, symbol: model.accent.symbol,
            color: model.accent.color, expanded: expanded, target: target, action: action,
            accessory: chips, inlineAccessory: noteAccessory)
        PanelUI.addFullWidth(header, to: root)
        if expanded {
            let bucket = model.buckets.indices.contains(selectedIndex) ? model.buckets[selectedIndex] : nil
            if let bucket = bucket {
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
    init(model: UsagePanelModel, updateMessage: String?, target: UsagePanelController,
         buttonFactory: (NSMenuItem, PanelActionButton.Style, String?) -> PanelActionButton) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 8)
        // 单行 meta：版本胶囊（左）+ 更新圆点 + 弹性空隙 + 更新时间 + 刷新 pill（右）
        let meta = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)

        // 版本胶囊：PanelActionButton 直构（不走 buttonFactory），pillNeutral 常驻 6% 灰底 + 指向光标
        let versionAttr = NSAttributedString(string: model.version, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ])
        let version = PanelActionButton(frame: .zero)
        version.style = .pillNeutral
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
        version.toolTip = "\(model.version) · 点击检查更新"
        version.setAccessibilityLabel("\(model.version)，点击检查更新")
        version.identifier = NSUserInterfaceItemIdentifier("CodexRole.footer.version")
        NSLayoutConstraint.activate([
            version.widthAnchor.constraint(equalToConstant: ceil(versionAttr.size().width) + 20),
            version.heightAnchor.constraint(equalToConstant: 24)
        ])
        meta.addArrangedSubview(version)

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

        meta.addArrangedSubview(PanelUI.spacer())

        // 更新时间：7 天窗口失败/过期时红字提示（tooltip 携带完整合成文案，时间口径仍为最后成功时刻）
        let updatedAt: NSTextField
        if let errorLine = model.sevenDayErrorLine {
            updatedAt = PanelUI.label("刷新失败", size: 11, color: .systemRed, wrapping: false)
            updatedAt.toolTip = errorLine
        } else if !model.quotaLastOKText.isEmpty {
            updatedAt = PanelUI.label("\(model.quotaLastOKText) 更新", size: 11, color: .secondaryLabelColor, wrapping: false)
        } else {
            updatedAt = PanelUI.label("—", size: 11, color: .secondaryLabelColor, wrapping: false)
        }
        updatedAt.identifier = NSUserInterfaceItemIdentifier("CodexRole.footer.updatedAt")
        meta.addArrangedSubview(updatedAt)

        // 刷新 pill：工厂产出 .subtleAccent 底后再加工；⌘R 已由 makeActionButton 透传
        let refresh = buttonFactory(model.refreshItem, .subtleAccent, nil)
        refresh.identifier = NSUserInterfaceItemIdentifier("CodexRole.footer.refresh")
        refresh.alignment = .center
        refresh.cell?.wraps = false
        let refreshText = model.refreshInFlight ? "刷新中…" : "数据刷新"
        refresh.isEnabled = !model.refreshInFlight
        refresh.attributedTitle = Self.refreshAttributedTitle(refreshText, appearance: refresh.effectiveAppearance)
        // 合成标题以附件符开头，VoiceOver 读不出语义；显式给纯文本标签
        refresh.setAccessibilityLabel(refreshText)
        // 附件图标按当前 appearance 预着色，外观切换时重生成（动态色对附件渲染不稳定）
        refresh.appearanceChangeHandler = { [weak refresh] in
            guard let refresh = refresh else { return }
            refresh.attributedTitle = Self.refreshAttributedTitle(refreshText, appearance: refresh.effectiveAppearance)
        }
        // 宽度用相等约束：合成串实测宽 + 左右各 12pt，保证左右边距对称
        NSLayoutConstraint.activate([
            refresh.widthAnchor.constraint(equalToConstant: ceil(refresh.attributedTitle.size().width) + 24),
            refresh.heightAnchor.constraint(equalToConstant: 28)
        ])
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
    private static func refreshAttributedTitle(_ text: String, appearance: NSAppearance) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let accent = resolveAccent(for: appearance)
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

    /// 把动态 accent 色按指定 appearance 解析成具体色（NSColor 无 resolvedColor(with:)，
    /// 借 performAsCurrentDrawingAppearance 内取 cgColor 完成解析）
    private static func resolveAccent(for appearance: NSAppearance) -> NSColor {
        var resolved = PanelAccent.codex.color
        appearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(cgColor: PanelAccent.codex.color.cgColor) ?? resolved
        }
        return resolved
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
    // 手动刷新在飞标记：手动请求可能排队等待在飞自动刷新（RefreshSchedule.active），
    // 无法从闸门位派生（自动轮询也持有闸门），须显式跟踪；50s 兜底覆盖最坏 401 三步链并防网络悬挂导致按钮永久卡死
    private var manualRefreshInFlight = false
    private var manualRefreshReset: DispatchWorkItem?
    private var panelNeedsRebuild = true
    private var authUsesAPIKey = false
    private let visualPreview = CommandLine.arguments.contains { $0.hasPrefix("--visual-preview") }
    // 数据过期阈值：额度 10 分钟、token 统计 30 分钟——超过该时长未成功刷新即在 UI 标 ⚠
    // （与 GlmUsage 的静默保留旧数据不同，这是刻意改进：过期数据必须可见）
    private let quotaStaleAfter: TimeInterval = 600
    private let tokensStaleAfter: TimeInterval = UsageFreshness.staleSeconds
    private let tiboStaleAfter: TimeInterval = UsageFreshness.staleSeconds
    private var fiveHourLastOK: Date?
    private var sevenDayLastOK: Date?
    private var tokensLastOK: Date?
    private var resetCardsLastOK: Date?
    private var otherWindowLastOK: Date?
    private var tiboLastOK: Date?
    private var extLastOK: Date?
    private var resetUseInFlight = false
    private let pendingResetKey = "pendingResetRedemptionV1"
    private var accountIdentity: String?
    private var accountGeneration = 0
    // 账号切换（Sources/AccountSwitcher.swift）：托管账号凭据存 App 私有存储，绝不读写 ~/.codex/auth.json；
    // 非当前账号的额度摘要只供菜单行展示，不进面板、不写周期历史；登录流程同一时刻只跑一个
    private let managedAccounts = ManagedAccountStore()
    private var accountSummaries: [String: AccountSummary] = [:]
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
            ? CommandLine.arguments.contains("--visual-preview-hover-test")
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
        if visualPreview {
            configureVisualPreview()
            return
        }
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
            || fiveHourStale || sevenDayStale || resetCardsStale || tiboStale || officialStale
    }

    private func installLifecycleObservers() {
        guard !visualPreview else { return }
        let center = NSWorkspace.shared.notificationCenter
        func pauseForSleep() {
            stopPeriodicTimers()
            wakeRefreshWork?.cancel()
            wakeRefreshWork = nil
            networkRecoveryWork?.cancel()
            networkRecoveryWork = nil
        }
        func resumeAfterWake() {
            startPeriodicTimers()
            wakeRefreshWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, !self.systemAsleep, !self.screenAsleep else { return }
                self.wakeRefreshWork = nil
                self.refresh()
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
        if arguments.contains(where: { $0.hasPrefix("--visual-preview-quota-history") }) && !arguments.contains("--visual-preview-empty") {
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
        let now = Date()
        usage.fiveHour = QuotaWindow(usedPercent: normal ? 40 : 10, reset: now + 18_000)
        usage.sevenDay = QuotaWindow(usedPercent: normal ? 80 : 90, reset: now + 604_800)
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
                title: "Codex 额度重置预告", estimateLabel: "北京时间 11月4日 15:00–20:00",
                estimateFrom: now + 86_400, estimateThrough: now + 90_000,
                presentationStatus: nil, occurredAt: nil, link: "https://aihot.news/codex-reset"),
            TiboEvent(id: "preview-confirmed", type: "reset_credit", status: "confirmed",
                title: "重置卡已发放", estimateLabel: nil, estimateFrom: nil, estimateThrough: nil,
                presentationStatus: nil, occurredAt: now - 86_400, link: "https://aihot.news/codex-reset")
        ]
        // 模型响应/缓存命中卡的预览数据（token_usage_record 管线快照）：
        // sol 无缓存证据 → 命中率显 —，覆盖「—」占位与数值两种渲染
        usage.localSampleDay = LocalScanDay.key(now)
        usage.externalSampleDay = usage.localSampleDay
        usage.localStatus = .available
        usage.tokensToday = TokenScanner.Stats(input: 1_200_000, output: 300_000, total: 1_500_000, files: 3, models: [
            "gpt-5.5-codex": ModelTokenUsage(input: 700_000, output: 180_000, total: 880_000),
            "gpt-5.5": ModelTokenUsage(input: 500_000, output: 120_000, total: 620_000)
        ], runs: [
            "gpt-5.5-codex": ModelRunStats(requests: 12, sumDuration: 64, sumOutput: 1_640,
                sumInput: 700_000, sumCached: 672_000, sumCacheWrite: 0, histogram: [4, 3, 2, 3, 0, 0, 0, 0]),
            "gpt-5.5": ModelRunStats(requests: 5, sumDuration: 30, sumOutput: 900,
                sumInput: 500_000, sumCached: 0, sumCacheWrite: 0, histogram: [2, 1, 2, 0, 0, 0, 0, 0])
        ])
        usage.tokens7d = TokenScanner.Stats(input: 8_000_000, output: 2_000_000, total: 10_000_000, files: 20, models: [
            "gpt-5.5-codex": ModelTokenUsage(input: 5_000_000, output: 1_200_000, total: 6_200_000),
            "gpt-5.5": ModelTokenUsage(input: 3_000_000, output: 800_000, total: 3_800_000)
        ], runs: [
            "gpt-5.5-codex": ModelRunStats(requests: 1_200, sumDuration: 48_000, sumOutput: 1_200_000,
                sumInput: 5_000_000, sumCached: 4_850_000, sumCacheWrite: 0, histogram: [500, 300, 200, 200, 0, 0, 0, 0]),
            "gpt-5.5": ModelRunStats(requests: 300, sumDuration: 9_000, sumOutput: 270_000,
                sumInput: 3_000_000, sumCached: 2_700_000, sumCacheWrite: 0, histogram: [150, 80, 40, 30, 0, 0, 0, 0])
        ])
        usage.tokens30d = TokenScanner.Stats(input: 24_000_000, output: 6_000_000, total: 30_000_000, files: 60, models: [
            "gpt-5.5-codex": ModelTokenUsage(input: 14_000_000, output: 3_600_000, total: 17_600_000),
            "gpt-5.5": ModelTokenUsage(input: 10_000_000, output: 2_400_000, total: 12_400_000)
        ], runs: [
            "gpt-5.5-codex": ModelRunStats(requests: 4_400, sumDuration: 176_000, sumOutput: 4_400_000,
                sumInput: 14_000_000, sumCached: 13_580_000, sumCacheWrite: 24_000, histogram: [1_800, 1_100, 700, 800, 0, 0, 0, 0]),
            "gpt-5.5": ModelRunStats(requests: 1_100, sumDuration: 33_000, sumOutput: 990_000,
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
            demoDays.removeValue(forKey: ordered[29])   // 今日改由本机扫描补足：预览描边未结束柱
        }
        usage.official = OfficialUsageSnapshot(lifetime: 3_180_000_000, days: demoDays, fetchedAt: Date(),
            sparsePolicy: arguments.contains("--visual-preview-events") || arguments.contains("--visual-preview-hover-fixture") ? .officialActivity : .unknown)
        usage.externalTools["Proma"] = [usage.extToday!, usage.ext7d!, usage.ext30d!]
        usage.sourceStatus = ["Codex": .available, "Proma": .available, "Claude Code": .absent, "Hermes": .absent]
        if arguments.contains("--visual-preview-pro") { usage.planType = "pro"; usage.fiveHour = nil; usage.fiveHourNotApplicable = true }
        fiveHourLastOK = now
        // 稍早于 now：预览 footer 显示「HH:mm 更新」的典型成功路径
        sevenDayLastOK = now.addingTimeInterval(-120)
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
            usage.official = nil; usage.externalTools = [:]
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
        if arguments.contains("--visual-preview-empty-failure") {
            usage.tokensError = "会话目录读取失败"
            usage.sourceStatus["Proma"] = .failed
            usage.externalTools = [:]
        }
        if arguments.contains("--visual-preview-models") {
            panelController.expandAllTokenBucketsForPreview()
        }
        // 账号切换夹具：Codex CLI 当前账号 + 两个托管账号（一个续期失效）；不读生产存储
        if arguments.contains(where: { $0.hasPrefix("--visual-preview-account-switcher") }) {
            previewAccountRows = [
                AccountRowModel(source: .cli, title: "preview@example.com", tag: "CLI", isCurrent: true,
                                remaining5h: 90, remaining7d: 10, status: .ok),
                AccountRowModel(source: .managed("preview-team"), title: "team@example.com", tag: nil, isCurrent: false,
                                remaining5h: 12, remaining7d: 45, status: .ok),
                AccountRowModel(source: .managed("preview-old"), title: "old-account@example.com", tag: nil, isCurrent: false,
                                remaining5h: nil, remaining7d: nil, status: .needsReauth)
            ]
        }
        if arguments.contains("--visual-preview-tools") { panelController.expandToolsForPreview() }
        if arguments.contains("--visual-preview-daily-collapsed") { panelController.collapseDailyForPreview() }

        rebuildMenu()
        renderBar()
        if arguments.contains("--visual-preview-update-notes") || arguments.contains("--visual-preview-update-notes-long") {
            let sample = "## 新增\n- 支持切换面板背景样式\n\n## 优化\n- 可在安装前查看更新内容"
            panelController.showUpdateConfirmation(tag: "v9.9.9", notes: arguments.contains("--visual-preview-update-notes-long") ? Array(repeating: sample, count: 8).joined(separator: "\n") : sample)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self, let button = self.statusItem.button else { return }
            self.panelController.toggle(anchoredTo: button)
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
            if arguments.contains("--visual-preview-card-settings-test") {
                guard self.panelController.verifyPanelSettingsForPreview() else {
                    fputs("CodexUsage card settings test: FAIL\n", stderr); exit(1)
                }
                print("CodexUsage card settings test: PASS"); exit(0)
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
                    if arguments.contains(where: { $0.hasPrefix("--visual-preview-quota-history") }) { self.panelController.scrollQuotaHistoryForPreview() }
                    if arguments.contains("--visual-preview-scroll-end") {
                        _ = self.panelController.scrollToEndForPreview()
                    }
                    if arguments.contains("--visual-preview-show-card-settings") {
                        self.panelController.showCardSettingsForPreview()
                    }
                    let hoverPrefix = "--visual-preview-hover-index="
                    if let arg = arguments.first(where: { $0.hasPrefix(hoverPrefix) }) {
                        guard let index = Int(arg.dropFirst(hoverPrefix.count)), self.panelController.showChartHoverForPreview(index: index) else {
                            fputs("CodexUsage visual preview: invalid or out-of-bounds chart overlay\n", stderr); exit(1)
                        }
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
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self.panelController.verifyPopoverGeometryForPreview(outputDirectory: directory)
                }
            } else if arguments.contains("--visual-preview-events") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.runVisualPanelEventTest()
                }
            }
        }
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
        guard panelController.headerTextsForPreview().contains("preview@example.com") else { return fail("header email") }
        if let miss = panelController.verifyAccountSwitcherForPreview(expectedTitles: titles, currentIndex: 0) {
            return fail(miss)
        }
        guard panelController.activateAccountRowForPreview(index: 1) else { return fail("second row missing") }
        let switched = panelController.headerTextsForPreview()
        guard switched.contains("team@example.com"), !switched.contains("preview@example.com"),
              current() == ["team@example.com"] else { return fail("header did not follow the switch") }
        if let miss = panelController.verifyAccountSwitcherForPreview(expectedTitles: titles, currentIndex: 1) {
            return fail(miss)
        }
        guard panelController.activateAccountRowForPreview(index: 2),
              panelController.headerTextsForPreview().contains("team@example.com"),
              current() == ["team@example.com"] else { return fail("needs-reauth row was selectable") }
        guard panelController.activateAccountRowForPreview(index: 0),
              panelController.headerTextsForPreview().contains("preview@example.com"),
              current() == ["preview@example.com"] else { return fail("switch back to Codex CLI account") }
        return panelController.isOpen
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
            guard panelController.isOpen, let button = panelController.accountMenuButtonForPreview(), button.window != nil else {
                return "panel closed (isOpen=\(panelController.isOpen), button=\(panelController.accountMenuButtonForPreview() != nil))"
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
        guard panelController.headerTextsForPreview().contains("team@example.com") else { return fail("header did not follow the click (\(first ?? "-"))") }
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
        guard panelController.isOpen else { return fail("preview panel did not open") }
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
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panelController.previewWindowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else {
            return fail("could not create Escape event")
        }
        NSApp.postEvent(escape, atStart: false)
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
            NSApp.postEvent(outside, atStart: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                guard !self.panelController.isOpen else { return fail("outside click did not close panel") }
                self.panelController.toggle(anchoredTo: button)
                // footer 刷新 pill 的键等价接线（修饰键经 makeActionButton 从 menu item 透传）：
                // 直调 responder 链入口断言 PanelRootView→按钮 ⌘R 转发；经窗口投递的键等价遍历
                // 依赖 key window 状态，预览进程不激活 app 时不稳定（Escape 能过是走 popover
                // 自身的 transient dismiss 监听，不构成对照），不作为断言依据
                guard let refresh = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                    timestamp: 0, windowNumber: self.panelController.previewWindowNumber, context: nil, characters: "r",
                    charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15) else {
                    return fail("could not create refresh key event")
                }
                guard self.panelController.panelContentView.performKeyEquivalent(with: refresh) else {
                    return fail("⌘R not handled by panel root view")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    guard self.panelController.isOpen else { return fail("refresh action closed the panel") }
                    // ⌘R 正向断言：preview 演示态必须真实进入「刷新中…」（键等价不是静默吞键）
                    guard let inFlight = self.panelController.footerRefreshTitleForPreview(),
                          inFlight.contains("刷新中…") else { return fail("⌘R did not enter in-flight state") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        guard self.panelController.isOpen else { return fail("refresh action closed the panel") }
                        let recovered = self.panelController.footerRefreshTitleForPreview() ?? ""
                        guard recovered.contains("数据刷新") else { return fail("in-flight state did not recover") }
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
            panelController.setUpdateMessage("正在刷新预览…")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.setManualRefreshInFlight(false)
                self?.panelController.setUpdateMessage("预览数据已刷新")
            }
            return
        }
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

    private func performRefresh(_ work: RefreshSchedule.Work) {
        let credentials = activeCredentials()
        let auth = synchronizeAccount(auth: credentials.loaded)
        let generation = accountGeneration
        let identity = accountIdentity
        lastAttemptAt = Date()
        updateUI()
        let group = DispatchGroup()
        let quotaRequestStartedAt = Date()
        var officialNeedsRetryAfterRotation = false
        var resetCardsNeedRetryAfterRotation = false
        group.enter()
        Fetcher.fetchQuota(auth: auth, store: credentials.store) { [weak self] r in
            DispatchQueue.main.async {
                if let self = self {
                    if self.acceptAccountResponse(generation: generation, identity: identity) {
                        self.applyQuota(self.reauthQuotaErrors(r))
                        if let identity = identity, let sample = QuotaHistoryAdapter.observation(r, requestStartedAt: quotaRequestStartedAt, observedAt: Date()) {
                            self.quotaHistoryCoordinator?.observe(sample, identity: identity, generation: generation)
                        }
                    }
                }
                group.leave()
            }
        }
        if work == .full {
            group.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                // Codex CLI 本机会话与外部用量（Proma/Claude Code/hermes）都是纯本地扫描，
                // 串在同一 utility 块里，互不争抢也只进出一个 group 名额
                let sampleTime = Date()
                let day = LocalScanDay.key(sampleTime)
                let r = TokenScanner.scan(now: sampleTime)
                let e = ExternalTokenScanner.scan(now: sampleTime)
                DispatchQueue.main.async {
                    self?.applyTokens(r, day: day)
                    self?.applyExternal(e, day: day)
                    group.leave()
                }
            }
            group.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let result = OfficialUsageReader.read(expected: auth, current: { credentials.store.load() })
                DispatchQueue.main.async {
                    if let self = self, self.acceptAccountResponse(generation: generation, identity: identity) {
                        self.applyOfficialResult(result)
                        if case .failure(.unauthorized) = result { officialNeedsRetryAfterRotation = true }
                        if case .failure(.identityMismatch) = result { officialNeedsRetryAfterRotation = true }
                    }
                    group.leave()
                }
            }
            // 账号切换菜单的后台摘要：其余账号每个慢速档查一次额度，不进面板、不写周期历史
            for other in backgroundAccounts() {
                group.enter()
                Fetcher.fetchQuota(auth: other.snapshot, store: other.store) { [weak self] result in
                    DispatchQueue.main.async {
                        self?.applyAccountSummary(key: other.key, result: result)
                        group.leave()
                    }
                }
            }
            // 重置卡（额度重置卡）：与 token 统计同周期；失败不触发额度 ⚠ 过期标注
            group.enter()
            Fetcher.fetchResetCards(auth: auth) { [weak self] cards, err in
                DispatchQueue.main.async {
                    if let self = self, self.acceptAccountResponse(generation: generation, identity: identity) {
                        self.applyResetCards(cards, err)
                        if err == "HTTP 401" { resetCardsNeedRetryAfterRotation = true }
                    }
                    group.leave()
                }
            }
            // Tibo 重置动态（AIHOT 公开接口，匿名只读）：同周期；失败只降级本区块
            group.enter()
            Fetcher.fetchTiboResets { [weak self] outcome in
                DispatchQueue.main.async {
                    self?.applyTibo(outcome)
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            if work == .full, (officialNeedsRetryAfterRotation || resetCardsNeedRetryAfterRotation),
               let oldTokens = auth?.tokens {
                let postLoaded = activeCredentials().loaded
                if let rotatedAuth = postLoaded.snapshot,
                   CodexAuth.identity(rotatedAuth) == identity,
                   !CodexAuth.sameAuth(oldTokens, rotatedAuth.tokens),
                   self.acceptAccountResponse(generation: generation, identity: identity, loaded: postLoaded) {
                    // fetchQuota 触发了 401 凭据轮换：对并发失败的 .full 同伴补拉一次，避免 5 分钟内持续报错
                    self.updateUI()
                    let retryGroup = DispatchGroup()
                    if officialNeedsRetryAfterRotation {
                        retryGroup.enter()
                        DispatchQueue.global(qos: .utility).async { [weak self] in
                            let retryResult = OfficialUsageReader.read(expected: rotatedAuth, current: { credentials.store.load() })
                            DispatchQueue.main.async {
                                if let self = self, self.acceptAccountResponse(generation: generation, identity: identity) {
                                    self.applyOfficialResult(retryResult)
                                }
                                retryGroup.leave()
                            }
                        }
                    }
                    if resetCardsNeedRetryAfterRotation {
                        retryGroup.enter()
                        Fetcher.fetchResetCards(auth: rotatedAuth) { [weak self] cards, err in
                            DispatchQueue.main.async {
                                if let self = self, self.acceptAccountResponse(generation: generation, identity: identity) {
                                    self.applyResetCards(cards, err)
                                }
                                retryGroup.leave()
                            }
                        }
                    }
                    retryGroup.notify(queue: .main) { [weak self] in
                        self?.finishRefreshCycle()
                    }
                    return
                }
            }
            self.finishRefreshCycle()
        }
    }

    private func finishRefreshCycle() {
        // 各 apply 回调只更新数据，渲染统一在这里做一次：
        // 菜单重建与 status.json 写入每轮刷新各一次，而不是每个数据源一次
        updateUI()
        // 闸门真正释放才清手动在飞位；排队的手动刷新接手后仍在飞
        if let next = refreshSchedule.finish() {
            performRefresh(next)
        } else {
            setManualRefreshInFlight(false)
        }
    }

    /// 用卡后的定向刷新：只拉额度与重置卡明细（不重复触发本机磁盘/SQLite 全量扫描与 Tibo 请求）。
    private func refreshQuotaAndResetCards() {
        guard !visualPreview else { return }
        let credentials = activeCredentials()
        let auth = synchronizeAccount(auth: credentials.loaded)
        let generation = accountGeneration
        let identity = accountIdentity
        lastAttemptAt = Date()
        let group = DispatchGroup()
        let quotaRequestStartedAt = Date()
        var resetCardsGot401 = false
        group.enter()
        Fetcher.fetchQuota(auth: auth, store: credentials.store) { [weak self] r in
            DispatchQueue.main.async {
                if let self = self, self.acceptAccountResponse(generation: generation, identity: identity) {
                    self.applyQuota(self.reauthQuotaErrors(r))
                    if let identity = identity,
                       let sample = QuotaHistoryAdapter.observation(r, requestStartedAt: quotaRequestStartedAt, observedAt: Date()) {
                        self.quotaHistoryCoordinator?.observe(sample, identity: identity, generation: generation)
                    }
                }
                group.leave()
            }
        }
        group.enter()
        Fetcher.fetchResetCards(auth: auth) { [weak self] cards, err in
            DispatchQueue.main.async {
                if let self = self, self.acceptAccountResponse(generation: generation, identity: identity) {
                    self.applyResetCards(cards, err)
                    if err == "HTTP 401" { resetCardsGot401 = true }
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            if resetCardsGot401, let oldTokens = auth?.tokens {
                let postLoaded = activeCredentials().loaded
                if let rotatedAuth = postLoaded.snapshot,
                   CodexAuth.identity(rotatedAuth) == identity,
                   !CodexAuth.sameAuth(oldTokens, rotatedAuth.tokens),
                   self.acceptAccountResponse(generation: generation, identity: identity, loaded: postLoaded) {
                    Fetcher.fetchResetCards(auth: rotatedAuth) { [weak self] cards, err in
                        DispatchQueue.main.async {
                            guard let self = self else { return }
                            if self.acceptAccountResponse(generation: generation, identity: identity) {
                                self.applyResetCards(cards, err)
                            }
                            self.updateUI()
                        }
                    }
                    return
                }
            }
            self.updateUI()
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
    private func backgroundAccounts() -> [(key: String, snapshot: CodexAuth.Snapshot, store: CredentialStore)] {
        guard let file = cliCredentials else { return [] }
        let active = managedAccounts.activeSource
        var result: [(key: String, snapshot: CodexAuth.Snapshot, store: CredentialStore)] = []
        let cliIdentity = CodexAuth.identity(file.snapshot)
        if active != .cli, let snapshot = file.snapshot, !file.usesAPIKey, cliIdentity != nil {
            result.append((AccountSource.cli.summaryKey, snapshot, CodexAuthFileStore()))
        }
        for account in managedAccounts.all
        where account.needsReauth == false && active != .managed(account.key)
            && AccountSwitcherRows.isListed(account, cliIdentity: cliIdentity, active: active) {
            result.append((account.key, account.snapshot, managedAccounts.handle(key: account.key)))
        }
        return result
    }

    private func applyAccountSummary(key: String, result: QuotaData) {
        accountSummaries[key] = AccountSummary(result)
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
            usage.email = rows[index].title   // 预览演示：页头邮箱跟着切
            rebuildMenu(force: true)
            return
        }
        // 续期失效的托管账号：选它等于重新登录（同身份覆盖旧凭据）
        if case .managed(let key) = source, managedAccounts.account(key: key)?.needsReauth == true {
            beginAddAccount(); return
        }
        guard source != managedAccounts.activeSource else { return }
        if case .managed(let key) = source, managedAccounts.account(key: key) == nil { return }
        managedAccounts.setActive(source)
        synchronizeAccount()
        updateUI()
        refresh(forceFull: true)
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
            guard let account = try managedAccounts.upsert(tokens: tokens) else {
                panelController.setUpdateMessage("无法识别该账号，请重试", dismissAfter: 8); return
            }
            managedAccounts.setActive(.managed(account.key))
            accountSummaries[account.key] = nil
            synchronizeAccount()
            refresh(forceFull: true)
            panelController.setUpdateMessage("已添加账号 \(account.tokens.email ?? "")", dismissAfter: 4)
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
        guard !visualPreview, managedAccounts.remove(key: key) else { return }
        accountSummaries[key] = nil
        synchronizeAccount()
        updateUI()
        refresh(forceFull: true)
    }

    @discardableResult
    private func synchronizeAccount(auth loaded: (snapshot: CodexAuth.Snapshot?, usesAPIKey: Bool)? = nil) -> CodexAuth.Snapshot? {
        let resolved = loaded ?? activeCredentials().loaded
        authUsesAPIKey = resolved.usesAPIKey
        let current = CodexAuth.identity(resolved.snapshot)
        guard AccountIsolation.reconcile(identity: current, current: &accountIdentity, generation: &accountGeneration) else {
            return resolved.snapshot
        }
        panelController.resetQuotaHistoryAccount()
        quotaHistorySnapshot = QuotaCycleSnapshot(state: QuotaCycleState(), isLoading: QuotaCycleCoordinator.accountKey(current) != nil, isSaved: true)
        quotaHistoryCoordinator?.activate(accountIdentity: current, generation: accountGeneration)
        AccountIsolation.clear(&usage)
        // 邮箱来自凭据本身，切换后立即显示，不必等额度接口返回
        usage.email = resolved.snapshot?.tokens.email
        fiveHourLastOK = nil; sevenDayLastOK = nil; resetCardsLastOK = nil; otherWindowLastOK = nil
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
            panelController.presentedByHover = false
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

        // 5. pin 后再点 → 关闭
        togglePanel()
        expectShown(false, "second-click-closes")

        // 6. 面板内点击=pin（local monitor 置位）→ 离开面板不收
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.6)
        guard panelController.isOpen, panelController.presentedByHover else { fail("reopens-by-dwell again") }
        panelController.presentedByHover = false   // 与 installMonitors 面板内点击处置一致
        hover.panelExited()
        wait(0.6)
        expectShown(true, "panel-click-pinned-survives-exit")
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
        sevenDayLastOK = CodexFreshness.updated(sevenDayLastOK, succeeded: r.sevenDay != nil, at: now)
        usage.fiveHourUnavailable = r.fiveHourUnavailable
        usage.sevenDayUnavailable = r.sevenDayUnavailable
        usage.sevenDay = QuotaMerge.preferred(r.sevenDay, old: usage.sevenDay)
        usage.planType = r.error == nil ? r.planType : (r.planType ?? usage.planType)
        usage.resetCredits = r.resetCredits ?? usage.resetCredits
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
        usage.extToday = result.today
        usage.ext7d = result.seven
        usage.ext30d = result.thirty
    }

    private func applyResetCards(_ cards: [ResetCard]?, _ err: String?) {
        let r = CodexFreshness.apply(fresh: cards, failure: err,
            old: usage.resetCards, oldLastOK: resetCardsLastOK, oldError: usage.resetCardsError, now: Date())
        usage.resetCards = r.value
        resetCardsLastOK = r.lastOK
        usage.resetCardsError = r.error
    }

    // Tibo 动态：304 = 内容未变但服务端确认有效（推进成功时间）；失败保留旧数据与旧成功时间。
    // 纯函数返回结果后顺序赋值（不把 usage 的多个子字段同时作 inout 实参）
    private func applyTibo(_ outcome: TiboFetchOutcome) {
        let r = TiboFreshness.apply(outcome: outcome, old: usage.tiboEvents,
            oldCheckedAt: usage.tiboCheckedAt, oldLastOK: tiboLastOK, oldError: usage.tiboError, now: Date())
        usage.tiboEvents = r.value
        usage.tiboCheckedAt = r.checkedAt
        tiboLastOK = r.lastOK
        usage.tiboError = r.error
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
    private func barLines() -> (line1: StackImage.Line, line2: StackImage.Line?) {
        if let other = usage.otherWindow, showsOnlyOtherWindow {
            return (StackImage.Line(label: other.barLabel, value: Fmt.remainingPct(other.usedPercent),
                                    remaining: Fmt.remaining(other.usedPercent)), nil)
        }
        let seven = StackImage.Line(label: sevenDayStale ? "⚠ 7D" : "7D",
                                    value: Fmt.remainingPct(usage.sevenDay?.usedPercent),
                                    remaining: Fmt.remaining(usage.sevenDay?.usedPercent))
        if usage.fiveHourNotApplicable { return (seven, nil) }
        let five = StackImage.Line(label: fiveHourStale ? "⚠ 5H" : "5H",
                                   value: Fmt.remainingPct(usage.fiveHour?.usedPercent),
                                   remaining: Fmt.remaining(usage.fiveHour?.usedPercent))
        return (five, seven)
    }

    private func renderBarImage() {
        let (line1, line2) = barLines()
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
            toolTip: toolTip
        )
        guard key != lastRenderedBarKey else { return }
        lastRenderedBarKey = key
        barThemeDark = dark
        statusItem.button?.image = StackImage.make(line1: line1, line2: line2)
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
            "quotaLastSuccess": ["fiveHour": iso(fiveHourLastOK), "sevenDay": iso(sevenDayLastOK)],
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

    // 下拉面板（九卡片自上而下，见 AGENTS.md 与 docs/project/11-usage-insights-prd.md）：
    // typed model 与网络/扫描数据在同一渲染入口组装；面板关闭时延迟构建至 openPanel(byHover:) 展开前。
    private func rebuildMenu(force: Bool = false) {
        if !visualPreview && !force && !panelController.isOpen {
            panelNeedsRebuild = true
            return
        }
        panelNeedsRebuild = false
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

        // 返回值携带 stale/error 的合成文案（与 notice 同源同文案；两者都有时优先 error 文案，
        // 都无 → nil）：供 footer 更新时间位做「刷新失败」提示，仅 7 天窗口取用
        func quota(_ label: String, _ window: QuotaWindow?, isFive: Bool) -> (UsagePanelModel.Quota, String?) {
            let last = isFive ? fiveHourLastOK : sevenDayLastOK
            let stale = isFive ? fiveHourStale : sevenDayStale
            let error = isFive ? usage.fiveHourError : usage.sevenDayError
            let unavailable = isFive ? usage.fiveHourUnavailable : usage.sevenDayUnavailable
            var resetText = "暂无数据"
            if let window = window {
                resetText = window.reset.map { Fmt.quotaReset($0) } ?? "时间未知"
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
                errorLine = text
            }
            return (UsagePanelModel.Quota(title: label, resetText: resetText,
                remaining: Fmt.remaining(window?.usedPercent), notices: notices), errorLine)
        }
        var quotas: [UsagePanelModel.Quota] = []
        var sevenDayErrorLine: String?
        if !showsOnlyOtherWindow {
            if !usage.fiveHourNotApplicable { quotas.append(quota("5 小时窗口", usage.fiveHour, isFive: true).0) }
            let sevenDayQuota = quota("7 天窗口", usage.sevenDay, isFive: false)
            quotas.append(sevenDayQuota.0)
            sevenDayErrorLine = sevenDayQuota.1
        }
        if let other = usage.otherWindow {
            quotas.append(UsagePanelModel.Quota(title: other.title, resetText: other.reset.map { Fmt.quotaReset($0) } ?? "时间未知",
                                                remaining: Fmt.remaining(other.usedPercent), notices: []))
        }

        var resetSection: UsagePanelModel.ResetSection?
        if let storedCards = usage.resetCards {
            let cards = CodexFreshness.availableCards(storedCards, now: Date())
            let rows = cards.map { card in
                UsagePanelModel.ResetRow(name: card.name,
                    expires: "\(Fmt.expires(card.expires)) 过期",
                    warning: card.expires.timeIntervalSinceNow <= 72 * 3600)
            }
            resetSection = UsagePanelModel.ResetSection(
                count: cards.isEmpty ? nil : cards.count,
                emptyText: cards.isEmpty ? "暂无可用" : nil,
                rows: rows, notices: [])
        } else if let error = usage.resetCardsError {
            if let count = usage.resetCredits, count > 0 {
                resetSection = UsagePanelModel.ResetSection(count: count, emptyText: nil,
                    rows: [], notices: [notice("明细获取失败：\(error)", .error)])
            } else {
                let short = error.count > 60 ? String(error.prefix(60)) + "…" : error
                resetSection = UsagePanelModel.ResetSection(count: nil, emptyText: nil, rows: [],
                    notices: [notice("重置卡获取失败：\(short)（Codex 登录态可能过期，运行 codex login 后重试）", .error)])
            }
        }
        let pendingReset = visualPreview ? nil : UserDefaults.standard.dictionary(forKey: pendingResetKey)
        if resetSection == nil && pendingReset != nil {
            resetSection = UsagePanelModel.ResetSection(count: nil, emptyText: nil, rows: [], notices: [])
        }
        if resetSection != nil {
            let pending = pendingReset
            if pending != nil {
                resetSection?.useTitle = "核对上次使用"
                resetSection?.useEnabled = !visualPreview && !resetUseInFlight
                    && pending?["identity"] as? String == accountIdentity
                resetSection?.notices.append(notice("上次结果未知，重试可能消耗一张卡。", .warning))
            } else if let cards = usage.resetCards,
                      cards.contains(where: { $0.usable && $0.expires > Date() }) {
                resetSection?.useTitle = resetUseInFlight ? "使用中…" : "使用重置卡"
                resetSection?.useEnabled = !resetUseInFlight && !resetCardsStale
                    && usage.resetCardsError == nil && (visualPreview || accountIdentity?.hasPrefix("account:") == true)
            }
            if resetCardsStale {
                resetSection?.notices.append(notice(
                    "⚠️ 重置卡数据已过期 · 最后成功 \(resetCardsLastOK.map { Fmt.dayTime($0) } ?? "--")", .warning))
            }
            if let error = usage.resetCardsError, usage.resetCards != nil {
                resetSection?.notices.append(notice(
                    "重置卡刷新失败：\(error) · 最后成功 \(resetCardsLastOK.map { Fmt.dayTime($0) } ?? "--")", .error))
            }
        }

        var tiboSection: UsagePanelModel.TiboSection?
        if let events = usage.tiboEvents {
            let rows = TiboDisplay.rows(events, now: Date()).map { row -> UsagePanelModel.TiboRow in
                guard let url = Fmt.webURL(row.link) else {
                    return UsagePanelModel.TiboRow(text: row.text, confirmed: row.confirmed, item: nil)
                }
                let item = NSMenuItem(title: row.text, action: #selector(openLink(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = url
                return UsagePanelModel.TiboRow(text: row.text, confirmed: row.confirmed, item: item)
            }
            tiboSection = UsagePanelModel.TiboSection(rows: rows, notices: [])
        } else if let error = usage.tiboError {
            let short = error.count > 60 ? String(error.prefix(60)) + "…" : error
            tiboSection = UsagePanelModel.TiboSection(rows: [],
                notices: [notice("Tibo 重置动态获取失败：\(short)", .error)])
        }
        if tiboSection != nil {
            if tiboStale {
                tiboSection?.notices.append(notice(
                    "⚠️ Tibo 动态已过期 · 最后成功 \(tiboLastOK.map { Fmt.dayTime($0) } ?? "--")", .warning))
            }
            if let error = usage.tiboError, usage.tiboEvents != nil {
                tiboSection?.notices.append(notice(
                    "Tibo 刷新失败：\(error) · 最后成功 \(tiboLastOK.map { Fmt.dayTime($0) } ?? "--")", .error))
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
                output: Fmt.runRequests(combined), models: rows, hasData: true)
        }
        let today = usage.today(on: LocalScanDay.key(Date()))
        let todayBucket = today.complete ? merged("今天", today.local, today.external)
                                         : bucket("今天", "今天", total: nil, input: nil, output: nil)
        let codexBuckets = [todayBucket,
            merged("近 7 天", usage.tokens7d, usage.ext7d), merged("近 30 天", usage.tokens30d, usage.ext30d)]
        var codexNotices: [UsagePanelModel.Notice] = []
        if usage.tokensToday == nil && usage.tokens7d == nil && usage.tokens30d == nil {
            codexNotices.append(notice("暂无数据"))
        }
        if tokensStale {
            codexNotices.append(notice(
                "⚠ Codex用量已过期（最后成功 \(tokensLastOK.map { Fmt.dayTime($0) } ?? "--")）", .warning))
        }
        if let error = usage.tokensError {
            codexNotices.append(notice("Codex用量统计失败：\(error)", .error))
        }
        if let error = usage.extError { codexNotices.append(notice("部分数据 · 外部统计失败：\(error)", .warning)) }
        else if !today.complete || usage.sourceStatus.values.contains(.failed)
                    || usage.sourceStatus.contains(where: { name, status in
                        status == .absent && (usage.externalTools[name]?.contains(where: { $0.total > 0 }) ?? false)
                    }) {
            codexNotices.append(notice("部分数据 · 有来源尚未读取或读取失败", .warning))
        }
        let codexSection = UsagePanelModel.TokenSection(title: "用量情况", accent: .codex,
            buckets: codexBuckets, notices: codexNotices)
        // 两卡数据与用量情况同源同窗（token_usage_record 管线），不叠加独立刷新提示
        let responseSection = UsagePanelModel.TokenSection(
            title: "模型响应", accent: .response,
            buckets: [responseBucket("今天", today.local?.runs),
                      responseBucket("近 7 天", usage.tokens7d?.runs),
                      responseBucket("近 30 天", usage.tokens30d?.runs)],
            notices: [], columnTitles: ["模型", "tok/s", "耗时", "请求"],
            note: UsagePanelModel.responseMetricNote)
        let cacheSection = UsagePanelModel.TokenSection(
            title: "缓存命中", accent: .cache,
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
        let model = UsagePanelModel(
            updateItem: updateItem,
            title: "Codex 用量", plan: (!visualPreview && authUsesAPIKey) ? "API Key" : (usage.planType ?? "Unknown"),
            email: usage.email,
            quotas: quotas,
            resetCards: resetSection,
            tibo: tiboSection,
            codexTokens: codexSection,
            responseSection: responseSection,
            cacheSection: cacheSection,
            official: usage.official, officialError: usage.officialError,
            quotaHistory: quotaHistorySnapshot,
            quotaHistoryAvailable: (visualPreview && !CommandLine.arguments.contains("--visual-preview-quota-history-unstable")) || QuotaCycleCoordinator.accountKey(accountIdentity) != nil,
            officialTodayFill: today.total,
            tools: (0..<3).map { period in
                let codex = [today.local, usage.tokens7d, usage.tokens30d][period]
                var rows: [UsagePanelModel.ToolEntry] = []
                if let value = codex { rows.append(.init(name: "Codex", total: value.total, input: value.input, output: value.output, status: usage.tokensError == nil ? .available : .failed)) }
                else if usage.tokensError != nil { rows.append(.init(name: "Codex", total: nil, input: nil, output: nil, status: .failed)) }
                for name in ["Proma", "Claude Code", "Hermes"] {
                    if let values = usage.externalTools[name], values.count == 3, period != 0 || today.externalDayMatches {
                        let value = values[period]
                        rows.append(.init(name: name, total: value.total, input: value.input, output: value.output, status: usage.sourceStatus[name] ?? .pending))
                    } else if usage.sourceStatus[name] == .failed { rows.append(.init(name: name, total: nil, input: nil, output: nil, status: .failed)) }
                }
                let order = ["Codex": 0, "Proma": 1, "Claude Code": 2, "Hermes": 3]
                return rows.sorted {
                    let left = $0.total ?? -1, right = $1.total ?? -1
                    return left == right ? (order[$0.name] ?? 99) < (order[$1.name] ?? 99) : left > right
                }
            },
            notices: globalNotices,
            version: displayVersion,
            refreshItem: refreshItem,
            loginItem: loginItem,
            quotaLastOKText: (sevenDayLastOK ?? otherWindowLastOK).map { Fmt.time($0) } ?? "",
            sevenDayErrorLine: sevenDayErrorLine,
            refreshInFlight: manualRefreshInFlight)
        panelController.update(model: model)
    }

    private func beginUseReset() {
        guard !visualPreview, !resetUseInFlight else { return }
        let initialLoaded = activeCredentials().loaded
        guard let initialAuth = synchronizeAccount(auth: initialLoaded),
              let identity = CodexAuth.identity(initialAuth),
              identity == accountIdentity, identity.hasPrefix("account:") else {
            panelController.setUpdateMessage("无法确认当前账户，请重新登录后再试", dismissAfter: 5); return
        }
        let defaults = UserDefaults.standard
        let pending = defaults.dictionary(forKey: pendingResetKey)
        let cardID: String
        let key: String
        let detail: String
        if let pending = pending {
            guard pending["identity"] as? String == identity,
                  let oldID = pending["cardID"] as? String, !oldID.isEmpty,
                  let oldKey = pending["key"] as? String, !oldKey.isEmpty else {
                panelController.setUpdateMessage("另一账户有待确认的用卡请求，请切回原账户核对", dismissAfter: 7); return
            }
            cardID = oldID; key = oldKey
            detail = "上次使用结果未知。将使用原请求重试；如果上次未成功，此次可能消耗一张卡。"
        } else {
            guard !resetCardsStale, usage.resetCardsError == nil,
                  let cards = usage.resetCards else { return }
            let eligible = cards.filter { $0.usable && $0.expires > Date() }
            guard let card = eligible.min(by: { $0.expires < $1.expires }), let id = card.id else { return }
            cardID = id; key = UUID().uuidString
            detail = "剩余 \(eligible.count) 张，优先使用 \(Fmt.expires(card.expires)) 到期的卡。\n使用后立即重置对应额度，操作不可撤销。"
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = pending == nil ? "使用一张重置卡？" : "核对上次用卡结果？"
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: pending == nil ? "使用" : "核对")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // Confirmation may have been open while the user switched accounts or Codex CLI rotated tokens.
        let postModalLoaded = activeCredentials().loaded
        guard let freshAuth = postModalLoaded.snapshot, CodexAuth.identity(freshAuth) == identity else {
            synchronizeAccount(auth: postModalLoaded); updateUI(); return
        }
        let now = Date()
        let requestedAt: Date? = pending == nil ? now : pending?["createdAt"] as? Date
        let baselineID = pending == nil ? quotaHistorySnapshot.state.current?.id :
            (pending?["baselineCycleID"] as? String).flatMap(UUID.init(uuidString:))
        if pending == nil {
            var values: [String: Any] = ["identity": identity, "cardID": cardID, "key": key, "createdAt": now]
            if let baselineID = baselineID { values["baselineCycleID"] = baselineID.uuidString }
            defaults.set(values, forKey: pendingResetKey)
        }
        let operationHash = QuotaCycleCoordinator.operationHash(key)
        let operationGeneration = accountGeneration
        if pending == nil {
            quotaHistoryCoordinator?.recordRedemption(QuotaRedemptionEvidence(operationHash: operationHash,
                originalRequestedAt: requestedAt, responseAt: now, status: .requested,
                baselineCycleID: baselineID), identity: identity, generation: operationGeneration)
        }
        resetUseInFlight = true
        rebuildMenu()
        Fetcher.useResetCard(auth: freshAuth, cardID: cardID, key: key) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.resetUseInFlight = false
                let status: QuotaRedemptionStatus
                switch result {
                case .success: status = .reset
                case .alreadyRedeemed: status = .alreadyRedeemed
                case .nothingToReset: status = .nothingToReset
                case .noCredit: status = .noCredit
                case .unknown: status = .unknown
                }
                self.quotaHistoryCoordinator?.recordRedemption(QuotaRedemptionEvidence(operationHash: operationHash,
                    originalRequestedAt: requestedAt, responseAt: Date(), status: status,
                    baselineCycleID: baselineID), identity: identity, generation: operationGeneration)
                if result != .unknown { defaults.removeObject(forKey: self.pendingResetKey) }
                let message: String
                switch result {
                case .success, .alreadyRedeemed: message = "重置卡已使用，正在刷新额度"
                case .nothingToReset: message = "当前没有可重置的额度窗口"
                case .noCredit: message = "该重置卡已不可用，请核对卡数"
                case .unknown: message = "使用结果未知，请核对上次使用；不要重复发起新请求"
                }
                self.synchronizeAccount()
                if self.accountIdentity == identity {
                    self.accountGeneration += 1 // Discard card/quota reads started before redemption finished.
                    self.quotaHistoryCoordinator?.activate(accountIdentity: identity, generation: self.accountGeneration)
                    self.usage.resetCards = nil
                    self.resetCardsLastOK = nil
                    self.panelController.setUpdateMessage(message, dismissAfter: result == .unknown ? 15 : 6)
                }
                self.updateUI()
                self.refreshQuotaAndResetCards()
                if result.acknowledgesRedemption {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        self?.refreshQuotaAndResetCards()
                    }
                }
            }
        }
    }

    @objc private func onRefresh() { refresh(manual: true) }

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

final class ProfileFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _status = 200
    private static var _body = Data()
    private static var _delay: TimeInterval = 0

    static var status: Int {
        get { lock.lock(); defer { lock.unlock() }; return _status }
        set { lock.lock(); _status = newValue; lock.unlock() }
    }
    static var body: Data {
        get { lock.lock(); defer { lock.unlock() }; return _body }
        set { lock.lock(); _body = newValue; lock.unlock() }
    }
    static var delay: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return _delay }
        set { lock.lock(); _delay = newValue; lock.unlock() }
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
        Self.lock.lock()
        let status = Self._status, body = Self._body, delay = Self._delay
        Self.lock.unlock()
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
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let fn = Self.handler
        Self.lock.unlock()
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

enum CodexOfflineRegression {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw Failure(description: message) }
    }

    static func run() -> Int32 {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexUsage-self-test-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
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
                       && comparisons.0.description.contains("官方账号用量"), "daily range or source incorrect")
            try expect(comparisons.1.description.contains("\(compareKey(6)) 至 \(compareKey(0))")
                       && comparisons.1.description.contains("\(compareKey(13)) 至 \(compareKey(7))")
                       && comparisons.1.description.contains("两组7日总量比较")
                       && comparisons.1.description.contains("（最近7日总量−前7日总量）÷前7日总量×100%"), "weekly range or formula incorrect")
            // 官方缺今日桶：以本机扫描补今日；界面文案不标注补足来源；官方已含今日时不覆盖
            let openEnd = OfficialUsageSnapshot(lifetime: nil, days: complete.days.filter { $0.key != compareKey(0) }, fetchedAt: compareNow)
            let filled = UsageComparison.evaluate(snapshot: openEnd, now: compareNow, todayFill: 57)
            try expect(filled.0.value.text == "−43%" && !filled.0.description.contains("本机扫描"), "scanned-today fill missing")
            try expect(filled.1.value != .insufficient && !filled.1.description.contains("本机扫描"), "weekly fill flagged source")
            try expect(UsageComparison.evaluate(snapshot: complete, now: compareNow, todayFill: 999).0.value.text == "+18%", "fill overrode official today")
            let unfilled = UsageComparison.evaluate(snapshot: openEnd, now: compareNow)
            try expect(unfilled.0.value == .insufficient && unfilled.0.description.contains("缺少日期：\(compareKey(0))"), "missing today without fill not flagged")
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
                let strip = PanelComparisonStack(pairs: [("日环比", "+18%", PanelAccent.codex.color, "对比口径")])
                card.appearance = NSAppearance(named: appearanceName); strip.appearance = NSAppearance(named: appearanceName)
                card.updateLayer(); strip.updateLayer()
                try expect(card.layer?.backgroundColor != nil && strip.layer?.backgroundColor != nil
                           && card.layer?.backgroundColor != strip.layer?.backgroundColor,
                           "comparison strip lacks subtle contrast inside card")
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

            let old5 = QuotaWindow(usedPercent: 20, reset: nil)
            try expect(QuotaMerge.preferred(nil, old: old5)?.usedPercent == 20,
                       "failed window did not retain its previous value")
            let last = now.addingTimeInterval(-100)
            try expect(CodexFreshness.updated(last, succeeded: false, at: now) == last,
                       "failed refresh advanced last-success time")
            try expect(CodexFreshness.isStale(lastSuccess: last, hasData: true, now: now, after: 50),
                       "retained old data was not stale")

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
                    // 第 4 条预告：超出 3 条上限，记录时间也最早，展示时必须被截断
                    ["id": "t6", "type": "direct_reset", "status": "announced",
                     "title": "超出上限的预告", "createdAt": "2026-09-19T00:00:00.000+08:00",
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
                    // confirmedAt 最新的真确认压过重置卡，占住确认行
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

            // 展示行：预告行只显示「预估 <窗口>」，announced 按窗口开始时间倒序只取
            // 最近 1 条（无预估回退标题，不带事件标题）；窗口未过不标「待确认」、已过
            // 必须标；已确认取最近一条
            guard let duringWindow = Fmt.isoFrac.date(from: "2026-09-29T12:00:00.000+08:00"),
                  let afterWindow = Fmt.isoFrac.date(from: "2026-10-01T12:00:00.000+08:00") else {
                throw Failure(description: "tibo display fixture dates failed to parse")
            }
            let rowsDuring = TiboDisplay.rows(tiboEvents, now: duringWindow)
            try expect(rowsDuring.count == 2
                       && rowsDuring[0].text == "预估 北京时间 9月29日 03:00–9月30日 03:00",
                       "latest-window announced tibo row did not render estimate-only text")
            try expect(!rowsDuring[0].text.contains("Tibo 预告将重置额度"),
                       "announced tibo row still carried the event title")
            try expect(!rowsDuring[0].text.contains("待确认"),
                       "pending marker shown while estimate window still open")
            try expect(rowsDuring[1].confirmed && rowsDuring[1].text.contains("额度重置已完成")
                       && !rowsDuring[1].text.contains("重置卡已发放"),
                       "confirmed tibo row must show the latest real confirm, not reset_credit")
            try expect(!rowsDuring.contains { $0.text.contains("已过窗口的旧预告")
                                               || $0.text.contains("10月1日") },
                       "likely_completed announcement rendered as a pending row")
            try expect(!rowsDuring.contains { $0.text.contains("9月28日")
                                               || $0.text.contains("超出上限的预告")
                                               || $0.text.contains("预告但未给窗口") },
                       "non-latest announced rows were not dropped to a single row")
            // 钉排序与回退：数组里 t5 在前也必须取窗口更晚的 t1；单独的无预估预告回退标题
            let shuffledAnnounced = [tiboEvents[3], tiboEvents[0]]
            try expect(TiboDisplay.rows(shuffledAnnounced, now: duringWindow)[0].text
                           == "预估 北京时间 9月29日 03:00–9月30日 03:00",
                       "announced pick not by latest estimate window")
            try expect(TiboDisplay.rows([tiboEvents[2]], now: duringWindow)[0].text == "预告但未给窗口",
                       "announced tibo row without estimate did not fall back to title")
            let rowsAfter = TiboDisplay.rows(tiboEvents, now: afterWindow)
            try expect(rowsAfter[0].text.contains("窗口已过，待确认"),
                       "expired tibo estimate window was not marked pending")
            try expect(TiboDisplay.rows([], now: duringWindow).first?.text == "暂无重置动态",
                       "empty tibo events did not render the placeholder")
            // 有事件但全部被过滤（仅剩窗口已过的 likely_completed 预告）→ 占位行不留空白卡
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

            // 更新检查与脚本都只认附件完整的 Release；最新空 Release 不遮挡最近可安装版本
            let completeRelease: [String: Any] = [
                "tag_name": "v1.0.8", "draft": false, "prerelease": false,
                "assets": [["name": "CodexUsage.zip"], ["name": "CodexUsage.zip.sha256"]],
            ]
            let emptyRelease: [String: Any] = [
                "tag_name": "v1.0.9", "draft": false, "prerelease": false, "assets": [],
            ]
            let zipOnlyRelease: [String: Any] = [
                "tag_name": "v1.0.10", "draft": false, "prerelease": false,
                "assets": [["name": "CodexUsage.zip"]],
            ]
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
            try expect(PanelBackgroundStyle.parse(nil) == .solid && PanelBackgroundStyle.parse("bad") == .solid, "background default")
            try expect(PanelBackgroundStyle.liquidGlass.effective(liquidSupported: false, reduceTransparency: false) == .classicMaterial, "legacy glass fallback")
            try expect(PanelBackgroundStyle.liquidGlass.effective(liquidSupported: true, reduceTransparency: true) == .solid, "reduced transparency fallback")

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
            customLayout.move(.daily, direction: .up)
            try expect(customLayout.order.firstIndex(of: .daily)! < customLayout.order.firstIndex(of: .tokens)!,
                       "move up swaps neighbor")
            for _ in 0..<6 { customLayout.move(.daily, direction: .up) }
            try expect(customLayout.order.first == .daily, "move up clamps at top")
            customLayout.move(.daily, direction: .up)
            try expect(customLayout.order.first == .daily, "move at top is a no-op")
            for _ in 0..<8 { customLayout.move(.daily, direction: .down) }
            try expect(customLayout.order.last == .daily, "move down clamps at bottom")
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
                try expect(patched?.order == [.daily] + PanelCardID.allCases.filter { $0 != .daily },
                           "missing cards appended in default order")
            } else {
                throw Failure(description: "layout encode failed")
            }

            // 每日数值 320ms 过渡：首显直接到位、交互过渡、中途重定向不归零、缺数取消
            var transition = TokenValueTransition()
            transition.set(100, at: 0, animated: true)
            try expect(transition.display == 100 && !transition.isAnimating, "first display snaps")
            transition.set(200, at: 10, animated: true)
            try expect(transition.isAnimating && transition.advance(at: 10) == 100, "interaction animates from current")
            let midpoint = transition.advance(at: 10.160)!
            try expect(abs(midpoint - 187.5) < 0.001, "320ms cubic ease-out midpoint")
            transition.set(50, at: 10.160, animated: true)
            try expect(abs(transition.display! - midpoint) < 0.001, "retarget continues from displayed value")
            try expect(transition.advance(at: 10.481) == 50 && !transition.isAnimating, "latest target wins")
            transition.set(nil, at: 11, animated: true)
            try expect(transition.display == nil && transition.target == nil && !transition.isAnimating, "missing cancels")
            transition.set(30, at: 12, animated: true)
            try expect(transition.display == 30 && !transition.isAnimating, "recovery snaps after missing")
            transition.set(.nan, at: 13, animated: true)
            try expect(transition.target == nil && !transition.isAnimating, "nonfinite does not animate")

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
                let expectedISO = Fmt.isoFrac.date(from: "2026-11-25T10:20:30.456Z")!
                let fmtErrLock = NSLock()
                var fmtFailed = false
                DispatchQueue.concurrentPerform(iterations: 8) { _ in
                    for _ in 0..<200 {
                        let d1 = Fmt.parseDateValue("2026-11-25T10:20:30.456Z")
                        let d2 = Fmt.iso("2026-11-25T10:20:30Z")
                        let d3 = Fmt.parseDateValue("2026-11-25T10:20:30")
                        let s1 = Fmt.isoFracStamp(expectedISO)
                        let s2 = Fmt.isoStamp(expectedISO)
                        let s3 = Fmt.dayTime(expectedISO)
                        if d1 != expectedISO || d2 == nil || d3 == nil || s1.isEmpty || s2.isEmpty || s3.isEmpty {
                            fmtErrLock.lock(); fmtFailed = true; fmtErrLock.unlock()
                        }
                    }
                }
                try expect(!fmtFailed, "concurrent Fmt formatting/parsing produced corrupt or nil result")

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
                Fetcher.resetTiboETagForTesting()
                defer { Fetcher.resetTiboETagForTesting() }
                func runTiboMock(_ fn: @escaping (URLRequest) -> (Int, [String: String], Data)) -> TiboFetchOutcome {
                    FetcherFixtureProtocol.lock.lock(); FetcherFixtureProtocol.handler = fn; FetcherFixtureProtocol.lock.unlock()
                    let sem = DispatchSemaphore(value: 0)
                    var out: TiboFetchOutcome = .failure("timeout")
                    Fetcher.fetchTiboResets(configuration: mockFetcherConfig) { res in out = res; sem.signal() }
                    _ = sem.wait(timeout: .now() + 5)
                    return out
                }
                if case .failure = runTiboMock({ _ in (304, [:], Data()) }) {} else {
                    throw Failure(description: "304 without prior ETag was treated as unchanged")
                }
                if case .fresh = runTiboMock({ _ in (200, ["ETag": "\"e1\""], Data("{\"events\":[]}".utf8)) }) {} else {
                    throw Failure(description: "200 with ETag failed")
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
                FetcherFixtureProtocol.lock.lock()
                FetcherFixtureProtocol.handler = { req in
                    if req.url?.absoluteString == Fetcher.refreshURL {
                        return (200, [:], Data("{\"access_token\":\"\(newOpaqueToken)\",\"refresh_token\":\"rt-new\"}".utf8))
                    }
                    if req.value(forHTTPHeaderField: "Authorization") == "Bearer \(newOpaqueToken)" {
                        return (200, [:], Data("{\"rate_limit\":{\"primary_window\":{\"used_percent\":12,\"limit_window_seconds\":18000},\"secondary_window\":{\"used_percent\":34,\"limit_window_seconds\":604800}}}".utf8))
                    }
                    return (401, [:], Data())
                }
                FetcherFixtureProtocol.lock.unlock()
                let qSem = DispatchSemaphore(value: 0)
                var qOut = QuotaData()
                Fetcher.fetchQuota(auth: hashSnap, store: CodexAuthFileStore(path: hashAuthPath), configuration: mockFetcherConfig) { res in
                    qOut = res; qSem.signal()
                }
                _ = qSem.wait(timeout: .now() + 5)
                try expect(qOut.error == nil && qOut.fiveHour?.usedPercent == 12 && qOut.sevenDay?.usedPercent == 34,
                           "token-hash 401 refresh failed (error=\(qOut.error ?? "nil"))")

                // 401 刷新失败（无 refresh_token）须同时填充 fiveHourError/sevenDayError
                let noRtAuthPath = root.path + "/no-rt-auth.json"
                try JSONSerialization.data(withJSONObject: ["tokens": ["access_token": "opaque-nort-\(UUID().uuidString)"]])
                    .write(to: URL(fileURLWithPath: noRtAuthPath))
                let noRtSnap = CodexAuth.load(at: noRtAuthPath)!
                FetcherFixtureProtocol.lock.lock()
                FetcherFixtureProtocol.handler = { _ in (401, [:], Data()) }
                FetcherFixtureProtocol.lock.unlock()
                let failSem = DispatchSemaphore(value: 0)
                var failOut = QuotaData()
                Fetcher.fetchQuota(auth: noRtSnap, store: CodexAuthFileStore(path: noRtAuthPath), configuration: mockFetcherConfig) { res in
                    failOut = res; failSem.signal()
                }
                _ = failSem.wait(timeout: .now() + 5)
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
                func accountTokens(_ idToken: String, _ access: String, _ refresh: String) -> CodexAuth.Tokens {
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
                try expect(store.all.isEmpty && store.activeSource == .cli, "new account store must follow Codex CLI")
                guard let accountA = try store.upsert(tokens: accountTokens(idA, "a-1", "r-1"), now: now) else {
                    throw Failure(description: "stable identity was not accepted by the account store")
                }
                try expect(accountA.identity == identityA && accountA.key == ManagedAccountStore.key(forIdentity: identityA)
                           && accountA.key.count == 16 && !accountA.needsReauth, "managed account key or identity wrong")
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
                store.setActive(.managed(accountB.key))
                try expect(store.activeSource == .managed(accountB.key)
                           && ManagedAccountStore(path: accountsPath).activeSource == .managed(accountB.key),
                       "selected account was not persisted")
                store.setActive(.managed("missing"))
                try expect(store.activeSource == .managed(accountB.key), "missing managed account was selected")
                try expect(store.remove(key: accountB.key) && store.activeSource == .cli && !store.remove(key: accountB.key),
                       "removing the selected account must fall back to Codex CLI")

                // 3) 重新登录：同身份覆盖凭据、保留添加时间、清除失效标记
                store.handle(key: accountA.key).refreshRejectedPermanently()
                try expect(store.account(key: accountA.key)?.needsReauth == true, "rejected refresh was not recorded")
                guard let relogin = try store.upsert(tokens: accountTokens(idA, "a-2", "r-2"), now: now.addingTimeInterval(120)) else {
                    throw Failure(description: "re-login was not stored")
                }
                try expect(relogin.key == accountA.key && relogin.addedAt == accountA.addedAt && !relogin.needsReauth
                           && relogin.tokens.accessToken == "a-2", "re-login must replace credentials in place")

                // 4) 菜单行：Codex CLI 行固定第一；与 CLI 同身份的托管账号不单列；摘要取 5 小时/7 天剩余
                let cliSnapshot = CodexAuth.Snapshot(tokens: accountTokens(idA, "cli-access", "cli-refresh"))
                guard let accountC = try store.upsert(tokens: accountTokens(idC, "c-1", "r-c"), now: now.addingTimeInterval(300)) else {
                    throw Failure(description: "third managed account was not stored")
                }
                var summaryQuota = QuotaData()
                summaryQuota.fiveHour = QuotaWindow(usedPercent: 88, reset: nil)
                summaryQuota.sevenDay = QuotaWindow(usedPercent: 55, reset: nil)
                summaryQuota.planType = "plus"
                var live = UsageData()
                live.fiveHour = QuotaWindow(usedPercent: 10, reset: nil)
                live.sevenDay = QuotaWindow(usedPercent: 90, reset: nil)
                let rows = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: store.all,
                                                     summaries: [accountC.key: AccountSummary(summaryQuota)],
                                                     active: .cli, live: AccountSummary(current: live))
                try expect(rows.map(\.title) == ["a@example.invalid", "c@example.invalid"]
                           && rows[0].tag == "CLI" && rows[0].isCurrent && rows[0].remaining5h == 90 && rows[0].remaining7d == 10
                           && rows[0].status == .ok, "Codex CLI row must come first with the panel's live values")
                try expect(rows[1].source == .managed(accountC.key) && rows[1].tag == nil && !rows[1].isCurrent
                           && rows[1].remaining5h == 12 && rows[1].remaining7d == 45 && rows[1].status == .ok,
                       "managed row must show its background summary")
                let managedActive = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: [accountC],
                    summaries: ["cli": AccountSummary(summaryQuota)], active: .managed(accountC.key), live: AccountSummary(current: live))
                try expect(managedActive.map(\.title) == ["a@example.invalid", "c@example.invalid"]
                           && managedActive[0].isCurrent == false && managedActive[0].remaining7d == 45
                           && managedActive[1].isCurrent && managedActive[1].remaining5h == 90,
                       "managed account selection must move the live values to its row")
                // 与 CLI 同身份的托管账号是当前账号时仍单列（带勾选），否则菜单里没有当前行
                let sameIdentity = AccountSwitcherRows.build(cliSnapshot: cliSnapshot, cliUsesAPIKey: false, managed: [accountA, accountC],
                    summaries: [:], active: .managed(accountA.key), live: AccountSummary(current: live))
                try expect(sameIdentity.map(\.source) == [.cli, .managed(accountA.key), .managed(accountC.key)]
                           && sameIdentity[1].isCurrent && !sameIdentity[0].isCurrent && sameIdentity[0].status == .loading,
                       "selected managed account must stay listed even when Codex CLI logs into the same account")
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

                // 5) 托管账号 401 续期：轮换只写进托管存储，~/.codex/auth.json 夹具逐字节不变
                let cliAuthPath = root.appendingPathComponent("switch-auth.json").path
                let cliDocument = try JSONSerialization.data(withJSONObject: authDocument("cli-a", "cli-r", "cli-i", "untouched"))
                try cliDocument.write(to: URL(fileURLWithPath: cliAuthPath))
                let mock = URLSessionConfiguration.ephemeral
                mock.protocolClasses = [FetcherFixtureProtocol.self]
                let usageBody = Data("{\"rate_limit\":{\"primary_window\":{\"used_percent\":12,\"limit_window_seconds\":18000},\"secondary_window\":{\"used_percent\":34,\"limit_window_seconds\":604800}}}".utf8)
                func setHandler(_ handler: @escaping (URLRequest) -> (Int, [String: String], Data)) {
                    FetcherFixtureProtocol.lock.lock()
                    FetcherFixtureProtocol.handler = handler
                    FetcherFixtureProtocol.lock.unlock()
                }
                func fetchQuota(_ snapshot: CodexAuth.Snapshot?, store: CredentialStore) -> QuotaData {
                    let sem = DispatchSemaphore(value: 0)
                    var result = QuotaData()
                    Fetcher.fetchQuota(auth: snapshot, store: store, configuration: mock) { result = $0; sem.signal() }
                    _ = sem.wait(timeout: .now() + 5)
                    return result
                }
                setHandler { request in
                    if request.url?.absoluteString == Fetcher.refreshURL {
                        return (200, [:], Data("{\"access_token\":\"a-3\",\"refresh_token\":\"r-3\"}".utf8))
                    }
                    return request.value(forHTTPHeaderField: "Authorization") == "Bearer a-3" ? (200, [:], usageBody) : (401, [:], Data())
                }
                let rotatedResult = fetchQuota(store.account(key: accountA.key)?.snapshot, store: store.handle(key: accountA.key))
                try expect(rotatedResult.error == nil && rotatedResult.fiveHour?.usedPercent == 12 && rotatedResult.sevenDay?.usedPercent == 34,
                       "managed account 401 refresh failed (error=\(rotatedResult.error ?? "nil"))")
                let rotated = store.account(key: accountA.key)
                try expect(rotated?.tokens.accessToken == "a-3" && rotated?.tokens.refreshToken == "r-3" && rotated?.identity == identityA
                           && rotated?.needsReauth == false, "rotation was not stored for the managed account")
                let cliDocumentAfter = try Data(contentsOf: URL(fileURLWithPath: cliAuthPath))
                try expect(cliDocumentAfter == cliDocument, "managed account refresh touched the Codex CLI auth file")

                // 6) 续期被服务端明确拒绝 → 标记需重新登录；额度报错换成可操作的提示
                setHandler { request in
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
                setHandler { _ in (200, [:], Data("{\"access_token\":\"x\",\"refresh_token\":\"y\",\"id_token\":\"\(idC)\"}".utf8)) }
                let exchangeSem = DispatchSemaphore(value: 0)
                var exchangedTokens: CodexAuth.Tokens?
                var exchangeError: String?
                let exchangeRequest = AccountLogin.exchangeRequest(code: "c-1", pending: AccountLogin.Pending(verifier: "v", state: "s", port: 1457),
                                                                  clientID: Fetcher.clientID)
                Fetcher.exchangeLoginCode(exchangeRequest, configuration: mock) { exchangedTokens = $0; exchangeError = $1; exchangeSem.signal() }
                _ = exchangeSem.wait(timeout: .now() + 5)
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
                try expect(future.all.isEmpty && future.activeSource == .cli && newerFormatRejected && futureDataAfter == futureData,
                       "store written by a newer version must stay read-only")
                let corruptPath = root.appendingPathComponent("accounts-corrupt.json").path
                try Data("{not json".utf8).write(to: URL(fileURLWithPath: corruptPath))
                try expect(ManagedAccountStore(path: corruptPath).all.isEmpty && ManagedAccountStore(path: corruptPath).activeSource == .cli,
                       "corrupt store must behave as empty")
                let failing = ManagedAccountStore(path: accountsPath, writer: { _, _ in
                    throw NSError(domain: "CodexUsage.SelfTest", code: 1)
                })
                var writeFailed = false
                do { _ = try failing.upsert(tokens: accountTokens(idB, "b-9", "r-9")) } catch { writeFailed = true }
                try expect(writeFailed && !failing.all.contains { $0.identity == "account:user-b|acct-b" }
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
                    let sem = DispatchSemaphore(value: 0)
                    var result: (Int, String) = (0, "")
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 5
                    URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, _ in
                        result = ((response as? HTTPURLResponse)?.statusCode ?? 0, String(data: data ?? Data(), encoding: .utf8) ?? "")
                        sem.signal()
                    }.resume()
                    _ = sem.wait(timeout: .now() + 8)
                    return result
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
                try expect(accepted.0 == 200 && accepted.1.contains("登录成功") && pump(4, { loginCalls > 0 }) && loginCalls == 1,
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
                try expect(AccountSource(encoded: AccountSource.managed("k1").encoded) == .managed("k1")
                           && AccountSource(encoded: "managed:") == .cli && AccountSource(encoded: "garbage") == .cli
                           && AccountSource.cli.summaryKey == "cli" && AccountSource.managed("k1").summaryKey == "k1",
                       "account source encoding round-trip failed")
            }

            // Batch 2 UI/Updater/Accessibility 离线回归：
            // 1) UpdateCheck.latestDownloadableRelease 按语义版本选最高，不因旧分支后发补丁降级
            do {
                let assets: [[String: Any]] = [["name": "CodexUsage.zip"], ["name": "CodexUsage.zip.sha256"]]
                let newerCreatedOldPatch: [String: Any] = ["tag_name": "v1.4.2", "draft": false, "prerelease": false, "body": "patch", "assets": assets]
                let higherSemver: [String: Any] = ["tag_name": "v1.5.0", "draft": false, "prerelease": false, "body": "minor", "assets": assets]
                let chosen = UpdateCheck.latestDownloadableRelease(in: [newerCreatedOldPatch, higherSemver])
                try expect(chosen?.tag == "v1.5.0" && chosen?.notes == "minor",
                           "latestDownloadableRelease did not pick highest semver (got \(chosen?.tag ?? "nil"))")

                // 2) UpdateProgressController.parsePhase 锚定匹配与无 v 前缀标签
                let noVDownload = UpdateProgressController.parsePhase(log: "==> 1/5 查找\n==> 下载 1.2.3（https://example.com）", progress: String(repeating: "#", count: 600) + " 42.5%\r")
                try expect(noVDownload?.phase == .downloading && noVDownload?.fraction == 42.5,
                           "parsePhase did not handle non-v tag or tail percentage")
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
                try expect((plainRow?.fittingSize.height ?? 0) == 24,
                           "plain QuotaWindowView height should stay 24pt (got \(plainRow?.fittingSize.height ?? -1))")
                try expect((noticedRow?.fittingSize.height ?? 0) > 24 && noticedCard.fittingSize.height > plainCard.fittingSize.height,
                           "noticed QuotaWindowView clipped at 24pt (row=\(noticedRow?.fittingSize.height ?? -1), card=\(noticedCard.fittingSize.height) vs \(plainCard.fittingSize.height))")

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
                        officialTodayFill: nil, tools: [tools], notices: [], version: "v1.6.0",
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

            print("CodexUsage --self-test: PASS (strict/partial quota parsing, independent freshness, menu bar color tiers/light-dark images, card expiry, tibo reset parsing/display/merge, token scan windows/per-model attribution/model switching/.zst archives/real-frame decode/tail-read, external usage model/parse/per-model scan/hermes-diff/failure-surface/7-30-calendar-day windows, refresh gate/schedule, temp auth merge/permissions/failure, update check release version compare/assets, tibo link scheme allowlist, panel card layout/normalize/persist-fallback, token value transition, panel visuals geometry/symbols, panel hover geometry/intent/click-outcome/preference, login-item preference/plist template, batch1 stability/perf/security regressions, batch2 ui/updater/a11y regressions, batch3 lifecycle/io/launchagent regressions, account switcher store/login/refresh-isolation/rows)")
            return 0
        } catch {
            fputs("CodexUsage --self-test: FAIL: \(error)\n", stderr)
            return 1
        }
    }
}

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
    let activeAccount = ManagedAccountStore.activeForDiagnostics()
    print("account source: \(activeAccount.store is ManagedAccountHandle ? "managed" : "cli")")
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
        let result = ExternalTokenScanner.scan()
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
        case .fresh(let events, let checkedAt):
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

if CommandLine.arguments.contains("--official-usage-check") {
    let activeAccount = ManagedAccountStore.activeForDiagnostics()
    switch OfficialUsageReader.read(expected: activeAccount.snapshot, current: { activeAccount.store.load() }) {
    case .success(let snapshot):
        let sampled = Date()
        let sampleDay = LocalScanDay.key(sampled)
        let codex = TokenScanner.scan(now: sampled)
        let external = ExternalTokenScanner.scan(now: sampled)
        var local = UsageData()
        local.localSampleDay = sampleDay
        local.externalSampleDay = sampleDay
        local.localStatus = codex.sourceStatus
        local.tokensToday = codex.today
        local.extToday = external.today
        local.extError = external.error
        local.sourceStatus = external.sourceStatus
        let now = Date()
        let comparison = UsageComparison.evaluate(snapshot: snapshot, now: now,
            todayFill: local.today(on: LocalScanDay.key(now)).total)
        print("official usage: success; dailyComparisonReady=\(comparison.0.value != .insufficient); weeklyComparisonReady=\(comparison.1.value != .insufficient) (values withheld)")
        exit(0)
    case .failure(let failure): print("official usage: \(failure)"); exit(1)
    }
}

if CommandLine.arguments.contains("--once") {
    onceMode()
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // 不显示 Dock 图标
let delegate = AppDelegate()
app.delegate = delegate
app.run()
