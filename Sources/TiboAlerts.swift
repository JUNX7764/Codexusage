import Foundation
import CryptoKit

/// 仅保存公开事件的必要元数据。通知的标识和文案均不使用第三方原帖内容。
struct TiboAlert: Codable, Equatable {
    let key: String
    let title: String
    let detail: String
    let confirmed: Bool
    let eventID: String
    fileprivate let identity: String
    fileprivate let type: String
    fileprivate let start: Date?
    let expires: Date

    func matches(_ event: TiboEvent) -> Bool {
        guard type == event.type, confirmed == (event.status == "confirmed") else { return false }
        return key == event.alertKey || (!confirmed && key == event.advanceKey)
    }

    /// 已读后的临时快照和未读列表共享撤下规则。空列表不代表取消。
    func isSuperseded(by events: [TiboEvent], now: Date) -> Bool {
        if expires <= now { return true }
        return events.contains { event in
            guard event.type == type else { return false }
            if event.status == "confirmed" {
                guard !confirmed, (event.occurredAt ?? now) <= now else { return false }
                if event.alertIdentity == identity { return true }
                // AIHOT 可能另发确认。不同 ID 只关联同类且确认帖时间在预告窗口内的记录。
                guard let start, let at = event.occurredAt else { return false }
                return at >= start && at <= expires
            }
            guard event.alertIdentity == identity else { return false }
            if event.status == "cancelled" || event.status == "canceled" { return true }
            guard !confirmed, event.status == "announced" else { return false }
            return event.presentationStatus == "likely_completed" || !matches(event)
        }
    }

    fileprivate init(_ event: TiboEvent, changed: Bool, advance: Bool, expires: Date) {
        key = advance ? event.advanceKey : event.alertKey
        eventID = event.id
        identity = event.alertIdentity
        type = event.type
        confirmed = event.status == "confirmed"
        start = event.estimateFrom
        self.expires = expires
        let credit = type == "reset_credit"
        if confirmed {
            title = credit ? "Tibo 已确认发放重置卡" : "Tibo 已确认额度重置"
            detail = credit ? "个人到账情况以「重置卡」为准" : "个人额度以「剩余额度」为准"
        } else {
            let subject = credit ? "重置卡发放" : "重置"
            let suffix = advance ? "临近" : changed ? "时间更新" : "预告"
            title = "Tibo \(subject)\(suffix)"
            detail = Self.estimate(event.estimateFrom, event.estimateThrough)
        }
    }

