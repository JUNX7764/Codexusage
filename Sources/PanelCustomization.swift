import AppKit

/// 无样式记录时使用暖光。保留显式选择，遇到无法识别的旧值仍回退经典。
enum PanelDesign: String, CaseIterable {
    case classic, ember
    static let defaultsKey = "panel.design.v1"
    var title: String { self == .ember ? "暖光 · 探索版" : "经典" }
    static func parse(_ raw: String?) -> Self {
        guard let raw else { return .ember }
        return Self(rawValue: raw) ?? .classic
    }
}

// 卡片顺序、显隐和折叠状态共用稳定 ID。隐藏和折叠均不影响数据刷新。
enum PanelCardID: String, CaseIterable, Codable {
    case quota, resetCards, tibo, tokens, quotaHistory, tools, response, cache

    var title: String {
        switch self {
        case .quota: return "剩余额度"
        case .resetCards: return "重置卡"
        case .tibo: return "Tibo 重置动态"
        case .tokens: return "本机用量"
        case .quotaHistory: return "额度周期回顾"
        case .tools: return "工具明细"
        case .response: return "模型响应"
        case .cache: return "缓存命中"
        }
    }
}

enum PanelCardMoveDirection {
    case up, down
}

struct PanelCardLayout: Equatable {
    static let defaultsKey = "panelCardLayoutV1"
    static let collapsible: Set<PanelCardID> = [.tokens, .quotaHistory, .tools, .response, .cache]
    static let defaultCollapsed: Set<PanelCardID> = [.tools, .response, .cache]
    static let `default` = PanelCardLayout(order: PanelCardID.allCases, hidden: [])

    private(set) var order: [PanelCardID]
    private(set) var hidden: Set<PanelCardID>
    private(set) var collapsed: Set<PanelCardID>
    private(set) var useEmberHistoryDefault = true
    private var explicitEmberOrder = false
    private static let emberOrder: [PanelCardID] = [.quota, .tokens, .resetCards, .tibo, .quotaHistory, .tools, .response, .cache]

    /// 规范化：剔除未知/重复项，缺失的卡片按默认次序补到末尾；隐藏集合只保留合法 ID。
    init(order: [PanelCardID], hidden: Set<PanelCardID> = [],
         collapsed: Set<PanelCardID> = PanelCardLayout.defaultCollapsed) {
        var seen = Set<PanelCardID>()
        var normalized: [PanelCardID] = []
        for id in order where !seen.contains(id) {
            normalized.append(id)
            seen.insert(id)
        }
        for id in PanelCardID.allCases where !seen.contains(id) {
            normalized.append(id)
        }
        self.order = normalized
        self.hidden = hidden
        self.collapsed = collapsed.intersection(Self.collapsible)
        useEmberHistoryDefault = !collapsed.contains(.quotaHistory)
    }

    // 只在未排序的布局投影默认顺序。用户移动后，两种样式和设置编辑器遵循同一顺序。
    func order(for design: PanelDesign) -> [PanelCardID] {
        design == .ember && !explicitEmberOrder && order == PanelCardID.allCases ? Self.emberOrder : order
    }

    var visibleOrder: [PanelCardID] { order.filter { !hidden.contains($0) } }

    func visibleOrder(for design: PanelDesign, summary: Bool) -> [PanelCardID] {
        if design == .ember && summary {
            // 概览的额度和趋势固定展示，明细和经典版仍读取用户原有布局。
            return isVisible(.resetCards) ? [.quota, .tokens, .resetCards] : [.quota, .tokens]
        }
        return order(for: design).filter(isVisible)
    }
    func isVisible(_ id: PanelCardID) -> Bool { !hidden.contains(id) }
    func isExpanded(_ id: PanelCardID) -> Bool { !collapsed.contains(id) }

    mutating func setExpanded(_ expanded: Bool, for id: PanelCardID) {
        guard Self.collapsible.contains(id) else { return }
        if id == .quotaHistory { useEmberHistoryDefault = false }
        if expanded { collapsed.remove(id) } else { collapsed.insert(id) }
    }

