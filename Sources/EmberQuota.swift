import AppKit

/// 三款探索版的额度条共用尺寸约定。第一行是主条，单独的 7 天窗口同样使用主条。
enum ExplorerQuotaBarMetrics {
    static let horizontalInset = EmberPalette.inset
    static let primaryHeight: CGFloat = 7
    static let secondaryHeight: CGFloat = 6
    static let dotDiameter: CGFloat = 3.2
    static let markerWidth: CGFloat = 4
    static let markerHeight: CGFloat = 16
    static let markerBorder: CGFloat = 1
    static let gapHeight: CGFloat = 2
    // 匀速参考线居中，和底部悬停差值线间留出 1pt。
    static let canvasHeight = markerHeight + 2 * (gapHeight + 1)
}

/// 主、次窗口共用经典面板的分段、端点和匀速比较。整个读数区只产生一个键盘焦点。
final class EmberReading: NSButton {
    let quota: UsagePanelModel.Quota
    var comparison: QuotaOverview.Comparison? { meter.comparison }
    let meter: QuotaProgressView
    let reset: NSTextField
    let value: NSTextField
    private let caption: NSTextField
    private var hovered = false
    private var focused = false
    private var tracking: NSTrackingArea?
    var onInspect: ((Bool) -> Void)?
    var onPin: (() -> Void)?

    init(_ quota: UsagePanelModel.Quota, primary: Bool) {
        self.quota = quota
        let fresh = quota.liveRemaining != nil
        let shown = quota.displayableRemaining
        let status = !fresh && shown != nil ? "上次剩余" : "剩余"
        caption = PanelUI.label(quota.emberTitle + status, size: primary ? 13.5 : 12.5, weight: .medium,
                                color: EmberPalette.caption, wrapping: false)
        let color: NSColor = !fresh ? EmberPalette.muted : .white
        let number = shown.map { "\($0)%" } ?? "—"
        let size: CGFloat = primary ? (number.count > 3 ? 51 : 56) : 25
        value = PanelUI.label(number, size: size, weight: .medium, color: color, wrapping: false, monospacedDigits: true)
        value.identifier = .init("quotaRemaining-\(quota.title)")
        if shown != nil {
            let text = NSMutableAttributedString(attributedString: value.attributedStringValue)
            text.addAttribute(.kern, value: primary ? -1.7 : -0.6, range: NSRange(location: 0, length: text.length - 2))
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: primary ? 27 : 14, weight: .regular),
                              range: NSRange(location: text.length - 1, length: 1))
            value.attributedStringValue = text
        }
        reset = PanelUI.label(quota.emberReset, size: primary ? 11.5 : 11, color: EmberPalette.muted,
                              wrapping: false, monospacedDigits: true)
        reset.identifier = .init("quotaReset-\(quota.title)")
        reset.allowsExpansionToolTips = true
        meter = QuotaProgressView(model: quota, remaining: shown, muted: !fresh,
                                  style: primary ? .emberPrimary : .emberSecondary)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        (cell as? NSButtonCell)?.highlightsBy = []
        target = self
        action = #selector(pin)
        identifier = .init("ember.reading.\(quota.title)")
        setAccessibilityLabel(quota.emberTitle + status)
        setAccessibilityHelp(([quota.allowanceHelp] + quota.notices.map(\.text)).joined(separator: "\n"))
        for view in [caption, value, reset, meter] as [NSView] {
            addSubview(view)
            view.setAccessibilityElement(false)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: primary ? 149 : 69),
            caption.leadingAnchor.constraint(equalTo: leadingAnchor),
            value.firstBaselineAnchor.constraint(equalTo: topAnchor, constant: primary ? 81 : 33),
            meter.leadingAnchor.constraint(equalTo: leadingAnchor),
            meter.trailingAnchor.constraint(equalTo: trailingAnchor),
            meter.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])
        if primary {
            NSLayoutConstraint.activate([
                caption.topAnchor.constraint(equalTo: topAnchor, constant: 12),
                value.leadingAnchor.constraint(equalTo: leadingAnchor),
                reset.leadingAnchor.constraint(equalTo: leadingAnchor),
                reset.firstBaselineAnchor.constraint(equalTo: topAnchor, constant: 109),
                caption.trailingAnchor.constraint(lessThanOrEqualTo: centerXAnchor, constant: 16),
                reset.trailingAnchor.constraint(lessThanOrEqualTo: centerXAnchor, constant: 14)
            ])
        } else {
            value.setContentCompressionResistancePriority(.required, for: .horizontal)
            caption.setContentCompressionResistancePriority(.required, for: .horizontal)
            reset.alignment = .right
            NSLayoutConstraint.activate([
                caption.centerYAnchor.constraint(equalTo: value.centerYAnchor, constant: 1),
                value.leadingAnchor.constraint(equalTo: caption.trailingAnchor, constant: 7),
                reset.leadingAnchor.constraint(greaterThanOrEqualTo: value.trailingAnchor, constant: 4),
                reset.trailingAnchor.constraint(equalTo: trailingAnchor),
                reset.centerYAnchor.constraint(equalTo: caption.centerYAnchor)
            ])
        }
        display(inspected: false, pinned: false)
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { .init(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var acceptsFirstResponder: Bool { comparison != nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview, !isHidden, bounds.contains(convert(point, from: parent)) else { return nil }
        return self
    }
    override func draw(_ dirtyRect: NSRect) {}

    func display(inspected: Bool, pinned: Bool) {
        meter.setRowHovered(inspected)
        reset.textColor = inspected ? EmberPalette.gold : EmberPalette.muted
        let warning = RemainingColorTier(remaining: quota.liveRemaining) == .red
        caption.textColor = inspected ? EmberPalette.gold : warning ? EmberPalette.warning : EmberPalette.caption
        setAccessibilityValue([pinned ? "已固定" : nil, value.stringValue, reset.stringValue, comparison?.detail]
            .compactMap { $0 }.joined(separator: "，"))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard comparison != nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; onInspect?(true) }
    override func mouseExited(with event: NSEvent) { hovered = false; onInspect?(focused) }
    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder, super.becomeFirstResponder() else { return false }
        focused = true
        onInspect?(true)
        return true
    }
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focused = false
        onInspect?(hovered)
        return true
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 49: if !event.isARepeat { pin() }
        default: super.keyDown(with: event)
        }
    }
    @objc private func pin() { if comparison != nil { onPin?() } }
}

