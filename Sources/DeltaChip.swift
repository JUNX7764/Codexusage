import AppKit

// 环比值以正文色等宽数字呈现，正负方向用符号区分。
// 窄面板时由容器决定两行回退，数字永远不截断。
final class PanelDeltaChip: NSView {
    let valueLabel: NSTextField
    private let font: NSFont

    static func size(for text: String, font: NSFont) -> NSSize {
        NSSize(width: ceil((text as NSString).size(withAttributes: [.font: font]).width) + 12, height: 20)
    }

    /// 单行容量判断：说明文字 + 间距 + 胶囊超出半行宽度时需要两行回退。
    static func requiresTwoRows(halfWidth: CGFloat, captionWidth: CGFloat, chipWidth: CGFloat) -> Bool {
        captionWidth + 4 + chipWidth > halfWidth
    }

    init(text: String) {
        font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        valueLabel = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        valueLabel.font = font
        valueLabel.textColor = .labelColor
        valueLabel.maximumNumberOfLines = 1
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(valueLabel)
        NSLayoutConstraint.activate([
            valueLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            valueLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        // 数值语义由说明文字的 accessibilityValue 携带，胶囊是装饰，避免 VoiceOver 重复朗读。
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        Self.size(for: valueLabel.stringValue, font: font)
    }
}
