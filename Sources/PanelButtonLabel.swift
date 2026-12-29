import AppKit
import CoreText

/// NSButtonCell 会把 trailing 图标贴到控件边缘。将文字墨迹与符号视为一个整体，
/// 只负责绘制，原按钮保留完整的命中、焦点、快捷键和辅助功能语义。
final class PanelButtonLabel: NSView {
    let icon = NSImageView()
    private let title: String
    private let font: NSFont
    private let color: NSColor
    private let gap: CGFloat
    private let leading: Bool
    private let ink: CGRect

    init(in button: NSButton, title: String, font: NSFont, color: NSColor, symbol: String,
         size: CGFloat, weight: NSFont.Weight = .medium, leading: Bool = false, gap: CGFloat = 5) {
        self.title = title
        self.font = font
        self.color = color
        self.leading = leading
        self.gap = gap
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: title, attributes: [.font: font]))
        ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        super.init(frame: .zero)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
        icon.contentTintColor = color
        icon.imageScaling = .scaleNone
        icon.setAccessibilityElement(false)
        setAccessibilityElement(false)
        addSubview(icon)
        button.title = ""
        button.setAccessibilityLabel(title)
        button.addSubview(self)
        translatesAutoresizingMaskIntoConstraints = false
        PanelUI.pin(self, to: button)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    // SF Symbols 的 alignmentRect 是字排印框，常带左右侧承。测一次小图的可见像素，
    // 仅用于排版，屏幕上仍由 NSImageView 按当前分辨率和系统外观绘制。
    private lazy var symbolBox: CGRect = {
        guard let image = icon.image else { return .zero }
        let size = image.size
        let scale: CGFloat = 2
        let w = Int(ceil(size.width * scale)), h = Int(ceil(size.height * scale))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: 4 * w, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let data = context.data else { return image.alignmentRect }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        context.scaleBy(x: scale, y: scale)
        image.draw(in: CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        var rect = CGRect.null
        for i in 0..<(w * h) where pixels[4 * i + 3] > 48 {
            rect = rect.union(CGRect(x: i % w, y: h - 1 - i / w, width: 1, height: 1))
        }
        return rect.isEmpty ? image.alignmentRect : rect.applying(.init(scaleX: 1 / scale, y: 1 / scale))
    }()
    var groupWidth: CGFloat { ink.width + (symbolBox.isEmpty ? 0 : gap + symbolBox.width) }

    override func layout() {
        super.layout()
        guard let image = icon.image else { return }
        let x = bounds.midX + (leading ? -groupWidth / 2 : groupWidth / 2 - symbolBox.width)
        let origin = NSPoint(x: x - symbolBox.minX, y: bounds.midY - symbolBox.midY)
        icon.frame = backingAlignedRect(CGRect(origin: origin, size: image.size), options: [.alignAllEdgesNearest])
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: title, attributes: [
            .font: font, .foregroundColor: color
        ]))
        let x = bounds.midX + (leading ? groupWidth / 2 - ink.width : -groupWidth / 2)
        context.saveGState()
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: x - ink.minX, y: bounds.midY - ink.midY)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