final class EmberQuotaSection: NSView {
    let readings: [EmberReading]
    let explanation = PanelUI.label("", size: 11.5, color: EmberPalette.caption, wrapping: false, monospacedDigits: true)
    private let symbol = PanelUI.symbol("sparkles", size: 11, color: EmberPalette.gold)
    private var inspected: [String] = []
    private var pinned: String?
    private let onPin: (String?) -> Void
    private let contrast: Bool
    private let tabs: [EmberAccountTab]
    private(set) var accountBar: EmberAccountBar?
    private(set) var light: EmberLight?

    init(model: UsagePanelModel, width: CGFloat, pinned: String?, onPin: @escaping (String?) -> Void,
         select: @escaping (AccountSource) -> Void) {
        self.onPin = onPin
        self.pinned = pinned
        contrast = PanelUI.material.increasedContrast
        tabs = EmberAccountTab.make(model.quotaAccounts, plan: model.plan)
        // 额度模型已排好当前套餐的实际窗口，单窗口不补造第二条。
        let empty = QuotaCardSectionView.hasNoQuotaValues(model.quotas)
        readings = empty ? [] : model.quotas.enumerated().map { EmberReading($0.element, primary: $0.offset == 0) }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 0)
        addSubview(root)
        let inset = ExplorerQuotaBarMetrics.horizontalInset
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor),
            root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            root.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            root.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        func rule() {
            let line = NSView()
            line.translatesAutoresizingMaskIntoConstraints = false
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.white.withAlphaComponent(contrast ? 0.4 : 0.14).cgColor
            line.heightAnchor.constraint(equalToConstant: 0.75).isActive = true
            line.setAccessibilityElement(false)
            PanelUI.addFullWidth(line, to: root)
        }
        if !tabs.isEmpty {
            let bar = EmberAccountBar(tabs: tabs, width: width, select: select)
            accountBar = bar
            PanelUI.addFullWidth(bar, to: root)
        }
        if readings.isEmpty {
            let label = PanelUI.label("尚未获取额度", size: 13, weight: .medium, color: EmberPalette.muted)
            label.heightAnchor.constraint(equalToConstant: 54).isActive = true
            PanelUI.addFullWidth(label, to: root)
        }
        for (index, row) in readings.enumerated() {
            if index > 0 { rule() }
            PanelUI.addFullWidth(row, to: root)
            let key = row.quota.title
            row.onInspect = { [weak self] active in
                guard let self else { return }
                self.inspected.removeAll { $0 == key }
                if active { self.inspected.append(key) }
                self.updateHint()
            }
            row.onPin = { [weak self] in
                guard let self else { return }
                self.pinned = self.pinned == key ? nil : key
                PanelMotion.press(self.symbol)
                self.onPin(self.pinned)
                self.updateHint()
            }
        }
        if let primary = readings.first, !primary.quota.unavailable {
            let art = EmberLight(percent: primary.quota.liveRemaining)
            light = art
            primary.meter.onBarEnter = { [weak art] in art?.illuminate() }
            addSubview(art, positioned: .below, relativeTo: root)
            NSLayoutConstraint.activate([
                art.leadingAnchor.constraint(equalTo: leadingAnchor), art.trailingAnchor.constraint(equalTo: trailingAnchor),
                art.topAnchor.constraint(equalTo: primary.topAnchor), art.bottomAnchor.constraint(equalTo: primary.bottomAnchor)
            ])
        }
        if readings.contains(where: { $0.comparison != nil }) {
            rule()
            let hint = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 7)
            hint.heightAnchor.constraint(equalToConstant: 38).isActive = true
            hint.addArrangedSubview(symbol)
            hint.addArrangedSubview(explanation)
            hint.addArrangedSubview(PanelUI.spacer())
            PanelUI.addFullWidth(hint, to: root)
            updateHint()
        }
        let notices = model.quotas.flatMap { quota in
            quota.notices.map { (quota.emberTitle + " · " + $0.text, $0.level) }
        }
        if !notices.isEmpty {
            let messages = PanelUI.stack(spacing: 4)
            for (text, level) in notices {
                let message = PanelUI.label(text, size: 11, color: level == .warning ? EmberPalette.warning : EmberPalette.caption)
                PanelUI.addFullWidth(message, to: messages)
            }
            PanelUI.addFullWidth(messages, to: root)
            let bottom = NSView()
            bottom.heightAnchor.constraint(equalToConstant: 12).isActive = true
            PanelUI.addFullWidth(bottom, to: root)
        }
    }
    required init?(coder: NSCoder) { nil }

    @discardableResult func cancelSelection() -> Bool {
        guard pinned != nil else { return false }
        pinned = nil
        onPin(nil)
        updateHint()
        return true
    }

    private func updateHint() {
        let valid = readings.filter { $0.comparison != nil }
        let active = valid.first { $0.quota.title == (inspected.last ?? pinned) }
        let low = valid.filter { RemainingColorTier(remaining: $0.comparison?.remaining) == .red }
            .min { ($0.comparison?.remaining ?? 100) < ($1.comparison?.remaining ?? 100) }
        let deficit = valid.filter { ($0.comparison?.difference ?? 0) < 0 }
            .min { ($0.comparison?.difference ?? 0) < ($1.comparison?.difference ?? 0) }
        guard let row = active ?? low ?? deficit ?? valid.first, let comparison = row.comparison else { return }
        let pin = row.quota.title == pinned
        symbol.image = NSImage(systemSymbolName: pin ? "pin.fill" : "sparkles", accessibilityDescription: nil)
        let delta = comparison.difference
        let gap = delta == 0 ? "与匀速持平" : "比匀速\(delta > 0 ? "多" : "少") \(abs(delta)) 个百分点"
        let prefix = row.quota.emberTitle + " · "
        let message: String
        if comparison.remaining == 0 {
            message = prefix + "额度已用完，等待重置"
        } else if active != nil, let allowance = comparison.allowance {
            let compact = allowance.replacingOccurrences(of: "还可用 ", with: "折合 ")
                .replacingOccurrences(of: " 小时", with: "时").replacingOccurrences(of: " 天", with: "天")
                .replacingOccurrences(of: " 分", with: "分")
            message = prefix + compact + " · " + gap
        } else if active == nil && low === row {
            message = prefix + "仅剩 \(comparison.remaining)% · " + gap
        } else {
            message = prefix + gap
        }
        let result = NSMutableAttributedString(string: message, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: contrast ? NSColor.white : EmberPalette.caption
        ])
        let suffix = (message as NSString).range(of: delta == 0 || !message.contains("百分点") ? message : "\(abs(delta)) 个百分点")
        result.addAttribute(.foregroundColor, value: low === row ? EmberPalette.warning : EmberPalette.gold, range: suffix)
        if !explanation.stringValue.isEmpty, explanation.stringValue != message {
            PanelMotion.reveal(explanation, duration: PanelMotion.quick, from: 0.6)
        }
        explanation.attributedStringValue = result
        explanation.allowsExpansionToolTips = true
        explanation.setAccessibilityValue((pin ? "已固定，" : "") + message)
        explanation.setAccessibilityHelp(row.quota.allowanceHelp)
        for item in readings {
            item.display(inspected: active === item, pinned: pinned == item.quota.title)
        }
    }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard !bounds.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds)
        EmberPalette.top.setFill()
        bounds.fill()
        if !contrast {
            NSGradient(colorsAndLocations: (EmberPalette.top, 0), (PanelVisuals.rgb(0x222127), 0.24),
                (PanelVisuals.rgb(0x2D2624), 0.68), (PanelVisuals.rgb(0x221F21), 1))?
                .draw(from: .zero, to: NSPoint(x: bounds.width * 0.32, y: bounds.height), options: .drawsAfterEndingLocation)
        }
        // 固定页头和可滚动额度区在接缝处使用同一底色。
        NSGradient(starting: EmberPalette.top, ending: EmberPalette.top.withAlphaComponent(0))?
            .draw(from: .zero, to: CGPoint(x: 0, y: tabs.isEmpty ? 22 : 44), options: [])
    }

    func transition(from previous: EmberQuotaSection, switching: Bool, manual: Bool,
                    boundaries: [String: QuotaTransition.Boundary], lightStart: CFTimeInterval?) {
        if previous === self {
            // 周期回调只改变 ID 时会复用原卡。停止上一轮仍在进行的补间，不重放重置高光。
            for row in readings where boundaries[row.quota.title] != nil && row.meter.isTransitioning {
                PanelMotion.stop(in: row.meter.layer)
            }
            if switching || readings.first.map({ boundaries[$0.quota.title] != nil }) == true {
                PanelMotion.stop(in: light?.layer)
            }
            return
        }
        guard PanelMotion.enabled, window != nil else { return }
        layoutSubtreeIfNeeded()
        if let old = previous.accountBar { accountBar?.slide(from: old, switching: switching) }
        if switching {
            for (index, row) in readings.enumerated() {
                let delay = Double(index) * PanelMotion.step
                PanelMotion.enter(row.value, down: index == 0 ? 9 : 5, delay: delay)
                row.meter.introduce(delay: delay)
            }
            if let light { PanelMotion.reveal(light); light.illuminate() }
            return
        }
        for (index, row) in readings.enumerated() {
            guard let old = previous.readings.first(where: { $0.quota.title == row.quota.title }) else { continue }
            // 只在同一主窗口、同一有效截止时间下沿用光照时刻。图像与强度始终来自新读数。
            let start = index == 0 && old === previous.readings.first ? lightStart : nil
            switch QuotaTransition.resolve(from: old.quota, to: row.quota, sameAccount: true, manual: manual,
                                           boundary: boundaries[row.quota.title]) {
            case .value:
                row.meter.transition(from: old.meter)
                PanelMotion.enter(row.value, down: index == 0 ? 9 : 5)
                if index == 0 { light?.illuminate(startedAt: start ?? CACurrentMediaTime()) }
            case .renewed:
                PanelMotion.enter(row.value, down: index == 0 ? 9 : 5)
                row.meter.flash()
                if index == 0 { light?.illuminate() }
            case .restored:
                if index == 0, let light { PanelMotion.reveal(light) }
            case .unchanged:
                if old.meter.isTransitioning { row.meter.transition(from: old.meter) }
                if let start { light?.illuminate(startedAt: start) }
            case .expired, .replace: break
            }
        }
    }
}