    mutating func setVisible(_ visible: Bool, for id: PanelCardID) {
        if visible { hidden.remove(id) } else { hidden.insert(id) }
    }

    mutating func move(_ id: PanelCardID, direction: PanelCardMoveDirection, design: PanelDesign = .classic) {
        guard let index = order(for: design).firstIndex(of: id) else { return }
        move(id, toInsertionIndex: index + (direction == .up ? -1 : 2), design: design)
    }

    /// 插入位置按拖动前的行计算，最后一行之后的位置等于行数。
    @discardableResult
    mutating func move(_ id: PanelCardID, toInsertionIndex insertion: Int, design: PanelDesign = .classic) -> Bool {
        var updated = order(for: design)
        guard (0...updated.count).contains(insertion), let index = updated.firstIndex(of: id) else { return false }
        let destination = insertion > index ? insertion - 1 : insertion
        guard destination != index else { return false }
        updated.remove(at: index)
        updated.insert(id, at: destination)
        explicitEmberOrder = design == .ember && updated == PanelCardID.allCases
        order = design == .ember && updated == Self.emberOrder ? PanelCardID.allCases : updated
        return true
    }

    // MARK: 持久化

    func encoded() -> Data? {
        let payload: [String: Any] = [
            "explicitEmberOrder": explicitEmberOrder,
            "useEmberHistoryDefault": useEmberHistoryDefault,
            "order": order.map(\.rawValue),
            "hidden": hidden.map(\.rawValue).sorted(),
            "collapsed": collapsed.map(\.rawValue).sorted()
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    static func decoded(from data: Data) -> PanelCardLayout? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var rawOrder = payload["order"] as? [String] else { return nil }
        var rawHidden = payload["hidden"] as? [String] ?? []
        var rawCollapsed = payload["collapsed"] as? [String]
        // 趋势并入本机用量。旧布局仅两张卡都隐藏时继续隐藏，位置和折叠优先沿用本机用量。
        if rawOrder.contains("daily") {
            let tokens = PanelCardID.tokens.rawValue
            if !rawHidden.contains("daily") { rawHidden.removeAll { $0 == tokens } }
            if rawOrder.contains(tokens) {
                rawOrder.removeAll { $0 == "daily" }
            } else {
                rawOrder = rawOrder.map { $0 == "daily" ? tokens : $0 }
                rawCollapsed = rawCollapsed?.map { $0 == "daily" ? tokens : $0 }
            }
        }
        let order = rawOrder.compactMap(PanelCardID.init(rawValue:))
        // 未知 ID 直接判无效回退默认；缺卡片由 init 规范化补齐。
        guard order.count == rawOrder.count else { return nil }
        let hidden = Set(rawHidden.compactMap(PanelCardID.init(rawValue:)))
        // 旧版没有 collapsed 字段。显式保存的空数组代表用户选择全部展开。
        let collapsed = rawCollapsed.map { Set($0.compactMap(PanelCardID.init(rawValue:))) }
        var result = PanelCardLayout(order: order, hidden: hidden, collapsed: collapsed ?? defaultCollapsed)
        // 旧布局保留原来的开合选择，显式展开过的周期也不再自动收起。
        result.useEmberHistoryDefault = (payload["useEmberHistoryDefault"] as? Bool == true) && result.isExpanded(.quotaHistory)
        result.explicitEmberOrder = payload["explicitEmberOrder"] as? Bool == true
        return result
    }

    static func load(store: UserDefaults = .standard) -> PanelCardLayout {
        guard let data = store.data(forKey: defaultsKey), let layout = decoded(from: data) else { return .default }
        return layout
    }

    func save(store: UserDefaults = .standard) {
        guard let data = encoded() else { return }
        store.set(data, forKey: Self.defaultsKey)
    }
}

private final class PanelCardSettingsButton: NSButton {
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 49 {
            if isEnabled && !event.isARepeat { performClick(nil) }
            return
        }
        if event.keyCode == 48 {
            let target = event.modifierFlags.contains(.shift) ? previousKeyView : nextKeyView
            if let target, window?.makeFirstResponder(target) == true {
                target.scrollToVisible(target.bounds)
                return
            }
        }
        super.keyDown(with: event)
    }
}

