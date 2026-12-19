import AppKit

/// 预览包从 Finder、命令行或重启后都只走假数据，不依赖启动参数或文件名。
enum PanelPreview {
    #if EMBER_PREVIEW
    static let emberApp = true
    #else
    static let emberApp = false
    #endif
    static let emberSample = emberApp || CommandLine.arguments.contains("--visual-preview-ember-sample")
        || CommandLine.arguments.contains("--visual-preview-ember-test")
    static let historyDate = emberSample ? TiboPreview.sessionStart : QuotaCyclePreviewFixture.now
    static let active = TiboPreview.demo || emberApp || CommandLine.arguments.contains { $0.hasPrefix("--visual-preview") }
}

enum EmberPalette {
    static let inset: CGFloat = 21
    static let top = PanelVisuals.rgb(0x1D1F28)
    static let caption = PanelVisuals.rgb(0xEFE9E5)
    static let muted = PanelVisuals.rgb(0xDBD4CF)
    static let gold = PanelVisuals.rgb(0xFFD2A4)
    static let warning = PanelVisuals.rgb(0xFFAE88)
    static let surplus = PanelVisuals.rgb(0xA1CCDE)
    static let ink = NSColor(name: nil) { appearance in
        PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0xFFCA9E : 0x904419)
    }
    static let secondary = NSColor(name: nil) { appearance in
        PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0xBDBBC0 : 0x645F60)
    }
    static let paper = NSColor(name: nil) { appearance in
        PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0x201F23 : 0xFEFDFC)
    }
}

extension UsagePanelModel.Quota {
    var emberTitle: String { title.replacingOccurrences(of: "窗口", with: "") }
    var emberValue: Int? {
        guard resetPresentation?.phase != .elapsed, let remaining, (0...100).contains(remaining) else { return nil }
        return remaining
    }
    var emberLiveValue: Int? {
        notices.contains { $0.level != .info } ? nil : emberValue
    }
    var emberReset: String {
        let raw = resetPresentation?.text ?? resetText
        if resetPresentation?.phase == .approaching {
            let parts = raw.components(separatedBy: " · ")
            if parts.count == 2, let time = parts[1].split(separator: " ").last {
                return parts[0].replacingOccurrences(of: "分钟", with: "分") + " · " + time
            }
        }
        return raw
    }
}

/// 不从额度数量推断套餐。缩写重复、缺邮箱、已脱敏时，使用完整列表里的编号。
struct EmberAccountTab {
    let source: AccountSource
    let name: String
    let subtitle: String
    let current: Bool
    let remaining: Int?
    let accessibility: String

    static func make(_ accounts: [UsagePanelModel.QuotaAccount], plan: String?) -> [Self] {
        guard accounts.count > 1 else { return [] }
        var indices = Array(accounts.indices.prefix(3))
        if let active = accounts.firstIndex(where: \.isCurrent), active >= indices.count {
            indices[indices.count - 1] = active
        }
        let names = accounts.map { item -> String in
            guard let at = item.title.firstIndex(of: "@") else { return "" }
            let text = item.title.prefix(upTo: at)
            if text.count > 5 { return text.prefix(3) + "••" + text.suffix(2) }
            if text.count > 2 { return text.prefix(1) + "••" + text.suffix(1) }
            return ""
        }
        let counts = Dictionary(grouping: names, by: { $0.lowercased() })
        return indices.map { index in
            let account = accounts[index]
            let short = names[index]
            let name = short.isEmpty || counts[short.lowercased()]?.count != 1 ? "账号 \(index + 1)" : short
            let quotas = account.quotas.filter { $0.emberLiveValue != nil }
            let selected = quotas.filter { RemainingColorTier(remaining: $0.emberLiveValue) == .red }
                .min { ($0.emberLiveValue ?? 100) < ($1.emberLiveValue ?? 100) } ?? quotas.first
            let remaining = account.statusText == nil ? selected?.emberLiveValue : nil
            let subtitle: String
            if let selected, let remaining {
                let period = selected.emberTitle.replacingOccurrences(of: " 小时", with: "h")
                    .replacingOccurrences(of: " 天", with: "d")
                let badge = SubscriptionBadge.resolve(account.isCurrent ? plan : account.plan).title
                let prefix = badge == "Unknown" || badge.count > 7 ? "" : badge + " · "
                subtitle = prefix + period + " \(remaining)%"
            } else {
                subtitle = account.statusText ?? "额度待更新"
            }
            let action = account.isCurrent ? "当前账号" : "切换账号"
            return Self(source: account.source, name: name, subtitle: subtitle, current: account.isCurrent,
                        remaining: remaining, accessibility: [account.title, action, subtitle, account.cardsText].joined(separator: "，"))
        }
    }
}