    // 持久化的提示会跨午夜，不能保存“明天”等相对时间。
    private static func estimate(_ from: Date?, _ through: Date?) -> String {
        guard let from else { return "具体时间待确认" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "M月d日 HH:mm"
        let first = formatter.string(from: from)
        guard let through else { return "预计 \(first)（北京时间）" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = formatter.timeZone
        if calendar.isDate(from, inSameDayAs: through) {
            formatter.dateFormat = "HH:mm"
            return "预计 \(first)–\(formatter.string(from: through))（北京时间）"
        }
        formatter.dateFormat = "M/d HH:mm"
        return "预计 \(formatter.string(from: from))–\(formatter.string(from: through))（北京时间）"
    }
}

extension TiboEvent {
    private static func digest(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// ID 缺失时优先使用发生时间；同一条消息的措辞、链接和核验时间变化不产生提醒。
    fileprivate var alertIdentity: String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = occurredAt.map { "time:\($0.timeIntervalSince1970)" } ?? "link:\(link)"
        return Self.digest(type + "|" + (trimmed.isEmpty ? fallback : "id:" + trimmed))
    }

    fileprivate var forecastEnd: Date? {
        estimateThrough ?? estimateFrom ?? occurredAt.map { $0 + 86_400 }
    }

    fileprivate var confirmationKey: String { Self.digest(alertIdentity + "|confirmed") }
    var alertKey: String {
        if status == "confirmed" { return confirmationKey }
        // UI 的展示精度为分钟，勿将秒级误差或标签文案更新当作改期。
        func minute(_ date: Date?) -> String {
            date.map { String(floor($0.timeIntervalSince1970 / 60)) } ?? "-"
        }
        return Self.digest("\(alertIdentity)|\(status)|\(minute(estimateFrom))|\(minute(estimateThrough))")
    }
    fileprivate var advanceKey: String { Self.digest(alertKey + "|advance") }
}

/// 所有账号共用一份。仅在拉取成功时 ingest，304 传回缓存事件以检查是否进入提前提醒时段。
struct TiboAlertState: Codable, Equatable {
    private(set) var unread: [TiboAlert] = []
    private var seen: [String: Date] = [:]
    private var firstFetch: Date?
    private static let day: TimeInterval = 86_400

    mutating func markRead(_ key: String) {
        unread.removeAll { $0.key == key }
    }

    mutating func expire(now: Date) {
        unread.removeAll { $0.expires <= now }
    }

    /// 每个标识至多每天更新一次，离开近期列表 90 天后才可回收。
    private mutating func observe(_ key: String, now: Date) -> Bool {
        if let last = seen[key], last >= now - Self.day { return false }
        return seen.updateValue(now, forKey: key) == nil
    }

    mutating func ingest(_ events: [TiboEvent], now: Date, oneHour: Bool) -> [TiboAlert] {
        let known = events.filter { $0.type == "direct_reset" || $0.type == "reset_credit" }
        unread.removeAll { $0.isSuperseded(by: known, now: now) }
        let previous = Set(unread.map(\.key))

        let confirmations = known.filter { $0.status == "confirmed" && ($0.occurredAt ?? now) <= now }
            .sorted { ($0.occurredAt ?? .distantPast) < ($1.occurredAt ?? .distantPast) }
        for event in confirmations {
            // 首轮只记历史。给采集延迟留出一次轮询的余量，最长回看一天。
            // 已知预告翻为确认是独立信号，允许上游缺少 confirmedAt 而回退到创建时间。
            guard observe(event.confirmationKey, now: now), let firstFetch,
                  seen[event.alertIdentity] != nil ||
                  (event.occurredAt.map { $0 >= max(firstFetch - 300, now - Self.day) } ?? false)
            else { continue }
            unread.insert(TiboAlert(event, changed: false, advance: false, expires: now + Self.day), at: 0)
        }

        // 每条预告分别判断，改期和提前提醒只替换同一事件。列表排序不影响去重。
        let announcements = known.filter { $0.status == "announced" && $0.presentationStatus != "likely_completed" }
            .sorted { ($0.occurredAt ?? .distantPast) < ($1.occurredAt ?? .distantPast) }
        for event in announcements {
            guard seen[event.confirmationKey] == nil, let end = event.forecastEnd, end > now else { continue }
            if let start = event.estimateFrom, let through = event.estimateThrough, through <= start { continue }
            let identity = event.alertIdentity
            let changed = !observe(identity, now: now)
            let fresh = observe(event.alertKey, now: now)
            let near = event.estimateFrom.map { $0 > now && $0 <= now + 3600 } ?? false
            // 刚收到的预告本身就已处于 1 小时内时，合并为一次。
            let advance = near && (oneHour || fresh) && observe(event.advanceKey, now: now)
            guard fresh || advance else { continue }
            let expires = fresh ? end : (event.estimateFrom ?? end)
            let alert = TiboAlert(event, changed: changed, advance: !fresh, expires: expires)
            guard !alert.isSuperseded(by: known, now: now) else { continue }
            unread.removeAll { !$0.confirmed && $0.identity == identity }
            unread.insert(alert, at: 0)
        }
        if firstFetch == nil { firstFetch = now }
        seen = seen.filter { $0.value >= now - 90 * Self.day }
        return unread.filter { !previous.contains($0.key) }
    }
}
