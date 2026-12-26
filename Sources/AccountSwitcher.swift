import AppKit
import CryptoKit
import Network
import Security
import os

// MARK: - 账号切换：托管账号存储 + App 内登录
//
// Codex 的 refresh token 是一次性轮换的：一份凭据被任一实例续期后，其余副本全部失效
// （openai/codex #15502）。多账号因此不能靠拷贝 ~/.codex/auth.json 实现——托管账号必须是
// 本 App 独立发起的 OAuth 登录，凭据只存 App 私有存储、只由本 App 续期。
// ~/.codex/auth.json 仍只属于 Codex CLI：托管账号的读写与续期不经过它，CLI 账号沿用 CodexAuth 链路。

/// 当前生效账号的来源。cli = 跟随 ~/.codex/auth.json（Codex CLI 登录态，与引入账号切换前一致）；
/// managed = App 内登录的托管账号，以存储内的稳定键标识。
enum AccountSource: Equatable {
    case cli
    case managed(String)

    var encoded: String {
        switch self {
        case .cli: return "cli"
        case .managed(let key): return "managed:" + key
        }
    }

    init(encoded: String) {
        let key = String(encoded.dropFirst("managed:".count))
        self = encoded.hasPrefix("managed:") && !key.isEmpty ? .managed(key) : .cli
    }
}

struct ManagedAccount: Equatable {
    var key: String
    var tokens: CodexAuth.Tokens
    var addedAt: Date
    /// 续期被服务端明确拒绝（refresh token 已失效），需用户重新登录；凭据原样保留只为展示邮箱
    var needsReauth: Bool

    var snapshot: CodexAuth.Snapshot { CodexAuth.Snapshot(tokens: tokens) }
    /// 与 ~/.codex/auth.json 账号同一套稳定身份（account:<sub>|<workspace>），周期历史分区天然一致
    var identity: String? { CodexAuth.identity(snapshot) }

    static func == (lhs: ManagedAccount, rhs: ManagedAccount) -> Bool {
        lhs.key == rhs.key && lhs.addedAt == rhs.addedAt && lhs.needsReauth == rhs.needsReauth
            && lhs.tokens.email == rhs.tokens.email && CodexAuth.sameAuth(lhs.tokens, rhs.tokens)
    }
}

/// 托管账号凭据存储：~/Library/Application Support/CodexUsage/accounts-v1.json（0600，目录 0700）。
/// 本 App 是唯一写者：文件只在首次访问时读一次，此后读走内存、写立即落盘；所有入口都在锁内，
/// 401 续期回调来自 URLSession 队列也能安全写入。身份不落盘，加载后由凭据现算。
final class ManagedAccountStore: Sendable {
    typealias Writer = @Sendable (_ data: Data, _ path: String) throws -> Void

    private struct StoredAccount: Codable {
        var key: String
        var accessToken: String
        var refreshToken: String?
        var idToken: String?
        var accountID: String?
        var addedAt: Date
        var needsReauth: Bool

        var model: ManagedAccount {
            ManagedAccount(key: key, tokens: CodexAuth.Tokens(accessToken: accessToken, refreshToken: refreshToken,
                idToken: idToken, email: CodexAuth.jwtEmail(idToken), accountID: accountID),
                addedAt: addedAt, needsReauth: needsReauth)
        }
    }

    private struct Header: Decodable { var schema: Int? }

    private struct Document: Codable {
        var schema = 1
        var active = AccountSource.cli.encoded
        var accounts: [StoredAccount] = []
    }

    enum StoreError: Error {
        /// 文件由更新版本的 CodexUsage 写入：本版本只读，不用旧格式覆盖
        case newerFormat
        case unreadable
        case writeFailed

        var message: String {
            switch self {
            case .newerFormat: return "账号数据来自更新版本，请升级 CodexUsage"
            case .unreadable: return "无法读取账号文件，已保留原文件。请检查 accounts-v1.json 后重启应用"
            case .writeFailed: return "账号凭据保存失败，请重试"
            }
        }
    }

    static func defaultPath() -> String {
        NSHomeDirectory() + "/Library/Application Support/CodexUsage/accounts-v1.json"
    }

