import Foundation
import os

// MARK: - 额度接口（wham/usage）+ 401 兜底刷新
//
// 实测（2026-09-26）返回旧格式 rate_limit.primary_window / secondary_window，
// 新格式 usage.limits[] 也一并兼容（与 CodexMeter 的 quota.ts 一致；同 code 新格式优先）。
// reset_at 兼容 epoch 秒 / epoch 毫秒（>10^10）/ ISO8601 字符串 / 缺失（用 reset_after_seconds 兜底）。
// 401 时才尝试刷新（距上次刷新尝试 >5 分钟，防刷新风暴）：POST auth.openai.com/oauth/token，
// 成功后原子写回 auth.json 并用新凭证重试一次额度请求。
// 重置卡明细另走 GET wham/rate-limit-reset-credits（认证头完全同款；401 不做兜底刷新，
// 避免新增写 auth.json 的路径，失败由调用方降级展示）。

// URLSession 持有代理至最后一次回调。代理只管理请求状态，不反向持有 session。
private final class FetcherBoundedSession: Sendable {
    typealias Completion = @Sendable (Data?, HTTPURLResponse?, String?) -> Void

    private let delegate: FetcherSessionDelegate
    private let session: URLSession

    init(configuration: URLSessionConfiguration? = nil, owned: Bool = false) {
        let config = (configuration?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        delegate = FetcherSessionDelegate(owned: owned)
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func start(_ request: URLRequest, completion: @escaping Completion) {
        let task = session.dataTask(with: request)
        delegate.register(task, completion: completion)
        task.resume()
    }
}

private final class FetcherSessionDelegate: NSObject, URLSessionDataDelegate {
    private static let maxBytes = 2 * 1024 * 1024

    private struct TaskState: Sendable {
        var data = Data()
        var response: URLResponse?
        var overflow = false
        let completion: FetcherBoundedSession.Completion
    }

    private let states = OSAllocatedUnfairLock(initialState: [Int: TaskState]())
    private let owned: Bool

    init(owned: Bool) { self.owned = owned }

    func register(_ task: URLSessionDataTask, completion: @escaping FetcherBoundedSession.Completion) {
        let id = task.taskIdentifier
        states.withLock { $0[id] = TaskState(completion: completion) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let id = dataTask.taskIdentifier
        let tooLarge = response.expectedContentLength > Int64(Self.maxBytes)
        states.withLock { tasks in
            tasks[id]?.response = response
            if tooLarge { tasks[id]?.overflow = true }
        }
        completionHandler(tooLarge ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        let exceeded = states.withLock { tasks in
            guard let count = tasks[id]?.data.count else { return false }
            guard count + data.count <= Self.maxBytes else {
                tasks[id]?.overflow = true
                tasks[id]?.data.removeAll(keepingCapacity: false)
                return true
            }
            tasks[id]?.data.append(data)
            return false
        }
        if exceeded { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        let state = states.withLock { $0.removeValue(forKey: id) }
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
    private struct RefreshState: Sendable {
        var lastAttempt: [String: TimeInterval] = [:]
        var pending: [String: DispatchGroup] = [:]
    }
    private static let refreshState = OSAllocatedUnfairLock(initialState: RefreshState())

    private static func perform(_ request: URLRequest, configuration: URLSessionConfiguration? = nil,
                                completion: @escaping FetcherBoundedSession.Completion) {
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
                           completion: @escaping @Sendable (QuotaData) -> Void) {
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
                                     completion: @escaping @Sendable ([String: Any]?, Int?, String?) -> Void) {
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
                                       completion: @escaping @Sendable (CodexAuth.Snapshot?, String?, Bool) -> Void) {
        guard let current = store.load() else {
            completion(nil, store.readFailureMessage, false); return
        }
        let oldID = CodexAuth.identity(auth)
        let isStable = oldID?.hasPrefix("account:") == true
        @Sendable func sameWorkspaceIfPresent(_ fresh: CodexAuth.Snapshot) -> Bool {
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
        // 判断冷却时间与登记本次刷新不可分开。等待其他请求和调用完成回调都在锁外。
        let admission = refreshState.withLock { state -> (rotation: DispatchGroup?, active: DispatchGroup?) in
            if let active = state.pending[refreshIdentity] { return (nil, active) }
            if let last = state.lastAttempt[refreshIdentity], nowUptime - last < refreshMinInterval {
                return (nil, nil)
            }
            let rotation = DispatchGroup()
            rotation.enter()
            state.pending[refreshIdentity] = rotation
            state.lastAttempt[refreshIdentity] = nowUptime
            return (rotation, nil)
        }
        guard let rotation = admission.rotation else {
            let reread: @Sendable () -> Void = {
                attemptRefresh(auth: auth, store: store, configuration: configuration, mayStart: false, completion: completion)
            }
            if let active = admission.active { active.notify(queue: .global(qos: .utility), execute: reread) }
            else { reread() }
            return
        }
        @Sendable func finishRotation() {
            refreshState.withLock { $0.pending[refreshIdentity] = nil }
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
            // 与提交后的复核使用同一身份规则。先验证将要写入的凭据，避免把不同
            // 账号的响应写进原账号存储后才发现身份变化。
            var issued = current.tokens
            issued.accessToken = access
            if let refresh = obj["refresh_token"] as? String, !refresh.isEmpty { issued.refreshToken = refresh }
            if let id = obj["id_token"] as? String, !id.isEmpty { issued.idToken = id }
            if !CodexAuth.rotationMatches(current.tokens, issued)
                || (isStable && CodexAuth.identity(.init(tokens: issued)) != oldID) {
                completion(nil, "续期返回的账号不一致", false); return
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
                                  completion: @escaping @Sendable (CodexAuth.Tokens?, String?) -> Void) {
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
        // 每个窗口独立解析：列表里夹有 null 等非对象时，仍要采用其余有效窗口。
        if let limits = usageNode["limits"] as? [Any] {
            for case let e as [String: Any] in limits {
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
                                completion: @escaping @Sendable ([ResetCard]?, String?) -> Void) {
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
                             completion: @escaping @Sendable (ResetUseResult) -> Void) {
        guard let req = resetUseRequest(auth: auth, cardID: cardID, key: key) else { completion(.unknown); return }
        perform(req, configuration: configuration) { data, http, err in
            guard err == nil else { completion(.unknown); return }
            completion(parseResetUseResponse(status: http?.statusCode, data: data))
        }
    }

    /// Tibo 重置动态（AIHOT v1 公开接口，匿名只读、无需凭据）。每 5 分钟轮询一次并带上
    /// 上次响应的 ETag：304 = 内容未变，视为有效成功（服务端自证数据仍当前）。
    static func fetchTiboResets(etag: String? = nil, configuration: URLSessionConfiguration? = nil,
                                completion: @escaping @Sendable (TiboFetchOutcome) -> Void) {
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
                return value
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
                occurredOn: day,
                audience: nonEmpty(presentation?["audienceZh"] as? String) ?? nonEmpty(e["scope"] as? String),
                presentationExpired: presentation?["expired"] as? Bool ?? false
            ))
        }
        return (events, Fmt.parseDateValue(obj["checkedAt"]), nil)
    }
}
