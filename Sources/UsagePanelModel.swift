import AppKit

// MARK: - 自定义下拉面板（typed model + 原生 AppKit 组件）

struct UsagePanelModel: Equatable {
    enum NoticeLevel: Equatable {
        // 旧数据不能用于实时比较，但不需要和待核对的用卡记录使用同样的警示色。
        case info, stale, warning, error
    }
    struct Notice: Equatable {
        var text: String
        var level: NoticeLevel
        var lastSuccess: Date? = nil

        static func refreshFailure(_ reason: String, last: Date?) -> Self {
            let suffix = last.map { " · 最后成功 \(Fmt.dayTime($0))" } ?? ""
            return Self(text: reason + suffix, level: .error, lastSuccess: last)
        }

        static func stale(_ last: Date?) -> Self {
            Self(text: last.map { "上次更新 \(Fmt.dayTime($0))" } ?? "数据未更新", level: .stale)
        }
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
        var unavailable = false

        // 到期后不沿用上轮数值。有警告时仍能显示上次余量，但不做匀速比较。
        var displayableRemaining: Int? {
            guard !unavailable, resetPresentation?.phase != .elapsed, let remaining, (0...100).contains(remaining) else { return nil }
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
            guard !unavailable, let pace, pace.isFinite, (0...1).contains(pace) else { return nil }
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
        var kind: TiboDisplay.Kind
        var confirmed: Bool { kind == .confirmed }
        var item: NSMenuItem?
        var unreadKey: String?
        var eventKey: String?
        var isCredit = false
        var audience: String? = nil
        var pendingWindow: String? = nil
        var toolTip: String { pendingWindow.map { text + "\n原预估时间 · " + $0 } ?? text }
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
            l.text == r.text && l.kind == r.kind && l.unreadKey == r.unreadKey
                && l.eventKey == r.eventKey && l.isCredit == r.isCredit && l.audience == r.audience
                && l.pendingWindow == r.pendingWindow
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
        // 本机扫描状态合并为一个图标，原始错误仍参与刷新结果和详情。
        var scanNotices: [Notice] = []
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

        func fraction(of sum: Double) -> Double? {
            guard sum.isFinite, sum > 0, let total, (0...sum).contains(total),
                  total > 0 || (status != .failed && missingCalls == 0) else { return nil }
            return total / sum
        }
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