    /// 身份只以哈希前缀出现在文件里，与 QuotaCycleCoordinator.accountKey 的做法一致
    static func key(forIdentity identity: String) -> String {
        SHA256.hash(data: Data(("managed-account-v1|" + identity).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private struct State: Sendable {
        var document = Document()
        var isLoaded = false
        var loadFailure: StoreError?

        var activeSource: AccountSource { AccountSource(encoded: document.active) }
        var activeKey: String? {
            if case .managed(let key) = activeSource { return key }
            return nil
        }

        func account(key: String) -> ManagedAccount? {
            document.accounts.first { $0.key == key }?.model
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let path: String
    private let writer: Writer

    init(path: String = ManagedAccountStore.defaultPath(),
         writer: @escaping Writer = { data, target in try AtomicJSONFile.replace(data, at: target) }) {
        self.path = path
        self.writer = writer
    }

    // 首次加载、身份校验、凭据轮换和持久化在同一临界区完成。锁外只传递快照。
    private func withLoadedState<T: Sendable>(_ body: @Sendable (inout State) throws -> T) rethrows -> T {
        try state.withLock { state in
            loadIfNeeded(&state)
            return try body(&state)
        }
    }

    private func loadIfNeeded(_ state: inout State) {
        guard !state.isLoaded else { return }
        state.isLoaded = true
        // 只有文件确实不存在时才允许新建。读取失败后不能用空列表覆盖原有账号。
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: path)) }
        catch {
            if (error as? CocoaError)?.code != .fileReadNoSuchFile { state.loadFailure = .unreadable }
            return
        }
        // 更新版本写的文件不能被本版本的旧格式覆盖：降级运行期间整个存储只读
        if let schema = (try? JSONDecoder().decode(Header.self, from: data))?.schema, schema != 1 {
            state.loadFailure = .newerFormat
            return
        }
        guard let decoded = try? JSONDecoder().decode(Document.self, from: data),
              Set(decoded.accounts.map(\.key)).count == decoded.accounts.count,
              decoded.accounts.allSatisfy({ account in
                  guard !account.accessToken.isEmpty, let identity = account.model.identity,
                        identity.hasPrefix("account:") else { return false }
                  return account.key == Self.key(forIdentity: identity)
              }) else {
            state.loadFailure = .unreadable
            return
        }
        state.document = decoded
        if let key = state.activeKey, state.account(key: key) == nil {
            state.document.active = AccountSource.cli.encoded
        }
    }

    /// 落盘失败只记日志（不含任何凭据内容）；返回是否写成功
    @discardableResult
    private func persistLocked(_ state: State) -> Bool {
        guard state.loadFailure == nil else { return false }
        do {
            try writer(try JSONEncoder().encode(state.document), path)
            excludeFromBackupLocked()
            return true
        } catch {
            NSLog("[CodexUsage] managed account store write failed: %@", (error as NSError).domain)
            return false
        }
    }

    /// 凭据文件不进 Time Machine 等备份
    private func excludeFromBackupLocked() {
        var url = URL(fileURLWithPath: path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    var activeSource: AccountSource { withLoadedState { $0.activeSource } }

    func account(key: String) -> ManagedAccount? { withLoadedState { $0.account(key: key) } }

    // 读取失败、损坏或新版存储不能视为单账号。无需生成和排序全部账号模型。
    var knownAccountCount: Int? {
        withLoadedState { $0.loadFailure == nil ? $0.document.accounts.count : nil }
    }

    var loginBlocker: StoreError? { withLoadedState { $0.loadFailure } }

    var all: [ManagedAccount] {
        withLoadedState { state in
            state.document.accounts.map { $0.model }.sorted { $0.addedAt < $1.addedAt }
        }
    }

    /// 用户发起的列表和选择变更以写盘成功为准。调用方持锁，凭据轮换另有失败处理。
    private func commitLocked(_ next: Document, in state: inout State) -> Bool {
        let previous = state.document
        state.document = next
        guard persistLocked(state) else { state.document = previous; return false }
        return true
    }

    @discardableResult
    func setActive(_ source: AccountSource) -> Bool {
        withLoadedState { state in
            if case .managed(let key) = source, state.account(key: key) == nil { return false }
            guard source != state.activeSource else { return true }
            var next = state.document
            next.active = source.encoded
            return commitLocked(next, in: &state)
        }
    }

    /// 登录成功后入库：按稳定身份定键，同身份覆盖旧凭据（重新登录）并清除失效标记。
    /// 必须先落盘再返回——刚换到的 refresh token 只存在这一份，写不进去就不算添加成功。
    /// 身份不稳定（缺 sub 或 workspace）的登录不接受，返回 nil。
    @discardableResult
    func upsert(tokens: CodexAuth.Tokens, activate: Bool = false, now: Date = Date()) throws -> ManagedAccount? {
        let identity = CodexAuth.identity(CodexAuth.Snapshot(tokens: tokens))
        guard !tokens.accessToken.isEmpty, let identity, identity.hasPrefix("account:") else { return nil }
        let key = Self.key(forIdentity: identity)
        return try withLoadedState { state in
            if let loadFailure = state.loadFailure { throw loadFailure }
            var next = state.document
            var stored = StoredAccount(key: key, accessToken: tokens.accessToken, refreshToken: tokens.refreshToken,
                idToken: tokens.idToken, accountID: tokens.accountID, addedAt: now, needsReauth: false)
            if let index = next.accounts.firstIndex(where: { $0.key == key }) {
                stored.addedAt = next.accounts[index].addedAt
                next.accounts[index] = stored
            } else {
                next.accounts.append(stored)
            }
            if activate { next.active = AccountSource.managed(key).encoded }
            guard commitLocked(next, in: &state) else { throw StoreError.writeFailed }
            return stored.model
        }
    }

    /// 移除托管账号；移除的正是当前账号时回落到 Codex CLI 账号。返回是否真的移除了
    @discardableResult
    func remove(key: String) -> Bool {
        withLoadedState { state in
            guard let index = state.document.accounts.firstIndex(where: { $0.key == key }) else { return false }
            var next = state.document
            next.accounts.remove(at: index)
            if state.activeKey == key { next.active = AccountSource.cli.encoded }
            return commitLocked(next, in: &state)
        }
    }

    /// 401 续期使用某个账号的读写句柄：只读写该账号，绝不触碰 ~/.codex/auth.json
    func handle(key: String) -> ManagedAccountHandle { ManagedAccountHandle(store: self, key: key) }

    /// 命令行诊断（--once / --official-usage-check）按「当前显示账号」取凭据，与面板同源
    func activeForDiagnostics() -> (source: AccountSource, snapshot: CodexAuth.Snapshot?, store: CredentialStore) {
        let source = activeSource
        if case .managed(let key) = source, let account = account(key: key) {
            return (source, account.snapshot, handle(key: key))
        }
        return (.cli, CodexAuth.loadWithMode().snapshot, CodexAuthFileStore())
    }

    // 句柄入口（同样持锁）
    fileprivate func rotate(key: String, expected: CodexAuth.Tokens, accessToken: String,
                            refreshToken: String?, idToken: String?) -> (access: String, wrote: Bool) {
        withLoadedState { state in
            guard let index = state.document.accounts.firstIndex(where: { $0.key == key }) else { return ("", false) }
            // 与 auth.json 写回同一纪律：只改 token 字段，比对失败即放弃（另一路续期已先完成）
            guard CodexAuth.sameAuth(expected, state.document.accounts[index].model.tokens) else {
                return (state.document.accounts[index].accessToken, false)
            }
            state.document.accounts[index].accessToken = accessToken
            if let refreshToken, !refreshToken.isEmpty { state.document.accounts[index].refreshToken = refreshToken }
            if let idToken, !idToken.isEmpty { state.document.accounts[index].idToken = idToken }
            state.document.accounts[index].needsReauth = false
            // 写盘失败时内存仍保留新凭据（本进程可继续用），重启后读到旧凭据会经 invalid_grant 转为需重新登录
            return (accessToken, persistLocked(state))
        }
    }

    fileprivate func markNeedsReauth(key: String, expected: CodexAuth.Tokens) {
        withLoadedState { state in
            guard let index = state.document.accounts.firstIndex(where: { $0.key == key }),
                  !state.document.accounts[index].needsReauth,
                  CodexAuth.sameAuth(expected, state.document.accounts[index].model.tokens) else { return }
            state.document.accounts[index].needsReauth = true
            persistLocked(state)
        }
    }
}

final class ManagedAccountHandle: CredentialStore {
    private let store: ManagedAccountStore
    private let key: String
    init(store: ManagedAccountStore, key: String) {
        self.store = store
        self.key = key
    }
    let readFailureMessage = "账号凭据不可用"
    let writeFailureMessage = "保存账号凭据失败"
    func load() -> CodexAuth.Snapshot? { store.account(key: key)?.snapshot }
    func commitRotated(expected: CodexAuth.Tokens, accessToken: String, refreshToken: String?, idToken: String?)
        throws -> (access: String, wrote: Bool) {
        store.rotate(key: key, expected: expected, accessToken: accessToken, refreshToken: refreshToken, idToken: idToken)
    }
    func refreshRejectedPermanently(expected: CodexAuth.Tokens) { store.markNeedsReauth(key: key, expected: expected) }
}

// MARK: - 账号菜单行模型

/// 菜单与面板共享展示摘要，不保存 QuotaData 中的凭据轮换证据，不写周期历史。
struct AccountSummary: Equatable {
    // CLI 行的位置固定，登录账号会变。后台结果必须与发起查询时的账号一致。
    let cliIdentity: String?
    let usageWindow: AccountUsageWindow?
    // 来自该账号的额度响应，仅供面板标注套餐，不根据窗口类型推断。
    let planType: String?
    // 估算使用原始百分比，菜单行仍显示取整后的余量。
    let used5h: Double?
    let used7d: Double?
    var remaining5h: Int? { Fmt.remaining(used5h) }
    var remaining7d: Int? { Fmt.remaining(used7d) }
    /// 套餐只有非 5h/7d 窗口时的标签与剩余（如 Free 套餐的 30 天窗口：「30d」/100）
    var otherWindow: OtherQuotaWindow?
    var otherLabel: String? { otherWindow?.rowLabel }
    var otherRemaining: Int? { Fmt.remaining(otherWindow?.usedPercent) }
    var failed = false
    var fetchedAt: Date?
    var reset5h: Date?
    var reset7d: Date?
    var resetCredits: Int?

    func isStale(at now: Date) -> Bool {
        CodexFreshness.isStale(lastSuccess: fetchedAt, hasData: true, now: now, after: QuotaOverview.staleAfter)
    }

    init(_ result: QuotaData, cliIdentity: String? = nil, now: Date = Date()) {
        self.cliIdentity = cliIdentity
        planType = result.planType
        usageWindow = result.sevenDayError == nil && !result.sevenDayUnavailable
            ? AccountUsageWindow(plan: result.planType, reset: result.sevenDay?.reset?.timeIntervalSince1970) : nil
        used5h = result.fiveHourNotApplicable ? nil : result.fiveHour?.usedPercent
        used7d = result.sevenDay?.usedPercent
        failed = result.error != nil
        fetchedAt = now
        reset5h = result.fiveHour?.reset
        reset7d = result.sevenDay?.reset
        otherWindow = result.otherWindow
        resetCredits = result.resetCredits
    }

    /// 当前账号直接取面板已合并的数值
    init(current usage: UsageData) {
        cliIdentity = nil
        usageWindow = nil
        planType = usage.planType
        used5h = usage.fiveHourNotApplicable ? nil : usage.fiveHour?.usedPercent
        used7d = usage.sevenDay?.usedPercent
        reset5h = usage.fiveHour?.reset
        reset7d = usage.sevenDay?.reset
        otherWindow = usage.otherWindow
        failed = usage.quotaError != nil
    }
}

struct AccountRowModel: Equatable {
    enum Status: Equatable { case ok, loading, needsReauth, unavailable, failed }
    var source: AccountSource
    var title: String
    /// 行内来源标记：仅 Codex CLI 当前登录的账号带 "CLI"
    var tag: String?
    var isCurrent: Bool
    var remaining5h: Int?
    var remaining7d: Int?
    var otherLabel: String? = nil
    var otherRemaining: Int? = nil
    var status: Status
    var background: AccountSummary?
    var duplicatesCurrentIdentity = false
    var state5h: WindowState = .fresh
    var state7d: WindowState = .fresh
    var stateOther: WindowState = .fresh

    enum WindowState {
        case fresh, elapsed, stale
        init(reset: Date?, stale: Bool, now: Date) {
            if let reset, reset <= now { self = .elapsed }
            else { self = stale ? .stale : .fresh }
        }
    }

    /// 未提供的窗口不列出。已重置或过期的窗口保留位置，菜单和旁白都不再报旧余量。
    struct MenuWindow {
        let label: String
        let spokenPrefix: String
        let value: Int
        let state: WindowState
        var remaining: Int? { state == .fresh ? value : nil }
        var valueText: String {
            switch state {
            case .fresh: return "\(value)%"
            case .elapsed: return "待确认"
            case .stale: return "已过期"
            }
        }
        var spokenText: String {
            switch state {
            case .fresh: return "剩余 " + valueText
            case .elapsed: return "已到重置时间，等待确认"
            case .stale: return "额度已过期"
            }
        }
    }

    var menuWindows: [MenuWindow] {
        var result: [MenuWindow] = []
        if let remaining5h {
            result.append(.init(label: "5h", spokenPrefix: "5 小时", value: remaining5h, state: state5h))
        }
        if let remaining7d {
            result.append(.init(label: "7d", spokenPrefix: "7 天", value: remaining7d, state: state7d))
        }
        if let otherLabel, let otherRemaining {
            result.append(.init(label: otherLabel, spokenPrefix: otherLabel + " ", value: otherRemaining, state: stateOther))
        }
        return result
    }

    /// 完整的辅助功能描述（邮箱、来源、是否当前、额度），挂在菜单项的辅助功能帮助上
    var accessibilityTitle: String {
        var parts = [title]
        if let tag { parts.append(tag == "CLI" ? "Codex CLI 登录账号" : tag) }
        if isCurrent { parts.append("当前显示") }
        switch status {
        case .ok:
            for window in menuWindows {
                parts.append(window.spokenPrefix + window.spokenText)
            }
        case .loading: parts.append("额度加载中")
        case .needsReauth: parts.append("需要重新登录")
        case .unavailable: parts.append("无额度数据")
        case .failed: parts.append("额度查询失败")
        }
        return parts.joined(separator: "，")
    }
}

enum AccountSwitcherRows {
    /// 组装菜单行：Codex CLI 当前登录账号固定第一行，其后是按添加顺序的托管账号。
    /// 托管账号与 CLI 当前账号身份相同时不单列（CLI 行优先；CLI 换号后它自然重新出现），
    /// 但它正是当前显示的账号时必须保留——否则菜单里没有带勾选的行。
    /// `live` 是当前账号的面板实时值；非当前账号取 5 分钟摘要。
    static func build(cliSnapshot: CodexAuth.Snapshot?, cliUsesAPIKey: Bool, managed: [ManagedAccount],
                      summaries: [String: AccountSummary], active: AccountSource, live: AccountSummary,
                      liveStale: (five: Bool, seven: Bool, other: Bool) = (false, false, false),
                      now: Date = Date()) -> [AccountRowModel] {
        let cliIdentity = CodexAuth.identity(cliSnapshot)
        let cached = summaries[AccountSource.cli.summaryKey]
        let matching = cliIdentity != nil && cached?.cliIdentity == cliIdentity ? cached : nil
        let cliUnavailable = cliSnapshot == nil || cliUsesAPIKey
        let cliSummary = cliUnavailable ? nil : (active == .cli ? live : matching)
        var rows = [AccountRowModel(
            source: .cli,
            title: cliSnapshot?.tokens.email ?? (cliUsesAPIKey ? "API Key 登录" : "未登录 Codex"),
            tag: "CLI",
            isCurrent: active == .cli,
            remaining5h: cliSummary?.remaining5h,
            remaining7d: cliSummary?.remaining7d,
            otherLabel: cliSummary?.otherLabel,
            otherRemaining: cliSummary?.otherRemaining,
            status: cliUnavailable ? .unavailable : status(cliSummary),
            background: active == .cli ? nil : cliSummary)]
        var workspaceIDs = [cliSnapshot?.tokens.accountID]
        for account in managed where isListed(account, cliIdentity: cliIdentity, active: active) {
            workspaceIDs.append(account.tokens.accountID)
            let current = active == .managed(account.key)
            if current && !account.needsReauth && account.identity == cliIdentity {
                rows[0].duplicatesCurrentIdentity = true
            }
            let summary = current ? live : summaries[account.key]
            rows.append(AccountRowModel(
                source: .managed(account.key),
                title: account.tokens.email ?? accountTitle(account.tokens.accountID),
                tag: nil,
                isCurrent: current,
                remaining5h: summary?.remaining5h,
                remaining7d: summary?.remaining7d,
                otherLabel: summary?.otherLabel,
                otherRemaining: summary?.otherRemaining,
                status: account.needsReauth ? .needsReauth : status(summary),
                background: current || account.needsReauth ? nil : summary))
        }
        // 一次打开菜单用同一时刻判断各窗口，保留后台原始读数给额度面板显示重置状态。
        for index in rows.indices where rows[index].status == .ok {
            let current = rows[index].isCurrent
            guard let summary = current ? live : rows[index].background else { continue }
            let stale = !current && summary.isStale(at: now)
            rows[index].state5h = .init(reset: summary.reset5h, stale: current ? liveStale.five : stale, now: now)
            rows[index].state7d = .init(reset: summary.reset7d, stale: current ? liveStale.seven : stale, now: now)
            rows[index].stateOther = .init(reset: summary.otherWindow?.reset, stale: current ? liveStale.other : stale, now: now)
        }
        // 同一邮箱可登录不同工作区。菜单、用量概览与用卡确认共用区分后的名称。
        let names = Dictionary(grouping: rows.indices, by: { rows[$0].title.lowercased() })
        for indices in names.values where indices.count > 1 {
            for index in indices {
                if let workspace = workspaceIDs[index], workspace.count >= 4 {
                    rows[index].title += " · " + workspace.suffix(4)
                }
            }
        }
        return rows
    }

    /// 托管账号是否在菜单里单列：与 Codex CLI 当前账号同身份、且不是当前账号的托管账号被 CLI 行吸收。
    /// 菜单行与后台摘要共用这一条规则，避免两处各写一遍后走样。
    static func isListed(_ account: ManagedAccount, cliIdentity: String?, active: AccountSource) -> Bool {
        guard active != .managed(account.key) else { return true }
        return !(cliIdentity != nil && account.identity == cliIdentity)
    }

    /// 还没有摘要 = 加载中；摘要标记失败 = 查询失败
    private static func status(_ summary: AccountSummary?) -> AccountRowModel.Status {
        guard let summary else { return .loading }
        if summary.failed { return .failed }
        return summary.remaining5h == nil && summary.remaining7d == nil && summary.otherRemaining == nil ? .loading : .ok
    }

    static func accountTitle(_ accountID: String?) -> String {
        guard let accountID, accountID.count >= 4 else { return "已添加账号" }
        return "账号 ····" + String(accountID.suffix(4))
    }
}

extension AccountSource {
    var summaryKey: String {
        switch self {
        case .cli: return "cli"
        case .managed(let key): return key
        }
    }
}

// MARK: - 账号菜单行（标准菜单项 + 制表位右对齐摘要）
//
// 账号行用标准 NSMenuItem：点击、悬停高亮、键盘选择与 VoiceOver 全部是系统原生行为。
// 实测 macOS 27：给菜单项挂自定义视图后，系统不画悬停高亮，真实鼠标点击也不触发它的 action。
// 右对齐的额度摘要用右对齐制表位实现：制表位位置 = 内容宽；菜单里有子菜单项时，系统会在所有项
// 右侧预留箭头列（实测 33pt），摘要与菜单右缘因此隔一个箭头列。高亮时整体换成菜单高亮文字色。

/// 当前系统菜单的原生度量（用 NSMenu.size 差值量得，不写死常量）
struct AccountMenuMetrics: Equatable {
    var rowHeight: CGFloat
    /// 标准项标题距菜单左缘（无勾选列时）
    var textInset: CGFloat
    /// 勾选列宽：任一菜单项带 state 时，系统为所有标准项预留
    var stateColumn: CGFloat
    var trailingInset: CGFloat

    /// 账号行标题的起点（与带勾选列的标准项标题对齐）
    var titleX: CGFloat { textInset + stateColumn }

    static let fallback = AccountMenuMetrics(rowHeight: 22, textInset: 14, stateColumn: 18, trailingInset: 14)

    static func measure() -> AccountMenuMetrics {
        func menu(_ titles: [String], state: NSControl.StateValue = .off) -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (index, title) in titles.enumerated() {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.state = index == 0 ? state : .off
                menu.addItem(item)
            }
            menu.update()
            return menu
        }
        let one = menu(["Standard One"]).size
        let two = menu(["Standard One", "Standard Two"]).size
        let single = menu(["A"]).size.width, double = menu(["AA"]).size.width
        // 菜单宽 = 左边距 + 文本 + 右边距；文本宽度用多一个字符的差值消掉
        let insets = single - (double - single)
        let rowHeight = two.height - one.height
        let stateColumn = menu(["Standard One"], state: .on).size.width - one.width
        guard rowHeight >= 16, insets >= 8, stateColumn >= 4 else { return .fallback }
        return AccountMenuMetrics(rowHeight: rowHeight.rounded(), textInset: (insets / 2).rounded(),
                                  stateColumn: stateColumn.rounded(), trailingInset: (insets / 2).rounded())
    }

    /// 量一次即缓存；量不出合理值时退回保守常量
    static let current = measure()
}

@MainActor
enum AccountMenuLayout {
    static let minWidth: CGFloat = 248
    static let maxWidth: CGFloat = 372
    /// 标题与来源标记、来源标记与额度摘要之间的最小间距
    static let tagGap: CGFloat = 6
    static let columnGap: CGFloat = 14

    static let titleFont = NSFont.menuFont(ofSize: 0)
    static let tagFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let summaryFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    /// 额度摘要文字。highlighted 时整体用菜单高亮文字色，与标准项一致
    static func summary(_ row: AccountRowModel, highlighted: Bool) -> NSAttributedString {
        if highlighted {
            return NSAttributedString(string: plainSummary(row), attributes: [
                .font: summaryFont, .foregroundColor: NSColor.selectedMenuItemTextColor])
        }
        var attributes: [NSAttributedString.Key: Any] = [.font: summaryFont, .foregroundColor: NSColor.secondaryLabelColor]
        guard row.status == .ok else {
            // 非正常态整句一个颜色；文案与 plainSummary 同源
            switch row.status {
            case .needsReauth: attributes[.foregroundColor] = PanelAccent.codex.color
            case .failed: attributes[.foregroundColor] = NSColor.systemRed
            default: break
            }
            return NSAttributedString(string: plainSummary(row), attributes: attributes)
        }
        let result = NSMutableAttributedString()
        for (index, window) in row.menuWindows.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: " · ", attributes: [.font: summaryFont, .foregroundColor: NSColor.tertiaryLabelColor])) }
            result.append(NSAttributedString(string: window.label + " ", attributes: attributes))
            let color = window.remaining.map { RemainingColorTier(remaining: $0).color() } ?? .secondaryLabelColor
            result.append(NSAttributedString(string: window.valueText, attributes: [
                .font: summaryFont, .foregroundColor: color]))
        }
        if result.length == 0 { result.append(NSAttributedString(string: "—", attributes: attributes)) }
        return result
    }

    /// 摘要的纯文本（高亮态与宽度计算共用）
    static func plainSummary(_ row: AccountRowModel) -> String {
        switch row.status {
        case .ok:
            let parts = row.menuWindows.map { "\($0.label) \($0.valueText)" }
            return parts.isEmpty ? "—" : parts.joined(separator: " · ")
        case .loading: return "加载中…"
        case .needsReauth: return "需重新登录"
        case .unavailable: return "—"
        case .failed: return "查询失败"
        }
    }

    private static func tagWidth(_ row: AccountRowModel) -> CGFloat {
        row.tag.map { ceil(($0 as NSString).size(withAttributes: [.font: tagFont]).width) + tagGap } ?? 0
    }

    /// 各行「标题 + 来源标记 + 间距 + 摘要」的自然宽度，夹在菜单最小宽与最大宽之间（均扣除标题起点与右边距）。
    /// 它同时是制表位位置：摘要右缘 = 标题起点 + 内容宽。菜单里有子菜单项时，系统还会在所有项右侧预留
    /// 箭头列（实测 macOS 27 为 33pt），摘要与菜单右缘的间距因此比右边距宽一个箭头列。
    static func contentWidth(for rows: [AccountRowModel], metrics: AccountMenuMetrics) -> CGFloat {
        var widest: CGFloat = 0
        for row in rows {
            let title = (row.title as NSString).size(withAttributes: [.font: titleFont]).width
            let summary = ceil(summary(row, highlighted: false).size().width)
            widest = max(widest, title + tagWidth(row) + columnGap + summary)
        }
        let minimum = minWidth - metrics.titleX - metrics.trailingInset
        let maximum = maxWidth - metrics.titleX - metrics.trailingInset
        return min(max(ceil(widest), minimum), maximum)
    }

    /// 一行账号的菜单项标题：邮箱居左（放不下时尾部截断）、摘要右对齐于制表位（位置 = 内容宽）
    static func attributedTitle(_ row: AccountRowModel, contentWidth: CGFloat, highlighted: Bool) -> NSAttributedString {
        let titleColor = highlighted ? NSColor.selectedMenuItemTextColor : NSColor.textColor
        let titleAttributes: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: titleColor]
        let summary = summary(row, highlighted: highlighted)
        let available = max(contentWidth - tagWidth(row) - columnGap - ceil(summary.size().width), 0)
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: truncated(row.title, to: available, attributes: titleAttributes), attributes: titleAttributes))
        if let tag = row.tag {
            result.append(NSAttributedString(string: "  " + tag, attributes: [
                .font: tagFont,
                .foregroundColor: highlighted ? NSColor.selectedMenuItemTextColor.withAlphaComponent(0.72) : .secondaryLabelColor]))
        }
        result.append(NSAttributedString(string: "\t", attributes: titleAttributes))
        result.append(summary)
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: contentWidth, options: [:])]
        style.lineBreakMode = .byTruncatingTail
        result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: result.length))
        return result
    }

    /// 单行尾部截断：放不下时保留放得下的最长前缀加省略号
    static func truncated(_ text: String, to width: CGFloat, attributes: [NSAttributedString.Key: Any]) -> String {
        guard (text as NSString).size(withAttributes: attributes).width > width else { return text }
        var prefix = Substring(text)
        while !prefix.isEmpty, ((prefix + "…") as NSString).size(withAttributes: attributes).width > width {
            prefix = prefix.dropLast()
        }
        return prefix.isEmpty ? "" : prefix + "…"
    }
}

