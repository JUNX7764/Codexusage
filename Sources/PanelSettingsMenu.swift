import AppKit

/// 标准菜单项保留原生子菜单、勾选和键盘行为。自定义颜色在高亮时须跟随系统文字色。
@MainActor
protocol NativeMenuTitles {
    var normal: NSAttributedString { get }
    var highlighted: NSAttributedString { get }
}

extension AccountMenuEntry: NativeMenuTitles {}

@MainActor
struct PanelSettingsMenu: NativeMenuTitles {
    let normal: NSAttributedString
    let highlighted: NSAttributedString

    static func header(_ title: String) -> NSMenuItem {
        let item: NSMenuItem
        if #available(macOS 14.0, *) {
            item = .sectionHeader(title: title)
        } else {
            item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold)
            ])
        }
        item.isEnabled = false
        return item
    }

    static let designTitle = "面板样式"
    static let backgroundTitle = "背景样式"
    private static let nameFont = NSFont.menuFont(ofSize: 0)
    private static let valueFont = NSFont.menuFont(ofSize: nameFont.pointSize - 1)

    // 取全部候选值的最大宽度。切换长短名称时两行共用同一右边缘，箭头列由系统留出。
    private static let columns: NSParagraphStyle = {
        func widest(_ values: [String], font: NSFont) -> CGFloat {
            ceil(values.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0)
        }
        let labels = [designTitle, backgroundTitle]
        let choices = PanelDesign.allCases.map(\.title) + PanelBackgroundStyle.allCases.map(\.menuTitle)
        let valueEdge = widest(labels, font: nameFont) + 44 + widest(choices, font: valueFont)
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: valueEdge)]
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    static func choice(_ name: String, value: String, submenu: NSMenu, enabled: Bool = true) -> NSMenuItem {
        let normal = NSMutableAttributedString(string: name + "\t", attributes: [
            .font: nameFont, .foregroundColor: NSColor.textColor, .paragraphStyle: columns
        ])
        normal.append(NSAttributedString(string: value, attributes: [
            .font: valueFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: columns
        ]))
        let highlighted = NSMutableAttributedString(attributedString: normal)
        highlighted.addAttribute(.foregroundColor, value: NSColor.selectedMenuItemTextColor,
                                 range: NSRange(location: 0, length: highlighted.length))
        let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
        item.representedObject = Self(normal: normal, highlighted: highlighted)
        item.attributedTitle = normal
        item.submenu = submenu
        item.isEnabled = enabled
        item.setAccessibilityLabel("\(name)，\(value)")
        return item
    }
}
