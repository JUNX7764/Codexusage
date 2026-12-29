import AppKit

/// 面板内容容器（popover 根视图）：底栏退出按钮移除后 ⌘Q 失去常驻 responder，
/// 在此兜底拦截面板窗口内的 ⌘Q；其余按键（含刷新按钮的 ⌘R）交还 super 走默认 responder 链。
final class PanelRootView: NSView {
    var quitHandler: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "q" {
            quitHandler?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 更新可用圆点：6pt accent 色圆点，越出版本胶囊边界 2pt 纯展示（hitTest 返回 nil 不参与命中）。
private final class AccentDotView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 3
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = PanelAccent.codex.color.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class PanelFooterView: NSView {
    static func versionButton(model: UsagePanelModel, target: UsagePanelController, ember: Bool) -> PanelActionButton {
        // 版本胶囊：PanelActionButton 直构（不走 buttonFactory），pillNeutral 常驻 6% 灰底 + 指向光标
        let versionAttr = NSAttributedString(string: model.version, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: ember ? EmberPalette.muted : NSColor.labelColor
        ])
        let version = PanelActionButton(frame: .zero)
        version.style = ember ? .darkHeader : .pillNeutral
        version.pointingHandCursor = true
        version.target = target
        version.action = #selector(UsagePanelController.requestUpdateCheck)
        version.translatesAutoresizingMaskIntoConstraints = false
        version.wantsLayer = true
        version.layer?.cornerRadius = 12
        version.alignment = .center
        version.setButtonType(.momentaryChange)
        version.isBordered = false
        version.focusRingType = .none
        (version.cell as? NSButtonCell)?.highlightsBy = []
        version.cell?.wraps = false
        version.attributedTitle = versionAttr
        if !ember { version.toolTip = "\(model.version) · 点击检查更新" }
        version.setAccessibilityLabel("\(model.version)，点击检查更新")
        version.identifier = NSUserInterfaceItemIdentifier(ember ? "CodexRole.header.version" : "CodexRole.footer.version")
        let padding: CGFloat = ember ? (model.updateItem == nil ? 10 : 16) : 20
        NSLayoutConstraint.activate([
            version.widthAnchor.constraint(equalToConstant: ceil(versionAttr.size().width) + padding),
            version.heightAnchor.constraint(equalToConstant: 24)
        ])

        // 圆点完整留在按钮圆角内，避免在不同系统版本上被裁成一小段。
        let dot = AccentDotView()
        dot.isHidden = model.updateItem == nil
        version.addSubview(dot)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            dot.topAnchor.constraint(equalTo: version.topAnchor, constant: 2),
            dot.trailingAnchor.constraint(equalTo: version.trailingAnchor, constant: -4)
        ])
        return version
    }

    init(model: UsagePanelModel, updateMessage: String?, target: UsagePanelController,
         started: TimeInterval?, receipt: PanelRefreshResult?,
         buttonFactory: (NSMenuItem, PanelActionButton.Style, String?) -> PanelActionButton) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let root = PanelUI.stack(spacing: 8)
        // 单行 meta：版本胶囊（左）+ 更新圆点 + 弹性空隙 + 更新时间 + 刷新 pill（右）
        let meta = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 8)

        if target.canToggleEmberDetails {
            let more = PanelActionButton(frame: .zero)
            let summary = target.showingEmberSummary
            let title = summary ? "查看明细" : "收起明细"
            more.isBordered = false
            more.wantsLayer = true
            more.layer?.cornerRadius = 9
            more.style = .emberDetails
            more.pointingHandCursor = true
            more.translatesAutoresizingMaskIntoConstraints = false
            more.capturesContentClicks = true
            more.setButtonType(.momentaryChange)
            (more.cell as? NSButtonCell)?.highlightsBy = []
            _ = PanelButtonLabel(in: more, title: title, font: .systemFont(ofSize: 12.5, weight: .semibold),
                                 color: EmberPalette.ink, symbol: summary ? "chevron.down" : "chevron.up",
                                 size: 10, gap: 6)
            more.identifier = .init("CodexRole.footer.details")
            more.setAccessibilityExpanded(!summary)
            more.target = target
            more.action = #selector(UsagePanelController.toggleEmberDetails)
            more.widthAnchor.constraint(equalToConstant: 88).isActive = true
            more.heightAnchor.constraint(equalToConstant: 28).isActive = true
            meta.addArrangedSubview(more)
        } else if !target.usesEmber {
            meta.addArrangedSubview(Self.versionButton(model: model, target: target, ember: false))
        }

        meta.addArrangedSubview(PanelUI.spacer())

        // 具体原因已在额度卡或汇总中提供；页脚保留上次成功时间及可访问的详情。
        let updatedAt: NSView
        if target.usesEmber && model.refreshInFlight {
            updatedAt = PanelUI.label("刷新中…", size: 11, weight: .medium, color: EmberPalette.secondary, wrapping: false)
        } else if let receipt, !model.refreshInFlight, !receipt.failures.isEmpty {
            let action = #selector(UsagePanelController.revealRefreshFailure)
            let item = NSMenuItem(title: receipt.text, action: action, keyEquivalent: "")
            let button = buttonFactory(item, .plain, nil)
            button.action = action
            button.pointingHandCursor = true
            button.cell?.wraps = false
            button.attributedTitle = NSAttributedString(string: receipt.text, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: target.usesEmber ? EmberPalette.error : button.material.accent
            ])
            button.toolTip = receipt.failures.flatMap(\.details).joined(separator: "\n")
            button.setAccessibilityLabel(receipt.text.replacingOccurrences(of: " ›", with: "，查看原因"))
            updatedAt = button
        } else if let receipt, !model.refreshInFlight, model.refreshFailures.isEmpty, model.quotaErrorLine == nil {
            updatedAt = PanelUI.label(receipt.text, size: 11, weight: .medium,
                                      color: target.usesEmber ? EmberPalette.success : .labelColor,
                                      wrapping: false, monospacedDigits: true)
        } else if let errorLine = model.quotaErrorLine {
            let status = model.quotaLastOKText.isEmpty ? (target.usesEmber ? "额度未更新" : "—") : "上次 \(model.quotaLastOKText)"
            updatedAt = PanelUI.label(status, size: 11, color: .secondaryLabelColor, wrapping: false, monospacedDigits: true)
            updatedAt.toolTip = errorLine
            updatedAt.setAccessibilityLabel("额度未更新")
            updatedAt.setAccessibilityHelp(errorLine)
        } else if !model.quotaLastOKText.isEmpty {
            updatedAt = PanelUI.label("额度 \(model.quotaLastOKText) 更新", size: 11, color: .secondaryLabelColor, wrapping: false, monospacedDigits: true)
        } else {
            updatedAt = PanelUI.label("—", size: 11, color: .secondaryLabelColor, wrapping: false)
        }
        updatedAt.identifier = NSUserInterfaceItemIdentifier("CodexRole.footer.updatedAt")
        if let label = updatedAt as? NSTextField { label.allowsExpansionToolTips = true }
        meta.addArrangedSubview(updatedAt)

        // 刷新 pill：工厂产出 .subtleAccent 底后再加工；⌘R 已由 makeActionButton 透传
        let compact = target.usesEmber
        let refresh = buttonFactory(model.refreshItem, compact ? .plain : .subtleAccent, nil)
        refresh.identifier = PanelActionButton.refreshID
        refresh.alignment = .center
        refresh.cell?.wraps = false
        let refreshText = "刷新"
        refresh.isEnabled = !model.refreshInFlight
        refresh.setAccessibilityLabel(refreshText)
        if compact {
            refresh.title = ""
            refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: refreshText)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            refresh.imagePosition = .imageOnly
            let error = receipt?.failures.isEmpty == false || model.quotaErrorLine != nil
            let ready = !model.refreshInFlight && receipt != nil
            let symbol = error ? "exclamationmark.circle" : "checkmark"
            if ready {
                refresh.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
                refresh.toolTip = error ? "重新刷新" : "已刷新，点击再次刷新"
            }
            refresh.contentTintColor = ready ? (error ? EmberPalette.error : EmberPalette.success) :
                PanelUI.foreground(.secondaryLabelColor)
            refresh.pointingHandCursor = true
        } else {
            refresh.attributedTitle = Self.refreshAttributedTitle(refreshText, button: refresh)
            refresh.appearanceChangeHandler = { [weak refresh] in
                guard let refresh else { return }
                refresh.attributedTitle = Self.refreshAttributedTitle(refreshText, button: refresh)
            }
        }
        // 预留刷新中状态的宽度，避免请求开始时挤动时间和版本。
        NSLayoutConstraint.activate([
            refresh.widthAnchor.constraint(equalToConstant: compact ? 28 : 84),
            refresh.heightAnchor.constraint(equalToConstant: 28)
        ])
        if model.refreshInFlight {
            let elapsed = started.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0.2
            refresh.setAccessibilityLabel("刷新中…")
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, 0.2 - elapsed)) { [weak refresh] in
                guard let refresh, refresh.window?.isVisible == true, !refresh.isEnabled,
                      !compact || PanelMotion.enabled else { return }
                refresh.appearanceChangeHandler = nil
                // 禁用的 NSButtonCell 会再次淡化文字。用独立状态行保证提示可读，
                // 禁用、快捷键和辅助功能语义仍归原按钮，整组宽度由实际内容决定。
                refresh.image = nil
                refresh.title = ""
                refresh.alphaValue = 1
                refresh.capturesContentClicks = true
                let row = NSStackView()
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 5
                row.translatesAutoresizingMaskIntoConstraints = false
                refresh.addSubview(row)
                NSLayoutConstraint.activate([
                    row.centerYAnchor.constraint(equalTo: refresh.centerYAnchor),
                    row.centerXAnchor.constraint(equalTo: refresh.centerXAnchor)
                ])
                if PanelMotion.enabled {
                    let indicator = NSProgressIndicator()
                    indicator.style = .spinning
                    indicator.controlSize = .small
                    indicator.setAccessibilityElement(false)
                    row.addArrangedSubview(indicator)
                    NSLayoutConstraint.activate([
                        indicator.widthAnchor.constraint(equalToConstant: 12),
                        indicator.heightAnchor.constraint(equalToConstant: 12)
                    ])
                    indicator.startAnimation(nil)
                }
                if !compact {
                    let status = NSTextField(labelWithString: "刷新中…")
                    status.identifier = .init("CodexRole.footer.refreshStatus")
                    status.font = .systemFont(ofSize: 12, weight: .medium)
                    status.textColor = .labelColor
                    status.setAccessibilityElement(false)
                    row.addArrangedSubview(status)
                }
            }
        }
        meta.addArrangedSubview(refresh)

        PanelUI.addFullWidth(meta, to: root)

        if let message = updateMessage {
            // 含"失败"/"错误"/"无法"关键词用红色，其余用次要色
            let isError = message.contains("失败") || message.contains("错误") || message.contains("无法")
            let msgColor: NSColor = isError ? .systemRed : .secondaryLabelColor
            let label = PanelUI.label(message, size: 11, color: msgColor)
            root.addArrangedSubview(label)
        }

        addSubview(root)
        PanelUI.pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 合成「icon + 文字」标题（不走 NSButton imagePosition=.imageLeft 的默认排布）：
    /// arrow.clockwise（pointSize 11、medium）经 NSTextAttachment 合入，附件 bounds 按
    /// capHeight 光学垂直居中；icon 经 palette 预着色 accent，与文字间距用空格 + kern 微调
    /// 约 4pt；合成串不留尾部空格。文字 12pt medium accent 色。
    private static func refreshAttributedTitle(_ text: String, button: PanelActionButton) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let color = button.material.accent
        var accent = color
        button.effectiveAppearance.performAsCurrentDrawingAppearance {
            accent = NSColor(cgColor: color.cgColor) ?? color
        }
        let symbol = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [accent]))
        let attachment = NSTextAttachment()
        let iconSize = symbol?.size ?? .zero
        attachment.image = symbol
        attachment.bounds = CGRect(x: 0, y: (font.capHeight - iconSize.height) / 2,
                                   width: iconSize.width, height: iconSize.height)
        let title = NSMutableAttributedString(attachment: attachment)
        // 间距只用一个空格字符：版面 ~3.2pt + icon/字形侧承留 ≈ 6pt 视觉（macOS 原生
        // icon+文字工具栏间距档）；不加 kern——实测会把视觉间距推到 ~8pt
        title.append(NSAttributedString(string: " ", attributes: [.font: font]))
        title.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: accent]))
        return title
    }

}
