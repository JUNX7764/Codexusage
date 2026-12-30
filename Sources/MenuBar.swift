import AppKit

// MARK: - 菜单栏堆叠两行文字渲染

/// 按界面展示的剩余百分比整数分档；标签与中间档继续使用系统文本色。
enum RemainingColorTier: Equatable {
    case green, normal, orange, red

    init(remaining: Int?) {
        guard let remaining = remaining else { self = .normal; return }
        switch remaining {
        case 80...: self = .green
        case 40..<80: self = .normal
        case 20..<40: self = .orange
        default: self = .red
        }
    }

    private static let greenLight = PanelVisuals.rgb(0x3E8660)
    private static let greenDark = PanelVisuals.rgb(0x96CDA7)
    private static let orangeLight = PanelVisuals.rgb(0xB46539)
    private static let orangeDark = PanelVisuals.rgb(0xE5A37D)
    private static let redLight = PanelVisuals.rgb(0xC8404A)
    private static let redDark = PanelVisuals.rgb(0xF08B94)

    private static let greenDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? greenDark : greenLight
    }
    private static let orangeDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? orangeDark : orangeLight
    }
    private static let redDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? redDark : redLight
    }

    func color(for appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        switch self {
        case .green: return dark ? Self.greenDark : Self.greenLight
        case .normal: return .labelColor
        case .orange: return dark ? Self.orangeDark : Self.orangeLight
        case .red: return dark ? Self.redDark : Self.redLight
        }
    }

    /// 动态颜色：不钉死绘制外观，由系统在每条菜单栏绘制时按该栏外观解析——
    /// 双屏两条栏底色不同（扩展屏全屏深色栏 + 主屏浅色栏）也能各自正确
    func color() -> NSColor {
        switch self {
        case .green: return Self.greenDynamic
        case .normal: return .labelColor
        case .orange: return Self.orangeDynamic
        case .red: return Self.redDynamic
        }
    }
}

/// 菜单栏匀速进度差配色：按「剩余 − 匀速参考」的百分点差分六档，只表达快慢。
/// 与面板用的 `RemainingColorTier`（按剩余量分档）相互独立；新鲜度、报错与未知值
/// 一律走独立的 ⚠ 前缀通道，不借颜色表达。
enum MenuBarPaceTier: Equatable {
    case cyan, green, normal, yellow, orange, red

    /// 匀速参考线：剩余秒数占完整窗口时长的比例换算为整数百分点，
    /// 与 `QuotaPace.fraction` + `Comparison.reference` 同口径；窗口外或时长非法时无参考线。
    static func reference(reset: Date?, duration: TimeInterval, now: Date) -> Int? {
        guard duration.isFinite, duration > 0,
              let seconds = reset?.timeIntervalSince(now),
              seconds.isFinite, seconds > 0, seconds <= duration else { return nil }
        let fraction = (seconds / duration * 1000).rounded() / 1000
        return Int((fraction * 100).rounded())
    }

    static func tier(remaining: Int?, reference: Int?) -> MenuBarPaceTier {
        guard let remaining else { return .normal }
        if remaining == 0 { return .red }
        guard let reference else { return .normal }
        let d = remaining - reference
        if d > 15 { return .cyan }
        if d > 5 { return .green }
        if d >= 0 { return .normal }
        if d >= -5 { return .yellow }
        if d >= -15 { return .orange }
        return .red
    }

    private static let cyanLight = PanelVisuals.rgb(0x0F7D95)
    private static let cyanDark = PanelVisuals.rgb(0x4FD2E8)
    private static let greenLight = PanelVisuals.rgb(0x3E8660)
    private static let greenDark = PanelVisuals.rgb(0x96CDA7)
    private static let yellowLight = PanelVisuals.rgb(0x7D6C00)
    private static let yellowDark = PanelVisuals.rgb(0xF5D833)
    private static let orangeLight = PanelVisuals.rgb(0xB85A14)
    private static let orangeDark = PanelVisuals.rgb(0xF59B45)
    private static let redLight = PanelVisuals.rgb(0xBC1E2D)
    private static let redDark = PanelVisuals.rgb(0xFF6B6B)

    private static let cyanDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? cyanDark : cyanLight
    }
    private static let greenDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? greenDark : greenLight
    }
    private static let yellowDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? yellowDark : yellowLight
    }
    private static let orangeDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? orangeDark : orangeLight
    }
    private static let redDynamic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? redDark : redLight
    }

    func color(for appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        switch self {
        case .cyan: return dark ? Self.cyanDark : Self.cyanLight
        case .green: return dark ? Self.greenDark : Self.greenLight
        case .normal: return .labelColor
        case .yellow: return dark ? Self.yellowDark : Self.yellowLight
        case .orange: return dark ? Self.orangeDark : Self.orangeLight
        case .red: return dark ? Self.redDark : Self.redLight
        }
    }

    /// 动态颜色，由系统在每条菜单栏绘制时按该栏外观解析（同 `RemainingColorTier.color()`）。
    func color() -> NSColor {
        switch self {
        case .cyan: return Self.cyanDynamic
        case .green: return Self.greenDynamic
        case .normal: return .labelColor
        case .yellow: return Self.yellowDynamic
        case .orange: return Self.orangeDynamic
        case .red: return Self.redDynamic
        }
    }
}

enum StackImage {
    struct Line {
        let label: String
        let value: String
        let remaining: Int?
        var paceTier: MenuBarPaceTier? = nil

