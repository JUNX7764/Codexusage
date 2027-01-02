import Foundation
import os

func onceMode() {
    let group = DispatchGroup()
    // 各结果单一写者；wait 超时返回时打印线程可能与迟到回调并发访问，统一经锁保护
    struct Results: Sendable {
        var quota: QuotaData?
        var scan: TokenScanner.Result?
        var cards: [ResetCard]?
        var cardsError: String?
        var tibo: TiboFetchOutcome?
        var external: ExternalTokenScanner.Result?
    }
    let results = OSAllocatedUnfairLock(initialState: Results())
    let activeAccount = ManagedAccountStore().activeForDiagnostics()
    print("account source: \(activeAccount.source == .cli ? "cli" : "managed")")
    group.enter()
    Fetcher.fetchQuota(auth: activeAccount.snapshot, store: activeAccount.store) { r in
        results.withLock { $0.quota = r }
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let result = TokenScanner.scan()
        results.withLock { $0.scan = result }
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let result = ExternalTokenScanner.scan(nowledgeSource: .local, cindySource: .local)
        results.withLock { $0.external = result }
        group.leave()
    }
    group.enter()
    Fetcher.fetchResetCards(auth: activeAccount.snapshot) { c, e in
        results.withLock { $0.cards = c; $0.cardsError = e }
        group.leave()
    }
    group.enter()
    Fetcher.fetchTiboResets { outcome in
        results.withLock { $0.tibo = outcome }
        group.leave()
    }
    _ = group.wait(timeout: .now() + 60)
    // 超时后仍可能有回调，只读取同一时刻的快照。
    let snapshot = results.withLock { $0 }
    let quota = snapshot.quota, scan = snapshot.scan, ext = snapshot.external
    let cards = snapshot.cards, cardsErr = snapshot.cardsError, tibo = snapshot.tibo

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
        case .fresh(let events, let checkedAt, _):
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
