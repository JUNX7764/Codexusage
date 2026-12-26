import Foundation
import CryptoKit

// MARK: - Codex CLI 凭证读取（按请求读取，401 续期时复核后写回）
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

    private static func apiKeyMode(_ document: [String: Any]) -> Bool {
        let mode = (document["auth_mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let mode, !mode.isEmpty { return mode == "apikey" || mode == "api_key" }
        return (document["OPENAI_API_KEY"] as? String).map { !$0.isEmpty } ?? false
    }

    /// 登录模式和 OAuth 凭据来自同一次读取，API Key 模式不使用残留的订阅凭据。
    static func loadWithMode(at path: String = authPath) -> (snapshot: Snapshot?, usesAPIKey: Bool) {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, false)
        }
        if apiKeyMode(obj) { return (nil, true) }
        guard let tokens = obj["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String, !access.isEmpty else {
            return (nil, false)
        }
        let refresh = tokens["refresh_token"] as? String
        let id = tokens["id_token"] as? String
        let snapshot = Snapshot(
            tokens: Tokens(accessToken: access, refreshToken: refresh,
                           idToken: id, email: id.flatMap(jwtEmail), accountID: tokens["account_id"] as? String))
        return (snapshot, false)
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

    private static func workspace(_ claims: [String: Any]) -> String? {
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        guard let id = auth?["chatgpt_account_id"] as? String, !id.isEmpty else { return nil }
        return id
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
        let subject = nonEmpty(id["sub"] as? String) ?? nonEmpty(access["sub"] as? String)
        let account = nonEmpty(tokens.accountID) ?? workspace(access)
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

    /// 保留的 id_token 和显式 account_id 会优先参与 identity，不能让它们遮住新凭据里的冲突。
    /// 同类凭据有可比较字段时才进行额外核对，仍允许不透明的 access token。
    static func rotationMatches(_ previous: Tokens, _ issued: Tokens) -> Bool {
        for (old, new) in [(previous.idToken, issued.idToken), (previous.accessToken, issued.accessToken)] where old != new {
            let oldClaims = jwtPayload(old), newClaims = jwtPayload(new)
            if let from = oldClaims["sub"] as? String, !from.isEmpty,
               let to = newClaims["sub"] as? String, !to.isEmpty, from != to { return false }
            if let from = workspace(oldClaims) ?? previous.accountID, !from.isEmpty,
               let to = workspace(newClaims), from != to { return false }
        }
        return true
    }

    /// Re-read and merge into the newest document. A Codex CLI rotation during refresh wins.
    static func writeBack(at path: String = authPath, expected: Tokens, accessToken: String,
                          refreshToken: String?, idToken: String?) throws -> (access: String, wrote: Bool) {
        func readLatest() throws -> (obj: [String: Any], tokens: [String: Any], latest: Tokens) {
            guard let data = FileManager.default.contents(atPath: path),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any], !apiKeyMode(obj),
                  let tokens = obj["tokens"] as? [String: Any],
                  let latestAccess = tokens["access_token"] as? String, !latestAccess.isEmpty else {
                throw NSError(domain: "CodexUsage.Auth", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "auth.json 无可用的 OAuth 凭据"])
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
        workspace(jwtPayload(idToken)) ?? workspace(jwtPayload(accessToken))
    }
}

/// 401 兜底刷新读写的凭据存储。~/.codex/auth.json 与 Codex CLI 共享（轮换以 CLI 优先、
/// CAS 合并写回）；App 托管账号是唯一写者。两种存储共用同一套刷新与账号隔离检查。
protocol CredentialStore: Sendable {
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
