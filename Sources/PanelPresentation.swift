import AppKit

// 只转换本次显示的副本。真实账号与卡数始终由原来的数据模型和用卡校验决定。
extension UsagePanelModel {
    func hidingAccountNames() -> Self {
        var display = self
        let current = quotaAccounts.firstIndex(where: \.isCurrent)
        let alias = current.map { "账号 \($0 + 1)" } ?? "当前账号"
        if email != nil { display.email = alias }
        for index in display.quotaAccounts.indices {
            display.quotaAccounts[index].title = "账号 \(index + 1)"
        }
        if resetCards?.accountTitle != nil { display.resetCards?.accountTitle = alias }
        if resetCards?.useEnabled == true { display.resetCards?.useTitle = "核对账号" }
        return display
    }

    /// 一个板块只计一次，额度的多个窗口仍分别列出原因。
    struct RefreshFailure: Equatable {
        let card: PanelCardID
        let reasons: [String]
        // 单次额度请求可能同时影响 5 小时和 7 天窗口。只展示一个详情入口。
        static func needsSummary(_ failures: [Self]) -> Bool {
            guard let first = failures.first else { return false }
            return failures.count > 1 || (first.card == .quota && first.reasons.count > 1)
        }

        var accountOnly: Bool {
            card == .tokens && reasons.allSatisfy { $0.hasPrefix("账号用量 · ") }
        }
        var title: String {
            if accountOnly { return "账号用量" }
            return card == .tibo ? "Tibo" : card.title
        }
        var details: [String] { reasons }

        func matches(_ text: String) -> Bool {
            if reasons.contains(text) { return true }
            // 额度明细在汇总中带窗口名，账号图无数据时在卡内另有前缀。
            if card == .quota { return reasons.contains { $0.hasSuffix(" · " + text) } }
            return card == .tokens && reasons.contains("账号用量 · " + text.replacingOccurrences(of: "暂无账号用量数据 · ", with: ""))
        }
    }
    var refreshFailures: [RefreshFailure] {
        func errors(_ notices: [Notice]) -> [String] {
            notices.filter { $0.level == .error }.map(\.text)
        }
        var rows = quotas.flatMap { quota in
            errors(quota.notices).map { "\(quota.title) · \($0)" }
        }
        if rows.isEmpty { rows += errors(notices) }
        return [
            RefreshFailure(card: .quota, reasons: rows),
            RefreshFailure(card: .resetCards, reasons: errors(resetCards?.notices ?? [])),
            RefreshFailure(card: .tibo, reasons: errors(tibo?.notices ?? [])),
            RefreshFailure(card: .tokens, reasons: errors(codexTokens.scanNotices + codexTokens.notices) + (officialError.map { ["账号用量 · " + $0] } ?? []))
        ].filter { !$0.reasons.isEmpty }
    }

    func presentingFailures(quotaVisible: Bool) -> Self {
        var display = self
        guard RefreshFailure.needsSummary(refreshFailures) else {
            // 整体额度错误已经分配给可见窗口时，不再在面板底部重复一份。
            if quotaVisible && quotas.contains(where: { $0.notices.contains { $0.level == .error } }) {
                display.notices.removeAll { $0.level == .error }
            }
            return display
        }
        func compact(_ notices: [Notice]) -> [Notice] {
            guard let failure = notices.first(where: { $0.level == .error }) else { return notices }
            var kept = notices.filter { $0.level != .error }
            if !kept.contains(where: { $0.level == .stale }) {
                kept.append(.stale(failure.lastSuccess))
            }
            return kept
        }
        display.quotas = quotas.map { value in
            var copy = value
            copy.notices = compact(value.notices)
            // 无读数的窗口本身已显示「暂无数据」，详情入口仍保留原始原因。
            if value.remaining == nil && value.resetPresentation == nil {
                copy.notices.removeAll { $0.level == .stale }
            }
            return copy
        }
        for index in quotaAccounts.indices where quotaAccounts[index].isCurrent && quotaAccounts[index].statusText == nil {
            display.quotaAccounts[index].quotas = display.quotas
        }
        if let reset = resetCards { display.resetCards?.notices = compact(reset.notices) }
        if let news = tibo { display.tibo?.notices = compact(news.notices) }
        display.codexTokens.notices = compact(codexTokens.notices)
        display.notices.removeAll { $0.level == .error }
        if officialError != nil { display.officialError = "账号用量未更新" }
        return display
    }
}

/// 原生滚动视图的锚点随内容移动。仅存卡片标识和相对位置，不记录账号或视图。
@MainActor
struct PanelReadingPosition {
    let card: PanelCardID?
    let distance: CGFloat
    let scrollY: CGFloat

    static func top(of view: NSView, in stack: NSStackView) -> CGFloat {
        stack.isFlipped ? view.frame.minY - stack.bounds.minY : stack.bounds.maxY - view.frame.maxY
    }

    init(stack: NSStackView, cards: [PanelCardID: NSView], clip: NSClipView) {
        // 这个面板的文档上沿锚定在 clip 顶部，向下滚动时 bounds.origin.y 为负。
        let y = clip.bounds.minY
        let first = cards.filter { Self.top(of: $0.value, in: stack) + $0.value.frame.height > -y }
            .min { Self.top(of: $0.value, in: stack) < Self.top(of: $1.value, in: stack) }
        scrollY = y
        card = y >= -0.5 ? nil : first?.key
        distance = first.map { Self.top(of: $0.value, in: stack) + y } ?? 0
    }

