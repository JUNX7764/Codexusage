import AppKit
import Network

// MARK: - 应用生命周期、刷新调度和面板数据

@MainActor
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
    var hasPendingTiboPreview: Bool { pendingTiboPreview != nil }
    private let visualPreview = PanelPreview.active
    // 超过阈值的缓存保留上次更新时间，本机扫描原因收在用量图标里。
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
    // 后台摘要供菜单和用量进度展示，同一响应的有效 7 天窗口按身份独立入账；登录流程同一时刻只跑一个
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
    // 剩余量已由百分比文案唯一决定，键里只保留文案与速度档位：任一变化都必须重绘。
    private struct RenderedBarKey: Equatable {
        let dark: Bool
        let appDark: Bool
        let line1Label: String
        let line1Value: String
        let line2Label: String
        let line2Value: String
        let paceTier1: MenuBarPaceTier?
        let paceTier2: MenuBarPaceTier?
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
    private let statusWriter = StatusSnapshotWriter(volatileKeys: StatusSnapshotWriter.pollingTimestamps, heartbeatInterval: 300) { data in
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
        observeUpdateProgress()
        refresh(manual: true)
        attachBarAppearanceObserver()
        startPeriodicTimers()
        installLifecycleObservers()
        startNetworkMonitor()
        // 更新检查：启动 20 秒后首查（避开启动网络高峰），此后每 30 分钟；
        // 打开菜单也会触发一次（同一 interval 节流，不增加请求频率）
        updateTimer = MainEvents.timer(UpdateCheck.interval, repeats: true) { [weak self] in
            self?.checkForUpdate()
        }
        updateTimer?.tolerance = 60
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkForUpdate() }
    }

    private func startPeriodicTimers() {
        if appearancePollTimer == nil {
            let poll = MainEvents.timer(5, repeats: true) { [weak self] in
                self?.reconcileBarAppearance()
            }
            poll.tolerance = 1
            appearancePollTimer = poll
        }
        if timer == nil {
            let refreshTimer = MainEvents.timer(10, repeats: true) { [weak self] in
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

    private func pauseForSleep() {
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

    private func resumeAfterWake() {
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

    private func installLifecycleObservers() {
        guard !visualPreview else { return }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(MainEvents.observe(center, NSWorkspace.willSleepNotification) { [weak self] in
            guard let self = self else { return }
            self.systemAsleep = true
            self.pauseForSleep()
        })
        workspaceObservers.append(MainEvents.observe(center, NSWorkspace.screensDidSleepNotification) { [weak self] in
            guard let self = self else { return }
            self.screenAsleep = true
            self.pauseForSleep()
        })
        workspaceObservers.append(MainEvents.observe(center, NSWorkspace.didWakeNotification) { [weak self] in
            guard let self = self else { return }
            self.systemAsleep = false
            // Dark Wake / Power Nap 期间屏幕仍熄灭：不重启 5s/10s 轮询定时器
            guard !self.screenAsleep else { return }
            self.resumeAfterWake()
        })
        workspaceObservers.append(MainEvents.observe(center, NSWorkspace.screensDidWakeNotification) { [weak self] in
            guard let self = self else { return }
            self.screenAsleep = false
            self.systemAsleep = false
            self.resumeAfterWake()
        })
    }

    private func startNetworkMonitor() {
        guard !visualPreview, pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let interfaces = path.availableInterfaces.map(\.type)
            DispatchQueue.main.async { [weak self] in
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
        panelController.stopMotion()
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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard TiboPreview.demo else { return true }
        if !panelController.isOpen { openPanel(byHover: false) }
        return false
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
        // 同一轮的两个请求分别返回，只在主线程决定哪些需要随凭据轮换补查。
        @MainActor final class RotationRetry {
            var official = false
            var cards = false
        }
        let retry = RotationRetry()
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
                // Codex CLI 本机会话与外部用量（Proma、Claude Code、Hermes、Nowledge Mem、Cindy）都是纯本地扫描，
                // 串在同一 utility 块里，互不争抢也只进出一个 group 名额
                let sampleTime = Date()
                let zone = TimeZone.current
                let day = LocalScanDay.key(sampleTime, timeZone: zone)
                let r = TokenScanner.scan(now: sampleTime, timeZone: zone)
                let e = ExternalTokenScanner.scan(now: sampleTime, nowledgeSource: .local, cindySource: .local, timeZone: zone)
                DispatchQueue.main.async { [weak self] in
                    defer { group.leave() }
                    if let self, self.refreshEpoch == epoch {
                        // 冷扫描可能跨越换日或时区切换，排队重扫以免混合两套日历。
                        guard zone == .current, day == LocalScanDay.key(Date(), timeZone: zone) else {
                            self.refresh(forceFull: true)
                            return
                        }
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
                }
            }
            // Tibo 重置动态（AIHOT 公开接口，匿名只读）：同周期；失败只降级本区块
            group.enter()
            Fetcher.fetchTiboResets(etag: tiboETag) { [weak self] outcome in
                DispatchQueue.main.async { [weak self] in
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
                DispatchQueue.main.async { [weak self] in
                    if let self,
                       self.accountRequestFreshness.accepts(officialTicket, key: key, channel: .official),
                       self.acceptAccountResponse(generation: generation, identity: identity) {
                        self.applyOfficialResult(result)
                        if case .failure(.unauthorized) = result { retry.official = true }
                        if case .failure(.identityMismatch) = result { retry.official = true }
                    }
                    group.leave()
                }
            }
        }
        func readCards(_ snapshot: CodexAuth.Snapshot?, in group: DispatchGroup) {
            guard let cardsTicket else { return }
            group.enter()
            Fetcher.fetchResetCards(auth: snapshot) { [weak self] cards, err in
                DispatchQueue.main.async { [weak self] in
                    if let self,
                       self.accountRequestFreshness.accepts(cardsTicket, key: key, channel: .cards),
                       self.acceptAccountResponse(generation: generation, identity: identity) {
                        self.applyResetCards(cards, err)
                        if err == "HTTP 401" { retry.cards = true }
                    }
                    group.leave()
                }
            }
        }
        readOfficial(auth, in: group)
        readCards(auth, in: group)
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            guard retry.official || retry.cards,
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
            if retry.official, let officialTicket,
               self.accountRequestFreshness.accepts(officialTicket, key: key, channel: .official) {
                readOfficial(rotatedAuth, in: retryGroup)
            }
            if retry.cards, let cardsTicket,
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

    private func startQuotaRequest(_ input: QuotaRequestContext, completion: @escaping @MainActor @Sendable (QuotaFetchResult) -> Void) {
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
                let identity = CodexAuth.identity(current)
                let now = Date()
                self.rememberSummary(response.result, key: key, identity: identity, now: now)
                if let identity, identity == CodexAuth.identity(other.snapshot),
                   let sample = QuotaHistoryAdapter.observation(response.result, requestStartedAt: response.startedAt,
                                                                observedAt: now) {
                    self.quotaHistoryCoordinator?.observeBackground(sample, identity: identity)
                }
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
                                         active: managedAccounts.activeSource, live: AccountSummary(current: usage),
                                         liveStale: (fiveHourStale, sevenDayStale, otherWindowStale))
    }

    /// 当前托管账号的续期已被服务端拒绝时，把 401 链路的原始报错换成可操作的提示
    private func reauthQuotaErrors(_ result: QuotaData) -> QuotaData {
        guard result.error != nil, case .managed(let key) = managedAccounts.activeSource,
              managedAccounts.account(key: key)?.needsReauth == true else { return result }
        var out = result
        let text = "登录已失效，请打开账号菜单重新登录"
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
        if let blocker = managedAccounts.loginBlocker {
            panelController.setUpdateMessage(blocker.message, dismissAfter: 10)
            return
        }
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
        } catch let error as ManagedAccountStore.StoreError {
            panelController.setUpdateMessage(error.message, dismissAfter: 8)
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
            panelController.closeFromStatusItem()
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

    /// 假数据走正式菜单栏路径。对照原生两行位图与无障碍文字，额外图标或换行都会被发现。
    private func verifyEmberMenuBarForPreview() -> Bool {
        guard visualPreview, let button = statusItem.button, let image = button.image else { return false }
        if PanelPreview.emberApp { return button.accessibilityLabel() == "CodexUsage 暖光预览" }
        let lines = barLines()
        guard let weekly = lines.1, lines.0.label == "5H", weekly.label == "7D" else { return false }
        let expected = StackImage.make(line1: lines.0, line2: weekly)
        guard let actual = image.tiffRepresentation, let reference = expected.tiffRepresentation else { return false }
        return button.title.isEmpty && image.size == expected.size && image.size.height == 21 &&
            button.accessibilityLabel() == "Codex 用量，5H 86%，7D 64%" &&
            actual == reference
    }

    private func verifyPartialQuotaForPreview() -> Bool {
        guard visualPreview, let five = usage.fiveHour, let week = usage.sevenDay else { return false }
        let saved = (usage, fiveHourLastOK, sevenDayLastOK)
        defer {
            (usage, fiveHourLastOK, sevenDayLastOK) = saved
            manualRefreshInFlight = false
            rebuildMenu()
        }
        applyQuota(Fetcher.parseUsage(["plan_type": "plus", "rate_limit": ["primary_window": [
            "used_percent": 36, "limit_window_seconds": 604800, "reset_after_seconds": 226800
        ]]], now: Date(), email: nil))
        rebuildMenu()
        // 真实合并保留上次成功的 86%，只有面板明确把缺窗当作不可用。
        guard usage.fiveHourUnavailable, barLines().line1.remaining == 86,
              panelController.verifyPartialReadingForPreview(missing: true) else { return false }
        manualRefreshInFlight = true
        rebuildMenu()
        applyQuota(QuotaData(fiveHour: QuotaWindow(usedPercent: 32, reset: five.reset),
                             sevenDay: week, planType: "plus"))
        manualRefreshInFlight = false
        rebuildMenu()
        return panelController.verifyPartialReadingForPreview(missing: false)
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
        let hasUpdate = CommandLine.arguments.contains("--visual-preview-update") || UpdateProgressController.shared.isActive
        // 强制内容超过视口高度，避免高屏上即使滚过更新入口也能误通过。
        if hasUpdate { panelController.previewMaxHeight = 380 }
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

        // 快速划过即使延时任务已经排队，离开后也不得闪开。
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.05)
        hover.iconExited()
        pointAt(45, 55)
        wait(0.26)
        expectShown(false, "fast-pass-stays-closed")

        // 1. 图标驻留 0.2s 才打开；0.1s 不开
        pointAt(iconRect.midX, iconRect.midY)
        hover.iconEntered()
        wait(0.1)
        guard !panelController.isOpen else { fail("dwell 0.1s must not open") }
        wait(0.5)
        expectShown(true, "dwell-opens")
        guard panelController.presentedByHover else { fail("hover-open must mark presentedByHover") }
        guard panelController.checkHoverPresentation(masked: true) else { fail("hover email masking") }
        if hasUpdate, !panelController.verifyUpdateNoticeForPreview(active: UpdateProgressController.shared.isActive,
                                                                   failure: false) {
            fail("hover scrolled past the top update row")
        }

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

        // 快速反向点击撤销退场，过期的任务不能再收掉面板。
        if panelController.usesEmber, PanelMotion.enabled {
            togglePanel()
            togglePanel()
            wait(0.22)
            expectShown(true, "cancel-close")
        }
        // 5. pin 后再点 → 关闭
        togglePanel()
        if panelController.usesEmber { wait(0.25) }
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
        if panelController.usesEmber { wait(0.25) }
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
        usage.localSampleDay = result.hasSample(on: day) ? day : nil
        usage.tokensToday = result.today
        usage.tokens7d = result.seven
        usage.tokens30d = result.thirty
    }

    private func applyExternal(_ result: ExternalTokenScanner.Result, day: String) {
        usage.sourceStatus = result.sourceStatus
        usage.extError = result.error
        if result.error == nil { extLastOK = Date() }
        guard result.error == nil || result.isPartial || (usage.ext7d == nil && result.thirty.total > 0) else { return }
        usage.externalSampleDay = result.hasSample(on: day) ? day : nil
        usage.externalTools = result.tools
        usage.nowledgeUnreportedCalls = result.nowledgeUnreportedCalls
        usage.nowledgeSampleDay = result.nowledgeSampleDay
        usage.cindySampleDay = result.cindySampleDay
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
        let now = Date()
        panelController.clearStaleTiboSnapshot(events: r.value ?? [], now: now)
        if r.error == nil, let events = r.value {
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
            DispatchQueue.main.async { [weak self] in self?.renderBarIfThemeChanged() }
        }
    }

    private func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 外观不一致既可能是按钮粘滞，也可能是深色壁纸或双屏的正常状态。
    /// 因此只重建不缓存的动态颜色图片，让实际菜单栏绘制上下文决定颜色。
    /// 直接走 renderBarImage()，由 RenderedBarKey 去重：键未变不 setImage，也不写 status.json。
    /// 速度色已对齐最后成功采样时刻，不会在两次拉取之间自行跨档；这里重绘只为外观对账，
    /// 以及跨过重置时刻或 600s 过期阈值后 5s 内补上 ⚠ / -- / 收起细条，不必等下一次数据刷新。
    private func reconcileBarAppearance() {
        renderBarImage()
    }

    /// 仅当按钮解析出的明暗主题与上次渲染快照不同时才重画（防止 setImage↔KVO 循环）
    private func renderBarIfThemeChanged() {
        guard let button = statusItem?.button else { return }
        let dark = isDark(button.effectiveAppearance)
        guard dark != barThemeDark else { return }
        renderBarImage()
    }

    private func observeUpdateProgress() {
        updateProgressObserver = MainEvents.observe(.default, UpdateProgressController.didChangeNotification) { [weak self] in
            self?.updateProgressDidChange()
        }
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
    /// 经 RenderedBarKey 去重：明暗、双行文案、速度档位、单双窗或 toolTip 均未变化时直接跳过，
    /// 避免深色壁纸/双屏等外观差异场景下每 5s 空转重建 NSImage。
    /// 菜单栏的两行（单行时 line2 为 nil）：5H/7D 两行；Pro 无 5 小时窗口时只画 7D；
    /// 套餐只有其它时长窗口（如 Free 的 30 天）时只画那一行。
    /// 数字按匀速参考线取六档速度色：窗口时长来自 QuotaPace 或其它窗口自身，报错与最后成功
    /// 时间一并交给 Line.quota 决定 ⚠ 通道，参考线对齐采样时刻。
    private func barLines() -> (line1: StackImage.Line, line2: StackImage.Line?) {
        let now = Date()
        func line(_ label: String, usedPercent: Double?, stale: Bool, reset: Date?,
                  duration: TimeInterval, error: String?, lastOK: Date?) -> StackImage.Line {
            StackImage.Line.quota(label: label, usedPercent: usedPercent, stale: stale,
                                  reset: reset, now: now, paceDuration: duration,
                                  error: error, lastOK: lastOK)
        }
        if let other = usage.otherWindow, showsOnlyOtherWindow {
            return (line(other.barLabel, usedPercent: other.usedPercent, stale: otherWindowStale,
                         reset: other.reset, duration: other.seconds, error: usage.quotaError,
                         lastOK: otherWindowLastOK), nil)
        }
        let seven = line("7D", usedPercent: usage.sevenDay?.usedPercent, stale: sevenDayStale,
                         reset: usage.sevenDay?.reset, duration: QuotaPace.sevenDay.duration,
                         error: usage.sevenDayError, lastOK: sevenDayLastOK)
        if usage.fiveHourNotApplicable { return (seven, nil) }
        let five = line("5H", usedPercent: usage.fiveHour?.usedPercent, stale: fiveHourStale,
                        reset: usage.fiveHour?.reset, duration: QuotaPace.fiveHour.duration,
                        error: usage.fiveHourError, lastOK: fiveHourLastOK)
        return (five, seven)
    }

    private func renderBarImage() {
        renderBarImage(lines: barLines())
    }

    private func renderBarImage(lines: (StackImage.Line, StackImage.Line?)) {
        if PanelPreview.emberApp, let icon = NSImage(systemSymbolName: "sun.horizon.fill", accessibilityDescription: "暖光预览") {
            statusItem.button?.image = icon
            statusItem.button?.title = ""
            statusItem.button?.toolTip = "暖光预览 · 演示账号"
            statusItem.button?.setAccessibilityLabel("CodexUsage 暖光预览")
            return
        }
        let (line1, line2) = lines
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
            paceTier1: line1.paceTier,
            paceTier2: line2?.paceTier,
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
        let lines = barLines()
        renderBarImage(lines: lines)
        guard !visualPreview else { return }
        writeStatus(line1: lines.line1, line2: lines.line2)
    }

    // 自诊断：把渲染内容写到本地，便于排查（绝不写任何凭证值）
    private func writeStatus(line1: StackImage.Line, line2: StackImage.Line?) {
        func iso(_ d: Date?) -> String { Fmt.isoStamp(d) }
        let cardsNow = CodexFreshness.availableCards(usage.resetCards ?? [], now: Date())
        let seven = showsOnlyOtherWindow ? nil : (line2 ?? line1)
        let info: StatusSnapshotWriter.Snapshot = [
            "line1": "\(line1.label) \(line1.value)",
            "line2": line2.map { "\($0.label) \($0.value)" } ?? "",
            "planType": usage.planType ?? "",
            "fiveHourRemaining": line2 != nil ? (line1.remaining ?? -1) : -1,
            "sevenDayRemaining": seven?.remaining ?? -1,
            "fiveHourReset": usage.fiveHour?.reset.map { Fmt.dayTime($0) } ?? "",
            "sevenDayReset": usage.sevenDay?.reset.map { Fmt.dayTime($0) } ?? "",
            "otherWindowLabel": usage.otherWindow?.barLabel ?? "",
            "otherWindowRemaining": showsOnlyOtherWindow ? (line1.remaining ?? -1) : -1,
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

    // 下拉面板的卡片顺序由 PanelCardLayout 和当前面板样式决定。
    // typed model 与网络/扫描数据在同一渲染入口组装；面板关闭时延迟构建至 openPanel(byHover:) 展开前。
    private func rebuildMenu(force: Bool = false) {
        if !visualPreview && !force && !panelController.isOpen { return }
        func notice(_ text: String, _ level: UsagePanelModel.NoticeLevel = .info) -> UsagePanelModel.Notice {
            UsagePanelModel.Notice(text: text, level: level)
        }

        var updateItem: NSMenuItem?
        let showPreviewUpdate = visualPreview && CommandLine.arguments.contains {
            $0 == "--visual-preview-update" || $0 == "--visual-preview-update-test"
        }
        if UpdateChecker.shared.available || showPreviewUpdate {
            let item = NSMenuItem(title: "⬆ 新版本可用，点击更新", action: #selector(onUpdateApp), keyEquivalent: "")
            item.target = self
            updateItem = item
        }

        let quotaNow = Date()
        // 页脚和额度卡共用同一条错误提示。
        func quota(_ label: String, _ window: QuotaWindow?, last: Date?, stale: Bool,
                   error: String?, unavailable: Bool = false, kind: QuotaPace? = nil) -> (UsagePanelModel.Quota, String?) {
            // 部分响应缺少窗口时，合并缓存仍供菜单栏使用，面板不沿用旧额度和截止时间。
            let window = unavailable ? nil : window
            var resetText = "暂无数据"
            if let window = window {
                resetText = QuotaOverview.resetText(window.reset, now: quotaNow)
            }
            var notices: [UsagePanelModel.Notice] = []
            var errorLine: String?
            if stale {
                let status = UsagePanelModel.Notice.stale(last)
                notices.append(status)
                errorLine = status.text
            }
            if let error = error {
                if unavailable {
                    let suffix = stale ? "" : last.map { " · 最后成功 \(Fmt.dayTime($0))" } ?? ""
                    notices.append(notice(error + suffix))
                } else {
                    notices.append(.refreshFailure("刷新失败：\(error)", last: stale ? nil : last))
                }
                errorLine = notices.map(\.text).joined(separator: "\n")
            }
            return (UsagePanelModel.Quota(title: label, resetText: resetText,
                remaining: Fmt.remaining(window?.usedPercent), notices: notices,
                pace: kind?.fraction(reset: window?.reset, now: quotaNow, fresh: !stale && error == nil),
                resetPresentation: QuotaOverview.resetPresentation(window?.reset, now: quotaNow,
                                                                  fresh: !stale && error == nil),
                allowance: kind?.allowance(usedPercent: window?.usedPercent), kind: kind,
                unavailable: unavailable), errorLine)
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
                resetSection?.notices.append(.stale(resetCardsLastOK))
            }
            if let error = usage.resetCardsError, usage.resetCards != nil {
                resetSection?.notices.append(.refreshFailure("重置卡刷新失败：\(error)", last: resetCardsStale ? nil : resetCardsLastOK))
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
            let now = quotaNow
            var display = TiboDisplay.rows(events, now: now)
            // 卡片只摘要一条预告，但每条未读预告都必须能定位到自己的原帖。
            let mainKey = display.first(where: { $0.kind == .forecast })?.event?.alertKey
            for event in events where event.status == "announced" && event.alertKey != mainKey {
                guard panelController.tiboAlerts.unread.contains(where: { $0.matches(event) }),
                      let extra = TiboDisplay.rows([event], now: now).first, extra.kind == .forecast else { continue }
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
                return UsagePanelModel.TiboRow(text: row.text, kind: row.kind, item: item, unreadKey: key,
                                               eventKey: row.event?.alertKey, isCredit: row.event?.type == "reset_credit",
                                               audience: row.event?.audience,
                                               pendingWindow: row.kind == .pending ? row.event?.estimateLabel : nil)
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
                tiboSection?.notices.append(.stale(tiboLastOK))
            }
            if let error = usage.tiboError, usage.tiboEvents != nil {
                tiboSection?.notices.append(.refreshFailure("Tibo 刷新失败：\(error)", last: tiboStale ? nil : tiboLastOK))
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
        var scanNotices: [UsagePanelModel.Notice] = []
        let hasUsage = codexBuckets.contains(where: { $0.hasData })
        if !hasUsage && usage.tokensError == nil && usage.extError == nil {
            codexNotices.append(notice("暂无数据"))
        }
        if tokensStale {
            let last = tokensLastOK.map { " · 最后成功 \(Fmt.dayTime($0))" } ?? ""
            scanNotices.append(notice("本机用量已过期" + last, .warning))
        }
        if let error = usage.tokensError {
            scanNotices.append(notice("Codex 用量统计失败：\(error)", .error))
        }
        if let error = usage.extError { scanNotices.append(notice("部分数据 · 外部统计失败：\(error)", .error)) }
        else if usage.sourceStatus.values.contains(.failed) {
            let failed = usage.sourceStatus.compactMap { $0.value == .failed ? $0.key : nil }.sorted()
            scanNotices.append(notice("部分数据 · " + failed.joined(separator: "、") + " 读取失败", .error))
        } else if (hasUsage && !today.complete)
                    || usage.sourceStatus.contains(where: { name, status in
                        status == .absent && (usage.externalTools[name]?.contains(where: { $0.total > 0 }) ?? false)
                    }) {
            scanNotices.append(notice("部分数据 · 有来源尚未读取", .warning))
        }
        let codexSection = UsagePanelModel.TokenSection(title: PanelCardID.tokens.title, accent: .codex,
            buckets: codexBuckets, notices: codexNotices, scanNotices: scanNotices)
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
        let sources = ["Proma", "Claude Code", "Hermes", NowledgeUsageReader.name, CindyUsageReader.name]
        let model = UsagePanelModel(
            updateItem: updateItem,
            title: TiboPreview.enabled ? "Codex 用量 · 模拟" : "Codex 用量", plan: (!visualPreview && authUsesAPIKey) ? "API Key" : (usage.planType ?? "Unknown"),
            email: usage.email,
            quotas: quotas,
            quotaAccounts: overview,
            resetCards: resetSection,
            tibo: tiboSection,
            tiboBanner: panelController.tiboAlerts.banner.flatMap { $0.expires > quotaNow ? $0 : nil },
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
                    let dayMatches = today.externalDayMatches
                        && (!mem || usage.nowledgeSampleDay == usage.externalSampleDay)
                        && (name != CindyUsageReader.name || usage.cindySampleDay == usage.externalSampleDay)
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
        let finish: @MainActor @Sendable (Bool) -> Void = { [weak self] saved in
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
            DispatchQueue.main.async { [weak self] in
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
                // 新额度可能先于异步周期历史返回，面板从确认时起停止沿用上一轮的比较。
                if result == .success {
                    self.panelController.confirmQuotaReset(operation: operationHash, at: responseAt)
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

// MARK: - 离线预览与交互回归

extension AppDelegate {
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
        // 两个工具使用相同模型，工具明细和模型合计应始终对齐。
        for (tool, model, share) in [("Proma", "gpt-5.6-sol", 0.25), (CindyUsageReader.name, "gpt-5.6-sol", 0.75),
                                     (NowledgeUsageReader.name, "gpt-5.5", 1.0)] {
            usage.externalTools[tool] = external.map {
                let sum = $0.models[model]!
                let value = ModelTokenUsage(input: sum.input * share, output: sum.output * share, total: sum.total * share)
                return ExternalTokenScanner.Stats(input: value.input, output: value.output, models: [model: value])
            }
        }
        usage.nowledgeSampleDay = usage.externalSampleDay
        usage.cindySampleDay = usage.externalSampleDay
        usage.nowledgeUnreportedCalls = [1, 2, 3]
        usage.sourceStatus = ["Codex": .available, "Proma": .available, NowledgeUsageReader.name: .available,
                              CindyUsageReader.name: .available, "Claude Code": .absent, "Hermes": .absent]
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
            // 空态没有上一次成功的读数，页脚和失败提示不能沿用普通预览的时间。
            fiveHourLastOK = nil
            sevenDayLastOK = nil
            tokensLastOK = nil
            extLastOK = nil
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
        if arguments.contains("--visual-preview-scan-error") {
            usage.tokensError = "无法完整读取 ~/.codex/sessions"
            tokensLastOK = nil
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
            if arguments.contains("--visual-preview-motion-test") {
                // 回归内部会泵动 RunLoop 取样。先让出当前主队列任务，避免阻塞 CA 完成回调。
                RunLoop.main.perform {
                    MainActor.assumeIsolated {
                        guard let anchor = self.statusItem.button,
                              PanelMotionRegression.run(self.panelController, anchor: anchor) else {
                            fputs("CodexUsage panel motion: FAIL\n", stderr)
                            exit(1)
                        }
                        print("CodexUsage panel motion: PASS")
                        exit(0)
                    }
                }
                return
            }
            if arguments.contains("--visual-preview-ember-test") {
                guard self.verifyEmberMenuBarForPreview(), self.verifyPartialQuotaForPreview(),
                      self.panelController.verifyEmberForPreview() else {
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
                guard self.panelController.verifyBellRemovedForPreview(status, previousWidth: width),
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
            if arguments.contains("--visual-preview-update-test") {
                self.verifyUpdateNoticesForPreview()
                return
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
                _ = MainEvents.timer(0.8, repeats: false) { [weak self] in
                    self?.runHoverPresentationTest()
                }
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
    private func withAnchoredPreview(_ run: @escaping @MainActor () -> Void) {
        @MainActor func check(_ remaining: Int, previousIcon: NSRect?, previousPanel: NSRect?) {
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

    /// 只模拟进度通知，走真实的面板订阅和 8 秒消失逻辑，不启动更新脚本、不弹窗。
    private func verifyUpdateNoticesForPreview() {
        guard visualPreview, ensurePreviewPanelOpen(),
              panelController.verifyUpdateNoticeForPreview(active: false, failure: false) else { exit(1) }
        panelController.openAndCancelUpdateForPreview { opened in
            guard opened else {
                fputs("CodexUsage update notice test: FAIL (open and cancel)\n", stderr)
                exit(1)
            }
            self.verifyUpdateTransitionsForPreview()
        }
    }

    private func verifyUpdateTransitionsForPreview() {
        observeUpdateProgress()
        let progress = UpdateProgressController.shared
        func simulate(_ phase: UpdateProgressController.Phase) {
            progress.simulateForPreview(phase: phase, fraction: phase == .downloading ? 36 : 100)
            NotificationCenter.default.post(name: UpdateProgressController.didChangeNotification, object: progress)
        }
        func check(_ stage: String, active: Bool = false, failure: Bool = false) {
            guard self.ensurePreviewPanelOpen(),
                  self.panelController.verifyUpdateNoticeForPreview(active: active, failure: failure) else {
                fputs("CodexUsage update notice test: FAIL (\(stage))\n", stderr)
                exit(1)
            }
        }
        check("restored after cancellation")
        for phase in [UpdateProgressController.Phase.downloading, .verifying, .staging, .installing] {
            simulate(phase)
            check("progress", active: true)
        }
        simulate(.failed)
        check("failed", failure: true)
        simulate(.failed)
        check("repeated failure", failure: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.1) {
            check("before dismissal", failure: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.6) {
            check("after dismissal")
            simulate(.preparing)
            check("retry", active: true)
            simulate(.finished)
            check("success")
            print("CodexUsage update notice test: PASS")
            exit(0)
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
            let driver = MainEvents.poll(0.1, mode: .common) {
                switch stage {
                case 0:
                    if let frame = controller.accountMenuWindowFrameForPreview() {
                        if frame == lastFrame { stable += 1 } else { stable = 0; lastFrame = frame }
                        if stable >= 3 { stage = 1 }
                    } else {
                        attempts += 1
                        if attempts > 25 { trace = "menu window never appeared"; return false }
                    }
                case 1:
                    guard let center = controller.accountMenuItemCenterForPreview(index: row, menu: menu) else {
                        trace = "no item point (menu \(controller.accountMenuWindowFrameForPreview().map { "\($0)" } ?? "nil"))"
                        return false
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
                    return false
                }
                return true
            }
            let safety = MainEvents.timer(5.0, repeats: false, mode: .common) { menu.cancelTracking() }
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
}
