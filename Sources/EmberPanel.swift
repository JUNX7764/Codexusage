import AppKit

/// 预览包从 Finder、命令行或重启后都只走假数据，不依赖启动参数或文件名。
enum PanelPreview {
    #if EMBER_PREVIEW
    static let emberApp = true
    #else
    static let emberApp = false
    #endif
    static let emberSample: Bool = {
        let args = CommandLine.arguments
        // 独立预览包平时展示双账号样例。专项回归需要各自的过期账号和菜单行夹具。
        if args.contains("--visual-preview-account-switcher-test") || args.contains("--visual-preview-quota-accounts-test") {
            return false
        }
        return emberApp || args.contains("--visual-preview-ember-sample") || args.contains("--visual-preview-ember-test")
    }()
    static let historyDate = emberSample ? TiboPreview.sessionStart : QuotaCyclePreviewFixture.now
    static let active = TiboPreview.demo || emberApp || CommandLine.arguments.contains { $0.hasPrefix("--visual-preview") }
    static let simulatesPanelEvents = CommandLine.arguments.contains("--visual-preview-events")
        || CommandLine.arguments.contains("--visual-preview-hover-test")
}

enum EmberPalette {
    static let inset: CGFloat = 21
    static let top = PanelVisuals.rgb(0x201F24)
    static let caption = PanelVisuals.rgb(0xEFE9E5)
    static let muted = PanelVisuals.rgb(0xDBD4CF)
    static let gold = PanelVisuals.rgb(0xFFD2A4)
    static let warning = PanelVisuals.rgb(0xFFAE88)
    static let surplus = PanelVisuals.rgb(0xA1CCDE)
    static let ink = NSColor(name: nil) { appearance in
        PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0xFFCA9E : 0x904419)
    }
    static let success = NSColor(name: nil) { appearance in
        PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0x94DAB9 : 0x226847)
    }
    static let error = NSColor(name: nil) { appearance in
        PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0xFFA892 : 0x9F321C)
    }
    static let secondary = NSColor(name: nil) { appearance in
        PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0xBDBBC0 : 0x645F60)
    }
    static let paper = NSColor(name: nil) { appearance in
        PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0x232225 : 0xFFFDFA)
    }
}

extension UsagePanelModel.Quota {
    var emberTitle: String { title.replacingOccurrences(of: "窗口", with: "") }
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

/// 暖光账号标签只使用传入的展示模型。悬停已隐去邮箱时，不回读账号存储。
struct EmberAccountTab {
    let source: AccountSource
    let name: String
    let plan: String?
    let subtitle: String
    let current: Bool
    let remaining: Int?
    let accessibility: String

    private typealias Account = UsagePanelModel.QuotaAccount

    /// 在完整账号列表中消歧，切换当前账号或改变可见的三个位置时，名称保持一致。
    private static func names(for accounts: [Account]) -> [String] {
        let candidates = accounts.map { account -> [String] in
            let parts = account.title.components(separatedBy: " · ")
            let email = parts[0].split(separator: "@")
            guard email.count == 2 else { return [] }
            let local = email[0], host = email[1].lowercased()
            var short = ""
            if local.count > 5 { short = local.prefix(3) + "••" + local.suffix(2) }
            else if local.count > 2 { short = local.prefix(1) + "••" + local.suffix(1) }
            // 同名不同邮箱先看域名。相同邮箱的不同工作区复用账号菜单已显示的尾号。
            let workspace = parts.count == 2 ? "••" + parts[1].suffix(4) : ""
            let alternate = local.count > 5 ? local.prefix(2) + "••" + local.suffix(3) : ""
            // 三列先尝试短域名，只有末尾不同（例如 .org 和 .net）时仍保留后缀。
            let provider = accounts.count >= 3 ? "@" + host.prefix { $0 != "." } : ""
            return [short, provider, "@" + host, workspace, alternate]
        }
        // 每一轮只比较仍未区分的账号，避免其他账号占用可用的域名。
        var resolved = [String?](repeating: nil, count: accounts.count)
        for column in 0..<(candidates.lazy.map(\.count).max() ?? 0) {
            let pending = candidates.indices.filter { resolved[$0] == nil && candidates[$0].indices.contains(column) }
            let groups = Dictionary(grouping: pending) { candidates[$0][column].lowercased() }
            for (key, indices) in groups where !key.isEmpty && indices.count == 1 {
                let index = indices[0]
                resolved[index] = candidates[index][column]
            }
        }
        let managed = accounts.indices.filter { accounts[$0].source != .cli }
        for (rank, index) in managed.enumerated() where resolved[index] == nil {
            resolved[index] = managed.count == 1 ? "应用内" : "应用内 \(rank + 1)"
        }
        return resolved.map { $0 ?? "Codex" }
    }

