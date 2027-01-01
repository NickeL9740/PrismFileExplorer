import Foundation
import AppKit
import PrismCore

@MainActor
public final class SidebarNode: NSObject {
    public enum Kind {
        case sectionHeader(SidebarSectionID)
        case networkServersHeader
        case serverBookmark(ServerBookmark)
        case connectServerShortcut
        case recents
        case trash
        case mobileDevice(DetectedMobileDevice)
        case folder(URL)
        case colorTag(CustomColorTag)
        case starRating(minStars: Int)
    }

    public var title: String
    public let kind: Kind
    public let symbolName: String?
    public var children: [SidebarNode]?
    public var hasLoadedChildren: Bool = false
    public var isLoadingChildren: Bool = false
    /// 是否允许作为目录树节点展开并加载子目录（常用收藏里的扁平快捷入口必须为 false）
    public let allowsChildren: Bool

    /// 是否为侧边栏统一胶囊分组标题行（包含标准分组与网络与服务器分组）
    public var isSectionHeader: Bool {
        switch kind {
        case .sectionHeader, .networkServersHeader: return true
        default: return false
        }
    }

    public init(title: String, kind: Kind, symbolName: String? = nil, children: [SidebarNode]? = nil, allowsChildren: Bool = true) {
        self.title = title
        self.kind = kind
        self.symbolName = symbolName
        self.allowsChildren = allowsChildren
        self.children = allowsChildren ? children : []
        self.hasLoadedChildren = !allowsChildren || (children != nil)
    }

    /// 纯后台可安全调用的目录枚举工具（跳过隐藏文件与包目录）
    public nonisolated static func enumerateSubdirectories(at url: URL) -> [URL] {
        let fm = FileManager.default
        let contents = (try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return contents.filter { item in
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            return (vals?.isDirectory ?? false) && !(vals?.isPackage ?? false)
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    public func loadChildrenIfNeeded() {
        guard allowsChildren else {
            children = []
            hasLoadedChildren = true
            return
        }
        guard !hasLoadedChildren else { return }
        hasLoadedChildren = true
        isLoadingChildren = false
        guard case let .folder(url) = kind else {
            children = []
            return
        }
        let dirs = Self.enumerateSubdirectories(at: url)
        children = dirs.map { SidebarNode(title: $0.lastPathComponent, kind: .folder($0), symbolName: "folder") }
    }

    /// 将后台枚举完成的子目录列表增量合并到节点，复用现有实例保留展开状态与后代缓存
    @discardableResult
    public func applyEnumeratedSubdirectories(_ dirs: [URL]) -> Bool {
        guard allowsChildren else { return false }
        hasLoadedChildren = true
        isLoadingChildren = false
        let oldChildren = children ?? []
        var existingByPath: [String: SidebarNode] = [:]
        existingByPath.reserveCapacity(oldChildren.count)
        var oldPaths: [String] = []
        oldPaths.reserveCapacity(oldChildren.count)
        for child in oldChildren {
            if case let .folder(childURL) = child.kind {
                let p = childURL.standardizedFileURL.path
                existingByPath[p] = child
                oldPaths.append(p)
            }
        }

        var newChildren: [SidebarNode] = []
        newChildren.reserveCapacity(dirs.count)
        var newPaths: [String] = []
        newPaths.reserveCapacity(dirs.count)
        for dir in dirs {
            let p = dir.standardizedFileURL.path
            newPaths.append(p)
            if let reused = existingByPath[p] {
                newChildren.append(reused)
            } else {
                newChildren.append(SidebarNode(title: dir.lastPathComponent, kind: .folder(dir), symbolName: "folder"))
            }
        }

        guard oldPaths != newPaths || children == nil else { return false }
        children = newChildren
        return true
    }

    /// 增量刷新已加载文件夹节点的直接子目录：复用同名同路径的现有 SidebarNode 实例以保留其展开状态与后代缓存，返回是否有变化
    @discardableResult
    public func refreshChildrenPreservingExisting() -> Bool {
        guard allowsChildren, case let .folder(url) = kind, hasLoadedChildren else { return false }
        return applyEnumeratedSubdirectories(Self.enumerateSubdirectories(at: url))
    }

    /// 统计当前已加载到内存中的后代节点总数
    public func loadedDescendantCount() -> Int {
        guard let kids = children, !kids.isEmpty else { return 0 }
        var total = kids.count
        for child in kids {
            total += child.loadedDescendantCount()
        }
        return total
    }

    /// 收起大型目录子树时释放其后代节点数组（下次展开自动按需重新加载），防止 5,000+ 节点展开后长期驻留内存
    @discardableResult
    public func pruneChildrenIfLarge(threshold: Int = 64) -> Int {
        guard case .folder = kind, hasLoadedChildren else { return 0 }
        let count = loadedDescendantCount()
        guard count >= threshold else { return 0 }
        children = nil
        hasLoadedChildren = false
        return count
    }
}

/// 支持 ⌘ + 左键与鼠标中键在新标签页打开目录的侧边栏 NSOutlineView
@MainActor
private final class SidebarOutlineView: NSOutlineView {
    var onOpenRowInNewTab: ((Int) -> Void)?
    var onDragExitedOrEnded: (() -> Void)?
    /// 放手落盘期间禁止 AppKit 自动强行展开目标目录（除非用户此前已持续悬停满 1.0s）
    var suppressAutoExpandDuringDrop: Bool = false
    /// 记录右键点击命中顶部悬浮分组标题时的真实行号（避免被下方滚过的内容行劫持）
    var lastRightClickedRow: Int = -1

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 精确命中检测：优先匹配处于悬浮置顶状态的分组标题行（兼容 AppKit 内部视图坐标系）
    func effectiveRow(for event: NSEvent) -> Int {
        var floatingRow = -1
        enumerateAvailableRowViews { rowView, r in
            guard rowView.isFloating, !rowView.isHidden else { return }
            let localPt = rowView.convert(event.locationInWindow, from: nil)
            if rowView.bounds.contains(localPt) {
                floatingRow = r
            }
        }
        if floatingRow >= 0 { return floatingRow }
        let pt = convert(event.locationInWindow, from: nil)
        return self.row(at: pt)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = effectiveRow(for: event)
        lastRightClickedRow = row
        guard row >= 0 else { return super.menu(for: event) }
        return self.menu
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        onDragExitedOrEnded?()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        super.draggingEnded(sender)
        onDragExitedOrEnded?()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        suppressAutoExpandDuringDrop = true
        defer { suppressAutoExpandDuringDrop = false }
        return super.performDragOperation(sender)
    }

    override func expandItem(_ item: Any?, expandChildren: Bool) {
        if suppressAutoExpandDuringDrop { return }
        super.expandItem(item, expandChildren: expandChildren)
    }

    /// 分组标题行由统一胶囊视图自行渲染折叠箭头，隐藏系统原生外置倒三角避免边框重叠
    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        if row >= 0, let node = self.item(atRow: row) as? SidebarNode, node.isSectionHeader {
            return .zero
        }
        return super.frameOfOutlineCell(atRow: row)
    }

    /// 分组标题行单元格铺满整行宽度，使圆角胶囊左右边距与箭头内边距完全统一
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let base = super.frameOfCell(atColumn: column, row: row)
        if row >= 0, let node = self.item(atRow: row) as? SidebarNode, node.isSectionHeader {
            return NSRect(x: 0, y: base.origin.y, width: bounds.width, height: base.height)
        }
        return base
    }

    override func mouseDown(with event: NSEvent) {
        let row = effectiveRow(for: event)
        if event.modifierFlags.contains(.command) {
            if row >= 0, let node = self.item(atRow: row) as? SidebarNode, case .folder = node.kind {
                onOpenRowInNewTab?(row)
                return
            }
        }
        // 分组标题行整行任意位置单击即可平滑展开/收起（含顶部悬浮置顶状态）
        if row >= 0,
           let node = self.item(atRow: row) as? SidebarNode,
           node.isSectionHeader {
            if isItemExpanded(node) {
                animator().collapseItem(node)
            } else {
                animator().expandItem(node)
            }
            return
        }
        super.mouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 {
            let row = effectiveRow(for: event)
            if row >= 0, let node = self.item(atRow: row) as? SidebarNode, case .folder = node.kind {
                onOpenRowInNewTab?(row)
                return
            }
        }
        super.otherMouseDown(with: event)
    }
}

/// 侧边栏可锁定水平滚动的滚动视图：默认禁用左右滚动并锁死 origin.x == 0，防止触控板误触造成左右晃动
@MainActor
private final class SidebarLockableScrollView: NSScrollView {
    var horizontalScrollEnabled: Bool = false

    override func scrollWheel(with event: NSEvent) {
        if !horizontalScrollEnabled {
            let dx = abs(event.scrollingDeltaX)
            let dy = abs(event.scrollingDeltaY)
            if dx > dy && dx > 0.01 {
                if contentView.bounds.origin.x != 0 {
                    contentView.setBoundsOrigin(NSPoint(x: 0, y: contentView.bounds.origin.y))
                }
                return
            }
        }
        super.scrollWheel(with: event)
        if !horizontalScrollEnabled && contentView.bounds.origin.x != 0 {
            contentView.setBoundsOrigin(NSPoint(x: 0, y: contentView.bounds.origin.y))
        }
    }
}

/// 侧边栏统一分组标题胶囊单元格：圆角底色、细边框、内置折叠箭头、标题文字与置顶图钉徽标在同一坐标体系内排版
@MainActor
private final class SidebarSectionHeaderCellView: NSTableCellView {
    private let pillView = NSView()
    private let chevronView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let pinView = NSImageView()
    private var pillTrailingConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        pillView.translatesAutoresizingMaskIntoConstraints = false
        pillView.wantsLayer = true
        pillView.layer?.cornerRadius = 6
        pillView.layer?.borderWidth = 0.5
        addSubview(pillView)

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.contentTintColor = .secondaryLabelColor
        pillView.addSubview(chevronView)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pillView.addSubview(titleLabel)

        pinView.translatesAutoresizingMaskIntoConstraints = false
        pinView.imageScaling = .scaleProportionallyDown
        let pinCfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        pinView.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: L("已置顶", "Pinned"))?.withSymbolConfiguration(pinCfg)
        pinView.contentTintColor = NSColor.controlAccentColor.withAlphaComponent(0.85)
        pinView.isHidden = true
        pinView.toolTip = L("已置顶到顶部固定区（右键可取消置顶）", "Pinned to top section (right-click to unpin)")
        pillView.addSubview(pinView)

        let trailing = pillView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
        pillTrailingConstraint = trailing

        NSLayoutConstraint.activate([
            pillView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            trailing,
            pillView.topAnchor.constraint(equalTo: topAnchor, constant: 2.5),
            pillView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2.5),

            chevronView.leadingAnchor.constraint(equalTo: pillView.leadingAnchor, constant: 8),
            chevronView.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 11),
            chevronView.heightAnchor.constraint(equalToConstant: 11),

            titleLabel.leadingAnchor.constraint(equalTo: chevronView.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(equalTo: pinView.leadingAnchor, constant: -4),
            titleLabel.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),

            pinView.trailingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: -8),
            pinView.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),
            pinView.widthAnchor.constraint(equalToConstant: 11),
            pinView.heightAnchor.constraint(equalToConstant: 11)
        ])
    }

    func configure(title: String, isExpanded: Bool, isPinned: Bool, isDark: Bool, isNativeSystem: Bool = false) {
        titleLabel.stringValue = title
        updateExpanded(isExpanded)
        updatePinned(isPinned)
        updateAppearance(isDark: isDark, isNativeSystem: isNativeSystem)
    }

    func updateExpanded(_ isExpanded: Bool) {
        let symbolName = isExpanded ? "chevron.down" : "chevron.right"
        let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }

    func updatePinned(_ isPinned: Bool) {
        pinView.isHidden = !isPinned
    }

    func updateAppearance(isDark: Bool, isNativeSystem: Bool = false) {
        if isNativeSystem {
            pillView.layer?.backgroundColor = NSColor.clear.cgColor
            pillView.layer?.borderColor = NSColor.clear.cgColor
            pillView.layer?.borderWidth = 0
        } else {
            pillView.layer?.borderWidth = 0.5
            pillView.layer?.backgroundColor = (isDark
                ? NSColor(calibratedWhite: 1.0, alpha: 0.055)
                : NSColor(calibratedWhite: 0.0, alpha: 0.045)).cgColor
            pillView.layer?.borderColor = (isDark
                ? NSColor(calibratedWhite: 1.0, alpha: 0.11)
                : NSColor(calibratedWhite: 0.0, alpha: 0.10)).cgColor
        }
    }

    override func layout() {
        super.layout()
        syncVisibleTrailingInset()
    }

    func syncVisibleTrailingInset() {
        guard let trailingConstraint = pillTrailingConstraint, bounds.width > 1 else { return }
        guard let sv = enclosingScrollView else {
            if abs(trailingConstraint.constant - (-6)) > 0.5 { trailingConstraint.constant = -6 }
            return
        }
        let clip = sv.contentView
        let visibleRightX = convert(NSPoint(x: clip.bounds.maxX, y: 0), from: clip).x
        let effectiveRight = max(80, min(bounds.width, visibleRightX))
        let inset = max(6, bounds.width - effectiveRight + 6)
        if abs(trailingConstraint.constant - (-inset)) > 0.5 {
            trailingConstraint.constant = -inset
        }
    }
}

/// 侧边栏带右侧附件（如磁盘推出按钮、移动设备徽标）的单元格：在允许水平滚动时自动贴紧当前可见视口右缘，避免按钮被挤出可视区
@MainActor
private final class SidebarTrailingAccessoryCellView: NSTableCellView {
    private var trailingConstraint: NSLayoutConstraint?
    private var baseTrailingInset: CGFloat = 4
    private var minTrailingX: CGFloat = 72

    private func overlayScrollerReserve(for scrollView: NSScrollView?) -> CGFloat {
        if let sv = scrollView {
            guard sv.hasVerticalScroller, sv.scrollerStyle == .overlay else { return 0 }
            let controlSize = sv.verticalScroller?.controlSize ?? .regular
            return NSScroller.scrollerWidth(for: controlSize, scrollerStyle: .overlay)
        }
        guard NSScroller.preferredScrollerStyle == .overlay else { return 0 }
        return NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
    }

    func bindTrailingAccessoryConstraint(_ constraint: NSLayoutConstraint, baseInset: CGFloat = 4, minTrailingX: CGFloat = 72) {
        self.trailingConstraint = constraint
        self.baseTrailingInset = baseInset
        self.minTrailingX = minTrailingX
        let initialInset = baseInset + overlayScrollerReserve(for: enclosingScrollView)
        if abs(constraint.constant - (-initialInset)) > 0.5 {
            constraint.constant = -initialInset
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncVisibleTrailingInset()
    }

    override func layout() {
        super.layout()
        syncVisibleTrailingInset()
    }

    func syncVisibleTrailingInset() {
        guard let trailingConstraint, bounds.width > 1 else { return }
        guard let sv = enclosingScrollView else {
            let targetInset = baseTrailingInset + overlayScrollerReserve(for: nil)
            if abs(trailingConstraint.constant - (-targetInset)) > 0.5 {
                trailingConstraint.constant = -targetInset
            }
            return
        }
        // Overlay 滚动条悬浮在内容区右侧，需按系统滚动条宽度额外预留避让槽位，避免推出按钮/设备徽标与滚动条重叠；
        // Legacy 滚动条已由 AppKit 自动缩窄 clip.bounds，无需重复预留。
        let targetBaseInset = baseTrailingInset + overlayScrollerReserve(for: sv)
        let clip = sv.contentView
        let visibleRightX = convert(NSPoint(x: clip.bounds.maxX, y: 0), from: clip).x
        let effectiveRight = max(minTrailingX, min(bounds.width, visibleRightX))
        let inset = max(targetBaseInset, bounds.width - effectiveRight + targetBaseInset)
        if abs(trailingConstraint.constant - (-inset)) > 0.5 {
            trailingConstraint.constant = -inset
        }
    }
}

/// 侧边栏目录树自定义行视图：支持 IDE 风格 同级缩进竖线（含活动分支高亮）、彩虹层级色线、经典 ├ ─ └ 树形连线与层级色带
@MainActor
private final class PrismStickySidebarHeaderOverlay: NSView {
    let cellView = SidebarSectionHeaderCellView()
    var onLeftClick: (() -> Void)?
    var onRightClick: ((NSEvent) -> Void)?

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        cellView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cellView)
        NSLayoutConstraint.activate([
            cellView.topAnchor.constraint(equalTo: topAnchor),
            cellView.bottomAnchor.constraint(equalTo: bottomAnchor),
            cellView.leadingAnchor.constraint(equalTo: leadingAnchor),
            cellView.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseDown(with event: NSEvent) {
        onLeftClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event)
    }
}

/// 侧边栏目录树单层吸顶母目录视图（最多置顶 1 个当前展开的母目录，与下方目录树缩进、竖线、左侧色条 1:1 像素对齐；点击箭头折叠、点击目录名导航、右键呼出菜单）
@MainActor
private final class PrismStickyParentFolderOverlay: NSView {
    struct GuideLine {
        let x: CGFloat
        let color: NSColor
        let lineWidth: CGFloat
    }

