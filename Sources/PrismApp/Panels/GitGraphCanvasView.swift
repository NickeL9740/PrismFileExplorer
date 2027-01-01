import Foundation
import AppKit
import PrismCore

public enum GitNodeAction: Sendable {
    case checkout(GitGraphCommit)
    case createBranch(GitGraphCommit)
    case mergeIntoCurrent(GitGraphCommit)
    case rebaseOnto(GitGraphCommit)
    case cherryPick(GitGraphCommit)
    case revert(GitGraphCommit)
    case resetSoft(GitGraphCommit)
    case resetHard(GitGraphCommit)
    case createTag(GitGraphCommit)
    case copyHash(GitGraphCommit)
}

/// 真实可交互多轨地铁线 DAG 提交图谱画布（支持硬核专业版 / 直白新手版、左键检视、右键菜单、悬停解释与节点拖拽交互）
@MainActor
public final class GitGraphCanvasView: NSView {
    public var rows: [GitGraphRow] = [] {
        didSet {
            hoveredRowIndex = nil
            dragSourceRowIndex = nil
            dragTargetRowIndex = nil
            toolTip = nil
            updateDocumentHeight()
            needsDisplay = true
        }
    }

    public var isFiltered: Bool = false {
        didSet { needsDisplay = true }
    }

    public var visualStyle: GitVisualStyle = .proGraph {
        didSet {
            updateDocumentHeight()
            needsDisplay = true
        }
    }

    public var terminologyMode: GitTerminologyMode = .plainChinese {
        didSet { needsDisplay = true }
    }

    public var showHoverExplanations: Bool = true {
        didSet {
            if !showHoverExplanations { toolTip = nil }
        }
    }

    public var selectedCommitHash: String? {
        didSet { needsDisplay = true }
    }

    public var isCompactWidth: Bool = false {
        didSet { needsDisplay = true }
    }

    public var onSelectCommit: ((GitGraphCommit) -> Void)?
    public var onNodeAction: ((GitNodeAction) -> Void)?
    public var onDragDropCommits: ((_ source: GitGraphCommit, _ target: GitGraphCommit) -> Void)?

    private var hoveredRowIndex: Int?
    private var trackingAreaRef: NSTrackingArea?

    // 拖拽节点交互状态
    private var mouseDownPoint: NSPoint?
    private var mouseDownRowIndex: Int?
    private var dragSourceRowIndex: Int?
    private var dragTargetRowIndex: Int?
    private var currentDragPoint: NSPoint?

