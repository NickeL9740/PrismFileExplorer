import AppKit
import PrismCore

/// 展示模式软灰胶囊遮罩辅助工具：在任意 NSTextField 内挂载轻量 Auto Layout 胶囊 NSView，
/// 自动跟随列宽/缩放变化与深浅色外观切换，并在开启时清除 toolTip 防止悬停泄露真实文件名。
@MainActor
enum PrismRedactedPillHelper {
    private static let pillViewID = NSUserInterfaceItemIdentifier("PrismShowcaseRedactedPillView")

    private final class RedactedPillView: NSView {
        var pillCornerRadius: CGFloat = 5 {
            didSet { needsDisplay = true }
        }
        var targetWidthConstraint: NSLayoutConstraint?
        var heightConstraint: NSLayoutConstraint?
        var horizontalAnchorConstraint: NSLayoutConstraint?
        var isCenteredLayout: Bool = false

        override var wantsUpdateLayer: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            translatesAutoresizingMaskIntoConstraints = false
            identifier = PrismRedactedPillHelper.pillViewID
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        override func updateLayer() {
            guard let layer else { return }
            layer.masksToBounds = true
            layer.cornerRadius = pillCornerRadius
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let fill = isDark
                    ? NSColor.labelColor.withAlphaComponent(0.22)
                    : NSColor.labelColor.withAlphaComponent(0.14)
                layer.backgroundColor = fill.cgColor
            }
        }
    }

    static func apply(
        to textField: NSTextField,
        seed: String,
        active: Bool,
        minWidth: CGFloat = 46,
        maxWidth: CGFloat = 156,
        centered: Bool = false,
        pillHeight: CGFloat? = nil
    ) {
        if !active {
            clear(from: textField)
            return
        }

        textField.toolTip = nil
        let font = textField.font ?? .systemFont(ofSize: 13)
        textField.attributedStringValue = ShowcasePrivacyMasker.redactedAttributedString(for: seed, font: font)
        textField.textColor = .clear

        let targetWidth = ShowcasePrivacyMasker.redactedBarWidth(
            for: seed,
            minWidth: minWidth,
            maxWidth: maxWidth
        )
        let height = pillHeight ?? max(9, min(12, font.pointSize * 0.78))

        let pill: RedactedPillView
        if let existing = textField.subviews.first(where: { $0.identifier == pillViewID }) as? RedactedPillView {
            pill = existing
        } else {
            let v = RedactedPillView(frame: .zero)
            textField.addSubview(v)

            let maxW = v.widthAnchor.constraint(lessThanOrEqualTo: textField.widthAnchor, constant: -4)
            maxW.priority = NSLayoutConstraint.Priority(999)

            let prefW = v.widthAnchor.constraint(equalToConstant: targetWidth)
            prefW.priority = .defaultHigh
            v.targetWidthConstraint = prefW

            let h = v.heightAnchor.constraint(equalToConstant: height)
            v.heightConstraint = h

            let hAnchor = centered
                ? v.centerXAnchor.constraint(equalTo: textField.centerXAnchor)
                : v.leadingAnchor.constraint(equalTo: textField.leadingAnchor, constant: 2)
            v.horizontalAnchorConstraint = hAnchor
            v.isCenteredLayout = centered

            let minLead = v.leadingAnchor.constraint(greaterThanOrEqualTo: textField.leadingAnchor)
            minLead.priority = NSLayoutConstraint.Priority(999)
            let maxTrail = v.trailingAnchor.constraint(lessThanOrEqualTo: textField.trailingAnchor)
            maxTrail.priority = NSLayoutConstraint.Priority(999)

            NSLayoutConstraint.activate([
                v.centerYAnchor.constraint(equalTo: textField.centerYAnchor),
                hAnchor,
                maxW,
                prefW,
                h,
                minLead,
                maxTrail
            ])
            pill = v
        }

        pill.targetWidthConstraint?.constant = targetWidth
        pill.heightConstraint?.constant = height
        if pill.isCenteredLayout != centered {
            pill.horizontalAnchorConstraint?.isActive = false
            let newAnchor = centered
                ? pill.centerXAnchor.constraint(equalTo: textField.centerXAnchor)
                : pill.leadingAnchor.constraint(equalTo: textField.leadingAnchor, constant: 2)
            newAnchor.isActive = true
            pill.horizontalAnchorConstraint = newAnchor
            pill.isCenteredLayout = centered
        }
        pill.pillCornerRadius = height * 0.5
        pill.needsDisplay = true
    }

    static func clear(from textField: NSTextField) {
        textField.subviews.filter { $0.identifier == pillViewID }.forEach { $0.removeFromSuperview() }
    }
}