    private let chevronButton = NSButton()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var chevronLeadingConstraint: NSLayoutConstraint!
    private var iconLeadingConstraint: NSLayoutConstraint!

    private var guideLines: [GuideLine] = []
    private var selfGuideLine: GuideLine? = nil
    private var depthBarColor: NSColor? = nil
    private var depthTintFill: NSColor? = nil
    private var hairlineColor: NSColor = NSColor(calibratedWhite: 1.0, alpha: 0.08)

    var onToggleCollapse: (() -> Void)?
    var onNavigate: (() -> Void)?
    var onRightClick: ((NSEvent) -> Void)?

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        chevronButton.translatesAutoresizingMaskIntoConstraints = false
        chevronButton.isBordered = false
        chevronButton.bezelStyle = .inline
        chevronButton.title = ""
        let chevCfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        chevronButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: L("折叠母目录", "Collapse Parent Folder"))?.withSymbolConfiguration(chevCfg)
        chevronButton.contentTintColor = .secondaryLabelColor
        chevronButton.target = self
        chevronButton.action = #selector(handleChevronClick)
        chevronButton.toolTip = L("点击折叠当前母目录", "Click to collapse parent folder")
        addSubview(chevronButton)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(titleLabel)

        chevronLeadingConstraint = chevronButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        iconLeadingConstraint = iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28)

        NSLayoutConstraint.activate([
            chevronLeadingConstraint,
            chevronButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronButton.widthAnchor.constraint(equalToConstant: 16),
            chevronButton.heightAnchor.constraint(equalToConstant: 16),

            iconLeadingConstraint,
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        title: String,
        url: URL,
        symbolName: String?,
        rowLevel: Int,
        chevronMidX: CGFloat,
        iconLeadingX: CGFloat,
        guideLines: [GuideLine],
        selfGuideLine: GuideLine?,
        treeStyle: SidebarTreeStyle,
        isDark: Bool,
        showcasePrivacyMode: Bool = false
    ) {
        if showcasePrivacyMode && !ShowcasePrivacyMasker.isStandardSystemSidebarFolder(path: url.path) {
            PrismRedactedPillHelper.apply(to: titleLabel, seed: title, active: true, minWidth: 44, maxWidth: 118)
        } else {
            PrismRedactedPillHelper.clear(from: titleLabel)
            titleLabel.textColor = .labelColor
            titleLabel.stringValue = title
        }
        if (symbolName == "folder" || symbolName == "folder.fill"),
           let specialIcon = SidebarFolderIconFactory.specialFolderIcon(for: url) {
            iconView.image = specialIcon
            iconView.contentTintColor = nil
        } else if let sym = symbolName {
            iconView.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            iconView.contentTintColor = .controlAccentColor
        } else {
            iconView.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
            iconView.contentTintColor = .controlAccentColor
        }

        chevronLeadingConstraint.constant = max(4, chevronMidX - 8)
        iconLeadingConstraint.constant = max(chevronMidX + 8, iconLeadingX)

        if (treeStyle == .rainbowGuides || treeStyle == .depthAccent) && rowLevel >= 2,
           (symbolName == "folder" || symbolName == "folder.fill") {
            iconView.contentTintColor = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: rowLevel - 1))
        }

        if treeStyle == .depthAccent && rowLevel >= 2 {
            let depthColor = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: rowLevel - 1)) ?? .controlAccentColor
            depthBarColor = depthColor.withAlphaComponent(0.82)
            depthTintFill = depthColor.withAlphaComponent(isDark ? 0.075 : 0.06)
        } else {
            depthBarColor = nil
            depthTintFill = nil
        }

        self.guideLines = guideLines
        self.selfGuideLine = selfGuideLine
        self.hairlineColor = isDark
            ? NSColor(calibratedWhite: 1.0, alpha: 0.07)
            : NSColor(calibratedWhite: 0.0, alpha: 0.06)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rowH = bounds.height
        if let tint = depthTintFill {
            tint.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        if let barColor = depthBarColor {
            barColor.setFill()
            let barRect = NSRect(x: 3, y: 3, width: 3, height: max(4, rowH - 6))
            NSBezierPath(roundedRect: barRect, xRadius: 1.5, yRadius: 1.5).fill()
        }
        for g in guideLines {
            let path = NSBezierPath()
            path.lineWidth = g.lineWidth
            path.move(to: NSPoint(x: g.x, y: 0))
            path.line(to: NSPoint(x: g.x, y: rowH))
            g.color.setStroke()
            path.stroke()
        }
        // 从当前吸顶母目录的折叠箭头正下方延伸出向下竖线，与下方子目录缩进线无缝衔接
        if let sg = selfGuideLine {
            let path = NSBezierPath()
            path.lineWidth = sg.lineWidth
            path.move(to: NSPoint(x: sg.x, y: 0))
            path.line(to: NSPoint(x: sg.x, y: max(0, bounds.midY - 6)))
            sg.color.setStroke()
            path.stroke()
        }
        let hl = NSBezierPath()
        hl.lineWidth = 0.5
        hl.move(to: NSPoint(x: 10, y: 0.25))
        hl.line(to: NSPoint(x: max(10, bounds.width - 10), y: 0.25))
        hairlineColor.setStroke()
        hl.stroke()
    }

    @objc private func handleChevronClick() {
        onToggleCollapse?()
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if chevronButton.frame.insetBy(dx: -4, dy: -4).contains(pt) {
            onToggleCollapse?()
        } else {
            onNavigate?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event)
    }
}

@MainActor
private final class PrismSidebarTreeRowView: NSTableRowView {
    weak var ownerOutlineView: NSOutlineView?
    weak var representedNode: SidebarNode?
    var treeStyleProvider: (() -> SidebarTreeStyle)?
    var activeAncestorsProvider: (() -> Set<ObjectIdentifier>)?

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawTreeStyleGuides()
    }

    private func drawTreeStyleGuides() {
        guard let style = treeStyleProvider?(), style != .minimal else { return }
        guard let outline = ownerOutlineView, let node = representedNode else { return }
        if node.isSectionHeader { return }
        let row = outline.row(forItem: node)
        guard row >= 0 else { return }
        let level = outline.level(forRow: row)
        guard level >= 2 else { return }

        // O(1) 读取缓存的活动祖先集合（避免滚屏重绘时每行重复遍历父链与分配 Set）
        let activeAncestors = activeAncestorsProvider?() ?? []

        // 沿父链收集从直接父级到 level == 1 的所有祖先节点
        var chain: [(ancestor: SidebarNode, childOnPath: SidebarNode, ancLevel: Int, guideX: CGFloat)] = []
        var childCursor = node
        while let parent = outline.parent(forItem: childCursor) as? SidebarNode {
            let pLevel = outline.level(forItem: parent)
            if pLevel < 1 { break }
            let pRow = outline.row(forItem: parent)
            let x: CGFloat
            if pRow >= 0 {
                let discRect = outline.frameOfOutlineCell(atRow: pRow)
                if discRect.width > 0 {
                    x = floor(discRect.midX) + 0.5
                } else {
                    x = floor(CGFloat(pLevel) * outline.indentationPerLevel + 10.0) + 0.5
                }
            } else {
                x = floor(CGFloat(pLevel) * outline.indentationPerLevel + 10.0) + 0.5
            }
            chain.append((ancestor: parent, childOnPath: childCursor, ancLevel: pLevel, guideX: x))
            childCursor = parent
        }
        guard !chain.isEmpty else { return }

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let rowH = bounds.height
        let midY = floor(bounds.midY) + 0.5

        switch style {
        case .minimal:
            return

        case .ideIndentGuides:
            for entry in chain {
                let isActive = activeAncestors.contains(ObjectIdentifier(entry.ancestor))
                let color: NSColor
                let lineWidth: CGFloat
                if isActive {
                    color = isSelected
                        ? NSColor.white.withAlphaComponent(0.70)
                        : NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.72 : 0.65)
                    lineWidth = 1.4
                } else {
                    color = isSelected
                        ? NSColor.white.withAlphaComponent(0.28)
                        : NSColor.labelColor.withAlphaComponent(isDark ? 0.17 : 0.14)
                    lineWidth = 1.0
                }
                let path = NSBezierPath()
                path.lineWidth = lineWidth
                path.move(to: NSPoint(x: entry.guideX, y: 0))
                path.line(to: NSPoint(x: entry.guideX, y: rowH))
                color.setStroke()
                path.stroke()
            }

        case .rainbowGuides:
            for entry in chain {
                let isActive = activeAncestors.contains(ObjectIdentifier(entry.ancestor))
                let baseColor = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: entry.ancLevel)) ?? .controlAccentColor
                let alpha: CGFloat = isSelected ? 0.78 : (isActive ? 0.80 : (isDark ? 0.40 : 0.34))
                let path = NSBezierPath()
                path.lineWidth = isActive ? 1.5 : 1.15
                path.move(to: NSPoint(x: entry.guideX, y: 0))
                path.line(to: NSPoint(x: entry.guideX, y: rowH))
                baseColor.withAlphaComponent(alpha).setStroke()
                path.stroke()
            }

        case .treeBranches:
            let strokeColor = isSelected
                ? NSColor.white.withAlphaComponent(0.55)
                : NSColor.labelColor.withAlphaComponent(isDark ? 0.28 : 0.24)
            strokeColor.setStroke()
            for (idx, entry) in chain.enumerated() {
                let siblings = entry.ancestor.children ?? []
                let isLastSibling = (siblings.last === entry.childOnPath)
                let path = NSBezierPath()
                path.lineWidth = 1.0
                if idx == 0 {
                    // 直接父级：绘制 ├（中间项）或 └（末尾项）
                    path.move(to: NSPoint(x: entry.guideX, y: 0))
                    path.line(to: NSPoint(x: entry.guideX, y: isLastSibling ? midY : rowH))
                    let elbowLen = max(7.0, outline.indentationPerLevel * 0.48)
                    path.move(to: NSPoint(x: entry.guideX, y: midY))
                    path.line(to: NSPoint(x: entry.guideX + elbowLen, y: midY))
                    path.stroke()
                } else if !isLastSibling {
                    // 更上层祖先：仅当该分支下方仍有兄弟节点时延续竖线
                    path.move(to: NSPoint(x: entry.guideX, y: 0))
                    path.line(to: NSPoint(x: entry.guideX, y: rowH))
                    path.stroke()
                }
            }

        case .depthAccent:
            let depthColor = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: level - 1)) ?? .controlAccentColor
            if !isSelected {
                depthColor.withAlphaComponent(isDark ? 0.075 : 0.06).setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
            }
            // 左侧 3pt 深度色条
            let barColor = isSelected ? NSColor.white.withAlphaComponent(0.85) : depthColor.withAlphaComponent(0.82)
            barColor.setFill()
            let barRect = NSRect(x: 3, y: 3, width: 3, height: max(4, rowH - 6))
            NSBezierPath(roundedRect: barRect, xRadius: 1.5, yRadius: 1.5).fill()

            // 叠加柔和缩进竖线辅助定位
            for entry in chain {
                let c = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: entry.ancLevel)) ?? .controlAccentColor
                let path = NSBezierPath()
                path.lineWidth = 1.0
                path.move(to: NSPoint(x: entry.guideX, y: 0))
                path.line(to: NSPoint(x: entry.guideX, y: rowH))
                c.withAlphaComponent(isSelected ? 0.45 : 0.22).setStroke()
                path.stroke()
            }
        }
    }
}

