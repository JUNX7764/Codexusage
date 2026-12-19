import Foundation

enum TiboPreview {
    // An isolated preview bundle must stay offline when reopened from Finder or a notification.
    static let demo = Bundle.main.bundleIdentifier == "com.local.codex-usage.tibo-preview"
    static let multiple = demo || CommandLine.arguments.contains { $0.hasPrefix("--visual-preview-tibo-multi") }
    static let sessionStart = Date()
    static let enabled = demo || CommandLine.arguments.contains { $0.hasPrefix("--visual-preview-tibo") }

    static func usage(isPro: Bool) -> OfficialUsageSnapshot {
        let pattern = [10, 14, 22, 7, 28, 34, 17, 8, 25, 13, 19, 30, 20, 15]
        var days: [String: Double] = [:]
        // 模拟 Pro 账号今日读数尚未返回。Plus 账号展示可比较的完整数据。
        for offset in (isPro ? 1 : 0)..<30 {
            guard let date = Calendar.current.date(byAdding: .day, value: -offset, to: sessionStart) else { continue }
            let value = pattern[(offset + (isPro ? 0 : 5)) % pattern.count]
            days[LocalScanDay.key(date)] = Double(value) * (isPro ? 1_000_000 : 420_000)
        }
        return OfficialUsageSnapshot(lifetime: isPro ? 1_520_000_000 : 638_000_000, days: days, fetchedAt: sessionStart)
    }

    static func announcement(now: Date) -> TiboEvent {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let tomorrow = calendar.startOfDay(for: now).addingTimeInterval(86_400)
        let parts = calendar.dateComponents([.month, .day], from: tomorrow)
        return TiboEvent(id: "demo-reset", type: "direct_reset", status: "announced",
            title: "Codex 额度重置预告", estimateLabel: "北京时间 \(parts.month!)月\(parts.day!)日 02:00–08:00",
            estimateFrom: tomorrow + 7_200, estimateThrough: tomorrow + 28_800,
            presentationStatus: nil, occurredAt: now, link: "")
    }
}
