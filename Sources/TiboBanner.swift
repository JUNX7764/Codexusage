import AppKit

/// Kept outside the scrolling stack so a restored reading position never hides an unread alert.
final class TiboBanner: NSView {
    private static let ink = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return PanelVisuals.rgb(dark ? 0x86C5FF : 0x075EB9)
    }
    private let alert: TiboAlert
    private weak var center: TiboAlertCenter?

    init(alert: TiboAlert, center: TiboAlertCenter) {
        self.alert = alert
        self.center = center
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = PanelVisuals.cardCornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        let root = PanelUI.stack(spacing: 2)
        let top = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        top.addArrangedSubview(PanelUI.symbol("bell.fill", size: 13, color: Self.ink))
        top.addArrangedSubview(PanelUI.label(alert.title, size: 12, weight: .semibold, wrapping: false))
        let badge = PanelUI.label("新", size: 10, weight: .semibold, color: .white, wrapping: false)
        badge.wantsLayer = true
        badge.layer?.backgroundColor = PanelVisuals.rgb(0x146CCC).cgColor
        badge.layer?.cornerRadius = 5
        badge.layer?.masksToBounds = true
        badge.alignment = .center
        badge.widthAnchor.constraint(equalToConstant: 20).isActive = true
        top.addArrangedSubview(badge)
        top.addArrangedSubview(PanelUI.spacer())
        let view = NSButton(title: "查看", target: self, action: #selector(viewAlert))
        view.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        view.imagePosition = .imageTrailing
        view.attributedTitle = NSAttributedString(string: "查看", attributes: [
            .foregroundColor: Self.ink, .font: NSFont.systemFont(ofSize: 11, weight: .medium)])
        view.contentTintColor = Self.ink
        view.setAccessibilityLabel("查看\(alert.title)，\(alert.detail)")
        view.identifier = .init("tibo.view")
        view.widthAnchor.constraint(equalToConstant: 41).isActive = true
        let close = NSButton(title: "", target: self, action: #selector(dismissAlert))
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭提醒")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        close.imagePosition = .imageOnly
        close.contentTintColor = .secondaryLabelColor
        close.identifier = .init("tibo.dismiss")
        close.toolTip = "关闭这条提醒并标为已读"
        close.setAccessibilityLabel("关闭这条提醒并标为已读")
        close.widthAnchor.constraint(equalToConstant: 22).isActive = true
        for button in [view, close] {
            button.isBordered = false
            button.translatesAutoresizingMaskIntoConstraints = false
            button.heightAnchor.constraint(equalToConstant: 22).isActive = true
            top.addArrangedSubview(button)
        }
        PanelUI.addFullWidth(top, to: root)
        let detail = PanelUI.label(alert.detail, size: 12, weight: .medium)
        PanelUI.addFullWidth(detail, to: root)
        addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            root.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            root.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9)
        ])
    }

    @objc private func viewAlert() { center?.view(alert.key) }
    @objc private func dismissAlert() { center?.dismiss(alert.key) }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = PanelVisuals.rgb(dark ? 0x1D3858 : 0xE2F0FF, alpha: 0.96).cgColor
        layer?.borderColor = PanelVisuals.rgb(dark ? 0x6DB6FF : 0x1A77CC, alpha: 0.29).cgColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    required init?(coder: NSCoder) { nil }
}