final class EmberHeader: NSView {
    init(model: UsagePanelModel, version: NSButton, target: AnyObject, settings: Selector, accounts: Selector,
         showTabs: Bool) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let bar = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 5)
        addSubview(bar)
        PanelUI.pin(bar, to: self)

        func icon(_ name: String, label: String, role: String, action: Selector) -> PanelActionButton {
            let button = PanelActionButton(frame: .zero)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.style = .darkHeader
            button.wantsLayer = true
            button.layer?.cornerRadius = 12
            button.isBordered = false
            button.target = target
            button.action = action
            button.identifier = .init("CodexRole.header." + role)
            button.title = ""
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
            button.imagePosition = .imageOnly
            button.contentTintColor = .white
            button.pointingHandCursor = true
            button.heightAnchor.constraint(equalToConstant: 26).isActive = true
            button.widthAnchor.constraint(equalToConstant: 26).isActive = true
            return button
        }
        let titles = PanelUI.stack(spacing: 2)
        let name = PanelUI.stack(orientation: .horizontal, alignment: .firstBaseline, spacing: 6)
        let title = PanelPreview.emberApp ? "Codex 预览" : (TiboPreview.demo ? "Codex 模拟" : "CodexUsage")
        let brand = PanelUI.label(title, size: 17.5, weight: .semibold,
                                  color: .white, wrapping: false)
        brand.setContentCompressionResistancePriority(.required, for: .horizontal)
        name.addArrangedSubview(brand)
        let plan = SubscriptionBadge.resolve(model.plan).title
        if !showTabs, plan != "Unknown" {
            let badge = PanelUI.label("· " + plan, size: 12, weight: .medium,
                                      color: EmberPalette.gold, wrapping: false)
            badge.allowsExpansionToolTips = true
            name.addArrangedSubview(badge)
        }
        name.addArrangedSubview(PanelUI.spacer())
        PanelUI.addFullWidth(name, to: titles)
        if !showTabs {
            let email = PanelUI.label(model.email ?? "选择账号", size: 11, color: EmberPalette.muted, wrapping: false)
            email.cell?.lineBreakMode = .byTruncatingMiddle
            email.allowsExpansionToolTips = true
            PanelUI.addFullWidth(email, to: titles)
        }
        let account = icon("person.2", label: "切换账号", role: "account", action: accounts)
        account.setAccessibilityValue(model.email)
        account.setAccessibilityHelp("查看全部账号的额度、添加或移除账号")
        titles.setContentHuggingPriority(.init(1), for: .horizontal)
        titles.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.addArrangedSubview(titles)
        bar.addArrangedSubview(account)
        bar.addArrangedSubview(version)
        let gear = icon("gearshape", label: "面板设置", role: "settings", action: settings)
        bar.addArrangedSubview(gear)
        gear.trailingAnchor.constraint(equalTo: bar.trailingAnchor).isActive = true
    }
    required init?(coder: NSCoder) { nil }
}

private final class EmberAccountRing: NSView {
    let tab: EmberAccountTab
    init(_ tab: EmberAccountTab, size: CGFloat) {
        self.tab = tab
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        let icon = PanelUI.symbol("person", size: size * 0.42, color: tab.current ? EmberPalette.gold : .white)
        addSubview(icon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size), heightAnchor.constraint(equalToConstant: size),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        ring.lineWidth = 1.5
        NSColor.white.withAlphaComponent(0.23).setStroke()
        ring.stroke()
        guard let value = tab.remaining, value > 0 else { return }
        let path = NSBezierPath()
        path.appendArc(withCenter: NSPoint(x: bounds.midX, y: bounds.midY), radius: bounds.width / 2 - 1,
                       startAngle: 90, endAngle: 90 - 3.6 * CGFloat(value), clockwise: true)
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        let tint = RemainingColorTier(remaining: value) == .red ? EmberPalette.warning :
            tab.current ? EmberPalette.gold : EmberPalette.muted
        tint.setStroke()
        path.stroke()
    }
}