/// 账号菜单项携带的数据：菜单项的 representedObject；高亮切换时在两份标题之间替换
final class AccountMenuEntry: NSObject {
    let row: AccountRowModel
    let normal: NSAttributedString
    let highlighted: NSAttributedString

    @MainActor init(row: AccountRowModel, contentWidth: CGFloat) {
        self.row = row
        normal = AccountMenuLayout.attributedTitle(row, contentWidth: contentWidth, highlighted: false)
        highlighted = AccountMenuLayout.attributedTitle(row, contentWidth: contentWidth, highlighted: true)
    }
}

// MARK: - App 内登录（OAuth 授权码 + PKCE）

/// 协议参数对齐 Codex CLI（codex-rs/login）：client_id 复用其公开值，回调只监听 loopback。
enum AccountLogin {
    enum Failure: Equatable, Error {
        /// 超时未收到回调，或本 App 主动取消
        case timedOut
        case portInUse
        case browserUnavailable
        /// 授权服务器在回调里返回 error（如 access_denied）
        case rejected(String)
        case exchangeFailed(String)
    }

    static let authorizeEndpoint = "https://auth.openai.com/oauth/authorize"
    static let callbackPath = "/auth/callback"
    static let scope = "openid profile email offline_access"
    /// 1455 被占用（如同时有 codex login 在跑）时回退 1457，与上游一致
    static let ports: [UInt16] = [1455, 1457]
    static let timeout: TimeInterval = 600

