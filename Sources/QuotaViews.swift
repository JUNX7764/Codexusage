import AppKit

/// Only explicit plan names are classified; quota values never identify a subscription.
struct SubscriptionBadge {
    let title: String
    let rgb: UInt32
    private static let unknown = SubscriptionBadge(title: "Unknown", rgb: 0x9CA3AF)
    var knownTitle: String? { title == Self.unknown.title ? nil : title }

    static func resolve(_ raw: String?, apiKey: Bool = false) -> SubscriptionBadge {
        if apiKey { return SubscriptionBadge(title: "API Key", rgb: 0x64748B) }
        let key = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        switch key {
        case "api key", "apikey": return .init(title: "API Key", rgb: 0x64748B)
        case "free": return .init(title: "Free", rgb: 0x949BA6)
        case "go": return .init(title: "Go", rgb: 0x16A6A1)
        case "plus": return .init(title: "Plus", rgb: 0x2887E8)
        case "pro 100": return .init(title: "Pro 100", rgb: 0x8B5CF6)
        case "pro 200": return .init(title: "Pro 200", rgb: 0xE2A23A)
        case "pro 500": return .init(title: "Pro 500", rgb: 0xE46B45)
        case "pro", "prolite", "pro 5x", "pro 20x", "pro5x", "pro20x":
            return .init(title: "Pro", rgb: 0x8B5CF6)
        case "business standard": return .init(title: "Business Standard", rgb: 0x3976B9)
        case "business premium": return .init(title: "Business Premium", rgb: 0x256F78)
        case "enterprise": return .init(title: "Enterprise", rgb: 0x38465F)
        case "edu": return .init(title: "Edu", rgb: 0x578E68)
        default: return unknown
        }
    }

    var color: NSColor { PanelVisuals.rgb(rgb) }
}

