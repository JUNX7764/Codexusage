import AppKit

final class PanelDisclosureButton: NSButton {
    var participatesInKeyViewLoop = true
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { participatesInKeyViewLoop && super.canBecomeKeyView }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
}

/// 折叠可点击整行，内嵌周期和说明控件仍独立处理。
final class PanelHeadingRow: NSStackView {
    weak var disclosure: NSButton?
    private var hoverArea: NSTrackingArea?
    var ember = false
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) { highlightRow(true) }
    override func mouseExited(with event: NSEvent) { highlightRow(false) }
    private func highlightRow(_ active: Bool) {
        wantsLayer = true
        layer?.cornerRadius = 6
        let old = layer?.backgroundColor ?? NSColor.clear.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = ember ? EmberPalette.ink : PanelAccent.codex.color
            layer?.backgroundColor = accent.withAlphaComponent(active ? (ember ? 0.12 : 0.09) : 0).cgColor
        }
        PanelMotion.background(layer, from: old)
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit is NSButton || hit is PanelPeriodSelector { return hit }
        return self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let disclosure, disclosure.isEnabled, let action = disclosure.action else { return }
        _ = NSApp.sendAction(action, to: disclosure.target, from: disclosure)
    }
}

@MainActor
enum PanelSectionHeading {
    static func make(title: String, symbol: String, expanded: Bool,
                     target: AnyObject, action: Selector, accessory: NSView? = nil,
                     inlineAccessory: NSView? = nil, toolTip: String? = nil, summary: String? = nil,
                     summaryColor: NSColor? = nil, preview: EmberSummary? = nil) -> NSStackView {
        let ember = PanelUI.ember
        let row = PanelHeadingRow()
        row.ember = ember
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.distribution = .fill
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true
        if !ember || symbol == "ticket" {
            let iconBox = NSView()
            iconBox.translatesAutoresizingMaskIntoConstraints = false
            let icon = PanelUI.symbol(symbol, size: 14, color: .secondaryLabelColor)
            iconBox.addSubview(icon)
            NSLayoutConstraint.activate([
                iconBox.widthAnchor.constraint(equalToConstant: 20),
                iconBox.heightAnchor.constraint(equalToConstant: 20),
                icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
                icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor)
            ])
            row.addArrangedSubview(iconBox)
        }
        let label = PanelDisclosureButton(title: title, target: target, action: action)
        label.isBordered = false
        label.font = .systemFont(ofSize: ember ? 12.5 : 12, weight: .semibold)
        label.contentTintColor = .labelColor
        if ember {
            label.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: expanded ? EmberPalette.ink : NSColor.labelColor
            ])
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        } else {
            label.toolTip = toolTip
        }
        if let toolTip = toolTip { label.setAccessibilityHelp(toolTip) }
        let accessibility = "\(expanded ? "收起" : "展开")\(title)"
        label.setAccessibilityLabel(accessibility)
        label.setAccessibilityExpanded(expanded)
        row.disclosure = label
        row.addArrangedSubview(label)
        // 内联 accessory：紧跟标题文字之后（spacer 之前），用于「模型响应」的口径说明图标跟随；
        // 与最右侧 accessory（spacer 之后、chevron 之前）并存，默认 nil 不影响既有卡头。
        if let inlineAccessory = inlineAccessory { row.addArrangedSubview(inlineAccessory) }
        row.addArrangedSubview(PanelUI.spacer())
        if let accessory = accessory { row.addArrangedSubview(accessory) }
        else if let summary, !expanded || (ember && title == PanelCardID.tokens.title) {
            if ember, let preview, preview.hasContent { row.addArrangedSubview(EmberSummaryView(preview)) }
            let text = PanelUI.label(summary, size: ember ? 11.5 : 11, color: summaryColor ?? .secondaryLabelColor,
                                     wrapping: false, monospacedDigits: true)
            if ember {
                text.alignment = .right
                text.allowsExpansionToolTips = true
                text.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            }
            text.setAccessibilityElement(false)
            label.setAccessibilityValue(summary)
            row.addArrangedSubview(text)
        }
        let baseImage = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)!
        let image = baseImage.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)) ?? baseImage
        let toggle = PanelDisclosureButton(image: image, target: target, action: action)
        toggle.isBordered = false
        toggle.contentTintColor = ember ? PanelUI.foreground(.secondaryLabelColor) : .secondaryLabelColor
        // 避免 Tab 与 VoiceOver 重复停靠在标题与箭头上；保留鼠标点击与语义标签
        toggle.participatesInKeyViewLoop = false
        toggle.setAccessibilityElement(false)
        toggle.setAccessibilityLabel(accessibility)
        toggle.widthAnchor.constraint(equalToConstant: ember ? 17 : 24).isActive = true
        toggle.heightAnchor.constraint(equalToConstant: 24).isActive = true
        row.addArrangedSubview(toggle)
        return row
    }
}

