import Foundation

// MARK: - 格式化

enum Fmt {
    /// 剩余百分比（整数，100 − used_percent，夹在 0-100）
    static func remaining(_ usedPercent: Double?) -> Int? {
        guard let u = usedPercent, u.isFinite else { return nil }
        return Int((100 - min(100, max(0, u))).rounded())
    }
    static func remainingPct(_ usedPercent: Double?) -> String {
        guard let r = remaining(usedPercent) else { return "--" }
        return "\(r)%"
    }
    // 展示用 formatter 按线程缓存（无锁线程安全）且使用 autoupdatingCurrent 跟随系统时区变化
    private static func zhFormatter(_ format: String) -> DateFormatter {
        let key = "CodexUsage.Fmt.zh.\(format)"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = format
        dict[key] = f
        return f
    }

    static func time(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return zhFormatter("HH:mm").string(from: d)
    }
    static func dayTime(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return zhFormatter("MM-dd HH:mm").string(from: d)
    }
    static func quotaReset(_ d: Date) -> String {
        zhFormatter("MM-dd EEE HH:mm").string(from: d)
    }
    static func day(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return zhFormatter("MM-dd").string(from: d)
    }
    /// 临期提示条在本地时间 72 小时内只需月日，确认框和远期卡始终保留完整日期。
    static func expires(_ d: Date, compact: Bool = false) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return zhFormatter("'今天' HH:mm").string(from: d) }
        if cal.isDateInTomorrow(d) { return zhFormatter("'明天' HH:mm").string(from: d) }
        return zhFormatter(compact ? "MM/dd HH:mm" : "yyyy-MM-dd HH:mm").string(from: d)
    }
    /// 第三方内容（AIHOT 事件）的链接只允许 http/https 打开，其他 scheme 一律拒绝
    static func webURL(_ s: String) -> URL? {
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }
    /// token 数量缩写（B/M/K）：9,999 以内原样 / 123.4K / 1.23M / 1.23B（末尾多余的 .0 去掉）
    static func tokensAbbr(_ v: Double?) -> String {
        guard let raw = v, raw.isFinite else { return "--" }
        let v = max(0, raw)
        if v >= 1_000_000_000 { return trim(v / 1_000_000_000, 2) + "B" }
        if v >= 1_000_000 { return trim(v / 1_000_000, 2) + "M" }
        if v >= 10_000 { return trim(v / 1_000, 1) + "K" }
        return String(format: "%.0f", v)
    }

    // MARK: 模型响应 / 缓存命中卡数值格式化（无证据显 —，空周期由调用方给 --）
    /// 加权 tok/s：整数；无耗时证据 → —
    static func runTps(_ s: ModelRunStats) -> String {
        s.weightedTps.map { String(format: "%.0f", $0) } ?? "—"
    }
    /// 中位耗时：一位小数秒（5.3s）；直方图无质量 → —
    static func runMedian(_ s: ModelRunStats) -> String {
        s.medianSeconds.map { String(format: "%.1fs", $0) } ?? "—"
    }
    /// 命中率：整数百分比（96%）；无缓存证据 → —
    static func runHitRate(_ s: ModelRunStats) -> String {
        s.cacheHitRate.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
    }
    /// 请求数 = 有效记录数（整数）
    static func runRequests(_ s: ModelRunStats) -> String {
        guard s.requests >= 0, let count = Int(exactly: s.requests) else { return "—" }
        return String(count)
    }
    private static func trim(_ x: Double, _ digits: Int) -> String {
        var s = String(format: "%.\(digits)f", x)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
    /// 按线程缓存的带毫秒 ISO8601DateFormatter（零锁竞争，跨线程安全）
    static var isoFrac: ISO8601DateFormatter {
        let key = "CodexUsage.Fmt.isoFrac"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? ISO8601DateFormatter { return cached }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        dict[key] = f
        return f
    }
    private static var isoPlain: ISO8601DateFormatter {
        let key = "CodexUsage.Fmt.isoPlain"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? ISO8601DateFormatter { return cached }
        let f = ISO8601DateFormatter()
        dict[key] = f
        return f
    }
    /// 带毫秒 ISO8601 格式化（线程安全，供 auth.json last_refresh 写回等使用）
    static func isoFracStamp(_ d: Date) -> String { isoFrac.string(from: d) }
    /// status.json / 诊断用的无毫秒 ISO8601（按线程缓存，供 writeStatus 每轮刷新复用）
    static func isoStamp(_ d: Date?) -> String { d.map { isoPlain.string(from: $0) } ?? "" }
    /// ISO8601 字符串（带/不带毫秒）→ Date；外部会话 timestamp 字段用
    static func iso(_ s: String?) -> Date? {
        guard let s = s else { return nil }
        return isoFrac.date(from: s) ?? isoPlain.date(from: s)
    }
    private static var isoNoZone: DateFormatter {
        let key = "CodexUsage.Fmt.isoNoZone"
        let dict = Thread.current.threadDictionary
        if let cached = dict[key] as? DateFormatter { return cached }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        dict[key] = f
        return f
    }
    /// reset_at 兼容：epoch 秒 / epoch 毫秒（>10^10）/ ISO8601 字符串
    static func parseDateValue(_ v: Any?) -> Date? {
        if v is NSNumber {
            guard let s = CodexNumber.finite(v), s > 0 else { return nil }
            return Date(timeIntervalSince1970: s > 10_000_000_000 ? s / 1000 : s)
        }
        if let str = v as? String, !str.isEmpty {
            if let d = isoFrac.date(from: str) { return d }
            if let d = isoPlain.date(from: str) { return d }
            if let d = isoNoZone.date(from: str) { return d }
        }
        return nil
    }
}

