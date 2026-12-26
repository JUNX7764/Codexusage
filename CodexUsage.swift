import AppKit

// 唯一顶层入口。构建时复制为 main.swift，测试和命令行模式先于 GUI 初始化。

if CommandLine.arguments.contains("--self-test") {
    exit(MainActor.assumeIsolated { CodexOfflineRegression.run() })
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

// 同步顶层入口由主线程启动，进入 AppKit 事件循环前不切换队列。
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // 不显示 Dock 图标
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
