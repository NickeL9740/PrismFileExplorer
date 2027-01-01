import AppKit
import PrismCore

/// 画廊模式中央可交互缩放与平移大图视图：
/// - 触控板双指捏合缩放 (magnify) — 1.0x ~ 8.0x 平滑无级缩放
/// - 鼠标滚轮直接缩放（或触控板按住 ⌘/⌃ 滚动缩放）；放大后支持触控板双指平移与左键拖拽平移
/// - 双击画面在「适应窗口 (100%)」与「2.5x 细节放大」之间快速切换
/// - 右下角悬浮轻量缩放控件（- / 百分比 / + / 复位），切图自动复位至 100%
@MainActor
public final class PrismZoomableGalleryView: NSView {
    public var image: NSImage? {
        didSet {
            if image == nil {
                resetZoom(animated: false)
            }
            needsDisplay = true
        }
    }

    public var onContextMenuRequested: ((NSEvent) -> NSMenu?)?

    public private(set) var zoomScale: CGFloat = 1.0

    public override func menu(for event: NSEvent) -> NSMenu? {
        if let custom = onContextMenuRequested?(event) {
            return custom
        }
        return super.menu(for: event)
    }
    private var panOffset: NSPoint = .zero
    private let minZoom: CGFloat = 1.0
    private let maxZoom: CGFloat = 8.0

    private var dragStartPoint: NSPoint = .zero
    private var dragStartOffset: NSPoint = .zero
    private var isDraggingPan: Bool = false

    // 右下角轻量悬浮缩放控制条
    private let hudPill = NSView()
    private let zoomOutBtn = NSButton()
    private let zoomLabel = NSTextField(labelWithString: "100%")
    private let zoomInBtn = NSButton()
    private let resetBtn = NSButton()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        setupHUD()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override var acceptsFirstResponder: Bool { true }

    public func setImage(_ newImage: NSImage?, resetZoom shouldReset: Bool) {
        if shouldReset {
            resetZoom(animated: false)
        }
        self.image = newImage
    }

    public func resetZoom(animated: Bool = false) {
        zoomScale = 1.0
        panOffset = .zero
        updateHUD()
        needsDisplay = true
    }

    public func setZoom(_ newScale: CGFloat, anchorInView anchor: NSPoint? = nil) {
        let clamped = max(minZoom, min(maxZoom, newScale))
        guard abs(clamped - zoomScale) > 0.001 else { return }

        if let anchor, bounds.width > 0, bounds.height > 0 {
            let center = NSPoint(x: bounds.midX, y: bounds.midY)
            let relX = anchor.x - center.x - panOffset.x
            let relY = anchor.y - center.y - panOffset.y
            let ratio = clamped / max(zoomScale, 0.001)
            panOffset.x = anchor.x - center.x - relX * ratio
            panOffset.y = anchor.y - center.y - relY * ratio
        }

        zoomScale = clamped
        clampPanOffset()
        updateHUD()
        needsDisplay = true
    }

    private func setupHUD() {
        hudPill.wantsLayer = true
        hudPill.layer?.cornerRadius = 13
        hudPill.layer?.backgroundColor = NSColor(white: 0.10, alpha: 0.72).cgColor
        hudPill.layer?.borderWidth = 0.75
        hudPill.layer?.borderColor = NSColor(white: 1.0, alpha: 0.16).cgColor
        hudPill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hudPill)

        func styleBtn(_ btn: NSButton, symbol: String, tooltip: String, action: Selector) {
            btn.bezelStyle = .inline
            btn.isBordered = false
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            btn.contentTintColor = .white
            btn.toolTip = tooltip
            btn.target = self
            btn.action = action
            btn.translatesAutoresizingMaskIntoConstraints = false
        }