    private static let lanePalette: [NSColor] = [
        NSColor(calibratedRed: 0.16, green: 0.56, blue: 0.98, alpha: 1.0), // Blue
        NSColor(calibratedRed: 0.08, green: 0.72, blue: 0.65, alpha: 1.0), // Teal
        NSColor(calibratedRed: 0.94, green: 0.62, blue: 0.14, alpha: 1.0), // Amber
        NSColor(calibratedRed: 0.68, green: 0.36, blue: 0.94, alpha: 1.0), // Purple
        NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.38, alpha: 1.0), // Green
        NSColor(calibratedRed: 0.92, green: 0.34, blue: 0.50, alpha: 1.0), // Rose
        NSColor(calibratedRed: 0.18, green: 0.76, blue: 0.92, alpha: 1.0), // Cyan
        NSColor(calibratedRed: 0.88, green: 0.44, blue: 0.22, alpha: 1.0)  // Coral
    ]

    public override var isFlipped: Bool { true }

    private var rowHeight: CGFloat {
        visualStyle == .simpleSaveLoad ? 46.0 : 28.0
    }

    private var laneSpacing: CGFloat {
        visualStyle == .simpleSaveLoad ? 18.0 : 14.0
    }

    private var graphLeftPadding: CGFloat { 16.0 }

    private var maxLanesInView: Int {
        max(1, min(10, rows.map(\.laneCount).max() ?? 1))
    }

    private var graphColumnWidth: CGFloat {
        graphLeftPadding + CGFloat(maxLanesInView) * laneSpacing + 12.0
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func updateDocumentHeight() {
        let h = max(160.0, CGFloat(rows.count) * rowHeight + 16.0)
        let w = max(frame.width, enclosingScrollView?.contentSize.width ?? 320.0)
        if abs(frame.height - h) > 0.5 || abs(frame.width - w) > 0.5 {
            setFrameSize(NSSize(width: w, height: h))
        }
    }

    public func syncWidthToScrollView() {
        guard let sv = enclosingScrollView else { return }
        let targetW = max(220.0, sv.contentSize.width)
        let h = max(160.0, CGFloat(rows.count) * rowHeight + 16.0)
        if abs(frame.width - targetW) > 0.5 || abs(frame.height - h) > 0.5 {
            setFrameSize(NSSize(width: targetW, height: h))
            needsDisplay = true
        }
    }

    private func rowIndex(at point: NSPoint) -> Int? {
        let idx = Int(floor((point.y - 6.0) / rowHeight))
        guard idx >= 0 && idx < rows.count else { return nil }
        return idx
    }

    private func laneX(_ lane: Int) -> CGFloat {
        graphLeftPadding + CGFloat(min(lane, 9)) * laneSpacing
    }

    private func color(for index: Int) -> NSColor {
        Self.lanePalette[abs(index) % Self.lanePalette.count]
    }

    // MARK: - Drawing

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        if rows.isEmpty {
            let msg: String
            if isFiltered {
                msg = L("未找到匹配的提交记录（点击搜索框右侧 × 可清空筛选）", "No matching commits found (click × in the search box to clear the filter)")
            } else {
                msg = L("暂无提交记录（在工作区改动后点击「\(GitGlossary.describe(.commit, mode: terminologyMode).title)」即可生成首个图谱节点）", "No commits yet (make changes and click \"\(GitGlossary.describe(.commit, mode: terminologyMode).title)\" to create the first graph node)")
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            (msg as NSString).draw(in: NSRect(x: 16, y: 24, width: max(120, bounds.width - 32), height: 60), withAttributes: attrs)
            return
        }

        let rH = rowHeight
        let topPad: CGFloat = 6.0
        let firstVisible = max(0, Int(floor((dirtyRect.minY - topPad) / rH)) - 1)
        let lastVisible = min(rows.count - 1, Int(ceil((dirtyRect.maxY - topPad) / rH)) + 1)
        guard firstVisible <= lastVisible else { return }

        let graphW = graphColumnWidth
        let showWideMeta = !isCompactWidth && bounds.width >= 560

        // 1. 先绘制行背景（选中 / 悬停 / 拖拽目标高亮 / 新手模式卡片底色）
        for i in firstVisible...lastVisible {
            let row = rows[i]
            let yTop = topPad + CGFloat(i) * rH
            let rowRect = NSRect(x: 4, y: yTop + 1, width: bounds.width - 8, height: rH - 2)
            let isSelected = (row.commit.fullHash == selectedCommitHash)
            let isHovered = (hoveredRowIndex == i)
            let isDropTarget = (dragTargetRowIndex == i && dragSourceRowIndex != i)

            if isDropTarget {
                let path = NSBezierPath(roundedRect: rowRect, xRadius: 7, yRadius: 7)
                NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
                path.fill()
                NSColor.controlAccentColor.withAlphaComponent(0.85).setStroke()
                path.lineWidth = 1.6
                let dash: [CGFloat] = [5, 3]
                path.setLineDash(dash, count: 2, phase: 0)
                path.stroke()
            } else if isSelected {
                let path = NSBezierPath(roundedRect: rowRect, xRadius: 6, yRadius: 6)
                NSColor.controlAccentColor.withAlphaComponent(0.20).setFill()
                path.fill()
            } else if isHovered {
                let path = NSBezierPath(roundedRect: rowRect, xRadius: 6, yRadius: 6)
                NSColor.labelColor.withAlphaComponent(0.06).setFill()
                path.fill()
            } else if visualStyle == .simpleSaveLoad {
                let cardRect = NSRect(x: graphW - 4, y: yTop + 3, width: max(80, bounds.width - graphW - 4), height: rH - 6)
                let path = NSBezierPath(roundedRect: cardRect, xRadius: 7, yRadius: 7)
                NSColor.labelColor.withAlphaComponent(0.032).setFill()
                path.fill()
            }
        }

        // 2. 绘制轨道连线（平滑三次贝塞尔分叉/合并曲线）
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let trackWidth: CGFloat = visualStyle == .simpleSaveLoad ? 2.6 : 2.1

        for i in firstVisible...lastVisible {
            let row = rows[i]
            let yTop = topPad + CGFloat(i) * rH
            let yMid = yTop + rH * 0.5
            let yBot = yTop + rH

            for edge in row.upperEdges {
                let x1 = laneX(edge.fromLane)
                let x2 = laneX(edge.toLane)
                ctx.setStrokeColor(color(for: edge.colorIndex).cgColor)
                ctx.setLineWidth(trackWidth)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: x1, y: yTop))
                if abs(x1 - x2) < 0.5 {
                    ctx.addLine(to: CGPoint(x: x2, y: yMid))
                } else {
                    let cy = yTop + (yMid - yTop) * 0.55
                    ctx.addCurve(to: CGPoint(x: x2, y: yMid),
                                 control1: CGPoint(x: x1, y: cy),
                                 control2: CGPoint(x: x2, y: cy))
                }
                ctx.strokePath()
            }

            for edge in row.lowerEdges {
                let x1 = laneX(edge.fromLane)
                let x2 = laneX(edge.toLane)
                ctx.setStrokeColor(color(for: edge.colorIndex).cgColor)
                ctx.setLineWidth(trackWidth)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: x1, y: yMid))
                if abs(x1 - x2) < 0.5 {
                    ctx.addLine(to: CGPoint(x: x2, y: yBot))
                } else {
                    let cy = yMid + (yBot - yMid) * 0.55
                    ctx.addCurve(to: CGPoint(x: x2, y: yBot),
                                 control1: CGPoint(x: x1, y: cy),
                                 control2: CGPoint(x: x2, y: cy))
                }
                ctx.strokePath()
            }
        }
        ctx.restoreGState()

        // 3. 绘制节点圆点、Ref 胶囊标签与文字内容
        for i in firstVisible...lastVisible {
            let row = rows[i]
            let yTop = topPad + CGFloat(i) * rH
            let yMid = yTop + rH * 0.5
            let nodeX = laneX(row.lane)
            let nodeColor = color(for: row.colorIndex)
            let radius: CGFloat = row.commit.isHead ? 5.6 : (visualStyle == .simpleSaveLoad ? 5.0 : 4.2)

            if row.commit.isHead {
                let haloRect = NSRect(x: nodeX - radius - 3.2, y: yMid - radius - 3.2, width: (radius + 3.2) * 2, height: (radius + 3.2) * 2)
                nodeColor.withAlphaComponent(0.28).setFill()
                NSBezierPath(ovalIn: haloRect).fill()
            }

            let dotRect = NSRect(x: nodeX - radius, y: yMid - radius, width: radius * 2, height: radius * 2)
            let dotPath = NSBezierPath(ovalIn: dotRect)
            if row.commit.isMergeCommit {
                NSColor.textBackgroundColor.setFill()
                dotPath.fill()
                nodeColor.setStroke()
                dotPath.lineWidth = 2.2
                dotPath.stroke()
            } else {
                nodeColor.setFill()
                dotPath.fill()
                NSColor.textBackgroundColor.withAlphaComponent(0.75).setStroke()
                dotPath.lineWidth = 1.2
                dotPath.stroke()
            }

            // 文字区布局
            var textX = graphW + 4.0
            let rightMargin: CGFloat = 10.0
            let metaReserve: CGFloat = showWideMeta ? 236.0 : 0.0
            let maxMessageRight = max(textX + 60, bounds.width - rightMargin - metaReserve)

            // 绘制分支 / 标签胶囊（HEAD / Local / Remote / Tag）
            let pillY = visualStyle == .simpleSaveLoad ? (yTop + 7.0) : (yMid - 8.5)
            for ref in row.commit.refs.prefix(3) {
                let pillText: String
                let pillColor: NSColor
                switch ref.kind {
                case .headBranch:
                    pillText = terminologyMode == .saveLoadMetaphor ? L("★ 当前世界: \(ref.name)", "★ Current: \(ref.name)") : "⎇ \(ref.name)"
                    pillColor = .systemBlue
                case .headDetached:
                    pillText = "HEAD"
                    pillColor = .systemOrange
                case .localBranch:
                    pillText = "⎇ \(ref.name)"
                    pillColor = .systemGreen
                case .remoteBranch:
                    pillText = "☁ \(ref.name)"
                    pillColor = .systemPurple
                case .tag:
                    pillText = "🏷 \(ref.name)"
                    pillColor = .systemOrange
                }

                let pillFont = NSFont.systemFont(ofSize: 10.0, weight: .semibold)
                let size = (pillText as NSString).size(withAttributes: [.font: pillFont])
                let pillW = min(size.width + 10.0, 140.0)
                if textX + pillW + 4.0 > maxMessageRight { break }
                let pillRect = NSRect(x: textX, y: pillY, width: pillW, height: 17.0)
                let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 4.5, yRadius: 4.5)
                pillColor.withAlphaComponent(ref.kind == .headBranch ? 0.24 : 0.16).setFill()
                pillPath.fill()
                pillColor.withAlphaComponent(0.55).setStroke()
                pillPath.lineWidth = 0.8
                pillPath.stroke()

                let pStyle = NSMutableParagraphStyle()
                pStyle.lineBreakMode = .byTruncatingTail
                (pillText as NSString).draw(
                    in: NSRect(x: pillRect.minX + 5, y: pillRect.minY + 1.5, width: pillW - 10, height: 14),
                    withAttributes: [
                        .font: pillFont,
                        .foregroundColor: pillColor,
                        .paragraphStyle: pStyle
                    ]
                )
                textX += pillW + 5.0
            }

            let msgStyle = NSMutableParagraphStyle()
            msgStyle.lineBreakMode = .byTruncatingTail

            if visualStyle == .simpleSaveLoad {
                let titleFont = NSFont.systemFont(ofSize: 12.0, weight: row.commit.isHead ? .semibold : .medium)
                let titleW = max(40, maxMessageRight - textX)
                (row.commit.message as NSString).draw(
                    in: NSRect(x: textX, y: yTop + 6.5, width: titleW, height: 17),
                    withAttributes: [
                        .font: titleFont,
                        .foregroundColor: NSColor.labelColor,
                        .paragraphStyle: msgStyle
                    ]
                )
                let prefix = terminologyMode == .saveLoadMetaphor ? L("存档点", "Save Point") : L("版本", "Commit")
                let subText = "\(prefix) #\(row.commit.shortHash) · \(row.commit.author) · \(row.commit.relativeDate)"
                (subText as NSString).draw(
                    in: NSRect(x: graphW + 4.0, y: yTop + 25.0, width: max(60, bounds.width - graphW - 14.0), height: 15),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .paragraphStyle: msgStyle
                    ]
                )
            } else {
                let titleFont = NSFont.systemFont(ofSize: 11.5, weight: row.commit.isHead ? .semibold : .regular)
                let titleW = max(40, maxMessageRight - textX)
                (row.commit.message as NSString).draw(
                    in: NSRect(x: textX, y: yMid - 7.5, width: titleW, height: 16),
                    withAttributes: [
                        .font: titleFont,
                        .foregroundColor: NSColor.labelColor,
                        .paragraphStyle: msgStyle
                    ]
                )

                if showWideMeta {
                    let hashX = bounds.width - rightMargin - 226.0
                    let authorX = bounds.width - rightMargin - 166.0
                    let dateX = bounds.width - rightMargin - 84.0

                    (row.commit.shortHash as NSString).draw(
                        in: NSRect(x: hashX, y: yMid - 7.0, width: 56, height: 15),
                        withAttributes: [
                            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
                            .foregroundColor: NSColor.tertiaryLabelColor,
                            .paragraphStyle: msgStyle
                        ]
                    )
                    (row.commit.author as NSString).draw(
                        in: NSRect(x: authorX, y: yMid - 7.0, width: 78, height: 15),
                        withAttributes: [
                            .font: NSFont.systemFont(ofSize: 10.5),
                            .foregroundColor: NSColor.secondaryLabelColor,
                            .paragraphStyle: msgStyle
                        ]
                    )
                    let rightStyle = NSMutableParagraphStyle()
                    rightStyle.alignment = .right
                    rightStyle.lineBreakMode = .byTruncatingTail
                    (row.commit.relativeDate as NSString).draw(
                        in: NSRect(x: dateX, y: yMid - 7.0, width: 84, height: 15),
                        withAttributes: [
                            .font: NSFont.systemFont(ofSize: 10.5),
                            .foregroundColor: NSColor.tertiaryLabelColor,
                            .paragraphStyle: rightStyle
                        ]
                    )
                }
            }
        }

        // 4. 拖拽交互连线与悬浮提示胶囊
        if let srcIdx = dragSourceRowIndex,
           rows.indices.contains(srcIdx),
           let dragPt = currentDragPoint {
            let srcRow = rows[srcIdx]
            let srcPt = NSPoint(x: laneX(srcRow.lane), y: topPad + CGFloat(srcIdx) * rH + rH * 0.5)
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(2.2)
            ctx.setLineDash(phase: 0, lengths: [6, 4])
            ctx.beginPath()
            ctx.move(to: srcPt)
            ctx.addLine(to: dragPt)
            ctx.strokePath()
            ctx.restoreGState()

            let labelText: String
            if let dstIdx = dragTargetRowIndex, dstIdx != srcIdx, rows.indices.contains(dstIdx) {
                let dstHash = rows[dstIdx].commit.shortHash
                labelText = terminologyMode == .saveLoadMetaphor
                    ? L("松开以合并 / 搬运到存档 #\(dstHash)", "Drop to Merge / Cherry-Pick onto #\(dstHash)")
                    : L("松开执行 Merge / Cherry-pick / Rebase → \(dstHash)", "Drop to Merge / Cherry-Pick / Rebase → \(dstHash)")
            } else {
                labelText = L("拖到目标节点松开…", "Drag onto target commit…")
            }
            let badgeFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
            let sz = (labelText as NSString).size(withAttributes: [.font: badgeFont])
            let badgeRect = NSRect(
                x: min(bounds.width - sz.width - 20, max(8, dragPt.x + 12)),
                y: max(6, dragPt.y - 24),
                width: sz.width + 16,
                height: 22
            )
            let path = NSBezierPath(roundedRect: badgeRect, xRadius: 6, yRadius: 6)
            NSColor.controlAccentColor.setFill()
            path.fill()
            (labelText as NSString).draw(
                in: NSRect(x: badgeRect.minX + 8, y: badgeRect.minY + 3.5, width: sz.width, height: 15),
                withAttributes: [.font: badgeFont, .foregroundColor: NSColor.white]
            )
        }
    }

    // MARK: - Mouse & Drag Interaction

    public override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let idx = rowIndex(at: pt)
        if idx != hoveredRowIndex {
            hoveredRowIndex = idx
            updateHoverTooltip(for: idx)
            needsDisplay = true
        }
    }

    public override func mouseExited(with event: NSEvent) {
        hoveredRowIndex = nil
        needsDisplay = true
    }

    private func updateHoverTooltip(for idx: Int?) {
        guard showHoverExplanations, let idx, rows.indices.contains(idx) else {
            toolTip = nil
            return
        }
        let c = rows[idx].commit
        let hint = GitGlossary.describe(.graphNode, mode: terminologyMode)
        let refsText = c.refs.isEmpty ? "" : L("\n标签/分支：", "\nRefs: ") + c.refs.map(\.name).joined(separator: ", ")
        toolTip = L("\(c.message)\n编号：\(c.shortHash) · 作者：\(c.author) · \(c.relativeDate)\(refsText)\n\n💡 \(hint.explanation)", "\(c.message)\nHash: \(c.shortHash) · Author: \(c.author) · \(c.relativeDate)\(refsText)\n\n💡 \(hint.explanation)")
    }

    public override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        mouseDownPoint = pt
        mouseDownRowIndex = rowIndex(at: pt)
        dragSourceRowIndex = nil
        dragTargetRowIndex = nil
        currentDragPoint = nil

        if let idx = mouseDownRowIndex, rows.indices.contains(idx) {
            let commit = rows[idx].commit
            selectedCommitHash = commit.fullHash
            onSelectCommit?(commit)
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let downPt = mouseDownPoint, let downIdx = mouseDownRowIndex, rows.indices.contains(downIdx) else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let dist = hypot(pt.x - downPt.x, pt.y - downPt.y)
        if dist >= 8.0 {
            dragSourceRowIndex = downIdx
            currentDragPoint = pt
            dragTargetRowIndex = rowIndex(at: pt)
            needsDisplay = true
        }
    }

    public override func mouseUp(with event: NSEvent) {
        if let srcIdx = dragSourceRowIndex,
           let dstIdx = dragTargetRowIndex,
           srcIdx != dstIdx,
           rows.indices.contains(srcIdx),
           rows.indices.contains(dstIdx) {
            let src = rows[srcIdx].commit
            let dst = rows[dstIdx].commit
            dragSourceRowIndex = nil
            dragTargetRowIndex = nil
            currentDragPoint = nil
            mouseDownPoint = nil
            mouseDownRowIndex = nil
            needsDisplay = true
            onDragDropCommits?(src, dst)
            return
        }
        dragSourceRowIndex = nil
        dragTargetRowIndex = nil
        currentDragPoint = nil
        mouseDownPoint = nil
        mouseDownRowIndex = nil
        needsDisplay = true
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        guard let idx = rowIndex(at: pt), rows.indices.contains(idx) else { return nil }
        let commit = rows[idx].commit
        selectedCommitHash = commit.fullHash
        onSelectCommit?(commit)

        let mode = terminologyMode
        let m = NSMenu(title: L("节点操作", "Commit Actions"))

        func addItem(_ key: GitActionKey, icon: String, action: Selector, isDestructive: Bool = false) {
            let desc = GitGlossary.describe(key, mode: mode)
            let prefix = isDestructive ? "⚠️ " : ""
            let item = NSMenuItem(title: "\(prefix)\(desc.title)", action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = commit
            item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            if showHoverExplanations {
                item.toolTip = desc.explanation
            }
            m.addItem(item)
        }

        let header = NSMenuItem(title: L("节点 \(commit.shortHash)：\(String(commit.message.prefix(28)))", "Commit \(commit.shortHash): \(String(commit.message.prefix(28)))"), action: nil, keyEquivalent: "")
        header.isEnabled = false
        m.addItem(header)
        m.addItem(.separator())

        addItem(.checkout, icon: "arrow.uturn.right.circle", action: #selector(menuCheckout(_:)))
        addItem(.createBranch, icon: "arrow.triangle.branch", action: #selector(menuCreateBranch(_:)))
        addItem(.merge, icon: "arrow.triangle.merge", action: #selector(menuMerge(_:)))
        addItem(.cherryPick, icon: "sparkles", action: #selector(menuCherryPick(_:)))
        if visualStyle == .proGraph {
            addItem(.rebase, icon: "arrow.up.and.down.text.horizontal", action: #selector(menuRebase(_:)))
        }
        m.addItem(.separator())
        addItem(.revert, icon: "arrow.counterclockwise", action: #selector(menuRevert(_:)))
        addItem(.resetSoft, icon: "clock.arrow.circlepath", action: #selector(menuResetSoft(_:)))
        addItem(.resetHard, icon: "exclamationmark.triangle", action: #selector(menuResetHard(_:)), isDestructive: true)
        m.addItem(.separator())
        addItem(.createTag, icon: "tag", action: #selector(menuCreateTag(_:)))

        let copyItem = NSMenuItem(title: L("复制完整 Commit ID (\(commit.shortHash))", "Copy Full Commit ID (\(commit.shortHash))"), action: #selector(menuCopyHash(_:)), keyEquivalent: "")
        copyItem.target = self
        copyItem.representedObject = commit
        copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        m.addItem(copyItem)

        return m
    }

    @objc private func menuCheckout(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.checkout(c)) }
    }
    @objc private func menuCreateBranch(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.createBranch(c)) }
    }
    @objc private func menuMerge(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.mergeIntoCurrent(c)) }
    }
    @objc private func menuRebase(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.rebaseOnto(c)) }
    }
    @objc private func menuCherryPick(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.cherryPick(c)) }
    }
    @objc private func menuRevert(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.revert(c)) }
    }
    @objc private func menuResetSoft(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.resetSoft(c)) }
    }
    @objc private func menuResetHard(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.resetHard(c)) }
    }
    @objc private func menuCreateTag(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.createTag(c)) }
    }
    @objc private func menuCopyHash(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? GitGraphCommit { onNodeAction?(.copyHash(c)) }
    }
}