/// 左侧栏：支持顶部固定置顶区 + 下方独立滚动区（常用收藏 + 颜色标签 + 星级评分 + 磁盘与卷 + 可逐级展开目录树）
@MainActor
public final class SidebarTreeController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    // 顶部置顶固定区（当无置顶分组时自动收缩为 0pt 并隐藏）
    private let pinnedScrollView = SidebarLockableScrollView()
    private let pinnedOutlineView = SidebarOutlineView()
    private var pinnedSidebarColumn: NSTableColumn?
    private let pinnedDividerView = NSView()
    private var pinnedScrollHeightConstraint: NSLayoutConstraint?
    private var pinnedDividerHeightConstraint: NSLayoutConstraint?
    private var pinnedContextMenu: NSMenu?

    // 下方主滚动区
    private let scrollView = SidebarLockableScrollView()
    private let outlineView = SidebarOutlineView()
    private var sidebarColumn: NSTableColumn?
    private var mainContextMenu: NSMenu?

    private var pinnedRoots: [SidebarNode] = []
    private var unpinnedRoots: [SidebarNode] = []
    private var allRoots: [SidebarNode] { pinnedRoots + unpinnedRoots }
    private var allOutlineViews: [SidebarOutlineView] { [pinnedOutlineView, outlineView] }

    private var favoritesSectionNode: SidebarNode?
    private var ratingsSectionNode: SidebarNode?
    private var volumesSectionNode: SidebarNode?
    private var treeRootNode: SidebarNode?
    private let stickySectionHost = NSView()
    private let stickySectionOverlay = PrismStickySidebarHeaderOverlay(frame: .zero)
    private let stickyParentHost = NSView()
    private let stickyParentOverlay = PrismStickyParentFolderOverlay(frame: .zero)
    private let mainScrollMaskLayer = CAGradientLayer()
    private var stickySectionRow: Int = -1
    private var stickySectionSignature: String = ""
    private var stickyParentRow: Int = -1
    private var stickyParentSignature: String = ""
    private var isProgrammaticSelection = false
    private var springLoadTimer: Timer?
    private weak var springLoadNode: SidebarNode?
    private weak var springLoadOutlineView: SidebarOutlineView?
    private var selectedStarRatings: Set<Int> = []
    private var treeGeneration: Int = 0
    private var revealGeneration: Int = 0

    /// 自动折叠无关分支（手风琴模式，可在设置中开关）
    public var autoCollapseOtherBranches: Bool = false
    /// 全局平滑动态效果开关（开启时吸顶分类与吸顶母目录支持顺滑顶推与柔和羽化；关闭时为干脆瞬切）
    public var enableSmoothAnimations: Bool = true {
        didSet {
            guard oldValue != enableSmoothAnimations, isViewLoaded else { return }
            updateStickySidebarSectionHeader()
        }
    }
    /// 侧边栏目录树视觉样式（IDE 风格 缩进竖线 / 彩虹层级 / 树形连线 / 层级色带 / 极简原生）
    public var treeStyle: SidebarTreeStyle = .minimal {
        didSet {
            guard oldValue != treeStyle, isViewLoaded else { return }
            refreshTreeStyleVisuals()
        }
    }
    public var onSelectTreeStyle: ((SidebarTreeStyle) -> Void)?
    private var visibleItemKeys: Set<String> = Set(ThemeConfig.defaultSidebarVisibleItems)
    private var pinnedPaths: [String] = []
    private var pinnedSectionIDs: [SidebarSectionID] = []
    private var collapsedSectionIDs: Set<SidebarSectionID> = []

    public var onSelectFolder: ((URL) -> Void)?
    public var onSelectRecents: (() -> Void)?
    public var onSelectTrash: (() -> Void)?
    public var onSelectMobileDevice: ((DetectedMobileDevice) -> Void)?
    public var onSelectColorTag: ((String) -> Void)?
    public var onSelectRating: ((Int, String) -> Void)?
    public var onSelectRatingSet: ((Set<Int>) -> Void)?
    public var onSelectServerBookmark: ((ServerBookmark) -> Void)?
    public var onRequestConnectServer: (() -> Void)?
    private var isNetworkServersSectionCollapsed: Bool = false
    public var onPinFolderToFavorites: ((URL) -> Void)?
    public var onRemovePinnedPath: ((String) -> Void)?
    /// 分组置顶列表变化回调（持久化到 ThemeConfig.pinnedSidebarSections）
    public var onPinnedSectionsChanged: (([String]) -> Void)?
    /// 分组右键安全隐藏回调（从 ThemeConfig.sidebarVisibleItems 移除对应键）
    public var onHideSectionKey: ((String) -> Void)?
    /// 打开偏好设置中的「侧边栏」分类页
    public var onRequestOpenSidebarSettings: (() -> Void)?
    /// 外置磁盘/卷安全推出成功回调 (volumeURL, displayName)
    public var onDidEjectVolume: ((URL, String) -> Void)?
    /// 文件拖拽到侧边栏目录/卷时触发（sourceURLs, destinationFolder, forceCopy）
    public var onDropFiles: (([URL], URL, Bool) -> Void)?
    /// 拖拽悬停提示回调（传入 nil 表示离开/结束）
    public var onDragHoverStatus: ((String?) -> Void)?
    /// 侧边栏右键菜单交互回调
    public var onOpenFolderInNewTab: ((URL) -> Void)?
    public var onShowInspectorForURL: ((URL) -> Void)?
    public var onOpenTerminalAtFolder: ((URL) -> Void)?
    public var onRequestSelectedURLs: (() -> [URL])?
    public var onDidMutateDirectory: ((URL) -> Void)?

    private var contextTargetURL: URL?
    private var contextSectionID: SidebarSectionID?
    private weak var contextOutlineView: SidebarOutlineView?

    private var cachedActiveAncestorIDs: Set<ObjectIdentifier> = []
    private var cachedActiveSelectionRow: Int = -2
    private var cachedActiveOutlineID: ObjectIdentifier?
    private var lastDragHoverStatus: String?
    private var lastDragValidationCache: (seq: Int, outlineID: ObjectIdentifier, itemID: ObjectIdentifier?, mods: UInt, op: NSDragOperation, validCount: Int, dropOnNode: Bool)?
    private let sidebarGlass = NSVisualEffectView()
    private let sidebarTintView = NSView()
    private var isDarkBackdrop: Bool = true
    public var showcasePrivacyMode: Bool = false {
        didSet {
            guard oldValue != showcasePrivacyMode else { return }
            pinnedOutlineView.reloadData()
            outlineView.reloadData()
            updateStickySidebarSectionHeader()
        }
    }
    private var pathPrivacyMode: PathPrivacyMode = .off
    public var horizontalScrollEnabled: Bool = false {
        didSet {
            guard oldValue != horizontalScrollEnabled, isViewLoaded else { return }
            applyHorizontalScrollLock()
        }
    }

    private func emitDragHoverStatus(_ text: String?) {
        guard text != lastDragHoverStatus else { return }
        lastDragHoverStatus = text
        onDragHoverStatus?(text)
    }

    private func rootsFor(_ outline: NSOutlineView) -> [SidebarNode] {
        (outline === pinnedOutlineView) ? pinnedRoots : unpinnedRoots
    }

    private func owningOutlineView(for node: SidebarNode) -> SidebarOutlineView? {
        if pinnedOutlineView.row(forItem: node) >= 0 { return pinnedOutlineView }
        if outlineView.row(forItem: node) >= 0 { return outlineView }
        return nil
    }

    private func owningOutlineView(forSection secID: SidebarSectionID) -> SidebarOutlineView {
        pinnedSectionIDs.contains(secID) ? pinnedOutlineView : outlineView
    }

    private var isNativeSystemBackdrop = false

    /// 根据当前主题与明暗模式为左侧边栏施加柔和半透明底色与毛玻璃，既透出主题氛围又保持文字清晰
    public func applyBackdrop(isDark: Bool, isNativeSystem: Bool, sidebarColor: NSColor) {
        isDarkBackdrop = isDark
        isNativeSystemBackdrop = isNativeSystem
        sidebarGlass.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        sidebarGlass.material = .sidebar
        sidebarGlass.blendingMode = .withinWindow
        sidebarGlass.state = .active
        sidebarGlass.alphaValue = isNativeSystem ? 1.0 : 0.28
        sidebarTintView.wantsLayer = true
        if isNativeSystem {
            sidebarTintView.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            sidebarTintView.layer?.backgroundColor = sidebarColor.withAlphaComponent(isDark ? 0.34 : 0.38).cgColor
        }
        pinnedDividerView.wantsLayer = true
        pinnedDividerView.layer?.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.12)).cgColor
        if isViewLoaded {
            for ov in allOutlineViews {
                ov.enumerateAvailableRowViews { rowView, _ in
                    if let headerCell = rowView.view(atColumn: 0) as? SidebarSectionHeaderCellView {
                        headerCell.updateAppearance(isDark: isDark, isNativeSystem: isNativeSystem)
                    }
                    rowView.needsDisplay = true
                }
            }
        }
    }

    private func configureOutline(
        _ ov: SidebarOutlineView,
        in sv: SidebarLockableScrollView,
        columnID: String,
        contentInsets: NSEdgeInsets
    ) -> (NSTableColumn, NSMenu) {
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.drawsBackground = false
        sv.wantsLayer = true
        sv.contentView.drawsBackground = false
        sv.contentView.wantsLayer = true
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        sv.autohidesScrollers = true
        sv.automaticallyAdjustsContentInsets = false
        sv.contentInsets = contentInsets
        sv.contentView.postsFrameChangedNotifications = true
        sv.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClipViewFrameDidChange),
            name: NSView.frameDidChangeNotification,
            object: sv.contentView
        )

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(columnID))
        col.minWidth = 100
        col.maxWidth = 2000
        col.width = 200
        col.resizingMask = .autoresizingMask
        ov.addTableColumn(col)
        ov.outlineTableColumn = col
        ov.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        ov.floatsGroupRows = false
        ov.headerView = nil
        ov.style = .plain
        ov.rowHeight = 24
        ov.backgroundColor = .clear
        ov.dataSource = self
        ov.delegate = self
        ov.onOpenRowInNewTab = { [weak self, weak ov] row in
            guard let self, let ov,
                  let node = ov.item(atRow: row) as? SidebarNode,
                  case let .folder(url) = node.kind else { return }
            self.onOpenFolderInNewTab?(url)
        }
        ov.onDragExitedOrEnded = { [weak self] in
            self?.cancelSpringLoad()
            self?.emitDragHoverStatus(nil)
            self?.lastDragValidationCache = nil
        }
        let ctxMenu = buildContextMenu()
        ov.menu = ctxMenu
        ov.registerForDraggedTypes([.fileURL])
        ov.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        ov.setDraggingSourceOperationMask([.copy], forLocal: false)
        sv.documentView = ov
        return (col, ctxMenu)
    }

    public override func loadView() {
        let host = NSView()
        host.wantsLayer = true

        sidebarGlass.translatesAutoresizingMaskIntoConstraints = false
        sidebarGlass.material = .sidebar
        sidebarGlass.blendingMode = .withinWindow
        sidebarGlass.state = .active
        sidebarGlass.alphaValue = 0.88
        host.addSubview(sidebarGlass)

        sidebarTintView.translatesAutoresizingMaskIntoConstraints = false
        sidebarTintView.wantsLayer = true
        sidebarTintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        host.addSubview(sidebarTintView)

        let (pinCol, pinMenu) = configureOutline(
            pinnedOutlineView,
            in: pinnedScrollView,
            columnID: "sidebarPinned",
            contentInsets: NSEdgeInsets(top: 6, left: 0, bottom: 4, right: 0)
        )
        pinnedSidebarColumn = pinCol
        pinnedContextMenu = pinMenu
        pinnedScrollView.isHidden = true
        host.addSubview(pinnedScrollView)

        pinnedDividerView.translatesAutoresizingMaskIntoConstraints = false
        pinnedDividerView.wantsLayer = true
        pinnedDividerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        pinnedDividerView.isHidden = true
        host.addSubview(pinnedDividerView)

        let (mainCol, mainMenu) = configureOutline(
            outlineView,
            in: scrollView,
            columnID: "sidebar",
            contentInsets: NSEdgeInsets(top: 6, left: 0, bottom: 8, right: 0)
        )
        sidebarColumn = mainCol
        mainContextMenu = mainMenu
        host.addSubview(scrollView)

        stickySectionHost.translatesAutoresizingMaskIntoConstraints = false
        stickySectionHost.wantsLayer = true
        stickySectionHost.layer?.backgroundColor = NSColor.clear.cgColor
        stickySectionHost.clipsToBounds = true
        stickySectionHost.isHidden = true
        stickySectionHost.addSubview(stickySectionOverlay)

        stickyParentHost.translatesAutoresizingMaskIntoConstraints = false
        stickyParentHost.wantsLayer = true
        stickyParentHost.layer?.backgroundColor = NSColor.clear.cgColor
        stickyParentHost.clipsToBounds = true
        stickyParentHost.isHidden = true
        stickyParentHost.addSubview(stickyParentOverlay)

        mainScrollMaskLayer.colors = [NSColor.clear.cgColor, NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
        host.addSubview(stickySectionHost)
        host.addSubview(stickyParentHost)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMainScrollBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePinnedScrollBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: pinnedScrollView.contentView
        )

        let pinHeightConstraint = pinnedScrollView.heightAnchor.constraint(equalToConstant: 0)
        pinHeightConstraint.priority = .defaultHigh
        pinnedScrollHeightConstraint = pinHeightConstraint

        let divHeightConstraint = pinnedDividerView.heightAnchor.constraint(equalToConstant: 0)
        divHeightConstraint.priority = .init(999)
        pinnedDividerHeightConstraint = divHeightConstraint

        let divTrailingConstraint = pinnedDividerView.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -8)
        divTrailingConstraint.priority = .init(999)

        NSLayoutConstraint.activate([
            sidebarGlass.topAnchor.constraint(equalTo: host.topAnchor),
            sidebarGlass.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            sidebarGlass.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            sidebarGlass.bottomAnchor.constraint(equalTo: host.bottomAnchor),

            sidebarTintView.topAnchor.constraint(equalTo: host.topAnchor),
            sidebarTintView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            sidebarTintView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            sidebarTintView.bottomAnchor.constraint(equalTo: host.bottomAnchor),

            pinnedScrollView.topAnchor.constraint(equalTo: host.topAnchor),
            pinnedScrollView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            pinnedScrollView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            pinHeightConstraint,

            pinnedDividerView.topAnchor.constraint(equalTo: pinnedScrollView.bottomAnchor),
            pinnedDividerView.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 8),
            divTrailingConstraint,
            divHeightConstraint,

            scrollView.topAnchor.constraint(equalTo: pinnedDividerView.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: host.bottomAnchor),

            stickySectionHost.topAnchor.constraint(equalTo: scrollView.topAnchor),
            stickySectionHost.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            stickySectionHost.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            stickySectionHost.heightAnchor.constraint(equalToConstant: 28),

            stickyParentHost.topAnchor.constraint(equalTo: stickySectionHost.bottomAnchor),
            stickyParentHost.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            stickyParentHost.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            stickyParentHost.heightAnchor.constraint(equalToConstant: 24)
        ])
        self.view = host

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCustomTagsChanged),
            name: CustomTagStore.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
        let wsNC = NSWorkspace.shared.notificationCenter
        wsNC.addObserver(self, selector: #selector(handleVolumesChanged), name: NSWorkspace.didMountNotification, object: nil)
        wsNC.addObserver(self, selector: #selector(handleVolumesChanged), name: NSWorkspace.didUnmountNotification, object: nil)
        wsNC.addObserver(self, selector: #selector(handleVolumesChanged), name: NSWorkspace.didRenameVolumeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleMobileDevicesChanged), name: MobileDevicePresenceMonitor.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleServerBookmarksChanged), name: ServerBookmarkStore.didChangeNotification, object: nil)
        MobileDevicePresenceMonitor.shared.startMonitoring()

        rebuildTree()
        applyHorizontalScrollLock()
    }

    private func applyHorizontalScrollLock() {
        let pairs: [(SidebarLockableScrollView, SidebarOutlineView, NSTableColumn?)] = [
            (pinnedScrollView, pinnedOutlineView, pinnedSidebarColumn),
            (scrollView, outlineView, sidebarColumn)
        ]
        for (sv, ov, col) in pairs {
            sv.horizontalScrollEnabled = horizontalScrollEnabled
            sv.hasHorizontalScroller = horizontalScrollEnabled
            if horizontalScrollEnabled {
                ov.columnAutoresizingStyle = .noColumnAutoresizing
                col?.resizingMask = .userResizingMask
                if let col {
                    col.width = max(col.width, max(sv.contentSize.width, 320))
                }
            } else {
                ov.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
                col?.resizingMask = .autoresizingMask
            }
        }
        if !horizontalScrollEnabled {
            syncOutlineColumnWidths()
        }
        syncVisibleTrailingAccessories()
    }

    /// 强制同步上下两个侧边栏 OutlineView 及其唯一列宽与当前可见容器宽度，避免冷启动或后台重开窗口时列宽卡死在 minWidth (100pt)
    public func syncOutlineColumnWidths() {
        guard isViewLoaded, !horizontalScrollEnabled else { return }
        let pairs: [(SidebarLockableScrollView, SidebarOutlineView, NSTableColumn?)] = [
            (pinnedScrollView, pinnedOutlineView, pinnedSidebarColumn),
            (scrollView, outlineView, sidebarColumn)
        ]
        let hostWidth = view.bounds.width
        for (sv, ov, col) in pairs {
            guard let col else { continue }
            let clipWidth = sv.contentView.bounds.width
            let availableWidth = clipWidth > 1 ? clipWidth : hostWidth
            guard availableWidth > 1 else { continue }
            let targetWidth = max(col.minWidth, floor(availableWidth))
            if abs(col.width - targetWidth) > 0.5 || abs(ov.frame.width - targetWidth) > 0.5 {
                col.width = targetWidth
                var frame = ov.frame
                if abs(frame.width - targetWidth) > 0.5 {
                    frame.size.width = targetWidth
                    ov.frame = frame
                }
                ov.sizeLastColumnToFit()
                ov.tile()
                ov.needsDisplay = true
            }
            if sv.contentView.bounds.origin.x != 0 {
                sv.contentView.setBoundsOrigin(NSPoint(x: 0, y: sv.contentView.bounds.origin.y))
            }
        }
    }

    private func syncVisibleTrailingAccessories(in targetOutline: SidebarOutlineView? = nil) {
        guard isViewLoaded else { return }
        let outlines = targetOutline.map { [$0] } ?? allOutlineViews
        for ov in outlines {
            ov.enumerateAvailableRowViews { rowView, _ in
                if let cell = rowView.view(atColumn: 0) as? SidebarTrailingAccessoryCellView {
                    cell.syncVisibleTrailingInset()
                } else if let header = rowView.view(atColumn: 0) as? SidebarSectionHeaderCellView {
                    header.syncVisibleTrailingInset()
                }
            }
        }
    }

    @objc private func handleClipViewFrameDidChange() {
        syncOutlineColumnWidths()
        updateStickySidebarSectionHeader()
        syncVisibleTrailingAccessories()
    }

    @objc private func handleMainScrollBoundsDidChange() {
        updateStickySidebarSectionHeader()
        syncVisibleTrailingAccessories(in: outlineView)
    }

    @objc private func handlePinnedScrollBoundsDidChange() {
        syncVisibleTrailingAccessories(in: pinnedOutlineView)
    }

    private func clearStickySidebarSectionHeader() {
        if !stickySectionHost.isHidden {
            stickySectionHost.isHidden = true
        }
        if !stickyParentHost.isHidden {
            stickyParentHost.isHidden = true
        }
        if scrollView.layer?.mask != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scrollView.layer?.mask = nil
            CATransaction.commit()
        }
        stickySectionRow = -1
        stickySectionSignature = ""
        stickyParentRow = -1
        stickyParentSignature = ""
    }

    private func updateStickySidebarSectionHeader() {
        guard isViewLoaded, !unpinnedRoots.isEmpty else {
            clearStickySidebarSectionHeader()
            return
        }
        let visibleTop = scrollView.contentView.bounds.origin.y + scrollView.contentInsets.top
        guard visibleTop > 0.5 else {
            clearStickySidebarSectionHeader()
            return
        }

        var activeRow = -1
        var activeNode: SidebarNode? = nil
        var activeSecID: SidebarSectionID? = nil
        var nextSectionMinY: CGFloat? = nil

        for root in unpinnedRoots {
            guard root.isSectionHeader else { continue }
            let r = outlineView.row(forItem: root)
            guard r >= 0 else { continue }
            let rect = outlineView.rect(ofRow: r)
            if rect.minY < visibleTop - 0.5 {
                activeRow = r
                activeNode = root
                if case let .sectionHeader(secID) = root.kind {
                    activeSecID = secID
                } else {
                    activeSecID = nil
                }
            } else {
                nextSectionMinY = rect.minY
                break
            }
        }

        guard activeRow >= 0, let node = activeNode else {
            clearStickySidebarSectionHeader()
            return
        }

        let sectionRowH: CGFloat = 28.0
        let parentRowH: CGFloat = 24.0
        let smoothPush = enableSmoothAnimations
        let sectionClipH: CGFloat
        if smoothPush, let nextY = nextSectionMinY {
            sectionClipH = min(sectionRowH, max(0, nextY - visibleTop))
        } else {
            sectionClipH = sectionRowH
        }
        guard sectionClipH > 0.5 else {
            clearStickySidebarSectionHeader()
            return
        }

        let isExpanded = outlineView.isItemExpanded(node)
        let isPinned = activeSecID.map { pinnedSectionIDs.contains($0) } ?? false
        let sig = "\(activeRow)|\(node.title)|\(isExpanded)|\(isPinned)|\(isDarkBackdrop)|\(isNativeSystemBackdrop)"
        if stickySectionRow != activeRow || stickySectionSignature != sig {
            stickySectionRow = activeRow
            stickySectionSignature = sig
            stickySectionOverlay.cellView.configure(
                title: node.title,
                isExpanded: isExpanded,
                isPinned: isPinned,
                isDark: isDarkBackdrop,
                isNativeSystem: isNativeSystemBackdrop
            )
            stickySectionOverlay.onLeftClick = { [weak self, weak node] in
                guard let self, let node else { return }
                if self.outlineView.isItemExpanded(node) {
                    self.outlineView.collapseItem(node)
                } else {
                    self.outlineView.expandItem(node)
                }
                DispatchQueue.main.async { [weak self] in
                    self?.updateStickySidebarSectionHeader()
                }
            }
            let capturedRow = activeRow
            stickySectionOverlay.onRightClick = { [weak self] event in
                guard let self, let menu = self.outlineView.menu else { return }
                self.outlineView.lastRightClickedRow = capturedRow
                NSMenu.popUpContextMenu(menu, with: event, for: self.outlineView)
            }
        }

        // 最多置顶 1 个当前展开的目录树母目录（如滚动深入 Downloads 内部时，紧贴「目录树」下方置顶 Downloads）
        var stickyParentNode: SidebarNode? = nil
        var stickyParentURL: URL? = nil
        var foundParentRow = -1
        var parentClipH: CGFloat = 0
        var nextParentBoundaryY: CGFloat? = nil

        if sectionClipH >= sectionRowH - 0.5 {
            let contentTopY = visibleTop + sectionRowH
            let probeRow = outlineView.row(at: NSPoint(x: 8, y: contentTopY + 1))
            if probeRow >= 0, let probeItem = outlineView.item(atRow: probeRow) as? SidebarNode {
                var candidate: SidebarNode? = nil
                if case .folder = probeItem.kind,
                   outlineView.isItemExpanded(probeItem),
                   outlineView.rect(ofRow: probeRow).minY < contentTopY - 0.5 {
                    candidate = probeItem
                } else if let immediateParent = outlineView.parent(forItem: probeItem) as? SidebarNode,
                          case .folder = immediateParent.kind {
                    let pRow = outlineView.row(forItem: immediateParent)
                    if pRow >= 0 && outlineView.rect(ofRow: pRow).minY < contentTopY - 0.5 {
                        candidate = immediateParent
                    }
                }

                if let parentNode = candidate, case let .folder(parentURL) = parentNode.kind {
                    let pRow = outlineView.row(forItem: parentNode)
                    if pRow >= 0 {
                        let pLevel = outlineView.level(forRow: pRow)
                        var boundaryY: CGFloat? = nextSectionMinY
                        let totalRows = outlineView.numberOfRows
                        if pRow + 1 < totalRows {
                            for r in (pRow + 1)..<totalRows {
                                let rLevel = outlineView.level(forRow: r)
                                let isNextExpandedChild: Bool
                                if rLevel > pLevel,
                                   let rItem = outlineView.item(atRow: r) as? SidebarNode,
                                   case .folder = rItem.kind,
                                   outlineView.isItemExpanded(rItem) {
                                    isNextExpandedChild = true
                                } else {
                                    isNextExpandedChild = false
                                }
                                if rLevel <= pLevel || isNextExpandedChild {
                                    let y = outlineView.rect(ofRow: r).minY
                                    boundaryY = boundaryY.map { min($0, y) } ?? y
                                    break
                                }
                            }
                        }
                        let clipH: CGFloat
                        if smoothPush, let bY = boundaryY {
                            clipH = min(parentRowH, max(0, bY - contentTopY))
                        } else {
                            clipH = parentRowH
                        }
                        if clipH > 0.5 {
                            stickyParentNode = parentNode
                            stickyParentURL = parentURL
                            foundParentRow = pRow
                            parentClipH = clipH
                            nextParentBoundaryY = boundaryY
                        }
                    }
                }
            }
        }

        if let pNode = stickyParentNode, let pURL = stickyParentURL, foundParentRow >= 0 {
            let pLevel = outlineView.level(forRow: foundParentRow)
            let discRect = outlineView.frameOfOutlineCell(atRow: foundParentRow)
            let chevronMidX: CGFloat = discRect.width > 0
                ? (floor(discRect.midX) + 0.5)
                : (floor(CGFloat(pLevel) * outlineView.indentationPerLevel + 10.0) + 0.5)
            let cellRect = outlineView.frameOfCell(atColumn: 0, row: foundParentRow)
            let iconLeadingX: CGFloat = cellRect.width > 0 ? (cellRect.minX + 2.0) : (chevronMidX + 10.0)
            let pSig = "\(foundParentRow)|\(pNode.title)|\(pURL.path)|\(pLevel)|\(Int(chevronMidX))|\(Int(iconLeadingX))|\(treeStyle.rawValue)|\(isDarkBackdrop)|\(showcasePrivacyMode)"
            if stickyParentRow != foundParentRow || stickyParentSignature != pSig {
                stickyParentRow = foundParentRow
                stickyParentSignature = pSig

                var guides: [PrismStickyParentFolderOverlay.GuideLine] = []
                var selfGuide: PrismStickyParentFolderOverlay.GuideLine? = nil
                if treeStyle != .minimal {
                    var ancCursor = pNode
                    while let anc = outlineView.parent(forItem: ancCursor) as? SidebarNode {
                        let ancLevel = outlineView.level(forItem: anc)
                        if ancLevel < 1 { break }
                        let ancRow = outlineView.row(forItem: anc)
                        let gx: CGFloat
                        if ancRow >= 0 {
                            let r = outlineView.frameOfOutlineCell(atRow: ancRow)
                            gx = r.width > 0 ? (floor(r.midX) + 0.5) : (floor(CGFloat(ancLevel) * outlineView.indentationPerLevel + 10.0) + 0.5)
                        } else {
                            gx = floor(CGFloat(ancLevel) * outlineView.indentationPerLevel + 10.0) + 0.5
                        }
                        let (gColor, gWidth): (NSColor, CGFloat) = {
                            switch treeStyle {
                            case .depthAccent:
                                let c = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: ancLevel)) ?? .controlAccentColor
                                return (c.withAlphaComponent(0.22), 1.0)
                            case .rainbowGuides:
                                let c = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: ancLevel)) ?? .controlAccentColor
                                return (c.withAlphaComponent(isDarkBackdrop ? 0.45 : 0.36), 1.15)
                            case .ideIndentGuides:
                                return (NSColor.labelColor.withAlphaComponent(isDarkBackdrop ? 0.20 : 0.16), 1.0)
                            case .treeBranches:
                                return (NSColor.labelColor.withAlphaComponent(isDarkBackdrop ? 0.28 : 0.24), 1.0)
                            case .minimal:
                                return (.clear, 0)
                            }
                        }()
                        guides.append(.init(x: gx, color: gColor, lineWidth: gWidth))
                        ancCursor = anc
                    }
                    // 当前吸顶母目录自身的向下竖线（衔接下方子目录的同级引导线）
                    let (sgColor, sgWidth): (NSColor, CGFloat) = {
                        switch treeStyle {
                        case .depthAccent:
                            let c = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: pLevel)) ?? .controlAccentColor
                            return (c.withAlphaComponent(0.28), 1.0)
                        case .rainbowGuides:
                            let c = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: pLevel)) ?? .controlAccentColor
                            return (c.withAlphaComponent(isDarkBackdrop ? 0.55 : 0.45), 1.2)
                        case .ideIndentGuides:
                            return (NSColor.controlAccentColor.withAlphaComponent(isDarkBackdrop ? 0.55 : 0.45), 1.2)
                        case .treeBranches:
                            return (NSColor.labelColor.withAlphaComponent(isDarkBackdrop ? 0.28 : 0.24), 1.0)
                        case .minimal:
                            return (.clear, 0)
                        }
                    }()
                    selfGuide = .init(x: chevronMidX, color: sgColor, lineWidth: sgWidth)
                }

                stickyParentOverlay.configure(
                    title: pNode.title,
                    url: pURL,
                    symbolName: pNode.symbolName,
                    rowLevel: pLevel,
                    chevronMidX: chevronMidX,
                    iconLeadingX: iconLeadingX,
                    guideLines: guides,
                    selfGuideLine: selfGuide,
                    treeStyle: treeStyle,
                    isDark: isDarkBackdrop,
                    showcasePrivacyMode: showcasePrivacyMode
                )
                stickyParentOverlay.onToggleCollapse = { [weak self, weak pNode] in
                    guard let self, let pNode else { return }
                    self.outlineView.collapseItem(pNode)
                    DispatchQueue.main.async { [weak self] in
                        self?.updateStickySidebarSectionHeader()
                    }
                }
                stickyParentOverlay.onNavigate = { [weak self] in
                    self?.onSelectFolder?(pURL)
                }
                let capturedParentRow = foundParentRow
                stickyParentOverlay.onRightClick = { [weak self] event in
                    guard let self, let menu = self.outlineView.menu else { return }
                    self.outlineView.lastRightClickedRow = capturedParentRow
                    NSMenu.popUpContextMenu(menu, with: event, for: self.outlineView)
                }
            }
        } else {
            stickyParentRow = -1
            stickyParentSignature = ""
        }

        let sectionPushUp = sectionRowH - sectionClipH
        let totalClipTop = sectionClipH + parentClipH
        let nextApproachingY: CGFloat? = parentClipH > 0.5 ? nextParentBoundaryY : nextSectionMinY
        let fadeH: CGFloat
        if !smoothPush {
            fadeH = 0.0
        } else if let nextY = nextApproachingY {
            fadeH = max(0, min(8.0, (nextY - visibleTop) - totalClipTop))
        } else {
            fadeH = 8.0
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if stickySectionHost.isHidden {
            stickySectionHost.isHidden = false
        }
        let hostW = stickySectionHost.bounds.width > 0 ? stickySectionHost.bounds.width : scrollView.bounds.width
        stickySectionOverlay.frame = NSRect(x: 0, y: sectionPushUp, width: hostW, height: sectionRowH)

        if parentClipH > 0.5 {
            if stickyParentHost.isHidden {
                stickyParentHost.isHidden = false
            }
            let parentPushUp = parentRowH - parentClipH
            stickyParentOverlay.frame = NSRect(x: 0, y: parentPushUp, width: hostW, height: parentRowH)
        } else if !stickyParentHost.isHidden {
            stickyParentHost.isHidden = true
        }

        let sb = scrollView.bounds
        let h = max(1.0, sb.height)
        let cut = Double(min(1.0, max(0.0, totalClipTop / h)))
        let fadeEnd = Double(min(1.0, max(cut, (totalClipTop + fadeH) / h)))
        let isFlipped = scrollView.layer?.isGeometryFlipped ?? scrollView.isFlipped
        mainScrollMaskLayer.frame = CGRect(origin: .zero, size: sb.size)
        mainScrollMaskLayer.startPoint = isFlipped ? CGPoint(x: 0.5, y: 0.0) : CGPoint(x: 0.5, y: 1.0)
        mainScrollMaskLayer.endPoint = isFlipped ? CGPoint(x: 0.5, y: 1.0) : CGPoint(x: 0.5, y: 0.0)
        mainScrollMaskLayer.locations = [0.0, NSNumber(value: cut), NSNumber(value: fadeEnd), 1.0]
        if scrollView.layer?.mask !== mainScrollMaskLayer {
            scrollView.layer?.mask = mainScrollMaskLayer
        }
        CATransaction.commit()
    }

    /// 根据顶部固定区当前可见行数自适应高度，最大不超过侧边栏总高度的 55%（超出时顶部区内部独立滚动），确保下方始终留足浏览空间
    private func updatePinnedZoneHeight() {
        guard isViewLoaded else { return }
        if pinnedRoots.isEmpty {
            pinnedScrollView.isHidden = true
            pinnedDividerView.isHidden = true
            pinnedScrollHeightConstraint?.constant = 0
            pinnedDividerHeightConstraint?.constant = 0
            return
        }

        pinnedScrollView.isHidden = false
        let showDivider = !unpinnedRoots.isEmpty
        pinnedDividerView.isHidden = !showDivider
        pinnedDividerHeightConstraint?.constant = showDivider ? 1 : 0

        let rowCount = pinnedOutlineView.numberOfRows
        var naturalHeight: CGFloat = 10 // top 6 + bottom 4 contentInsets
        for row in 0..<rowCount {
            if let node = pinnedOutlineView.item(atRow: row) as? SidebarNode, node.isSectionHeader {
                naturalHeight += 28
            } else {
                naturalHeight += 24
            }
        }
        let hostH = view.bounds.height
        let finalHeight: CGFloat
        if !showDivider {
            // 当所有可见分组都被置顶时，顶部区可占满整个侧边栏高度
            finalHeight = hostH > 0 ? hostH : naturalHeight
        } else if hostH > 0 {
            let maxPinnedH = max(120, floor(hostH * 0.55))
            finalHeight = min(naturalHeight, maxPinnedH)
        } else {
            finalHeight = naturalHeight
        }
        if abs((pinnedScrollHeightConstraint?.constant ?? -1) - finalHeight) > 0.5 {
            pinnedScrollHeightConstraint?.constant = finalHeight
        }
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        updatePinnedZoneHeight()
        syncOutlineColumnWidths()
        syncVisibleTrailingAccessories()
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        updatePinnedZoneHeight()
        syncOutlineColumnWidths()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updatePinnedZoneHeight()
            self.syncOutlineColumnWidths()
        }
    }

    /// 回收所有已折叠分支的深层节点数组（窗口关闭或内存清理时调用）
    public func pruneCollapsedSubtrees(threshold: Int = 64) {
        func walk(_ node: SidebarNode, in ov: SidebarOutlineView) {
            if case .folder = node.kind, node !== treeRootNode, !ov.isItemExpanded(node) {
                node.pruneChildrenIfLarge(threshold: threshold)
                return
            }
            guard let kids = node.children else { return }
            for child in kids {
                walk(child, in: ov)
            }
        }
        for root in pinnedRoots { walk(root, in: pinnedOutlineView) }
        for root in unpinnedRoots { walk(root, in: outlineView) }
    }

    /// 窗口关闭时释放计时器、观察者与已折叠节点树，防止弹簧加载计时器与大子树残留
    public func shutdown() {
        cancelSpringLoad()
        pruneCollapsedSubtrees(threshold: 1)
        cachedActiveSelectionRow = -2
        cachedActiveOutlineID = nil
        cachedActiveAncestorIDs.removeAll()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func handleCustomTagsChanged() {
        rebuildTree()
    }

    @objc private func handleLanguageChanged() {
        rebuildTree()
    }

    @objc private func handleVolumesChanged() {
        rebuildTree()
    }

    @objc private func handleMobileDevicesChanged() {
        rebuildTree()
    }

    private func isEjectableVolume(_ url: URL) -> Bool {
        let std = url.standardizedFileURL.path
        guard std != "/" else { return false }
        let vals = try? url.resourceValues(forKeys: [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey])
        if vals?.volumeIsEjectable == true || vals?.volumeIsRemovable == true || vals?.volumeIsInternal == false {
            return true
        }
        return std.hasPrefix("/Volumes/") && url.pathComponents.count <= 3
    }

    /// 应用侧边栏显示项、自定义收藏文件夹、分组置顶与路径隐私模式配置（仅在变化时重建；仅隐私模式变化时原地刷新标题以保留展开状态）
    public func applySidebarConfig(visibleItems: [String], pinnedPaths: [String], pinnedSections: [String]? = nil, pathPrivacyMode: PathPrivacyMode? = nil) {
        let newSet = Set(visibleItems)
        let resolvedPinnedSections: [SidebarSectionID]
        if let rawSections = pinnedSections {
            var seen = Set<SidebarSectionID>()
            resolvedPinnedSections = rawSections.compactMap { raw -> SidebarSectionID? in
                guard let id = SidebarSectionID(rawValue: raw), seen.insert(id).inserted else { return nil }
                return id
            }
        } else {
            resolvedPinnedSections = self.pinnedSectionIDs
        }
        let resolvedPrivacy = pathPrivacyMode ?? self.pathPrivacyMode
        let structureChanged = (newSet != self.visibleItemKeys
            || pinnedPaths != self.pinnedPaths
            || resolvedPinnedSections != self.pinnedSectionIDs)
        let privacyChanged = (resolvedPrivacy != self.pathPrivacyMode)
        guard structureChanged || privacyChanged else { return }
        self.visibleItemKeys = newSet
        self.pinnedPaths = pinnedPaths
        self.pinnedSectionIDs = resolvedPinnedSections
        self.pathPrivacyMode = resolvedPrivacy
        if structureChanged {
            rebuildTree()
        } else {
            refreshHomeNodePrivacyTitles()
        }
    }

    private func refreshHomeNodePrivacyTitles() {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let homePath = home.path
        let maskedHomeName = PathPrivacyFormatter.displayUsername(home.lastPathComponent, mode: pathPrivacyMode)
        if let root = treeRootNode {
            root.title = maskedHomeName
            if let owning = owningOutlineView(for: root) {
                owning.reloadItem(root, reloadChildren: false)
            }
        }
        if let favSec = favoritesSectionNode, let kids = favSec.children {
            for node in kids {
                if case .folder(let url) = node.kind,
                   url.standardizedFileURL.path == homePath,
                   node.symbolName == "folder" {
                    node.title = maskedHomeName
                    if let owning = owningOutlineView(for: node) {
                        owning.reloadItem(node, reloadChildren: false)
                    }
                }
            }
        }
    }

    private func togglePinSection(_ secID: SidebarSectionID) {
        let didPin: Bool
        if let idx = pinnedSectionIDs.firstIndex(of: secID) {
            pinnedSectionIDs.remove(at: idx)
            didPin = false
        } else {
            pinnedSectionIDs.append(secID)
            didPin = true
        }
        onPinnedSectionsChanged?(pinnedSectionIDs.map(\.rawValue))
        rebuildTree()
        if didPin {
            FeatureDiscoveryManager.shared.showIfNeeded(.sidebarPinSection, relativeTo: view, preferredEdge: .maxX)
        }
    }

    private func unpinAllSections() {
        guard !pinnedSectionIDs.isEmpty else { return }
        pinnedSectionIDs.removeAll()
        onPinnedSectionsChanged?([])
        rebuildTree()
    }

    public func rebuildTree() {
        treeGeneration &+= 1
        revealGeneration &+= 1
        cachedActiveSelectionRow = -2
        cachedActiveOutlineID = nil
        cachedActiveAncestorIDs.removeAll(keepingCapacity: true)
        let home = FileManager.default.homeDirectoryForCurrentUser
        var favNodes: [SidebarNode] = []
        if visibleItemKeys.contains("recents") {
            favNodes.append(SidebarNode(title: L("最近使用", "Recents"), kind: .recents, symbolName: "clock", children: []))
        }
        let standardFavs: [(String, String, URL, String)] = [
            ("applications", L("应用程序", "Applications"), URL(fileURLWithPath: "/Applications"), "square.grid.2x2"),
            ("desktop", L("桌面", "Desktop"), home.appendingPathComponent("Desktop"), "menubar.dock.rectangle"),
            ("documents", L("文稿", "Documents"), home.appendingPathComponent("Documents"), "doc.text"),
            ("downloads", L("下载", "Downloads"), home.appendingPathComponent("Downloads"), "arrow.down.circle"),
            ("movies", L("影片", "Movies"), home.appendingPathComponent("Movies"), "film"),
            ("music", L("音乐", "Music"), home.appendingPathComponent("Music"), "music.note"),
            ("pictures", L("图片", "Pictures"), home.appendingPathComponent("Pictures"), "photo"),
            ("home", L("个人主目录", "Home"), home, "house"),
            ("icloud", L("iCloud 云盘", "iCloud Drive"), home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs"), "icloud")
        ]
        var seenFavPaths = Set<String>()
        for entry in standardFavs where visibleItemKeys.contains(entry.0) && FileManager.default.fileExists(atPath: entry.2.path) {
            favNodes.append(SidebarNode(title: entry.1, kind: .folder(entry.2), symbolName: entry.3, children: [], allowsChildren: false))
            seenFavPaths.insert(entry.2.standardizedFileURL.path)
        }
        if visibleItemKeys.contains("trash") {
            favNodes.append(SidebarNode(title: L("废纸篓", "Trash"), kind: .trash, symbolName: "trash", children: [], allowsChildren: false))
        }
        for rawPath in pinnedPaths {
            let std = (rawPath as NSString).standardizingPath
            guard !seenFavPaths.contains(std), FileManager.default.fileExists(atPath: std) else { continue }
            seenFavPaths.insert(std)
            let url = URL(fileURLWithPath: std, isDirectory: true)
            let isHomeDir = (std == home.standardizedFileURL.path)
            let title: String
            if isHomeDir {
                title = PathPrivacyFormatter.displayUsername(home.lastPathComponent, mode: pathPrivacyMode)
            } else {
                title = url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent
            }
            favNodes.append(SidebarNode(title: title, kind: .folder(url), symbolName: "folder", children: [], allowsChildren: false))
        }

        var sectionMap: [SidebarSectionID: SidebarNode] = [:]
        var orderedSections: [SidebarSectionID] = []

        if !favNodes.isEmpty {
            let favSection = SidebarNode(title: SidebarSectionID.favorites.displayName, kind: .sectionHeader(.favorites), children: favNodes)
            self.favoritesSectionNode = favSection
            sectionMap[.favorites] = favSection
            orderedSections.append(.favorites)
        } else {
            self.favoritesSectionNode = nil
        }

        if visibleItemKeys.contains("tags") {
            let tagNodes = CustomTagStore.shared.allTags().map { tag in
                SidebarNode(title: tag.localizedName, kind: .colorTag(tag), symbolName: nil, children: [])
            }
            sectionMap[.tags] = SidebarNode(title: SidebarSectionID.tags.displayName, kind: .sectionHeader(.tags), children: tagNodes)
            orderedSections.append(.tags)
        }

        if visibleItemKeys.contains("ratings") {
            let ratingDefs: [(String, Int)] = [
                (L("★★★★★ 5 星", "★★★★★ 5 Stars"), 5),
                (L("★★★★ 4 星", "★★★★ 4 Stars"), 4),
                (L("★★★ 3 星", "★★★ 3 Stars"), 3),
                (L("★★ 2 星", "★★ 2 Stars"), 2),
                (L("★ 1 星", "★ 1 Star"), 1)
            ]
            let ratingNodes = ratingDefs.map { def in
                SidebarNode(title: def.0, kind: .starRating(minStars: def.1), symbolName: "star.fill", children: [])
            }
            let ratingsSec = SidebarNode(title: SidebarSectionID.ratings.displayName, kind: .sectionHeader(.ratings), children: ratingNodes)
            self.ratingsSectionNode = ratingsSec
            sectionMap[.ratings] = ratingsSec
            orderedSections.append(.ratings)
        } else {
            self.ratingsSectionNode = nil
        }

        let showHard = visibleItemKeys.contains("hardDisks")
        let showExt = visibleItemKeys.contains("externalDisks")
        var volumeNodes: [SidebarNode] = []
        let connectedMobile = MobileDevicePresenceMonitor.shared.connectedDevices()
        for dev in connectedMobile {
            volumeNodes.append(SidebarNode(title: dev.name, kind: .mobileDevice(dev), symbolName: dev.symbolName, children: []))
        }
        if showHard || showExt {
            let volumes = FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: [.volumeNameKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey],
                options: [.skipHiddenVolumes]
            ) ?? []
            for vol in volumes {
                let vals = try? vol.resourceValues(forKeys: [.volumeNameKey, .volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey])
                let name = vals?.volumeName ?? vol.lastPathComponent
                let isExt = (vals?.volumeIsInternal == false) || (vals?.volumeIsEjectable == true) || (vals?.volumeIsRemovable == true) || vol.standardizedFileURL.path.hasPrefix("/Volumes/")
                if isExt && !showExt { continue }
                if !isExt && !showHard { continue }
                volumeNodes.append(SidebarNode(title: name.isEmpty ? L("系统卷", "System Volume") : name, kind: .folder(vol), symbolName: isExt ? "externaldrive" : "internaldrive"))
            }
        }
        if !volumeNodes.isEmpty {
            let volumesSection = SidebarNode(title: SidebarSectionID.volumes.displayName, kind: .sectionHeader(.volumes), children: volumeNodes)
            self.volumesSectionNode = volumesSection
            sectionMap[.volumes] = volumesSection
            orderedSections.append(.volumes)
        } else {
            self.volumesSectionNode = nil
        }

        if visibleItemKeys.contains("directoryTree") {
            let homeDisplayTitle = PathPrivacyFormatter.displayUsername(home.lastPathComponent, mode: pathPrivacyMode)
            let treeRoot = SidebarNode(title: homeDisplayTitle, kind: .folder(home), symbolName: "folder.fill")
            self.treeRootNode = treeRoot
            sectionMap[.directoryTree] = SidebarNode(title: SidebarSectionID.directoryTree.displayName, kind: .sectionHeader(.directoryTree), children: [treeRoot])
            orderedSections.append(.directoryTree)
        } else {
            self.treeRootNode = nil
        }

        // 将已置顶分组按置顶顺序放入顶部固定区，其余分组按默认顺序放入下方独立滚动区
        let pinnedSet = Set(pinnedSectionIDs)
        var nextPinned: [SidebarNode] = []
        for secID in pinnedSectionIDs {
            if let node = sectionMap[secID] {
                nextPinned.append(node)
            }
        }
        var nextUnpinned: [SidebarNode] = []
        for secID in orderedSections where !pinnedSet.contains(secID) {
            if let node = sectionMap[secID] {
                nextUnpinned.append(node)
            }
        }

        // 网络与服务器分组（不修改 SidebarSectionID 枚举，保持既有 5 分组模型与配置兼容）
        let savedServers = ServerBookmarkStore.shared.sidebarBookmarks()
        var serverChildren: [SidebarNode] = savedServers.map { bm in
            SidebarNode(title: bm.name, kind: .serverBookmark(bm), symbolName: bm.proto.symbolName, allowsChildren: false)
        }
        serverChildren.append(
            SidebarNode(title: L("连接服务器… (⌘K)", "Connect to Server… (⌘K)"), kind: .connectServerShortcut, symbolName: "plus.circle", allowsChildren: false)
        )
        let networkHeaderNode = SidebarNode(
            title: L("网络与服务器", "Network & Servers"),
            kind: .networkServersHeader,
            children: serverChildren
        )
        nextUnpinned.append(networkHeaderNode)

        pinnedRoots = nextPinned
        unpinnedRoots = nextUnpinned

        pinnedOutlineView.reloadData()
        outlineView.reloadData()

        for r in pinnedRoots {
            if case let .sectionHeader(secID) = r.kind, !collapsedSectionIDs.contains(secID) {
                pinnedOutlineView.expandItem(r)
            }
        }
        for r in unpinnedRoots {
            if case let .sectionHeader(secID) = r.kind, !collapsedSectionIDs.contains(secID) {
                outlineView.expandItem(r)
            } else if case .networkServersHeader = r.kind, !isNetworkServersSectionCollapsed {
                outlineView.expandItem(r)
            }
        }
        if let treeRoot = self.treeRootNode, !collapsedSectionIDs.contains(.directoryTree) {
            owningOutlineView(forSection: .directoryTree).expandItem(treeRoot)
        }
        updatePinnedZoneHeight()
        syncOutlineColumnWidths()
    }

    /// 自动展开并定位到右侧窗格当前目录（全程离主线程枚举子目录，避免慢速 SMB/NFS 卷卡顿主线程）
    public func revealAndSelect(url: URL) {
        revealGeneration &+= 1
        let expectedRevealGen = revealGeneration
        let expectedTreeGen = treeGeneration
        let targetPath = url.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL

        // 1. 优先在用户主目录树下逐级展开
        let homePrefix = home.path.hasSuffix("/") ? home.path : home.path + "/"
        if let rootNode = treeRootNode, (targetPath == home.path || targetPath.hasPrefix(homePrefix)) {
            let ov = owningOutlineView(forSection: .directoryTree)
            expandPathAsync(from: rootNode, in: ov, baseURL: home, targetPath: targetPath, treeGen: expectedTreeGen, revealGen: expectedRevealGen)
            return
        }

        // 2. 否则在外置磁盘/挂载卷下逐级展开
        if let volNodes = volumesSectionNode?.children {
            let ov = owningOutlineView(forSection: .volumes)
            // 按路径长度降序匹配最具体的挂载点（如 /Volumes/ExternalSSD 优先于 /）
            let sortedVols = volNodes.sorted { a, b in
                guard case let .folder(ua) = a.kind, case let .folder(ub) = b.kind else { return false }
                return ua.standardizedFileURL.path.count > ub.standardizedFileURL.path.count
            }
            for volNode in sortedVols {
                if case let .folder(volURL) = volNode.kind {
                    let vPath = volURL.standardizedFileURL.path
                    if targetPath == vPath || targetPath.hasPrefix(vPath == "/" ? "/" : vPath + "/") {
                        expandPathAsync(from: volNode, in: ov, baseURL: volURL.standardizedFileURL, targetPath: targetPath, treeGen: expectedTreeGen, revealGen: expectedRevealGen)
                        return
                    }
                }
            }
        }
    }

    private func expandPathAsync(from startNode: SidebarNode, in ov: SidebarOutlineView, baseURL: URL, targetPath: String, treeGen: Int, revealGen: Int) {
        let basePath = baseURL.path
        if targetPath == basePath {
            if autoCollapseOtherBranches {
                collapseUnrelatedBranches(keeping: [ObjectIdentifier(startNode)])
            }
            selectNodeProgrammatically(startNode, in: ov)
            return
        }
        let rel = String(targetPath.dropFirst(basePath == "/" ? 1 : basePath.count + 1))
        let components = rel.split(separator: "/").map(String.init)
        Task { @MainActor [weak self, weak ov] in
            guard let self, let ov else { return }
            var currentNode = startNode
            var pathChain: [SidebarNode] = [startNode]
            for comp in components {
                guard self.treeGeneration == treeGen, self.revealGeneration == revealGen else { return }
                if !currentNode.hasLoadedChildren || currentNode.children?.first(where: { $0.title == comp }) == nil {
                    if case let .folder(dirURL) = currentNode.kind, currentNode.allowsChildren {
                        let dirs = await Task.detached(priority: .userInitiated) {
                            SidebarNode.enumerateSubdirectories(at: dirURL)
                        }.value
                        guard self.treeGeneration == treeGen, self.revealGeneration == revealGen else { return }
                        if currentNode.applyEnumeratedSubdirectories(dirs), ov.row(forItem: currentNode) >= 0 {
                            ov.reloadItem(currentNode, reloadChildren: true)
                        }
                    }
                }
                guard ov.row(forItem: currentNode) >= 0 else { return }
                ov.expandItem(currentNode)
                guard let next = currentNode.children?.first(where: { $0.title == comp }) else {
                    break
                }
                currentNode = next
                pathChain.append(currentNode)
            }
            guard self.treeGeneration == treeGen, self.revealGeneration == revealGen else { return }
            if self.autoCollapseOtherBranches {
                self.collapseUnrelatedBranches(keeping: Set(pathChain.map { ObjectIdentifier($0) }))
            }
            self.selectNodeProgrammatically(currentNode, in: ov)
        }
    }

    /// 增量异步刷新侧边栏目录树中所有已加载的匹配目录节点（离主线程枚举子目录，防止慢速 SMB/NFS 卷卡顿，并保留展开状态与当前选中项）
    public func refreshDirectory(at url: URL) {
        let targetPath = url.standardizedFileURL.path
        var targets: [(node: SidebarNode, ov: SidebarOutlineView)] = []

        func collect(_ node: SidebarNode, in ov: SidebarOutlineView) {
            // 常用收藏分区只包含扁平快捷入口，绝不作为目录树加载子目录
            if case .sectionHeader(.favorites) = node.kind { return }
            if node.allowsChildren,
               case let .folder(nodeURL) = node.kind,
               nodeURL.standardizedFileURL.path == targetPath,
               node.hasLoadedChildren {
                targets.append((node, ov))
            }
            guard let children = node.children else { return }
            for child in children {
                collect(child, in: ov)
            }
        }

        for root in pinnedRoots { collect(root, in: pinnedOutlineView) }
        for root in unpinnedRoots { collect(root, in: outlineView) }
        guard !targets.isEmpty else { return }

        let expectedGen = treeGeneration
        Task { [weak self] in
            let dirs = await Task.detached(priority: .utility) {
                SidebarNode.enumerateSubdirectories(at: url)
            }.value
            guard let self, self.treeGeneration == expectedGen else { return }
            var pinnedChanged = false
            for (node, ov) in targets {
                guard node.hasLoadedChildren, ov.row(forItem: node) >= 0 else { continue }
                if node.applyEnumeratedSubdirectories(dirs) {
                    let prevRow = ov.selectedRow
                    let prevSelected = prevRow >= 0 ? (ov.item(atRow: prevRow) as? SidebarNode) : nil
                    ov.reloadItem(node, reloadChildren: true)
                    if let prevSelected {
                        let newRow = ov.row(forItem: prevSelected)
                        if newRow >= 0 && ov.selectedRow != newRow {
                            self.isProgrammaticSelection = true
                            ov.selectRowIndexes(IndexSet(integer: newRow), byExtendingSelection: false)
                            self.isProgrammaticSelection = false
                        }
                    }
                    if ov === self.pinnedOutlineView {
                        pinnedChanged = true
                    }
                }
            }
            if pinnedChanged {
                self.updatePinnedZoneHeight()
            }
        }
    }

    /// 自动折叠不在当前路径链上的已展开目录树分支（保留顶层分组标题与主目录根）
    private func collapseUnrelatedBranches(keeping keepIDs: Set<ObjectIdentifier>) {
        func walk(_ node: SidebarNode, in ov: SidebarOutlineView) {
            guard let children = node.children else { return }
            for child in children {
                if case .folder = child.kind {
                    let cid = ObjectIdentifier(child)
                    if !keepIDs.contains(cid) && child !== treeRootNode && ov.isItemExpanded(child) {
                        ov.collapseItem(child, collapseChildren: true)
                    } else if ov.isItemExpanded(child) {
                        walk(child, in: ov)
                    }
                } else if case .sectionHeader = child.kind {
                    walk(child, in: ov)
                }
            }
        }
        for root in pinnedRoots { walk(root, in: pinnedOutlineView) }
        for root in unpinnedRoots { walk(root, in: outlineView) }
    }

    private func selectNodeProgrammatically(_ node: SidebarNode, in ov: SidebarOutlineView) {
        let row = ov.row(forItem: node)
        guard row >= 0 else { return }
        isProgrammaticSelection = true
        for other in allOutlineViews where other !== ov {
            if other.selectedRow >= 0 { other.deselectAll(nil) }
        }
        ov.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        ov.scrollRowToVisible(row)
        isProgrammaticSelection = false
    }

    /// 收起当前选中的目录树分支（若当前节点未展开则收起其父目录分支）
    public func collapseCurrentTreeBranch() {
        for ov in allOutlineViews {
            let row = ov.selectedRow
            guard row >= 0, let node = ov.item(atRow: row) as? SidebarNode else { continue }
            if case .folder = node.kind {
                if ov.isItemExpanded(node) {
                    ov.collapseItem(node, collapseChildren: true)
                    return
                }
                if let parent = ov.parent(forItem: node) as? SidebarNode,
                   case .folder = parent.kind {
                    ov.collapseItem(parent, collapseChildren: true)
                    selectNodeProgrammatically(parent, in: ov)
                    return
                }
            }
        }
    }

    /// 一键收起所有已展开的目录树分支（包括主目录树和磁盘与卷下的所有子目录）
    public func collapseAllTreeBranches() {
        if let treeRoot = treeRootNode, let children = treeRoot.children {
            let ov = owningOutlineView(forSection: .directoryTree)
            for child in children where ov.isItemExpanded(child) {
                ov.collapseItem(child, collapseChildren: true)
            }
        }
        if let volChildren = volumesSectionNode?.children {
            let ov = owningOutlineView(forSection: .volumes)
            for vol in volChildren where ov.isItemExpanded(vol) {
                ov.collapseItem(vol, collapseChildren: true)
            }
        }
        updatePinnedZoneHeight()
    }

    private func reloadRatingRows() {
        guard let ratingsSec = ratingsSectionNode else { return }
        owningOutlineView(forSection: .ratings).reloadItem(ratingsSec, reloadChildren: true)
    }

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? SidebarNode else { return rootsFor(outlineView).count }
        if node.allowsChildren, !node.hasLoadedChildren, case let .folder(url) = node.kind {
            if !node.isLoadingChildren {
                node.isLoadingChildren = true
                let expectedGen = treeGeneration
                Task { [weak self, weak outlineView] in
                    let dirs = await Task.detached(priority: .userInitiated) {
                        SidebarNode.enumerateSubdirectories(at: url)
                    }.value
                    guard let self, let ov = outlineView, self.treeGeneration == expectedGen else { return }
                    node.applyEnumeratedSubdirectories(dirs)
                    guard ov.row(forItem: node) >= 0 else { return }
                    ov.reloadItem(node, reloadChildren: true)
                    if !dirs.isEmpty && !ov.isItemExpanded(node) {
                        ov.expandItem(node)
                    }
                    if ov === self.pinnedOutlineView {
                        self.updatePinnedZoneHeight()
                    }
                }
            }
            return node.children?.count ?? 0
        }
        node.loadChildrenIfNeeded()
        return node.children?.count ?? 0
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? SidebarNode else {
            let roots = rootsFor(outlineView)
            return index >= 0 && index < roots.count ? roots[index] : SidebarNode(title: "", kind: .sectionHeader(.favorites), allowsChildren: false)
        }
        guard let children = node.children, index >= 0, index < children.count else {
            return SidebarNode(title: "", kind: .sectionHeader(.favorites), allowsChildren: false)
        }
        return children[index]
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        switch node.kind {
        case .sectionHeader, .networkServersHeader: return true
        case .colorTag, .starRating, .recents, .trash, .mobileDevice, .serverBookmark, .connectServerShortcut: return false
        case .folder:
            guard node.allowsChildren else { return false }
            if let children = node.children, children.isEmpty, node.hasLoadedChildren { return false }
            return true
        }
    }

    private func refreshTreeStyleVisuals() {
        for ov in allOutlineViews {
            let rowCount = ov.numberOfRows
            if rowCount > 0 {
                let colCount = max(1, ov.numberOfColumns)
                ov.reloadData(forRowIndexes: IndexSet(0..<rowCount), columnIndexes: IndexSet(0..<colCount))
            }
            ov.enumerateAvailableRowViews { rowView, _ in
                rowView.needsDisplay = true
            }
            ov.needsDisplay = true
        }
    }

    public func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        switch node.kind {
        case .sectionHeader, .networkServersHeader: return true
        default: return false
        }
    }

    private func activeAncestorIDs(for ov: NSOutlineView) -> Set<ObjectIdentifier> {
        let selRow = ov.selectedRow
        let ovID = ObjectIdentifier(ov)
        if selRow == cachedActiveSelectionRow && ovID == cachedActiveOutlineID {
            return cachedActiveAncestorIDs
        }
        cachedActiveSelectionRow = selRow
        cachedActiveOutlineID = ovID
        cachedActiveAncestorIDs.removeAll(keepingCapacity: true)
        if selRow >= 0, let selItem = ov.item(atRow: selRow) as? SidebarNode {
            var cur: SidebarNode? = selItem
            while let c = cur {
                cachedActiveAncestorIDs.insert(ObjectIdentifier(c))
                cur = ov.parent(forItem: c) as? SidebarNode
            }
        }
        return cachedActiveAncestorIDs
    }

    public func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        if let node = item as? SidebarNode {
            switch node.kind {
            case .sectionHeader, .networkServersHeader: return 28
            default: break
            }
        }
        return 24
    }

    public func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let rv = PrismSidebarTreeRowView()
        rv.ownerOutlineView = outlineView
        rv.representedNode = item as? SidebarNode
        rv.treeStyleProvider = { [weak self] in self?.treeStyle ?? .minimal }
        rv.activeAncestorsProvider = { [weak self, weak outlineView] in
            guard let self, let outlineView else { return [] }
            return self.activeAncestorIDs(for: outlineView)
        }
        return rv
    }

    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }
        if case let .sectionHeader(secID) = node.kind {
            let headerCell = SidebarSectionHeaderCellView()
            headerCell.configure(
                title: node.title,
                isExpanded: outlineView.isItemExpanded(node),
                isPinned: pinnedSectionIDs.contains(secID),
                isDark: isDarkBackdrop,
                isNativeSystem: isNativeSystemBackdrop
            )
            return headerCell
        }
        if case .networkServersHeader = node.kind {
            let headerCell = SidebarSectionHeaderCellView()
            headerCell.configure(
                title: node.title,
                isExpanded: outlineView.isItemExpanded(node),
                isPinned: false,
                isDark: isDarkBackdrop,
                isNativeSystem: isNativeSystemBackdrop
            )
            return headerCell
        }

        let cell = SidebarTrailingAccessoryCellView()
        let tf = NSTextField(labelWithString: node.title)
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        switch node.kind {
        case .sectionHeader, .networkServersHeader:
            break
        case .serverBookmark(let bm):
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.imageScaling = .scaleProportionallyDown
            iv.image = NSImage(systemSymbolName: bm.proto.symbolName, accessibilityDescription: nil)
            iv.contentTintColor = .controlAccentColor
            tf.font = .systemFont(ofSize: 13)
            tf.toolTip = bm.displaySubtitle
            cell.addSubview(iv)
            cell.addSubview(tf)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        case .connectServerShortcut:
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.imageScaling = .scaleProportionallyDown
            iv.image = NSImage(systemSymbolName: "plus.circle", accessibilityDescription: nil)
            iv.contentTintColor = .secondaryLabelColor
            tf.font = .systemFont(ofSize: 13)
            tf.textColor = .secondaryLabelColor
            cell.addSubview(iv)
            cell.addSubview(tf)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        case .colorTag(let tag):
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.image = CustomTagStore.coloredDotImage(color: tag.nsColor, size: 12)
            tf.font = .systemFont(ofSize: 13)
            if showcasePrivacyMode {
                PrismRedactedPillHelper.apply(to: tf, seed: tag.name, active: true, minWidth: 36, maxWidth: 88)
            }
            cell.addSubview(iv)
            cell.addSubview(tf)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 12),
                iv.heightAnchor.constraint(equalToConstant: 12),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        case .starRating(let starVal):
            let isChecked = selectedStarRatings.contains(starVal)
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            let symName = isChecked ? "checkmark.circle.fill" : "circle"
            if let checkImg = NSImage(systemSymbolName: symName, accessibilityDescription: nil) {
                let tint: NSColor = isChecked ? .systemYellow : .tertiaryLabelColor
                let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
                iv.image = checkImg.withSymbolConfiguration(cfg) ?? checkImg
            }
            tf.font = .systemFont(ofSize: 12.5, weight: isChecked ? .semibold : .regular)
            tf.textColor = isChecked ? .labelColor : .secondaryLabelColor
            cell.addSubview(iv)
            cell.addSubview(tf)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 3),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 14),
                iv.heightAnchor.constraint(equalToConstant: 14),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 7),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        case .recents, .trash:
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.image = NSImage(systemSymbolName: node.symbolName ?? "clock", accessibilityDescription: nil)
            iv.contentTintColor = .controlAccentColor
            tf.font = .systemFont(ofSize: 13)
            cell.addSubview(iv)
            cell.addSubview(tf)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        case .mobileDevice(let dev):
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.image = NSImage(systemSymbolName: dev.symbolName, accessibilityDescription: showcasePrivacyMode ? L("移动设备", "Mobile Device") : dev.name)
            iv.contentTintColor = .controlAccentColor
            tf.font = .systemFont(ofSize: 13, weight: .medium)
            if showcasePrivacyMode {
                PrismRedactedPillHelper.apply(to: tf, seed: dev.name, active: true, minWidth: 44, maxWidth: 108)
            }
            let badge = NSTextField(labelWithString: dev.kind.badgeText)
            badge.font = .monospacedSystemFont(ofSize: 9.5, weight: .semibold)
            badge.textColor = .secondaryLabelColor
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.setContentHuggingPriority(.required, for: .horizontal)
            badge.setContentCompressionResistancePriority(.required, for: .horizontal)
            cell.addSubview(iv)
            cell.addSubview(tf)
            cell.addSubview(badge)
            let badgeTrailing = badge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6)
            cell.bindTrailingAccessoryConstraint(badgeTrailing, baseInset: 6, minTrailingX: 88)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -6),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                badgeTrailing,
                badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        case .folder(let url):
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            let rowLevel = outlineView.level(forItem: node)
            if (node.symbolName == "folder" || node.symbolName == "folder.fill"),
               let specialIcon = SidebarFolderIconFactory.specialFolderIcon(for: url) {
                iv.image = specialIcon
            } else if let sym = node.symbolName {
                iv.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            }
            if (treeStyle == .rainbowGuides || treeStyle == .depthAccent) && rowLevel >= 2,
               (node.symbolName == "folder" || node.symbolName == "folder.fill") {
                iv.contentTintColor = NSColor(hex: SidebarTreeStyle.depthColorHex(forDepth: rowLevel - 1))
            }
            tf.font = .systemFont(ofSize: 13)
            let shouldRedactFolder = showcasePrivacyMode && !ShowcasePrivacyMasker.isStandardSystemSidebarFolder(path: url.path)
            if shouldRedactFolder {
                PrismRedactedPillHelper.apply(to: tf, seed: node.title, active: true, minWidth: 44, maxWidth: 116)
            }
            cell.addSubview(iv)
            cell.addSubview(tf)

            let isTopLevelVolume = (outlineView.parent(forItem: node) as? SidebarNode) === volumesSectionNode
            if isTopLevelVolume && isEjectableVolume(url) {
                let ejectBtn = SidebarEjectButton(volumeURL: url, displayName: node.title)
                ejectBtn.translatesAutoresizingMaskIntoConstraints = false
                ejectBtn.isBordered = false
                ejectBtn.bezelStyle = .inline
                ejectBtn.image = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: L("推出", "Eject"))?
                    .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
                ejectBtn.contentTintColor = .secondaryLabelColor
                ejectBtn.toolTip = shouldRedactFolder ? L("安全推出卷", "Eject Volume") : L("安全推出「\(node.title)」", "Eject \"\(node.title)\"")
                ejectBtn.target = self
                ejectBtn.action = #selector(handleInlineEjectClick(_:))
                cell.addSubview(ejectBtn)
                let ejectTrailing = ejectBtn.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4)
                cell.bindTrailingAccessoryConstraint(ejectTrailing, baseInset: 4, minTrailingX: 72)
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 18),
                    iv.heightAnchor.constraint(equalToConstant: 16),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                    tf.trailingAnchor.constraint(lessThanOrEqualTo: ejectBtn.leadingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    ejectTrailing,
                    ejectBtn.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    ejectBtn.widthAnchor.constraint(equalToConstant: 18),
                    ejectBtn.heightAnchor.constraint(equalToConstant: 18)
                ])
            } else {
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 18),
                    iv.heightAnchor.constraint(equalToConstant: 16),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
        }
        return cell
    }

    @objc private func handleInlineEjectClick(_ sender: NSButton) {
        guard let ejectBtn = sender as? SidebarEjectButton else { return }
        ejectVolume(at: ejectBtn.volumeURL, displayName: ejectBtn.displayName)
    }

    private func ejectVolume(at url: URL, displayName: String) {
        onDragHoverStatus?(L("正在推出「\(displayName)」…", "Ejecting \"\(displayName)\"…"))
        Task { @MainActor [weak self] in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try NSWorkspace.shared.unmountAndEjectDevice(at: url)
                }.value
                self?.onDidEjectVolume?(url, displayName)
                self?.rebuildTree()
            } catch {
                self?.onDragHoverStatus?(nil)
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L("无法推出「\(displayName)」", "Couldn't Eject \"\(displayName)\"")
                alert.informativeText = L("该磁盘或映像可能正在被其他程序占用：\(error.localizedDescription)", "The disk or image may be in use by another app: \(error.localizedDescription)")
                alert.addButton(withTitle: L("好", "OK"))
                alert.runModal()
            }
        }
    }

    public func outlineViewItemDidExpand(_ notification: Notification) {
        cachedActiveSelectionRow = -2
        cachedActiveOutlineID = nil
        let ov = (notification.object as? SidebarOutlineView) ?? outlineView
        if let node = notification.userInfo?["NSObject"] as? SidebarNode {
            if case let .sectionHeader(secID) = node.kind {
                collapsedSectionIDs.remove(secID)
                let row = ov.row(forItem: node)
                if row >= 0, let headerCell = ov.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarSectionHeaderCellView {
                    headerCell.updateExpanded(true)
                }
            } else if case .networkServersHeader = node.kind {
                isNetworkServersSectionCollapsed = false
                let row = ov.row(forItem: node)
                if row >= 0, let headerCell = ov.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarSectionHeaderCellView {
                    headerCell.updateExpanded(true)
                }
            }
        }
        if ov === pinnedOutlineView {
            updatePinnedZoneHeight()
        }
    }

    public func outlineViewItemDidCollapse(_ notification: Notification) {
        cachedActiveSelectionRow = -2
        cachedActiveOutlineID = nil
        let ov = (notification.object as? SidebarOutlineView) ?? outlineView
        if let node = notification.userInfo?["NSObject"] as? SidebarNode {
            if case let .sectionHeader(secID) = node.kind {
                collapsedSectionIDs.insert(secID)
                let row = ov.row(forItem: node)
                if row >= 0, let headerCell = ov.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarSectionHeaderCellView {
                    headerCell.updateExpanded(false)
                }
            } else if case .networkServersHeader = node.kind {
                isNetworkServersSectionCollapsed = true
                let row = ov.row(forItem: node)
                if row >= 0, let headerCell = ov.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarSectionHeaderCellView {
                    headerCell.updateExpanded(false)
                }
            } else if node !== treeRootNode {
                node.pruneChildrenIfLarge(threshold: 64)
            }
        }
        if ov === pinnedOutlineView {
            updatePinnedZoneHeight()
        }
    }

    public func outlineViewSelectionDidChange(_ notification: Notification) {
        cachedActiveSelectionRow = -2
        cachedActiveOutlineID = nil
        guard !isProgrammaticSelection else { return }
        guard let ov = notification.object as? SidebarOutlineView else { return }
        let row = ov.selectedRow
        guard row >= 0, let node = ov.item(atRow: row) as? SidebarNode else { return }

        // 保证顶部固定区与下方滚动区同一时刻仅有一处高亮选中项
        isProgrammaticSelection = true
        for other in allOutlineViews where other !== ov {
            if other.selectedRow >= 0 { other.deselectAll(nil) }
        }
        isProgrammaticSelection = false

        switch node.kind {
        case .recents:
            if !selectedStarRatings.isEmpty { selectedStarRatings.removeAll(); reloadRatingRows() }
            onSelectRecents?()
        case .trash:
            if !selectedStarRatings.isEmpty { selectedStarRatings.removeAll(); reloadRatingRows() }
            onSelectTrash?()
        case .mobileDevice(let dev):
            if !selectedStarRatings.isEmpty { selectedStarRatings.removeAll(); reloadRatingRows() }
            onSelectMobileDevice?(dev)
        case .folder(let url):
            if !selectedStarRatings.isEmpty { selectedStarRatings.removeAll(); reloadRatingRows() }
            if autoCollapseOtherBranches {
                var keep: Set<ObjectIdentifier> = [ObjectIdentifier(node)]
                var parent = ov.parent(forItem: node) as? SidebarNode
                while let p = parent {
                    keep.insert(ObjectIdentifier(p))
                    parent = ov.parent(forItem: p) as? SidebarNode
                }
                collapseUnrelatedBranches(keeping: keep)
            }
            if treeStyle == .ideIndentGuides || treeStyle == .rainbowGuides || treeStyle == .depthAccent {
                for targetOV in allOutlineViews {
                    targetOV.enumerateAvailableRowViews { rowView, _ in rowView.needsDisplay = true }
                }
            }
            onSelectFolder?(url)
        case .colorTag(let tag):
            if !selectedStarRatings.isEmpty { selectedStarRatings.removeAll(); reloadRatingRows() }
            onSelectColorTag?(tag.name)
        case .starRating(let starVal):
            if selectedStarRatings.contains(starVal) {
                selectedStarRatings.remove(starVal)
            } else {
                selectedStarRatings.insert(starVal)
            }
            isProgrammaticSelection = true
            ov.deselectRow(row)
            reloadRatingRows()
            isProgrammaticSelection = false
            if let multiHandler = onSelectRatingSet {
                multiHandler(selectedStarRatings)
            } else {
                onSelectRating?(starVal, node.title)
            }
        case .serverBookmark(let bm):
            isProgrammaticSelection = true
            ov.deselectRow(row)
            isProgrammaticSelection = false
            onSelectServerBookmark?(bm)
        case .connectServerShortcut:
            isProgrammaticSelection = true
            ov.deselectRow(row)
            isProgrammaticSelection = false
            onRequestConnectServer?()
        case .sectionHeader, .networkServersHeader:
            break
        }
    }

    @objc private func handleServerBookmarksChanged() {
        rebuildTree()
    }

    // MARK: - 侧边栏拖拽投放目标（支持高亮目标目录、显示数量角标、1.0s 持续悬停自动展开、放手绝不强行展开）

    /// 拖拽光标在同一目录上持续停留触发自动展开的阈值（1.0 秒）
    public static let dragHoverExpandDelay: TimeInterval = 1.0

    private func cancelSpringLoad() {
        springLoadTimer?.invalidate()
        springLoadTimer = nil
        springLoadNode = nil
        springLoadOutlineView = nil
    }

    public func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        if let ov = outlineView as? SidebarOutlineView, ov.suppressAutoExpandDuringDrop {
            return false
        }
        return true
    }

    public func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        let seq = info.draggingSequenceNumber
        let ovID = ObjectIdentifier(outlineView)
        let itemNode = item as? SidebarNode
        let itemID = itemNode.map(ObjectIdentifier.init)
        let mods = NSEvent.modifierFlags.intersection([.option, .command]).rawValue

        // 同一次拖拽在同一行、相同修饰键下直接 O(1) 命中缓存，零剪贴板 IPC、零磁盘 syscall、零状态栏重绘
        if let cached = lastDragValidationCache,
           cached.seq == seq,
           cached.outlineID == ovID,
           cached.itemID == itemID,
           cached.mods == mods {
            if cached.dropOnNode, let itemNode {
                outlineView.setDropItem(itemNode, dropChildIndex: NSOutlineViewDropOnItemIndex)
            }
            if cached.validCount > 0 {
                info.numberOfValidItemsForDrop = cached.validCount
            }
            return cached.op
        }

        let payload = DragSessionPayloadCache.shared.entry(for: info)
        guard !payload.urls.isEmpty else {
            cancelSpringLoad()
            emitDragHoverStatus(nil)
            lastDragValidationCache = (seq, ovID, itemID, mods, [], 0, false)
            return []
        }

        // 支持将文件夹拖放到「常用收藏」分组标题或收藏列表间隙，直接固定到常用收藏
        if let favSec = favoritesSectionNode, itemNode === favSec {
            let folders = payload.folderURLs()
            if !folders.isEmpty {
                cancelSpringLoad()
                info.numberOfValidItemsForDrop = folders.count
                emitDragHoverStatus(L("释放即可将 \(folders.count) 个文件夹固定到侧边栏常用收藏", "Release to pin \(folders.count) folder(s) to Favorites"))
                lastDragValidationCache = (seq, ovID, itemID, mods, .link, folders.count, false)
                return .link
            }
            cancelSpringLoad()
            emitDragHoverStatus(nil)
            lastDragValidationCache = (seq, ovID, itemID, mods, [], 0, false)
            return []
        }

        guard let node = itemNode, case let .folder(destURL) = node.kind else {
            cancelSpringLoad()
            emitDragHoverStatus(nil)
            lastDragValidationCache = (seq, ovID, itemID, mods, [], 0, false)
            return []
        }
        // 防止拖入自身或其子目录（纯内存字符串比对，零 URL/磁盘开销）
        let destStd = destURL.standardizedFileURL.path
        if payload.containsSelfOrAncestor(of: destStd) {
            cancelSpringLoad()
            emitDragHoverStatus(nil)
            lastDragValidationCache = (seq, ovID, itemID, mods, [], 0, false)
            return []
        }
        // 强制聚焦高亮整个目标目录行（而非插入线），并设置拖拽数量角标
        outlineView.setDropItem(node, dropChildIndex: NSOutlineViewDropOnItemIndex)
        let count = payload.urls.count
        info.numberOfValidItemsForDrop = count

        // 仅当光标在未展开的目标目录上持续悬停满 1.0s 才自动展开（离主线程枚举，防慢速卷卡顿）
        if springLoadNode !== node {
            cancelSpringLoad()
            if !outlineView.isItemExpanded(node) {
                springLoadNode = node
                springLoadOutlineView = outlineView as? SidebarOutlineView
                let expectedGen = treeGeneration
                springLoadTimer = Timer.scheduledTimer(withTimeInterval: Self.dragHoverExpandDelay, repeats: false) { [weak self, weak node] _ in
                    Task { @MainActor in
                        guard let self, let node,
                              self.treeGeneration == expectedGen,
                              self.springLoadNode === node,
                              self.springLoadTimer != nil,
                              let targetOV = self.springLoadOutlineView,
                              !targetOV.suppressAutoExpandDuringDrop else { return }
                        if !node.hasLoadedChildren, case let .folder(dirURL) = node.kind, node.allowsChildren {
                            let dirs = await Task.detached(priority: .userInitiated) {
                                SidebarNode.enumerateSubdirectories(at: dirURL)
                            }.value
                            guard self.treeGeneration == expectedGen,
                                  self.springLoadNode === node,
                                  !targetOV.suppressAutoExpandDuringDrop,
                                  targetOV.row(forItem: node) >= 0 else { return }
                            node.applyEnumeratedSubdirectories(dirs)
                            targetOV.reloadItem(node, reloadChildren: true)
                        }
                        guard targetOV.row(forItem: node) >= 0 else { return }
                        if !(node.children?.isEmpty ?? true) && !targetOV.isItemExpanded(node) {
                            targetOV.expandItem(node)
                        }
                    }
                }
            }
        }

        let isCopy = NSEvent.modifierFlags.contains(.option)
        let sameVol = payload.isSameVolume(as: destURL)
        let op: NSDragOperation
        if isCopy {
            emitDragHoverStatus(L("释放即可将 \(count) 项复制到「\(node.title)」", "Release to copy \(count) item(s) to \"\(node.title)\""))
            op = .copy
        } else if sameVol {
            emitDragHoverStatus(L("释放即可将 \(count) 项移动到「\(node.title)」", "Release to move \(count) item(s) to \"\(node.title)\""))
            op = .move
        } else {
            emitDragHoverStatus(L("释放后选择移动到或复制到「\(node.title)」（跨磁盘）", "Release to move or copy to \"\(node.title)\" (Cross-Volume)"))
            op = .move
        }
        lastDragValidationCache = (seq, ovID, itemID, mods, op, count, true)
        return op
    }

    public static func isSameVolume(_ a: URL, _ b: URL) -> Bool {
        let va = (try? a.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        let vb = (try? b.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        if let va, let vb { return va.isEqual(vb) }
        return true
    }

    public func outlineView(
        _ outlineView: NSOutlineView,
        acceptDrop info: NSDraggingInfo,
        item: Any?,
        childIndex index: Int
    ) -> Bool {
        cancelSpringLoad()
        emitDragHoverStatus(nil)
        lastDragValidationCache = nil
        let payload = DragSessionPayloadCache.shared.entry(for: info)
        let urls = payload.urls
        DragSessionPayloadCache.shared.clearIfMatches(info.draggingSequenceNumber)
        guard !urls.isEmpty else { return false }

        if let favSec = favoritesSectionNode, (item as? SidebarNode) === favSec {
            let folders = payload.folderURLs()
            guard !folders.isEmpty else { return false }
            for folder in folders {
                onPinFolderToFavorites?(folder)
            }
            return true
        }

        guard let node = item as? SidebarNode, case let .folder(destURL) = node.kind else { return false }
        let forceCopy = NSEvent.modifierFlags.contains(.option)
        onDropFiles?(urls, destURL, forceCopy)
        return true
    }

    public func outlineView(
        _ outlineView: NSOutlineView,
        draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        cancelSpringLoad()
        emitDragHoverStatus(nil)
        lastDragValidationCache = nil
        DragSessionPayloadCache.shared.clearIfMatches(session.draggingSequenceNumber)
    }
}

// MARK: - 跨视图共享的拖拽会话缓存（消除 120Hz 拖拽悬停期间的重复剪贴板 IPC 与磁盘 syscall）

@MainActor
final class DragSessionPayloadCache {
    static let shared = DragSessionPayloadCache()

    final class Entry {
        let sequenceNumber: Int
        let urls: [URL]
        let standardizedPaths: [String]
        let parentPaths: Set<String>
        let sourceVolumeIDs: [NSObject]
        private var cachedDestVolumeIDs: [String: NSObject] = [:]
        private var cachedDestDirInfo: [String: (isDir: Bool, isPackage: Bool)] = [:]
        private var cachedFolderURLs: [URL]?

        init(sequenceNumber: Int, urls: [URL]) {
            self.sequenceNumber = sequenceNumber
            self.urls = urls
            var stds: [String] = []
            stds.reserveCapacity(urls.count)
            var parents = Set<String>()
            var uniqueParentURLs: [URL] = []
            for u in urls {
                let s = u.standardizedFileURL
                stds.append(s.path)
                let parent = s.deletingLastPathComponent()
                if parents.insert(parent.path).inserted {
                    uniqueParentURLs.append(parent)
                }
            }
            self.standardizedPaths = stds
            self.parentPaths = parents
            var vols: [NSObject] = []
            for p in uniqueParentURLs {
                if let vid = (try? p.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject {
                    if !vols.contains(where: { $0.isEqual(vid) }) {
                        vols.append(vid)
                    }
                }
            }
            self.sourceVolumeIDs = vols
        }

        func folderURLs() -> [URL] {
            if let cached = cachedFolderURLs { return cached }
            let result = urls.filter { u in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
                    && isDir.boolValue
                    && !NSWorkspace.shared.isFilePackage(atPath: u.path)
            }
            cachedFolderURLs = result
            return result
        }

        func volumeID(for destURL: URL) -> NSObject? {
            let key = destURL.standardizedFileURL.path
            if let cached = cachedDestVolumeIDs[key] { return cached }
            if let vid = (try? destURL.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject {
                cachedDestVolumeIDs[key] = vid
                return vid
            }
            return nil
        }

        func isSameVolume(as destURL: URL) -> Bool {
            guard !sourceVolumeIDs.isEmpty, let destVid = volumeID(for: destURL) else { return true }
            return sourceVolumeIDs.allSatisfy { $0.isEqual(destVid) }
        }

        func destinationDirInfo(for destURL: URL) -> (isDir: Bool, isPackage: Bool) {
            let key = destURL.standardizedFileURL.path
            if let cached = cachedDestDirInfo[key] { return cached }
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: key, isDirectory: &isDir) && isDir.boolValue
            let isPkg = exists ? ((try? destURL.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false) : false
            let info = (exists, isPkg)
            cachedDestDirInfo[key] = info
            return info
        }

        func containsSelfOrAncestor(of destStdPath: String) -> Bool {
            for srcStd in standardizedPaths {
                if srcStd == destStdPath || destStdPath.hasPrefix(srcStd + "/") {
                    return true
                }
            }
            return false
        }

        func canAcceptDrop(into destination: URL, isCopy: Bool) -> Bool {
            guard !urls.isEmpty else { return false }
            let dirInfo = destinationDirInfo(for: destination)
            guard dirInfo.isDir && !dirInfo.isPackage else { return false }
            let destStd = destination.standardizedFileURL.path
            if containsSelfOrAncestor(of: destStd) { return false }
            if isCopy { return true }
            return parentPaths.contains { $0 != destStd }
        }
    }

    private var currentEntry: Entry?

    func entry(for info: NSDraggingInfo) -> Entry {
        let seq = info.draggingSequenceNumber
        if let existing = currentEntry, existing.sequenceNumber == seq {
            return existing
        }
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: opts) as? [URL]) ?? []
        let created = Entry(sequenceNumber: seq, urls: urls)
        currentEntry = created
        return created
    }

    func clearIfMatches(_ sequenceNumber: Int) {
        if currentEntry?.sequenceNumber == sequenceNumber {
            currentEntry = nil
        }
    }
}

// MARK: - 侧边栏分组标题与目录树完整右键菜单
extension SidebarTreeController: NSMenuDelegate {
    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let sourceOutline: SidebarOutlineView = (menu === pinnedContextMenu) ? pinnedOutlineView : outlineView
        contextOutlineView = sourceOutline
        let row = sourceOutline.lastRightClickedRow >= 0 ? sourceOutline.lastRightClickedRow : sourceOutline.clickedRow
        guard row >= 0, let node = sourceOutline.item(atRow: row) as? SidebarNode else {
            contextTargetURL = nil
            contextSectionID = nil
            return
        }

        func add(_ title: String, _ action: Selector, symbol: String? = nil, enabled: Bool = true) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            mi.isEnabled = enabled
            if let symbol { mi.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menu.addItem(mi)
        }

        // 1. 分组标题右键菜单：置顶到顶部固定区 / 展开收起 / 目录树专属选项 / 隐藏 / 打开侧边栏设置
        if case let .sectionHeader(secID) = node.kind {
            contextTargetURL = nil
            contextSectionID = secID
            let isPinned = pinnedSectionIDs.contains(secID)
            let isExpanded = sourceOutline.isItemExpanded(node)

            if isPinned {
                add(L("取消置顶", "Unpin Section"), #selector(sbCtxTogglePinSection), symbol: "pin.slash")
            } else {
                add(L("置顶到顶部固定区", "Pin to Top"), #selector(sbCtxTogglePinSection), symbol: "pin")
            }
            if pinnedSectionIDs.count > 1 {
                add(L("取消全部置顶", "Unpin All Sections"), #selector(sbCtxUnpinAllSections), symbol: "pin.slash.fill")
            }

            menu.addItem(.separator())
            add(
                isExpanded ? L("收起「\(node.title)」", "Collapse \"\(node.title)\"") : L("展开「\(node.title)」", "Expand \"\(node.title)\""),
                #selector(sbCtxToggleExpandSection),
                symbol: isExpanded ? "chevron.up" : "chevron.down"
            )

            if secID == .directoryTree || secID == .volumes {
                add(L("收起全部子目录分支", "Collapse All Subfolders"), #selector(sbCtxCollapseAllTreeBranches), symbol: "arrow.down.right.and.arrow.up.left")
            }

            if secID == .directoryTree {
                let styleItem = NSMenuItem(title: L("目录树视觉样式", "Tree Visual Style"), action: nil, keyEquivalent: "")
                styleItem.image = NSImage(systemSymbolName: "list.bullet.indent", accessibilityDescription: nil)
                let styleSub = NSMenu()
                for s in SidebarTreeStyle.allCases {
                    let mi = NSMenuItem(title: s.localizedName, action: #selector(sbCtxSelectTreeStyle(_:)), keyEquivalent: "")
                    mi.target = self
                    mi.representedObject = s.rawValue
                    mi.state = (s == treeStyle) ? .on : .off
                    styleSub.addItem(mi)
                }
                styleItem.submenu = styleSub
                menu.addItem(styleItem)
            }

            menu.addItem(.separator())
            if secID.hideConfigKey != nil {
                add(L("隐藏此分组", "Hide Section"), #selector(sbCtxHideSection), symbol: "eye.slash")
            }
            add(L("在设置中自定义侧边栏…", "Customize Sidebar in Settings…"), #selector(sbCtxOpenSidebarSettings), symbol: "slider.horizontal.3")
            return
        }

        // 2. 文件夹与磁盘节点右键菜单
        guard case let .folder(url) = node.kind else {
            contextTargetURL = nil
            contextSectionID = nil
            return
        }
        contextSectionID = nil
        contextTargetURL = url
        let titleName = node.title

        add(L("打开「\(titleName)」", "Open \"\(titleName)\""), #selector(sbCtxOpen), symbol: "folder")
        add(L("在新标签页中打开", "Open in New Tab"), #selector(sbCtxOpenInNewTab), symbol: "plus.rectangle.on.rectangle")
        menu.addItem(.separator())

        let pbURLs = (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        add(L("粘贴到此目录 (\(pbURLs.count) 项)", "Paste Here (\(pbURLs.count))"), #selector(sbCtxPasteHere), symbol: "doc.on.clipboard", enabled: !pbURLs.isEmpty)
        let currentSel = onRequestSelectedURLs?() ?? []
        add(L("将当前选中项移动到此目录 (\(currentSel.count) 项)", "Move Selection Here (\(currentSel.count))"), #selector(sbCtxMoveSelectedHere), symbol: "arrow.right.doc.on.clipboard", enabled: !currentSel.isEmpty)
        add(L("将当前选中项复制到此目录 (\(currentSel.count) 项)", "Copy Selection Here (\(currentSel.count))"), #selector(sbCtxCopySelectedHere), symbol: "doc.on.doc", enabled: !currentSel.isEmpty)
        menu.addItem(.separator())

        add(L("在此目录下新建文件夹…", "New Folder Here…"), #selector(sbCtxNewFolder), symbol: "folder.badge.plus")
        add(L("制作替身 / 快捷方式 (Alias)", "Make Alias"), #selector(sbCtxCreateAlias), symbol: "arrowshape.turn.up.right")
        add(L("压缩为 ZIP", "Compress to ZIP"), #selector(sbCtxCompressZip), symbol: "doc.zipper")
        menu.addItem(.separator())

        add(L("共享… (AirDrop / 系统扩展)", "Share… (AirDrop / Extensions)"), #selector(sbCtxShare), symbol: "square.and.arrow.up")
        add(L("通过 LocalSend 局域网分享", "Share via LocalSend"), #selector(sbCtxLocalSend), symbol: "network")
        menu.addItem(.separator())

        add(L("复制完整路径 (POSIX)", "Copy Full Path (POSIX)"), #selector(sbCtxCopyPath), symbol: "link")
        add(L("详细属性 (⌘I)", "Get Info (⌘I)"), #selector(sbCtxShowInspector), symbol: "info.circle")
        add(L("在内置终端中打开", "Open in Built-in Terminal"), #selector(sbCtxOpenEmbeddedTerminal), symbol: "terminal")
        add(L("在系统终端中打开", "Open in System Terminal"), #selector(sbCtxOpenSystemTerminal), symbol: "apple.terminal")
        add(L("在系统默认浏览器中显示", "Reveal in System File Manager"), #selector(sbCtxRevealInSystem), symbol: "magnifyingglass")

        let stdTarget = url.standardizedFileURL.path
        if pinnedPaths.contains(where: { ($0 as NSString).standardizingPath == stdTarget }) {
            menu.addItem(.separator())
            add(L("从侧边栏移除「\(titleName)」", "Remove \"\(titleName)\" from Sidebar"), #selector(sbCtxRemovePinned), symbol: "pin.slash")
        } else {
            menu.addItem(.separator())
            add(L("添加到侧边栏常用收藏", "Pin to Sidebar Favorites"), #selector(sbCtxPinToFavorites), symbol: "pin")
        }
        if isEjectableVolume(url) && url.pathComponents.count <= 3 {
            menu.addItem(.separator())
            add(L("推出「\(titleName)」", "Eject \"\(titleName)\""), #selector(sbCtxEjectVolume), symbol: "eject.fill")
        }

        let stdPath = url.standardizedFileURL.path
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let isProtected = (stdPath == "/" || stdPath == homePath || stdPath == "/Applications" || stdPath.hasPrefix("/Volumes/") && url.pathComponents.count <= 3)
        if !isProtected {
            menu.addItem(.separator())
            add(L("移至废纸篓", "Move to Trash"), #selector(sbCtxMoveToTrash), symbol: "trash")
        }

        menu.addItem(.separator())
        let styleItem = NSMenuItem(title: L("目录树视觉样式", "Tree Visual Style"), action: nil, keyEquivalent: "")
        styleItem.image = NSImage(systemSymbolName: "list.bullet.indent", accessibilityDescription: nil)
        let styleSub = NSMenu()
        for s in SidebarTreeStyle.allCases {
            let mi = NSMenuItem(title: s.localizedName, action: #selector(sbCtxSelectTreeStyle(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = s.rawValue
            mi.state = (s == treeStyle) ? .on : .off
            styleSub.addItem(mi)
        }
        styleItem.submenu = styleSub
        menu.addItem(styleItem)
    }

    public func menuDidClose(_ menu: NSMenu) {
        let sourceOutline: SidebarOutlineView = (menu === pinnedContextMenu) ? pinnedOutlineView : outlineView
        sourceOutline.lastRightClickedRow = -1
    }

    @objc private func sbCtxTogglePinSection() {
        guard let secID = contextSectionID else { return }
        togglePinSection(secID)
    }

    @objc private func sbCtxUnpinAllSections() {
        unpinAllSections()
    }

    @objc private func sbCtxToggleExpandSection() {
        guard let secID = contextSectionID else { return }
        let ov = owningOutlineView(forSection: secID)
        let sectionList = rootsFor(ov)
        guard let node = sectionList.first(where: {
            if case let .sectionHeader(id) = $0.kind { return id == secID }
            return false
        }) else { return }
        if ov.isItemExpanded(node) {
            ov.animator().collapseItem(node)
        } else {
            ov.animator().expandItem(node)
        }
    }

    @objc private func sbCtxCollapseAllTreeBranches() {
        collapseAllTreeBranches()
    }

    @objc private func sbCtxHideSection() {
        guard let secID = contextSectionID, let hideKey = secID.hideConfigKey else { return }
        if let idx = pinnedSectionIDs.firstIndex(of: secID) {
            pinnedSectionIDs.remove(at: idx)
            onPinnedSectionsChanged?(pinnedSectionIDs.map(\.rawValue))
        }
        onHideSectionKey?(hideKey)
    }

    @objc private func sbCtxOpenSidebarSettings() {
        onRequestOpenSidebarSettings?()
    }

    @objc private func sbCtxSelectTreeStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = SidebarTreeStyle(rawValue: raw) else { return }
        treeStyle = style
        onSelectTreeStyle?(style)
    }

    @objc private func sbCtxPinToFavorites() {
        guard let url = contextTargetURL else { return }
        onPinFolderToFavorites?(url)
    }

    @objc private func sbCtxRemovePinned() {
        guard let url = contextTargetURL else { return }
        onRemovePinnedPath?(url.standardizedFileURL.path)
    }

    @objc private func sbCtxEjectVolume() {
        guard let url = contextTargetURL else { return }
        let name = (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? url.lastPathComponent
        ejectVolume(at: url, displayName: name.isEmpty ? url.lastPathComponent : name)
    }

    @objc private func sbCtxOpen() {
        guard let url = contextTargetURL else { return }
        onSelectFolder?(url)
    }

    @objc private func sbCtxOpenInNewTab() {
        guard let url = contextTargetURL else { return }
        onOpenFolderInNewTab?(url)
    }

    @objc private func sbCtxPasteHere() {
        guard let dest = contextTargetURL else { return }
        let (urls, isCut) = FileOperationQueue.shared.pasteboardFileURLs()
        guard !urls.isEmpty else { return }
        onDropFiles?(urls, dest, !isCut)
    }

    @objc private func sbCtxMoveSelectedHere() {
        guard let dest = contextTargetURL, let sel = onRequestSelectedURLs?(), !sel.isEmpty else { return }
        onDropFiles?(sel, dest, false)
    }

    @objc private func sbCtxCopySelectedHere() {
        guard let dest = contextTargetURL, let sel = onRequestSelectedURLs?(), !sel.isEmpty else { return }
        onDropFiles?(sel, dest, true)
    }

    @objc private func sbCtxNewFolder() {
        guard let parent = contextTargetURL else { return }
        let alert = NSAlert()
        alert.messageText = L("新建文件夹", "New Folder")
        alert.informativeText = L("将在「\(parent.lastPathComponent)」下创建新文件夹：", "Create a new folder inside \"\(parent.lastPathComponent)\":")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = L("新建文件夹", "Untitled Folder")
        alert.accessoryView = field
        alert.addButton(withTitle: L("创建", "Create"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            do {
                _ = try FileOperationQueue.shared.createFolder(at: parent, name: name)
                rebuildTree()
                onDidMutateDirectory?(parent)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    @objc private func sbCtxCreateAlias() {
        guard let url = contextTargetURL else { return }
        let parent = url.deletingLastPathComponent()
        let aliasURL = FolderMergeEngine.uniqueDestinationURL(for: parent.appendingPathComponent(L("\(url.lastPathComponent) 替身", "\(url.lastPathComponent) alias")))
        do {
            let data = try url.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
            try URL.writeBookmarkData(data, to: aliasURL)
            onDidMutateDirectory?(parent)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func sbCtxCompressZip() {
        guard let url = contextTargetURL else { return }
        let parent = url.deletingLastPathComponent()
        Task { @MainActor [weak self] in
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try SystemIntegrationService.compressToZip(urls: [url], destinationDir: parent)
                }.value
                self?.onDidMutateDirectory?(parent)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    @objc private func sbCtxShare() {
        guard let url = contextTargetURL else { return }
        let ov = contextOutlineView ?? outlineView
        let row = ov.clickedRow
        let rect = (row >= 0) ? ov.rect(ofRow: row) : NSRect(x: 20, y: 20, width: 100, height: 24)
        SystemIntegrationService.showNativeSharePicker(items: [url], relativeTo: rect, of: ov)
    }

    @objc private func sbCtxLocalSend() {
        guard let url = contextTargetURL else { return }
        if !SystemIntegrationService.shareViaLocalSend(urls: [url]), SystemIntegrationService.detectLocalSendApp() == nil {
            if let web = URL(string: "https://localsend.org") { NSWorkspace.shared.open(web) }
        }
    }

    @objc private func sbCtxCopyPath() {
        guard let url = contextTargetURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }

    @objc private func sbCtxShowInspector() {
        guard let url = contextTargetURL else { return }
        onShowInspectorForURL?(url)
    }

    @objc private func sbCtxOpenEmbeddedTerminal() {
        guard let url = contextTargetURL else { return }
        onOpenTerminalAtFolder?(url)
    }

    @objc private func sbCtxOpenSystemTerminal() {
        guard let url = contextTargetURL else { return }
        SystemIntegrationService.openInSystemTerminal(directory: url)
    }

    @objc private func sbCtxRevealInSystem() {
        guard let url = contextTargetURL else { return }
        SystemIntegrationService.revealInSystemNativeFileViewer(urls: [url])
    }

    @objc private func sbCtxMoveToTrash() {
        guard let url = contextTargetURL else { return }
        let parent = url.deletingLastPathComponent()
        do {
            _ = try FileOperationQueue.shared.trashItems([url])
            PrismSoundService.shared.play(.moveToTrash)
            rebuildTree()
            onDidMutateDirectory?(parent)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

/// 纯代码绘制仿 macOS 侧边栏风格的清晰天蓝色直出 SF Symbol 图标（高辨识度、零模糊小图、按类别缓存复用）
@MainActor
private enum SidebarFolderIconFactory {
    private static var cache: [String: NSImage] = [:]

    static func specialFolderIcon(for url: URL) -> NSImage? {
        guard let badgeSymbol = badgeSymbolName(for: url) else { return nil }
        if let hit = cache[badgeSymbol] { return hit }
        let rendered = renderDirectBlueSymbol(symbolName: badgeSymbol)
        cache[badgeSymbol] = rendered
        return rendered
    }

    private static func badgeSymbolName(for url: URL) -> String? {
        let std = url.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if std == home { return "house" }

        // 根目录标准系统文件夹
        if std == "/Applications" || std == "\(home)/Applications" { return "square.grid.2x2" }
        if std == "/Library" || std == "\(home)/Library" { return "building.columns" }
        if std == "/System" { return "gearshape" }
        if std == "/Users" { return "person.crop.circle" }

        // 个人主目录下的标准目录（也兼容外置卷或子目录同名标准目录）
        let lowerName = url.lastPathComponent.lowercased()
        let parentPath = url.deletingLastPathComponent().standardizedFileURL.path
        let isTopLevelOrHome = (parentPath == home || parentPath == "/" || parentPath.hasPrefix("/Volumes/"))

        if isTopLevelOrHome {
            switch lowerName {
            case "desktop": return "menubar.dock.rectangle"
            case "downloads": return "arrow.down.circle"
            case "documents": return "doc.text"
            case "pictures", "photos", "photolibraries": return "photo"
            case "movies", "videos": return "film"
            case "music": return "music.note"
            case "public": return "person.2"
            case "applications": return "square.grid.2x2"
            case "library": return "building.columns"
            case "system": return "gearshape"
            case "users": return "person.crop.circle"
            case "code", "developer": return "chevron.left.forwardslash.chevron.right"
            default:
                if lowerName.contains("icloud") { return "icloud" }
                if lowerName.contains("trash") || lowerName.contains("废纸篓") { return "trash" }
            }
        }
        return nil
    }

    private static func renderDirectBlueSymbol(symbolName: String) -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let skyBlue = NSColor(srgbRed: 0.18, green: 0.61, blue: 1.0, alpha: 1.0)
        guard let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) else {
            return NSImage(size: size)
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [skyBlue]))
        let configured = base.withSymbolConfiguration(cfg) ?? base
        configured.isTemplate = false
        return configured
    }
}

/// 携带外置卷元数据的轻量推出按钮，避免以 ObjectIdentifier 为键的字典在滚屏复用时持续累积泄漏
@MainActor
private final class SidebarEjectButton: NSButton {
    let volumeURL: URL
    let displayName: String

    init(volumeURL: URL, displayName: String) {
        self.volumeURL = volumeURL
        self.displayName = displayName
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
