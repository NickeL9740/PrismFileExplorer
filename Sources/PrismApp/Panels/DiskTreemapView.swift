import Foundation
import AppKit
import CoreGraphics
import PrismCore

/// 纯原生 AppKit + CoreGraphics 交互式 Cushion Treemap（120fps 离屏 CGImage 缓存，零 WebKit / 零 Python）
@MainActor
public final class DiskTreemapView: NSView {

    public enum SizeMetric: Int, Sendable {
        case allocated = 0
        case logical = 1
    }

    public enum ColorMode: Int, Sendable {
        case byCategory = 0
        case byDepth = 1
    }

    public struct Tile {
        public let node: FastScanNode
        public let rect: CGRect
        public let depth: Int
        public let topLevelPath: String
        public let hasRenderedChildren: Bool
        public let headerHeight: CGFloat
    }

    // MARK: - 回调

    public var onSelectNode: ((FastScanNode) -> Void)?
    public var onDrillDown: ((FastScanNode) -> Void)?
    public var onRevealInPrism: ((URL) -> Void)?
    public var onQuickLook: ((URL) -> Void)?
    public var onMoveToTrash: ((FastScanNode) -> Void)?
    public var onClearHighlight: (() -> Void)?

    // MARK: - 数据与显示模式

    public private(set) var currentRoot: FastScanNode?
    public private(set) var selectedPath: String?

    public var sizeMetric: SizeMetric = .allocated {
        didSet {
            guard sizeMetric != oldValue else { return }
            invalidateCacheAndRedraw()
        }
    }

    public var colorMode: ColorMode = .byCategory {
        didSet {
            guard colorMode != oldValue else { return }
            invalidateCacheAndRedraw()
        }
    }

    public var highlightedExtension: String? = nil {
        didSet {
            let normOld = oldValue?.lowercased()
            let normNew = highlightedExtension?.lowercased()
            guard normNew != normOld else { return }
            invalidateCacheAndRedraw()
        }
    }

    private var tiles: [Tile] = []
    private var hoveredTile: Tile?
    private var cachedImage: CGImage?
    private var cachedBoundsSize: CGSize = .zero
    private var cachedAppearanceName: NSAppearance.Name?
    private var trackingArea: NSTrackingArea?

