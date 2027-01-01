import Foundation
import AppKit
import PrismCore

/// 高性能 GPU 裁切壁纸视图：
/// - intrinsicContentSize 恒返回 noIntrinsicMetric，彻底根治大图撑爆窗口及无法缩小窗口的 Auto Layout Bug
/// - 支持 铺满裁切 (Cover) / 完整适应 (Contain) / 拉伸铺满 三种缩放模式、1.0x~2.5x 缩放倍率，以及
/// 0.0~1.0 水平/垂直焦点锚点（窗口任意缩放时始终优先保留用户指定的视觉焦点区域）
/// - 可选开启交互式左键拖拽取景（用于设置中心的实时可视化壁纸裁切预览框）
@MainActor
public final class PrismWallpaperView: NSView {
    public var image: NSImage? {
        didSet { needsDisplay = true }
    }

    /// 切换壁纸并可选执行柔和淡入淡出过渡（目录切换 / 幻灯片轮播防生硬闪烁）
    public func setImage(_ newImage: NSImage?, animated: Bool) {
        if animated, window?.isVisible == true {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.32
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(transition, forKey: "prismWallpaperFade")
        }
        self.image = newImage
    }
    public var fillMode: WallpaperFillMode = .aspectFill {
        didSet { needsDisplay = true }
    }
    public var zoom: CGFloat = 1.0 {
        didSet { needsDisplay = true }
    }
    /// 0.0 = 靠左优先，0.5 = 居中，1.0 = 靠右优先
    public var focusX: CGFloat = 0.5 {
        didSet { needsDisplay = true }
    }
    /// 0.0 = 靠上优先（适合立绘/人物头部），0.5 = 居中，1.0 = 靠下优先
    public var focusY: CGFloat = 0.5 {
        didSet { needsDisplay = true }
    }

    public var isInteractiveCropEnabled: Bool = false
    public var onFocusChanged: ((Double, Double) -> Void)?

    private var dragStartPoint: NSPoint = .zero
    private var dragStartFocusX: CGFloat = 0.5
    private var dragStartFocusY: CGFloat = 0.5

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.fittingSizeCompression, for: .horizontal)
        setContentCompressionResistancePriority(.fittingSizeCompression, for: .vertical)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        isInteractiveCropEnabled ? super.hitTest(point) : nil
    }

    public func computeDrawRect(for imageSize: NSSize, in bounds: NSRect) -> NSRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        let clampedZoom = max(1.0, min(2.5, zoom))
        let fx = max(0.0, min(1.0, focusX))
        let fy = max(0.0, min(1.0, focusY))

        let drawW: CGFloat
        let drawH: CGFloat
        switch fillMode {
        case .aspectFill:
            let base = max(bounds.width / imageSize.width, bounds.height / imageSize.height)
            drawW = imageSize.width * base * clampedZoom
            drawH = imageSize.height * base * clampedZoom
        case .aspectFit:
            let base = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
            drawW = imageSize.width * base * clampedZoom
            drawH = imageSize.height * base * clampedZoom
        case .stretch:
            drawW = bounds.width * clampedZoom
            drawH = bounds.height * clampedZoom
        }

        let x: CGFloat
        if drawW > bounds.width {
            x = -(drawW - bounds.width) * fx
        } else {
            x = (bounds.width - drawW) * fx
        }

        // macOS 坐标系 y 向上增长：fy = 0.0 表示优先显示图片顶部，fy = 1.0 表示优先显示图片底部
        let y: CGFloat
        if drawH > bounds.height {
            y = -(drawH - bounds.height) * (1.0 - fy)
        } else {
            y = (bounds.height - drawH) * (1.0 - fy)
        }

        return NSRect(x: x, y: y, width: drawW, height: drawH)
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let image else {
            if isInteractiveCropEnabled {
                NSColor.controlBackgroundColor.setFill()
                dirtyRect.fill()
            }
            return
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.imageInterpolation = .high
        NSBezierPath(rect: bounds).addClip()

        let drawRect = computeDrawRect(for: image.size, in: bounds)
        image.draw(in: drawRect, from: NSRect(origin: .zero, size: image.size), operation: .sourceOver, fraction: 1.0)

        if isInteractiveCropEnabled {
            // 绘制轻柔三分构图参考线与当前焦点十字准星
            NSColor.white.withAlphaComponent(0.28).setStroke()
            let grid = NSBezierPath()
            grid.lineWidth = 0.75
            grid.move(to: NSPoint(x: bounds.width / 3, y: 0)); grid.line(to: NSPoint(x: bounds.width / 3, y: bounds.height))
            grid.move(to: NSPoint(x: bounds.width * 2 / 3, y: 0)); grid.line(to: NSPoint(x: bounds.width * 2 / 3, y: bounds.height))
            grid.move(to: NSPoint(x: 0, y: bounds.height / 3)); grid.line(to: NSPoint(x: bounds.width, y: bounds.height / 3))
            grid.move(to: NSPoint(x: 0, y: bounds.height * 2 / 3)); grid.line(to: NSPoint(x: bounds.width, y: bounds.height * 2 / 3))
            grid.stroke()

            let cx = bounds.width * max(0, min(1, focusX))
            let cy = bounds.height * (1.0 - max(0, min(1, focusY)))
            let dot = NSBezierPath(ovalIn: NSRect(x: cx - 5, y: cy - 5, width: 10, height: 10))
            NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
            dot.fill()
            NSColor.white.setStroke()
            dot.lineWidth = 1.5
            dot.stroke()
        }

        NSGraphicsContext.restoreGraphicsState()
    }

    public override func mouseDown(with event: NSEvent) {
        guard isInteractiveCropEnabled, image != nil else { super.mouseDown(with: event); return }
        dragStartPoint = convert(event.locationInWindow, from: nil)
        dragStartFocusX = focusX
        dragStartFocusY = focusY
        NSCursor.closedHand.push()
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isInteractiveCropEnabled, let image else { super.mouseDragged(with: event); return }
        let pt = convert(event.locationInWindow, from: nil)
        let dx = pt.x - dragStartPoint.x
        let dy = pt.y - dragStartPoint.y

        let drawRect = computeDrawRect(for: image.size, in: bounds)
        let overflowX = max(40, abs(drawRect.width - bounds.width))
        let overflowY = max(40, abs(drawRect.height - bounds.height))

        // 拖拽图片向右 -> 看到更左侧内容（focusX 减小）；拖拽图片向下 -> 看到更顶部内容（focusY 减小）
        let newFX = max(0.0, min(1.0, dragStartFocusX - dx / overflowX))
        let newFY = max(0.0, min(1.0, dragStartFocusY + dy / overflowY))
        focusX = newFX
        focusY = newFY
        onFocusChanged?(Double(newFX), Double(newFY))
    }

    public override func mouseUp(with event: NSEvent) {
        guard isInteractiveCropEnabled else { super.mouseUp(with: event); return }
        NSCursor.pop()
    }
}