        styleBtn(zoomOutBtn, symbol: "minus.magnifyingglass", tooltip: L("缩小", "Zoom Out"), action: #selector(hudZoomOut))
        styleBtn(zoomInBtn, symbol: "plus.magnifyingglass", tooltip: L("放大", "Zoom In"), action: #selector(hudZoomIn))
        styleBtn(resetBtn, symbol: "arrow.counterclockwise", tooltip: L("复位 100%", "Reset 100%"), action: #selector(hudReset))

        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoomLabel.textColor = .white
        zoomLabel.alignment = .center
        zoomLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [zoomOutBtn, zoomLabel, zoomInBtn, resetBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        hudPill.addSubview(stack)

        NSLayoutConstraint.activate([
            hudPill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            hudPill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            hudPill.heightAnchor.constraint(equalToConstant: 26),

            stack.leadingAnchor.constraint(equalTo: hudPill.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: hudPill.trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: hudPill.centerYAnchor),

            zoomLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40)
        ])
        updateHUD()
    }

    private func updateHUD() {
        let pct = Int(round(zoomScale * 100))
        zoomLabel.stringValue = "\(pct)%"
        resetBtn.isHidden = (zoomScale <= 1.01)
        hudPill.isHidden = (image == nil)
    }

    @objc private func hudZoomIn() {
        setZoom(zoomScale * 1.35, anchorInView: NSPoint(x: bounds.midX, y: bounds.midY))
    }

    @objc private func hudZoomOut() {
        setZoom(zoomScale / 1.35, anchorInView: NSPoint(x: bounds.midX, y: bounds.midY))
    }

    @objc private func hudReset() {
        resetZoom(animated: true)
    }

    private func fittedBaseSize(for imageSize: NSSize) -> NSSize {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        return NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    private func clampPanOffset() {
        guard let image else {
            panOffset = .zero
            return
        }
        if zoomScale <= 1.001 {
            panOffset = .zero
            return
        }
        let base = fittedBaseSize(for: image.size)
        let scaledW = base.width * zoomScale
        let scaledH = base.height * zoomScale
        let maxX = max(0, (scaledW - bounds.width) / 2.0)
        let maxY = max(0, (scaledH - bounds.height) / 2.0)
        panOffset.x = max(-maxX, min(maxX, panOffset.x))
        panOffset.y = max(-maxY, min(maxY, panOffset.y))
    }

    public override func layout() {
        super.layout()
        clampPanOffset()
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let image, image.size.width > 0, image.size.height > 0 else { return }

        let base = fittedBaseSize(for: image.size)
        let drawW = base.width * zoomScale
        let drawH = base.height * zoomScale
        let drawRect = NSRect(
            x: (bounds.width - drawW) / 2.0 + panOffset.x,
            y: (bounds.height - drawH) / 2.0 + panOffset.y,
            width: drawW,
            height: drawH
        )

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.imageInterpolation = .high
        NSBezierPath(rect: bounds).addClip()
        image.draw(in: drawRect, from: NSRect(origin: .zero, size: image.size), operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
    }

    // 触控板双指捏合缩放
    public override func magnify(with event: NSEvent) {
        guard image != nil else { super.magnify(with: event); return }
        let pt = convert(event.locationInWindow, from: nil)
        let factor = max(0.5, min(2.0, 1.0 + event.magnification))
        setZoom(zoomScale * factor, anchorInView: pt)
    }

    // 鼠标滚轮直接缩放；触控板按住 ⌘/⌃ 滚动缩放，放大后触控板双指滑动可平移画布
    public override func scrollWheel(with event: NSEvent) {
        guard image != nil else { super.scrollWheel(with: event); return }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        let pt = convert(event.locationInWindow, from: nil)

        if !event.hasPreciseScrollingDeltas || mods.contains(.command) || mods.contains(.control) {
            let dy = event.scrollingDeltaY
            guard abs(dy) > 0.01 else { return }
            let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 0.012 : 0.08
            let factor = exp(dy * sensitivity)
            setZoom(zoomScale * factor, anchorInView: pt)
        } else if zoomScale > 1.01 {
            // 已放大状态下，触控板双指平滑拖动画布
            panOffset.x += event.scrollingDeltaX * 1.4
            panOffset.y -= event.scrollingDeltaY * 1.4
            clampPanOffset()
            needsDisplay = true
        } else {
            super.scrollWheel(with: event)
        }
    }

    // 双击在 100% <-> 250% 间快速切换；放大状态下左键拖拽平移
    public override func mouseDown(with event: NSEvent) {
        guard image != nil else { super.mouseDown(with: event); return }
        let pt = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 {
            if zoomScale > 1.05 {
                resetZoom(animated: true)
            } else {
                setZoom(2.5, anchorInView: pt)
            }
            return
        }
        if zoomScale > 1.01 {
            isDraggingPan = true
            dragStartPoint = pt
            dragStartOffset = panOffset
            NSCursor.closedHand.push()
        } else {
            super.mouseDown(with: event)
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isDraggingPan else { super.mouseDragged(with: event); return }
        let pt = convert(event.locationInWindow, from: nil)
        panOffset = NSPoint(
            x: dragStartOffset.x + (pt.x - dragStartPoint.x),
            y: dragStartOffset.y + (pt.y - dragStartPoint.y)
        )
        clampPanOffset()
        needsDisplay = true
    }

    public override func mouseUp(with event: NSEvent) {
        if isDraggingPan {
            isDraggingPan = false
            NSCursor.pop()
        } else {
            super.mouseUp(with: event)
        }
    }
}