    struct Pending: Equatable {
        let verifier: String
        let state: String
        let port: UInt16

        /// 与 Codex CLI 一致用 127.0.0.1（监听也只绑 IPv4 loopback，避免 localhost 解析到 ::1）
        var redirectURI: String { "http://127.0.0.1:\(port)\(AccountLogin.callbackPath)" }

        /// prompt=select_account 让授权页弹出账号选择：浏览器若已登录着 CLI 那个账号，不加会直接授权它
        func authorizeURL(clientID: String) -> URL? {
            let items = [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: clientID),
                URLQueryItem(name: "redirect_uri", value: redirectURI),
                URLQueryItem(name: "scope", value: AccountLogin.scope),
                URLQueryItem(name: "code_challenge", value: AccountLogin.challenge(for: verifier)),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "state", value: state),
                URLQueryItem(name: "id_token_add_organizations", value: "true"),
                URLQueryItem(name: "originator", value: "codex-cli-rs"),
                URLQueryItem(name: "prompt", value: "select_account")
            ]
            var components = URLComponents(string: AccountLogin.authorizeEndpoint)
            components?.queryItems = items
            return components?.url
        }
    }

    static func randomBase64URL(count: Int) -> String? {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { return nil }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// PKCE S256：BASE64URL(SHA256(verifier))
    static func challenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 请求行 "GET <target> HTTP/1.1" → (路径, 查询参数)
    static func callbackTarget(requestLine: String) -> (path: String, query: [URLQueryItem])? {
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0].uppercased() == "GET",
              let components = URLComponents(string: "http://127.0.0.1" + parts[1]) else { return nil }
        return (components.path, components.queryItems ?? [])
    }

    /// 回调请求的判定
    enum CallbackVerdict: Equatable {
        /// 授权成功，拿 code 去换 token
        case code(String)
        /// 授权服务器在回调里带了 error（如 access_denied）
        case denied(String)
        /// 不是本次回调（路径不符 / state 不符 / 缺 code）：拒绝该请求并继续等
        case ignore
    }

    /// state 比对不通过只拒绝本次请求、不终止登录：乱入的请求（预取、扫描）不能打断真正的回调
    static func evaluate(path: String, query: [URLQueryItem], state: String) -> CallbackVerdict {
        guard path == callbackPath else { return .ignore }
        if let error = query.first(where: { $0.name == "error" })?.value, !error.isEmpty {
            return .denied(error)
        }
        guard let returned = query.first(where: { $0.name == "state" })?.value,
              constantTimeEqual(returned, state),
              let code = query.first(where: { $0.name == "code" })?.value, !code.isEmpty else { return .ignore }
        return .code(code)
    }

    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Data(lhs.utf8), right = Data(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices { difference |= left[index] ^ right[index] }
        return difference == 0
    }

    static func exchangeRequest(code: String, pending: Pending, clientID: String) -> URLRequest? {
        guard let url = URL(string: Fetcher.refreshURL) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let fields = [("grant_type", "authorization_code"), ("code", code), ("redirect_uri", pending.redirectURI),
                      ("client_id", clientID), ("code_verifier", pending.verifier)]
        let body = fields.map { name, value -> String in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
            return "\(name)=\(encoded)"
        }.joined(separator: "&")
        request.httpBody = body.data(using: .utf8)
        return request.httpBody == nil ? nil : request
    }
}