/// 套餐徽标：layer 背景随当前绘制外观解析（与 PanelCardView 同款），深浅色切换即时响应
final class PlanBadgeLabel: NSTextField {
    var planColor: NSColor = .secondaryLabelColor
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = planColor.withAlphaComponent(dark ? 0.22 : 0.14).cgColor
            textColor = planColor.blended(withFraction: dark ? 0.38 : 0.30,
                                          of: dark ? .white : .black) ?? planColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class PanelHeaderView: NSView {
    init(model: UsagePanelModel, settingsTarget: AnyObject? = nil, settingsAction: Selector? = nil,
         accountTarget: AnyObject? = nil, accountAction: Selector? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let account = PanelActionButton(frame: .zero)
        account.style = .plain
        account.target = accountTarget
        account.action = accountAction
        account.translatesAutoresizingMaskIntoConstraints = false
        account.wantsLayer = true
        account.layer?.cornerRadius = 8
        account.isBordered = false
        account.title = ""
        account.isEnabled = accountTarget != nil && accountAction != nil
        account.toolTip = "切换账号"
        account.identifier = NSUserInterfaceItemIdentifier("CodexRole.header.account")
        account.setAccessibilityLabel("切换账号")
        account.setAccessibilityValue(model.email)
        let identity = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 30),
            icon.heightAnchor.constraint(equalToConstant: 30)
        ])
        identity.addArrangedSubview(icon)
        let titles = PanelUI.stack(spacing: 2)
        titles.alignment = .leading
        let titleRow = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 7)
        let title = PanelUI.label(model.title, size: 15, weight: .semibold, wrapping: false)
        titleRow.addArrangedSubview(title)
        if let plan = model.plan, !plan.isEmpty {
            let subscription = SubscriptionBadge.resolve(plan)
            let badge = PlanBadgeLabel(wrappingLabelWithString: " " + subscription.title + " ")
            badge.planColor = .secondaryLabelColor
            badge.font = .systemFont(ofSize: 10, weight: .semibold)
            badge.maximumNumberOfLines = 1
            badge.cell?.lineBreakMode = .byTruncatingTail
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            badge.wantsLayer = true; badge.layer?.cornerRadius = 5
            badge.toolTip = plan; titleRow.addArrangedSubview(badge)
        }
        titleRow.addArrangedSubview(PanelUI.spacer())
        PanelUI.addFullWidth(titleRow, to: titles)
        let address = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
        let emailLabel = PanelUI.label(model.email ?? "切换账号", size: 11,
                                       color: .secondaryLabelColor, wrapping: false)
        emailLabel.cell?.lineBreakMode = .byTruncatingMiddle
        address.addArrangedSubview(emailLabel)
        address.addArrangedSubview(PanelUI.symbol("chevron.down", size: 9))
        address.addArrangedSubview(PanelUI.spacer())
        PanelUI.addFullWidth(address, to: titles)
        identity.addArrangedSubview(titles)
        account.addSubview(identity)
        PanelUI.pin(identity, to: account)
        account.capturesContentClicks = true
        row.addArrangedSubview(account)
        if let target = settingsTarget, let action = settingsAction {
            // ⚙ 设置按钮：PanelActionButton 直连 target/action（不经 performAction/menuItem），hover 有灰色衬底
            let gear = PanelActionButton(frame: .zero)
            gear.style = .plain
            gear.target = target
            gear.action = action
            gear.translatesAutoresizingMaskIntoConstraints = false
            gear.wantsLayer = true
            gear.layer?.cornerRadius = 12
            gear.isBordered = false
            gear.focusRingType = .exterior
            gear.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "面板设置")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
            gear.imagePosition = .imageOnly
            gear.contentTintColor = .secondaryLabelColor
            gear.toolTip = "面板设置"
            gear.identifier = NSUserInterfaceItemIdentifier("CodexRole.header.settings")
            gear.setAccessibilityLabel("面板设置")
            gear.widthAnchor.constraint(equalToConstant: 24).isActive = true
            gear.heightAnchor.constraint(equalToConstant: 24).isActive = true
            row.addArrangedSubview(gear)
            account.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -32).isActive = true
            gear.trailingAnchor.constraint(equalTo: row.trailingAnchor).isActive = true
        }
        addSubview(row)
        PanelUI.pin(row, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

enum UsageBarMetrics {
    static let height: CGFloat = 8
    static let cornerRadius = height / 2
}

final class QuotaProgressView: NSView {
    enum Style {
        case classic, emberPrimary, emberSecondary

        var trackHeight: CGFloat {
            switch self {
            case .classic: return UsageBarMetrics.height
            case .emberPrimary: return ExplorerQuotaBarMetrics.primaryHeight
            case .emberSecondary: return ExplorerQuotaBarMetrics.secondaryHeight
            }
        }
    }
    private typealias Metrics = ExplorerQuotaBarMetrics
    private let style: Style
    private var ember: Bool { style != .classic }
    private let dotDiameter: CGFloat
    private let remaining: Int?
    let comparison: QuotaOverview.Comparison?
    private let muted: Bool
    private let track = CALayer()
    private let fill = CAGradientLayer()
    private let sheen = CAGradientLayer()
    private let gap = CALayer()
    private let marker = CALayer()
    private let dots: [(base: CALayer, overlay: CALayer?)]
    private var hovered = false { didSet { reportInteraction() } }
    private var focused = false { didSet { reportInteraction() } }
    private(set) var showsComparison = false
    var onInteraction: ((Bool) -> Void)?

    // 整行负责折算和固定。只有指针进入主条画布才点亮标志。
    var onBarEnter: (() -> Void)?
    private var barTracking: NSTrackingArea?
    private var insideBar = false
    private func installBarTracking() {
        guard onBarEnter != nil, barTracking == nil, let window, !bounds.isEmpty else { return }
        // 后台刷新可能在指针下重建额度卡，原地停留不算再次移入。
        insideBar = bounds.intersection(visibleRect).contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        barTracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        guard !insideBar else { return }
        insideBar = true
        onBarEnter?()
    }
    override func mouseExited(with event: NSEvent) { insideBar = false }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { installBarTracking() }
        else if let barTracking {
            removeTrackingArea(barTracking)
            self.barTracking = nil
            insideBar = false
        }
    }

    init(model: UsagePanelModel.Quota, remaining: Int?, muted: Bool, style: Style = .classic) {
        self.style = style
        let diameter: CGFloat = style == .classic ? 3.2 : Metrics.dotDiameter
        dotDiameter = diameter
        self.remaining = remaining
        self.muted = muted
        dots = (1..<(model.kind?.divisions ?? 1)).map { _ in
            let dot = CALayer()
            dot.cornerRadius = diameter / 2
            dot.masksToBounds = true
            // 过期数据的填充和底轨都是灰色，沿用同一层圆点。
            let overlay = muted ? nil : CALayer()
            if let overlay {
                overlay.anchorPoint = CGPoint(x: 0, y: 0.5)
                dot.addSublayer(overlay)
            }
            return (dot, overlay)
        }
        comparison = muted ? nil : QuotaOverview.comparison(for: model)
        super.init(frame: .zero)
        if style == .emberPrimary { clipsToBounds = true }
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        focusRingType = .default
        track.cornerRadius = style.trackHeight / 2
        track.masksToBounds = true
        fill.cornerRadius = track.cornerRadius
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        fill.startPoint = CGPoint(x: 0, y: 0.5)
        fill.endPoint = CGPoint(x: 1, y: 0.5)
        fill.masksToBounds = true
        sheen.colors = [0.0, ember ? 0.94 : 0.55, 0.0].map { NSColor.white.withAlphaComponent($0).cgColor }
        sheen.startPoint = CGPoint(x: 0, y: 0.25)
        sheen.endPoint = CGPoint(x: 1, y: 0.75)
        sheen.opacity = 0
        fill.addSublayer(sheen)
        track.addSublayer(fill)
        dots.forEach { track.addSublayer($0.base) }
        layer?.addSublayer(track)
        gap.anchorPoint = CGPoint(x: 0, y: 0.5)
        gap.cornerRadius = 1
        gap.isHidden = true
        layer?.addSublayer(gap)
        marker.cornerRadius = 1
        layer?.addSublayer(marker)
        heightAnchor.constraint(equalToConstant: ember ? Metrics.canvasHeight : 16).isActive = true
        let remainingText = remaining.map { muted ? "上次剩余 \($0)%" : "剩余 \($0)%" } ?? "剩余额度未知"
        let hint = comparison.map { "匀速参考 \($0.reference)%" } ?? "匀速参考暂不可用"
        if !ember { toolTip = comparison?.detail == nil ? remainingText : model.allowanceHelp }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel([model.title, remainingText, hint, comparison?.detail].compactMap { $0 }.joined(separator: "，"))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { !ember && comparison != nil }

    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder, super.becomeFirstResponder() else { return false }
        focused = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focused = false
        return true
    }

    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 0, dy: 2) }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 6, yRadius: 6).fill()
    }

    func setRowHovered(_ value: Bool) { hovered = value }

    private func reportInteraction() {
        let next = comparison != nil && (hovered || focused)
        guard next != showsComparison else { return }
        showsComparison = next
        needsLayout = true
        if window != nil {
            if next && isIntroducing { PanelMotion.stop(in: layer) }
            layoutSubtreeIfNeeded()
            if next && !gap.isHidden {
                PanelMotion.animate(gap, "transform.scale.x", from: 0.04, to: 1,
                                    duration: PanelMotion.content, key: "gap")
            }
        }
        onInteraction?(next)
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if ember {
                let warning = RemainingColorTier(remaining: remaining) == .red
                let contrast = PanelMotion.contrast
                track.backgroundColor = NSColor.white.withAlphaComponent(contrast ? 0.34 : 0.21).cgColor
                let tint = muted ? EmberPalette.muted : warning ? EmberPalette.warning : EmberPalette.gold
                fill.backgroundColor = tint.cgColor
                if !muted && !contrast {
                    fill.colors = [PanelVisuals.rgb(warning ? 0xFF946F : 0xFFC383).cgColor,
                                   (warning ? tint : PanelVisuals.rgb(0xFFDAA8)).cgColor]
                } else { fill.colors = nil }
                marker.backgroundColor = NSColor.white.cgColor
                marker.borderColor = EmberPalette.top.cgColor
                gap.backgroundColor = ((comparison?.difference ?? 0) < 0 ? EmberPalette.warning : EmberPalette.gold).cgColor
                for dot in dots {
                    dot.base.backgroundColor = NSColor.white.withAlphaComponent(contrast ? 1 : 0.78).cgColor
                    dot.overlay?.backgroundColor = PanelVisuals.rgb(0x764122, alpha: contrast ? 1 : 0.86).cgColor
                }
                return
            }
            track.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
            let fillColor: NSColor = muted ? .tertiaryLabelColor : RemainingColorTier(remaining: remaining).color()
            fill.backgroundColor = fillColor.cgColor
            gap.backgroundColor = PanelAccent.codex.color.cgColor
            marker.backgroundColor = NSColor.labelColor.cgColor
            marker.borderColor = NSColor.windowBackgroundColor.cgColor

            guard !dots.isEmpty else { return }
            // 在灰色轨道上用深色点，在彩色填充上用浅色点。深色外观反转。
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let trackDot = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.35).cgColor
            let fillDot = (dark ? NSColor.black : NSColor.white).withAlphaComponent(0.55).cgColor
            for dot in dots {
                dot.base.backgroundColor = trackDot
                dot.overlay?.backgroundColor = fillDot
            }
        }
    }
    override func layout() {
        super.layout()
        installBarTracking()
        let value = CGFloat(max(0, min(100, remaining ?? 0))) / 100
        let height = style.trackHeight
        let barY = (bounds.height - height) / 2 + (ember ? 0 : 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.frame = backingAlignedRect(CGRect(x: 0, y: barY, width: bounds.width,
            height: height), options: .alignAllEdgesNearest)
        fill.frame = CGRect(x: 0, y: 0, width: track.bounds.width * value, height: track.bounds.height)
        sheen.bounds = CGRect(x: 0, y: 0, width: min(82, fill.bounds.width * 0.7), height: track.bounds.height)
        sheen.position = CGPoint(x: fill.bounds.width, y: fill.bounds.midY)
        marker.isHidden = comparison == nil || bounds.width <= 0
        gap.isHidden = true
        if let comparison, bounds.width > 0 {
            let reference = bounds.width * CGFloat(comparison.fraction)
            let width = min(ember ? Metrics.markerWidth : 4, bounds.width)
            let x = min(max(0, reference - width / 2), bounds.width - width)
            marker.borderWidth = ember ? Metrics.markerBorder : 1 / (window?.backingScaleFactor ?? 1)
            let markerHeight = ember ? Metrics.markerHeight : height + 4
            marker.frame = backingAlignedRect(CGRect(x: x, y: barY + (height - markerHeight) / 2,
                width: width, height: markerHeight), options: .alignAllEdgesNearest)
            if showsComparison && comparison.difference != 0 {
                let actual = bounds.width * value
                gap.frame = backingAlignedRect(CGRect(x: min(actual, reference), y: 0, width: abs(actual - reference),
                    height: ember ? Metrics.gapHeight : 2), options: .alignAllEdgesNearest)
                gap.isHidden = gap.bounds.width == 0
            }
        }
        if !dots.isEmpty { layoutDots() }
        CATransaction.commit()
    }

    var isTransitioning: Bool { fill.animation(forKey: "panel.balance") != nil }
    var isFlashing: Bool { fill.animation(forKey: "panel.reset") != nil }

    var isIntroducing: Bool { fill.animation(forKey: "panel.unveil") != nil }

    func introduce(delay: Double) {
        guard PanelMotion.enabled, !muted, !showsComparison, !visibleRect.isEmpty, !isTransitioning else { return }
        layoutSubtreeIfNeeded()
        guard fill.bounds.width > 0 else { return }
        animateFill(from: 0, key: "unveil", delay: delay)
        shine(delay: delay)
    }

    private func shine(delay: Double = 0) {
        guard !PanelMotion.contrast, !PanelMotion.opaque, fill.bounds.width > 8 else { return }
        let edge = sheen.bounds.width / 2
        PanelMotion.animate(sheen, "position.x", from: -edge, to: fill.bounds.width + edge,
                            duration: PanelMotion.glow, key: "sweep", delay: delay)
        PanelMotion.animate(sheen, "opacity", from: 1, to: 0, duration: PanelMotion.glow,
                            key: "shine", delay: delay)
    }

    func flash() {
        guard !muted else { return }
        PanelMotion.animate(fill, "opacity", from: 0.52, to: 1, duration: PanelMotion.glow, key: "reset")
        shine()
    }

    func transition(from previous: QuotaProgressView) {
        guard !muted, !previous.muted, previous.style == style, PanelMotion.enabled else { return }
        layoutSubtreeIfNeeded()
        let start = previous.isIntroducing ? previous.fill.bounds.width :
            previous.fill.presentation()?.bounds.width ?? previous.fill.bounds.width
        guard track.bounds.width > 0, abs(start - fill.bounds.width) > 0.1 else { return }
        animateFill(from: start, key: "balance", delay: 0)
        shine()
    }

    private func animateFill(from start: CGFloat, key: String, delay: Double) {
        PanelMotion.animate(fill, "bounds.size.width", from: start, to: fill.bounds.width,
                            duration: PanelMotion.travel, key: key, delay: delay)
        // 跨过分段点时，深色遮片随填充边缘一起变宽或变窄。
        for dot in dots {
            guard let overlay = dot.overlay else { continue }
            let width = max(0, min(dotDiameter, start - dot.base.frame.minX))
            guard width != overlay.bounds.width else { continue }
            PanelMotion.animate(overlay, "bounds.size.width", from: width, to: overlay.bounds.width,
                                duration: PanelMotion.travel, key: "dot", delay: delay)
        }
    }

    private func layoutDots() {
        let diameter = dotDiameter
        let width = track.bounds.width
        let y = (track.bounds.height - diameter) / 2
        let fillEnd = fill.frame.maxX
        let markerSpan = marker.isHidden ? nil : marker.frame.minX..<marker.frame.maxX
        for (index, dot) in dots.enumerated() {
            let x = width * CGFloat(index + 1) / CGFloat(dots.count + 1)
            let frame = CGRect(x: x - diameter / 2, y: y, width: diameter, height: diameter)
            dot.base.frame = frame
            // 圆点跨越填充边缘时，两侧分别与底色保持对比。
            let filledWidth = max(0, min(diameter, fillEnd - frame.minX))
            dot.overlay?.frame = CGRect(x: 0, y: 0, width: filledWidth, height: diameter)
            let paddedSpan = (frame.minX - 1)..<(frame.maxX + 1)
            dot.base.isHidden = width <= 0 || markerSpan?.overlaps(paddedSpan) == true
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class QuotaWindowView: NSView {
    let progress: QuotaProgressView
    private var tracking: NSTrackingArea?

    init(model: UsagePanelModel.Quota, accountStale: Bool = false, isCurrent: Bool = true) {
        let elapsed = model.resetPresentation?.phase == .elapsed
        let lastRemaining = model.remaining
        let shownRemaining = model.displayableRemaining
        let muted = accountStale || model.liveRemaining == nil
        progress = QuotaProgressView(model: model, remaining: shownRemaining, muted: muted)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 4)
        let main = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        main.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let shortTitle = model.title.replacingOccurrences(of: "窗口", with: "")
        let title = PanelUI.label(shortTitle, size: 12, weight: .semibold, wrapping: false)
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        if shortTitle == "5 小时" || shortTitle == "7 天" {
            title.widthAnchor.constraint(equalToConstant: 38).isActive = true
        }
        main.addArrangedSubview(title)
        let remainingColor: NSColor = shownRemaining == nil || muted
            ? .secondaryLabelColor : RemainingColorTier(remaining: shownRemaining).color()
        let remaining = PanelUI.label(shownRemaining.map { "\($0)%" } ?? "—",
            size: isCurrent ? 16 : 14, weight: .semibold, color: remainingColor,
            wrapping: false, monospacedDigits: true)
        remaining.identifier = NSUserInterfaceItemIdentifier("quotaRemaining-\(model.title)")
        remaining.alignment = .right
        // 16 pt 等宽数字的「100%」需要 46.5 pt，给系统字体取整留出余量。
        remaining.widthAnchor.constraint(equalToConstant: 48).isActive = true
        main.addArrangedSubview(remaining)
        let spacer = PanelUI.spacer()
        main.addArrangedSubview(spacer)
        // 320 pt 窄面板也容纳双位数的额度差，保留左侧数值的固定位置。
        main.setCustomSpacing(2, after: remaining)
        main.setCustomSpacing(0, after: spacer)
        let approaching = model.resetPresentation?.phase == .approaching
        let reset = PanelUI.label(model.resetPresentation?.text ?? model.resetText, size: 12,
            weight: approaching ? .semibold : .regular,
            color: approaching ? PanelAccent.codex.color : .secondaryLabelColor, wrapping: false, monospacedDigits: true)
        reset.identifier = NSUserInterfaceItemIdentifier("quotaReset-\(model.title)")
        reset.alignment = .right
        reset.setContentHuggingPriority(.required, for: .horizontal)
        reset.toolTip = model.resetPresentation?.originalTime ?? model.resetText
        main.addArrangedSubview(reset)
        PanelUI.addFullWidth(main, to: root)
        PanelUI.addFullWidth(progress, to: root)
        if let comparison = progress.comparison, let detail = comparison.detail {
            reset.toolTip = model.allowanceHelp
            // 已经紧张的当前窗口直接在自己的进度条下说明，重置时间仍然可见。
            if comparison.difference < 0, isCurrent, !approaching, comparison.remaining < 20 {
                let warning = PanelUI.label(detail, size: 11,
                    weight: .medium, color: RemainingColorTier.red.color(), monospacedDigits: true)
                warning.toolTip = model.allowanceHelp
                PanelUI.addFullWidth(warning, to: root)
            } else {
                let normalText = reset.stringValue
                let normalColor = reset.textColor
                let normalFont = reset.font
                let color: NSColor = comparison.difference == 0 ? .labelColor
                    : comparison.difference > 0 ? RemainingColorTier.green.color() : PanelAccent.codex.color
                let detailColor = PanelUI.material.foreground(color)
                progress.onInteraction = { [weak reset] active in
                    guard let reset else { return }
                    reset.stringValue = active ? detail : normalText
                    reset.textColor = active ? detailColor : normalColor
                    PanelMotion.reveal(reset, duration: PanelMotion.quick, from: 0.54)
                    reset.font = active ? .monospacedDigitSystemFont(ofSize: 11, weight: .medium) : normalFont
                }
            }
        }
        if elapsed {
            let prior = lastRemaining.map { "上次剩余 \($0)% · " } ?? ""
            PanelUI.addFullWidth(PanelUI.label(prior + "等待重置确认", size: 11, color: .secondaryLabelColor), to: root)
        }
        for notice in PanelUI.notices(model.notices) {
            PanelUI.addFullWidth(notice, to: root)
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard progress.acceptsFirstResponder else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { progress.setRowHovered(true) }
    override func mouseExited(with event: NSEvent) { progress.setRowHovered(false) }
}

final class QuotaAccountButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovered = false { didSet { needsDisplay = true } }
    var isCurrentAccount = false
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking = tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {
        PanelMotion.press(self)
        super.mouseDown(with: event)
    }
    override func updateLayer() {
        let previous = layer?.backgroundColor
        defer { PanelMotion.background(layer, from: previous) }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = isCurrentAccount ? PanelAccent.codex.color : NSColor.labelColor
            let alpha = isCurrentAccount ? (hovered ? 0.16 : 0.10) : (hovered ? 0.08 : 0)
            layer?.backgroundColor = tint.withAlphaComponent(alpha).cgColor
        }
    }
}

final class QuotaCardSectionView: PanelCardView {
    private static let collapsedLimit = 3
    private let accounts: [UsagePanelModel.QuotaAccount]
    private let onSelect: (AccountSource) -> Void
    private let onToggle: () -> Void

    static func hasNoQuotaValues(_ quotas: [UsagePanelModel.Quota]) -> Bool {
        quotas.allSatisfy { $0.remaining == nil && $0.notices.isEmpty && $0.resetPresentation == nil }
    }

    init(quotas: [UsagePanelModel.Quota], accounts: [UsagePanelModel.QuotaAccount] = [],
         expanded: Bool = false, onSelect: @escaping (AccountSource) -> Void = { _ in },
         onToggle: @escaping () -> Void = {}) {
        self.accounts = accounts
        self.onSelect = onSelect
        self.onToggle = onToggle
        super.init(padding: 8)
        let limit = Self.collapsedLimit
        var visibleIndices = Array(accounts.indices.prefix(expanded ? accounts.count : limit))
        if !expanded, accounts.count > limit, let current = accounts.firstIndex(where: \.isCurrent), current >= limit {
            visibleIndices[limit - 1] = current
        }
        let visibleQuotas = accounts.isEmpty ? quotas : visibleIndices.flatMap { accounts[$0].quotas }
        let hasMarker = visibleQuotas.contains { QuotaOverview.comparison(for: $0) != nil }
        contentStack.spacing = 8
        let header = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(PanelUI.symbol("clock", size: 14, color: PanelAccent.codex.color))
        header.addArrangedSubview(PanelUI.label("剩余额度", size: 12, weight: .semibold, wrapping: false))
        header.addArrangedSubview(PanelUI.spacer())
        if hasMarker {
            let referenceHeading = PanelUI.label("│ 匀速参考", size: 10, color: .secondaryLabelColor, wrapping: false)
            referenceHeading.toolTip = "刻度表示匀速使用时应剩的比例。悬停或用 Tab 聚焦进度条查看匀速折算时长和进度差。"
            header.addArrangedSubview(referenceHeading)
        }
        PanelUI.addFullWidth(header, to: contentStack)
        if accounts.isEmpty {
            if Self.hasNoQuotaValues(quotas) {
                let missing = PanelUI.label("尚未获取额度", size: 11, color: .secondaryLabelColor)
                PanelUI.addFullWidth(missing, to: contentStack)
            } else {
                Self.addWindows(quotas, to: contentStack)
            }
        } else {
            for index in visibleIndices {
                let account = accounts[index]
                let group = PanelUI.stack(spacing: 6)
                let button = QuotaAccountButton(frame: .zero)
                button.translatesAutoresizingMaskIntoConstraints = false
                button.title = ""
                button.isBordered = false
                button.wantsLayer = true
                button.layer?.cornerRadius = 5
                button.isCurrentAccount = account.isCurrent
                button.identifier = NSUserInterfaceItemIdentifier("quota-account-\(account.source.encoded)")
                button.tag = index
                button.target = self
                button.action = #selector(selectAccount(_:))
                button.toolTip = account.title + (account.isCurrent ? "，当前账号" : "，点击切换账号")
                button.setAccessibilityLabel(account.title + (account.isCurrent ? "，当前账号" : "，切换账号") + "，" + account.cardsText + (account.statusText.map { "，" + $0 } ?? ""))
                let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
                let name = PanelUI.label(account.title, size: 12, weight: account.isCurrent ? .semibold : .regular, wrapping: false)
                name.cell?.lineBreakMode = .byTruncatingMiddle
                name.toolTip = account.title
                row.addArrangedSubview(name)
                if account.isCurrent {
                    let current = PanelUI.label("当前", size: 11, weight: .medium, color: .secondaryLabelColor, wrapping: false)
                    current.setContentCompressionResistancePriority(.required, for: .horizontal)
                    row.addArrangedSubview(current)
                }
                row.addArrangedSubview(PanelUI.spacer())
                let cards = PanelUI.label(account.cardsText, size: 11, color: .secondaryLabelColor, wrapping: false)
                cards.setContentCompressionResistancePriority(.required, for: .horizontal)
                cards.toolTip = account.cardsText
                row.addArrangedSubview(cards)
                if !account.isCurrent {
                    row.addArrangedSubview(PanelUI.symbol("chevron.right", size: 9))
                }
                row.setAccessibilityElement(false)
                button.addSubview(row)
                NSLayoutConstraint.activate([
                    row.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 6),
                    row.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -6),
                    row.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                    button.heightAnchor.constraint(equalToConstant: 24)
                ])
                PanelUI.addFullWidth(button, to: group)
                if let status = account.statusText, !status.isEmpty {
                    PanelUI.addFullWidth(PanelUI.label(status, size: 11, color: .secondaryLabelColor), to: group)
                }
                Self.addWindows(account.quotas, to: group, account: account)
                PanelUI.addFullWidth(group, to: contentStack)
            }
            if accounts.count > limit {
                let toggle = PanelActionButton(frame: .zero)
                toggle.translatesAutoresizingMaskIntoConstraints = false
                toggle.title = expanded ? "收起账号" : "展开其余 \(accounts.count - limit) 个账号"
                toggle.font = .systemFont(ofSize: 11)
                toggle.contentTintColor = .secondaryLabelColor
                toggle.isBordered = false
                toggle.wantsLayer = true
                toggle.layer?.cornerRadius = 5
                toggle.identifier = NSUserInterfaceItemIdentifier("quota-expand")
                toggle.target = self
                toggle.action = #selector(toggleAccounts(_:))
                toggle.setAccessibilityLabel(toggle.title)
                toggle.heightAnchor.constraint(equalToConstant: 24).isActive = true
                PanelUI.addFullWidth(toggle, to: contentStack)
            }
        }
    }

    private static func addWindows(_ quotas: [UsagePanelModel.Quota], to stack: NSStackView,
                                   account: UsagePanelModel.QuotaAccount? = nil) {
        for quota in quotas {
            let view = QuotaWindowView(model: quota, accountStale: account?.statusText != nil,
                                       isCurrent: account?.isCurrent ?? true)
            view.progress.identifier = NSUserInterfaceItemIdentifier("quotaProgress-\(account?.source.encoded ?? "live")-\(quota.title)")
            if let account, let label = view.progress.accessibilityLabel() {
                view.progress.setAccessibilityLabel(account.title + "，" + label)
            }
            PanelUI.addFullWidth(view, to: stack)
        }
    }

    @objc private func selectAccount(_ sender: NSButton) {
        guard accounts.indices.contains(sender.tag) else { return }
        onSelect(accounts[sender.tag].source)
    }
    @objc private func toggleAccounts(_ sender: NSButton) { onToggle() }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class ResetCardSectionView: PanelCardView {
    init(model: UsagePanelModel.ResetSection, expanded: Bool, target: AnyObject,
         useAction: Selector, toggleAction: Selector) {
        super.init(padding: 8, continuous: PanelUI.ember)
        if PanelUI.ember, !expanded, !model.rows.isEmpty, !model.hasUnresolvedRedemption {
            let count = "\(model.count ?? model.rows.count) 张"
            let expiry = model.useEnabled && model.notices.isEmpty ? model.rows.compactMap(\.expiryHint).first : nil
            let prefix = model.rows.count > 1 ? "最早 " : ""
            let summary = expiry.map { count + " · " + prefix + $0.countdown } ?? count
            let heading = PanelSectionHeading.make(title: "重置卡", symbol: "ticket", expanded: false,
                target: target, action: toggleAction, summary: summary,
                summaryColor: expiry.map { $0.urgent ? RemainingColorTier.red.color() : PanelAccent.codex.color })
            if expiry != nil { heading.identifier = .init("ember.reset.expiry") }
            PanelUI.addFullWidth(heading, to: contentStack)
            for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: contentStack) }
            return
        }
        let title = model.count.map { "重置卡 · \($0) 张" } ?? "重置卡"
        let header = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 6)
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(PanelUI.symbol("ticket", size: 14))
        if model.rows.isEmpty {
            header.addArrangedSubview(PanelUI.label(title, size: 12, weight: .semibold, wrapping: false))
        } else {
            let toggle = PanelDisclosureButton(title: title, target: target, action: toggleAction)
            toggle.isBordered = false
            let label = PanelButtonLabel(in: toggle, title: title, font: .systemFont(ofSize: 12, weight: .semibold),
                                         color: .labelColor, symbol: expanded ? "chevron.down" : "chevron.right", size: 10)
            toggle.widthAnchor.constraint(equalToConstant: ceil(label.groupWidth) + 6).isActive = true
            toggle.heightAnchor.constraint(equalToConstant: 24).isActive = true
            toggle.setAccessibilityLabel("\(expanded ? "收起" : "展开")重置卡明细，\(model.rows.count) 张")
            toggle.setAccessibilityExpanded(expanded)
            header.addArrangedSubview(toggle)
        }
        header.addArrangedSubview(PanelUI.spacer())
        if let useTitle = model.useTitle {
            let button = PanelActionButton(frame: .zero)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.style = .subtleAccent
            button.title = useTitle
            button.target = target
            button.action = useAction
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            button.isBordered = false
            button.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            button.contentTintColor = material.accent
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true
            button.isEnabled = model.useEnabled
            button.setAccessibilityLabel(useTitle)
            header.addArrangedSubview(button)
        } else if let empty = model.emptyText {
            header.addArrangedSubview(PanelUI.label(model.isConfirmedEmpty ? "当前账号暂无可用" : empty,
                size: 11, color: .secondaryLabelColor, wrapping: false))
        }
        PanelUI.addFullWidth(header, to: contentStack)
        if let title = model.accountTitle, !model.isConfirmedEmpty {
            let owner = PanelUI.label(title, size: 11, color: .secondaryLabelColor, wrapping: false)
            owner.lineBreakMode = .byTruncatingMiddle
            owner.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            owner.toolTip = title
            PanelUI.addFullWidth(owner, to: contentStack)
        }
        for notice in PanelUI.notices(model.notices) {
            PanelUI.addFullWidth(notice, to: contentStack)
        }
        let urgent = model.rows.first { $0.expiryHint != nil }
        if let urgent, let hint = urgent.expiryHint, model.useEnabled, model.notices.isEmpty,
           !model.hasUnresolvedRedemption {
            let multiple = model.rows.filter { $0.expiryHint != nil }.count > 1
            let strip = ResetExpiryStrip(hint: hint, time: urgent.expires, multiple: multiple)
            PanelUI.addFullWidth(strip, to: contentStack)
        } else if !expanded, let earliest = model.rows.first {
            addExpiryRow(earliest, summary: true)
        }
        if expanded {
            for row in model.rows { addExpiryRow(row, summary: false) }
        }
    }

    private func addExpiryRow(_ model: UsagePanelModel.ResetRow, summary: Bool) {
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)
        let label = PanelUI.label(summary ? "最早到期" : model.name,
            size: summary ? 11 : 12, color: summary ? .secondaryLabelColor
                : model.warning ? PanelAccent.codex.color : .labelColor, wrapping: false)
        label.identifier = NSUserInterfaceItemIdentifier(summary ? "reset-earliest" : "reset-card-name")
        if !summary { label.toolTip = model.name }
        row.addArrangedSubview(label)
        row.addArrangedSubview(PanelUI.spacer())
        let date = PanelUI.label(summary ? model.expires : "\(model.expires) 到期",
            size: 11, weight: summary ? .semibold : .regular,
            color: summary ? (model.warning ? PanelAccent.codex.color : .labelColor) : .secondaryLabelColor,
            wrapping: false, monospacedDigits: true)
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(date)
        PanelUI.addFullWidth(row, to: contentStack)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