    private static func summary(_ account: Account) -> (text: String, ring: Int?) {
        if let status = account.statusText { return (status, nil) }
        // 只看窗口类型，不按数组下标或套餐猜测。旧值、缺失和真实的 0% 分开处理。
        let live = account.quotas.filter { $0.liveRemaining != nil }
        let five = live.first { $0.kind == .fiveHour }?.remaining
        let week = live.first { $0.kind == .sevenDay }?.remaining
        if five != nil || week != nil {
            func percent(_ value: Int?) -> String { value.map { "\($0)%" } ?? "—" }
            let low = [five, week].compactMap { $0 }.min()
            let ring = RemainingColorTier(remaining: low) == .red ? low : five ?? week
            return ("5H \(percent(five)) · 7D \(percent(week))", ring)
        }
        if let other = live.first(where: { $0.kind == nil }), let value = other.remaining {
            let period = other.emberTitle.replacingOccurrences(of: " 天", with: "D")
                .replacingOccurrences(of: " 小时", with: "H")
            return ("\(period) \(value)%", value)
        }
        return ("额度待更新", nil)
    }

    static func make(_ accounts: [UsagePanelModel.QuotaAccount], plan: String?) -> [Self] {
        guard accounts.count > 1 else { return [] }
        var indices = Array(accounts.indices.prefix(3))
        if let active = accounts.firstIndex(where: \.isCurrent), active >= indices.count {
            indices[indices.count - 1] = active
        }
        let names = names(for: accounts)
        return indices.map { index in
            let account = accounts[index]
            let subscription = SubscriptionBadge.resolve(account.isCurrent ? plan : account.plan).knownTitle
            let usage = summary(account)
            let action = account.isCurrent ? "当前账号" : "切换账号"
            let identity = account.title.contains("@") ? account.title : names[index]
            let spoken = [identity, action, subscription, usage.text, account.cardsText]
                .compactMap { $0 }.joined(separator: "，")
            return Self(source: account.source, name: names[index], plan: subscription, subtitle: usage.text,
                        current: account.isCurrent, remaining: usage.ring, accessibility: spoken)
        }
    }
}

/// 只填充顶部下拉露出的区域，不占文档高度或接管账号条的点击。
final class EmberPullBackground: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = EmberPalette.top.cgColor
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 冠部固定在滚动内容上方，底色与额度区上缘一致。
final class EmberCrown: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard !PanelMotion.contrast else { return }
        NSGradient(starting: EmberPalette.top, ending: PanelVisuals.rgb(0x1C1E25))?
            .draw(in: bounds, angle: 90)
        NSColor.white.withAlphaComponent(0.08).setFill()
        CGRect(x: 0, y: bounds.maxY - 0.5, width: bounds.width, height: 0.5).fill()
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
        if !showTabs, let plan = SubscriptionBadge.resolve(model.plan).knownTitle {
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
    private let lens = CAGradientLayer()
    private let rim = CAGradientLayer()
    private var selectedContent: NSStackView?
    private var selectedRing: NSView?
    private var selectedIndex: Int? { tabs.firstIndex(where: \.current) }
    var lensPosition: CGFloat { PanelMotion.shown(lens, key: "choice") { $0.position.x } }
    var isSliding: Bool { lens.animation(forKey: "panel.choice") != nil }

    init(tabs: [EmberAccountTab], width: CGFloat, select: @escaping (AccountSource) -> Void) {
        self.tabs = tabs
        self.select = select
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        lens.cornerRadius = 10
        lens.cornerCurve = .continuous
        lens.startPoint = CGPoint(x: 0, y: 1)
        lens.endPoint = CGPoint(x: 1, y: 0)
        if PanelMotion.opaque || PanelMotion.contrast {
            lens.colors = [PanelVisuals.rgb(0x534339).cgColor, PanelVisuals.rgb(0x403534).cgColor]
        } else {
            lens.colors = [PanelVisuals.rgb(0xFFDFBA, alpha: 0.145).cgColor,
                           PanelVisuals.rgb(0xFFC283, alpha: 0.108).cgColor]
        }
        lens.borderWidth = PanelMotion.contrast ? 1.25 : 0.65
        lens.borderColor = EmberPalette.gold.withAlphaComponent(PanelMotion.contrast ? 1 : 0.27).cgColor
        rim.startPoint = CGPoint(x: 0, y: 0.5)
        rim.endPoint = CGPoint(x: 1, y: 0.5)
        rim.colors = [0.0, 0.8, 1.0, 0.8, 0.0].map { EmberPalette.gold.withAlphaComponent($0).cgColor }
        lens.addSublayer(rim)
        layer?.addSublayer(lens)
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 0)
        row.distribution = .fillEqually
        addSubview(row)
        PanelUI.pin(row, to: self)
        let dense = tabs.count == 3
        let cellWidth = (width - EmberPalette.inset * 2) / CGFloat(tabs.count)
        let showRing = cellWidth >= 138
        let ringSize: CGFloat = 24
        let gap: CGFloat = 5
        let availableText = floor(cellWidth - (showRing ? ringSize + gap : 0) - 5)
        for (index, tab) in tabs.enumerated() {
            let button = PanelActionButton(frame: .zero)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.title = ""
            button.isBordered = false
            button.setButtonType(.momentaryChange)
            (button.cell as? NSButtonCell)?.highlightsBy = []
            button.style = .darkHeader
            button.wantsLayer = true
            button.layer?.cornerRadius = 10
            button.capturesContentClicks = true
            button.pointingHandCursor = true
            button.identifier = .init("quota-account-\(tab.source.encoded)")
            button.tag = index
            button.setAccessibilityLabel(tab.accessibility)
            button.setAccessibilityValue(tab.current ? "已选择" : "未选择")
            button.target = self
            button.action = #selector(switchTab(_:))
            let text = PanelUI.stack(alignment: showRing ? .leading : .centerX, spacing: 1)
            text.widthAnchor.constraint(equalToConstant: availableText).isActive = true
            let heading = PanelUI.stack(orientation: .horizontal, alignment: .firstBaseline, spacing: 5)
            // 默认的 gravityAreas 会在尾部留下可变空白，账号与套餐需要作为一组对齐。
            heading.distribution = .fill
            let nameSize: CGFloat = dense ? 12 : 13
            let name = PanelUI.label(tab.name, size: nameSize, weight: .semibold, color: .white, wrapping: false)
            name.identifier = .init("ember.account.name")
            name.cell?.lineBreakMode = .byTruncatingMiddle
            name.allowsExpansionToolTips = true
            heading.addArrangedSubview(name)
            if let plan = tab.plan {
                let badge = PanelUI.label(plan.hasPrefix("Business ") ? "Business" : plan,
                    size: dense ? 10 : 11, weight: .medium,
                    color: tab.current ? EmberPalette.gold : EmberPalette.muted, wrapping: false)
                badge.identifier = .init("ember.account.plan")
                badge.setContentCompressionResistancePriority(.required, for: .horizontal)
                heading.addArrangedSubview(badge)
                if name.intrinsicContentSize.width + heading.spacing + badge.intrinsicContentSize.width > availableText - 1 {
                    name.font = NSFont.systemFont(ofSize: dense ? 11 : 12, weight: .semibold, width: .condensed)
                }
            }
            text.addArrangedSubview(heading)
            heading.widthAnchor.constraint(lessThanOrEqualTo: text.widthAnchor).isActive = true
            // 固定两行结构，三账号和两端都是 100% 时仍保留两个周期。
            let size: CGFloat = !dense && availableText < 109 ? 10.5 : 11
            let subtitle = PanelUI.label(tab.subtitle, size: size, weight: .medium,
                                         color: tab.current ? EmberPalette.gold : .white, wrapping: false)
            subtitle.identifier = .init("ember.account.subtitle")
            subtitle.allowsExpansionToolTips = true
            if dense || subtitle.intrinsicContentSize.width > availableText {
                subtitle.font = NSFont.systemFont(ofSize: size, weight: .medium, width: .condensed)
            }
            if !showRing { subtitle.alignment = .center }
            PanelUI.addFullWidth(subtitle, to: text)
            let content = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: gap)
            if showRing {
                let ring = EmberAccountRing(tab, size: ringSize)
                content.addArrangedSubview(ring)
                if tab.current { selectedRing = ring }
            }
            if tab.current { selectedContent = text }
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
    override func layout() {
        super.layout()
        guard let index = selectedIndex else { lens.isHidden = true; return }
        let width = bounds.width / CGFloat(tabs.count)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lens.frame = NSRect(x: CGFloat(index) * width, y: 3, width: width, height: max(0, bounds.height - 4))
        rim.frame = CGRect(x: 12, y: 0, width: max(0, width - 24), height: 1.5)
        CATransaction.commit()
    }

    func slide(from old: EmberAccountBar, switching: Bool) {
        guard PanelMotion.enabled, selectedIndex != nil, old.selectedIndex != nil,
              old.tabs.count == tabs.count, switching || old.isSliding else { return }
        layoutSubtreeIfNeeded()
        let x = old.lensPosition
        if abs(x - lens.position.x) > 0.5 {
            PanelMotion.settle(lens, "position.x", from: x, to: lens.position.x, limit: 2.5, key: "choice")
        }
        if switching {
            PanelMotion.animate(rim, "transform.scale.x", from: 0.12, to: 1,
                                duration: PanelMotion.glow, key: "rim")
            if let selectedRing { PanelMotion.press(selectedRing) }
            if let selectedContent { PanelMotion.enter(selectedContent, down: 2) }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let edge = NSColor.white.withAlphaComponent(PanelMotion.contrast ? 0.55 : 0.13)
        NSGradient(colors: [edge.withAlphaComponent(0), edge, edge, edge.withAlphaComponent(0)])?
            .draw(in: NSRect(x: 0, y: 0, width: bounds.width, height: 1), angle: 0)
    }
}
