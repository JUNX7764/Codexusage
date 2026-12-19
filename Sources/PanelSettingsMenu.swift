import AppKit

/// 标准菜单项保留原生子菜单、勾选和键盘行为。自定义颜色在高亮时须跟随系统文字色。
protocol NativeMenuTitles {
    var normal: NSAttributedString { get }
    var highlighted: NSAttributedString { get }
}

extension AccountMenuEntry: NativeMenuTitles {}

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
    private static let valueEdge: CGFloat = {
        func widest(_ values: [String], font: NSFont) -> CGFloat {
            ceil(values.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0)
        }
        let labels = [designTitle, backgroundTitle]
        let choices = PanelDesign.allCases.map(\.title) + PanelBackgroundStyle.allCases.map(\.menuTitle)
        return widest(labels, font: nameFont) + 44 + widest(choices, font: valueFont)
    }()

    static func choice(_ name: String, value: String, submenu: NSMenu, enabled: Bool = true) -> NSMenuItem {
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: valueEdge)]
        style.lineBreakMode = .byTruncatingTail
        func title(highlighted: Bool) -> NSAttributedString {
            let primary: NSColor = highlighted ? .selectedMenuItemTextColor : .textColor
            let secondary: NSColor = highlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
            let text = NSMutableAttributedString(string: name + "\t", attributes: [
                .font: nameFont, .foregroundColor: primary, .paragraphStyle: style
            ])
            text.append(NSAttributedString(string: value, attributes: [
                .font: valueFont, .foregroundColor: secondary, .paragraphStyle: style
            ]))
            return text
        }

        let titles = Self(normal: title(highlighted: false), highlighted: title(highlighted: true))
        let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
        item.representedObject = titles
        item.attributedTitle = titles.normal
        item.submenu = submenu
        item.isEnabled = enabled
        item.setAccessibilityLabel("\(name)，\(value)")
        return item
    }
}