// MARK: - Tibo 重置动态菜单区块（AIHOT codex-resets）

enum TiboDisplay {
    enum Kind {
        case forecast, pending, confirmed, placeholder
        var isHistory: Bool { self == .pending || self == .confirmed }
    }

    struct Row {
        let text: String
        let kind: Kind
        var event: TiboEvent? = nil
        var link: String { event?.link ?? "" }
        var confirmed: Bool { kind == .confirmed }
    }

    static func rows(_ events: [TiboEvent], now: Date) -> [Row] {
        guard !events.isEmpty else { return [Row(text: "暂无重置动态", kind: .placeholder)] }
        let confirmed = events.filter { $0.status == "confirmed" && ($0.occurredAt ?? now) <= now }
        let beijing = TimeZone(identifier: "Asia/Shanghai")!
        var history: [(day: String, time: Date, row: Row)] = []
        func appendHistory(_ event: TiboEvent, kind: Kind, at date: Date?, title: String) {
            // 部分到账可能只给 occurredOn，不能按收录日期排在其他重置前面。
            let dateKey = date.map { LocalScanDay.key($0, timeZone: beijing) }
            let day = (kind == .confirmed ? event.occurredOn : nil) ?? dateKey ?? ""
            let text = day.isEmpty ? title : "\(day.suffix(5)) \(title)"
            let time = dateKey == day ? date ?? .distantPast : .distantPast
            history.append((day, time, Row(text: text, kind: kind, event: event)))
        }
        for event in confirmed {
            appendHistory(event, kind: .confirmed, at: event.occurredAt, title: event.title)
        }
        var active: TiboEvent?
        var upcoming: TiboEvent?
        for event in events where event.status == "announced" {
            // 同一事件或同一预告帖有确认时只保留确认。相邻日期或窗口重叠均不能证明到账。
            guard !confirmed.contains(where: { $0.resolves(event) }) else { continue }
            let start = event.estimateFrom ?? event.occurredAt
            if event.presentationExpired || event.presentationStatus == "expired_unconfirmed"
                || event.forecastEnd.map({ $0 <= now }) == true {
                let title = event.type == "reset_credit" ? "重置卡发放待确认" : "额度重置待确认"
                appendHistory(event, kind: .pending, at: event.estimateFrom ?? event.estimateThrough ?? event.occurredAt, title: title)
                continue
            }
            guard event.presentationStatus != "likely_completed", let end = event.forecastEnd,
                  event.estimateFrom.map({ $0 < end || event.estimateThrough == nil }) ?? true else { continue }
            if let start, start > now {
                if start < (upcoming?.estimateFrom ?? upcoming?.occurredAt ?? .distantFuture) { upcoming = event }
            } else if active == nil || (start ?? .distantPast) > (active?.estimateFrom ?? active?.occurredAt ?? .distantPast) {
                active = event
            }
        }
        history.sort { $0.day == $1.day ? $0.time > $1.time : $0.day > $1.day }
        var out = history.map(\.row)
        if let event = active ?? upcoming {
            let text = event.estimateLabel.map { "预估 \($0)" } ?? event.title
            out.insert(Row(text: text, kind: .forecast, event: event), at: 0)
        }
        return out.isEmpty ? [Row(text: "暂无等待生效的重置", kind: .placeholder)] : out
    }
}