final class PanelPeriodSelector: NSStackView {
    private let ember = PanelUI.ember
    private let selection = CALayer()
    var selectionFrame: CGRect {
        let x = PanelMotion.shown(selection, key: "period") { $0.position.x }
        let width = PanelMotion.shown(selection, key: "periodWidth") { $0.bounds.width }
        return CGRect(x: x - width / 2, y: selection.frame.minY, width: width, height: selection.bounds.height)
    }
    var isSliding: Bool { selection.animation(forKey: "panel.period") != nil }

    func slide(from frame: CGRect) {
        guard frame.width > 0, selection.frame.width > 0, frame != selection.frame else { return }
        PanelMotion.settle(selection, "position.x", from: frame.midX, to: selection.position.x,
                           limit: 1.6, key: "period")
        PanelMotion.settle(selection, "bounds.size.width", from: frame.width, to: selection.bounds.width,
                           limit: 0.65, key: "periodWidth")
    }

    override func layout() {
        super.layout()
        guard let button = arrangedSubviews.compactMap({ $0 as? ToolPeriodButton }).first(where: \.selectedPeriod) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selection.frame = button.frame
        CATransaction.commit()
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        orientation = .horizontal
        alignment = .centerY
        spacing = 1
        edgeInsets = .init(top: 2, left: 2, bottom: 2, right: 2)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        selection.cornerRadius = 5
        selection.borderWidth = PanelMotion.contrast ? 1 : 0.5
        layer?.addSublayer(selection)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = ember ? EmberPalette.ink : NSColor.labelColor
            selection.backgroundColor = PanelSurface.fill.cgColor
            selection.borderColor = tint.withAlphaComponent(PanelMotion.contrast ? 1 : (ember ? 0.24 : 0.12)).cgColor
            layer?.backgroundColor = tint.withAlphaComponent(ember ? 0.09 : 0.06).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class ToolPeriodButton: NSButton {
    fileprivate let selectedPeriod: Bool
    private let ember = PanelUI.ember
    private var hovered = false { didSet { needsDisplay = true } }
    private var hoverTrackingArea: NSTrackingArea?
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    init(title: String, index: Int, selected: Bool, target: AnyObject, action: Selector,
         context: String = "工具明细") {
        selectedPeriod = selected
        super.init(frame: .zero)
        self.title = title; tag = index; self.target = target; self.action = action
        isBordered = false; wantsLayer = true; layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false
        font = .systemFont(ofSize: 10, weight: selected ? .semibold : .regular)
        contentTintColor = selected ? (ember ? EmberPalette.ink : PanelAccent.codex.color) : .secondaryLabelColor
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel("\(context)，\(title)")
        setAccessibilityValue(selected ? 1 : 0)
        widthAnchor.constraint(equalToConstant: [32, 40, 46][index]).isActive = true
        heightAnchor.constraint(equalToConstant: 20).isActive = true
    }
    override func updateLayer() {
        let previous = layer?.backgroundColor
        defer { PanelMotion.background(layer, from: previous) }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if hovered {
                let tint = ember ? EmberPalette.ink : PanelAccent.codex.color
                layer?.backgroundColor = tint.withAlphaComponent(0.12).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }
    override func mouseDown(with event: NSEvent) {
        if isEnabled { PanelMotion.press(self) }
        super.mouseDown(with: event)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class TokenDetailRow: NSView {
    let isModelDetail: Bool
    private(set) var columnLabels: [NSTextField] = []

    init(values: [String], header: Bool, accent: PanelAccent, modelDetail: Bool = false) {
        isModelDetail = modelDetail
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let row = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
        let ember = PanelUI.ember
        let secondary = header || modelDetail
        let size: CGFloat = secondary ? (ember ? 11 : 10) : (ember ? 12 : 11)
        for (index, value) in values.enumerated() {
            let total = !secondary && index == 1
            let label = PanelUI.label(value, size: ember && total ? 12.5 : size,
                weight: total ? .semibold : .regular,
                color: secondary || index > 1 ? .secondaryLabelColor : .labelColor,
                wrapping: false, monospacedDigits: !header && index > 0)
            label.alignment = index == 0 ? .left : .right
            if index == 0 {
                label.setContentHuggingPriority(.init(1), for: .horizontal)
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            } else {
                label.widthAnchor.constraint(equalToConstant: ember ? 60 : 54).isActive = true
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            if modelDetail && index == 0 {
                label.maximumNumberOfLines = 1
                label.lineBreakMode = .byTruncatingMiddle
                if ember { label.allowsExpansionToolTips = true } else { label.toolTip = value }
            }
            row.addArrangedSubview(label)
            columnLabels.append(label)
        }
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class TokenBucketRow: NSButton {
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { performClick(nil) } else { super.keyDown(with: event) }
    }
    private let cells: TokenDetailRow
    private let expandedEmber: Bool
    private var hovered = false { didSet { needsDisplay = true } }
    private var hoverTrackingArea: NSTrackingArea?
    override var wantsUpdateLayer: Bool { true }

    init(bucket: UsagePanelModel.TokenBucket, accent: PanelAccent, expanded: Bool,
         columnTitles: [String], tag: Int, target: AnyObject, action: Selector) {
        expandedEmber = PanelUI.ember && expanded
        cells = TokenDetailRow(values: [(expanded ? "⌄ " : "› ") + bucket.summaryLabel, bucket.total, bucket.input, bucket.output],
            header: false, accent: accent)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        title = ""
        isBordered = false
        isEnabled = true
        wantsLayer = true
        layer?.cornerRadius = 5
        self.tag = tag
        self.target = target
        self.action = action
        addSubview(cells)
        NSLayoutConstraint.activate([
            cells.topAnchor.constraint(equalTo: topAnchor),
            cells.leadingAnchor.constraint(equalTo: leadingAnchor),
            cells.trailingAnchor.constraint(equalTo: trailingAnchor),
            cells.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        // 无障碍摘要按列标题生成：既有默认列名下与原文案逐字一致
        let col1 = columnTitles.count >= 4 ? columnTitles[1] : "总量"
        let col2 = columnTitles.count >= 4 ? columnTitles[2] : "输入"
        let col3 = columnTitles.count >= 4 ? columnTitles[3] : "输出"
        let summary = "\(bucket.detailLabel)，\(col1) \(bucket.total)，\(col2) \(bucket.input)，\(col3) \(bucket.output)"
        if !PanelUI.ember {
            toolTip = bucket.models.isEmpty ? "暂无模型明细" : (expanded ? "收起模型明细" : "展开模型明细")
        }
        setAccessibilityLabel(summary + (bucket.models.isEmpty ? "，无模型明细" : "，\(expanded ? "收起" : "展开")模型明细"))
    }

    override func updateLayer() {
        let previous = layer?.backgroundColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = expandedEmber ? EmberPalette.ink : NSColor.labelColor
            layer?.backgroundColor = color.withAlphaComponent(hovered && isEnabled ? 0.12 : expandedEmber ? 0.07 : 0).cgColor
        }
        PanelMotion.background(layer, from: previous)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }
    override func mouseDown(with event: NSEvent) {
        if isEnabled { PanelMotion.press(self) }
        super.mouseDown(with: event)
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, let parent = superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }

    func verifyHoverForPreview(expandedInEmber: Bool = false) -> Bool {
        updateTrackingAreas()
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.enterExitEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil)
        }
        guard let area = hoverTrackingArea, trackingAreas.contains(area),
              let enter = event(.mouseEntered), let exit = event(.mouseExited) else { return false }
        mouseEntered(with: enter)
        updateLayer()
        let highlighted = layer?.backgroundColor?.alpha
        mouseExited(with: exit)
        updateLayer()
        guard let highlighted, abs(highlighted - 0.12) < 0.001,
              let cleared = layer?.backgroundColor else { return false }
        if !expandedInEmber { return cleared.alpha == 0 }
        var matches = false
        effectiveAppearance.performAsCurrentDrawingAppearance {
            matches = cleared == EmberPalette.ink.withAlphaComponent(0.07).cgColor
        }
        return matches
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class TokenSectionView: NSView {
    init(model: UsagePanelModel.TokenSection, expanded: Bool, expandedBuckets: Set<Int>,
         target: AnyObject, action: Selector, bucketAction: Selector, accessory: NSView? = nil, noteAction: Selector? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 4)
        // 口径说明图标：note + noteAction 同时给定时挂在卡头 chevron 左侧，
        // 点击由控制器弹浮窗（跨 10s 重建重锚定），悬停另有原生 tooltip 兜底。
        var noteAccessory: NSView?
        if expanded, model.note != nil, let noteAction = noteAction {
            let noteButton = NSButton(image: NSImage(systemSymbolName: "info.circle",
                accessibilityDescription: "口径说明") ?? NSImage(), target: target, action: noteAction)
            noteButton.isBordered = false
            noteButton.contentTintColor = .secondaryLabelColor
            noteButton.setAccessibilityLabel("口径说明")
            noteButton.toolTip = "点击查看口径说明"
            noteAccessory = noteButton
        }
        let header = PanelSectionHeading.make(title: model.title, symbol: model.accent.symbol,
            expanded: expanded, target: target, action: action,
            accessory: accessory, inlineAccessory: PanelUI.scanIndicator(model) ?? noteAccessory,
            toolTip: "本机所有账号和工具的用量，按本地日历统计", summary: PanelUI.ember && expanded ? "Token" : model.buckets.first.flatMap {
                $0.hasData ? "今天 " + $0.total : nil
            })
        PanelUI.addFullWidth(header, to: root)
        if expanded && model.buckets.contains(where: { $0.hasData }) {
            let columns = model.columnTitles ?? ["周期", "总量", "输入", "输出"]
            let tableHeader = TokenDetailRow(values: columns, header: true, accent: model.accent)
            PanelUI.addFullWidth(tableHeader, to: root)
            for (index, bucket) in model.buckets.enumerated() {
                let row = TokenBucketRow(bucket: bucket, accent: model.accent,
                    expanded: expandedBuckets.contains(index), columnTitles: columns,
                    tag: index, target: target, action: bucketAction)
                PanelUI.addFullWidth(row, to: root)
                if expandedBuckets.contains(index) {
                    if bucket.models.isEmpty {
                        PanelUI.addFullWidth(PanelUI.label(bucket.hasData ? "本周期暂无用量" : "本周期数据尚未读取", size: 10, color: .secondaryLabelColor), to: root)
                    }
                    for (modelIndex, tokenModel) in bucket.models.enumerated() {
                        let detail = TokenDetailRow(values: [tokenModel.name, tokenModel.total,
                            tokenModel.input, tokenModel.output], header: false,
                            accent: model.accent, modelDetail: true)
                        detail.identifier = .init("ember.detail.\(index).\(modelIndex)")
                        PanelUI.addFullWidth(detail, to: root)
                        if modelIndex == bucket.models.count - 1 { root.setCustomSpacing(8, after: detail) }
                    }
                }
            }
        }
        for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: root) }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 周期筛选卡（「模型响应」「缓存命中」）：卡头内嵌今天/近 7 天/近 30 天筛选 chips（GlmUsage 同款筛选逻辑，
/// 控件复用工具明细的 ToolPeriodButton 和一致的选中态，卡体只渲染选中周期，
/// 不做周期堆叠折叠；「整体」汇总行置顶（缓存卡口径要求），模型行沿用既有 modelDetail 样式。
final class PeriodSectionView: NSView {
    init(model: UsagePanelModel.TokenSection, selectedIndex: Int, expanded: Bool,
         target: AnyObject, action: Selector, chipAction: Selector, noteAction: Selector? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 4)
        var chips: NSStackView?
        if expanded && model.buckets.count > 1 {
            chips = PanelPeriodSelector()
            for (index, bucket) in model.buckets.enumerated() {
                chips?.addArrangedSubview(ToolPeriodButton(title: bucket.summaryLabel, index: index,
                    selected: index == selectedIndex, target: target, action: chipAction,
                    context: model.title))
            }
        }
        var noteAccessory: NSView?
        if expanded, model.note != nil, let noteAction = noteAction {
            let noteButton = NSButton(image: NSImage(systemSymbolName: "info.circle",
                accessibilityDescription: "口径说明") ?? NSImage(), target: target, action: noteAction)
            noteButton.isBordered = false
            noteButton.contentTintColor = .secondaryLabelColor
            noteButton.setAccessibilityLabel("口径说明")
            noteButton.toolTip = "点击查看口径说明"
            noteAccessory = noteButton
        }
        let selected = model.buckets.indices.contains(selectedIndex) ? model.buckets[selectedIndex] : nil
        let summary = selected.flatMap { bucket -> String? in
            guard bucket.hasData else { return nil }
            let unit = model.accent == .response && bucket.total != "—" ? " tok/s" : ""
            return bucket.summaryLabel + " · " + bucket.total + unit
        }
        let header = PanelSectionHeading.make(title: model.title, symbol: model.accent.symbol,
            expanded: expanded, target: target, action: action,
            accessory: chips, inlineAccessory: noteAccessory, toolTip: "数据来源：本机", summary: summary,
            preview: selected?.cacheHitRate.map(EmberSummary.cache))
        PanelUI.addFullWidth(header, to: root)
        if expanded {
            if let bucket = selected {
                let columns = model.columnTitles ?? ["周期", "总量", "输入", "输出"]
                if bucket.models.isEmpty {
                    PanelUI.addFullWidth(PanelUI.label(bucket.hasData ? "本周期暂无用量" : "本周期数据尚未读取",
                        size: 10, color: .secondaryLabelColor), to: root)
                } else {
                    PanelUI.addFullWidth(TokenDetailRow(values: columns, header: true, accent: model.accent), to: root)
                    // 「整体」汇总行置顶：缓存卡的口径要求，模型响应卡同构展示全模型加权值。
                    PanelUI.addFullWidth(TokenDetailRow(values: ["整体", bucket.total, bucket.input, bucket.output],
                        header: false, accent: model.accent), to: root)
                    for tokenModel in bucket.models {
                        PanelUI.addFullWidth(TokenDetailRow(values: [tokenModel.name, tokenModel.total,
                            tokenModel.input, tokenModel.output], header: false,
                            accent: model.accent, modelDetail: true), to: root)
                    }
                }
            }
        }
        for notice in PanelUI.notices(model.notices) { PanelUI.addFullWidth(notice, to: root) }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