        /// `paceDuration` 为窗口完整时长；传入时按匀速参考线取六档配色，并把报错、
        /// 无值、算不出参考线都并入 ⚠ 通道。参考线对齐到最后成功采样 `lastOK`：
        /// 两次拉取之间数值不变，速度色也不随时间推移自行跨档；过期或报错保留旧值时同样冻结在采样时刻。
        static func quota(label: String, usedPercent: Double?, stale: Bool, reset: Date?, now: Date,
                          paceDuration: TimeInterval? = nil, error: String? = nil,
                          lastOK: Date? = nil) -> Line {
            let elapsed = reset.map { $0 <= now } == true
            let remaining = elapsed ? nil : Fmt.remaining(usedPercent)
            guard let paceDuration else {
                return Line(label: stale || elapsed ? "⚠ " + label : label,
                            value: remaining.map { "\($0)%" } ?? "--", remaining: remaining)
            }
            let observedNow = lastOK ?? now
            let reference = MenuBarPaceTier.reference(reset: reset, duration: paceDuration, now: observedNow)
            let paceTier = MenuBarPaceTier.tier(remaining: remaining, reference: reference)
            let hasWarning = stale || error != nil || elapsed || remaining == nil || reference == nil
            return Line(label: hasWarning ? "⚠ " + label : label,
                        value: remaining.map { "\($0)%" } ?? "--",
                        remaining: remaining, paceTier: paceTier)
        }
    }

    static func make(line1: Line, line2: Line?, appearance: NSAppearance? = nil, bell: Bool = false) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold)
        func attributed(_ string: String, color: NSColor = .labelColor) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        }
        let warning = attributed("⚠", color: MenuBarPaceTier.orange.color())
        let rows = ([line1] + (line2.map { [$0] } ?? [])).map { line in
            let hasWarning = line.label.hasPrefix("⚠ ")
            let label = attributed(hasWarning ? String(line.label.dropFirst(2)) : line.label)
            // 有速度档位时数字与细条同源取色；旧式直构 Line 回退按剩余量分档。
            let valueColor: NSColor = line.value == "--" ? .tertiaryLabelColor
                : line.paceTier?.color() ?? RemainingColorTier(remaining: line.remaining).color()
            return (hasWarning: hasWarning, label: label, value: attributed(line.value, color: valueColor),
                    valueColor: valueColor)
        }
        // 每行按实际字形排。警告和第三位数字只在需要时占空间。
        let warningWidth = ceil(warning.size().width) + 1
        let positions = rows.map { row -> (label: CGFloat, value: CGFloat, end: CGFloat) in
            let start: CGFloat = row.hasWarning ? warningWidth : 0
            let value = start + ceil(row.label.size().width) + 1
            return (start, value, value + ceil(row.value.size().width))
        }
        let valueRight = positions.map(\.end).max() ?? 0
        let bellInk = NSColor(name: nil) { appearance in
            PanelVisuals.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0x79BCFF : 0x0063C7)
        }
        let glyph = bell ? NSImage(systemSymbolName: "bell.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
                .applying(.init(paletteColors: [bellInk]))) : nil
        // 铃铛独占最左侧一列，警告、标签和数字整体右移。无未读时不留空位。
        let leadingWidth = glyph.map { ceil($0.size.width) + 3 } ?? 0
        // 单窗口只使用现有文字的宽度。带 ⚠ 的过期、报错或未知值不绘制，避免误读为零。
        let barRemaining = line2 == nil && !rows[0].hasWarning ? line1.remaining : nil
        let singleRowY: CGFloat = barRemaining == nil ? 5.5 : 8
        let draw = {
            if let value = barRemaining {
                let track = NSRect(x: leadingWidth, y: 3, width: valueRight, height: 2.5)
                let path = NSBezierPath(roundedRect: track, xRadius: 1.25, yRadius: 1.25)
                NSColor.labelColor.withAlphaComponent(0.22).setFill()
                path.fill()
                if value > 0 {
                    var fill = track
                    fill.size.width *= CGFloat(min(value, 100)) / 100
                    let radius = min(fill.width, fill.height) / 2
                    rows[0].valueColor.setFill()
                    NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
                }
            }
            if let glyph {
                glyph.draw(at: NSPoint(x: 0, y: floor((21 - glyph.size.height) / 2)),
                           from: .zero, operation: .sourceOver, fraction: 1)
            }
            for (index, row) in rows.enumerated() {
                let y: CGFloat = rows.count == 1 ? singleRowY : (index == 0 ? 10.5 : 0.5)
                if row.hasWarning { warning.draw(at: NSPoint(x: leadingWidth, y: y)) }
                row.label.draw(at: NSPoint(x: leadingWidth + positions[index].label, y: y))
                row.value.draw(at: NSPoint(x: leadingWidth + positions[index].value, y: y))
            }
        }
        let img = NSImage(size: NSSize(width: leadingWidth + valueRight + 1, height: 21), flipped: false) { _ in
            // 正常时不钉死绘制外观，由系统按每条菜单栏各自解析动态颜色，兼容双屏不同底色。
            // 显式外观仅供离线像素测试使用，生产渲染始终跟随菜单栏自身外观。
            if let appearance = appearance {
                appearance.performAsCurrentDrawingAppearance(draw)
            } else {
                draw()
            }
            return true
        }
        img.isTemplate = false   // 保留百分比的柔彩色
        img.cacheMode = .never   // 小图直接重绘，避免菜单栏外观变化后复用旧颜色位图
        return img
    }
}
