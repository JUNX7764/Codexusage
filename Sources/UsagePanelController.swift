import AppKit

@MainActor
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
    var usesEmber: Bool { design == .ember }
    private var showingEmberContent: Bool {
        usesEmber && !showingCardSettings && updateConfirmation == nil
    }
    var showingEmberSummary: Bool { showingEmberContent && (!emberDetails || presentedByHover) }
    private var showsEmberQuota: Bool {
        showingEmberContent && (showingEmberSummary || panelLayout.isVisible(.quota))
    }
    var canToggleEmberDetails: Bool {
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
    private var renderedFailureSummary = false
    private var revealNextAccount = false
    private static let maskEmailKey = "panel.hoverOpen.hideEmail"
    private var maskEmailOnHover = true
    private var refreshStarted: TimeInterval?
    private var initialQuotas: [UsagePanelModel.Quota]?
    private var quotaReset: PanelQuotaReset?
    private var refreshReceipt: PanelRefreshResult?
    private var receiptDismissal: DispatchWorkItem?
    private var pendingClose: DispatchWorkItem?
    private var panelGeneration = 0
    private var previousDetailPosition: PanelReadingPosition?
    private var activeCycles: QuotaCycleChart? {
        renderedCards[.quotaHistory].flatMap { descendants($0).compactMap { $0 as? QuotaCycleChart }.first }
    }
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
    var hasIsolatedPreviewMonitors: Bool { localMonitor != nil && globalMonitor == nil }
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
    private let emberPullBackground = EmberPullBackground()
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
        workspaceObserver = MainEvents.observe(NSWorkspace.shared.notificationCenter,
                                               NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) { [weak self] in
            guard let self else { return }
            if !PanelMotion.enabled {
                self.stopMotion()
                self.finishPendingClose()
            }
            self.applyBackgroundStyle(refreshAccessibility: true)
        }
        popover.contentViewController = contentController
        // 合成事件测试自己投递 Esc 和窗外点击，隔离其他应用造成的失焦与鼠标事件。
        popover.behavior = PanelPreview.simulatesPanelEvents ? .applicationDefined : .transient
        popover.animates = false
        popover.delegate = self
        if CommandLine.arguments.contains("--visual-preview-dark") {
            popover.appearance = NSAppearance(named: .darkAqua)
        }
    }

    isolated deinit {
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
        let clip = scrollView.contentView
        // 底色与文档共用裁剪坐标，跟随弹性回弹。向首行背后多铺 1pt，覆盖停靠时的像素取整误差。
        clip.addSubview(emberPullBackground, positioned: .below, relativeTo: stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: clip.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            emberPullBackground.bottomAnchor.constraint(equalTo: stack.topAnchor, constant: 1),
            emberPullBackground.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            emberPullBackground.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            emberPullBackground.heightAnchor.constraint(equalTo: clip.heightAnchor, constant: 1)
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
                self?.refreshPanelLayout(animating: .quota)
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

    // 用卡确认、额度响应和历史发布各自到达。每次确认只登记一次，分别等待两个窗口的新读数。
    func confirmQuotaReset(operation: String, at date: Date, before: [UsagePanelModel.Quota]? = nil) {
        let until = date + QuotaCyclePolicy().confirmationMaxDelay
        guard until >= Date(), quotaReset?.operation != operation,
              until > (quotaReset?.until ?? .distantPast) else { return }
        quotaReset = PanelQuotaReset(operation: operation, until: until, before: before ?? model?.quotas ?? [])
        initialQuotas = nil
        if refreshReceipt != nil { invalidateRefreshFeedback(resetFooter: true) }
    }

    private func quotaBoundaries(from previous: UsagePanelModel?, to next: UsagePanelModel)
        -> [String: QuotaTransition.Boundary] {
        guard let previous else { return [:] }
        let prior = previous.quotaHistory.state
        let history = next.quotaHistory.state
        if let id = prior.current?.id, let event = history.redemptions.last(where: {
            $0.status == .reset && $0.baselineCycleID == id
        }), !prior.redemptions.contains(where: { $0.operationHash == event.operationHash && $0.status == .reset }) {
            // 历史与新读数同批发布时，self.model 已是新值。
            confirmQuotaReset(operation: event.operationHash, at: event.responseAt, before: previous.quotas)
        }
        if let reset = quotaReset, reset.until < Date() { quotaReset = nil }
        var boundaries: [String: QuotaTransition.Boundary] = [:]
        for quota in next.quotas {
            let key = quota.title
            boundaries[key] = quotaReset?.boundary(from: previous.quotas.first { $0.title == key }, to: quota)
            guard quota.kind == .sevenDay, prior.current?.id != history.current?.id else { continue }
            // 缺口、切换套餐或加载历史也可能改变 ID，只在明确换轮时提示。
            let renewed = prior.current != nil &&
                (history.current?.startKind == .redeemed || history.current?.startKind == .observedTransition)
            if boundaries[key] == nil { boundaries[key] = renewed ? .confirmed : .uncertain }
        }
        return boundaries
    }

    private func updateRefreshFeedback(previous: UsagePanelModel?, next: UsagePanelModel, crossedBoundary: Bool) -> Bool {
        guard isOpen else { return false }
        let continuous = !crossedBoundary && PanelRefreshResult.comparable(previous?.quotas ?? [], next.quotas)
        if let receipt = refreshReceipt,
           receipt.failures != next.refreshFailures || (receipt.failures.isEmpty &&
               (!continuous || previous?.quotas.map(\.liveRemaining) != next.quotas.map(\.liveRemaining))) {
            invalidateRefreshFeedback(resetFooter: true)
        }
        if next.refreshInFlight && previous?.refreshInFlight != true {
            invalidateRefreshFeedback()
            refreshStarted = ProcessInfo.processInfo.systemUptime
            initialQuotas = previous?.quotas
        }
        // 刷新途中曾缺窗或换轮，即使结束时又有值，也不再拿旧基准作比较。失败详情仍可展示。
        if !continuous { initialQuotas = nil }
        guard !next.refreshInFlight, previous?.refreshInFlight == true else { return false }
        defer { initialQuotas = nil; refreshStarted = nil }
        guard refreshStarted != nil,
              let result = PanelRefreshResult.failure(next.refreshFailures) ??
                  initialQuotas.flatMap({ PanelRefreshResult.comparing($0, next) }) else { return false }
        refreshReceipt = result
        let generation = panelGeneration
        let dismissal = DispatchWorkItem { [weak self] in
            guard let self, self.isOpen, self.panelGeneration == generation, self.refreshReceipt == result else { return }
            self.invalidateRefreshFeedback(resetFooter: true)
        }
        receiptDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + (result.failures.isEmpty ? 1.9 : 5), execute: dismissal)
        return true
    }

    /// 经典版只在当前账号、同一窗口的有效读数之间补间。跨轮与数据失效沿用暖光的判定。
    private func transitionClassicQuota(from oldCard: NSView, previous: UsagePanelModel, next: UsagePanelModel,
                                        manual: Bool, boundaries: [String: QuotaTransition.Boundary]) {
        guard PanelMotion.enabled, let card = renderedCards[.quota] else { return }
        let source = next.quotaAccounts.first(where: \.isCurrent)?.source.encoded ?? "live"
        let prior = descendants(oldCard).compactMap { $0 as? QuotaWindowView }
        let rows = descendants(card).compactMap { $0 as? QuotaWindowView }
        for value in next.quotas {
            let id = "quotaProgress-\(source)-\(value.title)"
            guard let row = rows.first(where: { $0.progress.identifier?.rawValue == id }),
                  let old = prior.first(where: { $0.progress.identifier?.rawValue == id }),
                  let before = previous.quotas.first(where: { $0.title == value.title }) else { continue }
            let boundary = boundaries[value.title]
            if old === row {
                if boundary != nil && row.progress.isTransitioning { PanelMotion.stop(in: row.progress.layer) }
                continue
            }
            switch QuotaTransition.resolve(from: before, to: value, sameAccount: true, manual: manual, boundary: boundary) {
            case .value: row.progress.transition(from: old.progress)
            case .renewed: row.progress.flash()
            case .unchanged where old.progress.isTransitioning: row.progress.transition(from: old.progress); continue
            default: continue
            }
            if let label = descendants(row).first(where: { $0.identifier?.rawValue == "quotaRemaining-\(value.title)" }) {
                PanelMotion.enter(label)
                label.layer?.cornerRadius = 4
                PanelMotion.highlight(label, color: PanelAccent.codex.color.withAlphaComponent(0.22),
                                      key: "refresh", duration: 0.8 / PanelMotion.speed)
            }
        }
    }

    private func presentation(_ raw: UsagePanelModel) -> UsagePanelModel {
        let visible = masksIdentity ? raw.hidingAccountNames() : raw
        return visible.presentingFailures(quotaVisible: visibleCardIDs.contains(.quota))
    }

    func update(model: UsagePanelModel) {
        let previous = self.model
        self.model = model
        // 其他卡片也会触发重绘，不能等下一轮动态轮询才撤掉过期的预告详情。
        if let focus = focusedTibo, !focus.alert.confirmed {
            let key = focus.row?.eventKey ?? focus.alert.key
            if focus.alert.expires <= Date() || model.tibo?.rows.contains(where: {
                $0.kind == .pending && $0.eventKey == key
            }) == true { focusedTibo = nil }
        }
        let oldSource = previous?.quotaAccounts.first(where: \.isCurrent)?.source
        let newSource = model.quotaAccounts.first(where: \.isCurrent)?.source
        let switching = revealNextAccount || previous?.email != model.email ||
            (oldSource != nil && newSource != nil && oldSource != newSource)
        if switching {
            PanelDepth.Edge.clear(in: stack)
            quotaReset = nil
            invalidateRefreshFeedback()
            pinnedQuota = nil
            previousDetailPosition = nil
            quotaHistoryUI.clearComparison()
        }
        let boundaries = switching ? [:] : quotaBoundaries(from: previous, to: model)
        let finished = !switching && updateRefreshFeedback(previous: previous, next: model, crossedBoundary: !boundaries.isEmpty)
        quotaHistoryUI.browser.update(model.quotaHistory.state.closed + (model.quotaHistory.state.current.map { [$0] } ?? []))
        // 阅读版本说明期间保留滚动位置；数据更新仍写入模型，关闭说明后刷新显示。
        if isOpen && (showingCardSettings || updateConfirmation != nil) {
            if switching { revealNextAccount = false; returnPosition = nil }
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
            let oldQuota = renderedCards[.quota]
            // 单账号没有账号栏。身份切换由 switching 标记，账号栏来源出现或消失也不接续。
            let sameSource = !switching && oldSource == newSource && previous?.plan == model.plan
            let lightStart = sameSource ? (oldQuota as? EmberQuotaSection)?.light?.activeStart : nil
            let before = switching && usesEmber ? PanelPositions(renderedCards, in: scrollView.contentView) : nil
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
            if let oldHero = oldQuota as? EmberQuotaSection, let hero = renderedCards[.quota] as? EmberQuotaSection {
                hero.transition(from: oldHero, switching: switching, manual: model.refreshInFlight || finished,
                                boundaries: boundaries, lightStart: lightStart)
            } else if !usesEmber, !switching, let previous, let oldQuota,
                      finished || model.refreshInFlight || previous.quotas != model.quotas || !boundaries.isEmpty {
                transitionClassicQuota(from: oldQuota, previous: previous, next: model,
                                       manual: model.refreshInFlight || finished, boundaries: boundaries)
            }
            if switching {
                revealNextAccount = false
                if usesEmber {
                    scroll(to: 0)
                    before?.apply(renderedCards, in: scrollView.contentView)
                }
                var changedCards: [PanelCardID] = [.resetCards, .quotaHistory]
                if !usesEmber {
                    changedCards.append(.quota)
                    PanelMotion.reveal(headerContainer)
                    introduceQuota()
                }
                activeCycles?.introduce()
                if showingAccountTrend {
                    activeDailyChart?.introduce()
                    changedCards.append(.tokens)
                }
                for id in changedCards {
                    if let changed = renderedCards[id] { PanelMotion.reveal(changed) }
                }
            }
            if finished || (previous?.refreshInFlight == false && model.refreshInFlight),
               let button = descendants(footerContainer).first(where: { $0.identifier == PanelActionButton.refreshID }) {
                let tint = refreshReceipt?.failures.isEmpty == false ? EmberPalette.error :
                    (finished ? EmberPalette.success : PanelAccent.codex.color)
                PanelMotion.highlight(button, color: tint.withAlphaComponent(0.34), key: "feedback", duration: PanelMotion.glow)
                if finished { PanelMotion.press(button) }
            }
            if finished {
                if let status = descendants(footerContainer).first(where: { $0.identifier?.rawValue == "CodexRole.footer.updatedAt" }) {
                    PanelMotion.enter(status, down: 2)
                    NSAccessibility.post(element: status, notification: .valueChanged)
                }
            }
            if model.tiboBanner != previous?.tiboBanner, let alert = headerContainer.subviews.first(where: { $0 is TiboBanner }) {
                PanelMotion.enter(alert)
            }
            if previous?.updateItem == nil, model.updateItem != nil, let update = stack.arrangedSubviews.first {
                PanelMotion.enter(update)
            }
        }
    }

    /// 用户局部操作与增量刷新走同一替换路径，其他卡片的悬停、选中、焦点及在途动画不受影响。
    private func replaceSection(_ id: PanelCardID, model next: UsagePanelModel) -> Bool {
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
        if noteHostedInCard,
           let anchor = descendants(replacement).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == "口径说明" }) {
            showMetricNote(from: anchor)
        }
        if let focused { restoreFocus(focused, in: replacement) }
        return true
    }

    private func restoreFocus(_ focused: NSView, in card: NSView) {
        if let window = focused.window {
            window.makeFirstResponder(focused)
        } else if let standIn = descendants(card).first(where: {
            guard type(of: $0) === type(of: focused), !$0.isHiddenOrHasHiddenAncestor else { return false }
            if let id = focused.identifier { return $0.identifier == id }
            return $0.accessibilityLabel() == focused.accessibilityLabel() && $0.tag == focused.tag
        }) {
            standIn.window?.makeFirstResponder(standIn)
        }
    }

    // Preserve chart and control instances when the independent cards have not
    // changed. Structural changes continue through the full layout path.
    private func refreshStableCards(_ next: UsagePanelModel) -> Bool {
        let updateActive = UpdateProgressController.shared.isActive
        guard let old = renderedModel, !showingCardSettings, renderedFailureSummary == needsFailureSummary,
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
            guard replaceSection(id, model: next) else { return false }
            stableReplacedCard = true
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
        if usesEmber {
            let backdrop = EmberCrown(frame: .zero)
            backdrop.translatesAutoresizingMaskIntoConstraints = false
            headerContainer.addSubview(backdrop)
            PanelUI.pin(backdrop, to: headerContainer)
        }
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
        if let alert = model.tiboBanner, !showingCardSettings, updateConfirmation == nil {
            let banner = TiboBanner(alert: alert, center: tiboAlerts)
            if usesEmber { banner.appearance = NSAppearance(named: .darkAqua) }
            headerContainer.addSubview(banner)
            NSLayoutConstraint.activate([
                banner.topAnchor.constraint(equalTo: headerLine.bottomAnchor, constant: 8),
                banner.leadingAnchor.constraint(equalTo: headerLine.leadingAnchor),
                banner.trailingAnchor.constraint(equalTo: headerLine.trailingAnchor),
                banner.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: usesEmber ? -7 : 0)
            ])
        } else {
            headerLine.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor).isActive = true
        }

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

    /// 更新按钮和进度共用首行。暖光额度紧接页头时延续深色背景，避免露出白色间隙。
    private func addUpdateRow(_ row: NSView, aboveEmberQuota: Bool) {
        guard aboveEmberQuota else {
            addContentRow(row)
            if showingEmberContent { stack.setCustomSpacing(8, after: row) }
            return
        }
        let band = NSView()
        band.translatesAutoresizingMaskIntoConstraints = false
        band.wantsLayer = true
        band.layer?.backgroundColor = EmberPalette.top.cgColor
        band.appearance = NSAppearance(named: .darkAqua)
        band.addSubview(row)
        stack.addArrangedSubview(band)
        NSLayoutConstraint.activate([
            band.widthAnchor.constraint(equalToConstant: panelWidth),
            row.topAnchor.constraint(equalTo: band.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: band.bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: band.leadingAnchor, constant: EmberPalette.inset),
            row.trailingAnchor.constraint(equalTo: band.trailingAnchor, constant: -EmberPalette.inset)
        ])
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
        PanelDepth.Edge.clear(in: stack)
        buildWithStyle { buildContent() }
    }

    private func buildContent() {
        guard let raw = model else { return }
        let model = presentation(raw)
        let failures = raw.refreshFailures
        if displayedFailures.map(\.card) != failures.map(\.card) { showingFailures = false }
        displayedFailures = failures
        let focused = contentController.view.window?.firstResponder as? NSView
        let focusCard = focused.flatMap { owner in
            renderedCards.first { owner.isDescendant(of: $0.value) }?.key
        }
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
        emberPullBackground.isHidden = !quotaFirst
        let side: CGFloat = showsEmberQuota ? 0 : 16
        let top: CGFloat = quotaFirst ? 0 : 8
        stack.edgeInsets = NSEdgeInsets(top: top, left: side, bottom: continuous ? 0 : 8, right: side)
        stack.spacing = continuous ? 0 : 8
        buildChrome(model: model)
        renderedCards.removeAll()
        renderedFailureSummary = false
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
            addUpdateRow(progressRow, aboveEmberQuota: quotaFirst)
        } else if let confirmation = updateConfirmation {
            addContentRow(makeUpdateConfirmation(tag: confirmation.tag, notes: confirmation.notes))
            stack.needsLayout = true
            return
        } else if let update = model.updateItem {
            let button = makeActionButton(update, .prominent)
            button.setAccessibilityLabel("新版本可用，点击查看更新说明")
            button.heightAnchor.constraint(equalToConstant: 30).isActive = true
            addUpdateRow(button, aboveEmberQuota: quotaFirst)
        }
        // 暖光额度仍在软件错误摘要之前。没有更新时沿用原来的卡片布局。
        if quotaFirst {
            let quota = makeQuotaCard(model)
            addContentRow(quota)
            renderedCards[.quota] = quota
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
            if needsFailureSummary {
                addContentRow(makeFailureSummary())
                renderedFailureSummary = true
            }
            for id in visible where renderedCards[id] == nil {
                guard let section = makeSection(id, model: model, chart: existingChart) else { continue }
                addContentRow(section)
                renderedCards[id] = section
            }
            if renderedCards.isEmpty && focusedTibo == nil { addContentRow(makeEmptyCardsState()) }
            if let focused, let focusCard, !revealNextAccount, let card = renderedCards[focusCard] {
                restoreFocus(focused, in: card)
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
        let repository = NSMenuItem(title: "GitHub 仓库", action: #selector(openGitHubRepository), keyEquivalent: "")
        repository.target = self
        repository.toolTip = UpdateCheck.repositoryURL.absoluteString
        menu.addItem(repository)
        menu.addItem(.separator())
        let quitTitle = PanelPreview.emberApp ? "退出暖光预览" : (TiboPreview.demo ? "退出 Tibo 演示" : "退出 CodexUsage")
        let quit = NSMenuItem(title: quitTitle, action: #selector(AppDelegate.onQuit), keyEquivalent: "q")
        quit.keyEquivalentModifierMask = .command
        quit.target = NSApp.delegate
        menu.addItem(quit)
        return menu
    }

    @objc private func openGitHubRepository() {
        if !NSWorkspace.shared.open(UpdateCheck.repositoryURL) {
            setUpdateMessage("无法打开 GitHub 仓库", dismissAfter: 3)
        }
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
        animateDesignChange()
    }

    @objc func toggleEmberDetails() {
        guard canToggleEmberDetails else { return }
        pinPreview()
        func detailsButton() -> NSView? {
            descendants(footerContainer).first { $0.identifier?.rawValue == "CodexRole.footer.details" }
        }
        func icon(_ button: NSView?) -> NSImageView? {
            button?.subviews.compactMap { $0 as? PanelButtonLabel }.first?.icon
        }
        let oldButton = detailsButton()
        let offset = PanelMotion.disclosureOffset(icon(oldButton))
        let pressure = PanelDepth.pressState(oldButton)
        let edge = PanelDepth.Edge(renderedCards[.tokens], id: .tokens, in: stack)
        let before = PanelPositions(renderedCards, in: scrollView.contentView)
        let hadChart = activeDailyChart != nil
        if emberDetails { previousDetailPosition = readingPosition() }
        emberDetails.toggle()
        refreshPanelLayout()
        restore(emberDetails ? previousDetailPosition : nil)
        before.apply(renderedCards, in: scrollView.contentView)
        edge?.move(to: renderedCards[.tokens], in: stack, ember: true)
        if let card = renderedCards[.tokens] {
            if !hadChart { activeDailyChart?.introduce() }
            if let table = descendants(card).first(where: { $0 is TokenSectionView }) {
                PanelMotion.cascade((table.subviews.first as? NSStackView)?.arrangedSubviews ?? [table], ember: true)
            }
        }
        if let button = detailsButton() as? PanelActionButton {
            PanelDepth.press(button, from: pressure)
            PanelMotion.highlight(button, color: EmberPalette.ink.withAlphaComponent(0.24), key: "details")
            if let arrow = icon(button) {
                PanelMotion.rotate(arrow, expanding: emberDetails, reversing: offset, halfTurn: true)
            }
        }
        if !emberDetails, let hero = renderedCards[.quota] as? EmberQuotaSection {
            PanelMotion.reveal(hero.explanation)
            hero.light?.illuminate()
        }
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
        cancelPendingClose()
        sender.highlight(true)
        defer { sender.highlight(false) }
        if hadMonitors { removeMonitors() }
        menu.popUp(positioning: nil, at: point, in: sender)
        if hadMonitors && isOpen { installMonitors() }
    }

    /// 页头里的「切换账号」图标按钮（账号菜单回归与截图的入口）
    func accountMenuButton() -> NSButton? {
        descendants(contentController.view).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "切换账号" }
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

    @objc private func showCardSettings() {
        guard !showingCardSettings else { return }
        showingCardSettings = true
        refreshPanelLayout()
        guard let editor = cardSettingsEditor else { return }
        editor.introduce()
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
        PanelMotion.cascade(stack.arrangedSubviews, ember: usesEmber)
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
        quotaReset = nil
        previousDetailPosition = nil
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
        button.capturesContentClicks = true
        let symbol = usesEmber ? "chevron.up.chevron.down" : (showingAccountTrend ? "chevron.left" : "person.crop.circle")
        let accountTitle = panelWidth <= 320 ? "账号 · 近 30 天" : "当前账号 · 近 30 天"
        let text = usesEmber ? (showingAccountTrend ? accountTitle : "本机 · 近 30 天") :
            (showingAccountTrend ? "返回本机" : "账号趋势")
        let color = usesEmber ? PanelUI.foreground(.secondaryLabelColor) : NSColor.secondaryLabelColor
        let group = PanelButtonLabel(in: button, title: text, font: .systemFont(ofSize: 11, weight: .medium),
                                     color: color, symbol: symbol, size: 11, weight: .regular, leading: !usesEmber)
        button.setAccessibilityLabel(showingAccountTrend ? "返回本机用量" : "查看当前账号用量趋势")
        if !usesEmber {
            button.toolTip = showingAccountTrend ? "返回这台 Mac 上所有账号和工具的用量" : "单独查看当前账号的官方用量与今日估算"
        } else {
            button.setAccessibilityValue(text)
        }
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let width = usesEmber ? ceil(group.groupWidth) + 8 : 76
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
            if let readingValue, readingValue.stringValue != parts[0], !readingValue.stringValue.isEmpty {
                PanelMotion.reveal(readingValue, duration: PanelMotion.quick, from: 0.68)
            }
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
            if let first = positive.first, let fraction = first.fraction(of: total) {
                summary += " · \(first.name) \(Int((fraction * 100).rounded()))%"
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
            NSColor.systemPink,
        ]
        for (itemIndex, item) in items.enumerated() where (item.total ?? 0) > 0 || item.status == .failed || item.missingCalls > 0 {
            let barColor = toolColors[itemIndex % toolColors.count]
            let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
            let name = PanelUI.label(item.name, size: 11, wrapping: false)
            name.widthAnchor.constraint(equalToConstant: 86).isActive = true
            row.addArrangedSubview(name)
            let fraction = item.fraction(of: total)
            let bar = UsageShareBar(fraction: fraction ?? 0, color: barColor)
            row.addArrangedSubview(bar)
            let formatted = (item.total == 0 && (item.missingCalls > 0 || item.status == .failed)) ? "--" : Fmt.tokensAbbr(item.total)
            let value = PanelUI.label(formatted, size: 11, wrapping: false, monospacedDigits: true); value.alignment = .right; value.widthAnchor.constraint(equalToConstant: 52).isActive = true
            row.addArrangedSubview(value)
            let share = fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "--"
            row.toolTip = "占比 \(share) · 输入 \(Fmt.tokensAbbr(item.input)) · 输出 \(Fmt.tokensAbbr(item.output)) · \(item.status.text)"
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
        if let notes = stack.arrangedSubviews.first { PanelMotion.enter(notes) }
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

    private static var supportsLiquidGlass: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }
    private func applyBackgroundStyle(refreshAccessibility: Bool = false) {
        let effective = backgroundStyle.effective(liquidSupported: Self.supportsLiquidGlass,
            reduceTransparency: PanelMotion.opaque)
        solid.isHidden = effective != .solid
        effect.isHidden = effective != .classicMaterial
        let material = PanelMaterial(style: effective, increasedContrast: PanelMotion.contrast)
        guard materialVeil.apply(material) || refreshAccessibility, isOpen else { return }
        // 切换材质留在当前页，保留卡片设置和长更新说明各自的滚动位置。
        let pageY = showingCardSettings || updateConfirmation != nil ? scrollView.contentView.bounds.minY : nil
        let notesOrigin = updateNotesScroll?.contentView.bounds.origin
        refreshPanelLayout()
        if !refreshAccessibility && !PanelMotion.opaque {
            PanelMotion.reveal(effective == .solid ? solid : materialVeil)
        }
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
        hoverController?.cancelPending()
        cancelPendingClose()
        pinnedFromHover = true
        let bar = (renderedCards[.quota] as? EmberQuotaSection)?.accountBar
        PanelMotion.reveal(bar ?? headerContainer, duration: PanelMotion.quick, from: 0.62)
        if showingEmberSummary { emberDetails = false }
        presentedByHover = false
    }

    // 账号和本机共用一张卡。切换趋势只改卡内内容时，也要重算卡外的错误入口。
    private var needsFailureSummary: Bool {
        if showingFailures || UsagePanelModel.RefreshFailure.needsSummary(displayedFailures) { return true }
        guard showingEmberContent, let failure = displayedFailures.first else { return false }
        if showingEmberSummary && !visibleCardIDs.contains(failure.card) { return true }
        guard failure.card == .tokens else { return false }
        let accountVisible = visibleCardIDs.contains(.tokens) && codexExpanded && showingAccountTrend
        if model?.officialError != nil && !accountVisible { return true }
        return showingEmberSummary && accountVisible && !failure.accountOnly
    }

    private func makeFailureSummary() -> NSView {
        let root = PanelUI.stack(spacing: 4)
        let title = showingFailures ? "收起详情" : "查看详情"
        let subject = displayedFailures.count == 1 ? displayedFailures[0].title : "部分数据"
        let item = NSMenuItem(title: "\(subject)未更新  ·  \(title)", action: #selector(toggleFailureDetails), keyEquivalent: "")
        item.target = self
        let details = displayedFailures.flatMap(\.details)
        item.toolTip = details.joined(separator: "\n")
        let button = makeActionButton(item, .plain)
        button.attributedTitle = NSAttributedString(string: item.title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: PanelUI.foreground(.secondaryLabelColor)
        ])
        button.pointingHandCursor = true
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

    @objc func revealRefreshFailure() {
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
        if let group = control?.superview as? NSStackView { PanelMotion.cascade(group.arrangedSubviews, ember: usesEmber) }
        control?.window?.makeFirstResponder(control)
    }

    private func tokenRows() -> [String: NSView] {
        guard let card = renderedCards[.tokens] else { return [:] }
        var rows: [String: NSView] = [:]
        for view in descendants(card) {
            if let row = view as? TokenBucketRow { rows["bucket.\(row.tag)"] = row }
            if let id = view.identifier?.rawValue, id.hasPrefix("ember.detail.") { rows[id] = view }
        }
        return rows
    }

    /// 标题靠近页脚时只补滚新增内容的前几行，避免展开后内容仍在视口外。
    private func revealExpansion(in card: NSView, bucket: Int?) {
        let row = bucket.flatMap { tokenRows()["bucket.\($0)"] }
        let top = row.map { $0.convert($0.bounds, to: card) } ?? card.bounds
        var area = card.bounds
        if card.isFlipped { area.origin.y = top.minY }
        let available = card.isFlipped ? card.bounds.maxY - top.minY : top.maxY - card.bounds.minY
        area.size.height = min(190, max(0, scrollView.contentView.bounds.height - 12), available)
        if !card.isFlipped { area.origin.y = top.maxY - area.height }
        if !area.isEmpty { card.scrollToVisible(area) }
    }

    private func refreshPanelLayout(animating id: PanelCardID? = nil, sourceChanged: Bool = false, bucket: Int? = nil) {
        let visibleHeight = id.flatMap { renderedCards[$0] }.flatMap { $0.visibleRect.isEmpty ? nil : $0.bounds.height }
        let edge = sourceChanged ? nil : id.flatMap { PanelDepth.Edge(renderedCards[$0], id: $0, in: stack) }
        PanelDepth.Edge.clear(in: stack)
        let before = id != nil ? PanelPositions(renderedCards, in: scrollView.contentView) : nil
        let bucketPositions = bucket != nil ? renderedCards[.tokens].map {
            PanelPositions(tokenRows(), in: $0)
        } : nil
        let period = id.flatMap { renderedCards[$0] }.flatMap {
            descendants($0).compactMap { $0 as? PanelPeriodSelector }.first?.selectionFrame
        }
        let reading = readingPosition()
        let secondaryPage = showingCardSettings || updateConfirmation != nil
        if secondaryPage && returnPosition == nil { returnPosition = reading }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let id, !secondaryPage, let renderedModel, visibleCardIDs.contains(id),
           renderedFailureSummary == needsFailureSummary, replaceSection(id, model: renderedModel) {
            stack.needsLayout = true
        } else {
            rebuildContent()
        }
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
        guard let id, let card = renderedCards[id] as? PanelCardView, isOpen else { return }
        if let visibleHeight, !sourceChanged, card.bounds.height > visibleHeight + 1 {
            revealExpansion(in: card, bucket: bucket)
        }
        before?.apply(renderedCards, in: scrollView.contentView)
        edge?.move(to: card, in: stack, ember: usesEmber)
        let tint = usesEmber ? EmberPalette.ink : PanelAccent.codex.color
        if let bucket, let bucketPositions {
            let rows = tokenRows()
            bucketPositions.apply(rows, in: card)
            if let row = rows["bucket.\(bucket)"] {
                PanelMotion.highlight(row, color: tint.withAlphaComponent(0.24), key: "bucket")
            }
            return
        }
        let views = descendants(card)
        if let selector = views.compactMap({ $0 as? PanelPeriodSelector }).first, let period {
            selector.slide(from: period)
        }
        if id == .tokens {
            activeDailyChart?.introduce()
            if let scope = usageScopeButton, sourceChanged {
                PanelMotion.highlight(scope, color: tint.withAlphaComponent(0.23), key: "scope")
            }
            PanelMotion.cascade((card.contentStack.arrangedSubviews.first as? NSStackView)?.arrangedSubviews ??
                                card.contentStack.arrangedSubviews, ember: usesEmber)
        } else if let heading = views.first(where: { $0 is PanelHeadingRow }),
                  let group = heading.superview as? NSStackView {
            if period == nil {
                heading.wantsLayer = true
                heading.layer?.cornerRadius = 6
                PanelMotion.highlight(heading, color: tint.withAlphaComponent(0.19), key: "toggle")
            }
            PanelMotion.cascade(group.arrangedSubviews.filter { $0 !== heading }, ember: usesEmber)
        } else {
            PanelMotion.cascade(card.contentStack.arrangedSubviews, ember: usesEmber)
        }
        if id == .quotaHistory { activeCycles?.introduce() }
        if id == .tools { introduceShares(in: views) }
    }

    private func toggleCard(_ id: PanelCardID) {
        // 折叠会重建整张卡片。让键盘仍停在刚操作的标题上，方便再次开合。
        let focused = contentController.view.window?.firstResponder as? PanelDisclosureButton
        let restoreFocus = renderedCards[id].map { focused?.isDescendant(of: $0) == true } ?? false
        let expanded = id == .quotaHistory ? quotaHistoryExpanded : panelLayout.isExpanded(id)
        panelLayout.setExpanded(!expanded, for: id)
        persistPanelLayout()
        refreshDisclosure(id, expanding: !expanded, restoreFocus: restoreFocus)
    }

    private func refreshDisclosure(_ id: PanelCardID, expanding: Bool, restoreFocus: Bool) {
        func controls() -> (title: PanelDisclosureButton?, arrow: NSView?) {
            guard let card = renderedCards[id] else { return (nil, nil) }
            let buttons = descendants(card).compactMap { $0 as? PanelDisclosureButton }
            let title = buttons.first(where: \.participatesInKeyViewLoop)
            // 重置卡的箭头可能嵌在标题中，展开和收起时要分别定位。
            let arrow: NSView? = buttons.first { !$0.participatesInKeyViewLoop }
            return (title, arrow ?? title?.subviews.compactMap { $0 as? PanelButtonLabel }.first?.icon)
        }
        let offset = PanelMotion.disclosureOffset(controls().arrow)
        refreshPanelLayout(animating: id)
        let (title, arrow) = controls()
        if let arrow { PanelMotion.rotate(arrow, expanding: expanding, reversing: offset) }
        if restoreFocus, let title { title.window?.makeFirstResponder(title) }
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
        if displayedFailures.count == 1, displayedFailures.first?.card == .tokens { showingFailures = false }
        refreshPanelLayout(animating: .tokens, sourceChanged: true)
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
        refreshPanelLayout(animating: .tokens, bucket: sender.tag)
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
    @objc func requestUpdateCheck() { onCheckUpdate?() }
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
            PanelMotion.enter(card)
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
            PanelMotion.enter(target ?? card)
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
        refreshDisclosure(id, expanding: id == .tibo ? tiboSummaryExpanded : resetSummaryExpanded == true,
                          restoreFocus: sender.window?.firstResponder === sender)
    }

    private func makeTiboSection(_ model: UsagePanelModel.TiboSection) -> NSView {
        let card = PanelCardView(padding: 8, continuous: usesEmber)
        let history = model.rows.filter { $0.kind.isHistory }
        let preview = model.rows.first { !$0.kind.isHistory }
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
                row.addArrangedSubview(PanelUI.symbol(event.confirmed ? "checkmark.circle.fill" : "clock",
                                                     size: 12, color: event.confirmed ? .systemGreen : .secondaryLabelColor))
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
            button.toolTip = event.toolTip
            button.identifier = event.viewID
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            button.setAccessibilityLabel(event.confirmed ? "已确认，\(event.text)" : event.text)
            return button
        }
        let label = PanelUI.label(title, size: 12)
        label.identifier = event.viewID
        label.toolTip = event.toolTip
        if event.confirmed { label.setAccessibilityLabel("已确认，\(event.text)") }
        return label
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
        cancelPendingClose()
        panelGeneration &+= 1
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
            // 有升级入口或安装进度时从首行展示，避免短屏悬停直接滚过它。
            // 平时仍定位额度卡，不覆盖上次主动浏览的位置。
            let showTop = model?.updateItem != nil || renderedUpdateProgressActive || displayedFailures.count > 1
            let offset = renderedCards[.quota].map { PanelReadingPosition.top(of: $0, in: stack) - 8 } ?? 0
            scroll(to: showTop ? 0 : -max(0, offset))
        } else {
            restore(savedPosition)
        }
    }

    /// 仅在面板内主动切换风格时过渡。点击、悬停和重开都直接显示终态。
    private func animateDesignChange() {
        guard isOpen, PanelMotion.enabled else { return }
        PanelMotion.reveal(headerContainer.subviews.first { $0 is PanelHeaderView || $0 is EmberHeader } ?? headerContainer)
        PanelDepth.open(stack.arrangedSubviews, ember: usesEmber)
        PanelMotion.reveal(footerContainer, duration: PanelMotion.travel, from: 0.48, delay: PanelMotion.step * 2)
        introduceQuota()
        activeDailyChart?.introduce()
        activeCycles?.introduce()
        if let tools = renderedCards[.tools] { introduceShares(in: descendants(tools)) }
    }

    private func introduceQuota() {
        guard let quota = renderedCards[.quota], !quota.visibleRect.isEmpty else { return }
        let hero = quota as? EmberQuotaSection
        if let hero {
            hero.light?.illuminate()
            if let bar = hero.accountBar { PanelMotion.reveal(bar) }
            PanelMotion.reveal(hero.explanation, delay: PanelMotion.step * 2)
        }
        var index = 0
        for item in descendants(quota) where !item.visibleRect.isEmpty {
            if let meter = item as? QuotaProgressView {
                meter.introduce(delay: PanelMotion.step * Double(min(index, 4)))
                index += 1
            } else if item.identifier?.rawValue.hasPrefix("quotaRemaining-") == true {
                PanelMotion.enter(item, down: usesEmber ? 9 : 5, delay: PanelMotion.step * Double(min(index, 4)))
            } else if let button = item as? QuotaAccountButton, button.isCurrentAccount {
                PanelMotion.highlight(button, color: PanelAccent.codex.color.withAlphaComponent(0.26), key: "account")
            }
        }
    }

    private func introduceShares(in views: [NSView]) {
        for (index, bar) in views.compactMap({ $0 as? UsageShareBar }).enumerated() {
            bar.introduce(delay: Double(min(index, 4)) * PanelMotion.step)
        }
    }

    func stopMotion() {
        activeDailyChart?.plot.finish()
        activeCycles?.plot.finish()
        PanelMotion.stop(in: contentController.view.layer)
        for indicator in descendants(contentController.view).compactMap({ $0 as? NSProgressIndicator }) {
            indicator.stopAnimation(nil)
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
        let generation = panelGeneration
        if !PanelPreview.simulatesPanelEvents {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                let location = NSEvent.mouseLocation
                DispatchQueue.main.async {
                    guard let self, self.isOpen, self.panelGeneration == generation else { return }
                    if let button = self.anchorButton, let window = button.window,
                       PanelHoverGeometry.containsInclusive(window.convertToScreen(button.convert(button.bounds, to: nil)), location) { return }
                    self.close()
                }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self = self else { return event }
            if event.window === self.contentController.view.window { self.cancelPendingClose() }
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
                    if let focused = self.contentController.view.window?.firstResponder as? QuotaCycleChart,
                       focused.cancelComparison() { return nil }
                    if self.activeDailyChart?.cancelComparison() == true { return nil }
                    if self.activeCycles?.cancelComparison() == true { return nil }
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

    /// 仅菜单栏主动收起使用短退场。Esc、失焦、系统关闭仍立即交给 AppKit。
    func closeFromStatusItem() {
        guard usesEmber, PanelMotion.enabled, isOpen, let layer = contentController.view.layer else {
            close()
            return
        }
        if pendingClose != nil { cancelPendingClose(); return }
        hoverController?.cancelPending()
        let generation = panelGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isOpen, self.panelGeneration == generation else { return }
            self.finishPendingClose()
        }
        pendingClose = work
        layer.removeAnimation(forKey: "panel.reveal")
        PanelMotion.animate(layer, "opacity", from: layer.presentation()?.opacity ?? 1, to: 0.01,
                            duration: PanelMotion.quick, key: "close")
        DispatchQueue.main.asyncAfter(deadline: .now() + PanelMotion.quick, execute: work)
    }

    private func finishPendingClose() {
        guard pendingClose != nil else { return }
        close()
    }

    private func cancelPendingClose() {
        guard let pendingClose else { return }
        pendingClose.cancel()
        self.pendingClose = nil
        contentController.view.layer?.removeAnimation(forKey: "panel.close")
    }

    func close() {
        cancelPendingClose()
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
        PanelMotion.reveal(text)
    }

    func popoverDidClose(_ notification: Notification) {
        panelGeneration &+= 1
        cancelPendingClose()
        stopMotion()
        quotaHistoryUI.clearComparison()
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

// MARK: - 账号菜单预览与回归

extension UsagePanelController {
    /// 可选的原生验收图。只在显式请求的假数据测试内保存内容视图，不捕获桌面。
    func captureEmberScene(_ name: String) -> Bool {
        let prefix = "--visual-preview-scenes="
        let arguments = CommandLine.arguments
        guard isPreviewMode, arguments.contains("--visual-preview-ember-test"),
              let option = arguments.first(where: { $0.hasPrefix(prefix) }) else { return true }
        guard arguments.contains("--visual-preview-content") else { return false }
        let directory = URL(fileURLWithPath: String(option.dropFirst(prefix.count)), isDirectory: true)
        return savePreviewImage(to: directory.appendingPathComponent(name + ".png").path)
    }

    func verifyPartialReadingForPreview(missing: Bool) -> Bool {
        guard isPreviewMode, let hero = renderedCards[.quota] as? EmberQuotaSection,
              let row = hero.readings.first, let tab = hero.accountBar?.tabs.first,
              row.quota.unavailable == missing, !row.meter.isTransitioning,
              refreshReceipt?.changedWindow == nil else { return false }
        if missing {
            return row.value.stringValue == "—" && row.quota.liveRemaining == nil && row.comparison == nil &&
                hero.light == nil && tab.subtitle == "5H — · 7D 64%"
        }
        return row.value.stringValue == "68%" && row.comparison != nil && tab.subtitle == "5H 68% · 7D 64%" &&
            (model?.refreshFailures.isEmpty != true || refreshReceipt == nil)
    }

    private func verifyCycleRefreshForPreview(_ original: UsagePanelModel) -> Bool {
        guard let cycle = original.quotaHistory.state.current, let sample = cycle.evidence.last,
              let deadline = original.quotas.last?.resetPresentation?.resetAt else { return false }
        var next = original
        func week() -> QuotaProgressView? { (renderedCards[.quota] as? EmberQuotaSection)?.readings.last?.meter }
        func show(_ busy: Bool) {
            next.refreshInFlight = busy
            next.quotaAccounts[0].quotas = next.quotas
            update(model: next)
        }
        defer {
            quotaReset = nil
            invalidateRefreshFeedback()
            update(model: original)
        }
        show(true)
        next.quotas[1].resetPresentation = QuotaOverview.resetPresentation(deadline + 10, now: Date())
        show(false)
        guard refreshReceipt?.text == "额度无变化", week()?.isTransitioning == false else { return false }

        // 同时让两个窗口跨过到期点，余额分别保持和下降，只有截止真正推进才闪一次。
        let now = Date()
        func setDeadlines(_ offset: TimeInterval) {
            for index in next.quotas.indices {
                next.quotas[index].resetPresentation = QuotaOverview.resetPresentation(now + offset, now: now)
            }
            show(false)
        }
        setDeadlines(-2)
        next.quotas[1].remaining = 62
        setDeadlines(8)
        guard let restored = renderedCards[.quota] as? EmberQuotaSection,
              restored.readings.allSatisfy({ !$0.meter.isFlashing && !$0.meter.isTransitioning }) else { return false }
        setDeadlines(-2)
        setDeadlines(18_000)
        guard let renewed = renderedCards[.quota] as? EmberQuotaSection,
              renewed.readings.allSatisfy({ $0.meter.isFlashing == PanelMotion.enabled && !$0.meter.isTransitioning })
        else { return false }
        for row in renewed.readings { PanelMotion.stop(in: row.meter.layer) }
        show(false)
        guard renderedCards[.quota] === renewed, renewed.readings.allSatisfy({ !$0.meter.isFlashing }) else { return false }

        // 复用正式 reducer 构造“同截止时间、已用 36% → 0%”的真实换轮。
        var history = original.quotaHistory.state
        let reducer = QuotaCycleReducer(policy: QuotaCyclePolicy())
        let at = sample.observedAt
        let event = QuotaRedemptionEvidence(operationHash: "preview-confirmed", originalRequestedAt: at,
                                            responseAt: at + 1, status: .reset, baselineCycleID: cycle.id)
        reducer.record(event, into: &history)
        let confirmed = QuotaCycleSnapshot(state: history, isLoading: false, isSaved: true)
        reducer.ingest(.init(requestStartedAt: at + 2, observedAt: at + 3, usedPercent: 0,
                             resetAt: sample.resetAt, planType: sample.planType), into: &history)
        guard history.current?.id != cycle.id, history.closed.last?.end == .redeemed,
              history.current?.expectedResetAt == sample.resetAt else { return false }
        let redeemed = QuotaCycleSnapshot(state: history, isLoading: false, isSaved: true)

        func five() -> QuotaProgressView? { (renderedCards[.quota] as? EmberQuotaSection)?.readings.first?.meter }
        // 5H 同截止延迟回补，穿插缺窗、消耗、回到旧值，以及在用卡响应前后发布的历史。
        let cases: [(historyFirst: Bool, readings: [Int?])] = [
            (true, [nil, 86]), (false, [84]), (false, [84, 86]), (false, [])
        ]
        for (historyFirst, readings) in cases {
            quotaReset = nil
            next = original
            show(false)
            if historyFirst {
                next.quotaHistory = confirmed
                show(false)
            } else if !readings.isEmpty {
                confirmQuotaReset(operation: event.operationHash, at: event.responseAt)
            }
            for reading in readings {
                next.quotas[0].unavailable = reading == nil
                if let reading { next.quotas[0].remaining = reading }
                show(false)
                guard five()?.isFlashing == false else { return false }
            }
            show(true)
            if readings.isEmpty { next.quotaHistory = confirmed } // 确认与回补同批到达
            next.quotas[0].remaining = 100
            show(false)
            guard let meter = five(), !meter.isTransitioning, meter.isFlashing == PanelMotion.enabled,
                  refreshReceipt == nil else { return false }
            next.quotaHistory = confirmed
            show(false)
            confirmQuotaReset(operation: event.operationHash, at: event.responseAt)
            guard five() === meter else { return false }
            show(true)
            next.quotas[0].remaining = 97
            show(false)
            guard five()?.isTransitioning == PanelMotion.enabled,
                  refreshReceipt?.text.contains("100% → 97%") == true else { return false }
        }

        // 迟到的旧操作不得覆盖较新的确认，换账号或过期后不能继续拦住正常比较。
        confirmQuotaReset(operation: "older", at: event.responseAt - 1)
        guard quotaReset?.operation == event.operationHash else { return false }
        next.email = "another@example.invalid"
        show(false)
        guard quotaReset == nil else { return false }
        next = original
        show(false)
        quotaReset = PanelQuotaReset(operation: "expired", until: .distantPast, before: next.quotas)
        show(true)
        confirmQuotaReset(operation: "expired", at: now - QuotaCyclePolicy().confirmationMaxDelay - 1)
        next.quotas[0].remaining = 84
        show(false)
        guard quotaReset == nil, refreshReceipt?.text.contains("86% → 84%") == true else { return false }

        history.redemptions = []
        let cycleOnly = QuotaCycleSnapshot(state: history, isLoading: false, isSaved: true)
        enum Arrival { case evidenceFirst, responseFirst, cycleIDOnly }
        for order in [Arrival.evidenceFirst, .responseFirst, .cycleIDOnly] {
            quotaReset = nil
            next = original
            show(false)
            show(true)
            switch order {
            case .evidenceFirst:
                next.quotaHistory = confirmed
                show(true)
            case .responseFirst:
                confirmQuotaReset(operation: event.operationHash, at: event.responseAt)
                show(true)
            case .cycleIDOnly:
                next.quotaHistory = cycleOnly
            }
            next.quotas[1].remaining = 100
            show(true)
            guard let meter = week(), !meter.isTransitioning, meter.isFlashing == PanelMotion.enabled else { return false }
            next.quotaHistory = redeemed
            show(false)
            show(false)
            guard week() === meter, !meter.isTransitioning, refreshReceipt == nil else { return false }
            // 同一新周期内仍可正常比较。只变周期 ID 时也要撤掉上一轮回执。
            show(true)
            next.quotas[1].remaining = 97
            show(false)
            guard refreshReceipt?.text.contains("100% → 97%") == true else { return false }
            next.quotaHistory = original.quotaHistory
            show(false)
            guard refreshReceipt == nil, week()?.isTransitioning == false else { return false }
        }
        // 新周期读数即使下降，也不能当成上一轮的正常消耗。
        next = original
        show(false)
        show(true)
        next.quotaHistory = cycleOnly
        next.quotas[1].remaining = 60
        show(false)
        return refreshReceipt == nil && week()?.isTransitioning == false
    }

    private func verifyBucketClicksForPreview() -> Bool {
        guard let card = renderedCards[.tokens], expandedCodexBuckets.isEmpty else { return false }
        scroll(to: -PanelReadingPosition.top(of: card, in: stack))
        func click(_ index: Int, after delay: TimeInterval) -> Bool {
            let row = tokenRows()["bucket.\(index)"] as? TokenBucketRow
            return EmberRegression.clickVisibleCenter(row, after: delay)
        }
        return click(0, after: PanelMotion.travel) && expandedCodexBuckets == [0] &&
            click(2, after: 0.045) && expandedCodexBuckets == [0, 2] &&
            click(0, after: 0.050) && expandedCodexBuckets == [2] &&
            click(2, after: 0.045) && expandedCodexBuckets.isEmpty
    }

    private func verifyTrendFailuresForPreview(_ original: UsagePanelModel) -> Bool {
        guard let chart = activeDailyChart, let window = chart.window,
              let hero = renderedCards[.quota], selectUsageScopeForPreview(account: true),
              renderedCards[.quota] === hero else { return false }
        let savedHeight = previewMaxHeight
        defer {
            previewMaxHeight = savedHeight
            update(model: original)
            selectUsageScopeForPreview(account: false)
            refreshPanelLayout()
            scroll(to: 0)
        }
        var failed = original
        let reason = "测试账号趋势读取失败"
        failed.officialError = reason
        func check(account: Bool, recovered: Bool = false) -> Bool {
            let items = descendants(stack)
            let entries = items.filter { $0.identifier?.rawValue == "failureDetails" }
            let labels = items.filter { ($0 as? NSTextField)?.stringValue == reason }
            return activeDailyChart === chart && showingAccountTrend == account &&
                entries.count == (account || recovered ? 0 : 1) && labels.count == (account && !recovered ? 1 : 0) &&
                (entries.first?.toolTip?.contains(reason) ?? true)
        }
        update(model: failed)
        scroll(to: 0)
        for account in [false, true, false, true] {
            guard EmberRegression.clickVisibleCenter(usageScopeButton, after: 0.038),
                  check(account: account) else { return false }
        }
        previewMaxHeight = 240
        refreshPanelLayout()
        guard let tokens = renderedCards[.tokens] else { return false }
        scroll(to: -PanelReadingPosition.top(of: tokens, in: stack))
        let position = readingPosition()
        guard position.card == .tokens, check(account: true), let button = usageScopeButton, window.makeFirstResponder(button),
              selectUsageScopeForPreview(account: false), check(account: false),
              window.firstResponder === usageScopeButton, readingPosition().card == position.card,
              abs(readingPosition().distance - position.distance) < 1 else { return false }
        failed.refreshInFlight = true
        update(model: failed)
        failed.refreshInFlight = false
        update(model: failed)
        guard check(account: false), refreshReceipt?.failures.first?.title == "账号用量",
              selectUsageScopeForPreview(account: true), check(account: true) else { return false }
        update(model: original)
        guard check(account: true, recovered: true), refreshReceipt == nil,
              selectUsageScopeForPreview(account: false) else { return false }
        update(model: failed)
        guard check(account: false), selectUsageScopeForPreview(account: true), check(account: true),
              selectUsageScopeForPreview(account: false), check(account: false) else { return false }
        update(model: original)
        return check(account: false, recovered: true)
    }

    /// 点击和悬停走同一个展示入口。再送入一次相同数据，覆盖开窗后的异步刷新。
    func verifyOpeningForPreview(anchoredTo button: NSStatusBarButton, byHover: Bool, check: () -> Bool) -> Bool {
        guard isPreviewMode, let model, !popover.animates else { return false }
        close()
        presentedByHover = byHover
        show(anchoredTo: button)
        guard isOpen, check() else { return false }
        update(model: model)
        return isOpen && check()
    }

    func selectDesignForPreview(_ style: PanelDesign) -> Bool {
        guard isPreviewMode, let item = makePanelSettingsMenu().items.compactMap(\.submenu).flatMap(\.items)
            .first(where: { $0.title == style.title }), item.isEnabled, item.state == .off,
              let action = item.action else { return false }
        return NSApp.sendAction(action, to: item.target, from: item)
    }

    /// 在交互触发的扫光途中连续重建额度卡。只读呈现层，避免把重新添加同名动画误判成接续。
    func verifyLightRebuildForPreview(wait: (TimeInterval) -> Void) -> Bool {
        guard isPreviewMode, isOpen, usesEmber, let original = model,
              let account = original.quotaAccounts.firstIndex(where: \.isCurrent),
              let remaining = original.quotas.first?.liveRemaining,
              let deadline = original.quotas.first?.resetPresentation?.resetAt else { return false }
        var next = original
        func hero() -> EmberQuotaSection? { renderedCards[.quota] as? EmberQuotaSection }
        func show() {
            next.quotaAccounts[account].quotas = next.quotas
            update(model: next)
            wait(0.025)
        }
        func radius(_ light: EmberLight) -> Double? {
            let trace = light.layer?.sublayers?.first { $0.name == "ember.contour" } as? CAGradientLayer
            guard let shown = trace?.presentation(), shown.opacity > 0.3 else { return nil }
            return shown.locations?[2].doubleValue
        }
        defer { invalidateRefreshFeedback(); update(model: original) }
        wait(0.14)
        guard let first = hero()?.light, let start = first.activeStart, let before = radius(first) else { return false }
        next.refreshInFlight = true
        next.quotas[0].remaining = remaining - 4
        show()
        guard let changed = hero()?.light, changed !== first, changed.activeStart == start,
              hero()?.readings.first?.value.stringValue == "\(remaining - 4)%",
              let after = radius(changed), after > before else { return false }
        next.quotas[0].pace = (next.quotas[0].pace ?? 0) + 0.001
        show()
        guard let equal = hero()?.light, equal !== changed, equal.activeStart == start,
              let continued = radius(equal), continued > after else { return false }
        print("Ember rebuild radius", before, "→", after, "→", continued)
        // 同一邮箱、同一读数，但来源已变。新账号与新周期分别从内圈开始。
        next.quotaAccounts[account].source = .managed("preview-light-another")
        show()
        guard let switched = hero()?.light?.activeStart, switched > start else { return false }
        next.quotas[0].resetPresentation = QuotaOverview.resetPresentation(deadline + 18000, now: deadline)
        next.quotas[0].remaining = 100
        show()
        guard let renewed = hero()?.light?.activeStart, renewed > switched else { return false }
        next.quotas[0].notices = [.refreshFailure("离线", last: nil)]
        show()
        guard let expired = hero()?.light, expired.activeStart == nil else { return false }
        return expired.layer?.sublayers?.allSatisfy {
            $0.contents == nil && $0.presentation()?.contents == nil
        } == true
    }

    private func verifyEmberTransitionsForPreview(_ original: UsagePanelModel) -> Bool {
        guard isPreviewMode, usesEmber else { return false }
        func fail(_ message: String) -> Bool { print("Ember transitions failed at " + message); return false }
        func primary() -> EmberReading? { (renderedCards[.quota] as? EmberQuotaSection)?.readings.first }
        var next = original
        func display(_ value: Int, busy: Bool, error: Bool = false) {
            next.refreshInFlight = busy
            next.quotas[0].remaining = value
            next.quotas[0].notices = error ? [.refreshFailure("离线", last: nil)] : []
            next.quotaErrorLine = error ? "离线" : nil
            next.quotaAccounts[0].quotas = next.quotas
            update(model: next)
            contentController.view.layoutSubtreeIfNeeded()
        }
        guard let hero = renderedCards[.quota], let chart = activeDailyChart else { return fail("missing overview") }
        toggleEmberDetails()
        guard verifyBucketClicksForPreview() else { return fail("bucket click during expansion") }
        guard let detailHero = renderedCards[.quota], let reset = renderedCards[.resetCards],
              let title = descendants(reset).compactMap({ $0 as? PanelDisclosureButton }).first else {
            return fail("missing reset disclosure")
        }
        reset.scrollToVisible(reset.bounds)
        title.performClick(nil)
        guard let openedReset = renderedCards[.resetCards], openedReset.visibleRect.height >= min(100, openedReset.bounds.height) - 1,
              renderedCards[.quota] === detailHero, activeDailyChart === chart, hero !== detailHero,
              resetSummaryExpanded == true, captureEmberScene("04-reset") else { return fail("local reset expansion") }
        let savedLayout = panelLayout
        if let tools = renderedCards[.tools] { tools.scrollToVisible(tools.bounds) }
        toggleExternal()
        guard let tools = renderedCards[.tools], let button = descendants(tools).compactMap({ $0 as? ToolPeriodButton })
            .first(where: { $0.tag == 1 }) else { return fail("tool period") }
        button.performClick(nil)
        guard toolPeriod == 1, renderedCards[.quota] === detailHero, activeDailyChart === chart,
              let selector = renderedCards[.tools].flatMap({ descendants($0).compactMap { $0 as? PanelPeriodSelector }.first }),
              selector.isSliding == PanelMotion.enabled else { return fail("period slide") }
        guard let openedTools = renderedCards[.tools], openedTools.visibleRect.height >= min(130, openedTools.bounds.height) - 1,
              captureEmberScene("05-tools") else { return fail("tools capture") }
        let toolsY = scrollView.contentView.bounds.minY
        toggleEmberDetails()
        guard abs(scrollView.contentView.bounds.minY) < 1 else { return fail("summary position") }
        toggleEmberDetails()
        guard abs(scrollView.contentView.bounds.minY - toolsY) < 1 else { return fail("detail position") }
        toolPeriod = 0
        panelLayout = savedLayout
        resetSummaryExpanded = nil
        scroll(to: 0)
        toggleEmberDetails()
        display(82, busy: false)
        guard primary()?.meter.isTransitioning == false, refreshReceipt == nil else { return fail("quiet automatic refresh") }
        display(82, busy: true)
        guard footerRefreshButtonForPreview?.isEnabled == false else { return fail("busy") }
        display(80, busy: true)
        guard primary()?.meter.isTransitioning == PanelMotion.enabled else { return fail("same period") }
        display(77, busy: false)
        guard primary()?.value.stringValue == "77%", primary()?.meter.isTransitioning == PanelMotion.enabled,
              footerRefreshButtonForPreview?.isEnabled == true else { return fail("interrupted transition") }
        if original.refreshFailures.isEmpty {
            guard refreshReceipt?.text.contains("82% → 77%") == true, captureEmberScene("06-updated") else { return fail("manual receipt") }
            display(77, busy: true)
            display(77, busy: false)
            guard refreshReceipt?.text == "额度无变化" else { return fail("unchanged") }
        }
        display(77, busy: true)
        display(77, busy: false, error: true)
        guard primary()?.comparison == nil, primary()?.value.stringValue == "77%",
              primary()?.meter.isTransitioning == false, refreshReceipt?.failures.first?.card == .quota
        else { return fail("stale") }
        guard captureEmberScene("07-stale") else { return fail("stale capture") }
        display(75, busy: false)
        guard primary()?.comparison != nil, refreshReceipt == nil else { return fail("recovery") }
        guard let end = next.quotas[0].resetPresentation?.resetAt else { return fail("reset time") }
        next.quotas[0].resetPresentation = QuotaOverview.resetPresentation(end + 18000, now: end)
        display(100, busy: false)
        guard primary()?.meter.isFlashing == PanelMotion.enabled,
              primary()?.meter.isTransitioning == false else { return fail("new period") }
        let reduced = PanelMotion.$simplified.withValue(true) {
            applyBackgroundStyle(refreshAccessibility: true)
            display(100, busy: true)
            display(95, busy: false)
            return materialVeil.material.increasedContrast && !materialVeil.material.usesGlass &&
                primary()?.meter.isTransitioning == false && primary()?.value.stringValue == "95%"
        }
        guard reduced else { return fail("accessibility") }
        invalidateRefreshFeedback()
        applyBackgroundStyle(refreshAccessibility: true)
        update(model: original)
        if original.refreshFailures.isEmpty {
            guard verifyCycleRefreshForPreview(original) else { return fail("cycle or receipt boundary") }
            guard verifyTrendFailuresForPreview(original) else { return fail("trend failure visibility") }
        }
        let priorLayout = panelLayout
        toggleEmberDetails()
        toggleQuotaHistory()
        guard let cycles = activeCycles, let window = cycles.window,
              let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                isARepeat: false, keyCode: 49),
              let left = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}",
                isARepeat: false, keyCode: 123) else { return fail("history") }
        cycles.keyDown(with: space)
        let visible = quotaHistoryUI.browser.visible
        let point = cycles.convert(NSPoint(x: 22 + (cycles.bounds.width - 22) * 4.5 / 6, y: 20), to: nil)
        guard visible.count == 6, window.makeFirstResponder(cycles),
              let hover = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                  windowNumber: window.windowNumber, context: nil, eventNumber: 76, clickCount: 0, pressure: 0)
        else { return fail("cycle focus") }
        cycles.mouseMoved(with: hover)
        guard quotaHistoryUI.current == visible[4].id else { return fail("hover cycle") }
        cycles.keyDown(with: left)
        guard quotaHistoryUI.current == visible[3].id else { return fail("key from hover") }
        refreshPanelLayout()
        guard let rebuilt = activeCycles, rebuilt !== cycles, window.firstResponder === rebuilt,
              quotaHistoryUI.current == visible[3].id else { return fail("cycle focus after rebuild") }
        if let card = renderedCards[.quotaHistory] { card.scrollToVisible(card.bounds) }
        guard captureEmberScene("08-cycles"), rebuilt.accessibilityValue() as? String != nil, quotaHistoryUI.baseline != nil,
              descendants(stack).contains(where: {
                  $0.identifier?.rawValue == "ember.cycleComparison" && ($0 as? NSTextField)?.stringValue.contains("个百分点") == true
              }), rebuilt.cancelComparison(), !rebuilt.cancelComparison() else { return fail("history comparison") }
        panelLayout = priorLayout
        toggleEmberDetails()
        return true
    }

    func verifyEmberForPreview() -> Bool {
        guard isPreviewMode, EmberRegression.verifyPanel(self),
              var latest = model, latest.quotas.count == 2 else { return false }
        guard verifyEmberTransitionsForPreview(latest) else { return false }
        let chart = activeDailyChart
        if CommandLine.arguments.contains("--visual-preview-scan-error") {
            let notices = latest.codexTokens.scanNotices
            let views = descendants(stack)
            let icons = views.filter { $0.identifier?.rawValue == "usage.scanIndicator" }
            let external = CommandLine.arguments.contains("--visual-preview-empty-failure")
            let levels: [UsagePanelModel.NoticeLevel] = external ? [.warning, .error, .error] : [.warning, .error]
            guard notices.map(\.level) == levels,
                  !external || notices.last?.text.contains("Proma") == true,
                  icons.count == 1, let icon = icons.first, !icon.visibleRect.isEmpty,
                  icon.toolTip == notices.map(\.text).joined(separator: "\n"),
                  icon.accessibilityHelp() == icon.toolTip,
                  !views.compactMap({ $0 as? NSTextField }).contains(where: { label in
                      notices.contains { label.stringValue.contains($0.text) }
                  }),
                  latest.refreshFailures.first?.reasons == notices.filter({ $0.level == .error }).map(\.text) else {
                print("Ember scan indicator or failure details missing")
                return false
            }
            let height = renderedCards[.tokens]?.frame.height
            var recovered = latest
            recovered.codexTokens.scanNotices = []
            update(model: recovered)
            guard !descendants(stack).contains(where: { $0.identifier?.rawValue == "usage.scanIndicator" }),
                  renderedCards[.tokens]?.frame.height == height, activeDailyChart === chart else { return false }
            update(model: latest)
        }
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
        guard let editor = cardSettingsEditor, editor.layout == panelLayout, captureEmberScene("09-settings") else { return false }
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
        if usesEmber {
            // 暖光只保留三个标签。通过账号菜单切到第四、第五行，核对失效保护及第三个标签的替换。
            func readings() -> [String] {
                contentController.view.layoutSubtreeIfNeeded()
                return (renderedCards[.quota] as? EmberQuotaSection)?.readings.map { $0.value.stringValue } ?? []
            }
            let dev = "quota-account-managed:preview-dev"
            guard readings() == ["86%", "54%"], button(dev) != nil, click("quota-account-cli"),
                  readings() == ["77%"], model?.resetCards?.emptyText == "暂无可用",
                  activateAccountRowForPreview(index: 3), model?.email == "preview@example.com",
                  activateAccountRowForPreview(index: 4), readings() == ["100%", "100%"],
                  model?.resetCards?.count == 12, button(extra) != nil, button(dev) == nil,
                  click("quota-account-managed:preview-team") else { return false }
            return readings() == ["86%", "54%"] && button(extra) == nil && button(dev) != nil
                && model?.resetCards?.accountTitle == "team@example.com" && isOpen
        }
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
        if PanelPreview.emberApp {
            return check(menu.items.count == rowItems.count, "preview exposes account management")
        }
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
        let steps: [(TimeInterval, @MainActor @Sendable () -> Void)] = [
            (0.8, { capture("default") }),
            (1.2, { hover(1) }),
            (1.8, { capture("row-highlight") }),
            (2.2, { hover(rowCount) }),
            (2.8, { capture("add-highlight") }),
            (3.2, { menu.cancelTracking() })
        ]
        for (delay, step) in steps {
            _ = MainEvents.timer(delay, repeats: false, mode: .common) { step() }
        }
        popUpMenu(menu, at: NSPoint(x: button.bounds.minX, y: -6), in: button)
        print("CodexUsage account menu capture: \(directory)/\(base)-{default,row-highlight,add-highlight}.png")
        exit(0)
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
}

// MARK: - 面板交互回归

extension UsagePanelController {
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

    private var updateButtonsForPreview: [PanelActionButton] {
        descendants(stack).compactMap { $0 as? PanelActionButton }.filter {
            !$0.isHidden && $0.menuItem?.title.contains("新版本可用") == true
        }
    }

    func openAndCancelUpdateForPreview(_ completion: @escaping @MainActor (Bool) -> Void) {
        guard isPreviewMode, let button = updateButtonsForPreview.first, button.isEnabled else {
            return completion(false)
        }
        button.performClick(nil)
        // performAction 在下一轮主队列上转发给 AppDelegate。
        DispatchQueue.main.async {
            guard self.updateConfirmation?.tag == "v9.9.9", self.updateButtonsForPreview.isEmpty,
                  self.updateNotesScroll?.isDescendant(of: self.stack) == true,
                  !UpdateProgressController.shared.isActive else { return completion(false) }
            self.cancelUpdateConfirmation()
            completion(self.updateConfirmation == nil && !UpdateProgressController.shared.isActive)
        }
    }

    func verifyUpdateNoticeForPreview(active: Bool, failure: Bool) -> Bool {
        contentController.view.layoutSubtreeIfNeeded()
        let updates = updateButtonsForPreview
        let progress = descendants(stack).filter { !$0.isHidden && $0 is UpdateProgressRowView }
        let failures = descendants(footerContainer).compactMap { $0 as? NSTextField }.filter {
            !$0.isHidden && $0.stringValue == "更新失败，详见弹窗提示"
        }
        guard let first = stack.arrangedSubviews.first,
              let row = active ? progress.first : updates.first,
              abs(scrollView.contentView.bounds.minY) < 1,
              (row === first || row.isDescendant(of: first)), row.bounds.width > 0, row.bounds.height > 0 else {
            return false
        }
        return updates.count == (active ? 0 : 1) && progress.count == (active ? 1 : 0)
            && failures.count == (failure ? 1 : 0)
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
        let common = ["外观与布局", "面板样式\t\(design.title)", "背景样式\t\(backgroundStyle.menuTitle)",
                      "卡片显示与排序…", "", "通用设置", "悬停自动展开", "悬停时隐藏邮箱", "重置动态提醒"]
        let actions = PanelPreview.emberApp ? ["GitHub 仓库", "", "退出暖光预览"] : ["开机自启", "GitHub 仓库", "", "退出 CodexUsage"]
        guard let repository = menu.item(withTitle: "GitHub 仓库"), repository.isEnabled,
              repository.target === self, repository.action == #selector(openGitHubRepository),
              repository.toolTip == "https://github.com/JUNX7764/Codexusage",
              menu.items.dropLast().last?.isSeparatorItem == true else { return fail("repository menu") }
        guard menu.items.map(\.title) == common + actions,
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
              let backgroundMenu = menu.items[2].submenu,
              backgroundMenu.items.map(\.title).contains("纯色"),
              backgroundMenu.items.contains(where: { $0.title.hasPrefix("液态玻璃") }),
              let quitMenuItem = menu.items.last,
              quitMenuItem.action == #selector(AppDelegate.onQuit), quitMenuItem.keyEquivalent == "q",
              quitMenuItem.keyEquivalentModifierMask == .command else { return fail("menu structure") }
        if !PanelPreview.emberApp {
            guard let loginItem = menu.items.first(where: { $0.title == "开机自启" }),
                  loginItem.state == .on, loginItem.action != nil, loginItem.target != nil else {
                return fail("login item")
            }
        }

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

    /// 正式应用撤下铃铛后图标变窄。独立的暖光样例包始终使用固定日出图标。
    func verifyBellRemovedForPreview(_ status: NSStatusBarButton, previousWidth: CGFloat) -> Bool {
        guard isPreviewMode, tiboAlerts.bell == nil, let width = status.image?.size.width else { return false }
        if PanelPreview.emberApp { return width == previousWidth && status.toolTip == "暖光预览 · 演示账号" }
        return width < previousWidth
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
            let count = model?.tibo?.rows.filter { $0.kind.isHistory }.count ?? 0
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
        guard verifyBellRemovedForPreview(status, previousWidth: width),
              tiboAlerts.banner == alert else { return fail("bell preference") }
        toggle(1)
        toggle(2)
        guard button("tibo.view") == nil, tiboAlerts.bell == alert,
              !panelLayout.isVisible(.tibo) || hasForecast() else { return fail("banner preference") }
        toggle(2)
        guard scrollToEndForPreview() else { return fail("scroll fixture") }
        guard let view = button("tibo.view"), !view.visibleRect.isEmpty else { return fail("fixed banner") }
        view.performClick(nil)
        guard tiboAlerts.unread.isEmpty, button("tibo.view") == nil, isOpen,
              verifyBellRemovedForPreview(status, previousWidth: width) else { return fail("view action") }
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
            guard var fixture = model, let index = fixture.tibo?.rows.firstIndex(where: { $0.kind == .forecast })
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
        fixture.tibo?.rows.append(.init(text: "额度重置已完成", kind: .confirmed, item: source,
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
        var source = UsagePanelModel.TiboRow(text: "预告", kind: .forecast, item: nil)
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
            .init(text: "预估 明天 15:00–20:00", kind: .forecast, item: actionLink(previewURL)),
            .init(text: "12-14 重置卡已发放", kind: .confirmed, item: actionLink(confirmURL))
        ], notices: [])
        update(model: fixture)
        if usesEmber {
            guard button(.resetCards, action: #selector(requestUseReset)) == nil else { return false }
        } else {
            guard labels(.resetCards).contains("最早到期"), labels(.resetCards).contains("今天 10:00"),
                  labels(.resetCards).contains("preview@example.invalid"),
                  button(.resetCards, action: #selector(requestUseReset))?.isEnabled == true else { return false }
        }
        guard detailCount() == 0, tiboLinks() == [previewURL],
              let resetToggle = button(.resetCards, action: #selector(toggleResetSummary(_:))) else { return false }
        resetToggle.performClick(nil)
        guard let tiboToggle = button(.tibo, action: #selector(toggleTiboSummary(_:))) else { return false }
        tiboToggle.performClick(nil)
        guard detailCount() == 2, tiboLinks() == [previewURL, confirmURL] else { return false }

        fixture.tibo?.rows.append(.init(text: "12-12 额度重置已完成", kind: .confirmed, item: actionLink(earlierURL)))
        fixture.resetCards?.rows[0].expires = "今天 10:01"
        update(model: fixture)
        guard detailCount() == 2, tiboLinks() == [previewURL, confirmURL, earlierURL] else { return false }

        // 从有效预告切换到混排历史，保留展开状态、来源链接和原预估时间。
        let now = Date()
        var inbox = TiboAlertState()
        guard let alert = inbox.ingest([TiboPreview.announcement(now: now)], now: now, oneHour: false).first
            else { return false }
        focusedTibo = (alert, fixture.tibo?.rows.first)
        var past = fixture
        past.tibo?.rows = [
            .init(text: "01-01 Codex 额度重置已完成", kind: .confirmed, item: actionLink(confirmURL)),
            .init(text: "12-26 额度重置待确认", kind: .pending, item: actionLink(previewURL),
                  eventKey: alert.key, pendingWindow: "北京时间 12月26日 03:39–05:00"),
            .init(text: "12-15 额度重置已核实部分账户到账", kind: .confirmed, item: actionLink(earlierURL))
        ]
        update(model: past)
        guard focusedTibo == nil, tiboLinks() == [confirmURL, previewURL, earlierURL],
              labels(.tibo).contains("历史 3 条"), !labels(.tibo).contains("预计重置"),
              content(.tibo).contains(where: { $0.toolTip?.contains("12月26日 03:39") == true }),
              let fold = button(.tibo, action: #selector(toggleTiboSummary(_:))) else { return false }
        if let output = CommandLine.arguments.first(where: { $0.hasPrefix("--visual-preview-output=") }),
           !savePreviewImage(to: String(output.dropFirst("--visual-preview-output=".count))) { return false }
        fold.performClick(nil)
        guard tiboLinks().isEmpty, labels(.tibo).contains("暂无重置预告") else { return false }

        resetSummaryExpansion()
        fixture.resetCards?.rows[1].warning = true
        update(model: fixture)
        refreshPanelLayout()
        guard detailCount() == (usesEmber ? 0 : 2), tiboLinks() == [previewURL] else { return false }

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
        if original.quotaAccounts.isEmpty,
           let card = renderedCards[.quota], let last = before.last,
           let meter = descendants(card).compactMap({ $0 as? QuotaProgressView }).first(where: {
               $0.identifier?.rawValue == "quotaProgress-live-\(last.title)"
           }), last.liveRemaining != nil, last.resetPresentation != nil,
           meter.isTransitioning != PanelMotion.enabled {
            print("PANEL_POLISH manual quota animation")
            return false
        }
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

    /// events 测试读取当前实际显示的状态行或带符号的按钮标题。
    func footerRefreshTitleForPreview() -> String? {
        contentController.view.layoutSubtreeIfNeeded()
        guard let button = footerRefreshButtonForPreview else { return nil }
        if let status = descendants(button).first(where: { $0.identifier?.rawValue == "CodexRole.footer.refreshStatus" }) as? NSTextField {
            return status.stringValue
        }
        return button.attributedTitle.string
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
        guard expandedCodexBuckets == [0], rows()[0].verifyHoverForPreview(expandedInEmber: usesEmber),
              rows()[1].verifyHoverForPreview() else { return false }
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
        func toolsMatchPeriod(_ index: Int) -> Bool {
            guard let card = renderedCards[.tools],
                  let mem = model.tools[index].first(where: { $0.name == NowledgeUsageReader.name }),
                  let cindy = model.tools[index].first(where: { $0.name == CindyUsageReader.name }),
                  let total = cindy.total, total > 0 else { return false }
            let fields = descendants(card).compactMap { $0 as? NSTextField }
            guard fields.filter({ $0.stringValue == cindy.name }).count == 1,
                  fields.contains(where: { $0.stringValue == Fmt.tokensAbbr(total) }) else { return false }
            return fields.contains {
                $0.stringValue == mem.name && $0.toolTip?.contains("共 \(index + 1) 次") == true
            }
        }
        guard externalExpanded, periods().count == 3, toolsMatchPeriod(0) else { return false }
        periods()[2].performClick(nil)
        guard toolPeriod == 2, externalExpanded, expandedCodexBuckets == [0, 2], periods()[2].accessibilityValue() as? Int == 1, toolsMatchPeriod(2) else { return false }
        guard window.makeFirstResponder(periods()[1]) else { return false }
        window.sendEvent(space)
        guard toolPeriod == 1, externalExpanded, expandedCodexBuckets == [0, 2], toolsMatchPeriod(1) else { return false }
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
    func savePreviewImage(to path: String, duringMotion: Bool = false) -> Bool {
        guard let window = contentController.view.window else { return false }
        if !duringMotion {
            activeDailyChart?.plot.finish()
            activeCycles?.plot.finish()
        }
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
}