private final class PanelCardSettingsRow: NSStackView {
    enum DropEdge { case top, bottom }

    let id: PanelCardID
    let checkbox: NSButton
    let up: NSButton
    let down: NSButton
    let titleLabel: NSTextField
    let handle: NSImageView
    private weak var editor: PanelCardSettingsView?
    var isDragging = false { didSet { if oldValue != isDragging { needsDisplay = true } } }
    var dropEdge: DropEdge? { didSet { if oldValue != dropEdge { needsDisplay = true } } }

    init(id: PanelCardID, checkbox: NSButton, up: NSButton, down: NSButton, editor: PanelCardSettingsView) {
        self.id = id
        self.checkbox = checkbox
        self.up = up
        self.down = down
        self.editor = editor
        titleLabel = NSTextField(labelWithString: id.title)
        handle = NSImageView(image: NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil) ?? NSImage())
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 4
        translatesAutoresizingMaskIntoConstraints = false

        handle.contentTintColor = .secondaryLabelColor
        handle.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        handle.toolTip = "拖动排序"
        handle.setAccessibilityElement(false)
        handle.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 11)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setAccessibilityElement(false)
        for view in [handle, checkbox, titleLabel, NSView(), up, down] { addArrangedSubview(view) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            handle.widthAnchor.constraint(equalToConstant: 16),
            handle.heightAnchor.constraint(equalToConstant: 24)
        ])
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return nil }
        let local = convert(point, from: parent)
        guard bounds.contains(local) else { return nil }
        return button(at: local) ?? self
    }

    private func button(at point: NSPoint) -> NSButton? { [checkbox, up, down].first { $0.frame.contains(point) } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(NSRect(x: bounds.minX, y: bounds.minY, width: max(0, checkbox.frame.minX - bounds.minX),
            height: bounds.height), cursor: .openHand)
        addCursorRect(NSRect(x: checkbox.frame.maxX, y: bounds.minY, width: max(0, up.frame.minX - checkbox.frame.maxX),
            height: bounds.height), cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard button(at: point) == nil else { return }
        editor?.beginDrag(id, at: event.locationInWindow, startedOnTitle: titleLabel.frame.contains(point))
    }
    override func mouseDragged(with event: NSEvent) { editor?.updateDrag(at: event.locationInWindow) }
    override func mouseUp(with event: NSEvent) { editor?.finishDrag(at: event.locationInWindow) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isDragging {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        if let dropEdge {
            let y = ((dropEdge == .top) == isFlipped) ? bounds.minY : bounds.maxY - 2
            NSColor.controlAccentColor.setFill()
            NSRect(x: bounds.minX + 2, y: y, width: max(0, bounds.width - 4), height: 2).fill()
        }
    }
}

// 卡片设置即时保存，撤销恢复的状态只在本次设置页内有效。
final class PanelCardSettingsView: NSView {
    private static let dragThreshold: CGFloat = 4

    private struct Drag {
        let id: PanelCardID
        let start: NSPoint
        let startedOnTitle: Bool
        var active = false
    }

    private(set) var layout: PanelCardLayout
    var onChange: ((PanelCardLayout) -> Void)?
    var onFinish: (() -> Void)?
    private let rowsStack: NSStackView
    private var rows: [PanelCardID: PanelCardSettingsRow] = [:]
    private var drag: Drag?
    private let finishButton = PanelCardSettingsButton(frame: .zero)
    private let resetButton = PanelCardSettingsButton(frame: .zero)
    private var layoutBeforeReset: PanelCardLayout?
    private var tagToID: [Int: PanelCardID] = [:]

    private let design: PanelDesign
    private var displayedOrder: [PanelCardID] { layout.order(for: design) }
    var initialKeyView: NSView { displayedOrder.first.flatMap { rows[$0]?.checkbox } ?? finishButton }

    func focusInitialControlIfNeeded() {
        guard let window else { return }
        if let responder = window.firstResponder as? NSView, responder.isDescendant(of: self) { return }
        let control = initialKeyView
        if window.makeFirstResponder(control) { control.scrollToVisible(control.bounds) }
    }

    init(layout: PanelCardLayout, design: PanelDesign = .classic) {
        self.design = design
        self.layout = layout
        rowsStack = NSStackView()
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 6
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor),
            root.leadingAnchor.constraint(equalTo: leadingAnchor),
            root.trailingAnchor.constraint(equalTo: trailingAnchor),
            root.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        let title = NSTextField(labelWithString: "卡片显示与排序")
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        Self.pinFullWidth(title, to: root)

        let hint = NSTextField(wrappingLabelWithString: design == .ember
            ? "拖动排序，自动保存。概览固定显示额度和用量趋势。"
            : "拖动调整顺序。改动自动保存，隐藏后仍会更新。")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .secondaryLabelColor
        PanelCardSettingsView.pinFullWidth(hint, to: root)

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 2
        rowsStack.translatesAutoresizingMaskIntoConstraints = false
        PanelCardSettingsView.pinFullWidth(rowsStack, to: root)

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 6
        footer.translatesAutoresizingMaskIntoConstraints = false
        resetButton.target = self
        resetButton.action = #selector(resetPressed)
        resetButton.bezelStyle = .rounded
        finishButton.title = "完成"
        finishButton.target = self
        finishButton.action = #selector(finishPressed)
        finishButton.keyEquivalent = "\r"
        finishButton.keyEquivalentModifierMask = []
        finishButton.bezelStyle = .rounded
        finishButton.toolTip = "完成（Esc）"
        finishButton.setAccessibilityLabel("完成卡片设置")
        finishButton.setAccessibilityHelp("也可按 Escape 键完成")
        footer.addArrangedSubview(resetButton)
        footer.addArrangedSubview(NSView())
        footer.addArrangedSubview(finishButton)
        PanelCardSettingsView.pinFullWidth(footer, to: root)

        rebuildRows()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func pinFullWidth(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    func introduce() {
        PanelMotion.cascade(rowsStack.arrangedSubviews, ember: design == .ember)
        PanelMotion.reveal(finishButton)
    }

    private func rebuildRows(highlighting moved: PanelCardID? = nil) {
        cancelDragIfNeeded()
        finishButton.nextKeyView = nil
        resetButton.nextKeyView = nil
        for (_, row) in rows {
            row.checkbox.nextKeyView = nil
            row.up.nextKeyView = nil
            row.down.nextKeyView = nil
        }
        for view in rowsStack.arrangedSubviews {
            rowsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rows = [:]
        for (index, id) in displayedOrder.enumerated() {
            let checkbox = PanelCardSettingsButton(checkboxWithTitle: "", target: self, action: #selector(toggleVisible(_:)))
            checkbox.font = .systemFont(ofSize: 11)
            checkbox.tag = index
            checkbox.setAccessibilityLabel("显示\(id.title)")
            let up = makeArrow("arrow.up", label: "上移\(id.title)", tag: index, action: #selector(moveRowUp(_:)))
            let down = makeArrow("arrow.down", label: "下移\(id.title)", tag: index, action: #selector(moveRowDown(_:)))
            let row = PanelCardSettingsRow(id: id, checkbox: checkbox, up: up, down: down, editor: self)
            Self.pinFullWidth(row, to: rowsStack)
            rows[id] = row
        }
        tagToID = displayedOrder.enumerated().reduce(into: [:]) { $0[$1.offset] = $1.element }
        refreshRowStates()
        // 行内控件必须始终画在命中位置。拖动和键盘排序只在目标行淡出高光。
        if let moved, let row = rows[moved], PanelMotion.enabled {
            row.wantsLayer = true
            row.layer?.cornerRadius = 5
            if let layer = row.layer {
                let tint = design == .ember ? PanelVisuals.rgb(0xD37633) : NSColor.controlAccentColor
                PanelMotion.animate(layer, "backgroundColor", from: tint.withAlphaComponent(0.25).cgColor,
                                    to: NSColor.clear.cgColor, duration: PanelMotion.travel, key: "reorder")
            }
        }
    }

    private func makeArrow(_ symbol: String, label: String, tag: Int, action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium)) ?? NSImage()
        let button = PanelCardSettingsButton(image: image, target: self, action: action)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.contentTintColor = .labelColor
        button.tag = tag
        button.toolTip = label
        button.setAccessibilityLabel(label)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 26),
            button.heightAnchor.constraint(equalToConstant: 24)
        ])
        return button
    }

    private func refreshRowStates() {
        let order = displayedOrder
        var keyChain: [NSButton] = []
        for (index, id) in order.enumerated() {
            guard let row = rows[id] else { continue }
            let visible = layout.isVisible(id)
            row.checkbox.state = visible ? .on : .off
            row.titleLabel.textColor = visible ? .labelColor : .secondaryLabelColor
            row.up.isEnabled = index > 0
            row.down.isEnabled = index < order.count - 1
            keyChain.append(contentsOf: [row.checkbox, row.up, row.down].filter(\.isEnabled))
            if !row.up.isEnabled { row.up.nextKeyView = nil }
            if !row.down.isEnabled { row.down.nextKeyView = nil }
        }
        resetButton.title = layoutBeforeReset == nil ? "恢复默认卡片布局" : "撤销恢复"
        resetButton.setAccessibilityLabel(resetButton.title)
        resetButton.isEnabled = layoutBeforeReset != nil || layout != .default
        if resetButton.isEnabled {
            keyChain.append(resetButton)
        } else {
            resetButton.nextKeyView = nil
        }
        keyChain.append(finishButton)
        for (index, view) in keyChain.enumerated() {
            view.nextKeyView = keyChain[(index + 1) % keyChain.count]
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { cancelDragIfNeeded() }
        super.viewWillMove(toWindow: newWindow)
    }

    fileprivate func beginDrag(_ id: PanelCardID, at point: NSPoint, startedOnTitle: Bool) {
        cancelDragIfNeeded()
        drag = Drag(id: id, start: point, startedOnTitle: startedOnTitle)
    }

    fileprivate func updateDrag(at point: NSPoint) {
        guard let drag else { return }
        if !drag.active {
            guard hypot(point.x - drag.start.x, point.y - drag.start.y) >= Self.dragThreshold else { return }
            self.drag?.active = true
            rows[drag.id]?.isDragging = true
        }

        let insertion = insertionIndex(at: point)
        let source = displayedOrder.firstIndex(of: drag.id)
        let target: PanelCardSettingsRow?
        let edge: PanelCardSettingsRow.DropEdge
        if let insertion, let source, insertion != source, insertion != source + 1 {
            let last = insertion == displayedOrder.count
            target = last ? displayedOrder.last.flatMap { rows[$0] } : rows[displayedOrder[insertion]]
            edge = last ? .bottom : .top
        } else {
            target = nil
            edge = .top
        }
        for row in rows.values { row.dropEdge = row === target ? edge : nil }
        let cursor: NSCursor = insertion == nil ? .operationNotAllowed : .closedHand
        cursor.set()
    }

    fileprivate func finishDrag(at point: NSPoint) {
        guard let drag else { return }
        let insertion = drag.active ? insertionIndex(at: point) : nil
        cancelDragIfNeeded()
        if !drag.active {
            if drag.startedOnTitle, hypot(point.x - drag.start.x, point.y - drag.start.y) < Self.dragThreshold,
               let row = rows[drag.id], row.titleLabel.visibleRect.contains(row.titleLabel.convert(point, from: nil)) {
                row.checkbox.window?.makeFirstResponder(row.checkbox)
                row.checkbox.performClick(nil)
            }
            return
        }
        guard let insertion, layout.move(drag.id, toInsertionIndex: insertion, design: design) else { return }
        layoutBeforeReset = nil
        rebuildRows(highlighting: drag.id)
        if let checkbox = rows[drag.id]?.checkbox, checkbox.window?.makeFirstResponder(checkbox) == true {
            checkbox.scrollToVisible(checkbox.bounds)
        }
        onChange?(layout)
    }

    @discardableResult
    func cancelDragIfNeeded() -> Bool {
        guard let drag else { return false }
        self.drag = nil
        rows[drag.id]?.isDragging = false
        for row in rows.values where row.dropEdge != nil { row.dropEdge = nil }
        if drag.active { NSCursor.arrow.set() }
        return true
    }

    private func insertionIndex(at point: NSPoint) -> Int? {
        guard window?.isVisible == true else { return nil }
        let location = rowsStack.convert(point, from: nil)
        guard rowsStack.visibleRect.contains(location) else { return nil }
        return rowsStack.arrangedSubviews.firstIndex { row in
            rowsStack.isFlipped ? location.y < row.frame.midY : location.y > row.frame.midY
        } ?? displayedOrder.count
    }

    func verifyDragForPreview() -> Bool {
        let topGroup: [PanelCardID] = design == .ember ? [.tokens, .resetCards, .tibo] : [.resetCards, .tibo, .tokens]
        guard layout == .default, let window, let first = rows[.quota], let middle = rows[topGroup[2]] else { return false }
        let originalOnChange = onChange
        var commits = 0
        onChange = { value in
            commits += 1
            originalOnChange?(value)
        }
        defer {
            cancelDragIfNeeded()
            onChange = originalOnChange
        }

        func position(_ view: NSView, fromTop fraction: CGFloat = 0.5) -> NSPoint {
            let y = view.bounds.minY + view.bounds.height * (view.isFlipped ? fraction : 1 - fraction)
            return view.convert(NSPoint(x: view.bounds.midX, y: y), to: nil)
        }
        @discardableResult
        func send(_ type: NSEvent.EventType, at point: NSPoint) -> Bool {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { return false }
            window.sendEvent(event)
            return true
        }

        window.contentView?.layoutSubtreeIfNeeded()
        let start = position(first.titleLabel)
        let end = position(middle, fromTop: 0.75)
        guard send(.leftMouseDown, at: start), send(.leftMouseDragged, at: end),
              drag?.active == true, layout == .default, middle.isDragging == false,
              rows[.quota]?.isDragging == true, rows[.quotaHistory]?.dropEdge == .top,
              send(.leftMouseUp, at: end) else { return false }
        guard displayedOrder == topGroup + [.quota, .quotaHistory, .tools, .response, .cache],
              layout.hidden.isEmpty, layout.collapsed == PanelCardLayout.defaultCollapsed,
              commits == 1, drag == nil, let moved = rows[.quota], let newFirst = rows[topGroup[0]] else { return false }

        window.contentView?.layoutSubtreeIfNeeded()
        let handle = position(moved.handle)
        let top = position(newFirst, fromTop: 0.25)
        guard send(.leftMouseDown, at: handle), send(.leftMouseDragged, at: top),
              newFirst.dropEdge == .top, send(.leftMouseUp, at: top),
              layout == .default, commits == 2, let restored = rows[.quota], let restoredMiddle = rows[topGroup[2]] else { return false }

        window.contentView?.layoutSubtreeIfNeeded()
        let handleAtTop = position(restored.handle)
        let rowCenter = position(restoredMiddle, fromTop: 0.75)
        guard send(.leftMouseDown, at: handleAtTop), send(.leftMouseDragged, at: rowCenter),
              drag?.active == true,
              let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                  context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                  isARepeat: false, keyCode: 53) else { return false }
        NSApp.sendEvent(escape)
        guard drag == nil, self.window === window, send(.leftMouseUp, at: rowCenter),
              layout == .default, commits == 2, rows.values.allSatisfy({ !$0.isDragging && $0.dropEdge == nil }) else { return false }

        let outside = NSPoint(x: -20, y: rowCenter.y)
        guard send(.leftMouseDown, at: handleAtTop), send(.leftMouseDragged, at: rowCenter),
              drag?.active == true, send(.leftMouseDragged, at: outside),
              rows.values.allSatisfy({ $0.dropEdge == nil }), send(.leftMouseUp, at: outside) else { return false }
        guard layout == .default, commits == 2, drag == nil else { return false }

        let title = position(restored.titleLabel)
        guard send(.leftMouseDown, at: handleAtTop), send(.leftMouseUp, at: handleAtTop),
              layout == .default, commits == 2,
              send(.leftMouseDown, at: title), send(.leftMouseUp, at: title),
              layout.hidden == [.quota], commits == 3,
              send(.leftMouseDown, at: title), send(.leftMouseUp, at: title) else { return false }
        guard layout == .default, commits == 4 else { return false }

        // 从首行拖至末行，在动效期间用实际显示位置检查复选框和上下移按钮。
        guard let last = rows[.cache] else { return false }
        let bottom = position(last, fromTop: 0.75)
        guard send(.leftMouseDown, at: handleAtTop), send(.leftMouseDragged, at: bottom),
              send(.leftMouseUp, at: bottom), displayedOrder.last == .quota,
              let destination = rows[.quota], let head = rows[topGroup[0]],
              window.firstResponder === destination.checkbox,
              (destination.layer?.animation(forKey: "panel.reorder") != nil) == PanelMotion.enabled else { return false }
        window.contentView?.layoutSubtreeIfNeeded()
        CATransaction.flush()
        let dropped = Date()
        for delay in [0.040, 0.086, 0.150] {
            RunLoop.main.run(until: dropped + delay)
            for row in rows.values {
                let target = row.layer?.position.y ?? 0
                let delta = (row.layer?.presentation()?.position.y ?? target) - target
                for button in [row.checkbox, row.up, row.down] where button.isEnabled {
                    var point = position(button)
                    point.y += rowsStack.isFlipped ? -delta : delta
                    guard window.contentView?.hitTest(point) === button else {
                        print("Settings visual hit mismatch", delay, row.id, point, delta)
                        return false
                    }
                }
            }
        }
        let back = position(head, fromTop: 0.25)
        return send(.leftMouseDown, at: position(destination.handle)) && send(.leftMouseDragged, at: back) &&
            send(.leftMouseUp, at: back) && layout == .default && commits == 6
    }

    @objc private func toggleVisible(_ sender: NSButton) {
        guard let id = tagToID[sender.tag] else { return }
        layout.setVisible(sender.state == .on, for: id)
        if let row = rows[id] {
            PanelMotion.reveal(row.titleLabel, duration: PanelMotion.quick)
            PanelMotion.press(sender)
        }
        layoutBeforeReset = nil
        refreshRowStates()
        onChange?(layout)
    }

    // 命名避开 NSResponder 的 moveUp:/moveDown:，否则 #selector 二义。
    @objc private func moveRowUp(_ sender: NSButton) { move(tagToID[sender.tag], direction: .up) }
    @objc private func moveRowDown(_ sender: NSButton) { move(tagToID[sender.tag], direction: .down) }

    private func move(_ id: PanelCardID?, direction: PanelCardMoveDirection) {
        guard let id = id else { return }
        layout.move(id, direction: direction, design: design)
        layoutBeforeReset = nil
        rebuildRows(highlighting: id)
        if let row = rows[id] {
            let sameDirection = direction == .up ? row.up : row.down
            let opposite = direction == .up ? row.down : row.up
            let next = sameDirection.isEnabled ? sameDirection : opposite
            if next.window?.makeFirstResponder(next) == true { next.scrollToVisible(next.bounds) }
        }
        onChange?(layout)
    }

    @objc private func resetPressed() {
        if let previous = layoutBeforeReset {
            layout = previous
            layoutBeforeReset = nil
        } else {
            guard layout != .default else { return }
            layoutBeforeReset = layout
            layout = .default
        }
        rebuildRows()
        introduce()
        onChange?(layout)
    }

    @objc private func finishPressed() { onFinish?() }
}
