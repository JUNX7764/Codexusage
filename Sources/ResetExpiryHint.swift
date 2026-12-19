import AppKit

struct ResetExpiryHint: Equatable {
    static let threshold: TimeInterval = 72 * 3600
    static let urgentThreshold: TimeInterval = 24 * 3600
    let urgent: Bool
    let countdown: String

    init?(remaining: TimeInterval) {
        guard remaining > 0, remaining <= Self.threshold else { return nil }
        urgent = remaining <= Self.urgentThreshold
        // 小时向上取整，临近到期改用分钟。右侧始终保留准确的本地截止时间。
        if remaining < 3600 {
            countdown = "\(Int(ceil(remaining / 60))) 分钟内到期"
        } else {
            countdown = "\(Int(ceil(remaining / 3600))) 小时内到期"
        }
    }
}

final class ResetExpiryStrip: NSStackView {
    private let tint: NSColor

    init(hint: ResetExpiryHint, time: String, multiple: Bool) {
        tint = hint.urgent ? RemainingColorTier.red.color() : PanelAccent.codex.color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("reset-expiry")
        orientation = .horizontal
        alignment = .centerY
        spacing = 5
        edgeInsets = NSEdgeInsets(top: 0, left: 7, bottom: 0, right: 7)
        heightAnchor.constraint(equalToConstant: 28).isActive = true
        addArrangedSubview(PanelUI.symbol(hint.urgent ? "exclamationmark.triangle.fill" : "clock.fill",
                                          size: 12, color: tint))
        let prefix = multiple ? "最早 " : "1 张将在 "
        let message = prefix + hint.countdown
        addArrangedSubview(PanelUI.label(message, size: 12, weight: .semibold,
                                         color: tint, wrapping: false, monospacedDigits: true))
        addArrangedSubview(PanelUI.spacer())
        let date = PanelUI.label(time, size: 11, weight: .medium, wrapping: false, monospacedDigits: true)
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        date.setAccessibilityLabel("最早到期时间，\(time)")
        addArrangedSubview(date)
        toolTip = "最早一张可用重置卡将于\(time)到期（本地时间）"
    }

    override func draw(_ dirtyRect: NSRect) {
        tint.withAlphaComponent(0.11).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        super.draw(dirtyRect)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