/// 本地回调监听：只绑 127.0.0.1，只服务本次登录。端口从前往后试，被占用（如同时有
/// codex login 在跑）换下一个。所有状态只在私有队列上读写，对外回调统一回主线程。
final class AccountLoginListener: Sendable {
    private let queue = DispatchQueue(label: "com.local.codex-usage.account-login", qos: .userInitiated)
    private let state: String
    private let onReady: @MainActor @Sendable (UInt16) -> Void
    private let onFinish: @MainActor @Sendable (Result<String, AccountLogin.Failure>) -> Void

    // queue 保证事件次序，锁保护状态转移。Network 操作和对外回调均在锁外。
    private struct Lifecycle: Sendable {
        var listener: NWListener?
        var connections: [NWConnection] = []
        var finished = false
    }
    private let lifecycle = OSAllocatedUnfairLock(initialState: Lifecycle())

    init(state: String, onReady: @escaping @MainActor @Sendable (UInt16) -> Void,
         onFinish: @escaping @MainActor @Sendable (Result<String, AccountLogin.Failure>) -> Void) {
        self.state = state
        self.onReady = onReady
        self.onFinish = onFinish
    }

    /// 传 0 让系统分配临时端口（离线自检用）
    func start(ports: [UInt16]) {
        queue.async { self.bind(ports, index: 0) }
    }

