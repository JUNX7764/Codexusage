import Foundation

enum TiboPreview {
    // An isolated preview bundle must stay offline when reopened from Finder or a notification.
    static let demo = Bundle.main.bundleIdentifier == "com.local.codex-usage.tibo-preview"
    static let enabled = demo || CommandLine.arguments.contains { $0.hasPrefix("--visual-preview-tibo") }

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