    func target(in stack: NSStackView, cards: [PanelCardID: NSView]) -> CGFloat {
        guard let card, let view = cards[card] else { return scrollY }
        let relative = -distance >= view.frame.height ? 8 : distance
        return relative - Self.top(of: view, in: stack)
    }
}

/// 手动刷新回执只比较同一账号、同一窗口且有效的两次读数。
struct PanelRefreshResult: Equatable {
    let text: String
    let changedWindow: String?
    var failures: [UsagePanelModel.RefreshFailure] = []

    static func failure(_ items: [UsagePanelModel.RefreshFailure]) -> Self? {
        guard let first = items.first else { return nil }
        let subject = items.count == 1 ? first.title + (first.card == .tibo ? " " : "") : "\(items.count) 项"
        return Self(text: "\(subject)未更新 ›", changedWindow: nil, failures: items)
    }

    // 回执按余额比较。允许同轮的时钟抖动，进度条补间仍要求截止时刻完全一致。
    static func comparable(_ before: [UsagePanelModel.Quota], _ after: [UsagePanelModel.Quota]) -> Bool {
        guard !before.isEmpty, before.count == after.count else { return false }
        return zip(before, after).allSatisfy { old, new in
            guard old.title == new.title, old.kind == new.kind,
                  let a = old.liveRemaining, let b = new.liveRemaining,
                  let prior = old.resetPresentation, let end = new.resetPresentation else { return false }
            // 七天用量回落可能先于历史确认，不提前把回补当成本轮消费变化。
            return !(new.kind == .sevenDay && b > a) &&
                abs(end.resetAt.timeIntervalSince(prior.resetAt)) <= QuotaCyclePolicy().resetJitter
        }
    }

    static func comparing(_ before: [UsagePanelModel.Quota], _ after: UsagePanelModel) -> Self? {
        guard after.quotaErrorLine == nil, after.refreshFailures.isEmpty,
              comparable(before, after.quotas) else { return nil }
        let changes = zip(before, after.quotas).compactMap { old, new -> Self? in
            guard let a = old.liveRemaining, let b = new.liveRemaining, a != b else { return nil }
            let title = new.title.replacingOccurrences(of: "窗口", with: "")
            return Self(text: "\(title) \(a)% → \(b)%", changedWindow: new.title)
        }
        if changes.count == 1 { return changes[0] }
        return Self(text: changes.isEmpty ? "额度无变化" : "额度已更新", changedWindow: nil)
    }
}

/// 用卡成功和两个窗口的额度回补可以分开到达。只在面板内暂存确认前的余额。
struct PanelQuotaReset {
    let operation: String
    let until: Date
    private var windows: [String: (kind: QuotaPace?, remaining: Int?)] = [:]

    init(operation: String, until: Date, before: [UsagePanelModel.Quota]) {
        self.operation = operation
        self.until = until
        for quota in before { windows[quota.title] = (quota.kind, quota.liveRemaining) }
    }

    mutating func boundary(from old: UsagePanelModel.Quota?, to new: UsagePanelModel.Quota) -> QuotaTransition.Boundary? {
        guard let baseline = windows[new.title], baseline.kind == new.kind,
              let value = new.liveRemaining else { return nil }
        // 缺窗后恢复原值、短时消耗或反弹到原值都不能用掉这次确认。
        if let before = baseline.remaining, value > before {
            windows.removeValue(forKey: new.title)
            return .confirmed
        }
        if value == 100 {
            windows.removeValue(forKey: new.title)
        } else if baseline.remaining == nil {
            // 确认时已缺窗，只能从第一个有效读数重新观察。
            windows[new.title] = (new.kind, value)
        }
        return old?.liveRemaining == value ? nil : .uncertain
    }
}

/// 只在同一展示账号、实际截止时刻一致时补间。跨轮直接显示新数值，绝不从零起跑。
enum QuotaTransition: Equatable {
    case replace, unchanged, value, renewed, expired, restored

    enum Boundary { case uncertain, confirmed }

    static func resolve(from old: UsagePanelModel.Quota, to new: UsagePanelModel.Quota,
                        sameAccount: Bool, manual: Bool, boundary: Boundary? = nil) -> Self {
        guard sameAccount, old.title == new.title, old.kind == new.kind else { return .replace }
        if let boundary {
            guard boundary == .confirmed, let current = new.liveRemaining,
                  let previous = old.liveRemaining, current > previous else { return .replace }
            return .renewed
        }
        guard let end = new.resetPresentation, let prior = old.resetPresentation else {
            return new.liveRemaining == nil && old.liveRemaining != nil ? .expired : .replace
        }
        guard let current = new.liveRemaining else { return old.liveRemaining == nil ? .unchanged : .expired }
        // 旧截止刚好落到过去时也可能只是时钟抖动。两个分支使用相同的换轮容差。
        let advanced = end.resetAt.timeIntervalSince(prior.resetAt) > QuotaCyclePolicy().resetJitter
        if prior.phase == .elapsed { return advanced ? .renewed : .restored }
        guard let previous = old.liveRemaining else { return .restored }
        guard end.resetAt == prior.resetAt else {
            return advanced && current > previous && current == 100 ? .renewed : .replace
        }
        guard current != previous else { return .unchanged }
        if new.kind == .sevenDay && current > previous { return .replace }
        return manual ? .value : .replace
    }
}