    @MainActor
    private final class AdaptiveHUDCardView: NSView {
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                self.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.94).cgColor
                self.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.65).cgColor
            }
        }
    }

    // 富文本多行悬停 HUD 浮层卡片
    private let hudCard = AdaptiveHUDCardView()
    private let hudTitleLabel = NSTextField(labelWithString: "")
    private let hudMetricsLabel = NSTextField(labelWithString: "")
    private let hudPathLabel = NSTextField(labelWithString: "")
    private let hudDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupHUD()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }

    private func setupHUD() {
        hudCard.wantsLayer = true
        hudCard.layer?.cornerRadius = 8
        hudCard.layer?.borderWidth = 0.75
        hudCard.layer?.shadowColor = NSColor.black.cgColor
        hudCard.layer?.shadowOpacity = 0.25
        hudCard.layer?.shadowRadius = 6
        hudCard.layer?.shadowOffset = CGSize(width: 0, height: -2)
        hudCard.needsDisplay = true
        hudCard.isHidden = true
        hudCard.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hudCard)

        hudTitleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        hudTitleLabel.textColor = .labelColor
        hudTitleLabel.lineBreakMode = .byTruncatingMiddle
        hudTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        hudCard.addSubview(hudTitleLabel)

        hudMetricsLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        hudMetricsLabel.textColor = .secondaryLabelColor
        hudMetricsLabel.lineBreakMode = .byTruncatingTail
        hudMetricsLabel.translatesAutoresizingMaskIntoConstraints = false
        hudCard.addSubview(hudMetricsLabel)

        hudPathLabel.font = .systemFont(ofSize: 10.0, weight: .regular)
        hudPathLabel.textColor = .tertiaryLabelColor
        hudPathLabel.lineBreakMode = .byTruncatingMiddle
        hudPathLabel.translatesAutoresizingMaskIntoConstraints = false
        hudCard.addSubview(hudPathLabel)

        NSLayoutConstraint.activate([
            hudCard.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            hudCard.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            hudCard.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),

            hudTitleLabel.topAnchor.constraint(equalTo: hudCard.topAnchor, constant: 6),
            hudTitleLabel.leadingAnchor.constraint(equalTo: hudCard.leadingAnchor, constant: 10),
            hudTitleLabel.trailingAnchor.constraint(equalTo: hudCard.trailingAnchor, constant: -10),

            hudMetricsLabel.topAnchor.constraint(equalTo: hudTitleLabel.bottomAnchor, constant: 2),
            hudMetricsLabel.leadingAnchor.constraint(equalTo: hudCard.leadingAnchor, constant: 10),
            hudMetricsLabel.trailingAnchor.constraint(equalTo: hudCard.trailingAnchor, constant: -10),

            hudPathLabel.topAnchor.constraint(equalTo: hudMetricsLabel.bottomAnchor, constant: 2),
            hudPathLabel.leadingAnchor.constraint(equalTo: hudCard.leadingAnchor, constant: 10),
            hudPathLabel.trailingAnchor.constraint(equalTo: hudCard.trailingAnchor, constant: -10),
            hudPathLabel.bottomAnchor.constraint(equalTo: hudCard.bottomAnchor, constant: -6)
        ])
    }

    public func setRoot(_ node: FastScanNode?, selectedPath: String? = nil) {
        self.currentRoot = node
        self.selectedPath = selectedPath
        self.hoveredTile = nil
        hudCard.isHidden = true
        invalidateCacheAndRedraw()
    }

    public func setSelectedPath(_ path: String?) {
        guard selectedPath != path else { return }
        selectedPath = path
        needsDisplay = true
    }

    private func metricBytes(for node: FastScanNode) -> Int64 {
        switch sizeMetric {
        case .allocated:
            return node.allocBytes > 0 ? node.allocBytes : node.logicalBytes
        case .logical:
            return node.logicalBytes > 0 ? node.logicalBytes : node.allocBytes
        }
    }

    private func formattedMetricSize(for node: FastScanNode) -> String {
        ByteCountFormatter.string(fromByteCount: metricBytes(for: node), countStyle: .file)
    }

    public override func layout() {
        super.layout()
        if bounds.size != cachedBoundsSize {
            invalidateCacheAndRedraw()
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        hudCard.needsDisplay = true
        invalidateCacheAndRedraw()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func invalidateCacheAndRedraw() {
        cachedImage = nil
        cachedBoundsSize = .zero
        rebuildLayoutAndCache()
        needsDisplay = true
    }

    // MARK: - Squarified Treemap 布局算法（转发至 PrismCore.SquarifiedTreemapLayout）

    public nonisolated static func computeSquarifiedLayout(
        items: [(id: String, weight: Double)],
        in bounds: CGRect
    ) -> [TreemapLayoutRect] {
        return SquarifiedTreemapLayout.compute(items: items, in: bounds)
    }

    // MARK: - 离屏 Cushion 曲面渲染（仅数据/尺寸/配色/高亮变化时重建）

    private static let depthPalette: [(r: Double, g: Double, b: Double)] = [
        (0.28, 0.54, 0.86),
        (0.24, 0.68, 0.62),
        (0.84, 0.56, 0.24),
        (0.64, 0.44, 0.86),
        (0.82, 0.36, 0.46),
        (0.42, 0.68, 0.36)
    ]

    private func tileMatchesHighlight(_ tile: Tile, normalizedHighlight: String?) -> Bool {
        guard let hl = normalizedHighlight else { return true }
        if tile.node.isDirectory { return false }
        return tile.node.ext.lowercased() == hl
    }

    private func rebuildLayoutAndCache() {
        tiles.removeAll(keepingCapacity: true)
        guard let root = currentRoot, bounds.width > 12, bounds.height > 12 else {
            cachedImage = nil
            return
        }

        let insetBounds = bounds.insetBy(dx: 4, dy: 4)
        layoutChildren(of: root, in: insetBounds, depth: 0, maxDepth: 2, topLevelPath: nil)

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let pxW = max(1, Int(ceil(bounds.width * scale)))
        let pxH = max(1, Int(ceil(bounds.height * scale)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            cachedImage = nil
            return
        }

        // 翻转到与 isFlipped = true 一致的左上角坐标系
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)

        let normalizedHL = highlightedExtension?.lowercased()

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let bgColor = isDark
                ? CGColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1.0)
                : CGColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1.0)
            ctx.setFillColor(bgColor)
            ctx.fill(bounds)

            // 1. 绘制叶/嵌套 Cushion 曲面色块
            for tile in tiles {
                let r = tile.rect.insetBy(dx: 0.8, dy: 0.8)
                guard r.width >= 1.5, r.height >= 1.5 else { continue }
                let isMatch = tileMatchesHighlight(tile, normalizedHighlight: normalizedHL)
                let isDimmed = (normalizedHL != nil && !isMatch)
                let isEmphasized = (normalizedHL != nil && isMatch)
                drawCushionTile(in: ctx, rect: r, tile: tile, isDark: isDark, isDimmed: isDimmed, isEmphasized: isEmphasized)
            }

            // 2. 绘制文字标签（大块清晰标注名称与体积）
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            for tile in tiles {
                let isMatch = tileMatchesHighlight(tile, normalizedHighlight: normalizedHL)
                let isDimmed = (normalizedHL != nil && !isMatch)
                let para = NSMutableParagraphStyle()
                para.lineBreakMode = .byTruncatingTail
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(isDimmed ? 0.25 : 0.55)
                shadow.shadowOffset = NSSize(width: 0, height: -1)
                shadow.shadowBlurRadius = 2
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: tile.depth == 0 ? 11 : 10, weight: tile.node.isDirectory ? .semibold : .regular),
                    .foregroundColor: NSColor.white.withAlphaComponent(isDimmed ? 0.35 : 0.95),
                    .paragraphStyle: para,
                    .shadow: shadow
                ]
                let sizeText = formattedMetricSize(for: tile.node)
                if tile.hasRenderedChildren {
                    let hdrRect = CGRect(
                        x: tile.rect.minX + 4,
                        y: tile.rect.minY + 1,
                        width: max(0, tile.rect.width - 8),
                        height: max(0, tile.headerHeight - 1)
                    )
                    guard hdrRect.width >= 48, hdrRect.height >= 12 else { continue }
                    let label = "\(tile.node.name) · \(sizeText)"
                    (label as NSString).draw(
                        with: hdrRect,
                        options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin],
                        attributes: attrs
                    )
                } else {
                    let r = tile.rect.insetBy(dx: 3, dy: 2)
                    guard r.width >= 48, r.height >= 18 else { continue }
                    let label = r.height >= 34
                        ? "\(tile.node.name)\n\(sizeText)"
                        : tile.node.name
                    (label as NSString).draw(in: r, withAttributes: attrs)
                }
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        cachedImage = ctx.makeImage()
        cachedBoundsSize = bounds.size
        cachedAppearanceName = effectiveAppearance.name
    }

    private func layoutChildren(
        of parent: FastScanNode,
        in rect: CGRect,
        depth: Int,
        maxDepth: Int,
        topLevelPath: String?
    ) {
        let weightedChildren = parent.children
            .filter { metricBytes(for: $0) > 0 }
            .sorted { metricBytes(for: $0) > metricBytes(for: $1) }
        guard !weightedChildren.isEmpty else { return }

        // 限制每层最多布局 80 个最大子节点，其余微小项归并展示以保持 120fps 与清晰度
        let capped = Array(weightedChildren.prefix(80))
        let map = Dictionary(uniqueKeysWithValues: capped.map { ($0.path, $0) })
        let rects = Self.computeSquarifiedLayout(
            items: capped.map { ($0.path, Double(metricBytes(for: $0))) },
            in: rect
        )

        for entry in rects {
            guard let node = map[entry.id] else { continue }
            let tlPath = topLevelPath ?? node.path
            let r = entry.rect
            guard r.width >= 2.0, r.height >= 2.0 else { continue }

            // 若是较大文件夹且未达深度上限，递归下钻展示内部嵌套结构
            if node.isDirectory, depth < maxDepth, !node.children.isEmpty, r.width >= 44, r.height >= 34 {
                let headerHeight: CGFloat = depth == 0 ? 18 : 14
                let innerRect = CGRect(
                    x: r.minX + 2,
                    y: r.minY + headerHeight,
                    width: max(0, r.width - 4),
                    height: max(0, r.height - headerHeight - 2)
                )
                let willRenderChildren = innerRect.width >= 10 && innerRect.height >= 10
                tiles.append(Tile(
                    node: node,
                    rect: r,
                    depth: depth,
                    topLevelPath: tlPath,
                    hasRenderedChildren: willRenderChildren,
                    headerHeight: willRenderChildren ? headerHeight : 0
                ))
                if willRenderChildren {
                    layoutChildren(of: node, in: innerRect, depth: depth + 1, maxDepth: maxDepth, topLevelPath: tlPath)
                }
            } else {
                tiles.append(Tile(
                    node: node,
                    rect: r,
                    depth: depth,
                    topLevelPath: tlPath,
                    hasRenderedChildren: false,
                    headerHeight: 0
                ))
            }
        }
    }

    private func drawCushionTile(
        in ctx: CGContext,
        rect: CGRect,
        tile: Tile,
        isDark: Bool,
        isDimmed: Bool,
        isEmphasized: Bool
    ) {
        let rgb: (r: Double, g: Double, b: Double)
        switch colorMode {
        case .byCategory:
            rgb = tile.node.category.rgb
        case .byDepth:
            rgb = Self.depthPalette[tile.depth % Self.depthPalette.count]
        }

        let depthDim = max(0.76, 1.0 - Double(tile.depth) * 0.08)
        let darkFactor = isDark ? 0.88 : 0.96
        var r0 = min(1.0, rgb.r * depthDim * darkFactor)
        var g0 = min(1.0, rgb.g * depthDim * darkFactor)
        var b0 = min(1.0, rgb.b * depthDim * darkFactor)

        if isDimmed {
            let neutral = isDark ? 0.16 : 0.78
            let alpha = 0.24
            r0 = r0 * alpha + neutral * (1.0 - alpha)
            g0 = g0 * alpha + neutral * (1.0 - alpha)
            b0 = b0 * alpha + neutral * (1.0 - alpha)
        } else if isEmphasized {
            r0 = min(1.0, r0 * 1.12)
            g0 = min(1.0, g0 * 1.12)
            b0 = min(1.0, b0 * 1.12)
        }

        let path = CGPath(roundedRect: rect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        // 经典 Cushion 抛物面高光渐变（左上受光、右下加深，层次立体）
        let lightColor = CGColor(red: min(1.0, r0 * 1.28), green: min(1.0, g0 * 1.28), blue: min(1.0, b0 * 1.28), alpha: 1.0)
        let midColor   = CGColor(red: r0, green: g0, blue: b0, alpha: 1.0)
        let darkColor  = CGColor(red: r0 * 0.62, green: g0 * 0.62, blue: b0 * 0.62, alpha: 1.0)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let grad = CGGradient(colorsSpace: colorSpace, colors: [lightColor, midColor, darkColor] as CFArray, locations: [0.0, 0.45, 1.0]) {
            let start = CGPoint(x: rect.minX + rect.width * 0.25, y: rect.minY + rect.height * 0.20)
            let end = CGPoint(x: rect.maxX, y: rect.maxY)
            ctx.drawLinearGradient(grad, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        } else {
            ctx.setFillColor(midColor)
            ctx.fill(rect)
        }

        ctx.restoreGState()

        if isEmphasized {
            ctx.setStrokeColor(CGColor(red: 1.0, green: 0.84, blue: 0.28, alpha: 0.96))
            ctx.setLineWidth(1.8)
            ctx.addPath(path)
            ctx.strokePath()
        } else {
            // 清晰嵌套边界线
            ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: isDark ? 0.55 : 0.30))
            ctx.setLineWidth(tile.depth == 0 ? 1.0 : 0.6)
            ctx.addPath(path)
            ctx.strokePath()
        }
    }

    // MARK: - 120fps 轻量前景绘制（只画缓存图 + 选中/悬停高光框）

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        if cachedImage == nil || cachedBoundsSize != bounds.size || cachedAppearanceName != effectiveAppearance.name {
            rebuildLayoutAndCache()
        }

        if let img = cachedImage {
            ctx.saveGState()
            // isFlipped = true 时 CGContextDrawImage 会倒置图像，需要翻转一次贴回正向
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(img, in: bounds)
            ctx.restoreGState()
        } else {
            NSColor.controlBackgroundColor.setFill()
            dirtyRect.fill()
            let msg = L("暂无可展示的磁盘空间数据", "No disk usage data to visualize")
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            let size = (msg as NSString).size(withAttributes: attrs)
            (msg as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
            return
        }

        // 选中高亮框
        if let selPath = selectedPath,
           let selTile = tiles.last(where: { $0.node.path == selPath }) ?? tiles.first(where: { $0.topLevelPath == selPath }) {
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(2.5)
            ctx.stroke(selTile.rect.insetBy(dx: 1.5, dy: 1.5))
        }

        // 悬停高光框
        if let hover = hoveredTile {
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.14).cgColor)
            ctx.fill(hover.rect.insetBy(dx: 1, dy: 1))
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(1.8)
            ctx.stroke(hover.rect.insetBy(dx: 1, dy: 1))
        }
    }

    // MARK: - 命中测试与交互

    private func tileAt(point: CGPoint) -> Tile? {
        // 反向遍历优先命中更深层嵌套子节点
        for tile in tiles.reversed() {
            if tile.rect.contains(point) {
                return tile
            }
        }
        return nil
    }

    public override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let hit = tileAt(point: pt)
        if hit?.node.path != hoveredTile?.node.path {
            hoveredTile = hit
            updateHUD(for: hit)
            needsDisplay = true
        }
    }

    public override func mouseExited(with event: NSEvent) {
        if hoveredTile != nil {
            hoveredTile = nil
            hudCard.isHidden = true
            needsDisplay = true
        }
    }

    private func updateHUD(for tile: Tile?) {
        guard let tile, let root = currentRoot else {
            hudCard.isHidden = true
            return
        }
        let total = max(Int64(1), metricBytes(for: root))
        let pct = Double(metricBytes(for: tile.node)) / Double(total) * 100.0
        let icon = tile.node.isDirectory ? "📁 " : "📄 "
        hudTitleLabel.stringValue = String(format: "%@%@  (%.1f%%)", icon, tile.node.name, pct)

        let allocStr = ByteCountFormatter.string(fromByteCount: tile.node.allocBytes, countStyle: .file)
        let logStr = ByteCountFormatter.string(fromByteCount: tile.node.logicalBytes, countStyle: .file)
        let dateStr = tile.node.mtime > 0
            ? hudDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(tile.node.mtime)))
            : "—"
        if tile.node.isDirectory {
            hudMetricsLabel.stringValue = L(
                "占盘 \(allocStr) · 逻辑 \(logStr) · \(tile.node.fileCount) 文件 / \(tile.node.dirCount) 目录 · 修改 \(dateStr)",
                "Allocated \(allocStr) · Logical \(logStr) · \(tile.node.fileCount) files / \(tile.node.dirCount) folders · Modified \(dateStr)"
            )
        } else {
            hudMetricsLabel.stringValue = L(
                "占盘 \(allocStr) · 逻辑 \(logStr) · \(tile.node.category.localizedName) · 修改 \(dateStr)",
                "Allocated \(allocStr) · Logical \(logStr) · \(tile.node.category.localizedName) · Modified \(dateStr)"
            )
        }
        hudPathLabel.stringValue = (tile.node.path as NSString).abbreviatingWithTildeInPath
        hudCard.isHidden = false
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        guard let hit = tileAt(point: pt) else { return }
        selectedPath = hit.node.path
        needsDisplay = true
        onSelectNode?(hit.node)

        if event.clickCount == 2 && hit.node.isDirectory {
            onDrillDown?(hit.node)
        }
    }

    public override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 49 && mods.isEmpty { // Space -> Quick Look
            if let selPath = selectedPath,
               let node = currentRoot?.node(atPath: selPath) {
                onQuickLook?(URL(fileURLWithPath: node.path, isDirectory: node.isDirectory))
                return
            }
        } else if event.keyCode == 51 && mods.contains(.command) { // Cmd + Delete -> Move to Trash
            if let selPath = selectedPath,
               let node = currentRoot?.node(atPath: selPath) {
                onMoveToTrash?(node)
                return
            }
        } else if event.keyCode == 53 { // Esc -> Clear highlight / selection
            if highlightedExtension != nil {
                onClearHighlight?()
                return
            }
            if selectedPath != nil {
                selectedPath = nil
                needsDisplay = true
                return
            }
        }
        super.keyDown(with: event)
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        guard let hit = tileAt(point: pt) else { return nil }
        selectedPath = hit.node.path
        needsDisplay = true
        onSelectNode?(hit.node)

        let menu = NSMenu()
        if hit.node.isDirectory {
            let drill = NSMenuItem(title: L("下钻查看此文件夹", "Drill Into Folder"), action: #selector(ctxDrillDown(_:)), keyEquivalent: "")
            drill.target = self
            drill.representedObject = hit.node
            menu.addItem(drill)
            menu.addItem(.separator())
        }

        let revealPrism = NSMenuItem(title: L("在 Prism 主窗口打开 / 定位", "Reveal in Prism"), action: #selector(ctxRevealInPrism(_:)), keyEquivalent: "")
        revealPrism.target = self
        revealPrism.representedObject = hit.node
        menu.addItem(revealPrism)

        let revealSys = NSMenuItem(title: L("在系统位置显示", "Reveal in System File Viewer"), action: #selector(ctxRevealInSystem(_:)), keyEquivalent: "")
        revealSys.target = self
        revealSys.representedObject = hit.node
        menu.addItem(revealSys)

        let ql = NSMenuItem(title: L("快速查看 (Space)", "Quick Look (Space)"), action: #selector(ctxQuickLook(_:)), keyEquivalent: "")
        ql.target = self
        ql.representedObject = hit.node
        menu.addItem(ql)

        menu.addItem(.separator())

        let trash = NSMenuItem(title: L("移入废纸篓（支持 ⌘Z 撤销）", "Move to Trash (⌘Z Undoable)"), action: #selector(ctxMoveToTrash(_:)), keyEquivalent: "")
        trash.target = self
        trash.representedObject = hit.node
        menu.addItem(trash)

        return menu
    }

    @objc private func ctxDrillDown(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FastScanNode else { return }
        onDrillDown?(node)
    }

    @objc private func ctxRevealInPrism(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FastScanNode else { return }
        onRevealInPrism?(URL(fileURLWithPath: node.path, isDirectory: node.isDirectory))
    }

    @objc private func ctxRevealInSystem(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FastScanNode else { return }
        SystemIntegrationService.revealInSystemNativeFileViewer(urls: [URL(fileURLWithPath: node.path, isDirectory: node.isDirectory)])
    }

    @objc private func ctxQuickLook(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FastScanNode else { return }
        onQuickLook?(URL(fileURLWithPath: node.path, isDirectory: node.isDirectory))
    }

    @objc private func ctxMoveToTrash(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FastScanNode else { return }
        onMoveToTrash?(node)
    }
}