    func cancel(_ reason: AccountLogin.Failure = .timedOut) {
        queue.async { self.finish(reason) }
    }

    private func bind(_ ports: [UInt16], index: Int) {
        guard !lifecycle.withLock({ $0.finished }), index < ports.count else {
            finish(.portInUse)
            return
        }
        let port = ports[index]
        let parameters = NWParameters.tcp
        // 不复用本地端口：与其它进程共占同一端口时回调会被内核分给对方
        parameters.allowLocalEndpointReuse = false
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback),
                                                               port: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        do {
            let listener = try NWListener(using: parameters)
            lifecycle.withLock { $0.listener = listener }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let listener else { return }
                self?.listenerStateChanged(state, from: listener, ports: ports, index: index)
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        } catch {
            lifecycle.withLock { $0.listener = nil }
            bind(ports, index: index + 1)
        }
    }

    private func listenerStateChanged(_ state: NWListener.State, from listener: NWListener,
                                      ports: [UInt16], index: Int) {
        guard lifecycle.withLock({ !$0.finished && $0.listener === listener }) else { return }
        switch state {
        case .ready:
            listener.stateUpdateHandler = nil
            let port = listener.port?.rawValue ?? ports[index]
            DispatchQueue.main.async { self.onReady(port) }
        case .waiting, .failed:
            // 端口被占用（如同时有 codex login 在跑）或暂不可用：换下一个端口，全部失败才报错
            listener.stateUpdateHandler = nil
            listener.cancel()
            lifecycle.withLock { $0.listener = nil }
            bind(ports, index: index + 1)
        case .setup, .cancelled:
            break
        @unknown default:
            break
        }
    }

    /// 同时保持的连接上限：正常只有浏览器一次回调，超出只可能是本机其它进程在占连接
    private static let maximumConnections = 32

    private func accept(_ connection: NWConnection) {
        let accepted = lifecycle.withLock { state in
            guard !state.finished, state.connections.count < Self.maximumConnections else { return false }
            state.connections.append(connection)
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready: self.receive(connection, buffer: Data())
            case .failed, .cancelled: self.drop(connection)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func drop(_ connection: NWConnection) {
        connection.stateUpdateHandler = nil
        lifecycle.withLock { $0.connections.removeAll { $0 === connection } }
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            let headerComplete = buffer.range(of: Data("\r\n\r\n".utf8)) != nil
            if error == nil, !isComplete, !headerComplete, buffer.count < 65_536 {
                self.receive(connection, buffer: buffer)
                return
            }
            self.respond(to: connection, request: buffer)
        }
    }

    /// 只读到请求头即应答；响应发完之后才收尾，避免先关连接让浏览器看不到结果页
    private func respond(to connection: NWConnection, request: Data) {
        let lineEnd = request.firstIndex(of: 0x0A) ?? request.endIndex
        let requestLine = String(data: request.prefix(upTo: lineEnd), encoding: .utf8) ?? ""
        var status = "404 Not Found"
        var body = "<h2>Not found</h2>"
        var outcome: Result<String, AccountLogin.Failure>?
        if let target = AccountLogin.callbackTarget(requestLine: requestLine) {
            status = "400 Bad Request"
            body = "<h2>登录未完成</h2><p>请回到 CodexUsage 重试。</p>"
            switch AccountLogin.evaluate(path: target.path, query: target.query, state: state) {
            case .code(let code):
                status = "200 OK"
                body = "<h2>已收到授权</h2><p>可以关闭此页，回到 CodexUsage 查看登录结果。</p>"
                outcome = .success(code)
            case .denied(let error):
                outcome = .failure(.rejected(error))
            case .ignore:
                break
            }
        }
        let html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>CodexUsage</title></head>"
            + "<body style=\"font-family:-apple-system;text-align:center;padding:48px\">\(body)</body></html>"
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n"
            + "Referrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'"
            + "\r\nConnection: close\r\nContent-Length: \(html.utf8.count)\r\n\r\n"
        let content = Data((head + html).utf8)
        connection.send(content: content, contentContext: NWConnection.ContentContext(identifier: "response"),
                        isComplete: true, completion: .contentProcessed { [weak self, outcome] _ in
            if let outcome { self?.finish(outcome, keeping: connection) }
        })
        // 被忽略的请求、或对端读完结果页后不断开的情况：稍后回收连接
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            connection.cancel()
            self?.drop(connection)
        }
    }

    /// 结束监听。keeping：刚应答完的连接留到对端收到结果页再回收
    private func finish(_ reason: AccountLogin.Failure, keeping served: NWConnection? = nil) {
        finish(.failure(reason), keeping: served)
    }

    private func finish(_ result: Result<String, AccountLogin.Failure>, keeping served: NWConnection? = nil) {
        let previous = lifecycle.withLock { state -> Lifecycle? in
            guard !state.finished else { return nil }
            let previous = state
            state.finished = true
            state.listener = nil
            state.connections.removeAll { $0 !== served }
            return previous
        }
        guard let previous else { return }
        previous.listener?.stateUpdateHandler = nil
        previous.listener?.cancel()
        for connection in previous.connections where connection !== served {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        if let served { queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.drop(served) } }
        DispatchQueue.main.async { self.onFinish(result) }
    }
}