final class EmberAccountBar: NSView {
    let tabs: [EmberAccountTab]
    private let select: (AccountSource) -> Void

    init(tabs: [EmberAccountTab], width: CGFloat, select: @escaping (AccountSource) -> Void) {
        self.tabs = tabs
        self.select = select
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 0)
        row.distribution = .fillEqually
        addSubview(row)
        PanelUI.pin(row, to: self)
        let dense = tabs.count == 3
        let showRing = !dense || width >= 370
        let cellWidth = (width - EmberPalette.inset * 2) / CGFloat(tabs.count)
        let availableText = floor(cellWidth - (showRing ? (dense ? 28 : 35) : 0) - 5)
        for (index, tab) in tabs.enumerated() {
            let button = PanelActionButton(frame: .zero)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.title = ""
            button.isBordered = false
            button.setButtonType(.momentaryChange)
            (button.cell as? NSButtonCell)?.highlightsBy = []
            button.style = .darkHeader
            button.wantsLayer = true
            button.layer?.cornerRadius = 5
            button.capturesContentClicks = true
            button.pointingHandCursor = true
            button.identifier = .init("quota-account-\(tab.source.encoded)")
            button.tag = index
            button.setAccessibilityLabel(tab.accessibility)
            button.setAccessibilityValue(tab.current ? "已选择" : "未选择")
            button.target = self
            button.action = #selector(switchTab(_:))
            let text = PanelUI.stack(spacing: 1)
            // 名称和状态都显式设色，避免 AppKit 跟随系统浅色外观把账号画成黑色。
            let name = PanelUI.label(tab.name, size: dense ? 12 : 13, weight: .semibold, color: .white, wrapping: false)
            name.identifier = .init("ember.account.name")
            name.cell?.lineBreakMode = .byTruncatingMiddle
            let subtitle = PanelUI.label(tab.subtitle, size: dense ? 10.5 : 11, color: tab.current ? EmberPalette.gold : .white,
                                         wrapping: false, monospacedDigits: true)
            subtitle.identifier = .init("ember.account.subtitle")
            subtitle.allowsExpansionToolTips = true
            // 两行共用较长一行的宽度。窄屏优先完整显示窗口和余量，完整套餐仍可由旁白读出。
            if subtitle.intrinsicContentSize.width > availableText, tab.remaining != nil,
               let amount = tab.subtitle.components(separatedBy: " · ").last {
                subtitle.stringValue = amount
            }
            let measured = max(name.intrinsicContentSize.width, subtitle.intrinsicContentSize.width)
            let textWidth = showRing ? min(ceil(measured) + 4, availableText) : availableText
            text.widthAnchor.constraint(equalToConstant: max(0, textWidth)).isActive = true
            PanelUI.addFullWidth(name, to: text)
            PanelUI.addFullWidth(subtitle, to: text)
            let content = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: dense ? 5 : 8)
            if showRing {
                content.addArrangedSubview(EmberAccountRing(tab, size: dense ? 23 : 27))
            } else {
                name.alignment = .center
                subtitle.alignment = .center
            }
            content.addArrangedSubview(text)
            button.addSubview(content)
            NSLayoutConstraint.activate([
                button.heightAnchor.constraint(equalToConstant: 46),
                content.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: -1),
                content.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                content.widthAnchor.constraint(lessThanOrEqualTo: button.widthAnchor, constant: -4)
            ])
            row.addArrangedSubview(button)
        }
    }
    @objc private func switchTab(_ sender: NSButton) {
        guard tabs.indices.contains(sender.tag), !tabs[sender.tag].current else { return }
        select(tabs[sender.tag].source)
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard !tabs.isEmpty else { return }
        NSColor.white.withAlphaComponent(0.16).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        guard let index = tabs.firstIndex(where: \.current) else { return }
        let width = bounds.width / CGFloat(tabs.count)
        EmberPalette.gold.setFill()
        NSBezierPath(roundedRect: NSRect(x: CGFloat(index) * width, y: 0, width: width, height: 2),
                     xRadius: 1, yRadius: 1).fill()
    }
}
