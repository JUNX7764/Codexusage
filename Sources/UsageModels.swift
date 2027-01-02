import Foundation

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
    var estimateFrom: Date?     // 预告归入历史时按预估窗口开始时间排序
    var estimateThrough: Date?  // 窗口结束即退出预告位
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
    var occurredOn: String? = nil  // 保留完整的北京时间日期，跨年排序不能只用 MM-dd
    var occurrenceDay: String? { occurredOn.map { String($0.suffix(5)) } }
    var audience: String? = nil
    var presentationExpired = false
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
    var cindySampleDay: String?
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

enum CodexFreshness {
    static func isStale(lastSuccess: Date?, hasData: Bool, now: Date, after: TimeInterval) -> Bool {
        guard hasData else { return false }
        guard let lastSuccess = lastSuccess else { return true }
        return !(0...after).contains(now.timeIntervalSince(lastSuccess))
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