@MainActor
enum AccountLoginFlow {
    typealias Exchange = (_ request: URLRequest?, _ completion: @escaping @Sendable (CodexAuth.Tokens?, String?) -> Void) -> Void

    @MainActor private final class ListenerBox {
        var listener: AccountLoginListener?
    }

    /// 回调只生效一次：超时、取消与真实回调可能先后到达
    @MainActor private final class Once {
        private var done = false
        private let body: (Result<CodexAuth.Tokens, AccountLogin.Failure>) -> Void
        init(_ body: @escaping (Result<CodexAuth.Tokens, AccountLogin.Failure>) -> Void) { self.body = body }
        func call(_ result: Result<CodexAuth.Tokens, AccountLogin.Failure>) {
            guard !done else { return }
            done = true
            body(result)
        }
    }

    /// 一次登录：生成 PKCE 与 state → 监听就绪后打开浏览器 → 收到 code 换 token。
    /// completion 只在主线程回调一次。
    static func start(clientID: String, ports: [UInt16] = AccountLogin.ports, timeout: TimeInterval = AccountLogin.timeout,
                      exchange: @escaping Exchange, openBrowser: @escaping (URL) -> Bool,
                      completion: @escaping (Result<CodexAuth.Tokens, AccountLogin.Failure>) -> Void) {
        let once = Once { result in DispatchQueue.main.async { completion(result) } }
        guard let verifier = AccountLogin.randomBase64URL(count: 32),
              let state = AccountLogin.randomBase64URL(count: 32) else {
            once.call(.failure(.browserUnavailable))
            return
        }
        var pending: AccountLogin.Pending?
        var timeoutWork: DispatchWorkItem?
        var cancel: ((AccountLogin.Failure) -> Void)?
        // onReady / onFinish 都回主线程，以下闭包只在主线程上读写
        // 监听器由盒子唯一持有：登录结束（onFinish 必达：回调、超时、端口失败、浏览器失败）时解除，
        // 既不会在 start 返回后被提前释放，也不会因闭包互相持有而泄漏
        let box = ListenerBox()
        let listener = AccountLoginListener(state: state, onReady: { port in
            let current = AccountLogin.Pending(verifier: verifier, state: state, port: port)
            pending = current
            guard let url = current.authorizeURL(clientID: clientID), openBrowser(url) else {
                cancel?(.browserUnavailable)
                return
            }
            let work = DispatchWorkItem { cancel?(.timedOut) }
            timeoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
        }, onFinish: { result in
            timeoutWork?.cancel()
            box.listener = nil
            switch result {
            case .failure(let failure):
                once.call(.failure(failure))
            case .success(let code):
                guard let pending else {
                    once.call(.failure(.exchangeFailed("登录状态丢失")))
                    return
                }
                exchange(AccountLogin.exchangeRequest(code: code, pending: pending, clientID: clientID)) { tokens, error in
                    DispatchQueue.main.async {
                        if let tokens { once.call(.success(tokens)) }
                        else { once.call(.failure(.exchangeFailed(error ?? "unknown"))) }
                    }
                }
            }
        })
        box.listener = listener
        cancel = { [weak box] reason in box?.listener?.cancel(reason) }
        listener.start(ports: ports)
    }
}
