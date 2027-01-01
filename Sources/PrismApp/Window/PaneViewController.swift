import Foundation
import AppKit
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers
import PrismCore
import PrismPDFStudio

public enum PaneViewMode: Int {
    case list = 0
    case grid = 1
    case column = 2
    case gallery = 3
}

@MainActor
public protocol PaneViewControllerDelegate: AnyObject {
    func paneDidBecomeActive(_ pane: PaneViewController)
    func pane(_ pane: PaneViewController, didChangeDirectory url: URL)
    func pane(_ pane: PaneViewController, didReloadDirectoryContents url: URL)
    func pane(_ pane: PaneViewController, didRequestOpenInNewTab url: URL)
    func pane(_ pane: PaneViewController, didRequestTransferToOtherPane urls: [URL], move: Bool)
    func pane(_ pane: PaneViewController, didRequestFolderMerge source: URL, destination: URL, moveSource: Bool)
    func pane(_ pane: PaneViewController, didRequestBatchRename urls: [URL])
    func pane(_ pane: PaneViewController, didRequestAddToDropShelf urls: [URL])
    func pane(_ pane: PaneViewController, didRequestInspectorFor url: URL)
    func pane(_ pane: PaneViewController, didRequestRunScript scriptURL: URL, in directory: URL)
    func pane(_ pane: PaneViewController, didRequestOpenTerminalIn directory: URL)
    func pane(_ pane: PaneViewController, didUpdateStatusText text: String)
    func pane(_ pane: PaneViewController, didUpdateTaskProgress item: StatusBarTaskItem)
    func pane(_ pane: PaneViewController, didRequestOpenSettingsCategory categoryRaw: Int)
    func pane(_ pane: PaneViewController, didRequestPinFoldersToSidebar urls: [URL])
    func pane(_ pane: PaneViewController, didRequestMultiFolderMerge folders: [URL], in parentDir: URL)
    func pane(_ pane: PaneViewController, didRequestFolderCompareMerge left: URL, right: URL)
    func paneDidRequestSmartVisualClassify(_ pane: PaneViewController)
    func paneDidRequestAIAssistant(_ pane: PaneViewController)
    func pane(_ pane: PaneViewController, didRequestUninstallApp appURL: URL)
    func pane(_ pane: PaneViewController, didRequestOpenPDFStudio url: URL)
    func paneOtherLocalDirectory(_ pane: PaneViewController) -> URL?
}

public extension PaneViewControllerDelegate {
    func pane(_ pane: PaneViewController, didReloadDirectoryContents url: URL) {}
    func pane(_ pane: PaneViewController, didUpdateTaskProgress item: StatusBarTaskItem) {}
    func pane(_ pane: PaneViewController, didRequestFolderCompareMerge left: URL, right: URL) {}
    func paneDidRequestSmartVisualClassify(_ pane: PaneViewController) {}
    func paneDidRequestAIAssistant(_ pane: PaneViewController) {}
    func pane(_ pane: PaneViewController, didRequestUninstallApp appURL: URL) {}
    func pane(_ pane: PaneViewController, didRequestOpenPDFStudio url: URL) {}
    func paneOtherLocalDirectory(_ pane: PaneViewController) -> URL? { nil }
}

/// 异步文件夹总大小缓存（跳过 SF_DATALESS 云端占位文件，上限 600 条防内存增长）
private final class FolderSizeCache: @unchecked Sendable {
    static let shared = FolderSizeCache()
    private let lock = NSLock()
    private var cache: [String: (logical: Int64, physical: Int64, timestamp: Date)] = [:]

    func cachedDetailedSize(for path: String) -> (logical: Int64, physical: Int64)? {
        lock.lock()
        defer { lock.unlock() }
        if let entry = cache[path], Date().timeIntervalSince(entry.timestamp) < 120 {
            return (entry.logical, entry.physical)
        }
        return nil
    }

    func cachedSize(for path: String) -> Int64? {
        cachedDetailedSize(for: path)?.logical
    }

    func computeDetailedSize(for url: URL) -> (logical: Int64, physical: Int64)? {
        let path = url.standardizedFileURL.path
        if let hit = cachedDetailedSize(for: path) { return hit }

        guard let detailed = PackageSizeCache.shared.computeDirectorySizeDetailed(for: url) else {
            return nil
        }

        lock.lock()
        if cache.count > 600 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[path] = (detailed.logical, detailed.physical, Date())
        lock.unlock()
        return detailed
    }

    func computeSize(for url: URL) -> Int64? {
        computeDetailedSize(for: url)?.logical
    }
}

/// 轻量级目录子项计数缓存（用于网格图标下方显示「19 项」等，带 60s TTL 与容量上限）
private final class FolderChildCountCache: @unchecked Sendable {
    static let shared = FolderChildCountCache()
    private let lock = NSLock()
    private var cache: [String: (count: Int, timestamp: TimeInterval)] = [:]
    private let ttl: TimeInterval = 60.0
    private let maxEntries = 800

    func cachedCount(for path: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[path] else { return nil }
        if Date().timeIntervalSinceReferenceDate - entry.timestamp > ttl {
            cache.removeValue(forKey: path)
            return nil
        }
        return entry.count
    }

    func computeCount(for url: URL) -> Int {
        let path = url.standardizedFileURL.path
        if let cached = cachedCount(for: path) { return cached }
        let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let count = items.count
        lock.lock()
        if cache.count >= maxEntries { cache.removeAll(keepingCapacity: true) }
        cache[path] = (count, Date().timeIntervalSinceReferenceDate)
        lock.unlock()
        return count
    }
}

@MainActor
public final class PaneViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate, NSSplitViewDelegate, NSMenuDelegate {
    // 网络卷防卡死快路径横幅（仅在当前目录位于 SMB/NFS/AFP/WebDAV 挂载卷时展开）
    private let networkFastPathBanner = NSView()
    private let networkFastPathLabel = NSTextField(labelWithString: "")
    private let networkFastPathToggleBtn = NSButton(title: "", target: nil, action: nil)
    private var networkFastPathBannerHeightConstraint: NSLayoutConstraint?
    private var currentNetworkMountPoint: String?
    // 远程服务器 / 压缩包内快捷操作条（展开高度 28pt，普通本地目录为 0）
    private let contextActionBanner = NSView()
    private let contextActionIcon = NSImageView()
    private let contextActionLabel = NSTextField(labelWithString: "")
    private let contextActionButtonsStack = NSStackView()
    private var contextActionBannerHeightConstraint: NSLayoutConstraint?
    public weak var delegate: PaneViewControllerDelegate?

    public struct RemotePaneContext: Sendable {
        public let bookmark: ServerBookmark
        public let provider: any RemoteVFSProvider
        public let currentPath: String
    }

    public private(set) var currentURL: URL
    public private(set) var currentArchiveContext: ArchiveVirtualPath?
    public private(set) var currentRemoteContext: RemotePaneContext?
    private var remoteItemsBySyntheticPath: [String: RemoteItem] = [:]
    private var seenCompletedRemoteUploadIDs: Set<UUID> = []
    private var remoteUploadRefreshWorkItem: DispatchWorkItem?
    private var historyBack: [URL] = []
    private var historyForward: [URL] = []
    /// 目录层级两指右滑回退母目录时记录刚退出的子目录栈，供左滑逐级回到子目录
    private var hierarchyDescendStack: [URL] = []

    private var allItems: [FileItem] = []
    private var displayedItems: [FileItem] = []
    private var renderedItemsSnapshot: [FileItem] = []
    private var renderedContextKey: String = ""
    private var renderedGroupedSectionSignature: [(title: String, itemIDs: [String])] = []
    private var pendingSelectionIDOverride: Set<String>? = nil
    private var groupedGridSections: [(title: String, items: [FileItem])] = []
    private var expandedGroupTitles: Set<String> = []
    private var collapsedGroupTitles: Set<String> = []
    private var activeColorTagFilter: String?

    private enum VirtualViewMode: Equatable {
        case none
        case recents
        case unifiedTrash
        case colorTag(String)
        case rating(minStars: Int, label: String)
        case ratingSet(Set<Int>)
    }
    private var virtualViewMode: VirtualViewMode = .none
    private var trashPermissionDeniedDirs: [URL] = []
    private var directoryLoadPermissionDenied: Bool = false
    private var currentDirectoryTimeMachineNote: String?
    private var isRebuildingTableColumns: Bool = false

    private var activeVisibleColumnIDs: [String] {
        if virtualViewMode == .none && currentArchiveContext == nil {
            return DirectoryColumnStore.shared.effectiveColumnIDs(for: currentURL.path, globalDefault: theme.visibleColumnIDs)
        }
        return DirectoryColumnStore.sanitizeColumnIDs(theme.visibleColumnIDs)
    }
    private var sortColumnID: String = "name"
    private var sortAscending: Bool = true
    public private(set) var viewMode: PaneViewMode = .list
    private var theme: ThemeConfig

    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    // Top bar controls (可编辑地址栏 + 快捷复制/粘贴直达路径，可自由折叠隐藏)
    private let topBar = NSView()
    private var topBarHeightConstraint: NSLayoutConstraint?
    private let backBtn = PrismNavHistoryButton()
    private let forwardBtn = PrismNavHistoryButton()
    private let upBtn = PrismNavHistoryButton()
    nonisolated(unsafe) private var gitAutoRefreshTimer: Timer?
    private var isRefreshingGitStatuses: Bool = false
    private var lastChildRepoDirtyCheckURL: URL?
    private var lastChildRepoDirtyCheckTime: Date = .distantPast
    private var lastChildRepoDirtyMap: [String: GitFileBadge] = [:]
    // 内核 VNODE 实时目录监听（外部新增/删除/重命名即时自动刷新）
    nonisolated(unsafe) private var dirWatcherSource: DispatchSourceFileSystemObject?
    nonisolated(unsafe) private var dirWatcherFD: Int32 = -1
    nonisolated(unsafe) private var dirWatcherDebounceWork: DispatchWorkItem?
    // 拖放悬停自动弹开文件夹（Spring-Loaded Folders）
    nonisolated(unsafe) private var springLoadTimer: Timer?
    private var springLoadTargetURL: URL?
    private var hoveredGridDropIndexPath: IndexPath?
    private var trackedDraggedGridItems: [GridDragVisibilityHelper.TrackedItem] = []
    private var gridDragSessionGeneration: UInt64 = 0
    private var isGridDragSessionActive: Bool = false
    private var hasPendingDirectoryReloadAfterDrag: Bool = false
    // 键盘直打快速定位缓冲（Type-Ahead）
    private var typeAheadBuffer: String = ""
    private var typeAheadLastTime: Date = .distantPast
    // 空目录 / 零匹配优雅占位视图
    private let emptyStateView = NSView()
    private let emptyStateIcon = NSImageView()
    private let emptyStateTitle = NSTextField(labelWithString: "")
    private let emptyStateSubtitle = NSTextField(labelWithString: "")
    private let emptyStateActionBtn = NSButton(title: "", target: nil, action: nil)
    private let pathField = PrismPathTextField()
    private var isEditingPathField: Bool = false
    private var isSubmittingPathField: Bool = false
    private let pathHistoryBtn = NSButton()
    private let copyPathBtn = NSButton()
    private let pasteGoBtn = NSButton()
    private let filterField = PrismInlineSearchField()
    private let inlineSpotlightService = SpotlightSearchService()
    private var inlineSearchGeneration: Int = 0
    private var inlineSearchRawQuery: String = ""
    private var inlineRenameField: PrismEditableTextField?
    private var inlineRenameTargetItem: FileItem?
    private var inlineRenameStartTime: TimeInterval = 0
    private var isActivatingInlineRename: Bool = false
    private var inlineRenameRefocusAttempts: Int = 0
    private var isCommittingInlineRename: Bool = false
    private let viewModeControl = NSSegmentedControl(labels: [L("列表", "List"), L("网格", "Grid"), L("分栏", "Columns"), L("画廊", "Gallery")], trackingMode: .selectOne, target: nil, action: nil)
    private let scriptsBtn = NSButton()
    private let sortBtn = NSButton()
    private let groupByKindBtn = PrismRightClickButton()
    private let columnsBtn = NSButton()

    // Bottom Clickable Breadcrumb Path Bar (不抢占焦点、无聚焦框)
    private let bottomPathContainer = NSView()
    private var bottomPathHeightConstraint: NSLayoutConstraint?
    private let pathControl = PrismNonFocusingPathControl()

    private enum NavigationTransition {
        case none
        case drillIn
        case drillOut
        case slideBack
        case slideForward
        case crossFade
    }

    // 1. List View
    private let tableScroll = PrismNavScrollView()
    private let tableView = PrismKeyTableView()

    // 2. Grid View (支持空格预览 + 双击打开 + 框选/Shift多选)
    private let gridScroll = PrismNavScrollView()
    private let collectionView = PrismKeyCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()
    private var gridPrefetchDebounceWork: DispatchWorkItem?
    private let stickyGridHeaderHost = NSView()
    private let stickyGridHeader = PrismGridSectionHeader(frame: .zero)
    private var stickyGridHeaderSectionIndex: Int = -1
    private var stickyGridHeaderSignature: String = ""
    private let gridScrollMaskLayer = CAGradientLayer()

    // 通用内容区与右侧预览侧边栏分栏（全视图模式均可按 ⇧⌘P 呼出/隐藏）
    private let contentWithPreviewSplit = PrismSplitView()
    private let contentAreaContainer = NSView()
    private var previewPaneUserOverride: Bool?
    public var isPreviewPaneVisible: Bool {
        if let override = previewPaneUserOverride { return override }
        return theme.showPreviewPane || viewMode == .column
    }
    public var previewPaneView: NSView { columnPreviewHost }

    // 3. Column View (多列级联分栏 Miller Columns) + 全视图通用右侧预览面板
    private let columnMillerScroll = NSScrollView()
    private let columnMillerStack = NSStackView()
    private var columnMillerAncestorViews: [PrismMillerAncestorColumnView] = []
    private var columnMillerGeneration: Int = 0
    private let columnTableScroll = PrismNavScrollView()
    private let columnTableView = PrismKeyTableView()
    private let columnPreviewHost = NSView()
    private let columnPreviewGlass = NSVisualEffectView()
    private let columnPreviewSplit = PrismSplitView()
    private let columnPreviewStage = NSView()
    private let columnPreviewView = PrismAspectFitPreviewView()
    private let columnPreviewScroll = NSScrollView()
    private let columnPreviewStack = NSStackView()
    private let columnPreviewTitle = NSTextField(wrappingLabelWithString: L("选择文件以预览详细信息", "Select a file to preview details"))
    private let columnPreviewBasicTitle = NSTextField(labelWithString: L("信息与权限", "Info & Permissions"))
    private let columnPreviewQuickHeader = NSTextField(labelWithString: L("快速标注（标签 · 星级）", "Quick Markup (Tags · Rating)"))
    private let columnPreviewCommentHeader = NSTextField(labelWithString: L("Spotlight 备注", "Spotlight Comments"))
    private var columnPreviewOpenBtn: NSButton?
    private var columnPreviewQLBtn: NSButton?
    private var columnPreviewInspectBtn: NSButton?
    private var columnPreviewCopyBtn: NSButton?
    private var columnPreviewTermBtn: NSButton?
    private var columnPreviewPDFStudioBtn: NSButton?
    private var columnPreviewCommentSaveBtn: NSButton?
    private let columnPreviewMeta = NSTextField(wrappingLabelWithString: "")
    private let columnPreviewBasicCard = NSView()
    private let columnPreviewBasicBody = NSTextField(wrappingLabelWithString: "")
    private let columnPreviewDeepCard = NSView()
    private let columnPreviewDeepTitle = NSTextField(labelWithString: "")
    private let columnPreviewDeepBody = NSTextField(wrappingLabelWithString: "")
    private let columnPreviewQuickCard = NSView()
    private let columnPreviewTagRow = NSStackView()
    private let columnPreviewStarRow = NSStackView()
    private var columnPreviewStarButtons: [NSButton] = []
    private let columnPreviewCommentCard = NSView()
    private let columnPreviewCommentScroll = NSScrollView()
    private let columnPreviewCommentTextView = NSTextView()
    private var columnPreviewCurrentURL: URL?
    private var columnPreviewMultiURLs: [URL] = []
    private var columnPreviewGeneration: Int = 0
    private var hasPositionedPreviewSplit: Bool = false
    private var hasPositionedColumnPreviewSplit: Bool = false
    nonisolated(unsafe) private var columnPreviewDebounceWork: DispatchWorkItem?
    nonisolated(unsafe) private var columnPreviewHeightSaveWork: DispatchWorkItem?

    // 4. Gallery View (画廊模式：上方可双指/滚轮缩放平移高清大图 + 下方横向缩略图胶片条)
    private let galleryRoot = NSView()
    private let galleryStageImage = PrismZoomableGalleryView()
    private let galleryStageCaption = NSTextField(labelWithString: "")
    private var galleryStageGeneration: Int = 0
    private var galleryStageTask: Task<Void, Never>?
    private let galleryStripScroll = NSScrollView()
    private let galleryStripCollection = PrismKeyCollectionView()
    private let galleryStripLayout = NSCollectionViewFlowLayout()

    private var loadGeneration: Int = 0
    private var columnsPopover: NSPopover?
    private var tagPickerSheet: TagColorPickerSheet?

    // 压缩包虚拟目录会话缓存（打开即后台全量解压并预加载所有图片缩略图到内存，离开或关闭标签页时释放）
    private var archiveSessionURL: URL?
    private var archiveSessionRoot: URL?
    private var archiveSessionCancelToken: ToolLocator.ProcessCancelToken?
    private var archiveSessionPreloadTask: Task<Void, Never>?
    private var archiveThumbnails: [String: NSImage] = [:]
    private var archiveThumbnailOrder: [String] = []
    private let archivePromiseDelegate = PrismArchiveFilePromiseDelegate()

    // 每目录滚动位置记忆（当前窗口/标签页存活期间持续记忆，切换目录或刷新后自动还原）
    private var savedScrollPositions: [String: NSPoint] = [:]
    private var hasCompletedInitialLoad: Bool = false
    private var shouldRestoreScrollOnReload: Bool = false
    private var pendingRevealPaths: Set<String> = []
    private var pendingRevealDirectory: URL? = nil
    private var pendingInlineRenameURL: URL? = nil

    public init(initialURL: URL, theme: ThemeConfig) {
        self.currentURL = initialURL
        self.theme = theme
        switch theme.defaultViewMode {
        case "grid": self.viewMode = .grid
        case "column": self.viewMode = .column
        case "gallery": self.viewMode = .gallery
        default: self.viewMode = .list
        }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func loadView() {
        let root = NSView()
        root.wantsLayer = true

        // 1. Top navigation & editable address bar
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        configureButton(backBtn, symbol: "chevron.left", tip: L("后退 (⌘[) · 长按或右键查看后退历史", "Back (⌘[) · Hold or right-click for history"), action: #selector(goBack))
        configureButton(forwardBtn, symbol: "chevron.right", tip: L("前进 (⌘]) · 长按或右键查看前进历史", "Forward (⌘]) · Hold or right-click for history"), action: #selector(goForward))
        configureButton(upBtn, symbol: "chevron.up", tip: L("上一级 (⌘↑) · 长按或右键选择上级目录", "Up (⌘↑) · Hold or right-click for parent folders"), action: #selector(goUp))
        backBtn.onShowMenu = { [weak self] btn in self?.showBackHistoryMenu(from: btn) }
        forwardBtn.onShowMenu = { [weak self] btn in self?.showForwardHistoryMenu(from: btn) }
        upBtn.onShowMenu = { [weak self] btn in self?.showParentChainMenu(from: btn) }
        configureButton(pathHistoryBtn, symbol: "clock.arrow.circlepath", tip: L("历史前往路径（最近 30 条 · 清空地址栏亦可自动展开）", "Recent Paths (Last 30 · Also opens when clearing path bar)"), action: #selector(showPathHistoryFromButton(_:)))
        configureButton(copyPathBtn, symbol: "doc.on.doc", tip: L("一键复制当前路径 (⌥⌘C)", "Copy Current Path (⌥⌘C)"), action: #selector(copyCurrentPathToClipboard))
        configureButton(pasteGoBtn, symbol: "arrow.right.doc.on.clipboard", tip: L("粘贴路径并直达 (⌥⌘G)", "Paste Path & Go (⌥⌘G)"), action: #selector(pastePathAndNavigate))
        configureButton(scriptsBtn, symbol: "play.square", tip: L("个人快捷脚本（在当前目录一键运行脚本库中的 Python/Shell/可执行脚本）", "Custom Scripts (Run Python/Shell/executable scripts in current folder)"), action: #selector(showCustomScriptsMenu(_:)))
        configureButton(sortBtn, symbol: "arrow.up.arrow.down", tip: L("排序方式（在分组、网格、列表、分栏与画廊视图下均可自由排序）", "Sort By (Works across grouped, grid, list, column, and gallery views)"), action: #selector(showSortOptionsMenu(_:)))
        configureButton(groupByKindBtn, symbol: "rectangle.3.group", tip: L("网格分组（左键开关 · 右键选择分组方式、组内排序与折叠展开策略）", "Grid Grouping (Click to toggle · Right-click for grouping & collapse options)"), action: #selector(toggleGroupByKind))
        groupByKindBtn.setButtonType(.pushOnPushOff)
        groupByKindBtn.state = theme.groupByKind ? .on : .off
        groupByKindBtn.onRightClick = { [weak self] btn in
            self?.showGroupingOptionsMenu(from: btn)
        }
        configureButton(columnsBtn, symbol: "slider.horizontal.3", tip: L("自定义属性列（可搜索）", "Customize Columns (Searchable)"), action: #selector(showColumnPicker))

        pathField.translatesAutoresizingMaskIntoConstraints = false
        pathField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        pathField.isBezeled = true
        pathField.bezelStyle = .roundedBezel
        pathField.placeholderString = L("输入或粘贴路径回车直达（⌘L 聚焦 · 空白/↓ 查看历史）", "Type or paste path and press Return (⌘L focus · Empty/↓ for history)")
        pathField.target = self
        pathField.action = #selector(pathFieldSubmitted)
        pathField.delegate = self
        pathField.onWillBeginEditing = { [weak self] in
            self?.beginEditingPathFieldIfNeeded()
        }

        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterField.delegate = self
        filterField.onRightClickScopeMenu = { [weak self] in self?.buildInlineSearchScopeMenu() }
        refreshInlineSearchScopeUI()

        viewModeControl.translatesAutoresizingMaskIntoConstraints = false
        viewModeControl.selectedSegment = viewMode.rawValue
        viewModeControl.target = self
        viewModeControl.action = #selector(viewModeChanged)

        for v in [backBtn, forwardBtn, upBtn, pathField, pathHistoryBtn, copyPathBtn, pasteGoBtn, filterField, viewModeControl, scriptsBtn, sortBtn, groupByKindBtn, columnsBtn] {
            topBar.addSubview(v)
        }

        // 2. Virtualized List TableView
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = true
        tableScroll.drawsBackground = false
        tableScroll.wantsLayer = true
        tableScroll.contentView.drawsBackground = false
        tableScroll.contentView.wantsLayer = true
        wireTrackpadSwipeHandlers(for: tableScroll)
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.rowHeight = effectiveListRowHeight()
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked)
        tableView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        tableView.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        tableView.registerForDraggedTypes([.fileURL])
        tableView.leftGutterWidth = 28
        wireKeyboardHandlers(for: tableView)
        tableView.menu = buildContextMenu()
        tableScroll.documentView = tableView

        // 3. Virtualized Grid CollectionView (支持空格预览 + 双击打开 + 加宽左侧安全留白取消选中与拖拽框选)
        gridScroll.translatesAutoresizingMaskIntoConstraints = false
        gridScroll.hasVerticalScroller = true
        gridScroll.drawsBackground = false
        gridScroll.wantsLayer = true
        gridScroll.contentView.drawsBackground = false
        gridScroll.contentView.wantsLayer = true
        wireTrackpadSwipeHandlers(for: gridScroll)
        let iconSz = CGFloat(theme.gridIconSize)
        let subtitleExtra = CGFloat(min(3, theme.gridSubtitleFields.count)) * 13.0
        flowLayout.itemSize = NSSize(width: iconSz, height: iconSz + 14 + subtitleExtra)
        flowLayout.minimumInteritemSpacing = 12
        flowLayout.minimumLineSpacing = 12
        flowLayout.sectionInset = NSEdgeInsets(top: 12, left: 34, bottom: 12, right: 14)
        flowLayout.sectionHeadersPinToVisibleBounds = false
        collectionView.wantsLayer = true
        collectionView.collectionViewLayout = flowLayout
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.menu = buildContextMenu()
        collectionView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        collectionView.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        collectionView.registerForDraggedTypes([.fileURL])
        collectionView.register(PrismGridItem.self, forItemWithIdentifier: PrismGridItem.identifier)
        collectionView.register(PrismGridSectionHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, withIdentifier: PrismGridSectionHeader.identifier)
        flowLayout.headerReferenceSize = theme.groupByKind ? NSSize(width: 0, height: 28) : .zero
        wireKeyboardHandlers(for: collectionView)
        collectionView.onArrowPressed = { [weak self] keyCode in
            self?.navigateGridByArrow(keyCode: keyCode, updatePreview: true)
        }
        gridScroll.documentView = collectionView
        gridScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGridScrollBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: gridScroll.contentView
        )

        // 4. Column View (分栏预览视图)
        setupColumnView()

        // 5. Gallery View (画廊视图)
        setupGalleryView()

        // 6. Bottom Clickable Path Bar (禁用聚焦框，点击即跳且不抢焦点)
        bottomPathContainer.translatesAutoresizingMaskIntoConstraints = false
        bottomPathContainer.wantsLayer = true
        bottomPathContainer.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.08).cgColor

        pathControl.translatesAutoresizingMaskIntoConstraints = false
        pathControl.pathStyle = .standard
        pathControl.isEditable = false
        pathControl.focusRingType = .none
        pathControl.backgroundColor = .clear
        pathControl.font = .systemFont(ofSize: 11.5)
        pathControl.pathPrivacyMode = theme.pathPrivacyMode
        pathControl.target = self
        pathControl.action = #selector(bottomPathItemClicked)
        pathControl.doubleAction = #selector(bottomPathItemDoubleClicked)
        pathControl.menu = buildBreadcrumbContextMenu()
        pathControl.onDropFiles = { [weak self] urls, destination, isMove in
            self?.performFileDrop(urls: urls, to: destination, move: isMove)
        }
        pathControl.onDragHoverStatus = { [weak self] hint in
            guard let self else { return }
            if let hint {
                self.delegate?.pane(self, didUpdateStatusText: hint)
            } else {
                self.updateStatusBar()
            }
        }
        bottomPathContainer.addSubview(pathControl)

        contentWithPreviewSplit.translatesAutoresizingMaskIntoConstraints = false
        contentWithPreviewSplit.isVertical = true
        contentWithPreviewSplit.dividerStyle = .thin
        contentWithPreviewSplit.delegate = self

        contentAreaContainer.translatesAutoresizingMaskIntoConstraints = false
        contentAreaContainer.addSubview(tableScroll)
        contentAreaContainer.addSubview(gridScroll)
        stickyGridHeaderHost.translatesAutoresizingMaskIntoConstraints = false
        stickyGridHeaderHost.wantsLayer = true
        stickyGridHeaderHost.layer?.backgroundColor = NSColor.clear.cgColor
        stickyGridHeaderHost.clipsToBounds = true
        stickyGridHeaderHost.isHidden = true
        stickyGridHeaderHost.addSubview(stickyGridHeader)
        gridScrollMaskLayer.colors = [NSColor.clear.cgColor, NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
        contentAreaContainer.addSubview(stickyGridHeaderHost)
        contentAreaContainer.addSubview(columnMillerScroll)
        contentAreaContainer.addSubview(galleryRoot)

        contentWithPreviewSplit.addArrangedSubview(contentAreaContainer)
        contentWithPreviewSplit.addArrangedSubview(columnPreviewHost)
        contentWithPreviewSplit.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        contentWithPreviewSplit.setHoldingPriority(.defaultHigh, forSubviewAt: 1)

        root.addSubview(contentWithPreviewSplit)
        root.addSubview(bottomPathContainer)

        let topH = topBar.heightAnchor.constraint(equalToConstant: theme.showTopAddressBar ? 32 : 0)
        topBarHeightConstraint = topH
        topBar.isHidden = !theme.showTopAddressBar

        let botH = bottomPathContainer.heightAnchor.constraint(equalToConstant: theme.showBottomPathBar ? 24 : 0)
        bottomPathHeightConstraint = botH
        bottomPathContainer.isHidden = !theme.showBottomPathBar

        configureNetworkFastPathBanner(in: root)
        let netBannerH = networkFastPathBanner.heightAnchor.constraint(equalToConstant: 0)
        networkFastPathBannerHeightConstraint = netBannerH

        configureContextActionBanner(in: root)
        let ctxBannerH = contextActionBanner.heightAnchor.constraint(equalToConstant: 0)
        contextActionBannerHeightConstraint = ctxBannerH

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            topH,

            networkFastPathBanner.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 2),
            networkFastPathBanner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            networkFastPathBanner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            netBannerH,

            contextActionBanner.topAnchor.constraint(equalTo: networkFastPathBanner.bottomAnchor, constant: 2),
            contextActionBanner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            contextActionBanner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            ctxBannerH,

            backBtn.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            backBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            forwardBtn.leadingAnchor.constraint(equalTo: backBtn.trailingAnchor, constant: 2),
            forwardBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            upBtn.leadingAnchor.constraint(equalTo: forwardBtn.trailingAnchor, constant: 2),
            upBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            pathField.leadingAnchor.constraint(equalTo: upBtn.trailingAnchor, constant: 6),
            pathField.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            pathHistoryBtn.leadingAnchor.constraint(equalTo: pathField.trailingAnchor, constant: 4),
            pathHistoryBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            copyPathBtn.leadingAnchor.constraint(equalTo: pathHistoryBtn.trailingAnchor, constant: 2),
            copyPathBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            pasteGoBtn.leadingAnchor.constraint(equalTo: copyPathBtn.trailingAnchor, constant: 2),
            pasteGoBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            filterField.leadingAnchor.constraint(equalTo: pasteGoBtn.trailingAnchor, constant: 6),
            filterField.widthAnchor.constraint(equalToConstant: 168),
            filterField.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            viewModeControl.leadingAnchor.constraint(equalTo: filterField.trailingAnchor, constant: 6),
            viewModeControl.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            scriptsBtn.leadingAnchor.constraint(equalTo: viewModeControl.trailingAnchor, constant: 4),
            scriptsBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            sortBtn.leadingAnchor.constraint(equalTo: scriptsBtn.trailingAnchor, constant: 2),
            sortBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            groupByKindBtn.leadingAnchor.constraint(equalTo: sortBtn.trailingAnchor, constant: 2),
            groupByKindBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            columnsBtn.leadingAnchor.constraint(equalTo: groupByKindBtn.trailingAnchor, constant: 2),
            columnsBtn.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            columnsBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            contentWithPreviewSplit.topAnchor.constraint(equalTo: contextActionBanner.bottomAnchor, constant: 2),
            contentWithPreviewSplit.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentWithPreviewSplit.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentWithPreviewSplit.bottomAnchor.constraint(equalTo: bottomPathContainer.topAnchor),

            tableScroll.topAnchor.constraint(equalTo: contentAreaContainer.topAnchor),
            tableScroll.leadingAnchor.constraint(equalTo: contentAreaContainer.leadingAnchor),
            tableScroll.trailingAnchor.constraint(equalTo: contentAreaContainer.trailingAnchor),
            tableScroll.bottomAnchor.constraint(equalTo: contentAreaContainer.bottomAnchor),

            gridScroll.topAnchor.constraint(equalTo: contentAreaContainer.topAnchor),
            gridScroll.leadingAnchor.constraint(equalTo: contentAreaContainer.leadingAnchor),
            gridScroll.trailingAnchor.constraint(equalTo: contentAreaContainer.trailingAnchor),
            gridScroll.bottomAnchor.constraint(equalTo: contentAreaContainer.bottomAnchor),

            stickyGridHeaderHost.topAnchor.constraint(equalTo: contentAreaContainer.topAnchor),
            stickyGridHeaderHost.leadingAnchor.constraint(equalTo: contentAreaContainer.leadingAnchor),
            stickyGridHeaderHost.trailingAnchor.constraint(equalTo: contentAreaContainer.trailingAnchor),
            stickyGridHeaderHost.heightAnchor.constraint(equalToConstant: 28),

            columnMillerScroll.topAnchor.constraint(equalTo: contentAreaContainer.topAnchor),
            columnMillerScroll.leadingAnchor.constraint(equalTo: contentAreaContainer.leadingAnchor),
            columnMillerScroll.trailingAnchor.constraint(equalTo: contentAreaContainer.trailingAnchor),
            columnMillerScroll.bottomAnchor.constraint(equalTo: contentAreaContainer.bottomAnchor),

            galleryRoot.topAnchor.constraint(equalTo: contentAreaContainer.topAnchor),
            galleryRoot.leadingAnchor.constraint(equalTo: contentAreaContainer.leadingAnchor),
            galleryRoot.trailingAnchor.constraint(equalTo: contentAreaContainer.trailingAnchor),
            galleryRoot.bottomAnchor.constraint(equalTo: contentAreaContainer.bottomAnchor),

            bottomPathContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomPathContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomPathContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            botH,

            pathControl.leadingAnchor.constraint(equalTo: bottomPathContainer.leadingAnchor, constant: 10),
            pathControl.trailingAnchor.constraint(equalTo: bottomPathContainer.trailingAnchor, constant: -10),
            pathControl.centerYAnchor.constraint(equalTo: bottomPathContainer.centerYAnchor)
        ])

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(rebuildContextMenus),
            name: CustomTagStore.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLocalizationChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRatingsChanged),
            name: FileRatingStore.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCleanupMarksChanged),
            name: JunkCleanerService.markedItemsDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRemoteTransferQueueChanged),
            name: RemoteTransferQueue.didChangeNotification,
            object: nil
        )

        setupEmptyStateOverlay(in: root)
        self.view = root
        rebuildTableColumns()
        applyActiveViewModeVisibility()
        navigate(to: currentURL, recordHistory: false)
        startGitAutoRefreshTimer()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        positionColumnSplitsIfNeeded()
        updatePinnedGridSectionHeaders()
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        refreshPreviewPaneAppearance()
    }

    private func positionColumnSplitsIfNeeded() {
        guard isPreviewPaneVisible else { return }
        if !hasPositionedPreviewSplit && contentWithPreviewSplit.bounds.width > 420 {
            hasPositionedPreviewSplit = true
            let desiredPreviewWidth: CGFloat = (viewMode == .column) ? min(440, max(310, contentWithPreviewSplit.bounds.width * 0.44)) : 310
            let dividerX = max(280, contentWithPreviewSplit.bounds.width - desiredPreviewWidth)
            contentWithPreviewSplit.setPosition(dividerX, ofDividerAt: 0)
        }
        if !hasPositionedColumnPreviewSplit && columnPreviewSplit.bounds.height > 200 {
            hasPositionedColumnPreviewSplit = true
            let maxH = max(140, columnPreviewSplit.bounds.height - 180)
            let targetH = min(maxH, max(160, CGFloat(theme.columnPreviewStageHeight)))
            columnPreviewSplit.setPosition(targetH, ofDividerAt: 0)
        }
    }

    public func setPreviewPaneVisible(_ visible: Bool) {
        previewPaneUserOverride = visible
        theme.showPreviewPane = visible
        columnPreviewHost.isHidden = !visible
        contentWithPreviewSplit.adjustSubviews()
        if visible {
            hasPositionedPreviewSplit = false
            positionColumnSplitsIfNeeded()
            refreshUniversalPreviewForCurrentSelection()
        } else {
            columnPreviewDebounceWork?.cancel()
            columnPreviewDebounceWork = nil
        }
    }

    private func refreshUniversalPreviewForCurrentSelection() {
        guard isPreviewPaneVisible else { return }
        let selected = selectedFileItems()
        if selected.count > 1 {
            updateColumnPreviewForMultipleSelection(selected)
        } else if let first = selected.first {
            columnPreviewMultiURLs = []
            updateColumnPreview(for: first)
        } else if currentArchiveContext == nil && virtualViewMode == .none {
            columnPreviewMultiURLs = []
            // 未选中任何项目时，直接预览当前所在文件夹本身的信息与内容概览
            let dirItem = FileItem.from(url: currentURL, includePosix: true, includeComment: true)
            updateColumnPreview(for: dirItem)
        } else if let fallback = displayedItems.first {
            columnPreviewMultiURLs = []
            updateColumnPreview(for: fallback)
        } else {
            columnPreviewMultiURLs = []
            columnPreviewDebounceWork?.cancel()
            columnPreviewView.setImage(nil, isIconFallback: true)
            columnPreviewTitle.stringValue = L("当前视图为空", "Current view is empty")
            columnPreviewMeta.stringValue = ""
            columnPreviewBasicBody.stringValue = ""
            columnPreviewDeepCard.isHidden = true
            columnPreviewQuickCard.isHidden = true
            columnPreviewCommentCard.isHidden = true
        }
    }

    deinit {
        let spot = inlineSpotlightService
        Task { @MainActor in spot.cancel() }
        stopDirectoryWatcher()
        springLoadTimer?.invalidate()
        springLoadTimer = nil
        gitAutoRefreshTimer?.invalidate()
        gitAutoRefreshTimer = nil
        columnPreviewDebounceWork?.cancel()
        columnPreviewDebounceWork = nil
        columnPreviewHeightSaveWork?.cancel()
        columnPreviewHeightSaveWork = nil
        gridPrefetchDebounceWork?.cancel()
        gridPrefetchDebounceWork = nil
        archiveSessionCancelToken?.cancel()
        archiveSessionPreloadTask?.cancel()
        if let root = archiveSessionRoot {
            DispatchQueue.global(qos: .utility).async {
                try? FileManager.default.removeItem(at: root)
            }
        }
        NotificationCenter.default.removeObserver(self)
    }

    private func setupColumnView() {
        columnMillerScroll.isHidden = true

        // 左侧横向滚动容器：多列级联分栏（祖先列 + 最右侧当前活动列）
        columnMillerScroll.translatesAutoresizingMaskIntoConstraints = false
        columnMillerScroll.drawsBackground = false
        columnMillerScroll.wantsLayer = true
        columnMillerScroll.contentView.drawsBackground = false
        columnMillerScroll.contentView.wantsLayer = true
        columnMillerScroll.hasHorizontalScroller = true
        columnMillerScroll.hasVerticalScroller = false
        columnMillerScroll.autohidesScrollers = true
        columnMillerScroll.borderType = .noBorder

        columnMillerStack.orientation = .horizontal
        columnMillerStack.alignment = .top
        columnMillerStack.spacing = 0
        columnMillerStack.translatesAutoresizingMaskIntoConstraints = false
        columnMillerScroll.documentView = columnMillerStack

        columnTableScroll.translatesAutoresizingMaskIntoConstraints = false
        columnTableScroll.hasVerticalScroller = true
        columnTableScroll.drawsBackground = false
        columnTableScroll.wantsLayer = true
        columnTableScroll.contentView.drawsBackground = false
        columnTableScroll.contentView.wantsLayer = true
        wireTrackpadSwipeHandlers(for: columnTableScroll)
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col_name"))
        col.title = L("名称", "Name")
        col.width = 250
        columnTableView.addTableColumn(col)
        columnTableView.headerView = nil
        columnTableView.backgroundColor = .clear
        columnTableView.allowsMultipleSelection = true
        columnTableView.rowHeight = 26
        columnTableView.dataSource = self
        columnTableView.delegate = self
        columnTableView.target = self
        columnTableView.doubleAction = #selector(tableDoubleClicked)
        columnTableView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        columnTableView.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        columnTableView.registerForDraggedTypes([.fileURL])
        wireKeyboardHandlers(for: columnTableView)
        columnTableView.onArrowLeft = { [weak self] in
            guard let self else { return }
            self.goUp()
            self.view.window?.makeFirstResponder(self.columnTableView)
        }
        columnTableView.onArrowRight = { [weak self] in
            guard let self else { return }
            let sel = self.selectedFileItems()
            if sel.count == 1, sel[0].isDirectory, !sel[0].isPackage, sel[0].archivePath == nil {
                self.navigate(to: sel[0].url)
                self.view.window?.makeFirstResponder(self.columnTableView)
            } else if sel.isEmpty, !self.displayedItems.isEmpty {
                self.columnTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                self.view.window?.makeFirstResponder(self.columnTableView)
            }
        }
        columnTableView.menu = buildContextMenu()
        columnTableScroll.documentView = columnTableView
        columnMillerStack.addArrangedSubview(columnTableScroll)

        columnPreviewHost.wantsLayer = true
        columnPreviewHost.isHidden = !isPreviewPaneVisible

        // Sequoia 风格磨砂侧栏底板（与自定义壁纸柔和融合，清晰易读）
        columnPreviewGlass.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewGlass.material = .sidebar
        columnPreviewGlass.blendingMode = .withinWindow
        columnPreviewGlass.state = .active
        columnPreviewGlass.alphaValue = 0.86
        columnPreviewHost.addSubview(columnPreviewGlass)

        // 右侧垂直分栏：上方为可拖拽锁定高度的圆角居中预览画框，下方为滚动属性检视区
        columnPreviewSplit.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewSplit.isVertical = false
        columnPreviewSplit.dividerStyle = .thin
        columnPreviewSplit.delegate = self
        columnPreviewHost.addSubview(columnPreviewSplit)

        columnPreviewStage.wantsLayer = true
        columnPreviewStage.layer?.backgroundColor = NSColor.clear.cgColor
        columnPreviewView.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewView.wantsLayer = true
        columnPreviewView.layer?.cornerRadius = 10
        columnPreviewView.layer?.masksToBounds = true
        columnPreviewView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.16).cgColor
        columnPreviewView.layer?.borderWidth = 0.75
        columnPreviewView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
        columnPreviewStage.addSubview(columnPreviewView)

        columnPreviewScroll.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewScroll.drawsBackground = false
        columnPreviewScroll.wantsLayer = true
        columnPreviewScroll.contentView.drawsBackground = false
        columnPreviewScroll.contentView.wantsLayer = true
        columnPreviewScroll.hasVerticalScroller = true
        columnPreviewScroll.autohidesScrollers = true

        let docView = NSView()
        docView.translatesAutoresizingMaskIntoConstraints = false

        columnPreviewStack.orientation = .vertical
        columnPreviewStack.alignment = .leading
        columnPreviewStack.spacing = 8
        columnPreviewStack.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(columnPreviewStack)
        columnPreviewScroll.documentView = docView

        columnPreviewTitle.font = .systemFont(ofSize: 14, weight: .semibold)
        columnPreviewTitle.textColor = .labelColor
        columnPreviewTitle.lineBreakMode = .byTruncatingMiddle
        columnPreviewTitle.maximumNumberOfLines = 2
        columnPreviewTitle.isSelectable = true

        columnPreviewMeta.font = .systemFont(ofSize: 11, weight: .medium)
        columnPreviewMeta.textColor = .secondaryLabelColor
        columnPreviewMeta.isSelectable = true

        // 快捷操作按钮条（打开 / 快速查看 / 详细属性 / 复制路径 / 终端）
        let openBtn = NSButton(title: L("打开", "Open"), target: self, action: #selector(columnPreviewOpenAction))
        let qlBtn = NSButton(title: L("预览", "Preview"), target: self, action: #selector(triggerQuickLook))
        let inspectBtn = NSButton(title: L("属性", "Info"), target: self, action: #selector(columnPreviewInspectAction))
        let copyBtn = NSButton(title: L("复制路径", "Copy Path"), target: self, action: #selector(columnPreviewCopyPathAction))
        let termBtn = NSButton(title: L("终端", "Terminal"), target: self, action: #selector(columnPreviewTerminalAction))
        columnPreviewOpenBtn = openBtn
        columnPreviewQLBtn = qlBtn
        columnPreviewInspectBtn = inspectBtn
        columnPreviewCopyBtn = copyBtn
        columnPreviewTermBtn = termBtn
        for b in [openBtn, qlBtn, inspectBtn, copyBtn, termBtn] {
            b.controlSize = .small
            b.bezelStyle = .rounded
        }
        let actionsRow = NSStackView(views: [openBtn, qlBtn, inspectBtn, copyBtn, termBtn])
        actionsRow.orientation = .horizontal
        actionsRow.spacing = 4

        let pdfStudioBtn = NSButton(title: L("在 PDF 工具中编辑 / 批注", "Edit / Annotate in PDF Studio"), target: self, action: #selector(columnPreviewOpenPDFStudioAction))
        pdfStudioBtn.controlSize = .small
        pdfStudioBtn.bezelStyle = .rounded
        pdfStudioBtn.image = NSImage(systemSymbolName: "doc.richtext", accessibilityDescription: nil)
        pdfStudioBtn.imagePosition = .imageLeading
        pdfStudioBtn.isHidden = true
        columnPreviewPDFStudioBtn = pdfStudioBtn

        // 基本信息卡片
        configureInspectorCard(columnPreviewBasicCard, titleLabel: columnPreviewBasicTitle, bodyLabel: columnPreviewBasicBody)
        // 深度媒体 / 图像 / 文本摘要卡片
        configureInspectorCard(columnPreviewDeepCard, titleLabel: columnPreviewDeepTitle, bodyLabel: columnPreviewDeepBody)
        columnPreviewDeepCard.isHidden = true

        // 快速标注卡片（置顶：颜色标签 + 1–5 星级评分）与底部独立 Spotlight 备注大编辑框
        setupColumnPreviewQuickCard()

        // 降低右侧预览区水平压缩阻力与紧贴优先级，杜绝切换文件时撑宽/挤压分栏并保持分界线可自由拖动
        for v: NSView in [columnPreviewView, columnPreviewTitle, columnPreviewMeta, columnPreviewBasicBody, columnPreviewDeepTitle, columnPreviewDeepBody, columnPreviewBasicCard, columnPreviewDeepCard, columnPreviewQuickCard, columnPreviewCommentCard, columnPreviewStack, actionsRow, pdfStudioBtn] {
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }

        columnPreviewStack.addArrangedSubview(columnPreviewTitle)
        columnPreviewStack.addArrangedSubview(columnPreviewMeta)
        columnPreviewStack.addArrangedSubview(actionsRow)
        columnPreviewStack.addArrangedSubview(pdfStudioBtn)
        columnPreviewStack.addArrangedSubview(columnPreviewQuickCard)
        columnPreviewStack.addArrangedSubview(columnPreviewBasicCard)
        columnPreviewStack.addArrangedSubview(columnPreviewDeepCard)
        columnPreviewStack.addArrangedSubview(columnPreviewCommentCard)

        columnPreviewSplit.addArrangedSubview(columnPreviewStage)
        columnPreviewSplit.addArrangedSubview(columnPreviewScroll)

        NSLayoutConstraint.activate([
            columnPreviewGlass.topAnchor.constraint(equalTo: columnPreviewHost.topAnchor),
            columnPreviewGlass.leadingAnchor.constraint(equalTo: columnPreviewHost.leadingAnchor),
            columnPreviewGlass.trailingAnchor.constraint(equalTo: columnPreviewHost.trailingAnchor),
            columnPreviewGlass.bottomAnchor.constraint(equalTo: columnPreviewHost.bottomAnchor),

            columnPreviewSplit.topAnchor.constraint(equalTo: columnPreviewHost.topAnchor),
            columnPreviewSplit.leadingAnchor.constraint(equalTo: columnPreviewHost.leadingAnchor),
            columnPreviewSplit.trailingAnchor.constraint(equalTo: columnPreviewHost.trailingAnchor),
            columnPreviewSplit.bottomAnchor.constraint(equalTo: columnPreviewHost.bottomAnchor),

            columnPreviewView.topAnchor.constraint(equalTo: columnPreviewStage.topAnchor, constant: 8),
            columnPreviewView.leadingAnchor.constraint(equalTo: columnPreviewStage.leadingAnchor, constant: 10),
            { let c = columnPreviewView.trailingAnchor.constraint(equalTo: columnPreviewStage.trailingAnchor, constant: -10); c.priority = .init(999); return c }(),
            { let c = columnPreviewView.bottomAnchor.constraint(equalTo: columnPreviewStage.bottomAnchor, constant: -8); c.priority = .init(999); return c }(),

            docView.topAnchor.constraint(equalTo: columnPreviewScroll.contentView.topAnchor),
            docView.leadingAnchor.constraint(equalTo: columnPreviewScroll.contentView.leadingAnchor),
            docView.trailingAnchor.constraint(equalTo: columnPreviewScroll.contentView.trailingAnchor),
            { let c = docView.widthAnchor.constraint(equalTo: columnPreviewScroll.widthAnchor); c.priority = .init(999); return c }(),

            columnPreviewStack.topAnchor.constraint(equalTo: docView.topAnchor, constant: 10),
            columnPreviewStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: 12),
            { let c = columnPreviewStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -12); c.priority = .init(999); return c }(),
            { let c = columnPreviewStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -14); c.priority = .init(999); return c }(),

            columnPreviewQuickCard.widthAnchor.constraint(equalTo: columnPreviewStack.widthAnchor),
            columnPreviewBasicCard.widthAnchor.constraint(equalTo: columnPreviewStack.widthAnchor),
            columnPreviewDeepCard.widthAnchor.constraint(equalTo: columnPreviewStack.widthAnchor),
            columnPreviewCommentCard.widthAnchor.constraint(equalTo: columnPreviewStack.widthAnchor)
        ])

        NSLayoutConstraint.activate([
            columnMillerStack.topAnchor.constraint(equalTo: columnMillerScroll.contentView.topAnchor),
            columnMillerStack.bottomAnchor.constraint(equalTo: columnMillerScroll.contentView.bottomAnchor),
            columnMillerStack.heightAnchor.constraint(equalTo: columnMillerScroll.heightAnchor),
            columnTableScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            columnTableScroll.heightAnchor.constraint(equalTo: columnMillerStack.heightAnchor)
        ])
        refreshPreviewPaneAppearance()
    }

    /// 统一右侧预览栏与 4 张检视卡片（快速标注 / 信息与权限 / 媒体参数 / Spotlight 备注）在明暗模式与主题下的外观，消除浅色模式色块割裂
    public func refreshSystemAppearance() {
        refreshPreviewPaneAppearance()
    }

    private func refreshPreviewPaneAppearance() {
        let effectiveIsDark: Bool
        if theme.palette.followsSystemAppearance {
            let app = (isViewLoaded ? view.window?.effectiveAppearance : nil) ?? NSApp.effectiveAppearance
            effectiveIsDark = (app.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        } else {
            effectiveIsDark = theme.palette.isDark
        }
        let isNative = theme.palette.isNativeSystem
        let targetAppearance = NSAppearance(named: effectiveIsDark ? .darkAqua : .aqua)
        columnPreviewHost.appearance = targetAppearance
        columnPreviewGlass.appearance = targetAppearance
        columnPreviewHost.wantsLayer = true

        let cardBorder = effectiveIsDark
            ? NSColor(calibratedWhite: 1.0, alpha: 0.11).cgColor
            : NSColor(calibratedWhite: 0.0, alpha: 0.10).cgColor

        if isNative {
            // 对齐 macOS 原生检查器视觉规范：浅色纯白、深色炭灰，使用极细分隔线
            let nativeSurface = effectiveIsDark
                ? NSColor(calibratedRed: 0.118, green: 0.118, blue: 0.118, alpha: 1.0)
                : NSColor.white
            columnPreviewHost.layer?.backgroundColor = nativeSurface.cgColor
            columnPreviewGlass.alphaValue = 0.0

            let hairlineColor = effectiveIsDark
                ? NSColor(calibratedWhite: 1.0, alpha: 0.12).cgColor
                : NSColor(calibratedWhite: 0.0, alpha: 0.09).cgColor

            let cards = [columnPreviewQuickCard, columnPreviewBasicCard, columnPreviewDeepCard, columnPreviewCommentCard]
            for (idx, card) in cards.enumerated() {
                card.wantsLayer = true
                card.layer?.cornerRadius = 0
                card.layer?.borderWidth = 0
                card.layer?.backgroundColor = NSColor.clear.cgColor
                card.layer?.borderColor = NSColor.clear.cgColor
                card.subviews.filter { $0.identifier?.rawValue == "prismNativeDivider" }.forEach { $0.removeFromSuperview() }
                if idx > 0 {
                    let div = NSView()
                    div.identifier = NSUserInterfaceItemIdentifier("prismNativeDivider")
                    div.translatesAutoresizingMaskIntoConstraints = false
                    div.wantsLayer = true
                    div.layer?.backgroundColor = hairlineColor
                    card.addSubview(div)
                    NSLayoutConstraint.activate([
                        div.topAnchor.constraint(equalTo: card.topAnchor),
                        div.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 4),
                        div.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -4),
                        div.heightAnchor.constraint(equalToConstant: 0.5)
                    ])
                }
            }

            columnPreviewCommentScroll.drawsBackground = true
            columnPreviewCommentScroll.backgroundColor = effectiveIsDark
                ? NSColor(calibratedWhite: 1.0, alpha: 0.05)
                : NSColor(calibratedWhite: 0.0, alpha: 0.03)
            columnPreviewCommentScroll.wantsLayer = true
            columnPreviewCommentScroll.layer?.borderColor = hairlineColor

            columnPreviewView.wantsLayer = true
            columnPreviewView.layer?.backgroundColor = NSColor.clear.cgColor
            columnPreviewView.layer?.borderWidth = 0
            columnPreviewView.layer?.borderColor = NSColor.clear.cgColor
        } else {
            columnPreviewHost.layer?.backgroundColor = NSColor.clear.cgColor
            columnPreviewGlass.alphaValue = effectiveIsDark ? 0.86 : 0.82

            let cardBg = effectiveIsDark
                ? NSColor(calibratedWhite: 1.0, alpha: 0.055).cgColor
                : NSColor(calibratedWhite: 0.0, alpha: 0.045).cgColor

            for card in [columnPreviewQuickCard, columnPreviewBasicCard, columnPreviewDeepCard, columnPreviewCommentCard] {
                card.subviews.filter { $0.identifier?.rawValue == "prismNativeDivider" }.forEach { $0.removeFromSuperview() }
                card.wantsLayer = true
                card.layer?.cornerRadius = 10
                card.layer?.borderWidth = 0.5
                card.layer?.backgroundColor = cardBg
                card.layer?.borderColor = cardBorder
            }

            columnPreviewCommentScroll.drawsBackground = true
            columnPreviewCommentScroll.backgroundColor = effectiveIsDark
                ? NSColor(calibratedWhite: 0.0, alpha: 0.24)
                : NSColor(calibratedWhite: 1.0, alpha: 0.65)
            columnPreviewCommentScroll.wantsLayer = true
            columnPreviewCommentScroll.layer?.borderColor = cardBorder

            columnPreviewView.wantsLayer = true
            columnPreviewView.layer?.backgroundColor = effectiveIsDark
                ? NSColor.black.withAlphaComponent(0.18).cgColor
                : NSColor.black.withAlphaComponent(0.06).cgColor
            columnPreviewView.layer?.borderWidth = 0.5
            columnPreviewView.layer?.borderColor = cardBorder
        }
    }

    // MARK: - NSSplitViewDelegate (Universal Preview Sidebar & Fixed Preview Stage Dividers)
    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if splitView === columnPreviewSplit {
            return 140
        }
        return 260
    }

    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if splitView === columnPreviewSplit {
            return max(140, splitView.bounds.height - 180)
        }
        return max(260, splitView.bounds.width - 260)
    }

    public func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        if splitView === columnPreviewSplit {
            return view === columnPreviewScroll
        }
        return view === contentAreaContainer
    }

    public func splitViewDidResizeSubviews(_ notification: Notification) {
        guard let splitView = notification.object as? NSSplitView, splitView === columnPreviewSplit else { return }
        guard hasPositionedColumnPreviewSplit, isPreviewPaneVisible else { return }
        let h = Double(columnPreviewStage.frame.height)
        guard h >= 140.0 && h <= 560.0, abs(h - theme.columnPreviewStageHeight) >= 1.0 else { return }
        theme.columnPreviewStageHeight = h
        columnPreviewHeightSaveWork?.cancel()
        let savedHeight = h
        let work = DispatchWorkItem { [weak self] in
            let updated = ThemeConfig.update { $0.columnPreviewStageHeight = savedHeight }
            self?.theme = updated
        }
        columnPreviewHeightSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func configureInspectorCard(_ card: NSView, title: String? = nil, titleLabel: NSTextField? = nil, bodyLabel: NSTextField) {
        card.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
        card.layer?.borderWidth = 0.5
        card.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor

        let hdr = titleLabel ?? NSTextField(labelWithString: title ?? "")
        if let title { hdr.stringValue = title }
        hdr.translatesAutoresizingMaskIntoConstraints = false
        hdr.font = .systemFont(ofSize: 11.5, weight: .semibold)
        hdr.textColor = .secondaryLabelColor
        card.addSubview(hdr)

        bodyLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        bodyLabel.textColor = .labelColor
        bodyLabel.isSelectable = true
        card.addSubview(bodyLabel)

        NSLayoutConstraint.activate([
            hdr.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            hdr.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            { let c = hdr.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12); c.priority = .init(999); return c }(),

            bodyLabel.topAnchor.constraint(equalTo: hdr.bottomAnchor, constant: 7),
            bodyLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            { let c = bodyLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12); c.priority = .init(999); return c }(),
            { let c = bodyLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -11); c.priority = .init(999); return c }()
        ])
    }

    private func setupGalleryView() {
        galleryRoot.translatesAutoresizingMaskIntoConstraints = false
        galleryRoot.isHidden = true

        galleryStageImage.translatesAutoresizingMaskIntoConstraints = false
        galleryStageImage.onContextMenuRequested = { [weak self] _ in
            guard let self else { return nil }
            self.view.window?.makeFirstResponder(self.galleryStripCollection)
            self.handleContextMenuSelectionUpdate()
            return self.galleryStripCollection.menu
        }
        galleryStageCaption.font = .systemFont(ofSize: 12, weight: .medium)
        galleryStageCaption.textColor = .secondaryLabelColor
        galleryStageCaption.alignment = .center
        galleryStageCaption.translatesAutoresizingMaskIntoConstraints = false

        galleryStripLayout.scrollDirection = .horizontal
        galleryStripLayout.itemSize = NSSize(width: 96, height: 108)
        galleryStripLayout.minimumInteritemSpacing = 8
        galleryStripLayout.minimumLineSpacing = 8
        galleryStripLayout.sectionInset = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        galleryStripCollection.collectionViewLayout = galleryStripLayout
        galleryStripCollection.backgroundColors = [.clear]
        galleryStripCollection.isSelectable = true
        galleryStripCollection.allowsMultipleSelection = true
        galleryStripCollection.dataSource = self
        galleryStripCollection.delegate = self
        galleryStripCollection.menu = buildContextMenu()
        galleryStripCollection.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        galleryStripCollection.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        galleryStripCollection.register(PrismGridItem.self, forItemWithIdentifier: PrismGridItem.identifier)
        wireKeyboardHandlers(for: galleryStripCollection)

        galleryStripScroll.translatesAutoresizingMaskIntoConstraints = false
        galleryStripScroll.hasHorizontalScroller = true
        galleryStripScroll.drawsBackground = false
        galleryStripScroll.wantsLayer = true
        galleryStripScroll.contentView.drawsBackground = false
        galleryStripScroll.contentView.wantsLayer = true
        galleryStripScroll.documentView = galleryStripCollection

        galleryRoot.addSubview(galleryStageImage)
        galleryRoot.addSubview(galleryStageCaption)
        galleryRoot.addSubview(galleryStripScroll)

        NSLayoutConstraint.activate([
            galleryStageImage.topAnchor.constraint(equalTo: galleryRoot.topAnchor, constant: 12),
            galleryStageImage.leadingAnchor.constraint(equalTo: galleryRoot.leadingAnchor, constant: 16),
            galleryStageImage.trailingAnchor.constraint(equalTo: galleryRoot.trailingAnchor, constant: -16),
            galleryStageImage.bottomAnchor.constraint(equalTo: galleryStageCaption.topAnchor, constant: -8),

            galleryStageCaption.leadingAnchor.constraint(equalTo: galleryRoot.leadingAnchor, constant: 16),
            galleryStageCaption.trailingAnchor.constraint(equalTo: galleryRoot.trailingAnchor, constant: -16),
            galleryStageCaption.bottomAnchor.constraint(equalTo: galleryStripScroll.topAnchor, constant: -6),
            galleryStageCaption.heightAnchor.constraint(equalToConstant: 20),

            galleryStripScroll.leadingAnchor.constraint(equalTo: galleryRoot.leadingAnchor),
            galleryStripScroll.trailingAnchor.constraint(equalTo: galleryRoot.trailingAnchor),
            galleryStripScroll.bottomAnchor.constraint(equalTo: galleryRoot.bottomAnchor),
            galleryStripScroll.heightAnchor.constraint(equalToConstant: 124)
        ])
    }

    private func handleReturnKeyPressed() {
        if theme.returnOpensFile {
            openSelectedItems()
            FeatureDiscoveryManager.shared.showIfNeeded(.returnKeyOpen, relativeTo: view, preferredEdge: .maxY)
        } else {
            renameSelectedItem()
        }
    }

    private func wireKeyboardHandlers(for tv: PrismKeyTableView) {
        tv.onSpacePressed = { [weak self] in self?.triggerQuickLook() }
        tv.onReturnPressed = { [weak self] in self?.handleReturnKeyPressed() }
        tv.onRenamePressed = { [weak self] in self?.renameSelectedItem() }
        tv.onDeletePressed = { [weak self] in self?.trashSelectedItems() }
        tv.onPermanentDeletePressed = { [weak self] in self?.permanentlyDeleteSelectedItems() }
        tv.onTypeAheadChar = { [weak self] ch in self?.handleTypeAheadCharacter(ch) }
        tv.onSlashPressed = { [weak self] in self?.focusFilter() }
        tv.onCmdUp = { [weak self] in self?.goUp() }
        tv.onCmdDown = { [weak self] in self?.openSelectedItems() }
        tv.onCmdLeft = { [weak self] in self?.goBack() }
        tv.onCmdRight = { [weak self] in self?.goForward() }
        tv.onF5CopyToOtherPane = { [weak self] in self?.transferSelectedToOtherPane(move: false) }
        tv.onF6MoveToOtherPane = { [weak self] in self?.transferSelectedToOtherPane(move: true) }
        tv.onF7NewFolder = { [weak self] in self?.createNewFolder() }
        tv.onF8Trash = { [weak self] in self?.trashSelectedItems() }
        tv.onContextSelectionChanged = { [weak self] in self?.handleContextMenuSelectionUpdate() }
        tv.onSpacedSecondClickRename = { [weak self] in self?.renameSelectedItem() }
        tv.isInlineRenaming = { [weak self] in self?.inlineRenameField != nil }
        tv.onCmdDoubleClickRow = { [weak self] row in self?.openItemInNewTabIfFolder(at: row) }
        tv.onSelectedServiceURLs = { [weak self] in
            self?.selectedFileItems().filter { $0.archivePath == nil }.map(\.url) ?? []
        }
    }

    private func wireKeyboardHandlers(for cv: PrismKeyCollectionView) {
        cv.onSpacePressed = { [weak self] in self?.triggerQuickLook() }
        cv.onReturnPressed = { [weak self] in self?.handleReturnKeyPressed() }
        cv.onRenamePressed = { [weak self] in self?.renameSelectedItem() }
        cv.onDeletePressed = { [weak self] in self?.trashSelectedItems() }
        cv.onPermanentDeletePressed = { [weak self] in self?.permanentlyDeleteSelectedItems() }
        cv.onTypeAheadChar = { [weak self] ch in self?.handleTypeAheadCharacter(ch) }
        cv.onSlashPressed = { [weak self] in self?.focusFilter() }
        cv.onCmdUp = { [weak self] in self?.goUp() }
        cv.onCmdDown = { [weak self] in self?.openSelectedItems() }
        cv.onCmdLeft = { [weak self] in self?.goBack() }
        cv.onCmdRight = { [weak self] in self?.goForward() }
        cv.onF5CopyToOtherPane = { [weak self] in self?.transferSelectedToOtherPane(move: false) }
        cv.onF6MoveToOtherPane = { [weak self] in self?.transferSelectedToOtherPane(move: true) }
        cv.onF7NewFolder = { [weak self] in self?.createNewFolder() }
        cv.onF8Trash = { [weak self] in self?.trashSelectedItems() }
        cv.onContextSelectionChanged = { [weak self] in self?.handleContextMenuSelectionUpdate() }
        cv.onSelectedServiceURLs = { [weak self] in
            self?.selectedFileItems().filter { $0.archivePath == nil }.map(\.url) ?? []
        }
        cv.onDraggingExited = { [weak self] in
            self?.setGridDropTargetHighlight(nil)
            self?.cancelSpringLoad()
        }
        if cv === self.collectionView {
            cv.onValidateGridDrop = { [weak self] info in
                self?.validateDirectGridDrop(info) ?? []
            }
            cv.onPerformGridDrop = { [weak self] info in
                self?.performDirectGridDrop(info) ?? false
            }
        }
    }

    private func handleContextMenuSelectionUpdate() {
        delegate?.paneDidBecomeActive(self)
        updateStatusBar()
        let selected = selectedFileItems()
        if viewMode == .column, let first = selected.first {
            updateColumnPreview(for: first)
        } else if viewMode == .gallery, let first = selected.first {
            updateGalleryStage(for: first)
        }
        UltraPreviewCoordinator.shared.updateSelection(for: selected)
    }

    private func configureButton(_ btn: NSButton, symbol: String, tip: String, action: Selector) {
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.bezelStyle = .texturedRounded
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        btn.toolTip = tip
        btn.target = self
        btn.action = action
    }

    private func effectiveListRowHeight() -> CGFloat {
        max(CGFloat(theme.rowHeight), CGFloat(theme.listIconSize) + 8)
    }

    @objc public func toggleGroupByKind() {
        let nextGroup = !theme.groupByKind
        theme = ThemeConfig.update { $0.groupByKind = nextGroup }
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        groupByKindBtn.state = theme.groupByKind ? .on : .off
        flowLayout.headerReferenceSize = theme.groupByKind ? NSSize(width: 0, height: 28) : .zero
        applyFilterAndSort()
        delegate?.pane(self, didUpdateStatusText: theme.groupByKind ? L("已开启网格分组：\(theme.gridGroupMode.localizedName)", "Grid grouping enabled: \(theme.gridGroupMode.localizedName)") : L("已关闭网格分组", "Grid grouping disabled"))
    }

    // MARK: - 个人快捷脚本库一键调用（在当前目录直接唤起内置交互终端执行）
    @objc private func showCustomScriptsMenu(_ sender: NSButton) {
        let menu = NSMenu(title: L("个人快捷脚本", "Custom Scripts"))
        let dirPath = theme.customScriptsDirectoryPath
        let scripts = CustomScriptsService.discoverScripts(in: dirPath)

        if let dirPath, !dirPath.isEmpty {
            let header = NSMenuItem(title: L("脚本目录：\((dirPath as NSString).abbreviatingWithTildeInPath)（\(scripts.count) 个）", "Scripts Folder: \((dirPath as NSString).abbreviatingWithTildeInPath) (\(scripts.count))"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            if scripts.isEmpty {
                let empty = NSMenuItem(title: L("该目录下暂无可执行脚本 (.py / .sh / exec)", "No executable scripts (.py / .sh / exec) in this folder"), action: nil, keyEquivalent: "")
                empty.isEnabled = false
                menu.addItem(empty)
            } else {
                for entry in scripts.prefix(40) {
                    let item = NSMenuItem(title: "\(entry.name)  [\(entry.kindLabel)]", action: #selector(ctxRunCustomScript(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = entry.url
                    let icon = NSWorkspace.shared.icon(forFile: entry.url.path)
                    icon.size = NSSize(width: 16, height: 16)
                    item.image = icon
                    menu.addItem(item)
                }
            }
            menu.addItem(.separator())
            let openDir = NSMenuItem(title: L("打开脚本目录", "Open Scripts Folder"), action: #selector(ctxOpenCustomScriptsFolder), keyEquivalent: "")
            openDir.target = self
            menu.addItem(openDir)
        } else {
            let hint = NSMenuItem(title: L("尚未设置个人快捷脚本目录", "Custom scripts folder not set"), action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
            if let suggested = CustomScriptsService.suggestedDefaultDirectory() {
                let quickBind = NSMenuItem(title: L("一键绑定 ~/.local/bin（检测到可用目录）", "Bind ~/.local/bin (Detected)"), action: #selector(ctxBindSuggestedScriptsFolder), keyEquivalent: "")
                quickBind.target = self
                quickBind.representedObject = suggested.path
                menu.addItem(quickBind)
            }
        }

        let chooseItem = NSMenuItem(title: dirPath == nil ? L("选择个人脚本目录…", "Choose Scripts Folder…") : L("更改脚本目录…", "Change Scripts Folder…"), action: #selector(ctxChooseCustomScriptsFolder), keyEquivalent: "")
        chooseItem.target = self
        menu.addItem(chooseItem)

        menu.addItem(.separator())
        let openTerm = NSMenuItem(title: L("在内置终端打开当前目录", "Open Current Folder in Built-in Terminal"), action: #selector(ctxOpenBuiltInTerminalHere), keyEquivalent: "")
        openTerm.target = self
        menu.addItem(openTerm)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func ctxRunCustomScript(_ sender: NSMenuItem) {
        guard let scriptURL = sender.representedObject as? URL else { return }
        delegate?.pane(self, didRequestRunScript: scriptURL, in: currentURL)
    }

    @objc private func ctxOpenBuiltInTerminalHere() {
        delegate?.pane(self, didRequestOpenTerminalIn: currentURL)
    }

    @objc private func ctxOpenCustomScriptsFolder() {
        guard let raw = theme.customScriptsDirectoryPath, !raw.isEmpty else { return }
        let expanded = (raw as NSString).expandingTildeInPath
        navigate(to: URL(fileURLWithPath: expanded, isDirectory: true))
    }

    @objc private func ctxBindSuggestedScriptsFolder() {
        if let suggested = CustomScriptsService.suggestedDefaultDirectory() {
            theme = ThemeConfig.update { $0.customScriptsDirectoryPath = suggested.path }
            delegate?.pane(self, didUpdateStatusText: L("已绑定个人快捷脚本目录：~/.local/bin", "Bound custom scripts folder: ~/.local/bin"))
        }
    }

    @objc private func ctxChooseCustomScriptsFolder() {
        let panel = NSOpenPanel()
        panel.title = L("选择个人快捷脚本目录", "Choose Custom Scripts Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if let suggested = CustomScriptsService.suggestedDefaultDirectory() {
            panel.directoryURL = suggested
        }
        if panel.runModal() == .OK, let url = panel.url {
            theme = ThemeConfig.update { $0.customScriptsDirectoryPath = url.path }
            delegate?.pane(self, didUpdateStatusText: L("已设置个人快捷脚本目录：\(url.lastPathComponent)", "Set custom scripts folder: \(url.lastPathComponent)"))
        }
    }

    // MARK: - 多列级联分栏（Miller Columns）祖先列构建
    private func rebuildMillerAncestorColumns() {
        guard viewMode == .column else { return }
        columnMillerGeneration += 1
        let gen = columnMillerGeneration

        // 清理旧祖先列，保留最右侧当前活动列 columnTableScroll
        for v in columnMillerAncestorViews {
            columnMillerStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        columnMillerAncestorViews.removeAll()

        guard currentArchiveContext == nil, case .none = virtualViewMode else { return }

        // 计算锚点（个人主目录、外置卷根目录或系统根）与最多 3 级祖先目录链
        let stdCur = currentURL.standardizedFileURL
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        var chain: [(dir: URL, selectedChildPath: String)] = []
        var cursor = stdCur
        for _ in 0..<3 {
            let parent = cursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == cursor.path { break }
            chain.insert((dir: parent, selectedChildPath: cursor.path), at: 0)
            if parent.path == homePath || parent.path == "/Volumes" || parent.path == "/" {
                break
            }
            cursor = parent
        }
        guard !chain.isEmpty else { return }

        let showHidden = theme.showHiddenFiles
        let sortCol = sortColumnID
        let sortAsc = sortAscending
        let foldersFirst = theme.foldersFirst

        for pair in chain {
            let colView = PrismMillerAncestorColumnView(directoryURL: pair.dir, selectedChildPath: pair.selectedChildPath)
            colView.showcasePrivacyMode = theme.showcasePrivacyMode
            colView.onSelectItem = { [weak self] clicked in
                guard let self else { return }
                if clicked.isDirectory && !clicked.isPackage {
                    self.navigate(to: clicked.url)
                } else {
                    self.reveal(urls: [clicked.url], in: pair.dir)
                }
                self.view.window?.makeFirstResponder(self.columnTableView)
            }
            colView.onArrowLeft = { [weak self] in
                guard let self else { return }
                self.goUp()
                self.view.window?.makeFirstResponder(self.columnTableView)
            }
            colView.onArrowRight = { [weak self] in
                guard let self else { return }
                self.view.window?.makeFirstResponder(self.columnTableView)
                if self.columnTableView.selectedRow < 0, !self.displayedItems.isEmpty {
                    self.columnTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                }
            }
            let insertIdx = max(0, columnMillerStack.arrangedSubviews.count - 1)
            columnMillerStack.insertArrangedSubview(colView, at: insertIdx)
            NSLayoutConstraint.activate([
                colView.widthAnchor.constraint(equalToConstant: 215),
                colView.heightAnchor.constraint(equalTo: columnMillerStack.heightAnchor)
            ])
            columnMillerAncestorViews.append(colView)

            let targetDir = pair.dir
            let highlightPath = pair.selectedChildPath
            Task { @MainActor [weak self, weak colView] in
                let loaded: [FileItem] = await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    let opts: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
                    let urls = (try? fm.contentsOfDirectory(at: targetDir, includingPropertiesForKeys: Array(FileItem.resourceKeys), options: opts)) ?? []
                    var slice = Array(urls.prefix(400))
                    // 超过 400 项时强制保留当前祖先高亮目录，避免丢失选中路径
                    if urls.count > 400,
                       !slice.contains(where: { $0.standardizedFileURL.path == highlightPath }),
                       let hit = urls.first(where: { $0.standardizedFileURL.path == highlightPath }) {
                        slice.append(hit)
                    }
                    var items = slice.map { FileItem.from(url: $0, includePosix: false) }
                    items.sort { ColumnDefinition.compare($0, $1, by: sortCol, ascending: sortAsc, foldersFirst: foldersFirst) }
                    return items
                }.value
                guard let self, self.columnMillerGeneration == gen, let colView else { return }
                colView.update(items: loaded, selectedChildPath: highlightPath)
            }
        }

        // 自动横向滚动到最右侧当前活动列，并确保焦点稳定在当前活动列以支持连续左右方向键导航
        DispatchQueue.main.async { [weak self] in
            guard let self, self.columnMillerGeneration == gen else { return }
            self.columnMillerStack.layoutSubtreeIfNeeded()
            let maxX = max(0, self.columnMillerStack.frame.width - self.columnMillerScroll.contentView.bounds.width)
            self.columnMillerScroll.contentView.scroll(to: NSPoint(x: maxX, y: 0))
            self.columnMillerScroll.reflectScrolledClipView(self.columnMillerScroll.contentView)
            if self.inlineRenameField == nil,
               (self.view.window?.firstResponder as? NSTextView) == nil,
               self.view.window?.firstResponder !== self.columnTableView {
                self.view.window?.makeFirstResponder(self.columnTableView)
            }
        }
    }

    @objc private func showSortOptionsMenu(_ sender: NSButton) {
        let menu = buildSortSubmenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    private func buildSortSubmenu() -> NSMenu {
        let menu = NSMenu(title: L10n("ctx.sortBy", "排序方式"))
        let fields: [(String, String)] = [
            (L("名称", "Name"), "name"),
            (L("修改日期", "Date Modified"), "dateModified"),
            (L("创建日期", "Date Created"), "dateCreated"),
            (L("添加日期", "Date Added"), "dateAdded"),
            (L("大小", "Size"), "size"),
            (L("种类", "Kind"), "kind"),
            (L("星级评分", "Rating"), "rating")
        ]
        for (title, colID) in fields {
            let item = NSMenuItem(title: title, action: #selector(ctxSetSortColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = colID
            item.state = (sortColumnID == colID) ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let ascItem = NSMenuItem(title: L("升序（A → Z / 旧 → 新 / 小 → 大）", "Ascending (A → Z / Oldest / Smallest)"), action: #selector(ctxSetSortDirection(_:)), keyEquivalent: "")
        ascItem.target = self
        ascItem.tag = 1
        ascItem.state = sortAscending ? .on : .off
        menu.addItem(ascItem)

        let descItem = NSMenuItem(title: L("降序（Z → A / 新 → 旧 / 大 → 小）", "Descending (Z → A / Newest / Largest)"), action: #selector(ctxSetSortDirection(_:)), keyEquivalent: "")
        descItem.target = self
        descItem.tag = 0
        descItem.state = sortAscending ? .off : .on
        menu.addItem(descItem)

        menu.addItem(.separator())
        let foldersTopItem = NSMenuItem(title: L("文件夹始终置顶", "Keep Folders on Top"), action: #selector(ctxToggleFoldersFirst), keyEquivalent: "")
        foldersTopItem.target = self
        foldersTopItem.state = theme.foldersFirst ? .on : .off
        menu.addItem(foldersTopItem)
        return menu
    }

    @objc private func ctxSetSortColumn(_ sender: NSMenuItem) {
        guard let colID = sender.representedObject as? String else { return }
        if sortColumnID == colID {
            sortAscending.toggle()
        } else {
            sortColumnID = colID
            // 日期、大小与星级默认降序（最新/最大/高星在前），名称与种类默认升序
            sortAscending = (colID == "name" || colID == "kind")
        }
        if currentArchiveContext == nil && virtualViewMode == .none {
            theme.setSortPreference(DirectorySortPreference(columnID: sortColumnID, ascending: sortAscending), for: currentURL.path, persist: true)
        }
        tableView.sortDescriptors = [NSSortDescriptor(key: sortColumnID, ascending: sortAscending)]
        applyFilterAndSort()
        let dirText = sortAscending ? L("升序", "ascending") : L("降序", "descending")
        delegate?.pane(self, didUpdateStatusText: L("已按「\(sender.title)」\(dirText)排序（已为当前目录记忆）", "Sorted by \(sender.title) (\(dirText), remembered for folder)"))
    }

    @objc private func ctxSetSortDirection(_ sender: NSMenuItem) {
        sortAscending = (sender.tag == 1)
        if currentArchiveContext == nil && virtualViewMode == .none {
            theme.setSortPreference(DirectorySortPreference(columnID: sortColumnID, ascending: sortAscending), for: currentURL.path, persist: true)
        }
        tableView.sortDescriptors = [NSSortDescriptor(key: sortColumnID, ascending: sortAscending)]
        applyFilterAndSort()
        delegate?.pane(self, didUpdateStatusText: sortAscending ? L("已切换为升序排序（已为当前目录记忆）", "Switched to ascending sort (remembered)") : L("已切换为降序排序（已为当前目录记忆）", "Switched to descending sort (remembered)"))
    }

    @objc private func ctxToggleFoldersFirst() {
        let nextFoldersFirst = !theme.foldersFirst
        theme = ThemeConfig.update { $0.foldersFirst = nextFoldersFirst }
        applyFilterAndSort()
        delegate?.pane(self, didUpdateStatusText: theme.foldersFirst ? L("已开启文件夹置顶", "Folders on top enabled") : L("已关闭文件夹置顶", "Folders on top disabled"))
    }

    private func buildGroupingSubmenu() -> NSMenu {
        let menu = NSMenu(title: L10n("ctx.groupBy", "分组方式"))

        let modeHeader = NSMenuItem(title: L("分组方式", "Group By"), action: nil, keyEquivalent: "")
        modeHeader.isEnabled = false
        menu.addItem(modeHeader)

        let disableItem = NSMenuItem(title: L("不分组", "None"), action: #selector(ctxDisableGridGrouping), keyEquivalent: "")
        disableItem.target = self
        disableItem.state = theme.groupByKind ? .off : .on
        menu.addItem(disableItem)

        for mode in GridGroupByMode.allCases {
            let item = NSMenuItem(title: mode.localizedName, action: #selector(ctxSetGridGroupMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (theme.groupByKind && theme.gridGroupCustomColumnID == nil && theme.gridGroupMode == mode) ? .on : .off
            menu.addItem(item)
        }

        let activeCustomTitle: String? = theme.gridGroupCustomColumnID.flatMap { cid in
            ColumnDefinition.allColumns.first(where: { $0.id == cid })?.title
        }
        let otherGroupTitle = (theme.groupByKind && activeCustomTitle != nil)
            ? L("按其他属性分组（\(activeCustomTitle!)）", "Group by Other Attribute (\(activeCustomTitle!))")
            : L("按其他属性分组", "Group by Other Attribute")
        let otherGroupItem = NSMenuItem(title: otherGroupTitle, action: nil, keyEquivalent: "")
        otherGroupItem.state = (theme.groupByKind && theme.gridGroupCustomColumnID != nil) ? .on : .off
        let otherSubmenu = NSMenu(title: L("按其他属性分组", "Group by Other Attribute"))
        let extraCols = ColumnDefinition.extraGroupableColumns
        var lastCategory: ColumnCategory?
        for col in extraCols {
            if lastCategory != col.category {
                if lastCategory != nil { otherSubmenu.addItem(.separator()) }
                let catHeader = NSMenuItem(title: col.category.localizedName, action: nil, keyEquivalent: "")
                catHeader.isEnabled = false
                otherSubmenu.addItem(catHeader)
                lastCategory = col.category
            }
            let subItem = NSMenuItem(title: L("按\(col.title)", "By \(col.title)"), action: #selector(ctxSetGridGroupCustomColumn(_:)), keyEquivalent: "")
            subItem.target = self
            subItem.representedObject = col.id
            subItem.state = (theme.groupByKind && theme.gridGroupCustomColumnID == col.id) ? .on : .off
            otherSubmenu.addItem(subItem)
        }
        otherGroupItem.submenu = otherSubmenu
        menu.addItem(otherGroupItem)

        menu.addItem(.separator())
        let sortSubItem = NSMenuItem(title: L("组内排序方式", "Sort Within Groups"), action: nil, keyEquivalent: "")
        sortSubItem.submenu = buildSortSubmenu()
        menu.addItem(sortSubItem)

        menu.addItem(.separator())
        let displayHeader = NSMenuItem(title: L("分组展开方式", "Group Expansion"), action: nil, keyEquivalent: "")
        displayHeader.isEnabled = false
        menu.addItem(displayHeader)

        let collapseItem = NSMenuItem(title: L("精简预览（每组默认显示前 \(theme.gridGroupPreviewLimit) 项，点击「显示全部」展开）", "Compact Preview (First \(theme.gridGroupPreviewLimit) items per group)"), action: #selector(ctxSetGridCollapsePreview(_:)), keyEquivalent: "")
        collapseItem.target = self
        collapseItem.representedObject = true
        collapseItem.state = theme.gridGroupCollapsePreview ? .on : .off
        menu.addItem(collapseItem)

        let expandAllDefaultItem = NSMenuItem(title: L("全部默认展开", "Expand All by Default"), action: #selector(ctxSetGridCollapsePreview(_:)), keyEquivalent: "")
        expandAllDefaultItem.target = self
        expandAllDefaultItem.representedObject = false
        expandAllDefaultItem.state = theme.gridGroupCollapsePreview ? .off : .on
        menu.addItem(expandAllDefaultItem)

        let limitSubItem = NSMenuItem(title: L("精简预览每组显示数量（当前 \(theme.gridGroupPreviewLimit) 项）", "Compact Preview Limit (\(theme.gridGroupPreviewLimit) items)"), action: nil, keyEquivalent: "")
        let limitSubMenu = NSMenu(title: L("精简预览每组数量", "Compact Preview Limit"))
        for count in [6, 8, 12, 16] {
            let opt = NSMenuItem(title: L("每组前 \(count) 项", "First \(count) per group"), action: #selector(ctxSetGridPreviewLimit(_:)), keyEquivalent: "")
            opt.target = self
            opt.tag = count
            opt.state = (theme.gridGroupPreviewLimit == count) ? .on : .off
            limitSubMenu.addItem(opt)
        }
        limitSubItem.submenu = limitSubMenu
        menu.addItem(limitSubItem)

        if theme.groupByKind {
            menu.addItem(.separator())
            let expandNow = NSMenuItem(title: L("立即展开当前目录全部分组", "Expand All Groups Now"), action: #selector(ctxExpandAllGridGroups), keyEquivalent: "")
            expandNow.target = self
            menu.addItem(expandNow)

            let collapseNow = NSMenuItem(title: L("立即收起为精简预览", "Collapse to Compact Preview"), action: #selector(ctxCollapseAllGridGroups), keyEquivalent: "")
            collapseNow.target = self
            menu.addItem(collapseNow)
        }

        menu.addItem(.separator())
        let separateCapturesItem = NSMenuItem(title: L("单独分组「截屏」与「录屏」", "Separate Screenshots & Screen Recordings"), action: #selector(ctxToggleSeparateCaptures), keyEquivalent: "")
        separateCapturesItem.target = self
        separateCapturesItem.state = theme.separateScreenshotsAndRecordings ? .on : .off
        menu.addItem(separateCapturesItem)

        return menu
    }

    private func showGroupingOptionsMenu(from anchor: NSView) {
        let menu = buildGroupingSubmenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }

    @objc private func ctxDisableGridGrouping() {
        theme = ThemeConfig.update {
            $0.groupByKind = false
            $0.gridGroupCustomColumnID = nil
        }
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        groupByKindBtn.state = .off
        flowLayout.headerReferenceSize = .zero
        applyFilterAndSort()
        delegate?.pane(self, didUpdateStatusText: L("已关闭分组", "Grouping disabled"))
    }

    @objc private func ctxSetGridGroupMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = GridGroupByMode(rawValue: raw) else { return }
        theme = ThemeConfig.update {
            $0.groupByKind = true
            $0.gridGroupMode = mode
            $0.gridGroupCustomColumnID = nil
        }
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        groupByKindBtn.state = .on
        flowLayout.headerReferenceSize = NSSize(width: 0, height: 28)
        applyFilterAndSort()
        delegate?.pane(self, didUpdateStatusText: L("分组方式已切换：\(mode.localizedName)", "Grouping switched to: \(mode.localizedName)"))
    }

    @objc private func ctxSetGridGroupCustomColumn(_ sender: NSMenuItem) {
        guard let colID = sender.representedObject as? String else { return }
        let colTitle = ColumnDefinition.allColumns.first(where: { $0.id == colID })?.title ?? colID
        theme = ThemeConfig.update {
            $0.groupByKind = true
            $0.gridGroupCustomColumnID = colID
        }
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        groupByKindBtn.state = .on
        flowLayout.headerReferenceSize = NSSize(width: 0, height: 28)
        applyFilterAndSort()
        if ColumnDefinition.mediaColumnIDs.contains(colID) {
            enrichVisibleMediaColumnsIfNeeded(generation: loadGeneration)
        } else if colID == "comment" {
            refresh()
        }
        delegate?.pane(self, didUpdateStatusText: L("分组方式已切换：按\(colTitle)", "Grouping switched to: By \(colTitle)"))
    }

    @objc private func ctxSetGridCollapsePreview(_ sender: NSMenuItem) {
        guard let collapse = sender.representedObject as? Bool else { return }
        theme = ThemeConfig.update { $0.gridGroupCollapsePreview = collapse }
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        if theme.groupByKind {
            reloadActiveView()
        }
        delegate?.pane(self, didUpdateStatusText: collapse ? L("已切换为精简预览（每组前 \(theme.gridGroupPreviewLimit) 项）", "Switched to compact preview (first \(theme.gridGroupPreviewLimit) per group)") : L("已切换为分组默认全部展开", "Switched to expand all groups by default"))
    }

    @objc private func ctxSetGridPreviewLimit(_ sender: NSMenuItem) {
        let limit = max(2, sender.tag)
        theme = ThemeConfig.update {
            $0.gridGroupPreviewLimit = limit
            $0.gridGroupCollapsePreview = true
        }
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        if theme.groupByKind {
            reloadActiveView()
        }
        delegate?.pane(self, didUpdateStatusText: L("精简预览已调整为每组前 \(limit) 项", "Compact preview set to first \(limit) items per group"))
    }

    @objc private func ctxExpandAllGridGroups() {
        collapsedGroupTitles.removeAll()
        expandedGroupTitles = Set(groupedGridSections.map(\.title))
        reloadActiveView()
        delegate?.pane(self, didUpdateStatusText: L("已展开当前目录全部分组", "Expanded all groups in current folder"))
    }

    @objc private func ctxCollapseAllGridGroups() {
        theme = ThemeConfig.update { $0.gridGroupCollapsePreview = true }
        expandedGroupTitles.removeAll()
        collapsedGroupTitles = Set(groupedGridSections.map(\.title))
        reloadActiveView()
        delegate?.pane(self, didUpdateStatusText: L("已收起当前目录分组为精简预览", "Collapsed groups to compact preview"))
    }

    @objc private func ctxToggleSeparateCaptures() {
        let nextSeparate = !theme.separateScreenshotsAndRecordings
        theme = ThemeConfig.update { $0.separateScreenshotsAndRecordings = nextSeparate }
        if theme.groupByKind {
            applyFilterAndSort()
        }
        delegate?.pane(self, didUpdateStatusText: theme.separateScreenshotsAndRecordings ? L("已开启「截屏 / 录屏」独立分组", "Separated Screenshots & Screen Recordings") : L("已将截屏 / 录屏合并至图像 / 视频", "Merged Screenshots & Recordings into Images / Videos"))
    }

    public func applyTheme(_ newTheme: ThemeConfig, shouldRefresh: Bool = true) {
        let prevThumbMode = theme.thumbnailCacheMode
        let prevThumbQuality = theme.thumbnailQuality
        let prevPreloadMode = theme.thumbnailPreloadMode
        let prevInlineScope = theme.inlineSearchScope
        let prevPathPrivacyMode = theme.pathPrivacyMode
        let prevShowcaseMode = theme.showcasePrivacyMode
        self.theme = newTheme
        pathControl.pathPrivacyMode = newTheme.pathPrivacyMode
        if prevPathPrivacyMode != newTheme.pathPrivacyMode || prevShowcaseMode != newTheme.showcasePrivacyMode {
            refreshPathFieldDisplay()
            updatePathControl(url: currentPathControlDisplayURL(), forceRefresh: true)
            refreshUniversalPreviewForCurrentSelection()
        }
        if prevShowcaseMode != newTheme.showcasePrivacyMode {
            for col in columnMillerAncestorViews {
                col.showcasePrivacyMode = newTheme.showcasePrivacyMode
            }
            tableView.reloadData()
            columnTableView.reloadData()
            collectionView.reloadData()
            galleryStripCollection.reloadData()
            if viewMode == .gallery, let first = selectedFileItems().first ?? displayedItems.first {
                let shownName = newTheme.showcasePrivacyMode ? "••••" : first.name
                galleryStageCaption.stringValue = L("\(shownName)  —  \(first.kindDescription)  (\(first.formattedSize))  ·  双指/滚轮可缩放，双击复位", "\(shownName)  —  \(first.kindDescription)  (\(first.formattedSize))  ·  Pinch/scroll to zoom, double-click to reset")
            }
        }
        refreshInlineSearchScopeUI()
        if prevInlineScope != newTheme.inlineSearchScope,
           !filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            applyFilterAndSort()
            updateStatusBar()
        }
        contentWithPreviewSplit.showsDividerLine = newTheme.showSplitDividers
        columnPreviewSplit.showsDividerLine = newTheme.showSplitDividers
        refreshPreviewPaneAppearance()
        tableView.rowHeight = effectiveListRowHeight()
        groupByKindBtn.state = newTheme.groupByKind ? .on : .off
        flowLayout.headerReferenceSize = newTheme.groupByKind ? NSSize(width: 0, height: 28) : .zero

        topBar.isHidden = !newTheme.showTopAddressBar
        topBarHeightConstraint?.constant = newTheme.showTopAddressBar ? 32 : 0

        bottomPathContainer.isHidden = !newTheme.showBottomPathBar
        bottomPathHeightConstraint?.constant = newTheme.showBottomPathBar ? 24 : 0

        setGridIconSize(CGFloat(newTheme.gridIconSize))
        rebuildTableColumns()
        if shouldRefresh {
            refresh()
        } else {
            applyFilterAndSort()
            let thumbPolicyChanged = (prevThumbMode != newTheme.thumbnailCacheMode)
                || (prevThumbQuality != newTheme.thumbnailQuality)
                || (prevPreloadMode != newTheme.thumbnailPreloadMode)
            if thumbPolicyChanged {
                if prevThumbMode != newTheme.thumbnailCacheMode || prevThumbQuality != newTheme.thumbnailQuality {
                    collectionView.reloadData()
                }
                triggerDirectoryThumbnailPreload()
            }
        }
    }

    public func setGridIconSize(_ size: CGFloat) {
        let clamped = max(76, min(200, size))
        theme.gridIconSize = Double(clamped)
        let subtitleExtra = CGFloat(min(3, theme.gridSubtitleFields.count)) * 13.0
        flowLayout.itemSize = NSSize(width: clamped, height: clamped + 14 + subtitleExtra)
        flowLayout.invalidateLayout()
    }

    public func setListIconSize(_ size: CGFloat) {
        let clamped = max(16, min(64, size))
        theme.listIconSize = Double(clamped)
        tableView.rowHeight = effectiveListRowHeight()
        let nameColIdx = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        if nameColIdx >= 0 {
            let visibleRange = tableView.rows(in: tableView.visibleRect)
            if visibleRange.location >= 0 && visibleRange.length > 0 {
                let endRow = min(displayedItems.count, visibleRange.location + visibleRange.length)
                for row in visibleRange.location..<endRow {
                    if let cell = tableView.view(atColumn: nameColIdx, row: row, makeIfNecessary: false) as? PrismListCellView {
                        cell.iconWidthConstraint?.constant = clamped
                        cell.iconHeightConstraint?.constant = clamped
                        let item = displayedItems[row]
                        if clamped >= 28 && !item.isDirectory && item.archivePath == nil && cell.loadedThumbBucket == 0 {
                            let targetPath = item.url.path
                            cell.loadedThumbBucket = Int(clamped)
                            ThumbnailCacheDB.shared.cancelThumbnailToken(cell.activeThumbToken)
                            cell.activeThumbToken = ThumbnailCacheDB.shared.requestThumbnailAsync(
                                for: item.url,
                                knownMtime: item.modificationDate,
                                knownSize: item.size,
                                isSymlink: item.isSymlink,
                                size: CGSize(width: clamped * 2, height: clamped * 2)
                            ) { [weak cell] img in
                                guard let cell, cell.representedPath == targetPath else { return }
                                cell.imageView?.image = img
                            }
                        }
                    }
                }
            }
        }
        if !displayedItems.isEmpty {
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<displayedItems.count))
        }
    }

    private func visibleItemCount(forSection sectionIdx: Int) -> Int {
        guard sectionIdx >= 0, sectionIdx < groupedGridSections.count else { return 0 }
        let section = groupedGridSections[sectionIdx]
        if collapsedGroupTitles.contains(section.title) {
            return min(section.items.count, max(2, theme.gridGroupPreviewLimit))
        }
        if !theme.gridGroupCollapsePreview || expandedGroupTitles.contains(section.title) {
            return section.items.count
        }
        return min(section.items.count, max(2, theme.gridGroupPreviewLimit))
    }

    private func currentVisibleGroupedSectionSignature() -> [(title: String, itemIDs: [String])] {
        groupedGridSections.enumerated().map { (idx, sec) in
            let vis = visibleItemCount(forSection: idx)
            return (sec.title, sec.items.prefix(vis).map(\.id))
        }
    }

    private func gridItem(at indexPath: IndexPath) -> FileItem? {
        if theme.groupByKind {
            guard indexPath.section >= 0, indexPath.section < groupedGridSections.count else { return nil }
            let visibleCount = visibleItemCount(forSection: indexPath.section)
            guard indexPath.item >= 0, indexPath.item < visibleCount else { return nil }
            return groupedGridSections[indexPath.section].items[indexPath.item]
        } else {
            guard indexPath.section == 0, indexPath.item >= 0, indexPath.item < displayedItems.count else { return nil }
            return displayedItems[indexPath.item]
        }
    }

    private func allGridIndexPathsOrdered() -> [IndexPath] {
        if theme.groupByKind {
            var paths: [IndexPath] = []
            for secIdx in 0..<groupedGridSections.count {
                let count = visibleItemCount(forSection: secIdx)
                for itemIdx in 0..<count {
                    paths.append(IndexPath(item: itemIdx, section: secIdx))
                }
            }
            return paths
        } else {
            return (0..<displayedItems.count).map { IndexPath(item: $0, section: 0) }
        }
    }

    public func selectAllItems() {
        guard !displayedItems.isEmpty else { return }
        switch viewMode {
        case .list:
            tableView.selectAll(nil)
        case .grid:
            collectionView.selectionIndexPaths = Set(allGridIndexPathsOrdered())
            updateStatusBar()
            refreshUniversalPreviewForCurrentSelection()
            UltraPreviewCoordinator.shared.updateSelection(for: selectedFileItems())
        case .column:
            columnTableView.selectAll(nil)
        case .gallery:
            let allPaths = Set((0..<displayedItems.count).map { IndexPath(item: $0, section: 0) })
            galleryStripCollection.selectionIndexPaths = allPaths
            updateStatusBar()
            refreshUniversalPreviewForCurrentSelection()
            UltraPreviewCoordinator.shared.updateSelection(for: selectedFileItems())
        }
    }

    public func invertSelection() {
        guard !displayedItems.isEmpty else { return }
        switch viewMode {
        case .list:
            let cur = tableView.selectedRowIndexes
            let all = IndexSet(integersIn: 0..<displayedItems.count)
            let inverted = all.subtracting(cur)
            tableView.selectRowIndexes(inverted, byExtendingSelection: false)
        case .grid:
            let all = Set(allGridIndexPathsOrdered())
            let inverted = all.subtracting(collectionView.selectionIndexPaths)
            collectionView.selectionIndexPaths = inverted
            updateStatusBar()
            refreshUniversalPreviewForCurrentSelection()
            UltraPreviewCoordinator.shared.updateSelection(for: selectedFileItems())
        case .column:
            let cur = columnTableView.selectedRowIndexes
            let all = IndexSet(integersIn: 0..<displayedItems.count)
            let inverted = all.subtracting(cur)
            columnTableView.selectRowIndexes(inverted, byExtendingSelection: false)
        case .gallery:
            let all = Set((0..<displayedItems.count).map { IndexPath(item: $0, section: 0) })
            let inverted = all.subtracting(galleryStripCollection.selectionIndexPaths)
            galleryStripCollection.selectionIndexPaths = inverted
            updateStatusBar()
            refreshUniversalPreviewForCurrentSelection()
            UltraPreviewCoordinator.shared.updateSelection(for: selectedFileItems())
        }
    }

    public func filterByColorTag(_ tagName: String?) {
        activeColorTagFilter = tagName
        applyFilterAndSort()
        if let tag = tagName {
            let disp = FileMetadataTagService.localizedTagDisplayName(for: tag)
            delegate?.pane(self, didUpdateStatusText: L("标签筛选「\(disp)」：匹配 \(displayedItems.count) 项（切换目录或再次点击可取消）", "Tag filter \(disp): \(displayedItems.count) matches"))
        } else {
            updateStatusBar()
        }
    }

    /// 侧边栏点击颜色标签：通过 Spotlight 全局检索所有带该标签的文件（支持中英文系统标签名与全部别名双向匹配）
    public func navigateToGlobalColorTag(_ tagName: String?) {
        guard let tagName, !tagName.isEmpty else {
            virtualViewMode = .none
            isEditingPathField = false
            refreshPathFieldDisplay()
            updatePathControl(url: currentURL)
            loadCurrentDirectory()
            return
        }
        if case .colorTag(let existing) = virtualViewMode, FinderTagEntry.tagName(existing, matches: tagName) {
            virtualViewMode = .none
            isEditingPathField = false
            refreshPathFieldDisplay()
            updatePathControl(url: currentURL)
            loadCurrentDirectory()
            return
        }
        if currentArchiveContext != nil || archiveSessionURL != nil {
            cleanupArchiveBrowseSession()
        }
        currentArchiveContext = nil
        activeColorTagFilter = nil
        virtualViewMode = .colorTag(tagName)
        let disp = FileMetadataTagService.localizedTagDisplayName(for: tagName)
        pathField.stringValue = L("标签：\(disp)", "Tag: \(disp)")
        delegate?.paneDidBecomeActive(self)
        delegate?.pane(self, didUpdateStatusText: L("正在全局检索标签「\(disp)」…", "Searching tag \(disp) globally…"))

        let needsComment = theme.visibleColumnIDs.contains("comment")
        loadGeneration += 1
        let gen = loadGeneration

        let esc: (String) -> String = { $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") }
        let stdColor = FinderTagColor.color(forTagName: tagName)
        let queryNames = (stdColor != .none) ? stdColor.allAliases : [tagName]
        let mdQuery = queryNames.map { "kMDItemUserTags == '\(esc($0))'cd" }.joined(separator: " || ")

        Task { @MainActor [weak self] in
            let items: [FileItem] = await Task.detached(priority: .userInitiated) {
                let res = ToolLocator.run(
                    executable: "/usr/bin/mdfind",
                    arguments: ["-0", mdQuery],
                    timeoutSeconds: 10.0
                )
                guard res.succeeded, !res.stdout.isEmpty else { return [] }
                let output = res.stdout
                let fm = FileManager.default
                var results: [FileItem] = []
                results.reserveCapacity(128)
                for line in output.split(separator: "\0") {
                    if results.count >= 2000 { break }
                    let p = String(line)
                    guard !p.isEmpty, fm.fileExists(atPath: p) else { continue }
                    results.append(FileItem.from(url: URL(fileURLWithPath: p), includePosix: true, includeComment: needsComment))
                }
                return results
            }.value
            guard let self, self.loadGeneration == gen else { return }
            self.hasCompletedInitialLoad = true
            self.shouldRestoreScrollOnReload = false
            self.allItems = items
            self.applyFilterAndSort()
            self.updateStatusBar()
        }
    }

    /// 侧边栏点击星级评分：全局高速浏览所有达到指定星级的文件
    public func navigateToGlobalRating(minStars: Int, label: String) {
        if case .rating(let curMin, _) = virtualViewMode, curMin == minStars {
            virtualViewMode = .none
            isEditingPathField = false
            refreshPathFieldDisplay()
            updatePathControl(url: currentURL)
            loadCurrentDirectory()
            return
        }
        if currentArchiveContext != nil || archiveSessionURL != nil {
            cleanupArchiveBrowseSession()
        }
        currentArchiveContext = nil
        activeColorTagFilter = nil
        virtualViewMode = .rating(minStars: minStars, label: label)
        pathField.stringValue = L("评分：\(label)", "Rating: \(label)")
        delegate?.paneDidBecomeActive(self)
        delegate?.pane(self, didUpdateStatusText: L("正在载入评分「\(label)」…", "Loading rating \(label)…"))

        let needsComment = theme.visibleColumnIDs.contains("comment")
        loadGeneration += 1
        let gen = loadGeneration

        Task { @MainActor [weak self] in
            let items: [FileItem] = await Task.detached(priority: .userInitiated) {
                let urls = FileRatingStore.shared.ratedURLs(minRating: minStars)
                return urls.map { FileItem.from(url: $0, includePosix: true, includeComment: needsComment) }
            }.value
            guard let self, self.loadGeneration == gen else { return }
            self.hasCompletedInitialLoad = true
            self.shouldRestoreScrollOnReload = false
            self.allItems = items
            self.applyFilterAndSort()
            self.updateStatusBar()
        }
    }

    /// 侧边栏多选星级筛选：精确匹配所选的任意星级集合（如同时筛选 4 星与 5 星）
    public func navigateToGlobalRatingSet(_ stars: Set<Int>) {
        if stars.isEmpty {
            if case .ratingSet = virtualViewMode {
                virtualViewMode = .none
                isEditingPathField = false
                refreshPathFieldDisplay()
                updatePathControl(url: currentURL)
                loadCurrentDirectory()
            }
            return
        }
        if currentArchiveContext != nil || archiveSessionURL != nil {
            cleanupArchiveBrowseSession()
        }
        currentArchiveContext = nil
        activeColorTagFilter = nil
        virtualViewMode = .ratingSet(stars)
        let sortedStars = stars.sorted(by: >)
        let label = sortedStars.map { L("\($0)星", "\($0)★") }.joined(separator: " + ")
        pathField.stringValue = L("多选评分：\(label)", "Ratings: \(label)")
        delegate?.paneDidBecomeActive(self)
        delegate?.pane(self, didUpdateStatusText: L("正在载入多选评分（\(label)）…", "Loading ratings (\(label))…"))

        let needsComment = theme.visibleColumnIDs.contains("comment")
        loadGeneration += 1
        let gen = loadGeneration

        Task { @MainActor [weak self] in
            let items: [FileItem] = await Task.detached(priority: .userInitiated) {
                let all = FileRatingStore.shared.ratedURLs(minRating: 1)
                let matched = all.filter { stars.contains(FileRatingStore.shared.rating(for: $0)) }
                return matched.map { FileItem.from(url: $0, includePosix: true, includeComment: needsComment) }
            }.value
            guard let self, self.loadGeneration == gen else { return }
            self.hasCompletedInitialLoad = true
            self.shouldRestoreScrollOnReload = false
            self.allItems = items
            self.applyFilterAndSort()
            self.updateStatusBar()
        }
    }

    @objc private func handleRatingsChanged() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handleRatingsChanged() }
            return
        }
        if case .rating(let minStars, let label) = virtualViewMode {
            virtualViewMode = .none
            navigateToGlobalRating(minStars: minStars, label: label)
            return
        }
        if case .ratingSet(let stars) = virtualViewMode {
            virtualViewMode = .none
            navigateToGlobalRatingSet(stars)
            return
        }
        for i in allItems.indices where allItems[i].archivePath == nil {
            allItems[i].starRating = FileRatingStore.shared.cachedRating(for: allItems[i].url)
        }
        applyFilterAndSort()
        if let url = columnPreviewCurrentURL {
            let rating = FileRatingStore.shared.rating(for: url)
            for btn in columnPreviewStarButtons {
                btn.title = btn.tag <= rating ? "★" : "☆"
                btn.contentTintColor = btn.tag <= rating ? .systemYellow : .tertiaryLabelColor
            }
        } else if !columnPreviewMultiURLs.isEmpty {
            syncMultiSelectionQuickCard(for: columnPreviewMultiURLs)
        }
    }

    @objc private func handleCleanupMarksChanged() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handleCleanupMarksChanged() }
            return
        }
        switch viewMode {
        case .grid:
            for case let gridItem as PrismGridItem in collectionView.visibleItems() {
                gridItem.refreshCleanupBadge()
            }
        case .list:
            let visibleRows = tableView.rows(in: tableView.visibleRect)
            if visibleRows.length > 0 {
                let nameCol = max(0, tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("name")))
                let rowSet = IndexSet(integersIn: visibleRows.location..<(visibleRows.location + visibleRows.length))
                tableView.reloadData(forRowIndexes: rowSet, columnIndexes: IndexSet(integer: nameCol))
            }
        case .column:
            let visibleRows = columnTableView.rows(in: columnTableView.visibleRect)
            if visibleRows.length > 0 {
                let rowSet = IndexSet(integersIn: visibleRows.location..<(visibleRows.location + visibleRows.length))
                columnTableView.reloadData(forRowIndexes: rowSet, columnIndexes: IndexSet(integer: 0))
            }
        case .gallery:
            break
        }
    }

    // MARK: - Path Privacy Display Helpers (Display-Only; Never Alters Underlying URLs)
    private func rawPathForAddressBar() -> String? {
        if let rctx = currentRemoteContext {
            return "\(rctx.bookmark.proto.rawValue)://\(rctx.bookmark.host)\(rctx.currentPath)"
        }
        if let ctx = currentArchiveContext {
            return "\(ctx.archiveURL.path)::/\(ctx.innerPath)"
        }
        guard virtualViewMode == .none else { return nil }
        return currentURL.path
    }

    private func displayPathForAddressBar() -> String? {
        if theme.showcasePrivacyMode {
            if let rctx = currentRemoteContext {
                return "\(rctx.bookmark.proto.rawValue)://••••/••••"
            }
            if currentArchiveContext != nil {
                return "~/••••/••••::/••••"
            }
            guard virtualViewMode == .none else { return nil }
            return ShowcasePrivacyMasker.redactedPathDisplay(currentURL.path)
        }
        if let rctx = currentRemoteContext {
            return "\(rctx.bookmark.proto.rawValue)://\(rctx.bookmark.host)\(rctx.currentPath)"
        }
        let mode = theme.pathPrivacyMode
        if let ctx = currentArchiveContext {
            let maskedArchive = PathPrivacyFormatter.displayPath(ctx.archiveURL.path, mode: mode)
            return "\(maskedArchive)::/\(ctx.innerPath)"
        }
        guard virtualViewMode == .none else { return nil }
        return PathPrivacyFormatter.displayPath(currentURL.path, mode: mode)
    }

    private func refreshPathFieldDisplay() {
        guard !isEditingPathField, let shown = displayPathForAddressBar() else { return }
        pathField.stringValue = shown
    }

    private func beginEditingPathFieldIfNeeded() {
        guard !isEditingPathField else { return }
        isEditingPathField = true
        if let raw = rawPathForAddressBar(), pathField.stringValue != raw {
            pathField.stringValue = raw
        }
    }

    private func endEditingPathField() {
        isEditingPathField = false
        refreshPathFieldDisplay()
    }

    private func currentPathControlDisplayURL() -> URL {
        if let ctx = currentArchiveContext {
            return ctx.archiveURL
        }
        let sel = selectedFileItems()
        return (sel.count == 1) ? sel[0].url : currentURL
    }

    private func updatePathControl(url: URL, forceRefresh: Bool = false) {
        let changed = pathControl.url?.standardizedFileURL != url.standardizedFileURL
        guard changed || forceRefresh else { return }
        if theme.pathPrivacyMode == .off {
            if !changed && forceRefresh {
                pathControl.url = nil
            }
            pathControl.url = url
        } else {
            pathControl.url = url
            applyPathControlPrivacyTitles()
        }
    }

    private func applyPathControlPrivacyTitles() {
        if theme.showcasePrivacyMode {
            for item in pathControl.pathItems {
                guard let itemURL = item.url?.standardizedFileURL else { continue }
                if itemURL.path == "/" { continue }
                item.title = "••••"
            }
            return
        }
        let mode = theme.pathPrivacyMode
        guard mode != .off else { return }
        let homeURL = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let homePath = homeURL.path
        let currentUser = NSUserName()
        for item in pathControl.pathItems {
            guard let itemURL = item.url?.standardizedFileURL else { continue }
            let itemPath = itemURL.path
            if itemPath == homePath {
                item.title = PathPrivacyFormatter.displayUsername(homeURL.lastPathComponent, mode: mode, currentUsername: currentUser)
            } else if mode == .maskUsername || mode == .hybrid {
                let parentPath = itemURL.deletingLastPathComponent().path
                if parentPath == "/Users" || parentPath == "/System/Volumes/Data/Users" || parentPath == "/private/Users" {
                    let seg = itemURL.lastPathComponent
                    if seg != "Shared" || seg == currentUser {
                        item.title = PathPrivacyFormatter.displayUsername(seg, mode: mode, currentUsername: currentUser)
                    }
                }
            }
        }
    }

    public func focusAddressBar() {
        if topBar.isHidden {
            topBar.isHidden = false
            topBarHeightConstraint?.constant = 32
        }
        beginEditingPathFieldIfNeeded()
        view.window?.makeFirstResponder(pathField)
        pathField.selectText(nil)
    }

    public func focusFilter() {
        if topBar.isHidden {
            topBar.isHidden = false
            topBarHeightConstraint?.constant = 32
        }
        view.window?.makeFirstResponder(filterField)
    }

    @objc public func copyCurrentPathToClipboard() {
        let targetPath = selectedFileItems().first?.url.path ?? currentURL.path
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(targetPath, forType: .string)
        let shown = PathPrivacyFormatter.displayPath(targetPath, mode: theme.pathPrivacyMode)
        delegate?.pane(self, didUpdateStatusText: L("已复制路径：\(shown)", "Copied path: \(shown)"))
    }

    @objc public func pastePathAndNavigate() {
        guard let raw = NSPasteboard.general.string(forType: .string) else {
            NSSound.beep()
            return
        }
        switch PathNavigationResolver.resolve(raw, relativeTo: currentURL) {
        case .empty:
            NSSound.beep()
        case .directory(let url):
            navigate(to: url)
        case .file(let fileURL, let parentDir):
            reveal(urls: [fileURL], in: parentDir)
        case .notFound(let expandedPath):
            NSSound.beep()
            let shown = PathPrivacyFormatter.displayPath(expandedPath, mode: theme.pathPrivacyMode)
            delegate?.pane(self, didUpdateStatusText: L("剪贴板路径不存在：\(shown)", "Clipboard path does not exist: \(shown)"))
        }
    }

    public func selectedFileItems() -> [FileItem] {
        switch viewMode {
        case .list:
            return tableView.selectedRowIndexes.compactMap { row in
                row < displayedItems.count ? displayedItems[row] : nil
            }
        case .grid:
            return collectionView.selectionIndexPaths.sorted().compactMap { idx in
                gridItem(at: idx)
            }
        case .column:
            return columnTableView.selectedRowIndexes.compactMap { row in
                row < displayedItems.count ? displayedItems[row] : nil
            }
        case .gallery:
            return galleryStripCollection.selectionIndexPaths.sorted().compactMap { idx in
                idx.item < displayedItems.count ? displayedItems[idx.item] : nil
            }
        }
    }

    /// 计算网格视图当前每行列数，保证上下键按行移动、左右键在行首/行尾无缝跨行折返
    private func gridColumnsPerRow() -> Int {
        let totalW = collectionView.bounds.width > 0 ? collectionView.bounds.width : gridScroll.contentSize.width
        let usableW = max(1, totalW - flowLayout.sectionInset.left - flowLayout.sectionInset.right)
        let itemW = max(1, flowLayout.itemSize.width)
        let spacing = flowLayout.minimumInteritemSpacing
        return max(1, Int(floor((usableW + spacing) / (itemW + spacing))))
    }

    private func nextGridIndex(from currentIndex: Int, count: Int, keyCode: UInt16) -> Int {
        guard count > 0 else { return 0 }
        let idx = max(0, min(count - 1, currentIndex))
        let cols = gridColumnsPerRow()
        switch keyCode {
        case 123: // Left：行首自动折返到上一行最右侧
            return max(0, idx - 1)
        case 124: // Right：行尾自动折返到下一行最左侧
            return min(count - 1, idx + 1)
        case 126: // Up：直达正上方同列文件
            return idx >= cols ? idx - cols : idx
        case 125: // Down：直达正下方同列文件（末行不足时落到末行最后一项）
            let currentRow = idx / cols
            let lastRow = (count - 1) / cols
            return currentRow < lastRow ? min(count - 1, idx + cols) : idx
        default:
            return idx
        }
    }

    /// 几何二维导航：基于每个网格项真实布局坐标 (midX, midY) 寻找正上方/正下方最近行，彻底解决分组视图中小分组（仅 1~2 项）被跳过的问题
    private func geometricNextGridIndexPath(from currentIP: IndexPath, ordered: [IndexPath], keyCode: UInt16) -> IndexPath {
        guard let currentFlat = ordered.firstIndex(of: currentIP) else { return ordered[0] }
        if keyCode == 123 { return ordered[max(0, currentFlat - 1)] }
        if keyCode == 124 { return ordered[min(ordered.count - 1, currentFlat + 1)] }
        guard (keyCode == 125 || keyCode == 126), let curFrame = collectionView.layoutAttributesForItem(at: currentIP)?.frame, !curFrame.isEmpty else {
            let nextFlat = nextGridIndex(from: currentFlat, count: ordered.count, keyCode: keyCode)
            return ordered[nextFlat]
        }
        let curX = curFrame.midX
        let curY = curFrame.midY
        let goingDown = (keyCode == 125)
        let rowTolerance: CGFloat = max(16, curFrame.height * 0.45)

        var bestRowY: CGFloat? = nil
        var candidatesInBestRow: [(IndexPath, CGFloat)] = []

        for ip in ordered where ip != currentIP {
            guard let f = collectionView.layoutAttributesForItem(at: ip)?.frame, !f.isEmpty else { continue }
            let dy = goingDown ? (f.midY - curY) : (curY - f.midY)
            guard dy > rowTolerance else { continue }
            if let rowY = bestRowY {
                if abs(f.midY - rowY) <= rowTolerance {
                    candidatesInBestRow.append((ip, abs(f.midX - curX)))
                } else if (goingDown && f.midY < rowY) || (!goingDown && f.midY > rowY) {
                    bestRowY = f.midY
                    candidatesInBestRow = [(ip, abs(f.midX - curX))]
                }
            } else {
                bestRowY = f.midY
                candidatesInBestRow = [(ip, abs(f.midX - curX))]
            }
        }

        if let best = candidatesInBestRow.min(by: { $0.1 < $1.1 }) {
            return best.0
        }
        return currentIP
    }

    private func navigateGridByArrow(keyCode: UInt16, updatePreview: Bool) {
        let ordered = allGridIndexPathsOrdered()
        guard !ordered.isEmpty else { return }
        let currentIP = collectionView.selectionIndexPaths.sorted().first ?? ordered[0]
        let ip = geometricNextGridIndexPath(from: currentIP, ordered: ordered, keyCode: keyCode)
        collectionView.selectionIndexPaths = [ip]
        let frame = collectionView.layoutAttributesForItem(at: ip)?.frame ?? .zero
        if !frame.isEmpty {
            collectionView.scrollToVisible(frame.insetBy(dx: -12, dy: -12))
        }
        updateStatusBar()
        refreshUniversalPreviewForCurrentSelection()
        if updatePreview {
            UltraPreviewCoordinator.shared.updateSelection(for: selectedFileItems())
        }
    }

    /// 空格键预览打开时，方向键实时切换文件并刷新右侧预览栏与 QuickLook（网格视图使用真实几何二维行列移动）
    public func navigateSelectionByArrow(keyCode: UInt16) {
        guard !displayedItems.isEmpty else { return }
        if viewMode == .grid {
            navigateGridByArrow(keyCode: keyCode, updatePreview: true)
            return
        }

        let delta: Int
        switch keyCode {
        case 123, 126: delta = -1 // Left / Up
        case 124, 125: delta = 1  // Right / Down
        default: return
        }

        let currentIndex: Int
        switch viewMode {
        case .list:
            currentIndex = tableView.selectedRow >= 0 ? tableView.selectedRow : 0
            let next = max(0, min(displayedItems.count - 1, currentIndex + delta))
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
        case .grid:
            return
        case .column:
            currentIndex = columnTableView.selectedRow >= 0 ? columnTableView.selectedRow : 0
            let next = max(0, min(displayedItems.count - 1, currentIndex + delta))
            columnTableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            columnTableView.scrollRowToVisible(next)
        case .gallery:
            currentIndex = galleryStripCollection.selectionIndexPaths.sorted().first?.item ?? 0
            let next = max(0, min(displayedItems.count - 1, currentIndex + delta))
            let ip = IndexPath(item: next, section: 0)
            galleryStripCollection.selectionIndexPaths = [ip]
            galleryStripCollection.scrollToItems(at: [ip], scrollPosition: .centeredHorizontally)
            updateGalleryStage(for: displayedItems[next])
        }

        updateStatusBar()
        refreshUniversalPreviewForCurrentSelection()
        UltraPreviewCoordinator.shared.updateSelection(for: selectedFileItems())
    }

    private lazy var swipeNavOverlayPill: PrismSwipeNavigationOverlayPill = {
        let pill = PrismSwipeNavigationOverlayPill()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.isHidden = true
        pill.alphaValue = 0
        return pill
    }()
    private var swipeNavOverlayLeadingConstraint: NSLayoutConstraint?
    private var swipeNavOverlayTrailingConstraint: NSLayoutConstraint?
    private var isSwipeNavOverlayInstalled: Bool = false

    private func ensureSwipeNavOverlayInstalled() {
        guard !isSwipeNavOverlayInstalled else { return }
        isSwipeNavOverlayInstalled = true
        view.addSubview(swipeNavOverlayPill)
        let lead = swipeNavOverlayPill.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18)
        let trail = swipeNavOverlayPill.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18)
        swipeNavOverlayLeadingConstraint = lead
        swipeNavOverlayTrailingConstraint = trail
        NSLayoutConstraint.activate([
            swipeNavOverlayPill.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    private func updateSwipeNavigationOverlay(_ state: TrackpadSwipeFeedbackState) {
        switch state {
        case .hidden, .committed:
            guard isSwipeNavOverlayInstalled, !swipeNavOverlayPill.isHidden else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                swipeNavOverlayPill.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.swipeNavOverlayPill.alphaValue <= 0.01 else { return }
                    self.swipeNavOverlayPill.isHidden = true
                }
            })
        case .tracking(let dir, let progress, let armed, _):
            ensureSwipeNavOverlayInstalled()
            let isHierarchy = (theme.trackpadSwipeMode == .parentHierarchy)
            let text: String
            switch (dir, armed, isHierarchy) {
            case (.back, false, false): text = L("继续向右滑动以返回", "Keep swiping right to go back")
            case (.back, true, false): text = L("松手返回上一页", "Release to go back")
            case (.back, false, true): text = L("继续向右滑动返回上级", "Keep swiping right for parent")
            case (.back, true, true): text = L("松手返回上级目录", "Release for parent folder")
            case (.forward, false, false): text = L("继续向左滑动以前进", "Keep swiping left to go forward")
            case (.forward, true, false): text = L("松手前进下一页", "Release to go forward")
            case (.forward, false, true): text = L("继续向左滑动进入子目录", "Keep swiping left to open folder")
            case (.forward, true, true): text = L("松手进入子目录", "Release to open folder")
            }
            swipeNavOverlayLeadingConstraint?.isActive = (dir == .back)
            swipeNavOverlayTrailingConstraint?.isActive = (dir == .forward)
            swipeNavOverlayPill.configure(direction: dir, text: text, progress: progress, armed: armed)
            if swipeNavOverlayPill.isHidden {
                swipeNavOverlayPill.isHidden = false
                swipeNavOverlayPill.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.10
                    swipeNavOverlayPill.animator().alphaValue = 1
                }
            } else {
                swipeNavOverlayPill.alphaValue = 1
            }
        }
    }

    private func wireTrackpadSwipeHandlers(for scroll: PrismNavScrollView) {
        scroll.isListView = (scroll === tableScroll)
        scroll.isSwipeEnabledProvider = { [weak self] in self?.theme.enableTrackpadSwipeNavigation ?? true }
        scroll.hapticStrengthProvider = { [weak self] in self?.theme.trackpadSwipeHapticStrength ?? .medium }
        scroll.canGoBackProvider = { [weak self] in
            guard let self else { return false }
            switch self.theme.trackpadSwipeMode {
            case .parentHierarchy:
                return self.currentArchiveContext != nil || self.currentURL.path != "/"
            case .history:
                return !self.historyBack.isEmpty || self.currentArchiveContext != nil
            }
        }
        scroll.canGoForwardProvider = { [weak self] in
            guard let self else { return false }
            switch self.theme.trackpadSwipeMode {
            case .parentHierarchy:
                return !self.hierarchyDescendStack.isEmpty
            case .history:
                return !self.historyForward.isEmpty
            }
        }
        scroll.onSwipeFeedbackChanged = { [weak self] state in
            self?.updateSwipeNavigationOverlay(state)
        }
        scroll.onSwipeRightBack = { [weak self] in
            guard let self else { return }
            switch self.theme.trackpadSwipeMode {
            case .parentHierarchy:
                self.goUpByHierarchy()
            case .history:
                // 严格按访问历史后退（不回退到 goUp，彻底避免两个目录之间无限循环）
                if !self.historyBack.isEmpty || self.currentArchiveContext != nil {
                    self.goBack()
                }
            }
            FeatureDiscoveryManager.shared.showIfNeeded(.trackpadSwipe, relativeTo: self.view, preferredEdge: .maxY)
        }
        scroll.onSwipeLeftForward = { [weak self] in
            guard let self else { return }
            switch self.theme.trackpadSwipeMode {
            case .parentHierarchy:
                self.goDownByHierarchy()
            case .history:
                self.goForward()
            }
        }
    }

    private func activeContentContainerView() -> NSView {
        switch viewMode {
        case .list: return tableScroll
        case .grid: return gridScroll
        case .column: return columnMillerScroll
        case .gallery: return galleryRoot
        }
    }

    private func playNavigationTransition(_ style: NavigationTransition) {
        guard theme.enableSmoothAnimations, style != .none else { return }
        let target = activeContentContainerView()
        target.wantsLayer = true
        guard let layer = target.layer else { return }
        layer.removeAnimation(forKey: "prismNavTransition")

        let group = CAAnimationGroup()
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1.0)
        group.isRemovedOnCompletion = true

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.toValue = 1.0

        switch style {
        case .none:
            return
        case .drillIn:
            group.duration = 0.14
            fade.fromValue = 0.78
            let scale = CABasicAnimation(keyPath: "transform")
            let cx = target.bounds.width * 0.5
            let cy = target.bounds.height * 0.5
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, cx, cy, 0)
            t = CATransform3DScale(t, 0.985, 0.985, 1.0)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
            scale.fromValue = NSValue(caTransform3D: t)
            scale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            group.animations = [fade, scale]
        case .drillOut:
            group.duration = 0.13
            fade.fromValue = 0.80
            let scale = CABasicAnimation(keyPath: "transform")
            let cx = target.bounds.width * 0.5
            let cy = target.bounds.height * 0.5
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, cx, cy, 0)
            t = CATransform3DScale(t, 1.015, 1.015, 1.0)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
            scale.fromValue = NSValue(caTransform3D: t)
            scale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            group.animations = [fade, scale]
        case .slideBack:
            group.duration = 0.14
            fade.fromValue = 0.80
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = -18.0
            slide.toValue = 0.0
            group.animations = [fade, slide]
        case .slideForward:
            group.duration = 0.14
            fade.fromValue = 0.80
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = 18.0
            slide.toValue = 0.0
            group.animations = [fade, slide]
        case .crossFade:
            group.duration = 0.12
            fade.fromValue = 0.82
            group.animations = [fade]
        }
        layer.add(group, forKey: "prismNavTransition")
    }

    public func navigate(to url: URL, recordHistory: Bool = true) {
        navigateInternal(to: url, recordHistory: recordHistory, transition: .crossFade)
    }

    public func cleanupArchiveBrowseSession() {
        archiveSessionPreloadTask?.cancel()
        archiveSessionPreloadTask = nil
        archiveSessionCancelToken?.cancel()
        archiveSessionCancelToken = nil
        if let root = archiveSessionRoot {
            ArchiveService.cleanReaderCache(cacheRoot: root)
            archiveSessionRoot = nil
        }
        archiveSessionURL = nil
        archiveThumbnails.removeAll(keepingCapacity: false)
        archiveThumbnailOrder.removeAll(keepingCapacity: false)
    }

    private func archiveThumbnail(for item: FileItem) -> NSImage? {
        guard let vPath = item.archivePath else { return nil }
        return archiveThumbnails[vPath.innerPath]
    }

    private func startArchiveSessionPreloadIfNeeded(for archiveURL: URL) {
        if archiveSessionURL == archiveURL, archiveSessionRoot != nil {
            return
        }
        cleanupArchiveBrowseSession()
        archiveSessionURL = archiveURL
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismArchiveSession", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        archiveSessionRoot = root
        let token = ToolLocator.ProcessCancelToken()
        archiveSessionCancelToken = token

        let storedPassword = ArchivePasswordStore.shared.password(for: archiveURL)
        archiveSessionPreloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let extractedAndEntries: (Bool, [ArchiveEntry]) = await Task.detached(priority: .userInitiated) {
                let ok = ArchiveService.extractAllForSession(archiveURL: archiveURL, to: root, password: storedPassword, cancelToken: token)
                guard ok, !Task.isCancelled else { return (false, []) }
                let allEntries = ArchiveService.listEntries(archiveURL: archiveURL, password: storedPassword)
                let imageEntries = allEntries.filter { entry in
                    guard !entry.isDirectory else { return false }
                    let ext = (entry.name as NSString).pathExtension.lowercased()
                    return ArchiveService.readerImageExtensions.contains(ext)
                }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                return (true, imageEntries)
            }.value

            guard !Task.isCancelled, self.archiveSessionURL == archiveURL else { return }
            guard extractedAndEntries.0 else {
                self.delegate?.pane(self, didUpdateStatusText: L("压缩包内：\(self.displayedItems.count) 项（若已加密暂不支持自动预加载缩略图）", "Inside archive: \(self.displayedItems.count) items (auto thumbnail preload unavailable if encrypted)"))
                return
            }

            let imageEntries = extractedAndEntries.1
            guard !imageEntries.isEmpty else { return }
            let totalImages = imageEntries.count
            let batchSize = 8
            var cursor = 0

            while cursor < totalImages {
                guard !Task.isCancelled, self.archiveSessionURL == archiveURL else { return }
                let end = min(totalImages, cursor + batchSize)
                let slice = Array(imageEntries[cursor..<end])
                cursor = end

                let decodedBatch: [(String, CGImage)] = await Task.detached(priority: .utility) {
                    var results: [(String, CGImage)] = []
                    results.reserveCapacity(slice.count)
                    for entry in slice {
                        if Task.isCancelled { break }
                        guard let fileURL = ArchiveService.validatedContainedURL(base: root, relativePath: entry.path) else {
                            continue
                        }
                        if let cg = Self.decodeAspectThumbnailCGImage(at: fileURL, maxPixel: 360) {
                            results.append((entry.path, cg))
                        }
                    }
                    return results
                }.value

                guard !Task.isCancelled, self.archiveSessionURL == archiveURL else { return }
                for (path, cg) in decodedBatch {
                    if self.archiveThumbnails[path] == nil {
                        if self.archiveThumbnails.count >= 300, let oldest = self.archiveThumbnailOrder.first {
                            self.archiveThumbnailOrder.removeFirst()
                            self.archiveThumbnails.removeValue(forKey: oldest)
                        }
                        self.archiveThumbnailOrder.append(path)
                    }
                    let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    self.archiveThumbnails[path] = img
                }
                self.refreshVisibleArchiveThumbnails()
                if self.currentArchiveContext?.archiveURL == archiveURL {
                    let loaded = self.archiveThumbnails.count
                    if loaded >= totalImages {
                        self.delegate?.pane(self, didUpdateStatusText: L("压缩包内：\(self.displayedItems.count) 项 · 已全量预加载 \(loaded) 张缩略图", "Inside archive: \(self.displayedItems.count) items · preloaded \(loaded) thumbnails"))
                    } else {
                        self.delegate?.pane(self, didUpdateStatusText: L("压缩包内：\(self.displayedItems.count) 项 · 预加载缩略图 \(loaded)/\(totalImages)…", "Inside archive: \(self.displayedItems.count) items · preloading thumbnails \(loaded)/\(totalImages)…"))
                    }
                }
            }
        }
    }

    nonisolated private static func decodeAspectThumbnailCGImage(at url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    private func refreshVisibleArchiveThumbnails() {
        guard currentArchiveContext != nil else { return }
        switch viewMode {
        case .grid:
            for case let item as PrismGridItem in collectionView.visibleItems() {
                if let ip = collectionView.indexPath(for: item), let file = gridItem(at: ip) {
                    if let thumb = archiveThumbnail(for: file) {
                        item.updateThumbnailIfMatching(path: file.url.path, image: thumb)
                    }
                }
            }
        case .list:
            let nameColIdx = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
            guard nameColIdx >= 0 else { return }
            let vis = tableView.rows(in: tableView.visibleRect)
            guard vis.location >= 0 && vis.length > 0 else { return }
            let endRow = min(displayedItems.count, vis.location + vis.length)
            for row in vis.location..<endRow {
                if let thumb = archiveThumbnail(for: displayedItems[row]),
                   let cell = tableView.view(atColumn: nameColIdx, row: row, makeIfNecessary: false) as? PrismListCellView {
                    cell.imageView?.image = thumb
                }
            }
        case .column:
            let vis = columnTableView.rows(in: columnTableView.visibleRect)
            if vis.location >= 0 && vis.length > 0 {
                let endRow = min(displayedItems.count, vis.location + vis.length)
                for row in vis.location..<endRow {
                    if let thumb = archiveThumbnail(for: displayedItems[row]),
                       let cell = columnTableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView {
                        cell.imageView?.image = thumb
                    }
                }
            }
            if let sel = selectedFileItems().first ?? displayedItems.first {
                updateColumnPreview(for: sel)
            }
        case .gallery:
            for case let item as PrismGridItem in galleryStripCollection.visibleItems() {
                if let ip = galleryStripCollection.indexPath(for: item), ip.item < displayedItems.count {
                    let file = displayedItems[ip.item]
                    if let thumb = archiveThumbnail(for: file) {
                        item.updateThumbnailIfMatching(path: file.url.path, image: thumb)
                    }
                }
            }
            if let sel = selectedFileItems().first ?? displayedItems.first {
                updateGalleryStage(for: sel)
            }
        }
    }

    private func activeScrollView() -> NSScrollView {
        switch viewMode {
        case .list: return tableScroll
        case .grid: return gridScroll
        case .column: return columnTableScroll
        case .gallery: return galleryStripScroll
        }
    }

    private func currentScrollPositionKey() -> String {
        if let ctx = currentArchiveContext {
            return "archive://\(ctx.archiveURL.standardizedFileURL.path)::\(ctx.innerPath)|mode:\(viewMode.rawValue)"
        }
        return "\(currentURL.standardizedFileURL.path)|mode:\(viewMode.rawValue)"
    }

    private func saveCurrentScrollPosition() {
        guard isViewLoaded, hasCompletedInitialLoad else { return }
        let sv = activeScrollView()
        savedScrollPositions[currentScrollPositionKey()] = sv.contentView.bounds.origin
    }

    private func applyScrollOrigin(_ origin: NSPoint, to scrollView: NSScrollView) {
        guard let docView = scrollView.documentView else { return }
        docView.layoutSubtreeIfNeeded()
        let insets = scrollView.contentView.contentInsets
        let clipBounds = scrollView.contentView.bounds
        let docFrame = docView.frame
        let minX = -insets.left
        let maxX = max(minX, docFrame.width - clipBounds.width + insets.right)
        let minY = -insets.top
        let maxY = max(minY, docFrame.height - clipBounds.height + insets.bottom)
        let clamped = NSPoint(
            x: max(minX, min(origin.x, maxX)),
            y: max(minY, min(origin.y, maxY))
        )
        scrollView.contentView.scroll(to: clamped)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func scrollRectToCenter(_ rect: NSRect, in scrollView: NSScrollView) {
        guard let docView = scrollView.documentView, rect.width > 0 || rect.height > 0 else { return }
        docView.layoutSubtreeIfNeeded()
        let clipSize = scrollView.contentView.bounds.size
        let targetOrigin = NSPoint(
            x: rect.midX - clipSize.width * 0.5,
            y: rect.midY - clipSize.height * 0.5
        )
        applyScrollOrigin(targetOrigin, to: scrollView)
    }

    public static func canonicalRevealPathKeys(for url: URL) -> Set<String> {
        var keys: Set<String> = []
        let std = url.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        if !std.isEmpty { keys.insert(std) }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path.precomposedStringWithCanonicalMapping
        if !resolved.isEmpty { keys.insert(resolved) }
        return keys
    }

    public static func canonicalDirectoryEqual(_ a: URL, _ b: URL) -> Bool {
        !canonicalRevealPathKeys(for: a).isDisjoint(with: canonicalRevealPathKeys(for: b))
    }

    /// 导航到目标目录并自动选中、滚动定位到指定文件（供智能搜索双击与外部应用「显示所在目录」路由调用）
    public func reveal(urls: [URL], in directory: URL) {
        let dir = directory.standardizedFileURL
        let dirKeys = Self.canonicalRevealPathKeys(for: dir)
        var targetKeys: Set<String> = []
        for u in urls {
            let keys = Self.canonicalRevealPathKeys(for: u)
            if keys.isDisjoint(with: dirKeys) {
                targetKeys.formUnion(keys)
            }
        }
        // 清除可能遮挡目标文件的工具栏筛选词或颜色标签筛选
        if !filterField.stringValue.isEmpty {
            filterField.stringValue = ""
            inlineSearchRawQuery = ""
        }
        activeColorTagFilter = nil
        pendingRevealDirectory = dir
        pendingRevealPaths = targetKeys

        if currentArchiveContext == nil && virtualViewMode == .none && Self.canonicalDirectoryEqual(currentURL, dir) && hasCompletedInitialLoad {
            if applyPendingRevealSelectionIfNeeded() {
                view.window?.makeKeyAndOrderFront(nil)
                restoreContentFocus()
                updateStatusBar()
                return
            }
            // 若目标文件刚被外部应用（如浏览器下载）写入磁盘尚未刷新进列表，则立即触发一次增量重载，加载完成后自动定位高亮
            loadCurrentDirectory()
            return
        }
        navigateInternal(to: dir, recordHistory: true, transition: .crossFade)
    }

    private func navigateInternal(to url: URL, recordHistory: Bool, transition: NavigationTransition, preserveHierarchyStack: Bool = false) {
        saveCurrentScrollPosition()
        ThumbnailCacheDB.shared.cancelAllPreloads()
        let std = url.standardizedFileURL
        if let expectedDir = pendingRevealDirectory, !Self.canonicalDirectoryEqual(expectedDir, std) {
            pendingRevealPaths.removeAll()
            pendingRevealDirectory = nil
            pendingInlineRenameURL = nil
        }
        if recordHistory && currentArchiveContext == nil && std != currentURL {
            historyBack.append(currentURL)
            historyForward.removeAll()
        }
        if !preserveHierarchyStack {
            hierarchyDescendStack.removeAll()
        }
        if currentArchiveContext != nil || archiveSessionURL != nil {
            cleanupArchiveBrowseSession()
        }
        if currentRemoteContext != nil {
            currentRemoteContext = nil
            remoteItemsBySyntheticPath.removeAll()
        }
        updateContextActionBanner()
        cancelInlineRename()
        inlineSearchGeneration &+= 1
        inlineSpotlightService.cancel()
        inlineSearchRawQuery = ""
        activeColorTagFilter = nil
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        virtualViewMode = .none
        currentArchiveContext = nil
        currentURL = std
        let currentColIDs = tableView.tableColumns.map(\.identifier.rawValue)
        if currentColIDs != activeVisibleColumnIDs {
            rebuildTableColumns()
        }
        let dirSort = theme.effectiveSort(for: std.path)
        sortColumnID = dirSort.columnID
        sortAscending = dirSort.ascending
        tableView.sortDescriptors = [NSSortDescriptor(key: sortColumnID, ascending: sortAscending)]
        if theme.rememberNavigationHistory {
            theme.recordNavigationPath(std.path)
        }
        isEditingPathField = false
        refreshPathFieldDisplay()
        updatePathControl(url: std)
        delegate?.paneDidBecomeActive(self)
        delegate?.pane(self, didChangeDirectory: std)
        playNavigationTransition(transition)
        startDirectoryWatcher(for: std)
        loadCurrentDirectory()
    }

    /// 为压缩包内虚拟项目或 Time Machine 只读快照返回正确的系统图标
    private func archiveIcon(for item: FileItem) -> NSImage? {
        if item.utiIdentifier == TimeMachineVolumeService.snapshotUTI {
            let cfg = NSImage.SymbolConfiguration(pointSize: 32, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.systemTeal]))
            if let img = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: L("Time Machine 快照", "Time Machine Snapshot"))?.withSymbolConfiguration(cfg) {
                return img
            }
        }
        guard item.archivePath != nil else { return nil }
        if item.isDirectory {
            return NSWorkspace.shared.icon(for: .folder)
        }
        let ext = item.url.pathExtension.lowercased()
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext) {
            return NSWorkspace.shared.icon(for: ut)
        }
        return NSWorkspace.shared.icon(for: .data)
    }

    private func promptArchivePassword(
        for archiveURL: URL,
        retryMessage: String? = nil,
        confirmTitle: String = L("解锁浏览", "Unlock & Browse"),
        purpose: String = L("浏览其内容", "browse its contents")
    ) -> String? {
        let alert = NSAlert()
        alert.messageText = L("加密压缩包需要密码", "Encrypted Archive Requires Password")
        alert.informativeText = retryMessage ?? L("请输入「\(archiveURL.lastPathComponent)」的解压密码以\(purpose)：", "Enter the password for \"\(archiveURL.lastPathComponent)\" to \(purpose):")
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: L("取消", "Cancel"))
        let pwField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        pwField.placeholderString = L("输入压缩包密码", "Enter archive password")
        alert.accessoryView = pwField
        alert.window.initialFirstResponder = pwField
        if alert.runModal() == .alertFirstButtonReturn {
            let pw = pwField.stringValue
            return pw.isEmpty ? nil : pw
        }
        return nil
    }

    public func navigateIntoArchive(archiveURL: URL, innerPath: String) {
        stopDirectoryWatcher()
        saveCurrentScrollPosition()
        ThumbnailCacheDB.shared.cancelAllPreloads()
        activeColorTagFilter = nil
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        virtualViewMode = .none
        currentRemoteContext = nil
        remoteItemsBySyntheticPath.removeAll()
        currentArchiveContext = ArchiveVirtualPath(archiveURL: archiveURL, innerPath: innerPath)
        isEditingPathField = false
        refreshPathFieldDisplay()
        updatePathControl(url: archiveURL)
        updateContextActionBanner()
        playNavigationTransition(.drillIn)
        let savedPw = ArchivePasswordStore.shared.password(for: archiveURL)
        loadGeneration += 1
        let gen = loadGeneration
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                ArchiveService.listFolderDetailed(archiveURL: archiveURL, innerDirectory: innerPath, password: savedPw)
            }.value
            guard let self, self.loadGeneration == gen else { return }
            if result.requiresPassword {
                let retryMsg = savedPw != nil ? L("密码不正确，请重新输入「\(archiveURL.lastPathComponent)」的解压密码：", "Incorrect password. Please re-enter the password for \"\(archiveURL.lastPathComponent)\":") : nil
                if let pw = self.promptArchivePassword(for: archiveURL, retryMessage: retryMsg) {
                    ArchivePasswordStore.shared.setPassword(pw, for: archiveURL)
                    self.navigateIntoArchive(archiveURL: archiveURL, innerPath: innerPath)
                } else {
                    self.currentArchiveContext = nil
                    self.isEditingPathField = false
                    self.refreshPathFieldDisplay()
                    self.updatePathControl(url: self.currentURL)
                    self.updateContextActionBanner()
                    self.delegate?.pane(self, didUpdateStatusText: L("已取消打开加密压缩包", "Cancelled opening encrypted archive"))
                }
                return
            }
            self.startArchiveSessionPreloadIfNeeded(for: archiveURL)
            self.hasCompletedInitialLoad = true
            self.shouldRestoreScrollOnReload = true
            self.allItems = result.items
            self.applyFilterAndSort()
            let preloadedCount = self.archiveThumbnails.count
            if preloadedCount > 0 {
                self.delegate?.pane(self, didUpdateStatusText: L("压缩包内：\(result.items.count) 项 · 已预加载 \(preloadedCount) 张缩略图", "Inside archive: \(result.items.count) items · preloaded \(preloadedCount) thumbnails"))
            } else {
                self.delegate?.pane(self, didUpdateStatusText: L("压缩包内：\(result.items.count) 项 · 正在后台预加载缩略图…", "Inside archive: \(result.items.count) items · preloading thumbnails in background…"))
            }
        }
    }

    @objc public func refresh() {
        saveCurrentScrollPosition()
        switch virtualViewMode {
        case .recents:
            navigateToRecents()
            return
        case .unifiedTrash:
            navigateToUnifiedTrash()
            return
        case .colorTag(let tag):
            virtualViewMode = .none
            navigateToGlobalColorTag(tag)
            return
        case .rating(let minStars, let label):
            virtualViewMode = .none
            navigateToGlobalRating(minStars: minStars, label: label)
            return
        case .ratingSet(let stars):
            virtualViewMode = .none
            navigateToGlobalRatingSet(stars)
            return
        case .none:
            break
        }
        if let rctx = currentRemoteContext {
            navigateIntoRemote(provider: rctx.provider, remotePath: rctx.currentPath)
        } else if let ctx = currentArchiveContext {
            navigateIntoArchive(archiveURL: ctx.archiveURL, innerPath: ctx.innerPath)
        } else {
            loadCurrentDirectory()
        }
    }

    private func loadCurrentDirectory() {
        let targetURL = currentURL
        let showHidden = theme.showHiddenFiles
        let netPolicy = NetworkVolumeGuard.shared.policy(for: targetURL)
        updateNetworkFastPathBanner(for: targetURL, policy: netPolicy)
        updateContextActionBanner()
        let needsComment = (activeVisibleColumnIDs.contains("comment") || (theme.groupByKind && theme.gridGroupCustomColumnID == "comment")) && !netPolicy.skipXattrAndSpotlightComments
        let calcFolderSizes = theme.calculateFolderSizes && !netPolicy.skipAutoFolderSize
        let skipGitScan = netPolicy.skipGitStatusScan
        loadGeneration += 1
        let gen = loadGeneration

        let currentThemeSnapshot = theme
        Task { @MainActor [weak self] in
            let loadResult: (items: [FileItem], permissionDenied: Bool, timeMachineNote: String?) = await Task.detached(priority: .userInitiated) {
                autoreleasepool {
                    let fm = FileManager.default
                    let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
                    var urls: [URL] = []
                    var dirPermDenied = false
                    do {
                        urls = try fm.contentsOfDirectory(
                            at: targetURL,
                            includingPropertiesForKeys: Array(FileItem.resourceKeys),
                            options: options
                        )
                    } catch let err as NSError {
                        if (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError)
                            || (err.domain == NSPOSIXErrorDomain && (err.code == Int(EPERM) || err.code == Int(EACCES))) {
                            dirPermDenied = true
                        }
                    }
                    if currentThemeSnapshot.hideSystemJunkFiles {
                        urls.removeAll { currentThemeSnapshot.shouldIgnoreSystemJunk(filename: $0.lastPathComponent) }
                    }

                    // 当外置卷根目录为空或受保护时，检测是否为 APFS / HFS+ Time Machine 备份卷并枚举备份日期与快照
                    if urls.isEmpty && TimeMachineVolumeService.isMountedVolumeRoot(targetURL) {
                        let tmResult = TimeMachineVolumeService.inspectVolume(
                            at: targetURL,
                            directoryReadPermissionDenied: dirPermDenied
                        )
                        if !tmResult.items.isEmpty {
                            return (tmResult.items, false, nil)
                        }
                        if tmResult.isTimeMachineVolume {
                            return ([], tmResult.permissionDenied, tmResult.diagnosticMessage)
                        }
                    }

                    // 访问 /Applications 时自动合并 /System/Applications（内置系统应用如 App Store、计算器、日历等）并按名称去重
                    if targetURL.standardizedFileURL.path == "/Applications" {
                        let sysAppsURL = URL(fileURLWithPath: "/System/Applications")
                        let sysURLs = (try? fm.contentsOfDirectory(
                            at: sysAppsURL,
                            includingPropertiesForKeys: Array(FileItem.resourceKeys),
                            options: options
                        )) ?? []
                        var seenNames = Set(urls.map { $0.lastPathComponent.lowercased() })
                        for u in sysURLs {
                            let key = u.lastPathComponent.lowercased()
                            if seenNames.insert(key).inserted {
                                urls.append(u)
                            }
                        }
                    }

                    var list = urls.map { url -> FileItem in
                        var item = FileItem.from(url: url, includePosix: true, includeComment: needsComment)
                        if calcFolderSizes && item.isDirectory && !item.isPackage,
                           let cached = FolderSizeCache.shared.cachedDetailedSize(for: url.standardizedFileURL.path) {
                            item.size = cached.logical
                            item.allocatedSize = cached.physical
                        }
                        if !item.isDirectory,
                           let cachedMedia = MediaProbeService.cachedInMemory(for: url, modificationDate: item.modificationDate, fileSize: item.size) {
                            item.mediaMetadata = cachedMedia
                        }
                        return item
                    }

                    if !skipGitScan {
                        let gitMap = GitService.lightweightStatusMap(for: targetURL)
                        if !gitMap.isEmpty {
                            for i in list.indices {
                                if let badge = gitMap[list[i].url.standardizedFileURL.path] {
                                    list[i].gitStatus = badge
                                }
                            }
                        }
                        // 零子进程读取子目录 .git/HEAD，即使当前父目录不是 Git 仓库，也直接显示每个 Git 项目的当前分支
                        for i in list.indices where list[i].isDirectory && !list[i].isPackage {
                            if let branch = GitService.detectChildRepoBranch(at: list[i].url) {
                                list[i].gitSummary = branch
                            }
                        }
                    }
                    return (list, dirPermDenied, nil)
                }
            }.value
            guard let self, self.loadGeneration == gen else { return }
            let items = loadResult.items
            let stateChanged = (self.directoryLoadPermissionDenied != loadResult.permissionDenied)
                || (self.currentDirectoryTimeMachineNote != loadResult.timeMachineNote)
            self.directoryLoadPermissionDenied = loadResult.permissionDenied
            self.currentDirectoryTimeMachineNote = loadResult.timeMachineNote
            let isUnchanged = self.hasCompletedInitialLoad && !stateChanged && Self.itemListsHaveSameContent(self.allItems, items)
            self.hasCompletedInitialLoad = true
            if isUnchanged {
                if self.applyPendingRevealSelectionIfNeeded() {
                    self.view.window?.makeKeyAndOrderFront(nil)
                    self.restoreContentFocus()
                }
                self.updateStatusBar()
                return
            }
            self.shouldRestoreScrollOnReload = true
            self.allItems = items
            self.applyFilterAndSort()
            self.updateStatusBar()
            self.delegate?.pane(self, didReloadDirectoryContents: targetURL)
            self.enrichVisibleMediaColumnsIfNeeded(generation: gen)
            self.enrichVisibleAddonColumnsIfNeeded(generation: gen)
            self.refreshGitStatusesLightweight(forceChildDirtyCheck: true)
            self.computePackageSizesAsync(generation: gen)
            if calcFolderSizes {
                self.computeFolderSizesAsync(generation: gen)
            }
        }
    }

    // MARK: - 网络卷防卡死快路径横幅

    private func configureNetworkFastPathBanner(in root: NSView) {
        networkFastPathBanner.translatesAutoresizingMaskIntoConstraints = false
        networkFastPathBanner.wantsLayer = true
        networkFastPathBanner.layer?.cornerRadius = 6
        networkFastPathBanner.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.11).cgColor
        networkFastPathBanner.isHidden = true
        root.addSubview(networkFastPathBanner)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
        iconView.contentTintColor = .systemBlue

        networkFastPathLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        networkFastPathLabel.textColor = .labelColor
        networkFastPathLabel.lineBreakMode = .byTruncatingMiddle
        networkFastPathLabel.translatesAutoresizingMaskIntoConstraints = false

        networkFastPathToggleBtn.bezelStyle = .rounded
        networkFastPathToggleBtn.controlSize = .mini
        networkFastPathToggleBtn.target = self
        networkFastPathToggleBtn.action = #selector(handleToggleNetworkFastPathPreview)
        networkFastPathToggleBtn.translatesAutoresizingMaskIntoConstraints = false

        networkFastPathBanner.addSubview(iconView)
        networkFastPathBanner.addSubview(networkFastPathLabel)
        networkFastPathBanner.addSubview(networkFastPathToggleBtn)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: networkFastPathBanner.leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: networkFastPathBanner.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            networkFastPathLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            networkFastPathLabel.trailingAnchor.constraint(lessThanOrEqualTo: networkFastPathToggleBtn.leadingAnchor, constant: -8),
            networkFastPathLabel.centerYAnchor.constraint(equalTo: networkFastPathBanner.centerYAnchor),

            networkFastPathToggleBtn.trailingAnchor.constraint(equalTo: networkFastPathBanner.trailingAnchor, constant: -8),
            networkFastPathToggleBtn.centerYAnchor.constraint(equalTo: networkFastPathBanner.centerYAnchor)
        ])
    }

    private func updateNetworkFastPathBanner(for url: URL, policy: NetworkVolumePolicy) {
        let info = NetworkVolumeGuard.shared.inspect(url)
        guard info.isNetworkVolume, currentRemoteContext == nil, currentArchiveContext == nil else {
            currentNetworkMountPoint = nil
            networkFastPathBanner.isHidden = true
            networkFastPathBannerHeightConstraint?.constant = 0
            return
        }
        currentNetworkMountPoint = info.mountPoint
        let fsTag = info.fsTypeName.uppercased()
        let previewAllowed = NetworkVolumeGuard.shared.isPreviewAllowed(forMountPoint: info.mountPoint)
        if previewAllowed {
            networkFastPathLabel.stringValue = L(
                "网络卷快路径 (\(fsTag)) · 已临时开启预览/深度扫描 · 传输仍自动过滤 .DS_Store / ._*",
                "Network Fast-Path (\(fsTag)) · Previews enabled for session · Transfers still filter .DS_Store / ._*"
            )
            networkFastPathToggleBtn.title = L("恢复极速", "Restore Fast-Path")
        } else {
            networkFastPathLabel.stringValue = L(
                "网络卷极速模式 (\(fsTag)) · 已跳过慢速缩略图/Git/Spotlight 扫描 · 防 Error -36",
                "Network Fast-Path (\(fsTag)) · Skipped slow thumbnail/Git/Spotlight scans · Anti-Error -36"
            )
            networkFastPathToggleBtn.title = L("允许预览", "Allow Previews")
        }
        networkFastPathBanner.isHidden = false
        networkFastPathBannerHeightConstraint?.constant = 28
    }

    @objc private func handleToggleNetworkFastPathPreview() {
        guard let mp = currentNetworkMountPoint else { return }
        let currentlyAllowed = NetworkVolumeGuard.shared.isPreviewAllowed(forMountPoint: mp)
        NetworkVolumeGuard.shared.setAllowPreview(!currentlyAllowed, forMountPoint: mp)
        let policy = NetworkVolumeGuard.shared.policy(for: currentURL)
        updateNetworkFastPathBanner(for: currentURL, policy: policy)
        if !currentlyAllowed {
            triggerDirectoryThumbnailPreload()
        }
        loadCurrentDirectory()
    }

    // MARK: - 远程服务器 / 压缩包内快捷操作条

    private func configureContextActionBanner(in root: NSView) {
        contextActionBanner.translatesAutoresizingMaskIntoConstraints = false
        contextActionBanner.wantsLayer = true
        contextActionBanner.layer?.cornerRadius = 6
        contextActionBanner.isHidden = true
        root.addSubview(contextActionBanner)

        contextActionIcon.translatesAutoresizingMaskIntoConstraints = false
        contextActionLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        contextActionLabel.textColor = .labelColor
        contextActionLabel.lineBreakMode = .byTruncatingMiddle
        contextActionLabel.translatesAutoresizingMaskIntoConstraints = false

        contextActionButtonsStack.orientation = .horizontal
        contextActionButtonsStack.spacing = 6
        contextActionButtonsStack.alignment = .centerY
        contextActionButtonsStack.translatesAutoresizingMaskIntoConstraints = false

        contextActionBanner.addSubview(contextActionIcon)
        contextActionBanner.addSubview(contextActionLabel)
        contextActionBanner.addSubview(contextActionButtonsStack)

        NSLayoutConstraint.activate([
            contextActionIcon.leadingAnchor.constraint(equalTo: contextActionBanner.leadingAnchor, constant: 8),
            contextActionIcon.centerYAnchor.constraint(equalTo: contextActionBanner.centerYAnchor),
            contextActionIcon.widthAnchor.constraint(equalToConstant: 14),
            contextActionIcon.heightAnchor.constraint(equalToConstant: 14),

            contextActionLabel.leadingAnchor.constraint(equalTo: contextActionIcon.trailingAnchor, constant: 6),
            contextActionLabel.trailingAnchor.constraint(lessThanOrEqualTo: contextActionButtonsStack.leadingAnchor, constant: -8),
            contextActionLabel.centerYAnchor.constraint(equalTo: contextActionBanner.centerYAnchor),

            contextActionButtonsStack.trailingAnchor.constraint(equalTo: contextActionBanner.trailingAnchor, constant: -8),
            contextActionButtonsStack.centerYAnchor.constraint(equalTo: contextActionBanner.centerYAnchor)
        ])
    }

    private func makeContextBannerButton(title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .mini
        return btn
    }

    private func updateContextActionBanner() {
        for view in contextActionButtonsStack.arrangedSubviews {
            contextActionButtonsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        if let rctx = currentRemoteContext {
            networkFastPathBanner.isHidden = true
            networkFastPathBannerHeightConstraint?.constant = 0
            contextActionBanner.layer?.backgroundColor = NSColor.systemIndigo.withAlphaComponent(0.11).cgColor
            contextActionIcon.image = NSImage(systemSymbolName: "externaldrive.connected.to.line.below", accessibilityDescription: nil)
            contextActionIcon.contentTintColor = .systemIndigo
            contextActionLabel.stringValue = L(
                "远程会话 · \(rctx.bookmark.name) (\(rctx.bookmark.proto.displayName)) · 支持拖入上传",
                "Remote · \(rctx.bookmark.name) (\(rctx.bookmark.proto.displayName)) · Drop files to upload"
            )
            contextActionButtonsStack.addArrangedSubview(makeContextBannerButton(title: L("上传…", "Upload…"), action: #selector(ctxRemoteUploadFiles)))
            contextActionButtonsStack.addArrangedSubview(makeContextBannerButton(title: L("新建文件夹", "New Folder"), action: #selector(ctxRemoteNewFolder)))
            contextActionButtonsStack.addArrangedSubview(makeContextBannerButton(title: L("刷新", "Refresh"), action: #selector(ctxContextBannerRefresh)))
            contextActionButtonsStack.addArrangedSubview(makeContextBannerButton(title: L("断开", "Disconnect"), action: #selector(ctxRemoteDisconnect)))
            contextActionBanner.isHidden = false
            contextActionBannerHeightConstraint?.constant = 28
            return
        }
        if let actx = currentArchiveContext {
            networkFastPathBanner.isHidden = true
            networkFastPathBannerHeightConstraint?.constant = 0
            let support = ArchiveMutationService.editSupport(for: actx.archiveURL)
            contextActionBanner.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.11).cgColor
            contextActionIcon.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: nil)
            contextActionIcon.contentTintColor = .systemOrange
            switch support {
            case .zipWritable, .sevenZipWritable:
                contextActionLabel.stringValue = L(
                    "可编辑压缩包 · \(actx.archiveURL.lastPathComponent) · 支持拖入添加与原地重命名/删除",
                    "Editable Archive · \(actx.archiveURL.lastPathComponent) · Drop files to add, rename or delete"
                )
                contextActionButtonsStack.addArrangedSubview(makeContextBannerButton(title: L("添加文件…", "Add Files…"), action: #selector(ctxArchiveAddFiles)))
                contextActionButtonsStack.addArrangedSubview(makeContextBannerButton(title: L("新建文件夹", "New Folder"), action: #selector(ctxArchiveNewFolder)))
            case .readOnly(let reason):
                contextActionLabel.stringValue = L(
                    "只读压缩包 · \(actx.archiveURL.lastPathComponent) · \(reason)",
                    "Read-Only Archive · \(actx.archiveURL.lastPathComponent) · \(reason)"
                )
            }
            contextActionButtonsStack.addArrangedSubview(makeContextBannerButton(title: L("全部解压", "Extract All"), action: #selector(ctxArchiveExtractAllCurrent)))
            contextActionBanner.isHidden = false
            contextActionBannerHeightConstraint?.constant = 28
            return
        }
        contextActionBanner.isHidden = true
        contextActionBannerHeightConstraint?.constant = 0
    }

    @objc private func ctxContextBannerRefresh() {
        refresh()
    }

    /// 每 1 秒轻量轮询当前标签页的 Git 状态与子仓库分支，仅在发生变化时局部刷新（无闪烁、低开销）
    private func startGitAutoRefreshTimer() {
        gitAutoRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshGitStatusesLightweight()
            }
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        gitAutoRefreshTimer = timer
    }

    private func refreshGitStatusesLightweight(forceChildDirtyCheck: Bool = false) {
        guard NSApp.isActive, let win = view.window, win.isVisible else { return }
        guard currentArchiveContext == nil, virtualViewMode == .none else { return }
        guard !NetworkVolumeGuard.shared.policy(for: currentURL).skipGitStatusScan else { return }
        guard !allItems.isEmpty, !isRefreshingGitStatuses else { return }

        isRefreshingGitStatuses = true
        let targetURL = currentURL
        let targetStd = targetURL.standardizedFileURL
        let dirURLs = allItems.filter { $0.isDirectory && !$0.isPackage }.map(\.url)
        let isSameDir = (lastChildRepoDirtyCheckURL?.standardizedFileURL == targetStd)
        let shouldCheckChildDirty = forceChildDirtyCheck || !isSameDir || Date().timeIntervalSince(lastChildRepoDirtyCheckTime) >= 3.0
        let cachedChildDirtyMap = isSameDir ? lastChildRepoDirtyMap : [:]

        Task.detached(priority: .utility) { [weak self] in
            var gitMap = GitService.lightweightStatusMap(for: targetURL)
            var childBranches: [String: String] = [:]
            var childRepoURLs: [(URL, String)] = []
            for dirURL in dirURLs {
                if let branch = GitService.detectChildRepoBranch(at: dirURL) {
                    let stdPath = dirURL.standardizedFileURL.path
                    childBranches[stdPath] = branch
                    childRepoURLs.append((dirURL, stdPath))
                }
            }

            var childDirtyMap = cachedChildDirtyMap
            if shouldCheckChildDirty && !childRepoURLs.isEmpty {
                let scanTargets = Array(childRepoURLs.prefix(32))
                final class DirtyMapBox: @unchecked Sendable {
                    let lock = NSLock()
                    var map: [String: GitFileBadge] = [:]
                }
                let box = DirtyMapBox()
                DispatchQueue.concurrentPerform(iterations: scanTargets.count) { idx in
                    let (repoURL, stdPath) = scanTargets[idx]
                    let status = GitService.detectChildRepoDirtyStatus(at: repoURL)
                    if status != .clean {
                        box.lock.lock()
                        box.map[stdPath] = status
                        box.lock.unlock()
                    }
                }
                childDirtyMap = box.map
            }

            for (stdPath, dirtyStatus) in childDirtyMap {
                if gitMap[stdPath] == nil || gitMap[stdPath] == .clean {
                    gitMap[stdPath] = dirtyStatus
                }
                if let baseBranch = childBranches[stdPath] {
                    let tag = (dirtyStatus == .conflict) ? "!" : "M"
                    childBranches[stdPath] = "\(baseBranch) · \(tag)"
                }
            }

            let finalGitMap = gitMap
            let finalChildBranches = childBranches
            let finalChildDirtyMap = childDirtyMap
            let didRefreshDirty = shouldCheckChildDirty
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRefreshingGitStatuses = false
                if didRefreshDirty && self.currentURL.standardizedFileURL == targetStd {
                    self.lastChildRepoDirtyCheckURL = targetStd
                    self.lastChildRepoDirtyCheckTime = Date()
                    self.lastChildRepoDirtyMap = finalChildDirtyMap
                }
                self.applyLightweightGitUpdates(gitMap: finalGitMap, childBranches: finalChildBranches, expectedURL: targetURL)
            }
        }
    }

    private func applyLightweightGitUpdates(
        gitMap: [String: GitFileBadge],
        childBranches: [String: String],
        expectedURL: URL
    ) {
        guard currentURL.standardizedFileURL == expectedURL.standardizedFileURL,
              currentArchiveContext == nil,
              virtualViewMode == .none else { return }

        var changedPaths: [String: (GitFileBadge, String?)] = [:]
        for i in allItems.indices {
            let stdPath = allItems[i].url.standardizedFileURL.path
            let newStatus = gitMap[stdPath] ?? .clean
            let newSummary = childBranches[stdPath]
            if allItems[i].gitStatus != newStatus || allItems[i].gitSummary != newSummary {
                allItems[i].gitStatus = newStatus
                allItems[i].gitSummary = newSummary
                changedPaths[allItems[i].url.path] = (newStatus, newSummary)
            }
        }
        guard !changedPaths.isEmpty else { return }

        var changedDisplayRows = IndexSet()
        for idx in displayedItems.indices {
            if let updated = changedPaths[displayedItems[idx].url.path] {
                displayedItems[idx].gitStatus = updated.0
                displayedItems[idx].gitSummary = updated.1
                changedDisplayRows.insert(idx)
            }
        }
        for sIdx in groupedGridSections.indices {
            for iIdx in groupedGridSections[sIdx].items.indices {
                if let updated = changedPaths[groupedGridSections[sIdx].items[iIdx].url.path] {
                    groupedGridSections[sIdx].items[iIdx].gitStatus = updated.0
                    groupedGridSections[sIdx].items[iIdx].gitSummary = updated.1
                }
            }
        }

        if !changedDisplayRows.isEmpty {
            if viewMode == .list {
                let gitCol = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("gitStatus"))
                if gitCol >= 0 {
                    tableView.reloadData(forRowIndexes: changedDisplayRows, columnIndexes: IndexSet(integer: gitCol))
                }
            } else if viewMode == .grid {
                for item in collectionView.visibleItems() {
                    if let gridItem = item as? PrismGridItem {
                        for (path, info) in changedPaths {
                            gridItem.updateGitBadgeIfMatching(path: path, status: info.0, summary: info.1)
                        }
                    }
                }
            }
        }
    }

    /// 异步补全未被 Spotlight 索引的 .app 等软件包真实体积（独立于文件夹大小开关，4 路并发分批回填，零闪烁局部刷新）
    private func computePackageSizesAsync(generation: Int) {
        let targets = allItems.filter { $0.isPackage && !$0.isSymlink && $0.archivePath == nil && $0.size <= 0 }
        guard !targets.isEmpty else { return }

        Task { @MainActor [weak self] in
            var lastSortTime = Date.distantPast
            var pendingResort = false
            let batchSize = 4
            var offset = 0

            while offset < targets.count {
                guard let self, self.loadGeneration == generation else { return }
                let end = min(offset + batchSize, targets.count)
                let batch = Array(targets[offset..<end])
                offset = end

                let results: [(id: String, path: String, logical: Int64, physical: Int64)] = await Task.detached(priority: .utility) {
                    await withTaskGroup(of: (String, String, Int64, Int64)?.self) { group in
                        for pkg in batch {
                            let id = pkg.id
                            let url = pkg.url
                            let modDate = pkg.modificationDate
                            group.addTask {
                                if Task.isCancelled { return nil }
                                let sz = PackageSizeCache.shared.computeFallback(for: url, modificationDate: modDate)
                                if Task.isCancelled { return nil }
                                return (id, url.path, sz.logical, sz.physical)
                            }
                        }
                        var collected: [(String, String, Int64, Int64)] = []
                        for await r in group {
                            if let r { collected.append(r) }
                        }
                        return collected
                    }
                }.value

                guard self.loadGeneration == generation else { return }
                var updatedRows = IndexSet()
                var updatedPaths: [String: (logical: Int64, physical: Int64)] = [:]

                for r in results {
                    if let idx = self.allItems.firstIndex(where: { $0.id == r.id }) {
                        self.allItems[idx].size = r.logical
                        self.allItems[idx].allocatedSize = r.physical
                    }
                    if let dIdx = self.displayedItems.firstIndex(where: { $0.id == r.id }) {
                        self.displayedItems[dIdx].size = r.logical
                        self.displayedItems[dIdx].allocatedSize = r.physical
                        updatedRows.insert(dIdx)
                    }
                    updatedPaths[r.path] = (r.logical, r.physical)
                }

                if !updatedPaths.isEmpty {
                    for sIdx in self.groupedGridSections.indices {
                        for iIdx in self.groupedGridSections[sIdx].items.indices {
                            let p = self.groupedGridSections[sIdx].items[iIdx].url.path
                            if let sz = updatedPaths[p] {
                                self.groupedGridSections[sIdx].items[iIdx].size = sz.logical
                                self.groupedGridSections[sIdx].items[iIdx].allocatedSize = sz.physical
                            }
                        }
                    }

                    if self.sortColumnID == "size" {
                        pendingResort = true
                        if Date().timeIntervalSince(lastSortTime) >= 0.30 {
                            lastSortTime = Date()
                            pendingResort = false
                            self.applyFilterAndSort()
                        }
                    } else if self.viewMode == .list, !updatedRows.isEmpty {
                        let sizeColIdx = self.tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("size"))
                        if sizeColIdx >= 0 {
                            self.tableView.reloadData(forRowIndexes: updatedRows, columnIndexes: IndexSet(integer: sizeColIdx))
                        }
                    } else if self.viewMode == .grid {
                        for item in self.collectionView.visibleItems() {
                            if let gridItem = item as? PrismGridItem {
                                for (p, sz) in updatedPaths {
                                    gridItem.updateSizeIfMatching(path: p, size: sz.logical)
                                }
                            }
                        }
                    }

                    if let previewPath = self.columnPreviewCurrentURL?.path,
                       let updatedItem = self.allItems.first(where: { $0.url.path == previewPath }),
                       updatedPaths[previewPath] != nil {
                        let mod = updatedItem.modificationDate.map { self.dateFormatter.string(from: $0) } ?? "--"
                        let logicalStr = ByteCountFormatter.string(fromByteCount: updatedItem.size, countStyle: .file)
                        let diskStr = ByteCountFormatter.string(fromByteCount: max(updatedItem.allocatedSize, updatedItem.size), countStyle: .file)
                        let verSegment = FileItem.bundleVersionInfo(for: updatedItem.url).map { L("版本 \($0.compactDisplayString)  ·  ", "v\($0.compactDisplayString)  ·  ") } ?? ""
                        self.columnPreviewMeta.stringValue = L("\(updatedItem.kindDescription)  ·  \(verSegment)\(logicalStr)  ·  修改于 \(mod)", "\(updatedItem.kindDescription)  ·  \(verSegment)\(logicalStr)  ·  Modified \(mod)")
                        let body = self.columnPreviewBasicBody.stringValue
                        if let lineRange = body.range(of: "(?:大小：|Size: )[^\n]+", options: .regularExpression) {
                            self.columnPreviewBasicBody.stringValue = body.replacingCharacters(in: lineRange, with: L("大小：\(logicalStr)（磁盘占用 \(diskStr)）", "Size: \(logicalStr) (\(diskStr) on disk)"))
                        }
                    }

                    let selectedPaths = Set(self.selectedFileItems().map(\.url.path))
                    if !selectedPaths.isDisjoint(with: updatedPaths.keys) {
                        self.updateStatusBar()
                    }
                }
            }

            if let self, self.loadGeneration == generation, pendingResort {
                self.applyFilterAndSort()
            }
        }
    }

    /// 异步计算当前目录下各文件夹的总大小（可在设置中开关，自动跳过云端未下载文件，支持目录切换协作取消与批量节流重排）
    private func computeFolderSizesAsync(generation: Int) {
        let dirs = allItems.filter { $0.isDirectory && !$0.isPackage && !$0.isSymlink && $0.size <= 0 }
        guard !dirs.isEmpty else { return }
        let targets = Array(dirs.prefix(80))
        let totalTargets = targets.count
        let reportTaskProgress = totalTargets >= 3
        let taskID = "folder-size-\(ObjectIdentifier(self).hashValue)"
        let dirTitle = currentURL.lastPathComponent.isEmpty ? currentURL.path : currentURL.lastPathComponent

        Task { @MainActor [weak self] in
            if reportTaskProgress, let initialSelf = self {
                initialSelf.delegate?.pane(initialSelf, didUpdateTaskProgress: StatusBarTaskItem(
                    id: taskID,
                    kind: L("文件夹大小", "Folder Sizes"),
                    title: L("统计「\(dirTitle)」子目录容量", "Calculating subfolder sizes in \"\(dirTitle)\""),
                    detail: L("准备计算 \(totalTargets) 个文件夹", "Preparing to calculate \(totalTargets) folders"),
                    completed: 0,
                    total: totalTargets,
                    isFinished: false,
                    tone: .loading
                ))
            }
            var lastSortTime = Date.distantPast
            var pendingResort = false
            var completedCount = 0
            for dir in targets {
                guard let self, self.loadGeneration == generation else { return }
                let url = dir.url
                let worker = Task.detached(priority: .utility) {
                    FolderSizeCache.shared.computeDetailedSize(for: url)
                }
                guard let computed = await worker.value else {
                    completedCount += 1
                    continue
                }
                guard self.loadGeneration == generation else {
                    worker.cancel()
                    return
                }
                completedCount += 1
                if let idx = self.allItems.firstIndex(where: { $0.id == dir.id }) {
                    self.allItems[idx].size = computed.logical
                    self.allItems[idx].allocatedSize = computed.physical
                }
                for sIdx in self.groupedGridSections.indices {
                    for iIdx in self.groupedGridSections[sIdx].items.indices where self.groupedGridSections[sIdx].items[iIdx].id == dir.id {
                        self.groupedGridSections[sIdx].items[iIdx].size = computed.logical
                        self.groupedGridSections[sIdx].items[iIdx].allocatedSize = computed.physical
                    }
                }
                if let dIdx = self.displayedItems.firstIndex(where: { $0.id == dir.id }) {
                    self.displayedItems[dIdx].size = computed.logical
                    self.displayedItems[dIdx].allocatedSize = computed.physical
                    if self.sortColumnID == "size" {
                        pendingResort = true
                        if Date().timeIntervalSince(lastSortTime) >= 0.25 {
                            lastSortTime = Date()
                            pendingResort = false
                            self.applyFilterAndSort()
                        }
                    } else if self.viewMode == .list {
                        let sizeColIdx = self.tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("size"))
                        if sizeColIdx >= 0 {
                            self.tableView.reloadData(forRowIndexes: IndexSet(integer: dIdx), columnIndexes: IndexSet(integer: sizeColIdx))
                        }
                    }
                }
                if self.columnPreviewCurrentURL?.path == url.path {
                    let logicalStr = ByteCountFormatter.string(fromByteCount: computed.logical, countStyle: .file)
                    let physStr = ByteCountFormatter.string(fromByteCount: computed.physical, countStyle: .file)
                    let body = self.columnPreviewBasicBody.stringValue
                    if let lineRange = body.range(of: "(?:大小：|Size: )[^\n]+", options: .regularExpression) {
                        self.columnPreviewBasicBody.stringValue = body.replacingCharacters(in: lineRange, with: L("大小：\(logicalStr)（磁盘占用 \(physStr)）", "Size: \(logicalStr) (\(physStr) on disk)"))
                    }
                }
                if self.selectedFileItems().contains(where: { $0.url.path == url.path }) {
                    self.updateStatusBar()
                }
                if reportTaskProgress {
                    self.delegate?.pane(self, didUpdateTaskProgress: StatusBarTaskItem(
                        id: taskID,
                        kind: L("文件夹大小", "Folder Sizes"),
                        title: L("统计「\(dirTitle)」子目录容量", "Calculating subfolder sizes in \"\(dirTitle)\""),
                        detail: dir.name,
                        completed: completedCount,
                        total: totalTargets,
                        isFinished: false,
                        tone: .loading
                    ))
                }
            }
            if let self, self.loadGeneration == generation {
                if pendingResort {
                    self.applyFilterAndSort()
                }
                if reportTaskProgress {
                    self.delegate?.pane(self, didUpdateTaskProgress: StatusBarTaskItem(
                        id: taskID,
                        kind: L("文件夹大小", "Folder Sizes"),
                        title: L("「\(dirTitle)」子目录容量统计完成", "Finished calculating subfolder sizes in \"\(dirTitle)\""),
                        detail: L("已完成 \(totalTargets) 个文件夹", "Completed \(totalTargets) folders"),
                        completed: totalTargets,
                        total: totalTargets,
                        fraction: 1.0,
                        isFinished: true,
                        tone: .success
                    ))
                }
            }
        }
    }

    private func enrichVisibleMediaColumnsIfNeeded(generation: Int) {
        let mediaCols = ColumnDefinition.mediaColumnIDs
        let isGroupingByMedia = theme.groupByKind && mediaCols.contains(theme.gridGroupCustomColumnID ?? "")
        let needsMedia = activeVisibleColumnIDs.contains { mediaCols.contains($0) } || isGroupingByMedia
        guard needsMedia else { return }

        // 优先探测当前视口内可见行，再探测全目录其余未缓存的媒体文件（彻底取消 120 项上限）
        let snapshot = displayedItems
        var prioritized: [(id: String, url: URL)] = []
        var seenIDs = Set<String>()

        if viewMode == .list, !snapshot.isEmpty {
            let visRange = tableView.rows(in: tableView.visibleRect)
            if visRange.location >= 0 && visRange.length > 0 {
                let endIdx = min(snapshot.count, visRange.location + visRange.length)
                for idx in visRange.location..<endIdx {
                    let item = snapshot[idx]
                    if !item.isDirectory && item.mediaMetadata == nil && MediaProbeService.isProbeableExtension(item.fileExtension) {
                        if seenIDs.insert(item.id).inserted {
                            prioritized.append((item.id, item.url))
                        }
                    }
                }
            }
        }
        for item in snapshot where !item.isDirectory && item.mediaMetadata == nil && MediaProbeService.isProbeableExtension(item.fileExtension) {
            if seenIDs.insert(item.id).inserted {
                prioritized.append((item.id, item.url))
            }
        }
        guard !prioritized.isEmpty else { return }

        let needsResortOrRegroup = mediaCols.contains(sortColumnID) || isGroupingByMedia
        let maxConcurrent = 6
        let batchFlushSize = 16

        Task { @MainActor [weak self] in
            var pendingBatch: [String: MediaMetadata] = [:]
            var anyUpdated = false

            @MainActor func flushBatch(_ batch: [String: MediaMetadata], forceResort: Bool) {
                guard !batch.isEmpty, let self, self.loadGeneration == generation else { return }
                anyUpdated = true
                for i in self.allItems.indices {
                    if let m = batch[self.allItems[i].id] {
                        self.allItems[i].mediaMetadata = m.mergingExtraFields(from: self.allItems[i].mediaMetadata)
                    }
                }
                if needsResortOrRegroup {
                    if forceResort {
                        self.applyFilterAndSort()
                    } else {
                        // 排序/分组模式下也先原位刷新可见单元格，最后统一重排避免剧烈跳动
                        self.applyMediaUpdatesInPlace(batch)
                    }
                } else {
                    self.applyMediaUpdatesInPlace(batch)
                }
            }

            guard let initialSelf = self else { return }
            let totalProbeCount = prioritized.count
            let probeTaskID = "media-probe-\(ObjectIdentifier(initialSelf).hashValue)"
            let dirTitle = initialSelf.currentURL.lastPathComponent
            var probedCount = 0
            if totalProbeCount >= 4 {
                initialSelf.delegate?.pane(initialSelf, didUpdateTaskProgress: StatusBarTaskItem(
                    id: probeTaskID,
                    kind: L("媒体解析", "Media Probe"),
                    title: L("解析「\(dirTitle)」媒体属性", "Probing media metadata in \"\(dirTitle)\""),
                    detail: L("正在提取时长、编码与分辨率…", "Extracting duration, codecs, and resolution…"),
                    completed: 0,
                    total: totalProbeCount,
                    isFinished: false,
                    tone: .media
                ))
            }

            await withTaskGroup(of: (String, MediaMetadata?).self) { group in
                var nextIdx = 0
                let initialCount = min(maxConcurrent, prioritized.count)
                for _ in 0..<initialCount {
                    let target = prioritized[nextIdx]
                    nextIdx += 1
                    group.addTask(priority: .userInitiated) {
                        (target.id, await MediaProbeService.probeAsync(url: target.url))
                    }
                }

                while let (itemID, maybeMeta) = await group.next() {
                    probedCount += 1
                    if let maybeMeta {
                        pendingBatch[itemID] = maybeMeta
                    }
                    guard let self, self.loadGeneration == generation else {
                        group.cancelAll()
                        break
                    }
                    if nextIdx < prioritized.count {
                        let target = prioritized[nextIdx]
                        nextIdx += 1
                        group.addTask(priority: .utility) {
                            (target.id, await MediaProbeService.probeAsync(url: target.url))
                        }
                    }
                    if pendingBatch.count >= batchFlushSize {
                        let toFlush = pendingBatch
                        pendingBatch.removeAll(keepingCapacity: true)
                        flushBatch(toFlush, forceResort: false)
                        if totalProbeCount >= 4 {
                            self.delegate?.pane(self, didUpdateTaskProgress: StatusBarTaskItem(
                                id: probeTaskID,
                                kind: L("媒体解析", "Media Probe"),
                                title: L("解析「\(dirTitle)」媒体属性", "Probing media metadata in \"\(dirTitle)\""),
                                detail: L("已解析 \(probedCount) / \(totalProbeCount) 个媒体文件", "Probed \(probedCount) / \(totalProbeCount) media files"),
                                completed: probedCount,
                                total: totalProbeCount,
                                isFinished: false,
                                tone: .media
                            ))
                        }
                    }
                }
            }

            if !pendingBatch.isEmpty {
                flushBatch(pendingBatch, forceResort: needsResortOrRegroup)
            } else if anyUpdated && needsResortOrRegroup {
                self?.applyFilterAndSort()
            }
            if let self, totalProbeCount >= 4 {
                self.delegate?.pane(self, didUpdateTaskProgress: StatusBarTaskItem(
                    id: probeTaskID,
                    kind: L("媒体解析", "Media Probe"),
                    title: L("解析「\(dirTitle)」媒体属性", "Probing media metadata in \"\(dirTitle)\""),
                    detail: L("全部媒体属性已缓存在内存中", "All media metadata cached in memory"),
                    completed: totalProbeCount,
                    total: totalProbeCount,
                    fraction: 1.0,
                    isFinished: true,
                    tone: .success
                ))
            }
        }
    }

    /// Addon Platform v2：仅当用户显式勾选了 `addon:*` 自定义列时，按批次异步填充插件列值（严禁逐文件 fork、云盘零下载）
    private func enrichVisibleAddonColumnsIfNeeded(generation: Int) {
        let activeAddonCols = activeVisibleColumnIDs.filter { ColumnDefinition.isAddonColumnID($0) }
        guard !activeAddonCols.isEmpty else { return }
        let matchedPairs: [(colID: String, plugin: PrismPluginManifest)] = activeAddonCols.compactMap { colID in
            guard let plugin = PluginManager.shared.columnPlugin(forColumnID: colID) else { return nil }
            return (colID, plugin)
        }
        guard !matchedPairs.isEmpty else { return }

        let targetItems = displayedItems.filter { $0.archivePath == nil && !$0.isDirectory }
        guard !targetItems.isEmpty else { return }
        let cwd = currentURL
        let urls = targetItems.map(\.url)

        Task { @MainActor [weak self] in
            for pair in matchedPairs {
                guard let self, self.loadGeneration == generation else { return }
                let colID = pair.colID
                let plugin = pair.plugin
                let valuesByPath: [String: String] = await Task.detached(priority: .utility) {
                    PluginManager.shared.executeColumnPluginBatch(plugin, fileURLs: urls, currentDirectory: cwd)
                }.value
                guard self.loadGeneration == generation, !valuesByPath.isEmpty else { continue }
                self.applyAddonColumnUpdatesInPlace(columnID: colID, valuesByPath: valuesByPath)
                if self.sortColumnID == colID {
                    self.applyFilterAndSort()
                }
            }
        }
    }

    private func applyAddonColumnUpdatesInPlace(columnID: String, valuesByPath: [String: String]) {
        for i in allItems.indices {
            if let val = valuesByPath[allItems[i].url.path] {
                var meta = allItems[i].mediaMetadata ?? MediaMetadata()
                meta.extraFields[columnID] = val
                allItems[i].mediaMetadata = meta
            }
        }
        var updatedRows = IndexSet()
        for idx in displayedItems.indices {
            if let val = valuesByPath[displayedItems[idx].url.path] {
                var meta = displayedItems[idx].mediaMetadata ?? MediaMetadata()
                meta.extraFields[columnID] = val
                displayedItems[idx].mediaMetadata = meta
                updatedRows.insert(idx)
            }
        }
        guard !updatedRows.isEmpty, viewMode == .list else { return }
        if let colIdx = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == columnID }) {
            tableView.reloadData(forRowIndexes: updatedRows, columnIndexes: IndexSet(integer: colIdx))
        }
    }

    /// 零闪烁原位更新已探测出的媒体属性列（不重置滚动位置、不打断当前选中项；合并保留 Addon v2 extraFields 并同步 allItems）
    private func applyMediaUpdatesInPlace(_ updates: [String: MediaMetadata]) {
        for i in allItems.indices {
            if let m = updates[allItems[i].id] {
                allItems[i].mediaMetadata = m.mergingExtraFields(from: allItems[i].mediaMetadata)
            }
        }
        var updatedRows = IndexSet()
        for idx in displayedItems.indices {
            if let m = updates[displayedItems[idx].id] {
                displayedItems[idx].mediaMetadata = m.mergingExtraFields(from: displayedItems[idx].mediaMetadata)
                updatedRows.insert(idx)
            }
        }
        guard !updatedRows.isEmpty else { return }
        if viewMode == .list {
            let mediaCols = ColumnDefinition.mediaColumnIDs
            var colIndices = IndexSet()
            for (colIdx, col) in tableView.tableColumns.enumerated() where mediaCols.contains(col.identifier.rawValue) {
                colIndices.insert(colIdx)
            }
            if !colIndices.isEmpty {
                tableView.reloadData(forRowIndexes: updatedRows, columnIndexes: colIndices)
            }
        } else if viewMode == .grid && !theme.gridSubtitleFields.isEmpty {
            collectionView.reloadData()
        }
    }

    private func applyFilterAndSort() {
        let raw = filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        inlineSearchGeneration &+= 1
        let gen = inlineSearchGeneration
        inlineSpotlightService.cancel()
        inlineSearchRawQuery = raw

        var filtered: [FileItem]
        var preserveRelevanceOrder = false

        if raw.isEmpty {
            filtered = allItems
        } else if raw.hasPrefix("/") && raw.count > 1 {
            let pattern = raw.hasSuffix("/") && raw.count > 2 ? String(raw.dropFirst().dropLast()) : String(raw.dropFirst())
            if !SmartImageRuleScorer.isPotentiallyCatastrophicRegex(pattern),
               let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                filtered = allItems.filter { item in
                    let range = NSRange(item.name.startIndex..., in: item.name)
                    return regex.firstMatch(in: item.name, range: range) != nil
                }
            } else {
                filtered = allItems
            }
        } else if currentArchiveContext != nil || theme.inlineSearchScope == .currentFolder {
            // 默认仅搜索当前目录：使用 FastSearchEngine 精确分层排序（完全匹配 > 前缀 > 子串）
            preserveRelevanceOrder = true
            let localMap = Dictionary(allItems.map { ($0.url.standardizedFileURL.path, $0) }, uniquingKeysWith: { first, _ in first })
            let fastCandidates = allItems.map { SearchCandidate(url: $0.url, isDirectory: $0.isDirectory, size: $0.size) }
            let fastHits = FastSearchEngine().search(query: raw, in: fastCandidates, limit: max(allItems.count, 200))
            filtered = fastHits.compactMap { localMap[$0.candidate.url.standardizedFileURL.path] }
        } else {
            // 智能综合（全局搜索）：融合当前目录 + 全盘极速索引 + Vision 语义 + Spotlight，按规范路径智能去重
            preserveRelevanceOrder = true
            let localMap = Dictionary(allItems.map { ($0.url.standardizedFileURL.path, $0) }, uniquingKeysWith: { first, _ in first })
            let fastCandidates = allItems.map { SearchCandidate(url: $0.url, isDirectory: $0.isDirectory, size: $0.size) }
            let fastHits = FastSearchEngine().search(query: raw, in: fastCandidates, limit: 150)
            let everythingHits = EverythingIndexService.shared.search(query: raw, limit: 120)
            let visionHits = VisionSemanticIndexer.shared.indexedImageCount() > 0
                ? VisionSemanticIndexer.shared.search(query: raw, limit: 60)
                : []
            let merged = UnifiedSearchMerger.merge(
                query: raw,
                currentFolderURL: currentURL,
                fastHits: fastHits,
                everythingHits: everythingHits,
                spotlightHits: [],
                visionHits: visionHits,
                limit: 220
            )
            filtered = hydrateUnifiedSearchHits(merged, localMap: localMap)

            // 第二阶段：异步合并 Spotlight 全文结果（自动与现有结果去重，不打断浏览）
            let folderSnapshot = currentURL
            let localItemsSnapshot = allItems
            let expectedVirtualMode = virtualViewMode
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                guard let self,
                      self.inlineSearchGeneration == gen,
                      self.virtualViewMode == expectedVirtualMode,
                      self.virtualViewMode == .none,
                      self.currentURL == folderSnapshot else { return }
                let currentRaw = self.filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard currentRaw == raw, !currentRaw.isEmpty else { return }
                self.inlineSpotlightService.search(keyword: raw, scopeURLs: nil, limit: 80) { [weak self] spotHits in
                    guard let self,
                          self.inlineSearchGeneration == gen,
                          self.virtualViewMode == expectedVirtualMode,
                          self.virtualViewMode == .none,
                          self.currentURL == folderSnapshot else { return }
                    let latestRaw = self.filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard latestRaw == raw else { return }
                    let mergedAll = UnifiedSearchMerger.merge(
                        query: raw,
                        currentFolderURL: folderSnapshot,
                        fastHits: fastHits,
                        everythingHits: everythingHits,
                        spotlightHits: spotHits,
                        visionHits: visionHits,
                        limit: 240
                    )
                    let map = Dictionary(localItemsSnapshot.map { ($0.url.standardizedFileURL.path, $0) }, uniquingKeysWith: { first, _ in first })
                    var hydrated = self.hydrateUnifiedSearchHits(mergedAll, localMap: map)
                    if let tagFilter = self.activeColorTagFilter {
                        hydrated = hydrated.filter { item in
                            item.finderTags.contains { FinderTagEntry.tagName($0, matches: tagFilter) }
                        }
                    }
                    let prevSelectedIDs = Set(self.selectedFileItems().map(\.id))
                    if !prevSelectedIDs.isEmpty {
                        self.pendingSelectionIDOverride = prevSelectedIDs
                    }
                    self.displayedItems = hydrated
                    self.rebuildGroupedGridSections()
                    self.reloadActiveView()
                    self.updateStatusBar()
                }
            }
        }

        if let tagFilter = activeColorTagFilter {
            filtered = filtered.filter { item in
                item.finderTags.contains { FinderTagEntry.tagName($0, matches: tagFilter) }
            }
        }

        if preserveRelevanceOrder {
            displayedItems = filtered
        } else {
            displayedItems = filtered.sorted {
                ColumnDefinition.compare($0, $1, by: sortColumnID, ascending: sortAscending, foldersFirst: theme.foldersFirst)
            }
        }
        rebuildGroupedGridSections()
        reloadActiveView()
    }

    private func refreshInlineSearchScopeUI() {
        switch theme.inlineSearchScope {
        case .currentFolder:
            filterField.placeholderString = L("当前目录（/正则/）", "Current Folder (/regex/)")
            filterField.toolTip = L("当前仅搜索本目录（点击或右键放大镜可切换全局搜索）", "Searching current folder only (Click or right-click magnifier for global)")
        case .smartGlobal:
            filterField.placeholderString = L("智能全局（/正则/）", "Smart Global (/regex/)")
            filterField.toolTip = L("当前为智能综合全局搜索（点击或右键放大镜可切回当前目录）", "Smart global search active (Click or right-click magnifier for current folder)")
        }
        filterField.searchMenuTemplate = buildInlineSearchScopeMenu()
    }

    private func buildInlineSearchScopeMenu() -> NSMenu {
        let menu = NSMenu(title: L("搜索范围", "Search Scope"))
        let header = NSMenuItem(title: L("工具栏搜索框范围（全局持久保存）", "Toolbar Search Scope (Saved Globally)"), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        for scope in InlineSearchScope.allCases {
            let item = NSMenuItem(title: scope.localizedName, action: #selector(selectInlineSearchScope(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = scope.rawValue
            item.state = (theme.inlineSearchScope == scope) ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func selectInlineSearchScope(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let scope = InlineSearchScope(rawValue: raw) else { return }
        guard theme.inlineSearchScope != scope else { return }
        self.theme = ThemeConfig.update { $0.inlineSearchScope = scope }
        refreshInlineSearchScopeUI()
        if !filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            applyFilterAndSort()
            updateStatusBar()
        }
        delegate?.pane(self, didUpdateStatusText: L("工具栏搜索已永久切换为：\(scope.localizedName)", "Toolbar search scope set to: \(scope.localizedName)"))
    }

    private func hydrateUnifiedSearchHits(_ hits: [UnifiedSearchHit], localMap: [String: FileItem]) -> [FileItem] {
        var result: [FileItem] = []
        result.reserveCapacity(hits.count)
        let fm = FileManager.default
        for hit in hits {
            let stdPath = hit.url.standardizedFileURL.path
            if let existing = localMap[stdPath] {
                result.append(existing)
            } else if fm.fileExists(atPath: stdPath) {
                result.append(FileItem.from(url: hit.url, includePosix: false, includeComment: false))
            }
        }
        return result
    }

    /// 识别 macOS 截屏与录屏（优先检查 Spotlight 原生扩展属性 com.apple.metadata:kMDItemIsScreenCapture，辅以常见中英文命名前缀回退）
    private static func isMacOSScreenCapture(url: URL, name: String) -> Bool {
        if getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, XATTR_NOFOLLOW) > 0 {
            return true
        }
        let lower = name.lowercased()
        if lower.hasPrefix("screenshot ") || lower.hasPrefix("screen shot ") || lower.hasPrefix("截屏") || lower.hasPrefix("屏幕快照") || lower.hasPrefix("screen recording ") || lower.hasPrefix("屏幕录制") || lower.hasPrefix("录屏") || lower.contains("screen recording ") {
            return true
        }
        return false
    }

    private static func kindGroupInfo(for item: FileItem, separateCaptures: Bool) -> (order: Int, title: String) {
        let ext = item.url.pathExtension.lowercased()
        let docOrDevPackages: Set<String> = ["rtfd", "pages", "numbers", "key", "xcodeproj", "xcworkspace"]
        if ext == "app" || ext == "prefpane" || ext == "pkg" || ext == "mpkg" || (item.isPackage && !docOrDevPackages.contains(ext)) {
            return (1, L("应用程序", "Applications"))
        }
        if item.isDirectory && !docOrDevPackages.contains(ext) {
            return (0, L("文件夹", "Folders"))
        }
        if ["png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "avif", "tiff", "tif", "bmp", "svg", "psd", "raw", "dng", "icns", "ico"].contains(ext) {
            if separateCaptures && isMacOSScreenCapture(url: item.url, name: item.name) {
                return (2, L("截屏", "Screenshots"))
            }
            return (3, L("图像", "Images"))
        }
        if ["mp4", "mov", "mkv", "avi", "webm", "m4v", "ts", "mts", "m2ts", "flv", "wmv", "mpg", "mpeg", "3gp"].contains(ext) {
            if separateCaptures && isMacOSScreenCapture(url: item.url, name: item.name) {
                return (4, L("录屏", "Screen Recordings"))
            }
            return (5, L("视频", "Videos"))
        }
        if ["mp3", "wav", "flac", "aac", "m4a", "ogg", "opus", "aiff", "wma"].contains(ext) {
            return (6, L("音频", "Audio"))
        }
        if ext == "pdf" {
            return (7, L("PDF 文稿", "PDF Documents"))
        }
        if ["xlsx", "xls", "csv", "tsv", "numbers", "ods"].contains(ext) {
            return (8, L("电子表格", "Spreadsheets"))
        }
        if ["pptx", "ppt", "key", "odp"].contains(ext) {
            return (9, L("演示文稿", "Presentations"))
        }
        if ["txt", "md", "markdown", "rtf", "rtfd", "doc", "docx", "pages", "odt", "srt", "ass", "vtt", "epub", "log", "tex"].contains(ext) {
            return (10, L("文稿", "Documents"))
        }
        if ["swift", "py", "java", "kt", "js", "ts", "tsx", "jsx", "c", "cpp", "cc", "h", "hpp", "m", "mm", "rs", "go", "rb", "php", "sh", "zsh", "bash", "json", "yaml", "yml", "toml", "xml", "html", "css", "scss", "sql", "plist", "ipynb", "xcodeproj", "xcworkspace", "gradle", "cmake"].contains(ext) {
            return (11, L("开发者", "Developer"))
        }
        if ["zip", "cbz", "rar", "cbr", "7z", "tar", "gz", "bz2", "xz", "tgz", "zst", "dmg", "iso"].contains(ext) {
            return (12, L("压缩包与映像", "Archives & Disk Images"))
        }
        if ["blend", "pmx", "pmd", "fbx", "obj", "glb", "gltf", "usd", "usdz", "stl", "vmd", "vpd", "ai", "fig", "sketch"].contains(ext) {
            return (13, L("3D 与设计素材", "3D & Design Assets"))
        }
        if ["ttf", "otf", "woff", "woff2", "ttc"].contains(ext) {
            return (14, L("字体", "Fonts"))
        }
        return (15, L("其他", "Other"))
    }

    private static func dateGroupInfo(for date: Date?, now: Date, calendar: Calendar) -> (order: Int, title: String) {
        guard let date else { return (99, L("日期未知", "Unknown Date")) }
        if calendar.isDateInToday(date) { return (0, L("今天", "Today")) }
        if calendar.isDateInYesterday(date) { return (1, L("昨天", "Yesterday")) }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 999
        if days <= 7 { return (2, L("过去 7 天", "Previous 7 Days")) }
        if days <= 30 { return (3, L("过去 30 天", "Previous 30 Days")) }
        let curYear = calendar.component(.year, from: now)
        let itemYear = calendar.component(.year, from: date)
        if itemYear == curYear {
            let month = calendar.component(.month, from: date)
            return (20 - month, L("\(curYear) 年 \(month) 月", "\(curYear)-\(String(format: "%02d", month))"))
        }
        return (max(21, 3000 - itemYear), L("\(itemYear) 年", "\(itemYear)"))
    }

    private static func groupInfo(for item: FileItem, mode: GridGroupByMode, separateCaptures: Bool, now: Date, calendar: Calendar) -> (order: Int, title: String) {
        switch mode {
        case .kind:
            return kindGroupInfo(for: item, separateCaptures: separateCaptures)
        case .dateModified:
            return dateGroupInfo(for: item.modificationDate, now: now, calendar: calendar)
        case .dateCreated:
            return dateGroupInfo(for: item.creationDate, now: now, calendar: calendar)
        case .size:
            if item.isDirectory && !item.isPackage { return (0, L("文件夹", "Folders")) }
            let s = item.size
            if s >= 1_073_741_824 { return (1, L("超大文件（≥ 1 GB）", "Huge (≥ 1 GB)")) }
            if s >= 104_857_600 { return (2, L("大文件（100 MB – 1 GB）", "Large (100 MB – 1 GB)")) }
            if s >= 10_485_760 { return (3, L("中大文件（10 MB – 100 MB）", "Medium-Large (10 MB – 100 MB)")) }
            if s >= 1_048_576 { return (4, L("中等文件（1 MB – 10 MB）", "Medium (1 MB – 10 MB)")) }
            if s >= 102_400 { return (5, L("较小文件（100 KB – 1 MB）", "Small (100 KB – 1 MB)")) }
            if s > 0 { return (6, L("微小文件（< 100 KB）", "Tiny (< 100 KB)")) }
            return (7, L("空文件（0 B）", "Empty (0 B)"))
        case .tags:
            let deduped = FileMetadataTagService.deduplicatedTagNames(item.finderTags)
            if let first = deduped.first, !first.isEmpty {
                let stdColor = FinderTagColor.color(forTagName: first)
                if stdColor != .none {
                    let disp = stdColor.localizedName
                    return (stdColor.sortOrder, L("标签：\(disp)", "Tag: \(disp)"))
                }
                let disp = FileMetadataTagService.localizedTagDisplayName(for: first)
                return (50, L("标签：\(disp)", "Tag: \(disp)"))
            }
            return (999, L("无颜色标签", "Untagged"))
        case .rating:
            let stars = max(0, min(5, item.starRating))
            if stars > 0 {
                return (6 - stars, String(repeating: "★", count: stars) + L("（\(stars) 星）", " (\(stars)★)"))
            }
            return (10, L("未评分", "Unrated"))
        }
    }

    private func rebuildGroupedGridSections() {
        guard theme.groupByKind else {
            groupedGridSections = []
            return
        }
        let separateCaptures = theme.separateScreenshotsAndRecordings
        let mode = theme.gridGroupMode
        let customColID = theme.gridGroupCustomColumnID
        let now = Date()
        let calendar = Calendar.current
        var buckets: [String: (order: Int, title: String, items: [FileItem])] = [:]
        for item in displayedItems {
            let info: (order: Int, title: String)
            if let customColID, !customColID.isEmpty {
                info = ColumnDefinition.customColumnGroupInfo(for: item, columnID: customColID, now: now, calendar: calendar)
            } else {
                info = Self.groupInfo(for: item, mode: mode, separateCaptures: separateCaptures, now: now, calendar: calendar)
            }
            let key = "\(info.order)::\(info.title)"
            if var existing = buckets[key] {
                existing.items.append(item)
                buckets[key] = existing
            } else {
                buckets[key] = (info.order, info.title, [item])
            }
        }
        groupedGridSections = buckets.values
            .sorted { lhs, rhs in
                if lhs.order != rhs.order { return lhs.order < rhs.order }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            .map { ($0.title, $0.items) }
    }

    private func activePrimaryFileView() -> NSView {
        switch viewMode {
        case .list: return tableView
        case .grid: return collectionView
        case .column: return columnTableView
        case .gallery: return galleryStripCollection
        }
    }

    private func reconfigureVisibleGridItem(_ item: FileItem, at indexPath: IndexPath, in targetCollection: NSCollectionView) {
        guard let gridItem = targetCollection.item(at: indexPath) as? PrismGridItem else { return }
        let isMainGrid = (targetCollection === self.collectionView)
        gridItem.configure(
            with: item,
            archiveThumbnail: archiveThumbnail(for: item),
            archiveIcon: archiveIcon(for: item),
            showFolderThumbnails: theme.showFolderThumbnails,
            gridSubtitleFields: isMainGrid ? theme.gridSubtitleFields : [],
            dateFormatter: dateFormatter
        )
    }

    /// 按刷新前的旧视图快照解析真实被选中的项目 ID 及它们在旧快照中的索引，
    /// 既杜绝旧行号误映射到顶上来的同数量新项目，又能在全部选中项被移走/删除时精确聚焦到最后一个选中项的下一个存活项。
    private func previouslyRenderedSelection() -> (ids: Set<String>, flatIndices: IndexSet) {
        switch viewMode {
        case .list:
            var ids = Set<String>()
            var indices = IndexSet()
            for row in tableView.selectedRowIndexes where row >= 0 && row < renderedItemsSnapshot.count {
                ids.insert(renderedItemsSnapshot[row].id)
                indices.insert(row)
            }
            return (ids, indices)
        case .column:
            var ids = Set<String>()
            var indices = IndexSet()
            for row in columnTableView.selectedRowIndexes where row >= 0 && row < renderedItemsSnapshot.count {
                ids.insert(renderedItemsSnapshot[row].id)
                indices.insert(row)
            }
            return (ids, indices)
        case .gallery:
            var ids = Set<String>()
            var indices = IndexSet()
            for idx in galleryStripCollection.selectionIndexPaths where idx.item >= 0 && idx.item < renderedItemsSnapshot.count {
                ids.insert(renderedItemsSnapshot[idx.item].id)
                indices.insert(idx.item)
            }
            return (ids, indices)
        case .grid:
            if !renderedGroupedSectionSignature.isEmpty {
                var ids = Set<String>()
                for idx in collectionView.selectionIndexPaths {
                    guard idx.section >= 0 && idx.section < renderedGroupedSectionSignature.count else { continue }
                    let secIDs = renderedGroupedSectionSignature[idx.section].itemIDs
                    if idx.item >= 0 && idx.item < secIDs.count {
                        ids.insert(secIDs[idx.item])
                    }
                }
                var indices = IndexSet()
                for (i, item) in renderedItemsSnapshot.enumerated() where ids.contains(item.id) {
                    indices.insert(i)
                }
                return (ids, indices)
            }
            var ids = Set<String>()
            var indices = IndexSet()
            for idx in collectionView.selectionIndexPaths where idx.item >= 0 && idx.item < renderedItemsSnapshot.count {
                ids.insert(renderedItemsSnapshot[idx.item].id)
                indices.insert(idx.item)
            }
            return (ids, indices)
        }
    }

    private func restoreSelection(byIDs targetIDs: Set<String>, fallbackNextID: String? = nil) {
        guard !targetIDs.isEmpty else { return }
        var effectiveIDs = targetIDs
        let survivingMatch = displayedItems.contains { effectiveIDs.contains($0.id) }
        let usedFallback: Bool
        if !survivingMatch, let nextID = fallbackNextID {
            effectiveIDs = [nextID]
            usedFallback = true
        } else {
            usedFallback = false
        }
        switch viewMode {
        case .list:
            let rows = IndexSet(displayedItems.enumerated().compactMap { idx, item in
                effectiveIDs.contains(item.id) ? idx : nil
            })
            if rows.isEmpty {
                if !tableView.selectedRowIndexes.isEmpty {
                    tableView.deselectAll(nil)
                }
            } else {
                if tableView.selectedRowIndexes != rows {
                    tableView.selectRowIndexes(rows, byExtendingSelection: false)
                }
                if usedFallback, let firstRow = rows.first {
                    tableView.scrollRowToVisible(firstRow)
                }
            }
        case .grid:
            var ips = Set<IndexPath>()
            if theme.groupByKind {
                for (sIdx, sec) in groupedGridSections.enumerated() {
                    let limit = visibleItemCount(forSection: sIdx)
                    for (iIdx, item) in sec.items.enumerated() where iIdx < limit && effectiveIDs.contains(item.id) {
                        ips.insert(IndexPath(item: iIdx, section: sIdx))
                    }
                }
            } else {
                for (idx, item) in displayedItems.enumerated() where effectiveIDs.contains(item.id) {
                    ips.insert(IndexPath(item: idx, section: 0))
                }
            }
            if ips.isEmpty {
                if !collectionView.selectionIndexPaths.isEmpty {
                    collectionView.deselectAll(nil)
                }
            } else {
                if collectionView.selectionIndexPaths != ips {
                    collectionView.selectionIndexPaths = ips
                }
                if usedFallback {
                    collectionView.scrollToItems(at: ips, scrollPosition: .nearestHorizontalEdge)
                }
            }
        case .column:
            let rows = IndexSet(displayedItems.enumerated().compactMap { idx, item in
                effectiveIDs.contains(item.id) ? idx : nil
            })
            if rows.isEmpty {
                if !columnTableView.selectedRowIndexes.isEmpty {
                    columnTableView.deselectAll(nil)
                }
            } else {
                if columnTableView.selectedRowIndexes != rows {
                    columnTableView.selectRowIndexes(rows, byExtendingSelection: false)
                }
                if usedFallback, let firstRow = rows.first {
                    columnTableView.scrollRowToVisible(firstRow)
                }
            }
        case .gallery:
            let ips = Set(displayedItems.enumerated().compactMap { idx, item in
                effectiveIDs.contains(item.id) ? IndexPath(item: idx, section: 0) : nil
            })
            if ips.isEmpty {
                if !galleryStripCollection.selectionIndexPaths.isEmpty {
                    galleryStripCollection.deselectAll(nil)
                }
            } else {
                if galleryStripCollection.selectionIndexPaths != ips {
                    galleryStripCollection.selectionIndexPaths = ips
                }
                if usedFallback {
                    galleryStripCollection.scrollToItems(at: ips, scrollPosition: .centeredHorizontally)
                }
            }
        }
    }

    /// 原地更新单个或多个已编辑文件（颜色标签、备注、权限等），零全量刷新闪烁、不丢选中与焦点
    private func updateItemsInPlace(urls: [URL]) {
        guard !urls.isEmpty else { return }
        let targetPaths = Set(urls.map { $0.standardizedFileURL.path })
        var didChangeAny = false
        for idx in allItems.indices {
            let existing = allItems[idx]
            guard existing.archivePath == nil else { continue }
            let stdPath = existing.url.standardizedFileURL.path
            guard targetPaths.contains(stdPath) else { continue }
            guard FileManager.default.fileExists(atPath: existing.url.path) else { continue }
            var updated = FileItem.from(url: existing.url, includePosix: true, includeComment: true, refreshMetadata: true)
            updated.mediaMetadata = existing.mediaMetadata
            updated.gitStatus = existing.gitStatus
            updated.gitSummary = existing.gitSummary
            updated.childItemCount = existing.childItemCount
            updated.sha256Hash = existing.sha256Hash
            allItems[idx] = updated
            didChangeAny = true
        }
        if didChangeAny {
            applyFilterAndSort()
            updateStatusBar()
        } else {
            refresh()
        }
    }

    /// 原地应用单文件重命名，继承媒体元数据缓存并保持新文件选中与焦点，彻底避免全目录刷新闪烁
    private func applyInPlaceRename(oldURL: URL, newURL: URL) {
        let oldStd = oldURL.standardizedFileURL.path
        var updated = FileItem.from(url: newURL, includePosix: true, includeComment: true)
        if let idx = allItems.firstIndex(where: { $0.archivePath == nil && $0.url.standardizedFileURL.path == oldStd }) {
            let oldItem = allItems[idx]
            updated.mediaMetadata = oldItem.mediaMetadata
            updated.gitStatus = oldItem.gitStatus
            updated.gitSummary = oldItem.gitSummary
            updated.childItemCount = oldItem.childItemCount
            updated.sha256Hash = oldItem.sha256Hash
            if let media = oldItem.mediaMetadata {
                MediaProbeService.storeInMemory(media, for: newURL, modificationDate: updated.modificationDate, fileSize: updated.size)
            }
            allItems[idx] = updated
            pendingSelectionIDOverride = [updated.id]
            applyFilterAndSort()
            updateStatusBar()
        } else {
            pendingSelectionIDOverride = [updated.id]
            refresh()
        }
        view.window?.makeFirstResponder(activePrimaryFileView())
    }

    private func reloadActiveView() {
        let key = currentScrollPositionKey()
        let groupTag = theme.groupByKind ? "\(theme.gridGroupMode.rawValue)::\(theme.gridGroupCustomColumnID ?? "")" : "off"
        let currentContextKey = "\(key)::\(viewMode.rawValue)::grp=\(groupTag)"
        let sameContext = (currentContextKey == renderedContextKey) && !renderedItemsSnapshot.isEmpty

        let activeView = activePrimaryFileView()
        let currentResponder = view.window?.firstResponder as? NSView
        let wasFocused = (currentResponder === activeView) || (currentResponder?.isDescendant(of: activeView) == true)

        let preservedSelectionIDs: Set<String>
        let fallbackNextSelectionID: String?
        if let override = pendingSelectionIDOverride {
            preservedSelectionIDs = override
            fallbackNextSelectionID = nil
            pendingSelectionIDOverride = nil
        } else if sameContext {
            let prev = previouslyRenderedSelection()
            preservedSelectionIDs = prev.ids
            fallbackNextSelectionID = IncrementalListDiff.nextSurvivingSelectionID(
                oldIDs: renderedItemsSnapshot.map(\.id),
                selectedOldIndices: prev.flatIndices,
                newIDs: displayedItems.map(\.id)
            )
        } else {
            preservedSelectionIDs = []
            fallbackNextSelectionID = nil
        }

        let restoreTarget: NSPoint?
        let wasExplicitScrollRestore: Bool
        if shouldRestoreScrollOnReload {
            shouldRestoreScrollOnReload = false
            wasExplicitScrollRestore = !sameContext
            if sameContext {
                restoreTarget = activeScrollView().contentView.bounds.origin
            } else {
                let sv = activeScrollView()
                let clipInsets = sv.contentView.contentInsets
                let defaultTop = NSPoint(x: -clipInsets.left, y: -clipInsets.top)
                restoreTarget = savedScrollPositions[key] ?? defaultTop
            }
        } else if hasCompletedInitialLoad {
            wasExplicitScrollRestore = false
            restoreTarget = activeScrollView().contentView.bounds.origin
        } else {
            wasExplicitScrollRestore = false
            restoreTarget = nil
        }

        let diff = sameContext
            ? IncrementalListDiff.compute(old: renderedItemsSnapshot, new: displayedItems)
            : .fullReload

        let newGroupedSignature: [(title: String, itemIDs: [String])] = (viewMode == .grid && theme.groupByKind)
            ? currentVisibleGroupedSectionSignature()
            : []
        let groupedLayoutMatches = (viewMode == .grid && theme.groupByKind)
            && renderedGroupedSectionSignature.count == newGroupedSignature.count
            && zip(renderedGroupedSectionSignature, newGroupedSignature).allSatisfy { $0.title == $1.title && $0.itemIDs == $1.itemIDs }

        var didFullReload = false
        switch viewMode {
        case .list:
            if sameContext && !diff.requiresFullReload && tableView.numberOfRows == renderedItemsSnapshot.count {
                if !diff.removedIndices.isEmpty || !diff.insertedIndices.isEmpty {
                    tableView.beginUpdates()
                    if !diff.removedIndices.isEmpty {
                        tableView.removeRows(at: diff.removedIndices, withAnimation: [])
                    }
                    if !diff.insertedIndices.isEmpty {
                        tableView.insertRows(at: diff.insertedIndices, withAnimation: [])
                    }
                    tableView.endUpdates()
                }
                if !diff.reloadedNewIndices.isEmpty {
                    let allCols = IndexSet(0..<max(0, tableView.numberOfColumns))
                    if !allCols.isEmpty {
                        tableView.reloadData(forRowIndexes: diff.reloadedNewIndices, columnIndexes: allCols)
                    }
                }
            } else {
                tableView.reloadData()
                didFullReload = true
            }
        case .grid:
            if sameContext && !theme.groupByKind && !diff.requiresFullReload && collectionView.numberOfSections == 1 && collectionView.numberOfItems(inSection: 0) == renderedItemsSnapshot.count {
                if !diff.removedIndices.isEmpty || !diff.insertedIndices.isEmpty {
                    let deleteIPs = Set(diff.removedIndices.map { IndexPath(item: $0, section: 0) })
                    let insertIPs = Set(diff.insertedIndices.map { IndexPath(item: $0, section: 0) })
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0
                        collectionView.performBatchUpdates({
                            if !deleteIPs.isEmpty { collectionView.deleteItems(at: deleteIPs) }
                            if !insertIPs.isEmpty { collectionView.insertItems(at: insertIPs) }
                        }, completionHandler: nil)
                    }
                }
                for idx in diff.reloadedNewIndices where idx < displayedItems.count {
                    reconfigureVisibleGridItem(displayedItems[idx], at: IndexPath(item: idx, section: 0), in: collectionView)
                }
            } else if sameContext && theme.groupByKind && groupedLayoutMatches && !diff.requiresFullReload && diff.removedIndices.isEmpty && diff.insertedIndices.isEmpty {
                let changedIDs = Set(diff.reloadedNewIndices.compactMap { $0 < displayedItems.count ? displayedItems[$0].id : nil })
                if !changedIDs.isEmpty {
                    for (sIdx, sec) in groupedGridSections.enumerated() {
                        let limit = visibleItemCount(forSection: sIdx)
                        for (iIdx, item) in sec.items.enumerated() where iIdx < limit && changedIDs.contains(item.id) {
                            reconfigureVisibleGridItem(item, at: IndexPath(item: iIdx, section: sIdx), in: collectionView)
                        }
                    }
                }
            } else {
                collectionView.reloadData()
                didFullReload = true
            }
        case .column:
            if sameContext && !diff.requiresFullReload && columnTableView.numberOfRows == renderedItemsSnapshot.count {
                if !diff.removedIndices.isEmpty || !diff.insertedIndices.isEmpty {
                    columnTableView.beginUpdates()
                    if !diff.removedIndices.isEmpty {
                        columnTableView.removeRows(at: diff.removedIndices, withAnimation: [])
                    }
                    if !diff.insertedIndices.isEmpty {
                        columnTableView.insertRows(at: diff.insertedIndices, withAnimation: [])
                    }
                    columnTableView.endUpdates()
                }
                if !diff.reloadedNewIndices.isEmpty {
                    let allCols = IndexSet(0..<max(0, columnTableView.numberOfColumns))
                    if !allCols.isEmpty {
                        columnTableView.reloadData(forRowIndexes: diff.reloadedNewIndices, columnIndexes: allCols)
                    }
                }
            } else {
                columnTableView.reloadData()
                rebuildMillerAncestorColumns()
                didFullReload = true
            }
        case .gallery:
            if sameContext && !diff.requiresFullReload && diff.removedIndices.isEmpty && diff.insertedIndices.isEmpty && galleryStripCollection.numberOfSections == 1 && galleryStripCollection.numberOfItems(inSection: 0) == renderedItemsSnapshot.count {
                for idx in diff.reloadedNewIndices where idx < displayedItems.count {
                    reconfigureVisibleGridItem(displayedItems[idx], at: IndexPath(item: idx, section: 0), in: galleryStripCollection)
                }
            } else {
                galleryStripCollection.reloadData()
                didFullReload = true
            }
        }

        renderedItemsSnapshot = displayedItems
        renderedContextKey = currentContextKey
        renderedGroupedSectionSignature = newGroupedSignature
        if viewMode == .grid && theme.groupByKind {
            DispatchQueue.main.async { [weak self] in
                self?.updatePinnedGridSectionHeaders()
            }
        }

        let didApplyReveal = applyPendingRevealSelectionIfNeeded()
        if didApplyReveal {
            view.window?.makeKeyAndOrderFront(nil)
            restoreContentFocus()
        } else if !preservedSelectionIDs.isEmpty {
            restoreSelection(byIDs: preservedSelectionIDs, fallbackNextID: fallbackNextSelectionID)
        }
        if !didApplyReveal && wasFocused, let win = view.window, win.firstResponder !== activeView {
            win.makeFirstResponder(activeView)
        }

        if !didApplyReveal {
            if viewMode == .gallery {
                if let selected = selectedFileItems().first ?? displayedItems.first {
                    updateGalleryStage(for: selected)
                } else {
                    galleryStageImage.image = nil
                    galleryStageCaption.stringValue = L("当前目录为空", "Folder is empty")
                }
            }
        }
        refreshUniversalPreviewForCurrentSelection()

        if !didApplyReveal && (didFullReload || wasExplicitScrollRestore), let target = restoreTarget {
            let sv = activeScrollView()
            applyScrollOrigin(target, to: sv)
            if viewMode == .grid || viewMode == .gallery {
                let expectedGen = loadGeneration
                let expectedKey = key
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == expectedGen, self.currentScrollPositionKey() == expectedKey else { return }
                    self.applyScrollOrigin(target, to: self.activeScrollView())
                }
            }
        }

        updateEmptyStateOverlay()

        // 根据用户预加载策略（默认预加载当前目录全部缩略图），仅在全量加载或新增文件时按当前可视顺序流式预热
        if currentArchiveContext == nil && !displayedItems.isEmpty && (didFullReload || !diff.insertedIndices.isEmpty) {
            triggerDirectoryThumbnailPreload()
        }
    }

    /// 按当前视图真实展示顺序（网格分组顺序或平铺顺序）构造带已知 mtime/fileSize 的预加载列表，零 stat syscall
    private func buildVisualOrderedPreloadItems() -> [ThumbnailCacheDB.PreloadItem] {
        var result: [ThumbnailCacheDB.PreloadItem] = []
        if viewMode == .grid && theme.groupByKind && !groupedGridSections.isEmpty {
            result.reserveCapacity(displayedItems.count)
            for secIdx in 0..<groupedGridSections.count {
                let count = visibleItemCount(forSection: secIdx)
                for itemIdx in 0..<count {
                    let item = groupedGridSections[secIdx].items[itemIdx]
                    if (!item.isDirectory || item.isPackage) && item.archivePath == nil {
                        result.append(ThumbnailCacheDB.PreloadItem(url: item.url, mtime: item.modificationDate, fileSize: item.size))
                    }
                }
            }
        } else {
            result.reserveCapacity(displayedItems.count)
            for item in displayedItems {
                if (!item.isDirectory || item.isPackage) && item.archivePath == nil {
                    result.append(ThumbnailCacheDB.PreloadItem(url: item.url, mtime: item.modificationDate, fileSize: item.size))
                }
            }
        }
        return result
    }

    private func triggerDirectoryThumbnailPreload() {
        guard currentArchiveContext == nil, !displayedItems.isEmpty else { return }
        guard !NetworkVolumeGuard.shared.policy(for: currentURL).skipDeepThumbnails else { return }
        let preloadItems = buildVisualOrderedPreloadItems()
        if !preloadItems.isEmpty {
            ThumbnailCacheDB.shared.preloadDirectoryThumbnails(items: preloadItems)
        }
    }

    private func clearStickyGridHeader() {
        if !stickyGridHeaderHost.isHidden {
            stickyGridHeaderHost.isHidden = true
        }
        if gridScroll.layer?.mask != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gridScroll.layer?.mask = nil
            CATransaction.commit()
        }
        stickyGridHeaderSectionIndex = -1
        stickyGridHeaderSignature = ""
    }

    private func updatePinnedGridSectionHeaders() {
        guard viewMode == .grid, theme.groupByKind, !groupedGridSections.isEmpty, !gridScroll.isHidden else {
            clearStickyGridHeader()
            return
        }
        let visibleTop = gridScroll.contentView.bounds.origin.y + gridScroll.contentInsets.top
        guard visibleTop > 0.5 else {
            clearStickyGridHeader()
            return
        }

        var activeSection = -1
        var nextHeaderMinY: CGFloat? = nil
        for sec in 0..<groupedGridSections.count {
            guard let attrs = flowLayout.layoutAttributesForSupplementaryView(
                ofKind: NSCollectionView.elementKindSectionHeader,
                at: IndexPath(item: 0, section: sec)
            ) else { continue }
            let minY = attrs.frame.minY
            if minY < visibleTop - 0.5 {
                activeSection = sec
            } else {
                nextHeaderMinY = minY
                break
            }
        }

        guard activeSection >= 0, activeSection < groupedGridSections.count else {
            clearStickyGridHeader()
            return
        }

        let headerH: CGFloat = 28.0
        let smoothPush = theme.enableSmoothAnimations
        let clipTopHeight: CGFloat
        if smoothPush, let nextY = nextHeaderMinY {
            clipTopHeight = min(headerH, max(0, nextY - visibleTop))
        } else {
            clipTopHeight = headerH
        }
        guard clipTopHeight > 0.5 else {
            clearStickyGridHeader()
            return
        }

        let section = groupedGridSections[activeSection]
        let totalCount = section.items.count
        let visibleCount = visibleItemCount(forSection: activeSection)
        let limit = max(2, theme.gridGroupPreviewLimit)
        let canToggleCollapse = totalCount > limit
        let isExpanded = !collapsedGroupTitles.contains(section.title) && (!theme.gridGroupCollapsePreview || expandedGroupTitles.contains(section.title))
        let sig = "\(activeSection)|\(section.title)|\(totalCount)|\(visibleCount)|\(isExpanded)|\(canToggleCollapse)"
        if stickyGridHeaderSectionIndex != activeSection || stickyGridHeaderSignature != sig {
            stickyGridHeaderSectionIndex = activeSection
            stickyGridHeaderSignature = sig
            let sectionTitle = section.title
            let capturedSec = activeSection
            stickyGridHeader.configure(
                title: sectionTitle,
                totalCount: totalCount,
                visibleCount: visibleCount,
                isExpanded: isExpanded,
                canToggleCollapse: canToggleCollapse,
                onToggleExpand: { [weak self] in
                    guard let self else { return }
                    let currentlyExpanded = !self.collapsedGroupTitles.contains(sectionTitle)
                        && (!self.theme.gridGroupCollapsePreview || self.expandedGroupTitles.contains(sectionTitle))
                    if currentlyExpanded {
                        self.expandedGroupTitles.remove(sectionTitle)
                        self.collapsedGroupTitles.insert(sectionTitle)
                    } else {
                        self.collapsedGroupTitles.remove(sectionTitle)
                        self.expandedGroupTitles.insert(sectionTitle)
                    }
                    self.reloadActiveView()
                },
                onSelectSection: { [weak self] isAdditive in
                    self?.selectAllInGridSection(sectionTitle: sectionTitle, sectionIndex: capturedSec, isAdditive: isAdditive)
                }
            )
        }

        let pushUp = headerH - clipTopHeight
        let fadeH: CGFloat
        if !smoothPush {
            fadeH = 0.0
        } else if let nextY = nextHeaderMinY {
            fadeH = max(0, min(10.0, (nextY - visibleTop) - headerH))
        } else {
            fadeH = 10.0
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if stickyGridHeaderHost.isHidden {
            stickyGridHeaderHost.isHidden = false
        }
        let hostW = stickyGridHeaderHost.bounds.width > 0 ? stickyGridHeaderHost.bounds.width : gridScroll.bounds.width
        stickyGridHeader.frame = NSRect(x: 0, y: pushUp, width: hostW, height: headerH)
        let sb = gridScroll.bounds
        let h = max(1.0, sb.height)
        let cut = Double(min(1.0, max(0.0, clipTopHeight / h)))
        let fadeEnd = Double(min(1.0, max(cut, (clipTopHeight + fadeH) / h)))
        let isFlipped = gridScroll.layer?.isGeometryFlipped ?? gridScroll.isFlipped
        gridScrollMaskLayer.frame = CGRect(origin: .zero, size: sb.size)
        gridScrollMaskLayer.startPoint = isFlipped ? CGPoint(x: 0.5, y: 0.0) : CGPoint(x: 0.5, y: 1.0)
        gridScrollMaskLayer.endPoint = isFlipped ? CGPoint(x: 0.5, y: 1.0) : CGPoint(x: 0.5, y: 0.0)
        gridScrollMaskLayer.locations = [0.0, NSNumber(value: cut), NSNumber(value: fadeEnd), 1.0]
        if gridScroll.layer?.mask !== gridScrollMaskLayer {
            gridScroll.layer?.mask = gridScrollMaskLayer
        }
        CATransaction.commit()
    }

    @objc private func handleGridScrollBoundsDidChange(_ note: Notification) {
        updatePinnedGridSectionHeaders()
        guard viewMode == .grid,
              currentArchiveContext == nil,
              theme.thumbnailPreloadMode != .onDemandOnly,
              !NetworkVolumeGuard.shared.policy(for: currentURL).skipDeepThumbnails,
              !displayedItems.isEmpty else { return }

        gridPrefetchDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.viewMode == .grid,
                  self.currentArchiveContext == nil,
                  self.theme.thumbnailPreloadMode != .onDemandOnly else { return }
            self.prefetchGridViewportWindow()
        }
        gridPrefetchDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func prefetchGridViewportWindow() {
        let visiblePaths = collectionView.indexPathsForVisibleItems()
        guard !visiblePaths.isEmpty else { return }

        var windowItems: [ThumbnailCacheDB.PreloadItem] = []
        if theme.groupByKind && !groupedGridSections.isEmpty {
            // 将可见 indexPath 映射到扁平可视序，优先预热当前视口后方 72 项 + 前方 24 项
            let ordered = allGridIndexPathsOrdered()
            guard !ordered.isEmpty else { return }
            let visibleSet = Set(visiblePaths)
            var minPos = Int.max
            var maxPos = -1
            for (idx, ip) in ordered.enumerated() where visibleSet.contains(ip) {
                if idx < minPos { minPos = idx }
                if idx > maxPos { maxPos = idx }
            }
            guard maxPos >= minPos, minPos < ordered.count else { return }
            let start = max(0, minPos - 24)
            let end = min(ordered.count, maxPos + 72)
            windowItems.reserveCapacity(end - start)
            // 先放视口后方（向下滚动方向）再放上方，确保向下滑动优先命中
            if maxPos + 1 < end {
                for idx in (maxPos + 1)..<end {
                    if let item = gridItem(at: ordered[idx]), (!item.isDirectory || item.isPackage) && item.archivePath == nil {
                        windowItems.append(ThumbnailCacheDB.PreloadItem(url: item.url, mtime: item.modificationDate, fileSize: item.size))
                    }
                }
            }
            if start < minPos {
                for idx in stride(from: minPos - 1, through: start, by: -1) {
                    if let item = gridItem(at: ordered[idx]), (!item.isDirectory || item.isPackage) && item.archivePath == nil {
                        windowItems.append(ThumbnailCacheDB.PreloadItem(url: item.url, mtime: item.modificationDate, fileSize: item.size))
                    }
                }
            }
        } else {
            var minIdx = Int.max
            var maxIdx = -1
            for ip in visiblePaths {
                if ip.item < minIdx { minIdx = ip.item }
                if ip.item > maxIdx { maxIdx = ip.item }
            }
            guard maxIdx >= minIdx, minIdx < displayedItems.count else { return }
            let start = max(0, minIdx - 24)
            let end = min(displayedItems.count, maxIdx + 72)
            windowItems.reserveCapacity(end - start)
            if maxIdx + 1 < end {
                for idx in (maxIdx + 1)..<end {
                    let item = displayedItems[idx]
                    if (!item.isDirectory || item.isPackage) && item.archivePath == nil {
                        windowItems.append(ThumbnailCacheDB.PreloadItem(url: item.url, mtime: item.modificationDate, fileSize: item.size))
                    }
                }
            }
            if start < minIdx {
                for idx in stride(from: minIdx - 1, through: start, by: -1) {
                    let item = displayedItems[idx]
                    if (!item.isDirectory || item.isPackage) && item.archivePath == nil {
                        windowItems.append(ThumbnailCacheDB.PreloadItem(url: item.url, mtime: item.modificationDate, fileSize: item.size))
                    }
                }
            }
        }

        if !windowItems.isEmpty {
            ThumbnailCacheDB.shared.prefetchViewportWindow(items: windowItems)
        }
    }

    /// 多选时右侧预览面板展示：最多 4 张扇形堆叠缩略图拼贴 + 项目汇总信息 + 批量标签/星级标注
    private func updateColumnPreviewForMultipleSelection(_ items: [FileItem]) {
        columnPreviewDebounceWork?.cancel()
        columnPreviewGeneration += 1
        let gen = columnPreviewGeneration
        columnPreviewCurrentURL = nil
        columnPreviewPDFStudioBtn?.isHidden = true
        let realURLs = items.filter { $0.archivePath == nil }.map(\.url)
        columnPreviewMultiURLs = realURLs

        let count = items.count
        let dirCount = items.filter(\.isDirectory).count
        let fileCount = count - dirCount
        let totalBytes = items.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let totalSizeStr = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)

        var kindCounts: [String: Int] = [:]
        for item in items {
            kindCounts[item.kindDescription, default: 0] += 1
        }
        let topKinds = kindCounts.sorted { $0.value > $1.value }.prefix(3)

        columnPreviewTitle.stringValue = L("\(count) 个项目", "\(count) Items")
        if kindCounts.count == 1, let onlyKind = topKinds.first?.key {
            columnPreviewMeta.stringValue = L("\(count) 个\(onlyKind)  ·  总计 \(totalSizeStr)", "\(count) \(onlyKind)  ·  Total \(totalSizeStr)")
        } else if dirCount > 0 && fileCount > 0 {
            columnPreviewMeta.stringValue = L("\(fileCount) 个文件，\(dirCount) 个文件夹  ·  总计 \(totalSizeStr)", "\(fileCount) files, \(dirCount) folders  ·  Total \(totalSizeStr)")
        } else if dirCount == count {
            columnPreviewMeta.stringValue = totalBytes > 0 ? L("\(dirCount) 个文件夹  ·  总计 \(totalSizeStr)", "\(dirCount) folders  ·  Total \(totalSizeStr)") : L("\(dirCount) 个文件夹", "\(dirCount) folders")
        } else {
            columnPreviewMeta.stringValue = L("\(fileCount) 个文件  ·  总计 \(totalSizeStr)", "\(fileCount) files  ·  Total \(totalSizeStr)")
        }

        let earliestCreated = items.compactMap(\.creationDate).min()
        let latestModified = items.compactMap(\.modificationDate).max()
        let uniqueParents = Set(items.map { $0.url.deletingLastPathComponent().standardizedFileURL.path })
        let locationStr = uniqueParents.count == 1 ? (uniqueParents.first ?? "--") : L("多个位置（\(uniqueParents.count) 处）", "Multiple Locations (\(uniqueParents.count))")
        let kindSummary = topKinds.map { "\($0.key) (\($0.value))" }.joined(separator: "、")

        var infoLines: [String] = [
            L("已选数量: \(count) 项（\(fileCount) 个文件，\(dirCount) 个文件夹）", "Selected: \(count) items (\(fileCount) files, \(dirCount) folders)"),
            L("总大小: \(totalSizeStr)", "Total Size: \(totalSizeStr)")
        ]
        if !kindSummary.isEmpty { infoLines.append(L("类型分布: \(kindSummary)", "Kinds: \(kindSummary)")) }
        if let c = earliestCreated { infoLines.append(L("最早创建: \(dateFormatter.string(from: c))", "Earliest Created: \(dateFormatter.string(from: c))")) }
        if let m = latestModified { infoLines.append(L("最新修改: \(dateFormatter.string(from: m))", "Latest Modified: \(dateFormatter.string(from: m))")) }
        infoLines.append(L("位置: \(locationStr)", "Location: \(locationStr)"))
        columnPreviewBasicBody.stringValue = infoLines.joined(separator: "\n")

        // 若已选项目中存在已缓存的媒体元数据，汇总总时长与编码分布
        let mediaItems = items.compactMap(\.mediaMetadata)
        if !mediaItems.isEmpty {
            let totalDur = mediaItems.compactMap(\.durationSeconds).reduce(0.0, +)
            var codecCounts: [String: Int] = [:]
            for m in mediaItems {
                if let c = m.videoCodec, !c.isEmpty { codecCounts[c, default: 0] += 1 }
            }
            var deepLines: [String] = [L("已缓存媒体: \(mediaItems.count) / \(count) 项", "Cached Media: \(mediaItems.count) / \(count)")]
            if totalDur > 0 {
                let totalSec = Int(totalDur.rounded())
                let hrs = totalSec / 3600
                let mins = (totalSec % 3600) / 60
                let secs = totalSec % 60
                let durText = hrs > 0 ? String(format: "%d:%02d:%02d", hrs, mins, secs) : (LocalizationManager.shared.isEnglish ? String(format: "%dm %02ds", mins, secs) : String(format: L("%d 分 %02d 秒", "%d min %02d s"), mins, secs))
                deepLines.append(L("累计时长: \(durText)", "Total Duration: \(durText)"))
            }
            if !codecCounts.isEmpty {
                let topCodecs = codecCounts.sorted { $0.value > $1.value }.prefix(3).map { "\($0.key) ×\($0.value)" }.joined(separator: "、")
                deepLines.append(L("视频编码: \(topCodecs)", "Video Codecs: \(topCodecs)"))
            }
            columnPreviewDeepTitle.stringValue = L("媒体汇总", "Media Summary")
            columnPreviewDeepBody.stringValue = deepLines.joined(separator: "\n")
            columnPreviewDeepCard.isHidden = false
        } else {
            columnPreviewDeepCard.isHidden = true
        }

        // 多选保留顶部快速标签与星级（支持批量标注与三态回显），隐藏单文件 Spotlight 备注框
        columnPreviewQuickCard.isHidden = realURLs.isEmpty
        columnPreviewCommentCard.isHidden = true
        syncMultiSelectionQuickCard(for: realURLs)

        // 扇形堆叠拼贴：最多取前 4 项缩略图（零同步 IO，缺失项异步补全最多 4 张）
        let sampleItems = Array(items.prefix(4))
        var initialImages: [NSImage] = []
        var missingIndices: [(Int, FileItem)] = []
        for (i, sample) in sampleItems.enumerated() {
            if let mem = ThumbnailCacheDB.shared.cachedMemoryThumbnail(for: sample.url, knownMtime: sample.modificationDate, knownSize: sample.size) {
                initialImages.append(mem)
            } else {
                initialImages.append(ThumbnailCacheDB.shared.fileIconFast(for: sample.url, isDirectory: sample.isDirectory, isPackage: sample.isPackage, isSymlink: sample.isSymlink))
                if !sample.isDirectory && sample.archivePath == nil {
                    missingIndices.append((i, sample))
                }
            }
        }
        columnPreviewView.setImage(Self.renderMultiSelectionCollage(images: initialImages), isIconFallback: false)

        if !missingIndices.isEmpty {
            var liveImages = initialImages
            for (slotIdx, sample) in missingIndices {
                _ = ThumbnailCacheDB.shared.requestThumbnailAsync(
                    for: sample.url,
                    knownMtime: sample.modificationDate,
                    knownSize: sample.size,
                    isSymlink: sample.isSymlink,
                    size: CGSize(width: 256, height: 256)
                ) { [weak self] img in
                    guard let self, self.columnPreviewGeneration == gen else { return }
                    liveImages[slotIdx] = img
                    self.columnPreviewView.setImage(Self.renderMultiSelectionCollage(images: liveImages), isIconFallback: false)
                }
            }
        }
    }

    /// 绘制类似系统原生的多选扇形叠放缩略图（最多 4 张，带轻微倾角、细描边与柔和阴影）
    private static func renderMultiSelectionCollage(images: [NSImage]) -> NSImage {
        let canvasSize = NSSize(width: 320, height: 220)
        let count = min(images.count, 4)
        let angles: [CGFloat] = count == 2 ? [-7, 5] : (count == 3 ? [-9, 7, 0] : [-10, 8, -4, 1.5])
        let offsets: [NSPoint] = count == 2
            ? [NSPoint(x: -14, y: -4), NSPoint(x: 12, y: 4)]
            : (count == 3
                ? [NSPoint(x: -18, y: -6), NSPoint(x: 16, y: -2), NSPoint(x: 0, y: 6)]
                : [NSPoint(x: -22, y: -6), NSPoint(x: 20, y: -4), NSPoint(x: -8, y: 5), NSPoint(x: 4, y: 2)])

        return NSImage(size: canvasSize, flipped: false) { _ in
            let cardSize = NSSize(width: 172, height: 124)
            let center = NSPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            for i in 0..<count {
                let img = images[i]
                NSGraphicsContext.saveGraphicsState()
                let tf = NSAffineTransform()
                tf.translateX(by: center.x + offsets[i].x, yBy: center.y + offsets[i].y)
                tf.rotate(byDegrees: angles[i])
                tf.concat()

                let rect = NSRect(x: -cardSize.width / 2, y: -cardSize.height / 2, width: cardSize.width, height: cardSize.height)
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.38)
                shadow.shadowOffset = NSSize(width: 0, height: -4)
                shadow.shadowBlurRadius = 10
                shadow.set()

                let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
                NSColor(calibratedWhite: 0.14, alpha: 0.92).setFill()
                path.fill()

                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                let imgSize = img.size
                if imgSize.width > 0 && imgSize.height > 0 {
                    let scale = max(rect.width / imgSize.width, rect.height / imgSize.height)
                    let drawW = imgSize.width * scale
                    let drawH = imgSize.height * scale
                    let drawRect = NSRect(x: rect.midX - drawW / 2, y: rect.midY - drawH / 2, width: drawW, height: drawH)
                    img.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                }
                NSGraphicsContext.restoreGraphicsState()

                NSColor.white.withAlphaComponent(0.24).setStroke()
                path.lineWidth = 1.0
                path.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }
            return true
        }
    }

    private func updateColumnPreview(for item: FileItem) {
        columnPreviewDebounceWork?.cancel()
        columnPreviewDebounceWork = nil
        columnPreviewCurrentURL = item.url
        columnPreviewGeneration += 1
        let gen = columnPreviewGeneration
        let targetURL = item.url
        let ext = targetURL.pathExtension.lowercased()
        let videoExts: Set<String> = ["mp4", "mov", "mkv", "avi", "webm", "m4v", "ts", "mts", "m2ts", "flv", "wmv"]
        let nativeVisualExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "avif", "tiff", "tif", "bmp", "svg", "psd", "raw", "dng", "pdf", "mp4", "mov", "m4v"]
        let ffmpegVideoExts: Set<String> = ["mkv", "avi", "flv", "wmv", "ts", "mts", "m2ts"]
        let isVisualCandidate = !item.isDirectory && item.archivePath == nil && (nativeVisualExts.contains(ext) || ffmpegVideoExts.contains(ext) || ThumbnailCacheDB.liveTextExts.contains(ext))

        // 1. 立即更新固定画框内容：压缩包内图片或非可视化文件立即显示；可视化媒体保持上一帧等待 55ms 防抖，杜绝长按方向键时反复闪现通用图标与拉伸跳动
        if let archThumb = archiveThumbnail(for: item) {
            columnPreviewView.setImage(archThumb, isIconFallback: false)
        } else if let archIcon = archiveIcon(for: item) {
            columnPreviewView.setImage(archIcon, isIconFallback: true)
        } else if !isVisualCandidate {
            let baseIcon = ThumbnailCacheDB.shared.fileIcon(for: targetURL)
            columnPreviewView.setImage(baseIcon, isIconFallback: true)
        } else if !columnPreviewView.hasImage {
            let baseIcon = ThumbnailCacheDB.shared.fileIcon(for: targetURL)
            columnPreviewView.setImage(baseIcon, isIconFallback: true)
        }
        syncColumnPreviewQuickCard(for: item)
        let isLocalPDF = !item.isDirectory && item.archivePath == nil && targetURL.pathExtension.lowercased() == "pdf"
        columnPreviewPDFStudioBtn?.isHidden = !isLocalPDF
        if isLocalPDF {
            let pdfURL = targetURL
            let pdfGen = gen
            Task.detached(priority: .utility) {
                guard let summary = PDFHeadlessTools.inspect(url: pdfURL) else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.columnPreviewGeneration == pdfGen else { return }
                    var lines: [String] = [
                        L("页数：\(summary.pageCount)  ·  尺寸：\(summary.paperSizeLabel)  ·  PDF \(summary.pdfVersion)", "Pages: \(summary.pageCount)  ·  Size: \(summary.paperSizeLabel)  ·  PDF \(summary.pdfVersion)")
                    ]
                    if summary.isEncrypted {
                        lines.append(L("安全状态：已加密 🔒", "Security: Encrypted 🔒"))
                    } else if summary.annotationCount > 0 {
                        lines.append(L("批注数：\(summary.annotationCount)", "Annotations: \(summary.annotationCount)"))
                    }
                    if !summary.author.isEmpty {
                        lines.append(L("作者：\(summary.author)", "Author: \(summary.author)"))
                    }
                    if !summary.firstPageExcerpt.isEmpty {
                        lines.append("")
                        lines.append(summary.firstPageExcerpt)
                    }
                    self.columnPreviewDeepTitle.stringValue = L("PDF 文档摘要（原生无头解析）", "PDF Summary (Native In-Process)")
                    self.columnPreviewDeepBody.stringValue = lines.joined(separator: "\n")
                    self.columnPreviewDeepCard.isHidden = false
                }
            }
        }

        let bundleVersionInfo: FileItem.BundleVersionInfo? = (item.isPackage && item.archivePath == nil)
            ? FileItem.bundleVersionInfo(for: targetURL)
            : nil

        let showcaseActive = theme.showcasePrivacyMode
        if showcaseActive {
            PrismRedactedPillHelper.apply(to: columnPreviewTitle, seed: item.name, active: true, minWidth: 68, maxWidth: 180)
        } else {
            PrismRedactedPillHelper.clear(from: columnPreviewTitle)
            columnPreviewTitle.textColor = .labelColor
            columnPreviewTitle.stringValue = item.name
        }
        let mod = item.modificationDate.map { dateFormatter.string(from: $0) } ?? "--"
        let versionMetaSegment = bundleVersionInfo.map { L("版本 \($0.compactDisplayString)  ·  ", "v\($0.compactDisplayString)  ·  ") } ?? ""
        columnPreviewMeta.stringValue = L("\(item.kindDescription)  ·  \(versionMetaSegment)\(item.formattedSize)  ·  修改于 \(mod)", "\(item.kindDescription)  ·  \(versionMetaSegment)\(item.formattedSize)  ·  Modified \(mod)")

        // 2. 常规属性、软件包版本号、POSIX 权限、标签、备注与完整路径
        let vals = try? targetURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .contentAccessDateKey, .fileAllocatedSizeKey, .totalFileAllocatedSizeKey])
        let createdStr = vals?.creationDate.map { dateFormatter.string(from: $0) } ?? "--"
        let accessedStr = vals?.contentAccessDate.map { dateFormatter.string(from: $0) } ?? "--"
        let rawDiskBytes = Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? 0)
        let diskBytes = max(rawDiskBytes, item.allocatedSize)
        let diskStr = diskBytes > 0 ? ByteCountFormatter.string(fromByteCount: diskBytes, countStyle: .file) : item.formattedSize

        var infoLines: [String] = []
        if let bundleVersionInfo {
            infoLines.append(L("版本：\(bundleVersionInfo.displayString)", "Version: \(bundleVersionInfo.displayString)"))
            if let bid = bundleVersionInfo.bundleIdentifier {
                infoLines.append(L("标识符：\(showcaseActive ? "••••" : bid)", "Bundle ID: \(showcaseActive ? "••••" : bid)"))
            }
        }
        let shownWhere = showcaseActive
            ? ShowcasePrivacyMasker.redactedPathDisplay(targetURL.path)
            : PathPrivacyFormatter.displayPath(targetURL.path, mode: theme.pathPrivacyMode)
        infoLines.append(L("位置：\(shownWhere)", "Where: \(shownWhere)"))
        infoLines.append(L("大小：\(item.formattedSize)（磁盘占用 \(diskStr)）", "Size: \(item.formattedSize) (\(diskStr) on disk)"))
        infoLines.append(L("创建：\(createdStr)", "Created: \(createdStr)"))
        infoLines.append(L("修改：\(mod)", "Modified: \(mod)"))
        infoLines.append(L("上次访问：\(accessedStr)", "Last Accessed: \(accessedStr)"))

        if let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path) {
            if let permInt = attrs[.posixPermissions] as? Int {
                let octal = String(permInt, radix: 8)
                let rawOwner = (attrs[.ownerAccountName] as? String) ?? "--"
                let owner = showcaseActive ? "••••" : PathPrivacyFormatter.displayUsername(rawOwner, mode: theme.pathPrivacyMode)
                let group = (attrs[.groupOwnerAccountName] as? String) ?? "--"
                infoLines.append(L("权限：\(Self.formatPosixPermissions(permInt, isDir: item.isDirectory)) (\(octal))  ·  \(owner):\(group)", "Permissions: \(Self.formatPosixPermissions(permInt, isDir: item.isDirectory)) (\(octal))  ·  \(owner):\(group)"))
            }
        }
        let tags = FileMetadataTagService.deduplicatedTags(FileMetadataTagService.readTags(for: targetURL))
        if !tags.isEmpty {
            let tagNames = showcaseActive ? tags.map { _ in "••••" } : tags.map { FileMetadataTagService.localizedTagDisplayName(for: $0.name) }
            infoLines.append(L("标签：\(tagNames.joined(separator: "、"))", "Tags: \(tagNames.joined(separator: ", "))"))
        }
        let comment = FileMetadataTagService.readFinderComment(for: targetURL).trimmingCharacters(in: .whitespacesAndNewlines)
        if !comment.isEmpty {
            let shownComment = showcaseActive ? "••••" : comment
            infoLines.append(L("备注：\(shownComment)", "Comments: \(shownComment)"))
        }
        columnPreviewBasicBody.stringValue = infoLines.joined(separator: "\n")
        columnPreviewDeepCard.isHidden = true

        // 3. 55ms 防抖加载高清缩略图、视频抽帧与深度检视参数（高速长按 ↓/↑ 时自动跳过中间项，零闪烁零卡顿）
        let useFFprobe = theme.enableFFprobeDeepInspector
        let itemKind = item.kindDescription
        let itemFmtSize = item.formattedSize
        let isDir = item.isDirectory
        let isPkg = item.isPackage
        let isArchiveItem = item.archivePath != nil
        let targetPath = targetURL.path
        let allowVideoPreview = theme.previewVideos

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.columnPreviewGeneration == gen, self.columnPreviewCurrentURL?.path == targetPath else { return }

            if !isDir && !isArchiveItem {
                _ = ThumbnailCacheDB.shared.requestThumbnail(for: targetURL, size: CGSize(width: 720, height: 540)) { [weak self] img in
                    guard let self, self.columnPreviewGeneration == gen, self.columnPreviewCurrentURL?.path == targetPath else { return }
                    self.columnPreviewView.setImage(img, isIconFallback: !isVisualCandidate)
                }
                if ffmpegVideoExts.contains(ext) && allowVideoPreview {
                    Task { @MainActor [weak self] in
                        let frameData: Data? = await Task.detached(priority: .userInitiated) {
                            MediaProbeService.extractPreviewFrame(url: targetURL)?.tiffRepresentation
                        }.value
                        guard let self, self.columnPreviewGeneration == gen, let frameData, let frame = NSImage(data: frameData) else { return }
                        self.columnPreviewView.setImage(frame, isIconFallback: false)
                    }
                }
            }

            if isDir && !isPkg && !isArchiveItem {
                let initialItemSize = item.size
                let cachedDetailed: (logical: Int64, physical: Int64)? = initialItemSize > 0
                    ? (initialItemSize, item.allocatedSize > 0 ? item.allocatedSize : (FolderSizeCache.shared.cachedDetailedSize(for: targetURL.standardizedFileURL.path)?.physical ?? initialItemSize))
                    : FolderSizeCache.shared.cachedDetailedSize(for: targetURL.standardizedFileURL.path)
                let initialFmtSize = cachedDetailed.map {
                    ByteCountFormatter.string(fromByteCount: $0.logical, countStyle: .file)
                } ?? itemFmtSize
                if let cachedDetailed {
                    let logicalStr = ByteCountFormatter.string(fromByteCount: cachedDetailed.logical, countStyle: .file)
                    let physStr = ByteCountFormatter.string(fromByteCount: cachedDetailed.physical, countStyle: .file)
                    let body = self.columnPreviewBasicBody.stringValue
                    if let lineRange = body.range(of: "(?:大小：|Size: )[^\n]+", options: .regularExpression) {
                        self.columnPreviewBasicBody.stringValue = body.replacingCharacters(in: lineRange, with: L("大小：\(logicalStr)（磁盘占用 \(physStr)）", "Size: \(logicalStr) (\(physStr) on disk)"))
                    }
                }

                Task { @MainActor [weak self] in
                    let result: (Int, String) = await Task.detached(priority: .userInitiated) {
                        let contents = (try? FileManager.default.contentsOfDirectory(at: targetURL, includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey], options: [.skipsHiddenFiles])) ?? []
                        var subDirs = 0
                        var subFiles = 0
                        for child in contents {
                            let isD = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                            if isD { subDirs += 1 } else { subFiles += 1 }
                        }
                        let sampleNames = contents.prefix(8).map { showcaseActive ? "••••" : $0.lastPathComponent }.joined(separator: "\n• ")
                        var summary = L("包含 \(contents.count) 项（\(subDirs) 个文件夹，\(subFiles) 个文件）", "Contains \(contents.count) items (\(subDirs) folders, \(subFiles) files)")
                        if !sampleNames.isEmpty {
                            summary += L("\n\n内含项目预览：\n• \(sampleNames)", "\n\nContents Preview:\n• \(sampleNames)")
                            if contents.count > 8 { summary += L("\n… 共 \(contents.count) 项", "\n… \(contents.count) items total") }
                        }
                        return (contents.count, summary)
                    }.value
                    guard let self, self.columnPreviewGeneration == gen else { return }
                    self.columnPreviewMeta.stringValue = L("\(itemKind)  ·  \(result.0) 项  ·  \(initialFmtSize)  ·  修改于 \(mod)", "\(itemKind)  ·  \(result.0) items  ·  \(initialFmtSize)  ·  Modified \(mod)")
                    self.columnPreviewDeepTitle.stringValue = L("文件夹内容概览", "Folder Overview")
                    self.columnPreviewDeepBody.stringValue = result.1
                    self.columnPreviewDeepCard.isHidden = false

                    // 若当前目录或选中文件夹尚无缓存大小，后台低优先级异步全量统计（POSIX fts 无截断、硬链接去重、云盘零下载守卫，切换目录自动取消）
                    let skipHeavyRoots: Set<String> = ["/", "/Volumes", "/System", "/Library", "/usr", "/private"]
                    if cachedDetailed == nil && !skipHeavyRoots.contains(targetURL.standardizedFileURL.path) {
                        let worker = Task.detached(priority: .utility) {
                            FolderSizeCache.shared.computeDetailedSize(for: targetURL)
                        }
                        let computed: (logical: Int64, physical: Int64)? = await withTaskCancellationHandler {
                            await worker.value
                        } onCancel: {
                            worker.cancel()
                        }
                        guard self.columnPreviewGeneration == gen,
                              self.columnPreviewCurrentURL?.path == targetPath,
                              let computed else { return }
                        let logicalStr = ByteCountFormatter.string(fromByteCount: computed.logical, countStyle: .file)
                        let physStr = ByteCountFormatter.string(fromByteCount: computed.physical, countStyle: .file)
                        self.columnPreviewMeta.stringValue = L("\(itemKind)  ·  \(result.0) 项  ·  \(logicalStr)  ·  修改于 \(mod)", "\(itemKind)  ·  \(result.0) items  ·  \(logicalStr)  ·  Modified \(mod)")
                        let body = self.columnPreviewBasicBody.stringValue
                        if let lineRange = body.range(of: "(?:大小：|Size: )[^\n]+", options: .regularExpression) {
                            self.columnPreviewBasicBody.stringValue = body.replacingCharacters(in: lineRange, with: L("大小：\(logicalStr)（磁盘占用 \(physStr)）", "Size: \(logicalStr) (\(physStr) on disk)"))
                        }
                    }
                }
            } else if isPkg && !item.isSymlink && !isArchiveItem && item.size <= 0 {
                let modDate = item.modificationDate
                Task { @MainActor [weak self] in
                    let pkgSz = await Task.detached(priority: .userInitiated) {
                        PackageSizeCache.shared.computeFallback(for: targetURL, modificationDate: modDate)
                    }.value
                    guard let self, self.columnPreviewGeneration == gen, self.columnPreviewCurrentURL?.path == targetPath else { return }
                    let logicalStr = ByteCountFormatter.string(fromByteCount: pkgSz.logical, countStyle: .file)
                    let physStr = ByteCountFormatter.string(fromByteCount: max(pkgSz.physical, pkgSz.logical), countStyle: .file)
                    self.columnPreviewMeta.stringValue = L("\(itemKind)  ·  \(versionMetaSegment)\(logicalStr)  ·  修改于 \(mod)", "\(itemKind)  ·  \(versionMetaSegment)\(logicalStr)  ·  Modified \(mod)")
                    let body = self.columnPreviewBasicBody.stringValue
                    if let lineRange = body.range(of: "(?:大小：|Size: )[^\n]+", options: .regularExpression) {
                        self.columnPreviewBasicBody.stringValue = body.replacingCharacters(in: lineRange, with: L("大小：\(logicalStr)（磁盘占用 \(physStr)）", "Size: \(logicalStr) (\(physStr) on disk)"))
                    }
                }
            } else if !isDir && !isArchiveItem, let previewPlugin = PluginManager.shared.matchingPreviewPlugin(for: targetURL) {
                let cwd = self.currentURL
                Task { @MainActor [weak self] in
                    let previewOut: AddonPreviewOutput? = await Task.detached(priority: .userInitiated) {
                        PluginManager.shared.executePreviewPlugin(previewPlugin, fileURL: targetURL, currentDirectory: cwd)
                    }.value
                    guard let self,
                          self.columnPreviewGeneration == gen,
                          self.columnPreviewCurrentURL?.path == targetPath,
                          let previewOut else { return }
                    var lines: [String] = []
                    if let metaPairs = previewOut.metadata {
                        for pair in metaPairs where pair.count >= 2 {
                            lines.append("\(pair[0])：\(pair[1])")
                        }
                    }
                    if let txt = previewOut.text?.trimmingCharacters(in: .whitespacesAndNewlines), !txt.isEmpty {
                        if !lines.isEmpty { lines.append("") }
                        lines.append(txt)
                    }
                    if !lines.isEmpty {
                        self.columnPreviewDeepTitle.stringValue = (previewOut.title?.isEmpty == false)
                            ? previewOut.title!
                            : L("\(previewPlugin.name) 预览", "\(previewPlugin.name) Preview")
                        self.columnPreviewDeepBody.stringValue = lines.joined(separator: "\n")
                        self.columnPreviewDeepCard.isHidden = false
                    }
                    if let imgData = previewOut.previewImageData, let img = NSImage(data: imgData) {
                        self.columnPreviewView.setImage(img, isIconFallback: false)
                    }
                }
            } else if ThumbnailCacheDB.liveTextExts.contains(ext) && !isArchiveItem {
                Task { @MainActor [weak self] in
                    let snippet: String? = await Task.detached(priority: .userInitiated) {
                        if CloudGuard.isDatalessOrSymlinkTargetDataless(targetURL) { return nil }
                        let resolved = targetURL.resolvingSymlinksInPath()
                        if resolved.path != targetURL.path && CloudGuard.isDatalessOrSymlinkTargetDataless(resolved) { return nil }
                        guard let handle = try? FileHandle(forReadingFrom: targetURL) else { return nil }
                        defer { try? handle.close() }
                        let head = (try? handle.read(upToCount: 4096)) ?? Data()
                        let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) ?? ""
                        let s = text
                            .replacingOccurrences(of: "\r\n", with: "\n")
                            .components(separatedBy: "\n")
                            .prefix(14)
                            .joined(separator: "\n")
                        return s.isEmpty ? nil : s
                    }.value
                    guard let self, self.columnPreviewGeneration == gen, let snippet else { return }
                    self.columnPreviewDeepTitle.stringValue = L("文本首屏实时预览（纯内存 · 不占缓存）", "Live Text Preview (In-Memory)")
                    self.columnPreviewDeepBody.stringValue = snippet
                    self.columnPreviewDeepCard.isHidden = false
                }
            } else if !isDir && !isArchiveItem && (videoExts.contains(ext) || ["mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "png", "jpg", "jpeg", "webp", "heic", "heif", "gif", "tiff", "pdf"].contains(ext)) {
                Task { @MainActor [weak self] in
                    let text: String? = await Task.detached(priority: .userInitiated) {
                        guard let deep = MediaProbeService.inspectDeep(url: targetURL, useFFprobe: useFFprobe) else { return nil }
                        var lines: [String] = []
                        lines.append(L("容器 / 引擎：\(deep.containerFormat)（\(deep.sourceEngine)）", "Container / Engine: \(deep.containerFormat) (\(deep.sourceEngine))"))
                        if let dur = deep.durationSeconds, dur > 0 {
                            let br = deep.overallBitRateKbps.map { L("  ·  总码率 \($0) kb/s", "  ·  Bitrate \($0) kb/s") } ?? ""
                            lines.append(L("时长：\(deep.formattedDuration)\(br)", "Duration: \(deep.formattedDuration)\(br)"))
                        }
                        for (idx, v) in deep.videoStreams.enumerated() {
                            let br = v.bitRateKbps.map { "\($0) kb/s · " } ?? ""
                            let tag = v.codecTag.isEmpty ? "" : " [\(v.codecTag)]"
                            lines.append(L("视频 #\(idx + 1)：\(v.codecName)\(tag) \(v.profileLevel)  ·  \(br)\(v.width)×\(v.height) (\(v.aspectRatio)) @ \(v.frameRate)", "Video #\(idx + 1): \(v.codecName)\(tag) \(v.profileLevel)  ·  \(br)\(v.width)×\(v.height) (\(v.aspectRatio)) @ \(v.frameRate)"))
                            lines.append(L("色彩 / 采样：\(v.pixelFormat) (\(v.chromaSubsampling) \(v.bitDepth)-bit \(v.scanType))  ·  \(v.colorPrimaries) / \(v.colorTransfer) / \(v.colorRange)", "Color / Sampling: \(v.pixelFormat) (\(v.chromaSubsampling) \(v.bitDepth)-bit \(v.scanType))  ·  \(v.colorPrimaries) / \(v.colorTransfer) / \(v.colorRange)"))
                        }
                        for (idx, a) in deep.audioStreams.enumerated() {
                            let br = a.bitRateKbps.map { "\($0) kb/s · " } ?? ""
                            let lang = a.language.isEmpty ? "" : " · \(a.language)"
                            lines.append(L("音频 #\(idx + 1)：\(a.codecName)  ·  \(br)\(a.channelLayout) (\(a.channels) ch) · \(String(format: "%.1f", Double(a.sampleRateHz) / 1000.0)) kHz\(lang)", "Audio #\(idx + 1): \(a.codecName)  ·  \(br)\(a.channelLayout) (\(a.channels) ch) · \(String(format: "%.1f", Double(a.sampleRateHz) / 1000.0)) kHz\(lang)"))
                        }
                        if !deep.subtitleStreams.isEmpty {
                            let subStr = deep.subtitleStreams.map { "\($0.codecName)(\($0.language.isEmpty ? "und" : $0.language))" }.joined(separator: ", ")
                            lines.append(L("字幕轨：\(deep.subtitleStreams.count) 条 [\(subStr)]", "Subtitles: \(deep.subtitleStreams.count) [\(subStr)]"))
                        }
                        if let img = deep.imageDetail {
                            let depth = img.bitDepth.map { " · \($0)-bit" } ?? ""
                            let dpi = img.dpi.map { " · \($0) DPI" } ?? ""
                            lines.append(L("图像规格：\(img.width) × \(img.height) px · \(img.colorModel)\(depth)\(dpi)", "Image: \(img.width) × \(img.height) px · \(img.colorModel)\(depth)\(dpi)"))
                            if !img.colorProfile.isEmpty { lines.append(L("色彩配置：\(img.colorProfile)", "Color Profile: \(img.colorProfile)")) }
                            if let dt = img.dateTimeOriginal ?? img.dateTimeDigitized {
                                lines.append(L("拍摄时间：\(dt)", "Date Taken: \(dt)"))
                            }
                            let cam = [img.cameraMake, img.cameraModel].compactMap { $0 }.joined(separator: " ")
                            if !cam.isEmpty { lines.append(L("拍摄设备：\(cam)", "Camera: \(cam)")) }
                            let exp = [img.aperture, img.shutterSpeed, img.iso.map { "ISO \($0)" }].compactMap { $0 }.joined(separator: " · ")
                            if !exp.isEmpty { lines.append(L("曝光参数：\(exp)", "Exposure: \(exp)")) }
                        }
                        if let gps = deep.gps {
                            let alt = gps.altitudeMeters.map { String(format: LocalizationManager.shared.isEnglish ? " · Alt %.0f m" : L(" · 海拔 %.0f m", " · Alt %.0f m"), $0) } ?? ""
                            lines.append(L("GPS 坐标：\(gps.decimalPair)\(alt)", "GPS: \(gps.decimalPair)\(alt)"))
                        }
                        if let pages = deep.pdfPageCount {
                            lines.append(L("PDF 页数：\(pages) 页", "PDF Pages: \(pages)"))
                        }
                        return lines.isEmpty ? nil : lines.joined(separator: "\n")
                    }.value
                    guard let self, self.columnPreviewGeneration == gen, let text else { return }
                    self.columnPreviewDeepTitle.stringValue = L("媒体与深度技术参数", "Media & Technical Specs")
                    self.columnPreviewDeepBody.stringValue = text
                    self.columnPreviewDeepCard.isHidden = false
                }
            }
        }
        columnPreviewDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.055, execute: work)
    }

    private static func formatPosixPermissions(_ perm: Int, isDir: Bool) -> String {
        let bits = [0o400, 0o200, 0o100, 0o040, 0o020, 0o010, 0o004, 0o002, 0o001]
        let chars: [Character] = ["r", "w", "x", "r", "w", "x", "r", "w", "x"]
        var out = isDir ? "d" : "-"
        for (b, c) in zip(bits, chars) {
            out.append((perm & b) != 0 ? c : "-")
        }
        return out
    }

    @objc private func columnPreviewOpenAction() {
        openSelectedItems()
    }

    @objc private func columnPreviewInspectAction() {
        guard let url = columnPreviewCurrentURL ?? columnPreviewMultiURLs.first else { return }
        delegate?.pane(self, didRequestInspectorFor: url)
    }

    @objc private func columnPreviewCopyPathAction() {
        if !columnPreviewMultiURLs.isEmpty {
            let joined = columnPreviewMultiURLs.map(\.path).joined(separator: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(joined, forType: .string)
            delegate?.pane(self, didUpdateStatusText: L("已复制 \(columnPreviewMultiURLs.count) 条路径", "Copied \(columnPreviewMultiURLs.count) paths"))
            return
        }
        guard let url = columnPreviewCurrentURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
        let shown = PathPrivacyFormatter.displayPath(url.path, mode: theme.pathPrivacyMode)
        delegate?.pane(self, didUpdateStatusText: L("已复制路径：\(shown)", "Copied path: \(shown)"))
    }

    @objc private func columnPreviewTerminalAction() {
        let target = columnPreviewCurrentURL ?? columnPreviewMultiURLs.first ?? currentURL
        let dir = breadcrumbDirectoryURL(for: target)
        SystemIntegrationService.openInSystemTerminal(directory: dir)
    }

    // MARK: - 右侧预览栏快速标注卡片（顶部：标签与星级）及底部独立 Spotlight 备注大编辑框
    private func setupColumnPreviewQuickCard() {
        columnPreviewQuickCard.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewQuickCard.wantsLayer = true
        columnPreviewQuickCard.layer?.cornerRadius = 8
        columnPreviewQuickCard.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.32).cgColor
        columnPreviewQuickCard.layer?.borderWidth = 0.75
        columnPreviewQuickCard.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.24).cgColor

        let header = columnPreviewQuickHeader; header.stringValue = L("快速标注（标签 · 星级）", "Quick Markup (Tags · Rating)")
        header.font = .systemFont(ofSize: 10.5, weight: .semibold)
        header.textColor = .secondaryLabelColor
        header.translatesAutoresizingMaskIntoConstraints = false

        columnPreviewTagRow.orientation = .horizontal
        columnPreviewTagRow.spacing = 6
        columnPreviewTagRow.translatesAutoresizingMaskIntoConstraints = false
        rebuildColumnPreviewTagDots()

        columnPreviewStarRow.orientation = .horizontal
        columnPreviewStarRow.spacing = 2
        columnPreviewStarRow.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewStarButtons.removeAll()
        for star in 1...5 {
            let btn = NSButton(title: "☆", target: self, action: #selector(columnPreviewStarClicked(_:)))
            btn.tag = star
            btn.isBordered = false
            btn.font = .systemFont(ofSize: 14)
            btn.toolTip = L("设为 \(star) 星（再次点击同星清除）", "Set \(star) Star(s) (Click again to clear)")
            columnPreviewStarButtons.append(btn)
            columnPreviewStarRow.addArrangedSubview(btn)
        }

        let inner = NSStackView(views: [header, columnPreviewTagRow, columnPreviewStarRow])
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 6
        inner.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewQuickCard.addSubview(inner)

        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: columnPreviewQuickCard.topAnchor, constant: 8),
            inner.leadingAnchor.constraint(equalTo: columnPreviewQuickCard.leadingAnchor, constant: 10),
            { let c = inner.trailingAnchor.constraint(equalTo: columnPreviewQuickCard.trailingAnchor, constant: -10); c.priority = .init(999); return c }(),
            { let c = inner.bottomAnchor.constraint(equalTo: columnPreviewQuickCard.bottomAnchor, constant: -8); c.priority = .init(999); return c }()
        ])

        // 底部独立 Spotlight 备注多行大编辑框卡片
        columnPreviewCommentCard.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewCommentCard.wantsLayer = true
        columnPreviewCommentCard.layer?.cornerRadius = 8
        columnPreviewCommentCard.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.32).cgColor
        columnPreviewCommentCard.layer?.borderWidth = 0.75
        columnPreviewCommentCard.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.24).cgColor

        let commentHeader = columnPreviewCommentHeader; commentHeader.stringValue = L("Spotlight 备注", "Spotlight Comments")
        commentHeader.font = .systemFont(ofSize: 10.5, weight: .semibold)
        commentHeader.textColor = .secondaryLabelColor
        commentHeader.translatesAutoresizingMaskIntoConstraints = false

        let saveBtn = NSButton(title: L("保存", "Save"), target: self, action: #selector(columnPreviewSaveCommentAction)); columnPreviewCommentSaveBtn = saveBtn
        saveBtn.controlSize = .small
        saveBtn.bezelStyle = .rounded
        saveBtn.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let commentHeaderRow = NSStackView(views: [commentHeader, spacer, saveBtn])
        commentHeaderRow.orientation = .horizontal
        commentHeaderRow.alignment = .centerY
        commentHeaderRow.spacing = 6
        commentHeaderRow.translatesAutoresizingMaskIntoConstraints = false

        columnPreviewCommentTextView.isEditable = true
        columnPreviewCommentTextView.isSelectable = true
        columnPreviewCommentTextView.isRichText = false
        columnPreviewCommentTextView.allowsUndo = true
        columnPreviewCommentTextView.font = .systemFont(ofSize: 11.5)
        columnPreviewCommentTextView.textColor = .labelColor
        columnPreviewCommentTextView.insertionPointColor = .labelColor
        columnPreviewCommentTextView.drawsBackground = false
        columnPreviewCommentTextView.textContainerInset = NSSize(width: 4, height: 6)
        columnPreviewCommentTextView.isVerticallyResizable = true
        columnPreviewCommentTextView.isHorizontallyResizable = false
        columnPreviewCommentTextView.autoresizingMask = [.width]
        columnPreviewCommentTextView.minSize = NSSize(width: 0, height: 76)
        columnPreviewCommentTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        columnPreviewCommentTextView.textContainer?.widthTracksTextView = true
        columnPreviewCommentTextView.textContainer?.containerSize = NSSize(width: 200, height: CGFloat.greatestFiniteMagnitude)

        columnPreviewCommentScroll.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewCommentScroll.documentView = columnPreviewCommentTextView
        columnPreviewCommentScroll.hasVerticalScroller = true
        columnPreviewCommentScroll.hasHorizontalScroller = false
        columnPreviewCommentScroll.autohidesScrollers = true
        columnPreviewCommentScroll.borderType = .noBorder
        columnPreviewCommentScroll.drawsBackground = true
        columnPreviewCommentScroll.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.45)
        columnPreviewCommentScroll.wantsLayer = true
        columnPreviewCommentScroll.layer?.cornerRadius = 6
        columnPreviewCommentScroll.layer?.borderWidth = 0.5
        columnPreviewCommentScroll.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.32).cgColor

        let commentInner = NSStackView(views: [commentHeaderRow, columnPreviewCommentScroll])
        commentInner.orientation = .vertical
        commentInner.alignment = .leading
        commentInner.spacing = 6
        commentInner.translatesAutoresizingMaskIntoConstraints = false
        columnPreviewCommentCard.addSubview(commentInner)

        NSLayoutConstraint.activate([
            commentInner.topAnchor.constraint(equalTo: columnPreviewCommentCard.topAnchor, constant: 8),
            commentInner.leadingAnchor.constraint(equalTo: columnPreviewCommentCard.leadingAnchor, constant: 10),
            { let c = commentInner.trailingAnchor.constraint(equalTo: columnPreviewCommentCard.trailingAnchor, constant: -10); c.priority = .init(999); return c }(),
            { let c = commentInner.bottomAnchor.constraint(equalTo: columnPreviewCommentCard.bottomAnchor, constant: -8); c.priority = .init(999); return c }(),
            commentHeaderRow.widthAnchor.constraint(equalTo: commentInner.widthAnchor),
            columnPreviewCommentScroll.widthAnchor.constraint(equalTo: commentInner.widthAnchor),
            columnPreviewCommentScroll.heightAnchor.constraint(equalToConstant: 84)
        ])
    }

    private func rebuildColumnPreviewTagDots() {
        for v in columnPreviewTagRow.arrangedSubviews {
            columnPreviewTagRow.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let tags = Array(CustomTagStore.shared.allTags().prefix(9))
        for tag in tags {
            let btn = NSButton(title: "", target: self, action: #selector(columnPreviewTagDotClicked(_:)))
            btn.isBordered = false
            btn.image = CustomTagStore.coloredDotImage(color: tag.nsColor, size: 12)
            btn.toolTip = L("切换标签「\(tag.localizedName)」", "Toggle Tag \(tag.localizedName)")
            btn.identifier = NSUserInterfaceItemIdentifier(tag.name)
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 8
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.widthAnchor.constraint(equalToConstant: 18),
                btn.heightAnchor.constraint(equalToConstant: 18)
            ])
            columnPreviewTagRow.addArrangedSubview(btn)
        }
    }

    private func syncColumnPreviewQuickCard(for item: FileItem) {
        if item.archivePath != nil {
            columnPreviewQuickCard.isHidden = true
            columnPreviewCommentCard.isHidden = true
            return
        }
        columnPreviewQuickCard.isHidden = false
        columnPreviewCommentCard.isHidden = false
        let currentTags = FileMetadataTagService.readTags(for: item.url)
        for case let btn as NSButton in columnPreviewTagRow.arrangedSubviews {
            let tagName = btn.identifier?.rawValue ?? ""
            let active = currentTags.contains { $0.matchesTagName(tagName) }
            btn.layer?.backgroundColor = active ? NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor : NSColor.clear.cgColor
            btn.layer?.borderWidth = active ? 1.0 : 0
            btn.layer?.borderColor = active ? NSColor.controlAccentColor.cgColor : nil
        }
        let rating = FileRatingStore.shared.rating(for: item.url)
        for btn in columnPreviewStarButtons {
            btn.title = btn.tag <= rating ? "★" : "☆"
            btn.contentTintColor = btn.tag <= rating ? .systemYellow : .tertiaryLabelColor
        }
        let rawComment = FileMetadataTagService.readFinderComment(for: item.url)
        columnPreviewCommentTextView.isEditable = !theme.showcasePrivacyMode
        columnPreviewCommentTextView.string = theme.showcasePrivacyMode ? (rawComment.isEmpty ? "" : "••••") : rawComment
    }

    private func syncMultiSelectionQuickCard(for urls: [URL]) {
        guard !urls.isEmpty else {
            for case let btn as NSButton in columnPreviewTagRow.arrangedSubviews {
                btn.layer?.backgroundColor = NSColor.clear.cgColor
                btn.layer?.borderWidth = 0
                btn.layer?.borderColor = nil
            }
            for btn in columnPreviewStarButtons {
                btn.title = "☆"
                btn.contentTintColor = .tertiaryLabelColor
            }
            return
        }
        let tagLists = urls.map { FileMetadataTagService.readTags(for: $0) }
        for case let btn as NSButton in columnPreviewTagRow.arrangedSubviews {
            let tagName = btn.identifier?.rawValue ?? ""
            let matchCount = tagLists.reduce(0) { count, list in
                count + (list.contains(where: { $0.matchesTagName(tagName) }) ? 1 : 0)
            }
            if matchCount == urls.count {
                btn.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor
                btn.layer?.borderWidth = 1.0
                btn.layer?.borderColor = NSColor.controlAccentColor.cgColor
            } else if matchCount > 0 {
                btn.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
                btn.layer?.borderWidth = 0.75
                btn.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor
            } else {
                btn.layer?.backgroundColor = NSColor.clear.cgColor
                btn.layer?.borderWidth = 0
                btn.layer?.borderColor = nil
            }
        }
        let ratings = urls.map { FileRatingStore.shared.rating(for: $0) }
        let minRating = ratings.min() ?? 0
        let maxRating = ratings.max() ?? 0
        for btn in columnPreviewStarButtons {
            if btn.tag <= minRating {
                btn.title = "★"
                btn.contentTintColor = .systemYellow
            } else if btn.tag <= maxRating {
                btn.title = "★"
                btn.contentTintColor = NSColor.systemYellow.withAlphaComponent(0.38)
            } else {
                btn.title = "☆"
                btn.contentTintColor = .tertiaryLabelColor
            }
        }
    }

    @objc private func columnPreviewTagDotClicked(_ sender: NSButton) {
        guard let tagName = sender.identifier?.rawValue, !tagName.isEmpty else { return }
        let displayTagName = CustomTagStore.shared.allTags().first(where: { $0.name == tagName })?.localizedName ?? tagName
        if let url = columnPreviewCurrentURL {
            _ = FileMetadataTagService.toggleNamedTag(tagName, for: [url])
            let refreshed = FileItem.from(url: url, includePosix: true, includeComment: true, refreshMetadata: true)
            syncColumnPreviewQuickCard(for: refreshed)
            updateItemsInPlace(urls: [url])
            updateColumnPreview(for: refreshed)
        } else if !columnPreviewMultiURLs.isEmpty {
            let targets = columnPreviewMultiURLs
            let didAdd = FileMetadataTagService.toggleNamedTag(tagName, for: targets)
            syncMultiSelectionQuickCard(for: targets)
            delegate?.pane(self, didUpdateStatusText: didAdd
                ? L("已为 \(targets.count) 项添加标签「\(displayTagName)」", "Added tag \(displayTagName) to \(targets.count) item(s)")
                : L("已从 \(targets.count) 项移除标签「\(displayTagName)」", "Removed tag \(displayTagName) from \(targets.count) item(s)"))
            updateItemsInPlace(urls: targets)
        }
    }

    @objc private func columnPreviewStarClicked(_ sender: NSButton) {
        if let url = columnPreviewCurrentURL {
            let current = FileRatingStore.shared.rating(for: url)
            let next = (current == sender.tag) ? 0 : sender.tag
            FileRatingStore.shared.setRating(next, for: url)
            syncColumnPreviewQuickCard(for: FileItem.from(url: url, includePosix: true, includeComment: true, refreshMetadata: true))
            updateItemsInPlace(urls: [url])
        } else if !columnPreviewMultiURLs.isEmpty {
            let targets = columnPreviewMultiURLs
            let allMatchTarget = targets.allSatisfy { FileRatingStore.shared.rating(for: $0) == sender.tag }
            let nextRating = allMatchTarget ? 0 : sender.tag
            FileRatingStore.shared.setRating(nextRating, for: targets)
            syncMultiSelectionQuickCard(for: targets)
            if nextRating == 0 {
                delegate?.pane(self, didUpdateStatusText: L("已清除 \(targets.count) 项星级评分", "Cleared star rating for \(targets.count) item(s)"))
            } else {
                delegate?.pane(self, didUpdateStatusText: L("已将 \(targets.count) 项设为 \(nextRating) 星", "Rated \(targets.count) item(s) \(nextRating) star(s)"))
            }
            updateItemsInPlace(urls: targets)
        }
    }

    @objc private func columnPreviewSaveCommentAction() {
        guard let url = columnPreviewCurrentURL else { return }
        let text = columnPreviewCommentTextView.string
        _ = FileMetadataTagService.writeFinderComment(text, for: url)
        delegate?.pane(self, didUpdateStatusText: L("已保存「\(url.lastPathComponent)」的 Spotlight 备注", "Saved Spotlight comments for \(url.lastPathComponent)"))
        updateItemsInPlace(urls: [url])
    }

    private func updateGalleryStage(for item: FileItem) {
        galleryStageGeneration += 1
        galleryStageTask?.cancel()
        galleryStageTask = nil
        let stageGen = galleryStageGeneration
        galleryStageImage.setImage(archiveThumbnail(for: item) ?? archiveIcon(for: item) ?? ThumbnailCacheDB.shared.fileIcon(for: item.url), resetZoom: true)
        let shownGalleryName = theme.showcasePrivacyMode ? "••••" : item.name
        galleryStageCaption.stringValue = L("\(shownGalleryName)  —  \(item.kindDescription)  (\(item.formattedSize))  ·  双指/滚轮可缩放，双击复位", "\(shownGalleryName)  —  \(item.kindDescription)  (\(item.formattedSize))  ·  Pinch/scroll to zoom, double-click to reset")
        if !item.isDirectory && item.archivePath == nil {
            let targetURL = item.url
            let targetPath = targetURL.path
            // 严格拦截 iCloud 云端占位文件（含软链目标），绝不触发画廊高清解码下载
            if CloudGuard.isDatalessOrSymlinkTargetDataless(targetURL) {
                return
            }
            let ext = targetURL.pathExtension.lowercased()
            let highResImageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "avif", "tiff", "tif", "bmp", "psd", "raw", "dng"]
            if highResImageExts.contains(ext) {
                // 65ms 防抖 + 任务取消 + 后台二次 CloudGuard，防止方向键连按并发解码与云盘拉取
                galleryStageTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 65_000_000)
                    guard !Task.isCancelled, let self, self.galleryStageGeneration == stageGen else { return }
                    let decoded: CGImage? = await Task.detached(priority: .userInitiated) {
                        guard !Task.isCancelled, !CloudGuard.isDatalessOrSymlinkTargetDataless(targetURL) else { return nil }
                        return Self.decodeAspectThumbnailCGImage(at: targetURL, maxPixel: 3840)
                    }.value
                    guard !Task.isCancelled,
                          self.galleryStageGeneration == stageGen,
                          let cg = decoded,
                          self.selectedFileItems().first?.url.path == targetPath || self.displayedItems.first?.url.path == targetPath else { return }
                    self.galleryStageImage.setImage(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)), resetZoom: false)
                }
            } else {
                _ = ThumbnailCacheDB.shared.requestThumbnail(for: targetURL, size: CGSize(width: 1440, height: 960)) { [weak self] img in
                    guard let self,
                          self.galleryStageGeneration == stageGen,
                          self.selectedFileItems().first?.url.path == targetPath || self.displayedItems.first?.url.path == targetPath else { return }
                    self.galleryStageImage.setImage(img, resetZoom: false)
                }
            }
        }
    }

    private func volumeAvailableSpaceString(for url: URL) -> String {
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            let bytes = vals.volumeAvailableCapacityForImportantUsage ?? Int64(vals.volumeAvailableCapacity ?? 0)
            if bytes > 0 {
                return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + L(" 可用", " available")
            }
        }
        return ""
    }

    public func refreshStatusBarOnly() {
        updateStatusBar()
    }

    private func updateStatusBar() {
        let sel = selectedFileItems()
        let totalBytes = sel.reduce(Int64(0)) { $0 + $1.size }
        let freeStr = volumeAvailableSpaceString(for: currentURL)
        let freeSuffix = freeStr.isEmpty ? "" : "，\(freeStr)"
        let virtualPrefix: String
        switch virtualViewMode {
        case .recents: virtualPrefix = L("最近使用 · ", "Recents · ")
        case .unifiedTrash: virtualPrefix = L("废纸篓（本机与外置卷） · ", "Trash (Local & External) · ")
        case .colorTag(let tag):
            let disp = FileMetadataTagService.localizedTagDisplayName(for: tag)
            virtualPrefix = L("全局标签「\(disp)」 · ", "Tag \(disp) · ")
        case .rating(_, let label): virtualPrefix = L("评分「\(label)」 · ", "Rating \(label) · ")
        case .ratingSet(let stars):
            let lbl = stars.sorted(by: >).map { L("\($0)星", "\($0)★") }.joined(separator: "+")
            virtualPrefix = L("多选评分「\(lbl)」 · ", "Ratings \(lbl) · ")
        case .none: virtualPrefix = ""
        }
        if sel.isEmpty {
            delegate?.pane(self, didUpdateStatusText: L("\(virtualPrefix)\(displayedItems.count) 项\(freeSuffix)", "\(virtualPrefix)\(displayedItems.count) items\(freeSuffix)"))
        } else {
            let sz = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            delegate?.pane(self, didUpdateStatusText: L("\(virtualPrefix)已选 \(sel.count) / \(displayedItems.count) 项 (\(sz))\(freeSuffix)", "\(virtualPrefix)\(sel.count) of \(displayedItems.count) selected (\(sz))\(freeSuffix)"))
        }

        // 单选文件时，底部路径栏实时延伸显示该文件的完整路径（右键即可直接对该文件执行操作）
        if currentArchiveContext == nil {
            let desiredPathURL = (sel.count == 1) ? sel[0].url : currentURL
            updatePathControl(url: desiredPathURL)
        }
    }

    private func rebuildTableColumns() {
        isRebuildingTableColumns = true
        defer { isRebuildingTableColumns = false }
        for col in tableView.tableColumns {
            tableView.removeTableColumn(col)
        }
        for colID in activeVisibleColumnIDs {
            guard let def = ColumnDefinition.allAvailableColumns.first(where: { $0.id == colID }) else { continue }
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(def.id))
            col.title = def.title
            col.width = def.defaultWidth
            col.minWidth = 54
            col.sortDescriptorPrototype = NSSortDescriptor(key: def.id, ascending: true)
            tableView.addTableColumn(col)
        }
    }

    // MARK: - Bottom Clickable Breadcrumb Actions (不聚焦、点击即跳、保护压缩包虚拟目录)
    @objc private func bottomPathItemClicked() {
        guard let clickedURL = pathControl.clickedPathItem?.url else { return }
        defer { restoreContentFocus() }

        // 若当前位于压缩包虚拟目录内：点击当前压缩包本身时，如果已在根目录则不重复导航，避免图标清空；如果在子目录则回到压缩包根
        if let ctx = currentArchiveContext,
           clickedURL.standardizedFileURL == ctx.archiveURL.standardizedFileURL {
            if !ctx.innerPath.isEmpty {
                navigateIntoArchive(archiveURL: ctx.archiveURL, innerPath: "")
            }
            return
        }

        let vals = try? clickedURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        let isRealDir = (vals?.isDirectory == true) && (vals?.isPackage != true)
        let isAncestorPackage = (vals?.isDirectory == true) && currentURL.standardizedFileURL.path.hasPrefix(clickedURL.standardizedFileURL.path + "/")
        if isRealDir || isAncestorPackage {
            if currentArchiveContext != nil || clickedURL.standardizedFileURL != currentURL.standardizedFileURL {
                navigate(to: clickedURL)
            }
        }
    }

    @objc private func bottomPathItemDoubleClicked() {
        guard let clickedURL = pathControl.clickedPathItem?.url else { return }
        defer { restoreContentFocus() }

        if let ctx = currentArchiveContext,
           clickedURL.standardizedFileURL == ctx.archiveURL.standardizedFileURL {
            if !ctx.innerPath.isEmpty {
                navigateIntoArchive(archiveURL: ctx.archiveURL, innerPath: "")
            }
            return
        }

        let vals = try? clickedURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        let isRealDir = (vals?.isDirectory == true) && (vals?.isPackage != true)
        let isAncestorPackage = (vals?.isDirectory == true) && currentURL.standardizedFileURL.path.hasPrefix(clickedURL.standardizedFileURL.path + "/")
        if isRealDir || isAncestorPackage {
            if currentArchiveContext != nil || clickedURL.standardizedFileURL != currentURL.standardizedFileURL {
                navigate(to: clickedURL)
            }
        } else if Self.isSupportedArchiveURL(clickedURL) {
            navigateIntoArchive(archiveURL: clickedURL, innerPath: "")
        } else {
            NSWorkspace.shared.open(clickedURL)
        }
    }

    private static func isSupportedArchiveURL(_ url: URL) -> Bool {
        ["zip", "cbz", "cbr", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz"].contains(url.pathExtension.lowercased())
    }

    private func restoreContentFocus() {
        guard inlineRenameField == nil else { return }
        switch viewMode {
        case .list: view.window?.makeFirstResponder(tableView)
        case .grid: view.window?.makeFirstResponder(collectionView)
        case .column: view.window?.makeFirstResponder(columnTableView)
        case .gallery: view.window?.makeFirstResponder(galleryStripCollection)
        }
    }

    private func buildBreadcrumbContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: L("打开", "Open"), action: #selector(ctxBreadcrumbOpen), keyEquivalent: "")
        menu.addItem(withTitle: L("在新标签页中打开此层级", "Open in New Tab"), action: #selector(ctxBreadcrumbNewTab), keyEquivalent: "")
        menu.addItem(withTitle: L("在上级文件夹中显示", "Show in Enclosing Folder"), action: #selector(ctxBreadcrumbShowInEnclosingFolder), keyEquivalent: "")
        menu.addItem(withTitle: L("详细属性 (⌘I)", "Detailed Info (⌘I)"), action: #selector(ctxBreadcrumbInspector), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: L("复制此层级完整路径", "Copy Full Path of This Level"), action: #selector(ctxBreadcrumbCopyPath), keyEquivalent: "")
        menu.addItem(withTitle: L("在系统终端中打开此层级", "Open This Level in Terminal"), action: #selector(ctxBreadcrumbTerminal), keyEquivalent: "")
        menu.addItem(withTitle: L("在系统中定位显示", "Reveal in System File Viewer"), action: #selector(ctxBreadcrumbReveal), keyEquivalent: "")
        for item in menu.items { item.target = self }
        return menu
    }

    private func breadcrumbTargetURL() -> URL {
        pathControl.clickedPathItem?.url ?? pathControl.url ?? currentURL
    }

    private func breadcrumbDirectoryURL(for url: URL) -> URL {
        let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        if vals?.isDirectory == true && vals?.isPackage != true {
            return url
        }
        return url.deletingLastPathComponent()
    }

    @objc private func ctxBreadcrumbOpen() {
        let url = breadcrumbTargetURL()
        let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        if vals?.isDirectory == true && vals?.isPackage != true {
            navigate(to: url)
        } else if Self.isSupportedArchiveURL(url) {
            navigateIntoArchive(archiveURL: url, innerPath: "")
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func ctxBreadcrumbNewTab() {
        let url = breadcrumbDirectoryURL(for: breadcrumbTargetURL())
        delegate?.pane(self, didRequestOpenInNewTab: url)
    }

    @objc private func ctxBreadcrumbShowInEnclosingFolder() {
        let url = breadcrumbTargetURL().standardizedFileURL
        let parent = url.deletingLastPathComponent().standardizedFileURL
        if parent.path == url.path {
            navigate(to: url)
            return
        }
        reveal(urls: [url], in: parent)
    }

    @objc private func ctxBreadcrumbInspector() {
        let url = breadcrumbTargetURL()
        delegate?.pane(self, didRequestInspectorFor: url)
    }

    @objc private func ctxBreadcrumbCopyPath() {
        let url = breadcrumbTargetURL()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
        let shown = PathPrivacyFormatter.displayPath(url.path, mode: theme.pathPrivacyMode)
        delegate?.pane(self, didUpdateStatusText: L("已复制路径：\(shown)", "Copied path: \(shown)"))
    }

    @objc private func ctxBreadcrumbTerminal() {
        let dir = breadcrumbDirectoryURL(for: breadcrumbTargetURL())
        SystemIntegrationService.openInSystemTerminal(directory: dir)
    }

    @objc private func ctxBreadcrumbReveal() {
        let url = breadcrumbTargetURL()
        SystemIntegrationService.revealInSystemNativeFileViewer(urls: [url])
    }

    private func applyPendingRevealSelectionIfNeeded() -> Bool {
        guard !pendingRevealPaths.isEmpty else { return false }
        // 防止在目标目录异步加载完成前（例如新标签页刚初始化、或中间主题刷新）被过早清空
        if let expectedDir = pendingRevealDirectory, !Self.canonicalDirectoryEqual(currentURL, expectedDir) {
            return false
        }
        if !hasCompletedInitialLoad && displayedItems.isEmpty {
            return false
        }
        let targets = pendingRevealPaths
        let matchesTarget: (FileItem) -> Bool = { item in
            !Self.canonicalRevealPathKeys(for: item.url).isDisjoint(with: targets)
        }
        let expectedGen = loadGeneration

        var matched = false
        switch viewMode {
        case .list:
            let rows = IndexSet(displayedItems.enumerated().compactMap { idx, item in
                matchesTarget(item) ? idx : nil
            })
            if let firstRow = rows.first {
                tableView.layoutSubtreeIfNeeded()
                tableView.selectRowIndexes(rows, byExtendingSelection: false)
                let rowRect = tableView.rect(ofRow: firstRow)
                if rowRect.height > 0 {
                    scrollRectToCenter(rowRect, in: tableScroll)
                } else {
                    tableView.scrollRowToVisible(firstRow)
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == expectedGen, self.viewMode == .list, firstRow < self.tableView.numberOfRows else { return }
                    self.tableView.selectRowIndexes(rows, byExtendingSelection: false)
                    let r = self.tableView.rect(ofRow: firstRow)
                    if r.height > 0 {
                        self.scrollRectToCenter(r, in: self.tableScroll)
                    } else {
                        self.tableView.scrollRowToVisible(firstRow)
                    }
                    if self.inlineRenameField == nil {
                        self.restoreContentFocus()
                    }
                }
                matched = true
            }
        case .grid:
            let ips: Set<IndexPath>
            let firstIP: IndexPath?
            if theme.groupByKind {
                var matchedPairs: [(Int, Int)] = []
                var needsReload = false
                for (sIdx, sec) in groupedGridSections.enumerated() {
                    for (iIdx, item) in sec.items.enumerated() where matchesTarget(item) {
                        matchedPairs.append((sIdx, iIdx))
                        if iIdx >= visibleItemCount(forSection: sIdx) {
                            collapsedGroupTitles.remove(sec.title)
                            expandedGroupTitles.insert(sec.title)
                            needsReload = true
                        }
                    }
                }
                if needsReload {
                    collectionView.reloadData()
                }
                ips = Set(matchedPairs.map { IndexPath(item: $0.1, section: $0.0) })
                firstIP = matchedPairs.first.map { IndexPath(item: $0.1, section: $0.0) }
            } else {
                let matchedIndices = displayedItems.enumerated().compactMap { idx, item in
                    matchesTarget(item) ? idx : nil
                }
                ips = Set(matchedIndices.map { IndexPath(item: $0, section: 0) })
                firstIP = matchedIndices.first.map { IndexPath(item: $0, section: 0) }
            }
            if let firstIP {
                let applyGridReveal: @MainActor @Sendable () -> Void = { [weak self] in
                    guard let self, self.loadGeneration == expectedGen, self.viewMode == .grid else { return }
                    guard firstIP.section < self.collectionView.numberOfSections,
                          firstIP.item < self.collectionView.numberOfItems(inSection: firstIP.section) else { return }
                    self.view.layoutSubtreeIfNeeded()
                    self.collectionView.layoutSubtreeIfNeeded()
                    self.collectionView.deselectAll(nil)
                    self.collectionView.selectItems(at: ips, scrollPosition: [.centeredVertically, .nearestHorizontalEdge])
                    if let attrs = self.collectionView.layoutAttributesForItem(at: firstIP) {
                        self.scrollRectToCenter(attrs.frame, in: self.gridScroll)
                    }
                    self.collectionView.selectionIndexPaths = ips
                    if self.inlineRenameField == nil {
                        self.restoreContentFocus()
                    }
                }
                applyGridReveal()
                // 新开标签页/大目录首次布局会在下一帧及 Auto Layout 稳定后完成，补做两次轻量对齐确保 100% 居中高亮
                DispatchQueue.main.async(execute: applyGridReveal)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: applyGridReveal)
                matched = true
            }
        case .column:
            let rows = IndexSet(displayedItems.enumerated().compactMap { idx, item in
                matchesTarget(item) ? idx : nil
            })
            if let firstRow = rows.first {
                columnTableView.layoutSubtreeIfNeeded()
                columnTableView.selectRowIndexes(rows, byExtendingSelection: false)
                let rowRect = columnTableView.rect(ofRow: firstRow)
                if rowRect.height > 0 {
                    scrollRectToCenter(rowRect, in: columnTableScroll)
                } else {
                    columnTableView.scrollRowToVisible(firstRow)
                }
                updateColumnPreview(for: displayedItems[firstRow])
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == expectedGen, self.viewMode == .column, firstRow < self.columnTableView.numberOfRows else { return }
                    self.columnTableView.selectRowIndexes(rows, byExtendingSelection: false)
                    let r = self.columnTableView.rect(ofRow: firstRow)
                    if r.height > 0 {
                        self.scrollRectToCenter(r, in: self.columnTableScroll)
                    } else {
                        self.columnTableView.scrollRowToVisible(firstRow)
                    }
                    if self.inlineRenameField == nil {
                        self.restoreContentFocus()
                    }
                }
                matched = true
            }
        case .gallery:
            let matchedIndices = displayedItems.enumerated().compactMap { idx, item in
                matchesTarget(item) ? idx : nil
            }
            let ips = Set(matchedIndices.map { IndexPath(item: $0, section: 0) })
            if let firstIdx = matchedIndices.first {
                galleryStripCollection.layoutSubtreeIfNeeded()
                galleryStripCollection.selectItems(at: ips, scrollPosition: .centeredHorizontally)
                updateGalleryStage(for: displayedItems[firstIdx])
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == expectedGen, self.viewMode == .gallery else { return }
                    self.galleryStripCollection.selectItems(at: ips, scrollPosition: .centeredHorizontally)
                    if self.inlineRenameField == nil {
                        self.restoreContentFocus()
                    }
                }
                matched = true
            }
        }
        if matched {
            pendingRevealPaths.removeAll()
            pendingRevealDirectory = nil
            updateStatusBar()
            triggerPendingInlineRenameIfNeeded(matchedTargets: targets, expectedGen: expectedGen)
        } else if hasCompletedInitialLoad {
            // 目录已真实加载完成但目标文件在磁盘上确实不存在时再清理，避免残留脏状态
            let anyExists = targets.contains { FileManager.default.fileExists(atPath: $0) }
            if !anyExists {
                pendingRevealPaths.removeAll()
                pendingRevealDirectory = nil
                pendingInlineRenameURL = nil
            }
        }
        return matched
    }

    // MARK: - Actions
    @objc public func goBack() {
        if currentArchiveContext != nil {
            navigateInternal(to: currentURL, recordHistory: false, transition: .slideBack)
            return
        }
        guard let prev = historyBack.popLast() else { return }
        historyForward.append(currentURL)
        navigateInternal(to: prev, recordHistory: false, transition: .slideBack)
    }

    @objc public func goForward() {
        guard let next = historyForward.popLast() else { return }
        historyBack.append(currentURL)
        navigateInternal(to: next, recordHistory: false, transition: .slideForward)
    }

    public func navigateIntoRemote(provider: any RemoteVFSProvider, remotePath: String) {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        if currentArchiveContext != nil || archiveSessionURL != nil {
            cleanupArchiveBrowseSession()
        }
        currentArchiveContext = nil
        virtualViewMode = .none
        currentRemoteContext = RemotePaneContext(bookmark: provider.bookmark, provider: provider, currentPath: normPath)
        updateContextActionBanner()
        let scheme = provider.bookmark.proto.rawValue
        pathField.stringValue = "\(scheme)://\(provider.bookmark.host)\(normPath)"
        delegate?.pane(self, didUpdateStatusText: L("正在加载远程目录 \(normPath)...", "Loading remote directory \(normPath)..."))
        loadGeneration += 1
        let gen = loadGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let remoteItems = try await provider.listDirectory(at: normPath)
                guard self.loadGeneration == gen else { return }
                var map: [String: RemoteItem] = [:]
                let fileItems = remoteItems.map { rItem -> FileItem in
                    let fi = rItem.toFileItem(bookmark: provider.bookmark)
                    map[fi.url.path] = rItem
                    return fi
                }
                self.remoteItemsBySyntheticPath = map
                self.allItems = fileItems
                self.applyFilterAndSort()
                self.updateStatusBar()
                self.delegate?.pane(self, didUpdateStatusText: L("远程目录 \(provider.bookmark.name) · \(normPath)（\(fileItems.count) 项）", "Remote \(provider.bookmark.name) · \(normPath) (\(fileItems.count) items)"))
            } catch {
                guard self.loadGeneration == gen else { return }
                self.delegate?.pane(self, didUpdateStatusText: L("远程加载失败：\(error.localizedDescription)", "Remote load failed: \(error.localizedDescription)"))
            }
        }
    }

    public func remoteItem(forSyntheticURL url: URL) -> RemoteItem? {
        remoteItemsBySyntheticPath[url.path]
    }

    @objc public func goUp() {
        if let rctx = currentRemoteContext {
            let parent = RemoteInputValidator.parentRemotePath(of: rctx.currentPath)
            if parent != rctx.currentPath {
                navigateIntoRemote(provider: rctx.provider, remotePath: parent)
            }
            return
        }
        if let ctx = currentArchiveContext {
            if ctx.innerPath.isEmpty {
                let parentDir = ctx.archiveURL.deletingLastPathComponent().standardizedFileURL
                pendingRevealDirectory = parentDir
                pendingRevealPaths = Self.canonicalRevealPathKeys(for: ctx.archiveURL)
                navigateInternal(to: parentDir, recordHistory: false, transition: .drillOut)
            } else {
                let parentInner = (ctx.innerPath as NSString).deletingLastPathComponent
                navigateIntoArchive(archiveURL: ctx.archiveURL, innerPath: parentInner == "." ? "" : parentInner)
            }
            return
        }
        let exitedURL = currentURL.standardizedFileURL
        let parent = exitedURL.deletingLastPathComponent().standardizedFileURL
        if parent != exitedURL {
            pendingRevealDirectory = parent
            pendingRevealPaths = Self.canonicalRevealPathKeys(for: exitedURL)
            navigateInternal(to: parent, recordHistory: true, transition: .drillOut)
        }
    }

    /// 目录层级手势右滑：无限回退至上一级母目录（直至根目录 /），并压栈记录刚退出的子目录供左滑返回，同时选中刚退出的子目录项
    private func goUpByHierarchy() {
        if let ctx = currentArchiveContext {
            if ctx.innerPath.isEmpty {
                let parentDir = ctx.archiveURL.deletingLastPathComponent().standardizedFileURL
                pendingRevealDirectory = parentDir
                pendingRevealPaths = Self.canonicalRevealPathKeys(for: ctx.archiveURL)
                navigateInternal(to: parentDir, recordHistory: false, transition: .drillOut, preserveHierarchyStack: true)
            } else {
                let parentInner = (ctx.innerPath as NSString).deletingLastPathComponent
                navigateIntoArchive(archiveURL: ctx.archiveURL, innerPath: parentInner == "." ? "" : parentInner)
            }
            return
        }
        let exitedURL = currentURL.standardizedFileURL
        let parent = exitedURL.deletingLastPathComponent().standardizedFileURL
        if parent != exitedURL {
            hierarchyDescendStack.append(exitedURL)
            pendingRevealDirectory = parent
            pendingRevealPaths = Self.canonicalRevealPathKeys(for: exitedURL)
            navigateInternal(to: parent, recordHistory: false, transition: .drillOut, preserveHierarchyStack: true)
        }
    }

    /// 目录层级手势左滑：回到刚刚通过右滑退出的那个子目录
    private func goDownByHierarchy() {
        while let nextChild = hierarchyDescendStack.popLast() {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: nextChild.path, isDirectory: &isDir), isDir.boolValue {
                navigateInternal(to: nextChild, recordHistory: false, transition: .drillIn, preserveHierarchyStack: true)
                return
            }
        }
    }

    // MARK: - 导航箭头长按/右键历史与层级直达菜单
    private func showBackHistoryMenu(from button: NSButton) {
        guard !historyBack.isEmpty else {
            NSSound.beep()
            return
        }
        let menu = NSMenu(title: L("后退历史", "Back History"))
        for idx in historyBack.indices.reversed() {
            let url = historyBack[idx]
            let title = url.path == "/" ? "Macintosh HD (/)" : url.lastPathComponent
            let item = NSMenuItem(title: title, action: #selector(ctxJumpBackToHistoryIndex(_:)), keyEquivalent: "")
            item.target = self
            item.tag = idx
            item.toolTip = url.path
            let icon = ThumbnailCacheDB.shared.fileIcon(for: url)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    private func showForwardHistoryMenu(from button: NSButton) {
        guard !historyForward.isEmpty else {
            NSSound.beep()
            return
        }
        let menu = NSMenu(title: L("前进历史", "Forward History"))
        for idx in historyForward.indices.reversed() {
            let url = historyForward[idx]
            let title = url.path == "/" ? "Macintosh HD (/)" : url.lastPathComponent
            let item = NSMenuItem(title: title, action: #selector(ctxJumpForwardToHistoryIndex(_:)), keyEquivalent: "")
            item.target = self
            item.tag = idx
            item.toolTip = url.path
            let icon = ThumbnailCacheDB.shared.fileIcon(for: url)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    private func showParentChainMenu(from button: NSButton) {
        var ancestors: [URL] = []
        var cursor = currentURL.standardizedFileURL
        while true {
            let parent = cursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == cursor.path { break }
            ancestors.append(parent)
            cursor = parent
        }
        guard !ancestors.isEmpty else {
            NSSound.beep()
            return
        }
        let menu = NSMenu(title: L("上级目录", "Parent Folder"))
        for url in ancestors {
            let title = url.path == "/" ? "Macintosh HD (/)" : url.lastPathComponent
            let item = NSMenuItem(title: title, action: #selector(ctxJumpToParentURL(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.toolTip = url.path
            let icon = ThumbnailCacheDB.shared.fileIcon(for: url)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func ctxJumpBackToHistoryIndex(_ sender: NSMenuItem) {
        let targetIdx = sender.tag
        guard targetIdx >= 0 && targetIdx < historyBack.count else { return }
        let targetURL = historyBack[targetIdx]
        historyForward.append(currentURL)
        if targetIdx + 1 < historyBack.count {
            for skippedIdx in stride(from: historyBack.count - 1, through: targetIdx + 1, by: -1) {
                historyForward.append(historyBack[skippedIdx])
            }
        }
        historyBack.removeSubrange(targetIdx..<historyBack.count)
        navigateInternal(to: targetURL, recordHistory: false, transition: .slideBack)
    }

    @objc private func ctxJumpForwardToHistoryIndex(_ sender: NSMenuItem) {
        let targetIdx = sender.tag
        guard targetIdx >= 0 && targetIdx < historyForward.count else { return }
        let targetURL = historyForward[targetIdx]
        historyBack.append(currentURL)
        if targetIdx + 1 < historyForward.count {
            for skippedIdx in stride(from: historyForward.count - 1, through: targetIdx + 1, by: -1) {
                historyBack.append(historyForward[skippedIdx])
            }
        }
        historyForward.removeSubrange(targetIdx..<historyForward.count)
        navigateInternal(to: targetURL, recordHistory: false, transition: .slideForward)
    }

    @objc private func ctxJumpToParentURL(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        navigateInternal(to: url, recordHistory: true, transition: .drillOut)
    }

    @objc private func pathFieldSubmitted() {
        guard !isSubmittingPathField else { return }
        submitPathFieldInput(pathField.stringValue)
    }

    private func submitPathFieldInput(_ rawInput: String) {
        isSubmittingPathField = true
        defer { isSubmittingPathField = false }

        switch PathNavigationResolver.resolve(rawInput, relativeTo: currentURL) {
        case .empty:
            showPathHistoryMenu(from: pathField)
        case .directory(let url):
            isEditingPathField = false
            navigateInternal(to: url, recordHistory: true, transition: .drillIn)
            refreshPathFieldDisplay()
            restoreContentFocus()
        case .file(let fileURL, let parentDir):
            isEditingPathField = false
            reveal(urls: [fileURL], in: parentDir)
            refreshPathFieldDisplay()
            restoreContentFocus()
        case .notFound(let expandedPath):
            NSSound.beep()
            let shown = PathPrivacyFormatter.displayPath(expandedPath, mode: theme.pathPrivacyMode)
            delegate?.pane(self, didUpdateStatusText: L("路径不存在：\(shown)", "Path does not exist: \(shown)"))
            endEditingPathField()
        }
    }

    @objc private func showPathHistoryFromButton(_ sender: NSButton) {
        showPathHistoryMenu(from: sender)
    }

    private func showPathHistoryMenu(from anchor: NSView) {
        let latest = ThemeConfig.load()
        theme.rememberNavigationHistory = latest.rememberNavigationHistory
        theme.navigationHistoryPaths = latest.navigationHistoryPaths

        let menu = NSMenu(title: L("历史前往路径", "Recent Go-To Paths"))
        let count = theme.navigationHistoryPaths.count

        // 置顶快速清除记忆按钮
        let clearTitle = count > 0 ? L("清除全部历史路径 (\(count) 条)", "Clear All Path History (\(count))") : L("清除全部历史路径", "Clear All Path History")
        let clearItem = NSMenuItem(title: clearTitle, action: #selector(ctxClearNavigationHistory), keyEquivalent: "")
        clearItem.target = self
        clearItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        clearItem.isEnabled = count > 0
        menu.addItem(clearItem)

        let toggleItem = NSMenuItem(title: L("记忆历史前往路径（保留最近 30 条）", "Remember Go-To Path History (last 30)"), action: #selector(ctxToggleRememberNavigationHistory), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.state = theme.rememberNavigationHistory ? .on : .off
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        if theme.navigationHistoryPaths.isEmpty {
            let emptyHint = theme.rememberNavigationHistory
                ? L("暂无历史前往路径（浏览目录后自动记录）", "No path history yet (recorded automatically as you browse)")
                : L("路径历史记忆已关闭（默认不记忆，点击上方可开启）", "Path history recording is off (click above to enable)")
            let hintItem = NSMenuItem(title: emptyHint, action: nil, keyEquivalent: "")
            hintItem.isEnabled = false
            menu.addItem(hintItem)
        } else {
            for path in theme.navigationHistoryPaths.prefix(30) {
                let url = URL(fileURLWithPath: path)
                let displayPath = PathPrivacyFormatter.displayPath(path, mode: theme.pathPrivacyMode)
                let title = "\(url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent)  —  \(displayPath)"
                let item = NSMenuItem(title: title, action: #selector(ctxNavigateHistoryPath(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = path
                let icon = NSWorkspace.shared.icon(forFile: path)
                icon.size = NSSize(width: 15, height: 15)
                item.image = icon
                menu.addItem(item)
            }
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }

    @objc private func ctxNavigateHistoryPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            navigateInternal(to: URL(fileURLWithPath: path), recordHistory: true, transition: .drillIn)
        } else {
            NSSound.beep()
            let shown = PathPrivacyFormatter.displayPath(path, mode: theme.pathPrivacyMode)
            delegate?.pane(self, didUpdateStatusText: L("历史路径已不存在：\(shown)", "Path no longer exists: \(shown)"))
        }
    }

    @objc private func ctxClearNavigationHistory() {
        theme.clearNavigationHistory()
        delegate?.pane(self, didUpdateStatusText: L("已清除全部历史前往路径", "Cleared all go-to path history"))
    }

    @objc private func ctxToggleRememberNavigationHistory() {
        let nextRemember = !theme.rememberNavigationHistory
        let curPath = currentURL.path
        theme = ThemeConfig.update {
            $0.rememberNavigationHistory = nextRemember
            if nextRemember {
                $0.recordNavigationPath(curPath, persist: false)
            }
        }
        delegate?.pane(self, didUpdateStatusText: theme.rememberNavigationHistory ? L("已开启历史前往路径记忆（最多 30 条）", "Enabled go-to path history (up to 30 entries)") : L("已关闭历史前往路径记忆", "Disabled go-to path history"))
    }

    public func setViewMode(_ mode: PaneViewMode) {
        guard viewMode != mode else { return }
        viewModeControl.selectedSegment = mode.rawValue
        viewModeChanged()
    }

    @objc private func viewModeChanged() {
        saveCurrentScrollPosition()
        let preservedURLs = selectedFileItems().map(\.url)
        viewMode = PaneViewMode(rawValue: viewModeControl.selectedSegment) ?? .list
        applyActiveViewModeVisibility()
        if !preservedURLs.isEmpty {
            pendingRevealPaths = Set(preservedURLs.map { $0.standardizedFileURL.path })
        }
        shouldRestoreScrollOnReload = preservedURLs.isEmpty
        reloadActiveView()
        playNavigationTransition(.crossFade)
        restoreContentFocus()
    }

    private func applyActiveViewModeVisibility() {
        tableScroll.isHidden = (viewMode != .list)
        gridScroll.isHidden = (viewMode != .grid)
        columnMillerScroll.isHidden = (viewMode != .column)
        galleryRoot.isHidden = (viewMode != .gallery)
        if viewMode == .grid {
            updatePinnedGridSectionHeaders()
        } else {
            clearStickyGridHeader()
        }
        let showPreview = isPreviewPaneVisible
        columnPreviewHost.isHidden = !showPreview
        contentWithPreviewSplit.adjustSubviews()
        if showPreview {
            positionColumnSplitsIfNeeded()
            refreshUniversalPreviewForCurrentSelection()
        } else {
            columnPreviewDebounceWork?.cancel()
            columnPreviewDebounceWork = nil
            columnPreviewView.setImage(nil, isIconFallback: true)
        }
        if viewMode != .gallery {
            galleryStageImage.image = nil
        }
        positionColumnSplitsIfNeeded()
    }

    @objc private func showColumnPicker() {
        let canUseDirOverride = (virtualViewMode == .none && currentArchiveContext == nil)
        let isDirOverride = canUseDirOverride && DirectoryColumnStore.shared.hasCustomColumns(for: currentURL.path)
        let picker = ColumnPickerPopover(
            visibleColumnIDs: activeVisibleColumnIDs,
            isDirectoryOverride: isDirOverride,
            onSelectionChanged: { [weak self] newCols in
                guard let self else { return }
                if self.virtualViewMode == .none && self.currentArchiveContext == nil {
                    DirectoryColumnStore.shared.setColumnIDs(newCols, for: self.currentURL.path)
                } else {
                    self.theme = ThemeConfig.update { $0.visibleColumnIDs = newCols }
                }
                self.rebuildTableColumns()
                self.refresh()
            },
            onSyncToGlobal: { [weak self] cols in
                guard let self else { return }
                let sanitized = DirectoryColumnStore.sanitizeColumnIDs(cols)
                self.theme = ThemeConfig.update { $0.visibleColumnIDs = sanitized }
                if self.virtualViewMode == .none && self.currentArchiveContext == nil {
                    DirectoryColumnStore.shared.removeCustomColumns(for: self.currentURL.path)
                }
                self.delegate?.pane(self, didUpdateStatusText: L("已将当前目录的 \(sanitized.count) 个属性列（含顺序）同步到全局默认", "Synced \(sanitized.count) columns (with order) from this folder as global default"))
            },
            onResetToGlobal: canUseDirOverride ? { [weak self] in
                guard let self else { return [] }
                DirectoryColumnStore.shared.removeCustomColumns(for: self.currentURL.path)
                self.rebuildTableColumns()
                self.refresh()
                self.delegate?.pane(self, didUpdateStatusText: L("已恢复当前目录为全局默认属性列", "Reset this folder to global default columns"))
                return self.theme.visibleColumnIDs
            } : nil
        )
        let pop = NSPopover()
        pop.contentViewController = picker
        pop.behavior = .transient
        pop.show(relativeTo: columnsBtn.bounds, of: columnsBtn, preferredEdge: .maxY)
        self.columnsPopover = pop
    }

    @objc private func tableDoubleClicked() {
        openSelectedItems()
    }

    private func openItemInNewTabIfFolder(at row: Int) {
        guard row >= 0 && row < displayedItems.count else { return }
        openItemInNewTabIfFolder(displayedItems[row])
    }

    private func openItemInNewTabIfFolder(_ item: FileItem) {
        tableView.cancelPendingRename()
        columnTableView.cancelPendingRename()
        if item.archivePath != nil {
            openSelectedItems()
            return
        }
        let targetURL = resolveAliasOrSymlink(for: item.url)
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDir)
        let isPackage = (try? targetURL.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
        if exists && isDir.boolValue && (!isPackage || NSEvent.modifierFlags.contains(.option)) {
            delegate?.pane(self, didRequestOpenInNewTab: targetURL)
        } else {
            NSWorkspace.shared.open(targetURL)
        }
    }

    /// 解析 macOS Alias 替身文件与符号链接，返回真实目标路径（不唤起外部文件管理器）
    private func resolveAliasOrSymlink(for url: URL) -> URL {
        let vals = try? url.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
        if vals?.isAliasFile == true {
            if let resolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI]) {
                return resolved.standardizedFileURL
            }
        }
        if vals?.isSymbolicLink == true {
            return url.resolvingSymlinksInPath().standardizedFileURL
        }
        return url
    }

    public func openSelectedItems() {
        tableView.cancelPendingRename()
        columnTableView.cancelPendingRename()
        let items = selectedFileItems()
        guard let first = items.first else { return }
        if let rctx = currentRemoteContext, let rItem = remoteItemsBySyntheticPath[first.url.path] {
            if rItem.isDirectory {
                navigateIntoRemote(provider: rctx.provider, remotePath: rItem.path)
            } else {
                triggerQuickLook()
            }
            return
        }
        if first.utiIdentifier == TimeMachineVolumeService.snapshotUTI {
            var tmIsDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: first.url.path, isDirectory: &tmIsDir), tmIsDir.boolValue {
                navigateInternal(to: first.url, recordHistory: true, transition: .drillIn)
            } else {
                delegate?.pane(self, didUpdateStatusText: L("此 Time Machine APFS 快照当前未挂载，仅可查看备份日期；如需恢复文件请通过系统时间机器打开", "This Time Machine APFS snapshot is currently unmounted; open Time Machine to restore files."))
            }
            return
        }
        if let vPath = first.archivePath {
            if first.isDirectory {
                navigateIntoArchive(archiveURL: vPath.archiveURL, innerPath: vPath.innerPath)
            } else if ArchiveService.allReaderMediaExtensions.contains(first.fileExtension.lowercased()) {
                ArchiveReaderWindowController.open(
                    archiveURL: vPath.archiveURL,
                    startAtInnerPath: vPath.innerPath,
                    sharedExtractRoot: archiveSessionRoot
                )
            } else {
                triggerQuickLook()
            }
            return
        }

        let targetURL = resolveAliasOrSymlink(for: first.url)
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDir)
        let isPackage = (try? targetURL.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false

        if exists && isDir.boolValue && (!isPackage || NSEvent.modifierFlags.contains(.option)) {
            navigateInternal(to: targetURL, recordHistory: true, transition: .drillIn)
        } else if targetURL.pathExtension.lowercased() == "prismaddon" && !NSEvent.modifierFlags.contains(.option) {
            // 双击 .prismaddon 直接弹出原生插件安装确认窗（按住 Option 双击仍可作为压缩包进入检视）
            AppDelegate.presentAddonInstallPrompt(for: targetURL, anchorWindow: view.window)
        } else if first.isArchive || ["zip", "cbz", "cbr", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz", "zst"].contains(targetURL.pathExtension.lowercased()) {
            // 任意未加密压缩包双击直接作为虚拟目录打开并全量预加载缩略图
            navigateIntoArchive(archiveURL: targetURL, innerPath: "")
        } else if targetURL.pathExtension.lowercased() == "pdf" && theme.openPDFWithBuiltInStudio && !NSEvent.modifierFlags.contains(.option) {
            delegate?.pane(self, didRequestOpenPDFStudio: targetURL)
        } else {
            for item in items {
                let resolved = resolveAliasOrSymlink(for: item.url)
                if resolved.pathExtension.lowercased() == "pdf" && theme.openPDFWithBuiltInStudio && !NSEvent.modifierFlags.contains(.option) {
                    delegate?.pane(self, didRequestOpenPDFStudio: resolved)
                } else {
                    NSWorkspace.shared.open(resolved)
                }
            }
        }
    }

    private func screenFrameForItem(url: URL) -> NSRect {
        guard let win = view.window else { return .zero }
        let targetPath = url.standardizedFileURL.path
        switch viewMode {
        case .list:
            guard let row = displayedItems.firstIndex(where: { $0.url.standardizedFileURL.path == targetPath }) else { return .zero }
            let rowRect = tableView.rect(ofRow: row)
            guard !rowRect.isEmpty, tableView.visibleRect.intersects(rowRect) else { return .zero }
            let iconRect = NSRect(x: rowRect.minX + 4, y: rowRect.minY, width: min(rowRect.width, max(32, rowRect.height)), height: rowRect.height)
            return win.convertToScreen(tableView.convert(iconRect, to: nil))
        case .column:
            guard let row = displayedItems.firstIndex(where: { $0.url.standardizedFileURL.path == targetPath }) else { return .zero }
            let rowRect = columnTableView.rect(ofRow: row)
            guard !rowRect.isEmpty, columnTableView.visibleRect.intersects(rowRect) else { return .zero }
            let iconRect = NSRect(x: rowRect.minX + 4, y: rowRect.minY, width: min(rowRect.width, max(28, rowRect.height)), height: rowRect.height)
            return win.convertToScreen(columnTableView.convert(iconRect, to: nil))
        case .grid:
            let matchedIP: IndexPath?
            if theme.groupByKind {
                var found: IndexPath? = nil
                outer: for (sIdx, sec) in groupedGridSections.enumerated() {
                    let visCount = visibleItemCount(forSection: sIdx)
                    for iIdx in 0..<visCount where sec.items[iIdx].url.standardizedFileURL.path == targetPath {
                        found = IndexPath(item: iIdx, section: sIdx)
                        break outer
                    }
                }
                matchedIP = found
            } else if let idx = displayedItems.firstIndex(where: { $0.url.standardizedFileURL.path == targetPath }) {
                matchedIP = IndexPath(item: idx, section: 0)
            } else {
                matchedIP = nil
            }
            guard let ip = matchedIP,
                  let itemFrame = collectionView.layoutAttributesForItem(at: ip)?.frame,
                  !itemFrame.isEmpty,
                  collectionView.visibleRect.intersects(itemFrame) else { return .zero }
            return win.convertToScreen(collectionView.convert(itemFrame, to: nil))
        case .gallery:
            guard let idx = displayedItems.firstIndex(where: { $0.url.standardizedFileURL.path == targetPath }) else { return .zero }
            let ip = IndexPath(item: idx, section: 0)
            guard let itemFrame = galleryStripCollection.layoutAttributesForItem(at: ip)?.frame,
                  !itemFrame.isEmpty,
                  galleryStripCollection.visibleRect.intersects(itemFrame) else { return .zero }
            return win.convertToScreen(galleryStripCollection.convert(itemFrame, to: nil))
        }
    }

    @objc public func triggerQuickLook() {
        let items = selectedFileItems()
        guard let first = items.first else { return }
        if let rctx = currentRemoteContext, let rItem = remoteItemsBySyntheticPath[first.url.path] {
            guard !rItem.isDirectory else { return }
            delegate?.pane(self, didUpdateStatusText: L("正在下载远程预览缓存：\(rItem.name)...", "Downloading remote preview: \(rItem.name)..."))
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let localURL = try await RemotePreviewCache.shared.fetchForPreview(provider: rctx.provider, item: rItem)
                    let localItem = FileItem.from(url: localURL)
                    UltraPreviewCoordinator.shared.togglePreview(for: [localItem], relativeTo: self.view.window)
                    self.delegate?.pane(self, didUpdateStatusText: L("已打开远程预览：\(rItem.name)", "Opened remote preview: \(rItem.name)"))
                } catch {
                    self.delegate?.pane(self, didUpdateStatusText: error.localizedDescription)
                }
            }
            return
        }
        if let vPath = first.archivePath, !first.isDirectory,
           ArchiveService.allReaderMediaExtensions.contains(first.fileExtension.lowercased()) {
            ArchiveReaderWindowController.open(
                archiveURL: vPath.archiveURL,
                startAtInnerPath: vPath.innerPath,
                sharedExtractRoot: archiveSessionRoot
            )
            return
        }
        UltraPreviewCoordinator.shared.onArrowNavigate = { [weak self] keyCode in
            self?.navigateSelectionByArrow(keyCode: keyCode)
        }
        UltraPreviewCoordinator.shared.onSourceFrameForURL = { [weak self] url in
            self?.screenFrameForItem(url: url) ?? .zero
        }
        UltraPreviewCoordinator.shared.onDeleteShortcut = { [weak self] in
            self?.trashSelectedItems()
        }
        UltraPreviewCoordinator.shared.togglePreview(for: items, relativeTo: view.window)
    }

    private func transferSelectedToOtherPane(move: Bool) {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        delegate?.pane(self, didRequestTransferToOtherPane: urls, move: move)
    }

    // MARK: - File Operations (Cut / Copy / Paste / New / Trash)
    private static func itemListsHaveSameContent(_ lhs: [FileItem], _ rhs: [FileItem]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        struct Fingerprint: Hashable {
            let path: String
            let size: Int64
            let mtime: TimeInterval
            let tags: [String]
            let comment: String
            let permissions: Int
            let rating: Int
            let gitStatus: String?
            let gitSummary: String?
        }
        func makeSet(_ list: [FileItem]) -> Set<Fingerprint> {
            var set = Set<Fingerprint>(minimumCapacity: list.count)
            for item in list {
                set.insert(Fingerprint(
                    path: item.url.standardizedFileURL.path,
                    size: item.size,
                    mtime: item.modificationDate?.timeIntervalSince1970 ?? 0,
                    tags: item.finderTags,
                    comment: item.finderComment,
                    permissions: item.posixPermissions,
                    rating: item.starRating,
                    gitStatus: item.gitStatus.rawValue,
                    gitSummary: item.gitSummary
                ))
            }
            return set
        }
        return makeSet(lhs) == makeSet(rhs)
    }

    /// 原地更新可见条目剪切半透明状态，彻底避免 ⌘C / ⌘X 触发全视图 reloadData 导致全部图标闪烁重绘
    private func refreshCutDimmingInPlace() {
        switch viewMode {
        case .list:
            let range = tableView.rows(in: tableView.visibleRect)
            guard range.location != NSNotFound && range.length > 0 else { return }
            for row in range.location..<(range.location + range.length) {
                guard row < displayedItems.count, let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) else { continue }
                let isCut = FileOperationQueue.shared.isMarkedCut(displayedItems[row].url)
                rowView.alphaValue = isCut ? 0.45 : 1.0
            }
        case .column:
            let range = columnTableView.rows(in: columnTableView.visibleRect)
            guard range.location != NSNotFound && range.length > 0 else { return }
            for row in range.location..<(range.location + range.length) {
                guard row < displayedItems.count, let rowView = columnTableView.rowView(atRow: row, makeIfNecessary: false) else { continue }
                let isCut = FileOperationQueue.shared.isMarkedCut(displayedItems[row].url)
                rowView.alphaValue = isCut ? 0.45 : 1.0
            }
        case .grid:
            for indexPath in collectionView.indexPathsForVisibleItems() {
                guard let item = gridItem(at: indexPath), let cell = collectionView.item(at: indexPath) else { continue }
                let isCut = FileOperationQueue.shared.isMarkedCut(item.url)
                cell.view.alphaValue = isCut ? 0.45 : 1.0
            }
        case .gallery:
            for indexPath in galleryStripCollection.indexPathsForVisibleItems() {
                guard indexPath.item < displayedItems.count, let cell = galleryStripCollection.item(at: indexPath) else { continue }
                let isCut = FileOperationQueue.shared.isMarkedCut(displayedItems[indexPath.item].url)
                cell.view.alphaValue = isCut ? 0.45 : 1.0
            }
        }
    }

    /// 乐观原地增量移除已移至废纸篓的项目，避免 ⌘⌫ 时全视图图标闪烁重绘
    private func removeItemsInPlace(urls: [URL]) {
        let removedPaths = Set(urls.map { $0.standardizedFileURL.path })
        guard !removedPaths.isEmpty else { return }
        let oldSnapshotIDs = renderedItemsSnapshot.map(\.id)
        let prevSelection = previouslyRenderedSelection()
        allItems.removeAll { removedPaths.contains($0.url.standardizedFileURL.path) }

        var removedDisplayedIndexes = IndexSet()
        for (idx, item) in displayedItems.enumerated() where removedPaths.contains(item.url.standardizedFileURL.path) {
            removedDisplayedIndexes.insert(idx)
        }
        guard !removedDisplayedIndexes.isEmpty else {
            updateStatusBar()
            updateEmptyStateOverlay()
            return
        }

        if viewMode == .grid && theme.groupByKind {
            let oldSectionMeta: [(title: String, visibleCount: Int)] = groupedGridSections.enumerated().map { secIdx, sec in
                (sec.title, visibleItemCount(forSection: secIdx))
            }
            var removedIndexPaths = Set<IndexPath>()
            var deletedPerSection: [Int: Int] = [:]
            for (secIdx, sec) in groupedGridSections.enumerated() {
                let visCount = visibleItemCount(forSection: secIdx)
                for itemIdx in 0..<visCount where removedPaths.contains(sec.items[itemIdx].url.standardizedFileURL.path) {
                    removedIndexPaths.insert(IndexPath(item: itemIdx, section: secIdx))
                    deletedPerSection[secIdx, default: 0] += 1
                }
            }
            displayedItems.removeAll { removedPaths.contains($0.url.standardizedFileURL.path) }
            rebuildGroupedGridSections()
            // 严格校验每个分组的标题顺序及删除后可见项数量与 oldVisibleCount - deletedCount 完全一致；
            // 若折叠预览组自动补位导致数量不等，绝不执行 performBatchUpdates(deleteItems:) 避免 NSInternalInconsistencyException 崩溃
            var canBatchDelete = !removedIndexPaths.isEmpty && groupedGridSections.count == oldSectionMeta.count
            if canBatchDelete {
                for (secIdx, sec) in groupedGridSections.enumerated() {
                    let oldMeta = oldSectionMeta[secIdx]
                    let newVis = visibleItemCount(forSection: secIdx)
                    let delCnt = deletedPerSection[secIdx, default: 0]
                    if sec.title != oldMeta.title || newVis != (oldMeta.visibleCount - delCnt) {
                        canBatchDelete = false
                        break
                    }
                }
            }
            if canBatchDelete {
                collectionView.performBatchUpdates({
                    collectionView.deleteItems(at: removedIndexPaths)
                }, completionHandler: nil)
            } else {
                reloadActiveView()
            }
        } else {
            displayedItems.removeAll { removedPaths.contains($0.url.standardizedFileURL.path) }
            switch viewMode {
            case .list:
                tableView.removeRows(at: removedDisplayedIndexes, withAnimation: .effectFade)
            case .column:
                columnTableView.removeRows(at: removedDisplayedIndexes, withAnimation: .effectFade)
            case .grid:
                let indexPaths = Set(removedDisplayedIndexes.map { IndexPath(item: $0, section: 0) })
                collectionView.performBatchUpdates({
                    collectionView.deleteItems(at: indexPaths)
                }, completionHandler: nil)
            case .gallery:
                let indexPaths = Set(removedDisplayedIndexes.map { IndexPath(item: $0, section: 0) })
                galleryStripCollection.performBatchUpdates({
                    galleryStripCollection.deleteItems(at: indexPaths)
                }, completionHandler: nil)
            }
        }
        renderedItemsSnapshot = displayedItems
        if viewMode == .grid && theme.groupByKind {
            renderedGroupedSectionSignature = currentVisibleGroupedSectionSignature()
        }
        if !prevSelection.ids.isEmpty {
            let nextID = IncrementalListDiff.nextSurvivingSelectionID(
                oldIDs: oldSnapshotIDs,
                selectedOldIndices: prevSelection.flatIndices,
                newIDs: displayedItems.map(\.id)
            )
            restoreSelection(byIDs: prevSelection.ids, fallbackNextID: nextID)
        }
        updateEmptyStateOverlay()
        updateStatusBar()
        refreshUniversalPreviewForCurrentSelection()
        UltraPreviewCoordinator.shared.updateSelection(for: selectedFileItems())
    }

    @objc public func copySelected() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        FileOperationQueue.shared.copyToPasteboard(urls)
        refreshCutDimmingInPlace()
        delegate?.pane(self, didUpdateStatusText: L("已复制 \(urls.count) 个项目", "Copied \(urls.count) items"))
    }

    @objc public func cutSelected() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        FileOperationQueue.shared.cutToPasteboard(urls)
        refreshCutDimmingInPlace()
        delegate?.pane(self, didUpdateStatusText: L("已剪切 \(urls.count) 个项目（⌘V 移动）", "Cut \(urls.count) items (⌘V to move)"))
    }

    @objc public func pasteIntoCurrent() {
        guard currentArchiveContext == nil, virtualViewMode == .none else { return }
        let (urls, isCut) = FileOperationQueue.shared.pasteboardFileURLs()
        guard !urls.isEmpty else { return }
        let dest = currentURL
        Task { @MainActor [weak self] in
            var mergePairs: [(URL, URL)] = []
            do {
                let resolver = PrismFileConflictPrompt.makeResolver(isMove: isCut)
                let (_, conflicts) = try await FileOperationQueue.shared.transferAsync(urls: urls, to: dest, move: isCut, conflictResolver: resolver)
                mergePairs = conflicts
                guard let self else { return }
                for (src, dst) in mergePairs {
                    self.delegate?.pane(self, didRequestFolderMerge: src, destination: dst, moveSource: isCut)
                }
                self.refresh()
            } catch {
                let alert = NSAlert(error: error)
                alert.runModal()
            }
        }
    }

    /// 原生「将项目移动到此处 (⌥⌘V)」：将剪贴板中的文件直接移动（而非复制）至当前目录，支持 ⌘Z 撤销与跨卷 SHA-256 校验
    @objc public func movePasteIntoCurrent() {
        guard currentArchiveContext == nil, virtualViewMode == .none else { return }
        let (urls, _) = FileOperationQueue.shared.pasteboardFileURLs()
        guard !urls.isEmpty else {
            NSSound.beep()
            return
        }
        let dest = currentURL
        Task { @MainActor [weak self] in
            var mergePairs: [(URL, URL)] = []
            do {
                let resolver = PrismFileConflictPrompt.makeResolver(isMove: true)
                let (_, conflicts) = try await FileOperationQueue.shared.transferAsync(urls: urls, to: dest, move: true, conflictResolver: resolver)
                mergePairs = conflicts
                guard let self else { return }
                for (src, dst) in mergePairs {
                    self.delegate?.pane(self, didRequestFolderMerge: src, destination: dst, moveSource: true)
                }
                self.delegate?.pane(self, didUpdateStatusText: L("已将 \(urls.count) 项移动到当前目录（⌘Z 可撤销）", "Moved \(urls.count) items to current folder (⌘Z to undo)"))
                self.refresh()
            } catch {
                let alert = NSAlert(error: error)
                alert.runModal()
            }
        }
    }

    @objc public func duplicateSelectedItems() {
        ctxDuplicate()
    }

    /// 原生「立即永久删除 (⌥⌘⌫)」：绕过废纸篓直接删除，附带二次安全确认弹窗
    @objc public func permanentlyDeleteSelectedItems() {
        if currentRemoteContext != nil {
            ctxRemoteDeleteSelected()
            return
        }
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        if urls.count == 1 {
            alert.messageText = L("确定要永久删除「\(urls[0].lastPathComponent)」吗？", "Permanently delete \"\(urls[0].lastPathComponent)\"?")
        } else {
            alert.messageText = L("确定要永久删除所选的 \(urls.count) 个项目吗？", "Permanently delete \(urls.count) selected items?")
        }
        alert.informativeText = L("此操作将跳过废纸篓并立即释放磁盘空间，删除后无法通过 ⌘Z 撤销。", "This skips Trash, immediately frees disk space, and cannot be undone with ⌘Z.")
        let delBtn = alert.addButton(withTitle: L("永久删除", "Delete Permanently"))
        delBtn.hasDestructiveAction = true
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        delegate?.pane(self, didUpdateStatusText: L("正在永久删除 \(urls.count) 项…", "Permanently deleting \(urls.count) items…"))
        Task { @MainActor [weak self] in
            let outcome: (deleted: Int, firstError: Error?) = await Task.detached(priority: .userInitiated) {
                var deleted = 0
                var deletedURLs: [URL] = []
                var firstError: Error?
                for url in urls {
                    do {
                        try FileManager.default.removeItem(at: url)
                        deleted += 1
                        deletedURLs.append(url)
                    } catch {
                        if firstError == nil { firstError = error }
                    }
                }
                if !deletedURLs.isEmpty {
                    FileLifecycleCoordinator.shared.emit(.permanentlyDeleted(deletedURLs))
                }
                return (deleted, firstError)
            }.value
            guard let self else { return }
            if let err = outcome.firstError {
                NSAlert(error: err).runModal()
            }
            if outcome.deleted > 0 {
                self.delegate?.pane(self, didUpdateStatusText: L("已永久删除 \(outcome.deleted) 项", "Permanently deleted \(outcome.deleted) items"))
                self.refresh()
            }
        }
    }

    /// 侧边栏「废纸篓」全卷聚合视图：同时展示本机 ~/.Trash 与所有已挂载外置卷（如 /Volumes/ExternalSSD/.Trashes/<uid>/）的已删除项目
    public func navigateToUnifiedTrash() {
        stopDirectoryWatcher()
        saveCurrentScrollPosition()
        ThumbnailCacheDB.shared.cancelAllPreloads()
        currentArchiveContext = nil
        activeColorTagFilter = nil
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        virtualViewMode = .unifiedTrash
        pathField.stringValue = L("废纸篓（本机及所有已挂载卷）", "Trash (Local & All Mounted Volumes)")
        delegate?.paneDidBecomeActive(self)
        playNavigationTransition(.crossFade)
        loadGeneration += 1
        let gen = loadGeneration

        Task { @MainActor [weak self] in
            let scanResult: FileOperationQueue.TrashScanResult = await Task.detached(priority: .userInitiated) {
                FileOperationQueue.listAllTrashedItemsDetailed()
            }.value
            guard let self, self.loadGeneration == gen else { return }
            self.trashPermissionDeniedDirs = scanResult.permissionDeniedDirs
            self.hasCompletedInitialLoad = true
            self.shouldRestoreScrollOnReload = true
            self.allItems = scanResult.items
            self.applyFilterAndSort()
            if !scanResult.permissionDeniedDirs.isEmpty {
                self.delegate?.pane(self, didUpdateStatusText: L("废纸篓 · 共 \(scanResult.items.count) 项（本机 ~/.Trash 需要「完全磁盘访问权限」方可读取）", "Trash · \(scanResult.items.count) items (Full Disk Access required to read local ~/.Trash)"))
            } else {
                self.delegate?.pane(self, didUpdateStatusText: L("废纸篓 · 共 \(scanResult.items.count) 项（含本机、iCloud 与所有已挂载外置卷）", "Trash · \(scanResult.items.count) items (local, iCloud, and mounted external volumes)"))
            }
        }
    }

    /// 侧边栏「最近使用」视图：快速扫描桌面/文稿/下载/图片近 14 天修改过的活跃文件（跳过云端未下载文件，无 Spotlight 卡顿）
    public func navigateToRecents() {
        stopDirectoryWatcher()
        saveCurrentScrollPosition()
        ThumbnailCacheDB.shared.cancelAllPreloads()
        currentArchiveContext = nil
        activeColorTagFilter = nil
        expandedGroupTitles.removeAll()
        collapsedGroupTitles.removeAll()
        virtualViewMode = .recents
        pathField.stringValue = L("最近使用（近 14 天）", "Recents (Last 14 Days)")
        delegate?.paneDidBecomeActive(self)
        playNavigationTransition(.crossFade)
        loadGeneration += 1
        let gen = loadGeneration
        let showHidden = theme.showHiddenFiles

        Task { @MainActor [weak self] in
            let recents: [FileItem] = await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let home = fm.homeDirectoryForCurrentUser
                let roots = ["Desktop", "Downloads", "Documents", "Pictures"]
                    .map { home.appendingPathComponent($0) }
                    .filter { fm.fileExists(atPath: $0.path) }
                let cutoff = Date().addingTimeInterval(-14 * 86400)
                let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isHiddenKey, .contentModificationDateKey, .fileSizeKey]
                var candidates: [(URL, Date)] = []
                for root in roots {
                    guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: showHidden ? [.skipsPackageDescendants] : [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                    while let fileURL = enumerator.nextObject() as? URL {
                        let depth = fileURL.pathComponents.count - root.pathComponents.count
                        if depth > 2 {
                            enumerator.skipDescendants()
                            continue
                        }
                        guard let vals = try? fileURL.resourceValues(forKeys: keys) else { continue }
                        if vals.isDirectory == true && vals.isPackage != true { continue }
                        if CloudGuard.isDatalessOrSymlinkTargetDataless(fileURL) { continue }
                        if let mdate = vals.contentModificationDate, mdate >= cutoff {
                            candidates.append((fileURL, mdate))
                        }
                    }
                }
                candidates.sort { $0.1 > $1.1 }
                return candidates.prefix(120).compactMap { pair in
                    FileItem.from(url: pair.0)
                }
            }.value
            guard let self, self.loadGeneration == gen else { return }
            self.hasCompletedInitialLoad = true
            self.shouldRestoreScrollOnReload = true
            self.allItems = recents
            self.applyFilterAndSort()
            self.delegate?.pane(self, didUpdateStatusText: L("最近使用 · 共 \(recents.count) 项（近 14 天）", "Recents · \(recents.count) items (last 14 days)"))
        }
    }

    // MARK: - 内核 VNODE 目录实时监听（外部改动 180ms 防抖自动刷新）
    nonisolated private func stopDirectoryWatcher() {
        dirWatcherDebounceWork?.cancel()
        dirWatcherDebounceWork = nil
        if let src = dirWatcherSource {
            src.cancel()
            dirWatcherSource = nil
        }
        dirWatcherFD = -1
    }

    private func startDirectoryWatcher(for url: URL) {
        stopDirectoryWatcher()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        dirWatcherFD = fd
        let watchedPath = url.standardizedFileURL.path
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.currentArchiveContext == nil,
                      self.virtualViewMode == .none,
                      self.currentURL.standardizedFileURL.path == watchedPath else { return }
                self.dirWatcherDebounceWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self,
                          self.currentArchiveContext == nil,
                          self.virtualViewMode == .none,
                          self.currentURL.standardizedFileURL.path == watchedPath else { return }
                    if self.isGridDragSessionActive {
                        self.hasPendingDirectoryReloadAfterDrag = true
                        return
                    }
                    self.loadCurrentDirectory()
                }
                self.dirWatcherDebounceWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        dirWatcherSource = source
        source.resume()
    }

    // MARK: - 键盘直打快速定位（Type-Ahead Incremental Find）
    private func handleTypeAheadCharacter(_ ch: String) {
        guard !displayedItems.isEmpty else { return }
        let now = Date()
        if now.timeIntervalSince(typeAheadLastTime) > 0.85 {
            typeAheadBuffer = ""
        }
        typeAheadLastTime = now
        typeAheadBuffer += ch.lowercased()

        let query = typeAheadBuffer
        guard let matchIdx = displayedItems.firstIndex(where: { $0.name.lowercased().hasPrefix(query) })
                ?? displayedItems.firstIndex(where: { $0.name.lowercased().contains(query) }) else {
            return
        }
        let matched = displayedItems[matchIdx]
        switch viewMode {
        case .list:
            tableView.selectRowIndexes(IndexSet(integer: matchIdx), byExtendingSelection: false)
            tableView.scrollRowToVisible(matchIdx)
        case .column:
            columnTableView.selectRowIndexes(IndexSet(integer: matchIdx), byExtendingSelection: false)
            columnTableView.scrollRowToVisible(matchIdx)
            updateColumnPreview(for: matched)
        case .gallery:
            let ip = IndexPath(item: matchIdx, section: 0)
            galleryStripCollection.selectionIndexPaths = [ip]
            galleryStripCollection.scrollToItems(at: [ip], scrollPosition: .centeredHorizontally)
            updateGalleryStage(for: matched)
        case .grid:
            if theme.groupByKind {
                for (sIdx, sec) in groupedGridSections.enumerated() {
                    if let iIdx = sec.items.firstIndex(where: { $0.url.path == matched.url.path }) {
                        if iIdx >= visibleItemCount(forSection: sIdx) {
                            collapsedGroupTitles.remove(sec.title)
                            expandedGroupTitles.insert(sec.title)
                            reloadActiveView()
                        }
                        let ip = IndexPath(item: iIdx, section: sIdx)
                        collectionView.selectionIndexPaths = [ip]
                        collectionView.scrollToItems(at: [ip], scrollPosition: .centeredVertically)
                        break
                    }
                }
            } else {
                let ip = IndexPath(item: matchIdx, section: 0)
                collectionView.selectionIndexPaths = [ip]
                collectionView.scrollToItems(at: [ip], scrollPosition: .centeredVertically)
            }
        }
        delegate?.pane(self, didUpdateStatusText: L("定位「\(typeAheadBuffer)」→ \(matched.name)", "Jump \"\(typeAheadBuffer)\" → \(matched.name)"))
    }

    // MARK: - 空目录 / 零匹配占位视图
    private func setupEmptyStateOverlay(in root: NSView) {
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.isHidden = true
        root.addSubview(emptyStateView)

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        emptyStateView.addSubview(stack)

        emptyStateIcon.translatesAutoresizingMaskIntoConstraints = false
        emptyStateIcon.contentTintColor = .tertiaryLabelColor
        emptyStateIcon.symbolConfiguration = .init(pointSize: 34, weight: .light)

        emptyStateTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        emptyStateTitle.textColor = .secondaryLabelColor
        emptyStateTitle.alignment = .center

        emptyStateSubtitle.font = .systemFont(ofSize: 12)
        emptyStateSubtitle.textColor = .tertiaryLabelColor
        emptyStateSubtitle.alignment = .center

        emptyStateActionBtn.bezelStyle = .rounded
        emptyStateActionBtn.controlSize = .regular
        emptyStateActionBtn.target = self
        emptyStateActionBtn.action = #selector(emptyStateActionClicked)

        stack.addArrangedSubview(emptyStateIcon)
        stack.addArrangedSubview(emptyStateTitle)
        stack.addArrangedSubview(emptyStateSubtitle)
        stack.addArrangedSubview(emptyStateActionBtn)

        NSLayoutConstraint.activate([
            emptyStateView.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            stack.topAnchor.constraint(equalTo: emptyStateView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: emptyStateView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: emptyStateView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: emptyStateView.trailingAnchor)
        ])
    }

    private func updateEmptyStateOverlay() {
        guard hasCompletedInitialLoad && displayedItems.isEmpty else {
            emptyStateView.isHidden = true
            return
        }
        let hasFilter = !filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || activeColorTagFilter != nil
        if hasFilter {
            emptyStateIcon.image = NSImage(systemSymbolName: "line.3.horizontal.decrease.circle", accessibilityDescription: nil)
            emptyStateTitle.stringValue = L("没有匹配当前筛选条件的文件", "No files match your filter")
            emptyStateSubtitle.stringValue = L("当前关键词：\(filterField.stringValue)", "Filter: \(filterField.stringValue)")
            emptyStateActionBtn.title = L("清除筛选", "Clear Filter")
            emptyStateActionBtn.isHidden = false
        } else {
            switch virtualViewMode {
            case .recents:
                emptyStateIcon.image = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)
                emptyStateTitle.stringValue = L("最近 14 天暂无活跃文件", "No recent files in the last 14 days")
                emptyStateSubtitle.stringValue = L("在桌面、文稿、下载或图片中修改的文件会自动出现在这里", "Files modified in Desktop, Documents, Downloads, or Pictures appear here")
                emptyStateActionBtn.isHidden = true
            case .unifiedTrash:
                if !trashPermissionDeniedDirs.isEmpty {
                    emptyStateIcon.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: nil)
                    emptyStateTitle.stringValue = L("需要「完全磁盘访问权限」以读取本机废纸篓", "Full Disk Access Required to Read Trash")
                    emptyStateSubtitle.stringValue = L("你通过 ⌘⌫ 删除的文件已安全移入系统废纸篓，但 macOS 隐私保护禁止第三方应用在未授权时列出 ~/.Trash 内容。请在系统设置中勾选 Prism 后重新打开即可完整显示。", "Deleted files are safely in Trash, but macOS privacy requires Full Disk Access to list ~/.Trash. Enable Prism in System Settings and relaunch.")
                    emptyStateActionBtn.title = L("前往系统设置授权…", "Open System Settings…")
                    emptyStateActionBtn.isHidden = false
                } else {
                    emptyStateIcon.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
                    emptyStateTitle.stringValue = L("废纸篓为空", "Trash is Empty")
                    emptyStateSubtitle.stringValue = L("本机、iCloud 与所有已挂载外置卷中均没有已删除的项目", "No deleted items found across local, iCloud, or external volumes")
                    emptyStateActionBtn.isHidden = true
                }
            case .colorTag(let tagName):
                emptyStateIcon.image = NSImage(systemSymbolName: "tag", accessibilityDescription: nil)
                emptyStateTitle.stringValue = L("暂无标记为「\(tagName)」的项目", "No items tagged \(tagName)")
                emptyStateSubtitle.stringValue = L("右键任意文件或文件夹即可为其添加颜色标签", "Right-click any file or folder to add a color tag")
                emptyStateActionBtn.isHidden = true
            case .rating(_, let label):
                emptyStateIcon.image = NSImage(systemSymbolName: "star", accessibilityDescription: nil)
                emptyStateTitle.stringValue = L("暂无符合「\(label)」的项目", "No items matching \(label)")
                emptyStateSubtitle.stringValue = L("右键任意文件并选择「星级评分」即可快速归档", "Right-click any file and choose Rating to organize")
                emptyStateActionBtn.isHidden = true
            case .ratingSet(let stars):
                let lbl = stars.sorted(by: >).map { L("\($0)星", "\($0)★") }.joined(separator: " + ")
                emptyStateIcon.image = NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)
                emptyStateTitle.stringValue = L("暂无匹配「\(lbl)」的项目", "No items matching \(lbl)")
                emptyStateSubtitle.stringValue = L("可在左侧边栏取消勾选或添加更多星级", "Toggle ratings in the sidebar to adjust the filter")
                emptyStateActionBtn.isHidden = true
            case .none:
                if directoryLoadPermissionDenied {
                    emptyStateIcon.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: nil)
                    emptyStateTitle.stringValue = currentDirectoryTimeMachineNote != nil
                        ? L("需要「完全磁盘访问权限」以查看 Time Machine 备份", "Full Disk Access Required for Time Machine Backups")
                        : L("没有权限读取此目录", "No Permission to Read This Folder")
                    emptyStateSubtitle.stringValue = currentDirectoryTimeMachineNote
                        ?? L("macOS 隐私保护限制了对此目录的访问。请在系统设置 → 隐私与安全性 → 完全磁盘访问权限中勾选 Prism 后重新打开。", "macOS privacy restricts access to this folder. Enable Prism under System Settings → Privacy & Security → Full Disk Access.")
                    emptyStateActionBtn.title = L("前往系统设置授权…", "Open System Settings…")
                    emptyStateActionBtn.isHidden = false
                } else if let tmNote = currentDirectoryTimeMachineNote {
                    emptyStateIcon.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
                    emptyStateTitle.stringValue = L("Time Machine 备份卷", "Time Machine Backup Volume")
                    emptyStateSubtitle.stringValue = tmNote
                    emptyStateActionBtn.title = L("前往系统设置授权…", "Open System Settings…")
                    emptyStateActionBtn.isHidden = false
                } else {
                    emptyStateIcon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                    emptyStateTitle.stringValue = L("此文件夹为空", "This Folder is Empty")
                    emptyStateSubtitle.stringValue = L("拖入文件，或点击下方按钮新建文件夹", "Drop files here or click below to create a new folder")
                    emptyStateActionBtn.title = L("新建文件夹", "New Folder")
                    emptyStateActionBtn.isHidden = (currentArchiveContext != nil)
                }
            }
        }
        emptyStateView.isHidden = false
    }

    @objc private func emptyStateActionClicked() {
        let hasFilter = !filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || activeColorTagFilter != nil
        if hasFilter {
            filterField.stringValue = ""
            activeColorTagFilter = nil
            applyFilterAndSort()
        } else if (virtualViewMode == .unifiedTrash && !trashPermissionDeniedDirs.isEmpty)
            || (virtualViewMode == .none && (directoryLoadPermissionDenied || currentDirectoryTimeMachineNote != nil)) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
        } else if currentArchiveContext == nil && virtualViewMode == .none {
            createNewFolder()
        }
    }

    @objc private func ctxCreateTemplateFile(_ sender: NSMenuItem) {
        guard currentArchiveContext == nil, virtualViewMode == .none else { return }
        guard let spec = sender.representedObject as? (String, String) else { return }
        do {
            let created = try FileOperationQueue.shared.createFile(at: currentURL, name: spec.0, contents: Data(spec.1.utf8))
            delegate?.pane(self, didUpdateStatusText: L("已新建文件：\(created.lastPathComponent)（可 ⌘Z 撤销）", "Created file: \(created.lastPathComponent) (⌘Z to undo)"))
            revealNewlyCreatedItem(at: created, enterRename: theme.autoRenameAfterCreate)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// 安全移至废纸篓 (⌘⌫ / F8)：严格走系统废纸篓并支持 ⌘Z 放回，绝不静默永久删除；若当前项目已在废纸篓内则弹出永久删除二次确认
    @objc public func trashSelectedItems() {
        if currentRemoteContext != nil {
            ctxRemoteDeleteSelected()
            return
        }
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        // 仅当所选项目确实全部位于废纸篓物理目录内时才进入永久删除，严禁仅凭虚拟视图状态误删真实目录文件
        if urls.allSatisfy({ FileOperationQueue.isInsideTrash($0) }) {
            permanentlyDeleteSelectedItems()
            return
        }
        do {
            let trashedURLs = try FileOperationQueue.shared.trashItems(urls)
            let destLabel: String
            if let first = trashedURLs.first {
                destLabel = FileOperationQueue.trashVolumeDisplayName(for: first)
            } else {
                destLabel = L("废纸篓", "Trash")
            }
            removeItemsInPlace(urls: urls)
            delegate?.pane(self, didUpdateStatusText: L("已移至\(destLabel)（\(urls.count) 项，⌘Z 可放回）", "Moved to \(destLabel) (\(urls.count) items, ⌘Z to put back)"))
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// 在废纸篓视图中右键「放回原处」
    @objc public func restoreSelectedTrashedItems() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        do {
            let restored = try FileOperationQueue.shared.restoreFromTrash(urls)
            if restored > 0 {
                delegate?.pane(self, didUpdateStatusText: L("已将 \(restored) 项放回原处", "Put back \(restored) items"))
                refresh()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// 新建项目后统一走高亮聚焦定位管线，并按设置自动进入原地内联重命名或弹窗重命名
    private func revealNewlyCreatedItem(at url: URL, enterRename: Bool) {
        pendingInlineRenameURL = enterRename ? url.standardizedFileURL : nil
        reveal(urls: [url], in: currentURL)
    }

    private func triggerPendingInlineRenameIfNeeded(matchedTargets: Set<String>, expectedGen: Int) {
        guard let renameURL = pendingInlineRenameURL else { return }
        let renameKeys = Self.canonicalRevealPathKeys(for: renameURL)
        guard !renameKeys.isDisjoint(with: matchedTargets) else { return }
        pendingInlineRenameURL = nil
        guard let item = displayedItems.first(where: { !Self.canonicalRevealPathKeys(for: $0.url).isDisjoint(with: renameKeys) }) else { return }
        // 等待网格/列表居中滚动与右键菜单收尾后再开启内联重命名，确保输入框定位准确且不被抢走焦点
        let delay: TimeInterval = (viewMode == .grid) ? 0.13 : 0.04
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.loadGeneration == expectedGen else { return }
            let latestItem = self.displayedItems.first(where: { $0.id == item.id }) ?? item
            switch self.theme.renameStyle {
            case .inline:
                if !self.beginInlineRename(for: latestItem) {
                    self.showClassicRenameDialog(for: latestItem)
                }
            case .dialog:
                self.showClassicRenameDialog(for: latestItem)
            }
        }
    }

    @objc public func createNewFolder() {
        guard currentArchiveContext == nil, virtualViewMode == .none else { return }
        do {
            let created = try FileOperationQueue.shared.createFolder(at: currentURL, name: L("新建文件夹", "New Folder"))
            delegate?.pane(self, didUpdateStatusText: L("已新建文件夹：\(created.lastPathComponent)（可 ⌘Z 撤销）", "Created folder: \(created.lastPathComponent) (⌘Z to undo)"))
            revealNewlyCreatedItem(at: created, enterRename: theme.autoRenameAfterCreate)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// 单项快速重命名（回车 / F2 / 右键「重命名」/ 文件菜单）：支持原地内联重命名（默认）与经典弹窗重命名两种样式
    @objc public func renameSelectedItem() {
        guard currentArchiveContext == nil, virtualViewMode != .unifiedTrash else { return }
        let realItems = selectedFileItems().filter {
            $0.archivePath == nil &&
            $0.utiIdentifier != TimeMachineVolumeService.snapshotUTI &&
            !FileOperationQueue.isInsideTrash($0.url)
        }
        guard !realItems.isEmpty else { return }
        if realItems.count > 1 {
            ctxBatchRename()
            return
        }
        cancelInlineRename()
        let item = realItems[0]
        switch theme.renameStyle {
        case .inline:
            if !beginInlineRename(for: item) {
                showClassicRenameDialog(for: item)
            }
        case .dialog:
            showClassicRenameDialog(for: item)
        }
    }

    private func gridIndexPath(for item: FileItem) -> IndexPath? {
        if theme.groupByKind && !groupedGridSections.isEmpty {
            for (secIdx, sec) in groupedGridSections.enumerated() {
                if let itemIdx = sec.items.firstIndex(where: { $0.id == item.id }) {
                    return IndexPath(item: itemIdx, section: secIdx)
                }
            }
            return nil
        }
        guard let idx = displayedItems.firstIndex(where: { $0.id == item.id }) else { return nil }
        return IndexPath(item: idx, section: 0)
    }

    /// 原地内联重命名：挂载在 contentAreaContainer 顶层，直接在文件名标签上呈现高亮编辑框，自动仅选中主干，支持 ⌘A / ⌘C / ⌘V / ⌘X / ⌘Z、回车提交、Esc 取消
    @discardableResult
    private func beginInlineRename(for item: FileItem) -> Bool {
        let container = contentAreaContainer
        container.wantsLayer = true
        let targetFrame: NSRect
        let textAlignment: NSTextAlignment
        let textFont: NSFont

        switch viewMode {
        case .grid:
            guard let ip = gridIndexPath(for: item) else { return false }
            if collectionView.item(at: ip) == nil {
                collectionView.scrollToItems(at: [ip], scrollPosition: .nearestVerticalEdge)
                collectionView.layoutSubtreeIfNeeded()
            }
            guard let gridItem = collectionView.item(at: ip) as? PrismGridItem else { return false }
            gridItem.view.layoutSubtreeIfNeeded()
            let labelRectInItem = gridItem.nameLabelFrameInItemView
            let rectInContainer = gridItem.view.convert(labelRectInItem, to: container)
            guard rectInContainer.width > 0, rectInContainer.height > 0 else { return false }
            let desiredWidth = min(max(rectInContainer.width + 24, 130), max(130, container.bounds.width - 16))
            let maxX = max(6, container.bounds.width - desiredWidth - 6)
            let originX = min(max(6, rectInContainer.midX - desiredWidth / 2), maxX)
            let fieldHeight: CGFloat = 24
            let maxY = max(6, container.bounds.height - fieldHeight - 6)
            let originY = min(max(6, rectInContainer.midY - fieldHeight / 2), maxY)
            targetFrame = NSRect(x: originX, y: originY, width: desiredWidth, height: fieldHeight)
            textAlignment = .center
            textFont = .systemFont(ofSize: 12, weight: .medium)

        case .list:
            guard let row = displayedItems.firstIndex(where: { $0.id == item.id }) else { return false }
            tableView.scrollRowToVisible(row)
            tableView.layoutSubtreeIfNeeded()
            let nameCol = max(0, tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("name")))
            var rect = tableView.convert(tableView.frameOfCell(atColumn: nameCol, row: row), to: container)
            if let cell = tableView.view(atColumn: nameCol, row: row, makeIfNecessary: false) as? NSTableCellView,
               let tf = cell.textField {
                rect = cell.convert(tf.frame, to: container)
                rect.origin.x -= 4
                rect.size.width = max(rect.width + 24, 180)
            } else {
                rect.origin.x += 24
                rect.size.width = max(rect.width - 28, 180)
            }
            let fieldHeight: CGFloat = 22
            rect.size.width = min(rect.width, max(120, container.bounds.width - rect.origin.x - 8))
            rect.origin.y = min(max(4, rect.midY - fieldHeight / 2), max(4, container.bounds.height - fieldHeight - 4))
            rect.size.height = fieldHeight
            targetFrame = rect
            textAlignment = .left
            textFont = .systemFont(ofSize: 12.5)

        case .column:
            guard let row = displayedItems.firstIndex(where: { $0.id == item.id }) else { return false }
            columnTableView.scrollRowToVisible(row)
            columnTableView.layoutSubtreeIfNeeded()
            var rect = columnTableView.convert(columnTableView.frameOfCell(atColumn: 0, row: row), to: container)
            if let cell = columnTableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView,
               let tf = cell.textField {
                rect = cell.convert(tf.frame, to: container)
                rect.origin.x -= 3
                rect.size.width = max(rect.width + 16, 140)
            } else {
                rect.origin.x += 22
                rect.size.width = max(rect.width - 26, 140)
            }
            let fieldHeight: CGFloat = 22
            rect.size.width = min(rect.width, max(120, container.bounds.width - rect.origin.x - 8))
            rect.origin.y = min(max(4, rect.midY - fieldHeight / 2), max(4, container.bounds.height - fieldHeight - 4))
            rect.size.height = fieldHeight
            targetFrame = rect
            textAlignment = .left
            textFont = .systemFont(ofSize: 12.5)

        case .gallery:
            return false
        }

        let field = PrismEditableTextField(frame: targetFrame)
        field.stringValue = item.url.lastPathComponent
        field.alignment = textAlignment
        field.font = textFont
        field.isEnabled = true
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = NSColor.textBackgroundColor
        field.textColor = NSColor.labelColor
        field.focusRingType = .exterior
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.wantsLayer = true
        field.layer?.zPosition = 999
        field.layer?.cornerRadius = 5
        field.layer?.borderWidth = 2.0
        field.layer?.borderColor = NSColor.controlAccentColor.cgColor
        field.delegate = self

        container.addSubview(field, positioned: .above, relativeTo: nil)
        inlineRenameField = field
        inlineRenameTargetItem = item
        inlineRenameStartTime = ProcessInfo.processInfo.systemUptime
        inlineRenameRefocusAttempts = 0

        // 延迟到当前事件/右键菜单收尾完成后再激活焦点并选中主干；绝不重复调用 selectText(nil) 导致 AppKit 反复触发 endEditing 销毁编辑框
        DispatchQueue.main.async { [weak self, weak field] in
            guard let self, let field, self.inlineRenameField === field else { return }
            self.activateInlineRenameEditor(field, item: item)
        }
        return true
    }

    private func activateInlineRenameEditor(_ field: NSTextField, item: FileItem) {
        isActivatingInlineRename = true
        defer { isActivatingInlineRename = false }
        view.window?.makeKey()
        if field.currentEditor() == nil {
            _ = view.window?.makeFirstResponder(field)
        }
        selectFilenameStem(in: field, isDirectory: item.isDirectory, isPackage: item.isPackage)
    }

    private func selectFilenameStem(in field: NSTextField, isDirectory: Bool, isPackage: Bool) {
        if field.currentEditor() == nil {
            field.selectText(nil)
        }
        guard let editor = field.currentEditor() else { return }
        let originalName = field.stringValue
        let fullLen = (originalName as NSString).length
        guard !isDirectory || isPackage else {
            editor.selectedRange = NSRange(location: 0, length: fullLen)
            return
        }
        let ext = (originalName as NSString).pathExtension
        guard !ext.isEmpty else {
            editor.selectedRange = NSRange(location: 0, length: fullLen)
            return
        }
        let stemLen = fullLen - (ext as NSString).length - 1
        if stemLen > 0 {
            editor.selectedRange = NSRange(location: 0, length: stemLen)
        } else {
            editor.selectedRange = NSRange(location: 0, length: fullLen)
        }
    }

    private func cancelInlineRename() {
        finishInlineRename(commit: false)
    }

    private func finishInlineRename(commit: Bool) {
        guard !isCommittingInlineRename, let field = inlineRenameField, let target = inlineRenameTargetItem else { return }
        isCommittingInlineRename = true
        defer { isCommittingInlineRename = false }

        let newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.delegate = nil
        field.removeFromSuperview()
        inlineRenameField = nil
        inlineRenameTargetItem = nil
        tableView.cancelPendingRename()
        columnTableView.cancelPendingRename()

        if commit {
            commitRename(item: target, newName: newName)
        } else {
            switch viewMode {
            case .list: view.window?.makeFirstResponder(tableView)
            case .grid: view.window?.makeFirstResponder(collectionView)
            case .column: view.window?.makeFirstResponder(columnTableView)
            case .gallery: view.window?.makeFirstResponder(galleryStripCollection)
            }
        }
    }

    private func showClassicRenameDialog(for item: FileItem) {
        let originalName = item.url.lastPathComponent
        let alert = NSAlert()
        alert.messageText = L("重命名", "Rename")
        alert.informativeText = L("输入新名称（已自动保留后缀，按回车确认，支持 ⌘A / ⌘C / ⌘V 与 ⌘Z 撤销）：", "Enter a new name (extension preserved; Return to confirm, ⌘Z to undo):")
        let input = PrismEditableTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        input.stringValue = originalName
        alert.accessoryView = input
        alert.addButton(withTitle: L("重命名", "Rename"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        alert.window.initialFirstResponder = input
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self, weak input] in
            guard let self, let input else { return }
            alert.window.makeFirstResponder(input)
            self.selectFilenameStem(in: input, isDirectory: item.isDirectory, isPackage: item.isPackage)
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        commitRename(item: item, newName: newName)
    }

    private func commitRename(item: FileItem, newName: String) {
        let originalName = item.url.lastPathComponent
        guard !newName.isEmpty, newName != originalName else {
            switch viewMode {
            case .list: view.window?.makeFirstResponder(tableView)
            case .grid: view.window?.makeFirstResponder(collectionView)
            case .column: view.window?.makeFirstResponder(columnTableView)
            case .gallery: view.window?.makeFirstResponder(galleryStripCollection)
            }
            return
        }
        if theme.warnBeforeChangingExtension && (!item.isDirectory || item.isPackage) {
            let oldExt = (originalName as NSString).pathExtension.lowercased()
            let newExt = (newName as NSString).pathExtension.lowercased()
            if !oldExt.isEmpty && oldExt != newExt {
                let warn = NSAlert()
                warn.alertStyle = .warning
                warn.messageText = newExt.isEmpty
                    ? L("确定要移除扩展名「.\(oldExt)」吗？", "Remove the \".\(oldExt)\" extension?")
                    : L("确定要将扩展名从「.\(oldExt)」更改为「.\(newExt)」吗？", "Change extension from \".\(oldExt)\" to \".\(newExt)\"?")
                warn.informativeText = L("更改文件扩展名可能会导致文件无法使用默认应用程序打开（可在偏好设置中关闭此警告）。", "Changing the file extension may prevent it from opening with its default app (can be disabled in Preferences).")
                warn.addButton(withTitle: newExt.isEmpty ? L("移除扩展名", "Remove Extension") : L("使用 .\(newExt)", "Use .\(newExt)"))
                warn.addButton(withTitle: L("保持 .\(oldExt)", "Keep .\(oldExt)"))
                if warn.runModal() != .alertFirstButtonReturn {
                    return
                }
            }
        }
        do {
            let renamed = try FileOperationQueue.shared.renameItem(at: item.url, to: newName)
            delegate?.pane(self, didUpdateStatusText: L("已重命名：\(originalName) → \(renamed.lastPathComponent)（可 ⌘Z 撤销）", "Renamed: \(originalName) → \(renamed.lastPathComponent) (⌘Z to undo)"))
            applyInPlaceRename(oldURL: item.url, newURL: renamed)
        } catch {
            let errAlert = NSAlert(error: error)
            errAlert.runModal()
        }
    }

    /// 用所选项目新建文件夹（⌃⌘N / 右键菜单）：原子移入并支持单步 ⌘Z 全部还原
    @objc public func createNewFolderWithSelection() {
        guard currentArchiveContext == nil, virtualViewMode == .none else { return }
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else {
            createNewFolder()
            return
        }
        let alert = NSAlert()
        alert.messageText = L("用所选的 \(urls.count) 个项目新建文件夹", "New Folder with \(urls.count) Selected Items")
        alert.informativeText = L("所有选中项目将原子移入该文件夹，支持单步 ⌘Z 还原：", "All selected items will be moved into this folder (undoable with ⌘Z):")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        input.stringValue = L("新建文件夹", "New Folder")
        alert.accessoryView = input
        alert.addButton(withTitle: L("创建并移入", "Create & Move"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let created = try FileOperationQueue.shared.newFolderWithSelection(urls: urls, in: currentURL, folderName: name.isEmpty ? L("新建文件夹", "New Folder") : name)
            delegate?.pane(self, didUpdateStatusText: L("已将 \(urls.count) 项收纳至「\(created.lastPathComponent)」（可 ⌘Z 撤销）", "Grouped \(urls.count) items into \"\(created.lastPathComponent)\" (⌘Z to undo)"))
            revealNewlyCreatedItem(at: created, enterRename: false)
        } catch {
            let errAlert = NSAlert(error: error)
            errAlert.runModal()
        }
    }

    /// 拖放悬停 0.65 秒自动弹开目标子文件夹（Spring-Loaded Folders）
    private func scheduleSpringLoad(for folderURL: URL) {
        guard folderURL.standardizedFileURL != currentURL.standardizedFileURL else {
            cancelSpringLoad()
            return
        }
        if springLoadTargetURL?.standardizedFileURL == folderURL.standardizedFileURL, springLoadTimer != nil {
            return
        }
        cancelSpringLoad()
        springLoadTargetURL = folderURL
        let target = folderURL
        springLoadTimer = Timer.scheduledTimer(withTimeInterval: 0.85, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.springLoadTargetURL?.standardizedFileURL == target.standardizedFileURL else { return }
                self.setGridDropTargetHighlight(nil)
                self.cancelSpringLoad()
                self.delegate?.pane(self, didUpdateStatusText: L("已自动展开文件夹：\(target.lastPathComponent)", "Auto-expanded folder: \(target.lastPathComponent)"))
                self.navigate(to: target)
            }
        }
    }

    private func cancelSpringLoad() {
        springLoadTimer?.invalidate()
        springLoadTimer = nil
        springLoadTargetURL = nil
    }

    private func setGridDropTargetHighlight(_ indexPath: IndexPath?) {
        if hoveredGridDropIndexPath == indexPath { return }
        if let oldIP = hoveredGridDropIndexPath,
           let oldItem = collectionView.item(at: oldIP) as? PrismGridItem {
            oldItem.isDropTarget = false
        }
        hoveredGridDropIndexPath = indexPath
        if let newIP = indexPath,
           let newItem = collectionView.item(at: newIP) as? PrismGridItem {
            newItem.isDropTarget = true
        }
    }

    @objc public func createNewFile() {
        guard currentArchiveContext == nil, virtualViewMode == .none else { return }
        let alert = NSAlert()
        alert.messageText = L("新建文件", "New File")
        alert.informativeText = L("输入新文件名（支持任意后缀如 .txt / .md / .py / .swift）", "Enter filename (supports any extension such as .txt / .md / .py / .swift)")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.stringValue = "untitled.txt"
        alert.accessoryView = input
        alert.addButton(withTitle: L("创建", "Create"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains("/") else { return }
            do {
                let created = try FileOperationQueue.shared.createFile(at: currentURL, name: name, contents: Data())
                delegate?.pane(self, didUpdateStatusText: L("已新建文件：\(created.lastPathComponent)（可 ⌘Z 撤销）", "Created file: \(created.lastPathComponent) (⌘Z to undo)"))
                revealNewlyCreatedItem(at: created, enterRename: false)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    @objc public func openCurrentInExternalTerminal() {
        SystemIntegrationService.openInSystemTerminal(directory: currentURL)
    }

    // MARK: - Context Menu (真彩色圆点 + 自定义颜色标签 + 压缩包免解压阅读器 + 零商业品牌名)
    @objc private func handleLocalizationChanged() {
        let viewLabels = [L("列表", "List"), L("网格", "Grid"), L("分栏", "Columns"), L("画廊", "Gallery")]
        for (idx, lbl) in viewLabels.enumerated() where idx < viewModeControl.segmentCount {
            viewModeControl.setLabel(lbl, forSegment: idx)
        }
        backBtn.toolTip = L("后退 (⌘[) · 长按或右键查看后退历史", "Back (⌘[) · Hold or right-click for history")
        forwardBtn.toolTip = L("前进 (⌘]) · 长按或右键查看前进历史", "Forward (⌘]) · Hold or right-click for history")
        upBtn.toolTip = L("上一级 (⌘↑) · 长按或右键选择上级目录", "Up (⌘↑) · Hold or right-click for parent folders")
        pathHistoryBtn.toolTip = L("历史前往路径（最近 30 条 · 清空地址栏亦可自动展开）", "Recent Paths (Last 30 · Also opens when clearing path bar)")
        copyPathBtn.toolTip = L("一键复制当前路径 (⌥⌘C)", "Copy Current Path (⌥⌘C)")
        pasteGoBtn.toolTip = L("粘贴路径并直达 (⌥⌘G)", "Paste Path & Go (⌥⌘G)")
        scriptsBtn.toolTip = L("个人快捷脚本（在当前目录一键运行脚本库中的 Python/Shell/可执行脚本）", "Custom Scripts (Run Python/Shell/executable scripts in current folder)")
        sortBtn.toolTip = L("排序方式（在分组、网格、列表、分栏与画廊视图下均可自由排序）", "Sort By (Works across grouped, grid, list, column, and gallery views)")
        groupByKindBtn.toolTip = L("网格分组（左键开关 · 右键选择分组方式、组内排序与折叠展开策略）", "Grid Grouping (Click to toggle · Right-click for grouping & collapse options)")
        columnsBtn.toolTip = L("自定义属性列（可搜索）", "Customize Columns (Searchable)")
        pathField.placeholderString = L("输入或粘贴路径回车直达（⌘L 聚焦 · 空白/↓ 查看历史）", "Type or paste path and press Return (⌘L focus · Empty/↓ for history)")
        refreshInlineSearchScopeUI()

        columnPreviewOpenBtn?.title = L("打开", "Open")
        columnPreviewQLBtn?.title = L("预览", "Preview")
        columnPreviewInspectBtn?.title = L("属性", "Info")
        columnPreviewCopyBtn?.title = L("复制路径", "Copy Path")
        columnPreviewTermBtn?.title = L("终端", "Terminal")
        columnPreviewPDFStudioBtn?.title = L("在 PDF 工具中编辑 / 批注", "Edit / Annotate in PDF Studio")
        columnPreviewBasicTitle.stringValue = L("信息与权限", "Info & Permissions")
        columnPreviewQuickHeader.stringValue = L("快速标注（标签 · 星级）", "Quick Markup (Tags · Rating)")
        columnPreviewCommentHeader.stringValue = L("Spotlight 备注", "Spotlight Comments")
        columnPreviewCommentSaveBtn?.title = L("保存", "Save")
        for btn in columnPreviewStarButtons {
            btn.toolTip = L("设为 \(btn.tag) 星（再次点击同星清除）", "Set \(btn.tag) Star(s) (Click again to clear)")
        }
        rebuildColumnPreviewTagDots()

        if let firstCol = columnTableView.tableColumns.first {
            firstCol.title = L("名称", "Name")
        }
        rebuildTableColumns()
        rebuildContextMenus()
        rebuildGroupedGridSections()
        tableView.reloadData()
        collectionView.reloadData()
        columnTableView.reloadData()
        refreshUniversalPreviewForCurrentSelection()
        updateStatusBar()
        updateEmptyStateOverlay()
    }

    @objc private func rebuildContextMenus() {
        // 四视图各自持有独立 NSMenu 实例，避免跨视图右键时系统 Services 插件项状态竞争
        tableView.menu = buildContextMenu()
        collectionView.menu = buildContextMenu()
        columnTableView.menu = buildContextMenu()
        galleryStripCollection.menu = buildContextMenu()
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.allowsContextMenuPlugIns = true
        menu.delegate = self
        return menu
    }

    private func makeSingleContextMenuItem(for actionID: String, customTitle: String?, selected: [FileItem], urls: [URL]) -> NSMenuItem? {
        let label = { (fallback: String) -> String in
            if let c = customTitle, !c.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return c }
            return fallback
        }
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "heif", "tiff", "tif", "bmp", "gif"]
        let isSinglePackage = selected.count == 1 && selected[0].isDirectory && selected[0].isPackage && selected[0].archivePath == nil
        let siblingFolders = selected.filter { $0.isDirectory && !$0.isPackage && $0.archivePath == nil }
        let isInVirtualView = (virtualViewMode != .none)

        switch actionID {
        case "newFolderWithSelection":
            guard !urls.isEmpty && currentArchiveContext == nil else { return nil }
            let mi = NSMenuItem(title: label(L("用所选的 \(urls.count) 个项目新建文件夹 (⌃⌘N)", "New Folder with Selection (\(urls.count) Items) (⌃⌘N)")), action: #selector(createNewFolderWithSelection), keyEquivalent: "")
            mi.target = self
            return mi

        case "compareMergeFolders":
            guard siblingFolders.count == 2 && currentArchiveContext == nil else { return nil }
            let mi = NSMenuItem(title: label(L("对比并合并这两个文件夹…", "Compare & Merge Two Folders…")), action: #selector(ctxCompareMergeSelectedFolders), keyEquivalent: "")
            mi.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil)
            mi.target = self
            return mi

        case "mergeSelectedFolders":
            guard siblingFolders.count >= 2 && currentArchiveContext == nil else { return nil }
            let mi = NSMenuItem(title: label(L("合并所选的 \(siblingFolders.count) 个目录…", "Merge \(siblingFolders.count) Selected Folders…")), action: #selector(ctxMergeSelectedFolders), keyEquivalent: "")
            mi.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
            mi.target = self
            return mi

        case "revealInEnclosingFolder":
            guard isInVirtualView, !urls.isEmpty else { return nil }
            let mi = NSMenuItem(title: label(L("在原目录中定位显示", "Show in Enclosing Folder")), action: #selector(ctxRevealInEnclosingFolder), keyEquivalent: "")
            mi.image = NSImage(systemSymbolName: "scope", accessibilityDescription: nil)
            mi.target = self
            return mi

        case "open":
            let mi = NSMenuItem(title: label(L10n("ctx.open", "打开 / 进入")), action: #selector(ctxOpen), keyEquivalent: "")
            mi.target = self
            return mi

        case "openWith":
            let item = NSMenuItem(title: label(L10n("ctx.openWith", "打开方式")), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            if let first = urls.first {
                let ext = first.pathExtension.lowercased()
                if selected.first?.isDirectory != true {
                    let editorItem = NSMenuItem(
                        title: L("Prism 内置代码编辑器（零常驻）", "Prism Built-In Code Editor"),
                        action: #selector(ctxOpenInBuiltinCodeEditor),
                        keyEquivalent: ""
                    )
                    editorItem.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: nil)
                    editorItem.target = self
                    sub.addItem(editorItem)
                }
                if ext == "pdf" && selected.first?.isDirectory != true {
                    let pdfItem = NSMenuItem(
                        title: L("Prism PDF 工具（内置）", "Prism PDF Studio (Built-In)"),
                        action: #selector(ctxOpenWithBuiltInPDFStudio),
                        keyEquivalent: ""
                    )
                    if let sym = NSImage(systemSymbolName: "doc.richtext", accessibilityDescription: nil) {
                        sym.size = NSSize(width: 16, height: 16)
                        pdfItem.image = sym
                    }
                    pdfItem.target = self
                    sub.addItem(pdfItem)
                    sub.addItem(.separator())
                }
                let canOpenInComicReader = (selected.first?.isDirectory == true && !isSinglePackage)
                    || ext == "pdf"
                    || selected.first?.isArchive == true
                    || ArchiveService.allReaderMediaExtensions.contains(ext)
                if canOpenInComicReader {
                    let readerItem = NSMenuItem(
                        title: L("Prism 内置漫画/图集阅读器", "Prism Built-in Comic & Gallery Reader"),
                        action: #selector(ctxOpenWithBuiltInComicReader),
                        keyEquivalent: ""
                    )
                    if let sym = NSImage(systemSymbolName: "book.pages.fill", accessibilityDescription: nil) {
                        sym.size = NSSize(width: 16, height: 16)
                        readerItem.image = sym
                    }
                    readerItem.target = self
                    sub.addItem(readerItem)
                    sub.addItem(.separator())
                }
                let apps = SystemIntegrationService.applicationsToOpen(url: first)
                if apps.isEmpty {
                    let empty = NSMenuItem(title: L("无可用应用程序", "No Available Applications"), action: nil, keyEquivalent: "")
                    empty.isEnabled = false
                    sub.addItem(empty)
                } else {
                    for app in apps.prefix(24) {
                        let title = app.isDefault ? L("\(app.displayName)（默认）", "\(app.displayName) (Default)") : app.displayName
                        let mi = NSMenuItem(title: title, action: #selector(ctxOpenWithApp(_:)), keyEquivalent: "")
                        let icon = NSWorkspace.shared.icon(forFile: app.appURL.path)
                        icon.size = NSSize(width: 16, height: 16)
                        mi.image = icon
                        mi.representedObject = app.appURL
                        mi.target = self
                        sub.addItem(mi)
                        if app.isDefault && apps.count > 1 { sub.addItem(.separator()) }
                    }
                }
                sub.addItem(.separator())
                let other = NSMenuItem(title: L("其他应用程序…", "Other Application…"), action: #selector(ctxOpenWithOtherApp), keyEquivalent: "")
                other.target = self
                sub.addItem(other)
            } else {
                let empty = NSMenuItem(title: L("请先选择文件", "Please select files first"), action: nil, keyEquivalent: "")
                empty.isEnabled = false
                sub.addItem(empty)
            }
            if isSinglePackage {
                sub.addItem(.separator())
                let pkg = NSMenuItem(title: L10n("ctx.showPackageContents", "显示包内容"), action: #selector(ctxShowPackageContents), keyEquivalent: "")
                pkg.target = self
                sub.addItem(pkg)
            }
            item.submenu = sub
            return item

        case "openInNewTab":
            let mi = NSMenuItem(title: label(L10n("ctx.openInNewTab", "在新标签页中打开")), action: #selector(ctxOpenInNewTab), keyEquivalent: "")
            mi.target = self
            return mi

        case "openArchiveReader":
            guard selected.first?.isArchive == true else { return nil }
            let mi = NSMenuItem(title: label(L10n("ctx.archiveReader", "在压缩包阅读器中直接浏览（免解压）")), action: #selector(ctxOpenInArchiveReader), keyEquivalent: "")
            mi.target = self
            return mi

        case "quickLook":
            let mi = NSMenuItem(title: label(L10n("ctx.quickLook", "空格快速预览")), action: #selector(ctxQuickLook), keyEquivalent: "")
            mi.target = self
            return mi

        case "inspector":
            let mi = NSMenuItem(title: label(L10n("ctx.inspector", L("详细属性 (⌘I)", "Detailed Info (⌘I)"))), action: #selector(ctxShowInspector), keyEquivalent: "")
            mi.target = self
            return mi

        case "addToFavorites":
            let folderTargets = selected.filter { $0.isDirectory && !$0.isPackage && $0.archivePath == nil }
            guard !folderTargets.isEmpty || currentArchiveContext == nil else { return nil }
            let mi = NSMenuItem(title: label(L("添加到侧边栏常用收藏", "Add to Sidebar Favorites")), action: #selector(ctxPinToSidebarFavorites), keyEquivalent: "")
            mi.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil)
            mi.target = self
            return mi

        case "wallpaperSubmenu":
            guard currentArchiveContext == nil else { return nil }
            let selectedDirs = selected.filter { $0.isDirectory && !$0.isPackage && $0.archivePath == nil }
            let firstImage = selected.first(where: { !$0.isDirectory && $0.archivePath == nil && imageExts.contains($0.url.pathExtension.lowercased()) })
            let wpItem = NSMenuItem(title: label(L("壁纸与动态背景", "Wallpaper & Background")), action: nil, keyEquivalent: "")
            wpItem.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: nil)
            let wpSub = NSMenu()
            func addWP(_ title: String, _ sel: Selector) {
                let mi = NSMenuItem(title: title, action: sel, keyEquivalent: "")
                mi.target = self
                wpSub.addItem(mi)
            }

            if let _ = firstImage {
                addWP(L("设为当前目录壁纸（并应用到所有子目录）", "Set as Folder Wallpaper (Inherit Subfolders)"), #selector(ctxSetImageAsCurrentDirWallpaperInherited))
                addWP(L("仅设为当前目录壁纸（不向下继承）", "Set as Current Folder Wallpaper Only"), #selector(ctxSetImageAsCurrentDirWallpaperOnly))
                addWP(L("设为 Prism 全局壁纸", "Set as Prism Global Wallpaper"), #selector(ctxSetAsPrismWallpaper))
                wpSub.addItem(.separator())
                addWP(L("设为当前屏幕桌面壁纸", "Set as Current Desktop Wallpaper"), #selector(ctxSetAsCurrentDesktopWallpaper))
                addWP(L("设为所有屏幕桌面壁纸", "Set as All Desktops Wallpaper"), #selector(ctxSetAsAllDesktopWallpapers))
            } else if !selectedDirs.isEmpty {
                let n = selectedDirs.count
                let suffix = n > 1 ? L("（批量 \(n) 个目录）", " (\(n) folders)") : L("（向下继承子目录）", " (Inherit)")
                addWP(L("各自取首张图片设为目录壁纸\(suffix)", "Use First Photo as Wallpaper\(suffix)"), #selector(ctxBatchDirsWallpaperFirstPhoto))
                addWP(L("各自取随机图片设为目录壁纸\(suffix)", "Use Random Photo as Wallpaper\(suffix)"), #selector(ctxBatchDirsWallpaperRandomPhoto))
                addWP(L("各自开启目录幻灯片壁纸\(suffix)", "Enable Folder Slideshow Wallpaper\(suffix)"), #selector(ctxBatchDirsWallpaperSlideshow))
                addWP(L("批量指定同一张固定图片作为壁纸…", "Choose Fixed Wallpaper Image…"), #selector(ctxBatchDirsWallpaperFixedImage))
                addWP(L("设为禁用壁纸（纯色/毛玻璃）\(suffix)", "Disable Wallpaper (Solid/Glass)\(suffix)"), #selector(ctxBatchDirsWallpaperDisabled))
                wpSub.addItem(.separator())
                addWP(L("清除所选目录的独立壁纸规则", "Clear Folder Wallpaper Rules"), #selector(ctxBatchDirsWallpaperClear))
            } else if virtualViewMode == .none {
                addWP(L("当前目录：取首张图片设为壁纸（向下继承）", "Current Folder: First Photo (Inherit)"), #selector(ctxCurrentDirWallpaperFirstPhoto))
                addWP(L("当前目录：取随机图片设为壁纸（向下继承）", "Current Folder: Random Photo (Inherit)"), #selector(ctxCurrentDirWallpaperRandomPhoto))
                addWP(L("当前目录：开启目录幻灯片轮播（向下继承）", "Current Folder: Slideshow (Inherit)"), #selector(ctxCurrentDirWallpaperSlideshow))
                addWP(L("当前目录：选择固定壁纸图片…", "Current Folder: Choose Fixed Image…"), #selector(ctxCurrentDirWallpaperFixedImage))
                addWP(L("当前目录：禁用壁纸（纯色/毛玻璃）", "Current Folder: Disable Wallpaper"), #selector(ctxCurrentDirWallpaperDisabled))
                addWP(L("清除当前目录的壁纸规则", "Clear Current Folder Wallpaper Rule"), #selector(ctxCurrentDirWallpaperClear))
            }
            wpSub.addItem(.separator())
            addWP(L("切换下一张幻灯片壁纸", "Next Slideshow Wallpaper"), #selector(ctxNextWallpaperSlideshow))
            addWP(L("打开「壁纸与背景」中心…", "Open Wallpaper & Backdrop…"), #selector(ctxOpenWallpaperManager))
            addWP(L("调整视觉主题与界面布局…", "Adjust Theme & Appearance…"), #selector(ctxOpenWallpaperSettings))
            wpItem.submenu = wpSub
            return wpItem

        case "shareNative":
            let shareIt = NSMenuItem(title: label(L10n("ctx.share", "共享… (AirDrop / 系统扩展)")), action: #selector(ctxNativeShare), keyEquivalent: "")
            shareIt.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
            shareIt.target = self
            return shareIt

        case "shareAirDrop":
            let airdropIt = NSMenuItem(title: label(L10n("ctx.airdrop", "通过 AirDrop 隔空投送")), action: #selector(ctxAirDrop), keyEquivalent: "")
            airdropIt.image = NSImage(systemSymbolName: "airplayaudio", accessibilityDescription: nil)
            airdropIt.target = self
            return airdropIt

        case "shareLocalSend":
            let lsItem = NSMenuItem(title: label(L10n("ctx.localsend", "通过 LocalSend 局域网分享")), action: #selector(ctxShareLocalSend), keyEquivalent: "")
            lsItem.target = self
            if let lsApp = SystemIntegrationService.detectLocalSendApp() {
                let icon = NSWorkspace.shared.icon(forFile: lsApp.path)
                icon.size = NSSize(width: 16, height: 16)
                lsItem.image = icon
            } else {
                lsItem.title = L("通过 LocalSend 分享（未安装，点击获取）", "Share via LocalSend (Not Installed)")
                lsItem.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
            }
            return lsItem

        case "quickActions":
            let qaItem = NSMenuItem(title: label(L10n("ctx.quickActions", "快速操作与系统服务")), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let localURLs = selected.filter { $0.archivePath == nil }.map(\.url)
            let actions = SystemIntegrationService.cachedQuickActions(matching: localURLs)
            let shortcuts = actions.filter(\.isShortcutService)
            let workflows = actions.filter { $0.kind == .automatorWorkflow }
            if shortcuts.isEmpty && workflows.isEmpty {
                let empty = NSMenuItem(title: L("未检测到匹配的快捷指令或工作流", "No matching Shortcuts or Workflows found"), action: nil, keyEquivalent: "")
                empty.isEnabled = false
                sub.addItem(empty)
            } else {
                if !shortcuts.isEmpty {
                    let hdr = NSMenuItem(title: L("快捷指令（快速操作）", "Shortcuts (Quick Actions)"), action: nil, keyEquivalent: "")
                    hdr.isEnabled = false
                    sub.addItem(hdr)
                    for act in shortcuts.prefix(15) {
                        let mi = NSMenuItem(title: act.title, action: #selector(ctxRunQuickAction(_:)), keyEquivalent: "")
                        mi.image = NSImage(systemSymbolName: "bolt.circle", accessibilityDescription: nil)
                        mi.representedObject = act
                        mi.target = self
                        sub.addItem(mi)
                    }
                }
                if !workflows.isEmpty {
                    if !shortcuts.isEmpty { sub.addItem(.separator()) }
                    let hdr = NSMenuItem(title: L("系统与用户工作流", "System & User Workflows"), action: nil, keyEquivalent: "")
                    hdr.isEnabled = false
                    sub.addItem(hdr)
                    for act in workflows.prefix(15) {
                        let mi = NSMenuItem(title: act.title, action: #selector(ctxRunQuickAction(_:)), keyEquivalent: "")
                        mi.image = NSImage(systemSymbolName: "gearshape.2", accessibilityDescription: nil)
                        mi.representedObject = act
                        mi.target = self
                        sub.addItem(mi)
                    }
                }
            }
            sub.addItem(.separator())
            let openSvcDir = NSMenuItem(title: L("打开系统服务目录 (~/Library/Services)…", "Open Services Folder (~/Library/Services)…"), action: #selector(ctxOpenServicesDirectory), keyEquivalent: "")
            openSvcDir.target = self
            sub.addItem(openSvcDir)
            qaItem.submenu = sub
            return qaItem

        case "appServices":
            guard currentArchiveContext == nil else { return nil }
            let localURLs = selected.filter { $0.archivePath == nil }.map(\.url)
            guard !localURLs.isEmpty else { return nil }
            let appServices = SystemIntegrationService.cachedQuickActions(matching: localURLs).filter { $0.kind == .appService }
            guard !appServices.isEmpty else { return nil }
            let rootItem = NSMenuItem(title: label(L("第三方应用服务", "Third-Party App Services")), action: nil, keyEquivalent: "")
            rootItem.image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil)
            let sub = NSMenu()
            var lastAppName: String? = nil
            for act in appServices.prefix(30) {
                if let prev = lastAppName, let cur = act.appName, prev != cur {
                    sub.addItem(.separator())
                }
                lastAppName = act.appName
                let mi = NSMenuItem(title: act.title, action: #selector(ctxRunQuickAction(_:)), keyEquivalent: "")
                if let appPath = act.appPath {
                    mi.image = Self.appIcon16(forPath: appPath)
                } else {
                    mi.image = NSImage(systemSymbolName: "app.badge", accessibilityDescription: nil)
                }
                mi.representedObject = act
                mi.target = self
                sub.addItem(mi)
            }
            rootItem.submenu = sub
            return rootItem

        case "duplicate":
            let mi = NSMenuItem(title: label(L10n("ctx.duplicate", "复制副本 (⌘D)")), action: #selector(ctxDuplicate), keyEquivalent: "")
            mi.target = self
            return mi

        case "compressZip":
            let mi = NSMenuItem(title: label(L10n("ctx.compressZip", "压缩为 ZIP")), action: #selector(ctxCompressZip), keyEquivalent: "")
            mi.target = self
            return mi

        case "extractArchive":
            let archiveTargets = selected.filter { !$0.isDirectory && $0.archivePath == nil && Self.isSupportedArchiveURL($0.url) }
            guard currentArchiveContext == nil, !archiveTargets.isEmpty, archiveTargets.count == selected.count else { return nil }
            let extractMenu = NSMenuItem(title: label(L("解压", "Extract")), action: nil, keyEquivalent: "")
            extractMenu.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: nil)
            let sub = NSMenu()
            let hereItem = NSMenuItem(title: L("解压到当前文件夹（智能防散落）", "Extract Here (Smart Folder Guard)"), action: #selector(ctxExtractArchiveHere), keyEquivalent: "")
            hereItem.target = self
            let folderItem = NSMenuItem(title: L("解压到同名文件夹", "Extract to Subfolder"), action: #selector(ctxExtractArchiveToFolder), keyEquivalent: "")
            folderItem.target = self
            let sysItem = NSMenuItem(title: L("使用系统归档实用工具解压", "Extract with Archive Utility"), action: #selector(ctxExtractWithArchiveUtility), keyEquivalent: "")
            sysItem.target = self
            sub.addItem(hereItem)
            sub.addItem(folderItem)
            sub.addItem(.separator())
            sub.addItem(sysItem)
            extractMenu.submenu = sub
            return extractMenu

        case "colorTags":
            let tagItem = NSMenuItem(title: label(L("颜色标签", "Color Tags")), action: nil, keyEquivalent: "")
            let tagSub = NSMenu()
            let tagSets = urls.map { FileMetadataTagService.readTags(for: $0) }
            let hasRealTargets = !urls.isEmpty
            for tag in CustomTagStore.shared.allTags() {
                let ci = NSMenuItem(title: tag.localizedName, action: #selector(ctxToggleNamedTag(_:)), keyEquivalent: "")
                ci.image = CustomTagStore.coloredDotImage(color: tag.nsColor, size: 12)
                ci.representedObject = tag.name
                ci.target = self
                ci.isEnabled = hasRealTargets
                if hasRealTargets {
                    let matchCount = tagSets.filter { tags in tags.contains { $0.matchesTagName(tag.name) } }.count
                    if matchCount == tagSets.count {
                        ci.state = .on
                    } else if matchCount > 0 {
                        ci.state = .mixed
                    } else {
                        ci.state = .off
                    }
                } else {
                    ci.state = .off
                }
                tagSub.addItem(ci)
            }
            tagSub.addItem(.separator())
            let createTagItem = NSMenuItem(title: L("创建自定义颜色标签（调色盘 / Hex / RGB）…", "Create Custom Color Tag…"), action: #selector(ctxCreateCustomColorTag), keyEquivalent: "")
            createTagItem.target = self
            tagSub.addItem(createTagItem)
            let clearTagItem = NSMenuItem(title: L("清除所有标签", "Clear All Tags"), action: #selector(ctxClearAllTags), keyEquivalent: "")
            clearTagItem.target = self
            clearTagItem.isEnabled = hasRealTargets && tagSets.contains { !$0.isEmpty }
            tagSub.addItem(clearTagItem)
            tagItem.submenu = tagSub
            return tagItem

        case "starRating":
            let ratingItem = NSMenuItem(title: label(L("星级评分", "Rating")), action: nil, keyEquivalent: "")
            let ratingSub = NSMenu()
            let ratingChoices: [(String, Int)] = [
                (L("未评级 (清除)", "Unrated (Clear)"), 0),
                (L("★ 糟糕 (1 星)", "★ Poor (1 Star)"), 1),
                (L("★★ 一般 (2 星)", "★★ Fair (2 Stars)"), 2),
                (L("★★★ 不错 (3 星)", "★★★ Good (3 Stars)"), 3),
                (L("★★★★ 推荐 (4 星)", "★★★★ Great (4 Stars)"), 4),
                (L("★★★★★ 极佳 (5 星)", "★★★★★ Excellent (5 Stars)"), 5)
            ]
            for (title, val) in ratingChoices {
                let ri = NSMenuItem(title: title, action: #selector(ctxSetStarRating(_:)), keyEquivalent: "")
                ri.tag = val
                ri.target = self
                ratingSub.addItem(ri)
                if val == 0 { ratingSub.addItem(.separator()) }
            }
            ratingItem.submenu = ratingSub
            return ratingItem

        case "scheduledCleanup":
            let cleanItem = NSMenuItem(title: label(L("标记待清理 / 定时删除", "Mark for Cleanup")), action: nil, keyEquivalent: "")
            let cleanSub = NSMenu()
            let m0 = NSMenuItem(title: L("标记为「待手动删」", "Mark for Manual Delete"), action: #selector(ctxMarkCleanup(_:)), keyEquivalent: ""); m0.tag = 0; m0.target = self
            let m7 = NSMenuItem(title: L("标记为「7 天后定时删」", "Schedule Delete in 7 Days"), action: #selector(ctxMarkCleanup(_:)), keyEquivalent: ""); m7.tag = 7; m7.target = self
            let m30 = NSMenuItem(title: L("标记为「30 天后定时删」", "Schedule Delete in 30 Days"), action: #selector(ctxMarkCleanup(_:)), keyEquivalent: ""); m30.tag = 30; m30.target = self
            let mClear = NSMenuItem(title: L("取消清理标记", "Clear Cleanup Mark"), action: #selector(ctxMarkCleanup(_:)), keyEquivalent: ""); mClear.tag = -1; mClear.target = self
            for m in [m0, m7, m30, NSMenuItem.separator(), mClear] { cleanSub.addItem(m) }
            cleanItem.submenu = cleanSub
            return cleanItem

        case "cut":
            let mi = NSMenuItem(title: label(L("剪切 (⌘X)", "Cut (⌘X)")), action: #selector(cutSelected), keyEquivalent: "")
            mi.target = self
            return mi

        case "copy":
            let mi = NSMenuItem(title: label(L("复制 (⌘C)", "Copy (⌘C)")), action: #selector(copySelected), keyEquivalent: "")
            mi.target = self
            return mi

        case "paste":
            let mi = NSMenuItem(title: label(L("粘贴到此目录 (⌘V)", "Paste Here (⌘V)")), action: #selector(pasteIntoCurrent), keyEquivalent: "")
            mi.target = self
            return mi

        case "movePaste":
            let mi = NSMenuItem(title: label(L("将项目移动到此处 (⌥⌘V)", "Move Items Here (⌥⌘V)")), action: #selector(movePasteIntoCurrent), keyEquivalent: "")
            mi.target = self
            return mi

        case "copyPath":
            let mi = NSMenuItem(title: label(L("复制完整路径 (POSIX)", "Copy Full Path (POSIX)")), action: #selector(ctxCopyPaths), keyEquivalent: "")
            mi.target = self
            return mi

        case "createAlias":
            let mi = NSMenuItem(title: label(L("制作替身 / 快捷方式 (Alias)", "Make Alias")), action: #selector(ctxCreateAlias), keyEquivalent: "")
            mi.target = self
            return mi

        case "sortSubmenu":
            // 仅在目录空白处右键时展示排序方式；选中具体项目时隐藏以保持菜单精简智能
            guard selected.isEmpty else { return nil }
            let sortMenuItem = NSMenuItem(title: label(L10n("ctx.sortBy", "排序方式")), action: nil, keyEquivalent: "")
            sortMenuItem.submenu = buildSortSubmenu()
            return sortMenuItem

        case "groupSubmenu":
            // 仅在目录空白处右键时展示分组方式；选中具体项目时隐藏
            guard selected.isEmpty else { return nil }
            let groupMenuItem = NSMenuItem(title: label(L10n("ctx.groupBy", "分组方式")), action: nil, keyEquivalent: "")
            groupMenuItem.submenu = buildGroupingSubmenu()
            return groupMenuItem

        case "newFolder":
            // 仅在目录空白处右键时展示新建文件夹（选中项目时顶部已提供「用所选项目新建文件夹」）
            guard selected.isEmpty && currentArchiveContext == nil && virtualViewMode == .none else { return nil }
            let mi = NSMenuItem(title: label(L("新建文件夹 (F7)", "New Folder (F7)")), action: #selector(createNewFolder), keyEquivalent: "")
            mi.target = self
            return mi

        case "newFile":
            // 仅在目录空白处右键时展示新建文件
            guard selected.isEmpty && currentArchiveContext == nil && virtualViewMode == .none else { return nil }
            let newFileItem = NSMenuItem(title: label(L("新建文件", "New File")), action: nil, keyEquivalent: "")
            let newFileSub = NSMenu()
            let templates: [(String, String, String)] = [
                (L("纯文本 (.txt)", "Plain Text (.txt)"), "untitled.txt", ""),
                (L("Markdown 文档 (.md)", "Markdown (.md)"), "untitled.md", L("# 标题\n\n", "# Title\n\n")),
                (L("JSON 配置 (.json)", "JSON (.json)"), "data.json", "{\n  \n}\n"),
                (L("Python 脚本 (.py)", "Python Script (.py)"), "script.py", "#!/usr/bin/env python3\n\n"),
                (L("Swift 源码 (.swift)", "Swift Source (.swift)"), "main.swift", "import Foundation\n\n"),
                (L("Shell 脚本 (.sh)", "Shell Script (.sh)"), "script.sh", "#!/usr/bin/env bash\nset -euo pipefail\n\n"),
                (L("HTML 网页 (.html)", "HTML Page (.html)"), "index.html", "<!DOCTYPE html>\n<html>\n<head><meta charset=\"utf-8\"><title>Untitled</title></head>\n<body></body>\n</html>\n")
            ]
            for (title, filename, body) in templates {
                let ti = NSMenuItem(title: title, action: #selector(ctxCreateTemplateFile(_:)), keyEquivalent: "")
                ti.representedObject = (filename, body)
                ti.target = self
                newFileSub.addItem(ti)
            }
            newFileSub.addItem(.separator())
            let customNew = NSMenuItem(title: L("自定义文件名…", "Custom Filename…"), action: #selector(createNewFile), keyEquivalent: "")
            customNew.target = self
            newFileSub.addItem(customNew)
            newFileItem.submenu = newFileSub
            return newFileItem

        case "rename":
            let mi = NSMenuItem(title: label(L("重命名 (F2)", "Rename (F2)")), action: #selector(renameSelectedItem), keyEquivalent: "")
            mi.target = self
            return mi

        case "batchRename":
            let mi = NSMenuItem(title: label(L("批量重命名…", "Batch Rename…")), action: #selector(ctxBatchRename), keyEquivalent: "")
            mi.target = self
            return mi

        case "addToDropShelf":
            let mi = NSMenuItem(title: label(L("加入悬浮暂存架", "Add to Drop Shelf")), action: #selector(ctxAddToShelf), keyEquivalent: "")
            mi.target = self
            return mi

        case "advancedTools":
            let advItem = NSMenuItem(title: label(L("高级文件工具", "Advanced File Tools")), action: nil, keyEquivalent: "")
            let advSub = NSMenu()
            let symIt = NSMenuItem(title: L("创建符号链接 (ln -s)", "Create Symbolic Link (ln -s)"), action: #selector(ctxCreateSymlink), keyEquivalent: "")
            symIt.target = self
            let execIt = NSMenuItem(title: L("一键切换可执行权限 (chmod +x)", "Toggle Executable (+x)"), action: #selector(ctxToggleExecutable), keyEquivalent: "")
            execIt.target = self
            let f5It = NSMenuItem(title: L("复制到另一分栏 (F5)", "Copy to Other Pane (F5)"), action: #selector(ctxCopyToOtherPane), keyEquivalent: "")
            f5It.target = self
            let f6It = NSMenuItem(title: L("移动到另一分栏 (F6)", "Move to Other Pane (F6)"), action: #selector(ctxMoveToOtherPane), keyEquivalent: "")
            f6It.target = self
            for u in [symIt, execIt, NSMenuItem.separator(), f5It, f6It] { advSub.addItem(u) }
            advItem.submenu = advSub
            return advItem

        case "compareFiles":
            guard selected.count == 2, selected.allSatisfy({ $0.archivePath == nil }) else { return nil }
            let mi = NSMenuItem(title: label(L("对比所选两个文件…", "Compare Selected Files…")), action: #selector(ctxCompareTwoFiles), keyEquivalent: "")
            mi.target = self
            return mi

        case "sha256":
            let mi = NSMenuItem(title: label(L("计算 SHA-256 哈希校验值", "Compute SHA-256 Checksum")), action: #selector(ctxComputeSHA256), keyEquivalent: "")
            mi.target = self
            return mi

        case "cleanExtract":
            guard selected.first?.isArchive == true else { return nil }
            let mi = NSMenuItem(title: label(L("干净解压压缩包 (跳过冗余元数据)", "Clean Extract Archive (Skip Metadata)")), action: #selector(ctxExtractArchive), keyEquivalent: "")
            mi.target = self
            return mi

        case "ffmpeg":
            let ffmpegItem = NSMenuItem(title: label(L("FFmpeg 快捷媒体处理", "FFmpeg Quick Media Tools")), action: nil, keyEquivalent: "")
            let ffSub = NSMenu()
            for (idx, act) in FFmpegQuickAction.allCases.enumerated() {
                let item = NSMenuItem(title: act.rawValue, action: #selector(ctxRunFFmpeg(_:)), keyEquivalent: "")
                item.tag = idx
                item.target = self
                ffSub.addItem(item)
            }
            ffmpegItem.submenu = ffSub
            return ffmpegItem

        case "plugins":
            let pluginItem = NSMenuItem(title: label(L("运行插件动作", "Run Addon Action")), action: nil, keyEquivalent: "")
            let plugSub = NSMenu()
            let actionPlugins = PluginManager.shared.plugins(of: .action)
            if actionPlugins.isEmpty {
                let empty = NSMenuItem(title: L("（暂无已安装插件 — 可在设置中打开插件目录）", "(No Addons Installed — Open Addons Folder in Preferences)"), action: nil, keyEquivalent: "")
                empty.isEnabled = false
                plugSub.addItem(empty)
            } else {
                for (idx, p) in actionPlugins.enumerated() {
                    let it = NSMenuItem(title: p.localizedName, action: #selector(ctxRunPlugin(_:)), keyEquivalent: "")
                    it.tag = idx
                    it.target = self
                    plugSub.addItem(it)
                }
            }
            pluginItem.submenu = plugSub
            return pluginItem

        case "customScripts":
            let scriptsItem = NSMenuItem(title: label(L("个人快捷脚本 (bin)", "Custom Scripts (bin)")), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let dirPath = theme.customScriptsDirectoryPath
            let scripts = CustomScriptsService.discoverScripts(in: dirPath)
            if let dirPath, !dirPath.isEmpty {
                let header = NSMenuItem(title: L("目录：\((dirPath as NSString).abbreviatingWithTildeInPath)（\(scripts.count) 个）", "Folder: \((dirPath as NSString).abbreviatingWithTildeInPath) (\(scripts.count))"), action: nil, keyEquivalent: "")
                header.isEnabled = false
                sub.addItem(header)
                if scripts.isEmpty {
                    let empty = NSMenuItem(title: L("该目录下暂无可执行脚本 (.py / .sh / exec)", "No executable scripts (.py / .sh / exec) in this folder"), action: nil, keyEquivalent: "")
                    empty.isEnabled = false
                    sub.addItem(empty)
                } else {
                    for entry in scripts.prefix(40) {
                        let it = NSMenuItem(title: "\(entry.name)  [\(entry.kindLabel)]", action: #selector(ctxRunCustomScript(_:)), keyEquivalent: "")
                        it.target = self
                        it.representedObject = entry.url
                        let icon = NSWorkspace.shared.icon(forFile: entry.url.path)
                        icon.size = NSSize(width: 16, height: 16)
                        it.image = icon
                        sub.addItem(it)
                    }
                }
                sub.addItem(.separator())
                let openDir = NSMenuItem(title: L("打开脚本目录", "Open Scripts Folder"), action: #selector(ctxOpenCustomScriptsFolder), keyEquivalent: "")
                openDir.target = self
                sub.addItem(openDir)
            } else if let suggested = CustomScriptsService.suggestedDefaultDirectory() {
                let quickBind = NSMenuItem(title: L("一键绑定 ~/.local/bin", "Link to ~/.local/bin"), action: #selector(ctxBindSuggestedScriptsFolder), keyEquivalent: "")
                quickBind.target = self
                quickBind.representedObject = suggested.path
                sub.addItem(quickBind)
            }
            let chooseItem = NSMenuItem(title: dirPath == nil ? L("选择个人脚本目录…", "Choose Scripts Folder…") : L("更改脚本目录…", "Change Scripts Folder…"), action: #selector(ctxChooseCustomScriptsFolder), keyEquivalent: "")
            chooseItem.target = self
            sub.addItem(chooseItem)
            scriptsItem.submenu = sub
            return scriptsItem

        case "openInTerminal":
            let mi = NSMenuItem(title: label(L("在系统终端中打开", "Open in Terminal")), action: #selector(openCurrentInExternalTerminal), keyEquivalent: "")
            mi.target = self
            return mi

        case "revealInSystem":
            let mi = NSMenuItem(title: label(L("在系统默认浏览器中显示", "Reveal in System File Viewer")), action: #selector(ctxRevealInSystemViewer), keyEquivalent: "")
            mi.target = self
            return mi

        case "moveToTrash":
            let inTrash = (virtualViewMode == .unifiedTrash) || (!selectedFileItems().isEmpty && selectedFileItems().allSatisfy { FileOperationQueue.isInsideTrash($0.url) })
            if inTrash {
                let mi = NSMenuItem(title: label(L("放回原处", "Put Back")), action: #selector(restoreSelectedTrashedItems), keyEquivalent: "")
                mi.target = self
                return mi
            }
            let mi = NSMenuItem(title: label(L("移至废纸篓 (⌘⌫ / F8)", "Move to Trash (⌘⌫ / F8)")), action: #selector(trashSelectedItems), keyEquivalent: "")
            mi.target = self
            return mi

        case "permanentDelete":
            let mi = NSMenuItem(title: label(L("立即永久删除… (⌥⌘⌫)", "Delete Permanently… (⌥⌘⌫)")), action: #selector(permanentlyDeleteSelectedItems), keyEquivalent: "")
            mi.target = self
            return mi

        default:
            return nil
        }
    }

    private func groupSubmenuTitle(for group: ContextMenuGroup) -> (title: String, symbol: String) {
        switch group {
        case .root: return ("", "")
        case .personalize: return (L("个性化", "Personalize"), "sparkles")
        case .share: return (L("共享与传输", "Share & Transfer"), "square.and.arrow.up")
        case .organize: return (L("编辑与整理", "Edit & Organize"), "folder.badge.gearshape")
        case .tags: return (L("标签与评分", "Tags & Rating"), "tag")
        case .advanced: return (L("高级工具", "Advanced Tools"), "wrench.and.screwdriver")
        }
    }

    private func appendCleanSeparator(to menu: NSMenu) {
        guard let last = menu.items.last, !last.isSeparatorItem else { return }
        menu.addItem(.separator())
    }

    private func trimTrailingSeparators(in menu: NSMenu) {
        while let last = menu.items.last, last.isSeparatorItem {
            menu.removeItem(last)
        }
    }

    // MARK: - NSMenuDelegate（JSON 驱动的模块化右键菜单实时构建）
    @objc private func ctxInstallPrismAddon() {
        guard let first = selectedFileItems().first,
              first.archivePath == nil,
              !first.isDirectory,
              first.fileExtension.lowercased() == "prismaddon" else { return }
        let targetURL = resolveAliasOrSymlink(for: first.url)
        AppDelegate.presentAddonInstallPrompt(for: targetURL, anchorWindow: view.window)
    }

    @objc private func ctxUninstallApp() {
        guard let first = selectedFileItems().first,
              first.archivePath == nil,
              AppUninstallerService.canUninstallApp(at: first.url) else { return }
        delegate?.pane(self, didRequestUninstallApp: first.url)
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let selected = selectedFileItems()
        let urls = selected.filter { $0.archivePath == nil }.map(\.url)
        let config = ContextMenuConfig.load()

        if selected.count == 1,
           selected[0].archivePath == nil,
           !selected[0].isDirectory,
           selected[0].fileExtension.lowercased() == "prismaddon" {
            let installItem = NSMenuItem(title: L("安装 Prism 插件…", "Install Prism Addon…"), action: #selector(ctxInstallPrismAddon), keyEquivalent: "")
            installItem.image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil)
            installItem.target = self
            menu.addItem(installItem)
            menu.addItem(.separator())
        }

        if selected.count == 1,
           selected[0].archivePath == nil,
           AppUninstallerService.canUninstallApp(at: selected[0].url) {
            let uninstallItem = NSMenuItem(title: L("彻底卸载应用与残留…", "Uninstall App & Leftovers…"), action: #selector(ctxUninstallApp), keyEquivalent: "")
            uninstallItem.image = NSImage(systemSymbolName: "trash.circle", accessibilityDescription: nil)
            uninstallItem.target = self
            menu.addItem(uninstallItem)
            menu.addItem(.separator())
        }

        // 压缩包原地读写编辑菜单（ZIP 原生 / 7Z 安装 7zz 时支持；RAR/tar 只读提示）
        if let archCtx = currentArchiveContext {
            let support = ArchiveMutationService.editSupport(for: archCtx.archiveURL)
            switch support {
            case .zipWritable, .sevenZipWritable:
                let addItem = NSMenuItem(title: L("向压缩包添加文件…", "Add Files to Archive…"), action: #selector(ctxArchiveAddFiles), keyEquivalent: "")
                addItem.image = NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: nil)
                addItem.target = self
                menu.addItem(addItem)

                let newDirItem = NSMenuItem(title: L("在压缩包内新建文件夹…", "New Folder in Archive…"), action: #selector(ctxArchiveNewFolder), keyEquivalent: "")
                newDirItem.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
                newDirItem.target = self
                menu.addItem(newDirItem)

                let archSelected = selected.compactMap(\.archivePath)
                if archSelected.count == 1 {
                    let renItem = NSMenuItem(title: L("重命名压缩包内项目…", "Rename Item in Archive…"), action: #selector(ctxArchiveRenameSelected), keyEquivalent: "")
                    renItem.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
                    renItem.target = self
                    menu.addItem(renItem)
                }
                if !archSelected.isEmpty {
                    let delItem = NSMenuItem(title: L("从压缩包中删除所选项…", "Delete Selected from Archive…"), action: #selector(ctxArchiveDeleteSelected), keyEquivalent: "")
                    delItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
                    delItem.target = self
                    menu.addItem(delItem)
                }
                menu.addItem(.separator())
            case .readOnly(let reason):
                let roItem = NSMenuItem(title: L("只读压缩包（原地编辑仅支持 ZIP / 7Z）", "Read-Only Archive (In-place edit supports ZIP / 7Z)"), action: nil, keyEquivalent: "")
                roItem.toolTip = reason
                roItem.isEnabled = false
                menu.addItem(roItem)
                menu.addItem(.separator())
            }
        }

        // 远程 VFS 专用完整右键菜单（下载 / 传到对侧窗格 / 上传 / 新建 / 重命名 / 删除 / 编辑器直改 / 断开）
        if currentRemoteContext != nil {
            let remoteSel = selectedRemoteItems()
            if !remoteSel.isEmpty {
                if remoteSel.count == 1, !remoteSel[0].isDirectory {
                    let remoteEdit = NSMenuItem(title: L("在内置代码编辑器中直接编辑（⌘S 回传）", "Edit in Built-In Code Editor (⌘S Upload)"), action: #selector(ctxOpenInBuiltinCodeEditor), keyEquivalent: "")
                    remoteEdit.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: nil)
                    remoteEdit.target = self
                    menu.addItem(remoteEdit)
                }
                if remoteSel.contains(where: { !$0.isDirectory }) {
                    let dlItem = NSMenuItem(title: L("下载到本地…", "Download to Local…"), action: #selector(ctxRemoteDownloadToLocal), keyEquivalent: "")
                    dlItem.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
                    dlItem.target = self
                    menu.addItem(dlItem)

                    if let otherDir = delegate?.paneOtherLocalDirectory(self) {
                        let dlOther = NSMenuItem(title: L("下载到对侧窗格（\(otherDir.lastPathComponent)）", "Download to Other Pane (\(otherDir.lastPathComponent))"), action: #selector(ctxRemoteDownloadToOtherPane), keyEquivalent: "")
                        dlOther.image = NSImage(systemSymbolName: "arrow.right.square", accessibilityDescription: nil)
                        dlOther.target = self
                        menu.addItem(dlOther)
                    }
                }
                menu.addItem(.separator())
                if remoteSel.count == 1 {
                    let renItem = NSMenuItem(title: L("重命名远程项目…", "Rename Remote Item…"), action: #selector(ctxRemoteRenameSelected), keyEquivalent: "")
                    renItem.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
                    renItem.target = self
                    menu.addItem(renItem)
                }
                let delItem = NSMenuItem(title: L("删除远程项目…", "Delete Remote Item…"), action: #selector(ctxRemoteDeleteSelected), keyEquivalent: "")
                delItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
                delItem.target = self
                menu.addItem(delItem)

                let copyPathItem = NSMenuItem(title: L("复制远程路径", "Copy Remote Path"), action: #selector(ctxRemoteCopyPath), keyEquivalent: "")
                copyPathItem.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
                copyPathItem.target = self
                menu.addItem(copyPathItem)
                menu.addItem(.separator())
            }

            let uploadItem = NSMenuItem(title: L("上传文件到此目录…", "Upload Files Here…"), action: #selector(ctxRemoteUploadFiles), keyEquivalent: "")
            uploadItem.image = NSImage(systemSymbolName: "arrow.up.circle", accessibilityDescription: nil)
            uploadItem.target = self
            menu.addItem(uploadItem)

            let newFolderItem = NSMenuItem(title: L("新建远程文件夹…", "New Remote Folder…"), action: #selector(ctxRemoteNewFolder), keyEquivalent: "")
            newFolderItem.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
            newFolderItem.target = self
            menu.addItem(newFolderItem)

            let refreshItem = NSMenuItem(title: L("刷新远程目录", "Refresh Remote Directory"), action: #selector(refresh), keyEquivalent: "")
            refreshItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            refreshItem.target = self
            menu.addItem(refreshItem)

            menu.addItem(.separator())
            let discItem = NSMenuItem(title: L("断开远程连接", "Disconnect Remote"), action: #selector(ctxRemoteDisconnect), keyEquivalent: "")
            discItem.image = NSImage(systemSymbolName: "eject", accessibilityDescription: nil)
            discItem.target = self
            menu.addItem(discItem)
            return
        }

        // 预先构建非 root 分组对应的子菜单容器，按首次出现位置插入一级菜单
        var groupMenus: [ContextMenuGroup: NSMenu] = [:]
        var insertedGroups: Set<ContextMenuGroup> = []

        for entry in config.entries where entry.isVisible {
            if entry.group == .root {
                if entry.kind == .separator {
                    appendCleanSeparator(to: menu)
                } else if let mi = makeSingleContextMenuItem(for: entry.id, customTitle: entry.titleOverride, selected: selected, urls: urls) {
                    menu.addItem(mi)
                }
            } else {
                let sub = groupMenus[entry.group] ?? NSMenu()
                if entry.kind == .separator {
                    appendCleanSeparator(to: sub)
                } else if let mi = makeSingleContextMenuItem(for: entry.id, customTitle: entry.titleOverride, selected: selected, urls: urls) {
                    sub.addItem(mi)
                    groupMenus[entry.group] = sub
                    if insertedGroups.insert(entry.group).inserted {
                        let meta = groupSubmenuTitle(for: entry.group)
                        let parentItem = NSMenuItem(title: meta.title, action: nil, keyEquivalent: "")
                        if !meta.symbol.isEmpty {
                            parentItem.image = NSImage(systemSymbolName: meta.symbol, accessibilityDescription: nil)
                        }
                        parentItem.submenu = sub
                        menu.addItem(parentItem)
                    }
                }
            }
        }

        // 原生打印与文件防误删锁定（UF_IMMUTABLE）
        if currentArchiveContext == nil && virtualViewMode != .unifiedTrash {
            let localTargets = selected.filter { $0.archivePath == nil && !FileOperationQueue.isInsideTrash($0.url) }
            appendCleanSeparator(to: menu)
            let printItem = NSMenuItem(title: L("打印…", "Print…"), action: #selector(ctxPrintSelectedOrDirectory), keyEquivalent: "")
            printItem.image = NSImage(systemSymbolName: "printer", accessibilityDescription: nil)
            printItem.target = self
            menu.addItem(printItem)
            if !localTargets.isEmpty {
                let allLocked = localTargets.allSatisfy { FileOperationQueue.isUserImmutable($0.url) }
                let lockTitle = allLocked
                    ? L("解锁（取消防误删）", "Unlock (Remove Lock)")
                    : L("锁定（防误删）", "Lock (Prevent Deletion)")
                let lockItem = NSMenuItem(title: lockTitle, action: #selector(ctxToggleLockSelected), keyEquivalent: "")
                lockItem.image = NSImage(systemSymbolName: allLocked ? "lock.open" : "lock", accessibilityDescription: nil)
                lockItem.target = self
                menu.addItem(lockItem)
            }
        }

        // 批量首图封面图标 & 目录深度预览缩略图右键菜单项
        let coverCandidates = selected.filter { item in
            guard item.archivePath == nil else { return false }
            return (item.isDirectory && !item.isPackage) || item.isArchive || ArchiveService.readerImageExtensions.contains(item.fileExtension.lowercased())
        }
        let folderCandidates = selected.filter { $0.archivePath == nil && $0.isDirectory && !$0.isPackage }
        if !coverCandidates.isEmpty || !folderCandidates.isEmpty {
            let targetSub = groupMenus[.personalize] ?? menu
            appendCleanSeparator(to: targetSub)
            if !coverCandidates.isEmpty {
                let res = theme.customCoverIconResolution
                let coverTitle = coverCandidates.count > 1
                    ? L("批量将首图设为自定义封面图标（\(coverCandidates.count) 项 · 标清 \(res)px）", "Batch Set First Image as Cover Icon (\(coverCandidates.count) items · \(res)px)")
                    : L("将首图设为自定义封面图标（标清 \(res)px）", "Set First Image as Cover Icon (\(res)px)")
                let coverItem = NSMenuItem(title: coverTitle, action: #selector(ctxBatchApplyFirstImageCoverIcon), keyEquivalent: "")
                coverItem.image = NSImage(systemSymbolName: "photo.artframe", accessibilityDescription: nil)
                coverItem.target = self
                targetSub.addItem(coverItem)

                // 大批量多选（>32 项）跳过主线程逐项磁盘 syscall，直接启用批量清理入口避免右键菜单卡顿
                let clearTitle: String
                let canClearCustomIcon: Bool
                if coverCandidates.count > 32 {
                    clearTitle = L("批量清除自定义封面图标（尝试清理 \(coverCandidates.count) 项）", "Batch Clear Custom Cover Icons (try \(coverCandidates.count) items)")
                    canClearCustomIcon = true
                } else {
                    let customIconCount = coverCandidates.filter { CustomIconService.shared.hasCustomIcon(at: $0.url) }.count
                    canClearCustomIcon = customIconCount > 0
                    if coverCandidates.count > 1 {
                        clearTitle = customIconCount > 0
                            ? L("批量清除自定义封面图标（已设 \(customIconCount)/\(coverCandidates.count) 项）", "Batch Clear Custom Cover Icons (\(customIconCount)/\(coverCandidates.count) set)")
                            : L("批量清除自定义封面图标（当前均未设置）", "Batch Clear Custom Cover Icons (none set)")
                    } else {
                        clearTitle = customIconCount > 0
                            ? L("清除自定义封面图标", "Clear Custom Cover Icon")
                            : L("清除自定义封面图标（未设置）", "Clear Custom Cover Icon (not set)")
                    }
                }
                let clearIconItem = NSMenuItem(title: clearTitle, action: canClearCustomIcon ? #selector(ctxClearCustomIcons) : nil, keyEquivalent: "")
                clearIconItem.image = NSImage(systemSymbolName: "arrow.uturn.backward.circle", accessibilityDescription: nil)
                clearIconItem.target = self
                clearIconItem.isEnabled = canClearCustomIcon
                targetSub.addItem(clearIconItem)
            }
            if !folderCandidates.isEmpty {
                if !coverCandidates.isEmpty {
                    appendCleanSeparator(to: targetSub)
                }
                let latestTheme = ThemeConfig.load()
                let enabledDeepCount = folderCandidates.filter { latestTheme.hasDeepPreview(for: $0.url.path) }.count
                if folderCandidates.count == 1 {
                    if enabledDeepCount == 1 {
                        let disableItem = NSMenuItem(title: L("关闭深度预览缩略图（当前已开启）", "Disable Deep Preview Thumbnails (currently on)"), action: #selector(ctxDisableDeepPreviewFolders), keyEquivalent: "")
                        disableItem.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)
                        disableItem.state = .on
                        disableItem.target = self
                        targetSub.addItem(disableItem)
                    } else {
                        let enableItem = NSMenuItem(title: L("开启深度预览缩略图（根目录无图时递归子目录）", "Enable Deep Preview Thumbnails (recurse subfolders if empty)"), action: #selector(ctxEnableDeepPreviewFolders), keyEquivalent: "")
                        enableItem.image = NSImage(systemSymbolName: "square.stack.3d.down.forward", accessibilityDescription: nil)
                        enableItem.target = self
                        targetSub.addItem(enableItem)
                    }
                } else {
                    let canEnableMore = enabledDeepCount < folderCandidates.count
                    let enableTitle = canEnableMore
                        ? L("批量开启深度预览缩略图（\(folderCandidates.count) 个目录）", "Batch Enable Deep Preview Thumbnails (\(folderCandidates.count) folders)")
                        : L("批量开启深度预览缩略图（已全部开启）", "Batch Enable Deep Preview Thumbnails (all enabled)")
                    let enableItem = NSMenuItem(title: enableTitle, action: canEnableMore ? #selector(ctxEnableDeepPreviewFolders) : nil, keyEquivalent: "")
                    enableItem.image = NSImage(systemSymbolName: "square.stack.3d.down.forward", accessibilityDescription: nil)
                    enableItem.target = self
                    enableItem.isEnabled = canEnableMore
                    targetSub.addItem(enableItem)

                    let disableTitle = enabledDeepCount > 0
                        ? L("批量关闭深度预览缩略图（已开启 \(enabledDeepCount)/\(folderCandidates.count) 个）", "Batch Disable Deep Preview Thumbnails (\(enabledDeepCount)/\(folderCandidates.count) on)")
                        : L("批量关闭深度预览缩略图（当前均未开启）", "Batch Disable Deep Preview Thumbnails (none on)")
                    let disableItem = NSMenuItem(title: disableTitle, action: enabledDeepCount > 0 ? #selector(ctxDisableDeepPreviewFolders) : nil, keyEquivalent: "")
                    disableItem.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)
                    disableItem.target = self
                    disableItem.isEnabled = enabledDeepCount > 0
                    targetSub.addItem(disableItem)
                }
            }
        }

        for (_, sub) in groupMenus {
            trimTrailingSeparators(in: sub)
        }
        trimTrailingSeparators(in: menu)
    }

    @objc private func ctxBatchApplyFirstImageCoverIcon() {
        let targets = selectedFileItems().compactMap { item -> URL? in
            guard item.archivePath == nil else { return nil }
            guard (item.isDirectory && !item.isPackage) || item.isArchive || ArchiveService.readerImageExtensions.contains(item.fileExtension.lowercased()) else { return nil }
            return item.url
        }
        guard !targets.isEmpty else { return }
        let resolution = ThemeConfig.load().customCoverIconResolution
        delegate?.pane(self, didUpdateStatusText: L("正在为 \(targets.count) 个项目生成标清封面图标（\(resolution)px）…", "Generating cover icons for \(targets.count) items (\(resolution)px)…"))
        Task.detached(priority: .userInitiated) { [weak self] in
            let batch = CustomIconService.shared.prepareBatchCoverIcons(urls: targets, maxPixelSize: resolution)
            await MainActor.run { [weak self] in
                guard let self else { return }
                let applied = CustomIconService.shared.applyPreparedCustomIconsOnMain(batch.prepared)
                self.refresh()
                let msg = (batch.skipped + applied.failed) > 0
                    ? L("封面图标设置完成：成功 \(applied.succeeded) 项，跳过 \(batch.skipped) 项，失败 \(applied.failed) 项", "Cover icons updated: \(applied.succeeded) succeeded, \(batch.skipped) skipped, \(applied.failed) failed")
                    : L("已为 \(applied.succeeded) 个项目设置标清自定义封面图标（\(resolution)px）", "Set custom cover icons for \(applied.succeeded) items (\(resolution)px)")
                self.delegate?.pane(self, didUpdateStatusText: msg)
            }
        }
    }

    @objc private func ctxClearCustomIcons() {
        let targets = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !targets.isEmpty else { return }
        var clearedURLs: [URL] = []
        for url in targets {
            if CustomIconService.shared.resetCustomIcon(for: url, invalidateCache: false) {
                clearedURLs.append(url)
            }
        }
        if !clearedURLs.isEmpty {
            ThumbnailCacheDB.shared.invalidateIconsAndThumbnails(for: clearedURLs, resetCustomIconFlags: false)
        }
        refresh()
        delegate?.pane(self, didUpdateStatusText: L("已清除 \(clearedURLs.count) 个项目的自定义图标", "Cleared custom icons for \(clearedURLs.count) items"))
    }

    @objc private func ctxEnableDeepPreviewFolders() {
        applyDeepPreviewToSelectedFolders(enabled: true)
    }

    @objc private func ctxDisableDeepPreviewFolders() {
        applyDeepPreviewToSelectedFolders(enabled: false)
    }

    @objc private func ctxToggleDeepPreviewFolders() {
        let folders = selectedFileItems().filter { $0.archivePath == nil && $0.isDirectory && !$0.isPackage }.map(\.url)
        guard !folders.isEmpty else { return }
        let latest = ThemeConfig.load()
        let shouldEnable = !folders.allSatisfy { latest.hasDeepPreview(for: $0.path) }
        applyDeepPreviewToSelectedFolders(enabled: shouldEnable)
    }

    private func applyDeepPreviewToSelectedFolders(enabled shouldEnable: Bool) {
        let folders = selectedFileItems().filter { $0.archivePath == nil && $0.isDirectory && !$0.isPackage }.map(\.url)
        guard !folders.isEmpty else { return }
        let updated = ThemeConfig.update { cfg in
            for url in folders {
                if cfg.hasDeepPreview(for: url.path) != shouldEnable {
                    _ = cfg.toggleDeepPreview(for: url.path, persist: false)
                }
            }
        }
        self.theme = updated
        for url in folders {
            ThumbnailCacheDB.shared.invalidateIconAndThumbnail(for: url)
        }
        refresh()
        delegate?.pane(self, didUpdateStatusText: shouldEnable
            ? L("已为 \(folders.count) 个目录开启深度预览缩略图", "Enabled deep preview thumbnails for \(folders.count) folders")
            : L("已为 \(folders.count) 个目录关闭深度预览缩略图", "Disabled deep preview thumbnails for \(folders.count) folders"))
    }

    @objc private func ctxOpen() { openSelectedItems() }

    @objc private func ctxOpenInBuiltinCodeEditor() {
        guard let first = selectedFileItems().first, !first.isDirectory else { return }
        if let rctx = currentRemoteContext, let rItem = remoteItemsBySyntheticPath[first.url.path] {
            delegate?.pane(self, didUpdateStatusText: L("正在下载远程文件至编辑器：\(rItem.name)...", "Downloading remote file for editor: \(rItem.name)..."))
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let localURL = try await RemotePreviewCache.shared.fetchForPreview(provider: rctx.provider, item: rItem)
                    let target = RemoteEditorTarget(provider: rctx.provider, remoteItem: rItem, localTempURL: localURL)
                    PrismCodeEditorWindowController.open(remoteTarget: target)
                    self.delegate?.pane(self, didUpdateStatusText: L("已打开远程代码编辑器（⌘S 回传）：\(rItem.name)", "Opened remote code editor (⌘S to upload): \(rItem.name)"))
                } catch {
                    self.delegate?.pane(self, didUpdateStatusText: error.localizedDescription)
                }
            }
            return
        }
        guard first.archivePath == nil else { return }
        PrismCodeEditorWindowController.open(localURL: first.url)
    }

    @objc private func ctxArchiveAddFiles() {
        guard let archCtx = currentArchiveContext else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L("添加到压缩包", "Add to Archive")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        addLocalURLsToArchive(urls: panel.urls, archiveContext: archCtx)
    }

    private func addLocalURLsToArchive(urls: [URL], archiveContext archCtx: ArchiveVirtualPath) {
        guard !urls.isEmpty else { return }
        let archiveURL = archCtx.archiveURL
        let innerDir = archCtx.innerPath
        delegate?.pane(self, didUpdateStatusText: L("正在原子写入压缩包并校验完整性...", "Atomically updating archive & verifying integrity..."))
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ArchiveMutationService.addItems(localURLs: urls, toInnerDirectory: innerDir, in: archiveURL)
                }.value
                self.cleanupArchiveBrowseSession()
                self.navigateIntoArchive(archiveURL: archiveURL, innerPath: innerDir)
                self.delegate?.pane(self, didUpdateStatusText: L("已成功向压缩包添加 \(urls.count) 项并通过完整性校验", "Added \(urls.count) item(s) to archive and verified integrity"))
            } catch {
                self.delegate?.pane(self, didUpdateStatusText: error.localizedDescription)
            }
        }
    }

    @objc private func ctxArchiveNewFolder() {
        guard let archCtx = currentArchiveContext else { return }
        guard let folderName = promptSingleLineInput(
            title: L("在压缩包内新建文件夹", "New Folder in Archive"),
            message: L("请输入新文件夹名称：", "Enter new folder name:"),
            defaultValue: L("新建文件夹", "New Folder")
        ) else { return }
        let cleanName = folderName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !cleanName.isEmpty else { return }
        let targetInner = archCtx.innerPath.isEmpty ? cleanName : "\(archCtx.innerPath)/\(cleanName)"
        let archiveURL = archCtx.archiveURL
        let innerDir = archCtx.innerPath
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ArchiveMutationService.createFolder(innerPath: targetInner, in: archiveURL)
                }.value
                self.cleanupArchiveBrowseSession()
                self.navigateIntoArchive(archiveURL: archiveURL, innerPath: innerDir)
                self.delegate?.pane(self, didUpdateStatusText: L("已在压缩包内创建文件夹：\(cleanName)", "Created folder in archive: \(cleanName)"))
            } catch {
                self.delegate?.pane(self, didUpdateStatusText: error.localizedDescription)
            }
        }
    }

    @objc private func ctxArchiveRenameSelected() {
        guard let archCtx = currentArchiveContext,
              let first = selectedFileItems().first,
              let oldInner = first.archivePath?.innerPath else { return }
        let oldName = (oldInner as NSString).lastPathComponent
        guard let newName = promptSingleLineInput(
            title: L("重命名压缩包内项目", "Rename Item in Archive"),
            message: L("输入「\(oldName)」的新名称：", "Enter new name for \"\(oldName)\":"),
            defaultValue: oldName
        ) else { return }
        let cleanNew = newName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !cleanNew.isEmpty, cleanNew != oldName else { return }
        let parentInner = (oldInner as NSString).deletingLastPathComponent
        let newInner = (parentInner.isEmpty || parentInner == ".") ? cleanNew : "\(parentInner)/\(cleanNew)"
        let archiveURL = archCtx.archiveURL
        let innerDir = archCtx.innerPath
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ArchiveMutationService.renameEntry(from: oldInner, to: newInner, in: archiveURL)
                }.value
                self.cleanupArchiveBrowseSession()
                self.navigateIntoArchive(archiveURL: archiveURL, innerPath: innerDir)
                self.delegate?.pane(self, didUpdateStatusText: L("已在压缩包内重命名为：\(cleanNew)", "Renamed in archive to: \(cleanNew)"))
            } catch {
                self.delegate?.pane(self, didUpdateStatusText: error.localizedDescription)
            }
        }
    }

    @objc private func ctxArchiveExtractAllCurrent() {
        guard let archCtx = currentArchiveContext else { return }
        let archiveURL = archCtx.archiveURL
        let destDir = archiveURL.deletingLastPathComponent()
        let password = ArchivePasswordStore.shared.password(for: archiveURL)
        delegate?.pane(self, didUpdateStatusText: L("正在解压压缩包：\(archiveURL.lastPathComponent)...", "Extracting archive: \(archiveURL.lastPathComponent)..."))
        Task { @MainActor [weak self] in
            guard let self else { return }
            let (ok, message) = await Task.detached(priority: .userInitiated) {
                ArchiveService.extractClean(archiveURL: archiveURL, to: destDir, password: password)
            }.value
            if ok {
                self.delegate?.pane(self, didUpdateStatusText: L("已解压压缩包：\(archiveURL.lastPathComponent)", "Extracted archive: \(archiveURL.lastPathComponent)"))
            } else {
                self.delegate?.pane(self, didUpdateStatusText: message)
            }
        }
    }

    @objc private func ctxArchiveDeleteSelected() {
        guard let archCtx = currentArchiveContext else { return }
        let innerPaths = selectedFileItems().compactMap { $0.archivePath?.innerPath }
        guard !innerPaths.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("从压缩包中删除 \(innerPaths.count) 项？", "Delete \(innerPaths.count) item(s) from archive?")
        alert.informativeText = L("将通过临时副本原子修改并做完整性校验，失败时自动回滚原压缩包。", "Changes are applied to a temp copy and integrity-verified before atomic swap.")
        alert.addButton(withTitle: L("删除", "Delete"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let archiveURL = archCtx.archiveURL
        let innerDir = archCtx.innerPath
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ArchiveMutationService.deleteEntries(innerPaths: innerPaths, in: archiveURL)
                }.value
                self.cleanupArchiveBrowseSession()
                self.navigateIntoArchive(archiveURL: archiveURL, innerPath: innerDir)
                self.delegate?.pane(self, didUpdateStatusText: L("已从压缩包中删除 \(innerPaths.count) 项并通过完整性校验", "Deleted \(innerPaths.count) item(s) from archive and verified integrity"))
            } catch {
                self.delegate?.pane(self, didUpdateStatusText: error.localizedDescription)
            }
        }
    }

    // MARK: - 远程 VFS 完整双栏操作（上传 / 下载 / 新建 / 重命名 / 删除 / 断开）

    private func selectedRemoteItems() -> [RemoteItem] {
        selectedFileItems().compactMap { remoteItemsBySyntheticPath[$0.url.path] }
    }

    private func promptSingleLineInput(title: String, message: String, defaultValue: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = defaultValue
        alert.accessoryView = input
        alert.addButton(withTitle: L("确定", "OK"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return input.stringValue
    }

    @objc private func ctxRemoteDownloadToLocal() {
        guard let rctx = currentRemoteContext else { return }
        let items = selectedRemoteItems().filter { !$0.isDirectory }
        guard !items.isEmpty else {
            delegate?.pane(self, didUpdateStatusText: L("请选择要下载的远程文件。", "Select remote file(s) to download."))
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = L("下载到此处", "Download Here")
        guard panel.runModal() == .OK, let destDir = panel.url else { return }
        enqueueRemoteDownloads(items: items, to: destDir, provider: rctx.provider)
    }

    @objc private func ctxRemoteDownloadToOtherPane() {
        guard let rctx = currentRemoteContext,
              let destDir = delegate?.paneOtherLocalDirectory(self) else { return }
        let items = selectedRemoteItems().filter { !$0.isDirectory }
        guard !items.isEmpty else { return }
        enqueueRemoteDownloads(items: items, to: destDir, provider: rctx.provider)
    }

    private func enqueueRemoteDownloads(items: [RemoteItem], to destDir: URL, provider: any RemoteVFSProvider) {
        for item in items {
            let localURL = FolderMergeEngine.uniqueDestinationURL(for: destDir.appendingPathComponent(item.name))
            RemoteTransferQueue.shared.enqueueDownload(
                provider: provider,
                remotePath: item.path,
                to: localURL,
                expectedBytes: item.size > 0 ? item.size : nil
            )
        }
        delegate?.pane(self, didUpdateStatusText: L("已加入后台下载队列：\(items.count) 个远程文件", "Queued \(items.count) remote file(s) for download"))
    }

    @objc private func ctxRemoteUploadFiles() {
        guard let rctx = currentRemoteContext else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = L("上传到远程目录", "Upload to Remote")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        enqueueLocalUploadsToRemote(urls: panel.urls, context: rctx)
    }

    @objc private func handleRemoteTransferQueueChanged() {
        guard let activeBookmarkID = currentRemoteContext?.bookmark.id else { return }
        let snapshots = RemoteTransferQueue.shared.allSnapshots()
        var newlyCompleted = false
        for snap in snapshots where snap.bookmarkID == activeBookmarkID && snap.direction == .upload && snap.status == .completed {
            if seenCompletedRemoteUploadIDs.insert(snap.id).inserted {
                newlyCompleted = true
            }
        }
        guard newlyCompleted else { return }
        remoteUploadRefreshWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.currentRemoteContext?.bookmark.id == activeBookmarkID else { return }
            self.refresh()
        }
        remoteUploadRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func parseRemoteSyntheticURL(_ url: URL) -> (bookmarkID: UUID, remotePath: String)? {
        let prefix = "/prism-remote/"
        let fullPath = url.path
        guard fullPath.hasPrefix(prefix) else { return nil }
        let rest = String(fullPath.dropFirst(prefix.count))
        let parts = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let idPart = parts.first, let bookmarkID = UUID(uuidString: String(idPart)) else { return nil }
        let rel = parts.count > 1 ? "/" + String(parts[1]) : "/"
        return (bookmarkID, RemoteInputValidator.normalizeRemotePath(rel))
    }

    private func enqueueRemoteSyntheticDrops(_ urls: [URL], to destDir: URL) -> Bool {
        var queued = 0
        var skippedDirs = 0
        for url in urls {
            guard let entry = parseRemoteSyntheticURL(url) else { continue }
            if url.hasDirectoryPath || remoteItemsBySyntheticPath[url.path]?.isDirectory == true {
                skippedDirs += 1
                continue
            }
            guard let provider = RemoteSessionManager.shared.session(for: entry.bookmarkID) else { continue }
            let name = (entry.remotePath as NSString).lastPathComponent
            guard !name.isEmpty, name != "/" else { continue }
            let localURL = FolderMergeEngine.uniqueDestinationURL(for: destDir.appendingPathComponent(name))
            RemoteTransferQueue.shared.enqueueDownload(
                provider: provider,
                remotePath: entry.remotePath,
                to: localURL,
                expectedBytes: nil
            )
            queued += 1
        }
        if queued > 0 && skippedDirs > 0 {
            delegate?.pane(self, didUpdateStatusText: L("已加入后台下载队列：\(queued) 个远程文件（已跳过 \(skippedDirs) 个远程文件夹，请进入文件夹选择文件下载）", "Queued \(queued) remote file(s) for download (skipped \(skippedDirs) remote folder(s); open folder to download files)"))
        } else if queued > 0 {
            delegate?.pane(self, didUpdateStatusText: L("已加入后台下载队列：\(queued) 个远程文件", "Queued \(queued) remote file(s) for download"))
        } else if skippedDirs > 0 {
            delegate?.pane(self, didUpdateStatusText: L("暂不支持直接拖拽整个远程文件夹下载，请进入文件夹后选择文件", "Direct drag-download of remote folders is not supported yet; open the folder and select files"))
            return true
        }
        return queued > 0
    }

    private func enqueueLocalUploadsToRemote(urls: [URL], context rctx: RemotePaneContext) {
        let baseRemotePath = rctx.currentPath
        let provider = rctx.provider
        delegate?.pane(self, didUpdateStatusText: L("正在准备上传到远程目录...", "Preparing upload to remote directory..."))
        Task { @MainActor [weak self] in
            let plan = await Task.detached(priority: .userInitiated) { () -> (dirs: [String], files: [(localURL: URL, remotePath: String)], skippedDataless: Int) in
                let fm = FileManager.default
                var dirsToCreate: [String] = []
                var filesToUpload: [(URL, String)] = []
                var skipped = 0

                func isSymlink(_ url: URL) -> Bool {
                    var st = stat()
                    return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
                }
                func isJunkName(_ name: String) -> Bool {
                    name == ".DS_Store" || name.hasPrefix("._")
                }

                for rootURL in urls {
                    if isSymlink(rootURL) || isJunkName(rootURL.lastPathComponent) { continue }
                    if CloudGuard.isDatalessOrSymlinkTargetDataless(rootURL) {
                        skipped += 1
                        continue
                    }
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir) else { continue }
                    let rootRemote = RemoteInputValidator.joiningRemotePath(baseRemotePath, child: rootURL.lastPathComponent)
                    if !isDir.boolValue {
                        filesToUpload.append((rootURL, rootRemote))
                    } else {
                        dirsToCreate.append(rootRemote)
                        guard let enumerator = fm.enumerator(
                            at: rootURL,
                            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                            options: [.skipsPackageDescendants]
                        ) else { continue }
                        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
                        while let obj = enumerator.nextObject() as? URL {
                            if isSymlink(obj) {
                                enumerator.skipDescendants()
                                continue
                            }
                            if isJunkName(obj.lastPathComponent) { continue }
                            if CloudGuard.isDatalessOrSymlinkTargetDataless(obj) {
                                skipped += 1
                                continue
                            }
                            guard obj.path.hasPrefix(rootPrefix) else { continue }
                            let relPath = String(obj.path.dropFirst(rootPrefix.count))
                            let childRemote = RemoteInputValidator.joiningRemotePath(rootRemote, child: relPath)
                            var childIsDir: ObjCBool = false
                            if fm.fileExists(atPath: obj.path, isDirectory: &childIsDir) {
                                if childIsDir.boolValue {
                                    dirsToCreate.append(childRemote)
                                } else {
                                    filesToUpload.append((obj, childRemote))
                                }
                            }
                        }
                    }
                }
                return (dirsToCreate, filesToUpload, skipped)
            }.value

            for remoteDir in plan.dirs {
                try? await provider.createDirectory(at: remoteDir)
            }
            for item in plan.files {
                RemoteTransferQueue.shared.enqueueUpload(
                    provider: provider,
                    localURL: item.localURL,
                    to: item.remotePath
                )
            }
            guard let self else { return }
            let queued = plan.files.count
            if plan.skippedDataless > 0 {
                self.delegate?.pane(self, didUpdateStatusText: L("已跳过 \(plan.skippedDataless) 个云端占位文件，已加入上传队列 \(queued) 项", "Skipped \(plan.skippedDataless) cloud-only file(s); queued \(queued) upload(s)"))
            } else if queued > 0 {
                self.delegate?.pane(self, didUpdateStatusText: L("已加入后台上传队列：\(queued) 个文件", "Queued \(queued) file(s) for upload"))
            } else if !plan.dirs.isEmpty {
                self.refresh()
                self.delegate?.pane(self, didUpdateStatusText: L("已创建 \(plan.dirs.count) 个远程文件夹", "Created \(plan.dirs.count) remote folder(s)"))
            }
        }
    }

    @objc private func ctxRemoteNewFolder() {
        guard let rctx = currentRemoteContext else { return }
        guard let name = promptSingleLineInput(
            title: L("新建远程文件夹", "New Remote Folder"),
            message: L("将在 \(rctx.currentPath) 下创建文件夹：", "Create folder inside \(rctx.currentPath):"),
            defaultValue: L("新建文件夹", "New Folder")
        ) else { return }
        let clean = name.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !clean.isEmpty else { return }
        let targetPath = RemoteInputValidator.joiningRemotePath(rctx.currentPath, child: clean)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await rctx.provider.createDirectory(at: targetPath)
                self.refresh()
                self.delegate?.pane(self, didUpdateStatusText: L("已创建远程文件夹：\(clean)", "Created remote folder: \(clean)"))
            } catch {
                self.delegate?.pane(self, didUpdateStatusText: error.localizedDescription)
            }
        }
    }

    @objc private func ctxRemoteRenameSelected() {
        guard let rctx = currentRemoteContext,
              let item = selectedRemoteItems().first else { return }
        guard let newName = promptSingleLineInput(
            title: L("重命名远程项目", "Rename Remote Item"),
            message: L("输入「\(item.name)」的新名称：", "Enter new name for \"\(item.name)\":"),
            defaultValue: item.name
        ) else { return }
        let clean = newName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !clean.isEmpty, clean != item.name else { return }
        let parent = RemoteInputValidator.parentRemotePath(of: item.path)
        let newPath = RemoteInputValidator.joiningRemotePath(parent, child: clean)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await rctx.provider.rename(from: item.path, to: newPath)
                self.refresh()
                self.delegate?.pane(self, didUpdateStatusText: L("已重命名为：\(clean)", "Renamed to: \(clean)"))
            } catch {
                self.delegate?.pane(self, didUpdateStatusText: error.localizedDescription)
            }
        }
    }

    @objc private func ctxRemoteDeleteSelected() {
        guard let rctx = currentRemoteContext else { return }
        let items = selectedRemoteItems()
        guard !items.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("永久删除远程服务器上的 \(items.count) 项？", "Permanently delete \(items.count) remote item(s)?")
        alert.informativeText = L("远程删除不可撤销，请确认目标项目无误。", "Remote deletion cannot be undone.")
        alert.addButton(withTitle: L("删除", "Delete"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for item in items {
                    try await rctx.provider.delete(remotePath: item.path, isDirectory: item.isDirectory)
                }
                self.refresh()
                self.delegate?.pane(self, didUpdateStatusText: L("已删除 \(items.count) 个远程项目", "Deleted \(items.count) remote item(s)"))
            } catch {
                self.delegate?.pane(self, didUpdateStatusText: error.localizedDescription)
            }
        }
    }

    @objc private func ctxRemoteCopyPath() {
        guard let rctx = currentRemoteContext else { return }
        let pathToCopy = selectedRemoteItems().first?.path ?? rctx.currentPath
        let full = "\(rctx.bookmark.proto.rawValue)://\(rctx.bookmark.host)\(pathToCopy)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(full, forType: .string)
        delegate?.pane(self, didUpdateStatusText: L("已复制远程路径：\(full)", "Copied remote path: \(full)"))
    }

    @objc private func ctxRemoteDisconnect() {
        guard let rctx = currentRemoteContext else { return }
        let bookmarkID = rctx.bookmark.id
        let name = rctx.bookmark.name
        currentRemoteContext = nil
        remoteItemsBySyntheticPath.removeAll()
        updateContextActionBanner()
        Task {
            await RemoteSessionManager.shared.disconnect(bookmarkID: bookmarkID)
        }
        navigateInternal(to: currentURL, recordHistory: false, transition: .none)
        delegate?.pane(self, didUpdateStatusText: L("已断开远程连接：\(name)", "Disconnected from \(name)"))
    }
    @objc private func ctxShowPackageContents() {
        guard let first = selectedFileItems().first, first.archivePath == nil else { return }
        let targetURL = resolveAliasOrSymlink(for: first.url)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDir), isDir.boolValue {
            navigateInternal(to: targetURL, recordHistory: true, transition: .drillIn)
        }
    }
    @objc private func ctxOpenInNewTab() {
        var target = currentURL
        if let first = selectedFileItems().first, first.archivePath == nil {
            let resolved = resolveAliasOrSymlink(for: first.url)
            var isDir: ObjCBool = false
            let isPkg = (try? resolved.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
            if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue, !isPkg {
                target = resolved
            }
        }
        delegate?.pane(self, didRequestOpenInNewTab: target)
    }
    @objc private func ctxOpenInArchiveReader() {
        guard let item = selectedFileItems().first, item.isArchive, item.archivePath == nil else {
            NSSound.beep()
            delegate?.pane(self, didUpdateStatusText: L("请先选择一个压缩包文件（ZIP / CBZ / 7Z / RAR / TAR）", "Please select an archive file (ZIP / CBZ / 7Z / RAR / TAR)"))
            return
        }
        ArchiveReaderWindowController.open(archiveURL: item.url)
    }
    @objc private func ctxQuickLook() { triggerQuickLook() }
    @objc private func ctxShowInspector() {
        let target = selectedFileItems().first(where: { $0.archivePath == nil })?.url ?? currentURL
        delegate?.pane(self, didRequestInspectorFor: target)
    }
    @objc private func ctxRevealInEnclosingFolder() {
        guard let first = selectedFileItems().first(where: { $0.archivePath == nil }) else { return }
        let dir = first.url.deletingLastPathComponent()
        reveal(urls: [first.url], in: dir)
    }
    @objc private func ctxPinToSidebarFavorites() {
        let folderTargets = selectedFileItems()
            .filter { $0.isDirectory && !$0.isPackage && $0.archivePath == nil }
            .map(\.url)
        let targets = folderTargets.isEmpty ? [currentURL] : folderTargets
        delegate?.pane(self, didRequestPinFoldersToSidebar: targets)
    }
    @objc private func ctxCompareMergeSelectedFolders() {
        let folders = selectedFileItems()
            .filter { $0.isDirectory && !$0.isPackage && $0.archivePath == nil }
            .map(\.url)
        guard folders.count == 2 else { return }
        delegate?.pane(self, didRequestFolderCompareMerge: folders[0], right: folders[1])
    }
    @objc private func ctxMergeSelectedFolders() {
        let folders = selectedFileItems()
            .filter { $0.isDirectory && !$0.isPackage && $0.archivePath == nil }
            .map(\.url)
        guard folders.count >= 2 else { return }
        let parentDir = (virtualViewMode == .none) ? currentURL : folders[0].deletingLastPathComponent()
        delegate?.pane(self, didRequestMultiFolderMerge: folders, in: parentDir)
    }
    @objc private func ctxSetAsPrismWallpaper() {
        guard let first = selectedFileItems().first(where: { !$0.isDirectory && $0.archivePath == nil }) else { return }
        theme = ThemeConfig.update {
            $0.wallpaperEnabled = true
            $0.wallpaperPath = first.url.path
            if $0.wallpaperOpacity < 0.08 { $0.wallpaperOpacity = 0.32 }
        }
        NotificationCenter.default.post(name: ThemeConfig.wallpaperDidChangeNotification, object: nil)
        delegate?.pane(self, didUpdateStatusText: L("已将「\(first.name)」设为 Prism 全局壁纸", "Set \"\(first.name)\" as Prism global wallpaper"))
    }
    @objc private func ctxSetImageAsCurrentDirWallpaperInherited() {
        applySelectedImageAsCurrentDirWallpaper(inherit: true)
    }
    @objc private func ctxSetImageAsCurrentDirWallpaperOnly() {
        applySelectedImageAsCurrentDirWallpaper(inherit: false)
    }
    private func applySelectedImageAsCurrentDirWallpaper(inherit: Bool) {
        guard let first = selectedFileItems().first(where: { !$0.isDirectory && $0.archivePath == nil }) else { return }
        var latest = ThemeConfig.load()
        latest.wallpaperEnabled = true
        latest.enablePerDirectoryWallpapers = true
        if latest.wallpaperOpacity < 0.08 { latest.wallpaperOpacity = 0.32 }
        let rule = DirectoryWallpaperRule(
            directoryPath: currentURL.standardizedFileURL.path,
            mode: .fixedImage,
            imagePath: first.url.standardizedFileURL.path,
            inheritToSubdirectories: inherit
        )
        latest.upsertDirectoryWallpaperRule(rule, persist: true)
        theme = latest
        NotificationCenter.default.post(name: ThemeConfig.wallpaperDidChangeNotification, object: nil)
        let scopeText = inherit ? L("向下继承子目录", "inherited by subfolders") : L("仅本目录", "this folder only")
        delegate?.pane(self, didUpdateStatusText: L("已将「\(first.name)」设为目录「\(currentURL.lastPathComponent)」壁纸（\(scopeText)）", "Set \"\(first.name)\" as wallpaper for \"\(currentURL.lastPathComponent)\" (\(scopeText))"))
    }
    private func applyDirectoryWallpaperMode(_ mode: DirectoryWallpaperMode, to directories: [URL], imagePath: String? = nil, inherit: Bool = true) {
        guard !directories.isEmpty else { return }
        var latest = ThemeConfig.load()
        if mode != .disabled { latest.wallpaperEnabled = true }
        latest.enablePerDirectoryWallpapers = true
        if latest.wallpaperOpacity < 0.08 && mode != .disabled { latest.wallpaperOpacity = 0.32 }
        for dir in directories {
            let rule = DirectoryWallpaperRule(
                directoryPath: dir.standardizedFileURL.path,
                mode: mode,
                imagePath: imagePath,
                inheritToSubdirectories: inherit,
                slideshowIntervalSeconds: latest.globalSlideshowIntervalSeconds,
                slideshowShuffle: latest.globalSlideshowShuffle
            )
            latest.upsertDirectoryWallpaperRule(rule, persist: false)
        }
        let updatedRules = latest.directoryWallpaperRules
        theme = ThemeConfig.update { $0.directoryWallpaperRules = updatedRules }
        NotificationCenter.default.post(name: ThemeConfig.wallpaperDidChangeNotification, object: nil)
        delegate?.pane(self, didUpdateStatusText: L("已为 \(directories.count) 个目录设置壁纸规则：\(mode.displayName)", "Set wallpaper rule for \(directories.count) folders: \(mode.displayName)"))
    }
    private func selectedRealFolderURLs() -> [URL] {
        selectedFileItems().filter { $0.isDirectory && !$0.isPackage && $0.archivePath == nil }.map(\.url)
    }
    @objc private func ctxBatchDirsWallpaperFirstPhoto() {
        applyDirectoryWallpaperMode(.autoFirstPhoto, to: selectedRealFolderURLs())
    }
    @objc private func ctxBatchDirsWallpaperRandomPhoto() {
        applyDirectoryWallpaperMode(.autoRandomPhoto, to: selectedRealFolderURLs())
    }
    @objc private func ctxBatchDirsWallpaperSlideshow() {
        applyDirectoryWallpaperMode(.slideshow, to: selectedRealFolderURLs())
    }
    @objc private func ctxBatchDirsWallpaperDisabled() {
        applyDirectoryWallpaperMode(.disabled, to: selectedRealFolderURLs())
    }
    @objc private func ctxBatchDirsWallpaperFixedImage() {
        let dirs = selectedRealFolderURLs()
        guard !dirs.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = L("选择用于 \(dirs.count) 个目录的固定壁纸图片", "Choose Fixed Wallpaper Image for \(dirs.count) Folders")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let imgURL = panel.url else { return }
        applyDirectoryWallpaperMode(.fixedImage, to: dirs, imagePath: imgURL.standardizedFileURL.path)
    }
    @objc private func ctxBatchDirsWallpaperClear() {
        let dirs = selectedRealFolderURLs()
        guard !dirs.isEmpty else { return }
        theme = ThemeConfig.update {
            for d in dirs { $0.removeDirectoryWallpaperRule(for: d.standardizedFileURL.path, persist: false) }
        }
        NotificationCenter.default.post(name: ThemeConfig.wallpaperDidChangeNotification, object: nil)
        delegate?.pane(self, didUpdateStatusText: L("已清除 \(dirs.count) 个目录的独立壁纸规则", "Cleared per-folder wallpaper rules for \(dirs.count) folders"))
    }
    @objc private func ctxCurrentDirWallpaperFirstPhoto() {
        applyDirectoryWallpaperMode(.autoFirstPhoto, to: [currentURL])
    }
    @objc private func ctxCurrentDirWallpaperRandomPhoto() {
        applyDirectoryWallpaperMode(.autoRandomPhoto, to: [currentURL])
    }
    @objc private func ctxCurrentDirWallpaperSlideshow() {
        applyDirectoryWallpaperMode(.slideshow, to: [currentURL])
    }
    @objc private func ctxCurrentDirWallpaperDisabled() {
        applyDirectoryWallpaperMode(.disabled, to: [currentURL])
    }
    @objc private func ctxCurrentDirWallpaperFixedImage() {
        let panel = NSOpenPanel()
        panel.title = L("为目录「\(currentURL.lastPathComponent)」选择固定壁纸图片", "Choose Fixed Wallpaper Image for \"\(currentURL.lastPathComponent)\"")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let imgURL = panel.url else { return }
        applyDirectoryWallpaperMode(.fixedImage, to: [currentURL], imagePath: imgURL.standardizedFileURL.path)
    }
    @objc private func ctxCurrentDirWallpaperClear() {
        var latest = ThemeConfig.load()
        latest.removeDirectoryWallpaperRule(for: currentURL.standardizedFileURL.path, persist: true)
        theme = latest
        NotificationCenter.default.post(name: ThemeConfig.wallpaperDidChangeNotification, object: nil)
        delegate?.pane(self, didUpdateStatusText: L("已清除当前目录「\(currentURL.lastPathComponent)」的独立壁纸规则", "Cleared per-folder wallpaper rule for \"\(currentURL.lastPathComponent)\""))
    }
    @objc private func ctxNextWallpaperSlideshow() {
        NotificationCenter.default.post(name: Notification.Name("com.nickel9740.prism.wallpaperSlideshowNext"), object: nil)
    }
    @objc private func ctxSetAsCurrentDesktopWallpaper() {
        guard let first = selectedFileItems().first(where: { !$0.isDirectory && $0.archivePath == nil }) else { return }
        if SystemIntegrationService.setDesktopWallpaper(imageURL: first.url, allScreens: false) {
            delegate?.pane(self, didUpdateStatusText: L("已将「\(first.name)」设为当前屏幕桌面壁纸", "Set \"\(first.name)\" as current screen desktop wallpaper"))
        } else {
            NSSound.beep()
            delegate?.pane(self, didUpdateStatusText: L("设置桌面壁纸失败：无法应用「\(first.name)」", "Failed to set desktop wallpaper: \"\(first.name)\""))
        }
    }
    @objc private func ctxSetAsAllDesktopWallpapers() {
        guard let first = selectedFileItems().first(where: { !$0.isDirectory && $0.archivePath == nil }) else { return }
        if SystemIntegrationService.setDesktopWallpaper(imageURL: first.url, allScreens: true) {
            delegate?.pane(self, didUpdateStatusText: L("已将「\(first.name)」设为所有屏幕桌面壁纸", "Set \"\(first.name)\" as desktop wallpaper on all screens"))
        } else {
            NSSound.beep()
            delegate?.pane(self, didUpdateStatusText: L("设置所有屏幕桌面壁纸失败：无法应用「\(first.name)」", "Failed to set wallpaper on all screens: \"\(first.name)\""))
        }
    }
    @objc private func ctxOpenWallpaperManager() {
        delegate?.pane(self, didRequestOpenSettingsCategory: 2) // 壁纸管理
    }
    @objc private func ctxOpenWallpaperSettings() {
        delegate?.pane(self, didRequestOpenSettingsCategory: 1) // 界面与外观
    }
    @objc private func ctxCreateSymlink() {
        guard currentArchiveContext == nil,
              virtualViewMode != .unifiedTrash,
              let item = selectedFileItems().first,
              item.archivePath == nil,
              !FileOperationQueue.isInsideTrash(item.url) else { return }
        let targetDir = (virtualViewMode == .none) ? currentURL : item.url.deletingLastPathComponent()
        guard !FileOperationQueue.isInsideTrash(targetDir) else { return }
        let linkURL = FolderMergeEngine.uniqueDestinationURL(for: targetDir.appendingPathComponent("\(item.name) symlink"))
        do {
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: item.url)
            refresh()
            let shown = PathPrivacyFormatter.displayPath(item.url.path, mode: theme.pathPrivacyMode)
            delegate?.pane(self, didUpdateStatusText: L("已创建符号链接：\(linkURL.lastPathComponent) → \(shown)", "Created symlink: \(linkURL.lastPathComponent) → \(shown)"))
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func ctxOpenWithBuiltInPDFStudio() {
        guard let first = selectedFileItems().first(where: { $0.archivePath == nil && $0.url.pathExtension.lowercased() == "pdf" })?.url else { return }
        delegate?.pane(self, didRequestOpenPDFStudio: first)
    }

    @objc private func columnPreviewOpenPDFStudioAction() {
        guard let url = columnPreviewCurrentURL, url.pathExtension.lowercased() == "pdf" else { return }
        delegate?.pane(self, didRequestOpenPDFStudio: url)
    }

    @objc private func ctxOpenWithBuiltInComicReader() {
        guard let first = selectedFileItems().first(where: { $0.archivePath == nil })?.url else { return }
        ArchiveReaderWindowController.open(url: first)
    }

    @objc private func ctxOpenWithApp(_ sender: NSMenuItem) {
        guard let appURL = sender.representedObject as? URL else { return }
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        SystemIntegrationService.open(urls: urls, withApplication: appURL)
    }

    @objc private func ctxOpenWithOtherApp() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let appURL = panel.url {
            SystemIntegrationService.open(urls: urls, withApplication: appURL)
        }
    }

    @objc private func ctxNativeShare() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        let target = urls.isEmpty ? [currentURL] : urls
        let mouseInWindow = view.window?.mouseLocationOutsideOfEventStream ?? NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        let pt = view.convert(mouseInWindow, from: nil)
        let rect = NSRect(x: max(10, min(view.bounds.width - 20, pt.x)), y: max(10, min(view.bounds.height - 20, pt.y)), width: 4, height: 4)
        SystemIntegrationService.showNativeSharePicker(items: target, relativeTo: rect, of: view)
    }

    @objc private func ctxAirDrop() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        if urls.isEmpty {
            SystemIntegrationService.openAirDropWindow()
            return
        }
        if !SystemIntegrationService.sendViaAirDrop(urls: urls) {
            ctxNativeShare()
        }
    }

    @objc private func ctxShareLocalSend() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        if !urls.isEmpty, SystemIntegrationService.shareViaLocalSend(urls: urls) {
            delegate?.pane(self, didUpdateStatusText: L("已将 \(urls.count) 项发送至 LocalSend", "Sent \(urls.count) items to LocalSend"))
        } else if SystemIntegrationService.detectLocalSendApp() == nil {
            if let url = URL(string: "https://localsend.org") {
                NSWorkspace.shared.open(url)
            }
            delegate?.pane(self, didUpdateStatusText: L("未检测到 LocalSend.app，已打开官网下载页", "LocalSend.app not found; opened official download page"))
        }
    }

    @objc private func ctxRunQuickAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? SystemIntegrationService.QuickActionItem else { return }
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        let actionTitle = action.title
        let skippedCloud = SystemIntegrationService.runQuickAction(action, on: urls) { [weak self] succeeded, errMsg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if succeeded {
                    self.delegate?.pane(self, didUpdateStatusText: L("已完成快速操作：\(actionTitle)", "Completed Quick Action: \(actionTitle)"))
                } else {
                    let errText = errMsg ?? L("未知错误", "Unknown error")
                    self.delegate?.pane(self, didUpdateStatusText: L("快速操作「\(actionTitle)」未完成：\(errText)", "Quick Action \"\(actionTitle)\" did not finish: \(errText)"))
                }
            }
        }
        if skippedCloud == urls.count {
            delegate?.pane(self, didUpdateStatusText: L("已跳过云端未下载文件，未触发「\(actionTitle)」", "Skipped cloud-only files; did not run \"\(actionTitle)\""))
        } else if skippedCloud > 0 {
            delegate?.pane(self, didUpdateStatusText: L("正在运行快速操作：\(actionTitle)（已跳过 \(skippedCloud) 项云端未下载）…", "Running Quick Action: \(actionTitle) (skipped \(skippedCloud) cloud-only)…"))
        } else {
            delegate?.pane(self, didUpdateStatusText: L("正在运行快速操作：\(actionTitle)…", "Running Quick Action: \(actionTitle)…"))
        }
    }

    @objc private func ctxOpenServicesDirectory() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Services")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        navigate(to: dir)
    }

    @objc private func ctxDuplicate() {
        guard currentArchiveContext == nil, virtualViewMode == .none else { return }
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        delegate?.pane(self, didUpdateStatusText: L("正在创建 \(urls.count) 个副本…", "Duplicating \(urls.count) items…"))
        Task { @MainActor [weak self] in
            let res: Result<[URL], Error> = await Task.detached(priority: .userInitiated) {
                Result { try SystemIntegrationService.duplicateItems(urls: urls) }
            }.value
            guard let self else { return }
            switch res {
            case .success(let created):
                self.refresh()
                self.delegate?.pane(self, didUpdateStatusText: L("已创建 \(created.count) 个副本", "Created \(created.count) duplicates"))
            case .failure(let error):
                NSAlert(error: error).runModal()
            }
        }
    }

    @objc private func ctxCompressZip() {
        guard currentArchiveContext == nil, virtualViewMode != .unifiedTrash else { return }
        let urls = selectedFileItems().filter { $0.archivePath == nil && !FileOperationQueue.isInsideTrash($0.url) }.map(\.url)
        guard !urls.isEmpty else { return }
        let destDir = (virtualViewMode == .none) ? currentURL : urls[0].deletingLastPathComponent()
        guard !FileOperationQueue.isInsideTrash(destDir) else { return }
        let taskID = "zip-\(UUID().uuidString.prefix(8))"
        let count = urls.count
        delegate?.pane(self, didUpdateStatusText: L("正在压缩 \(count) 项为 ZIP…", "Compressing \(count) items to ZIP…"))
        delegate?.pane(self, didUpdateTaskProgress: StatusBarTaskItem(
            id: taskID,
            kind: L("压缩", "Compress"),
            title: L("压缩 \(count) 项为 ZIP", "Compress \(count) items to ZIP"),
            detail: destDir.lastPathComponent,
            completed: 0,
            total: count,
            fraction: -1.0,
            tone: .accent
        ))
        Task { @MainActor [weak self] in
            do {
                let zipURL = try await Task.detached(priority: .userInitiated) {
                    try SystemIntegrationService.compressToZip(urls: urls, destinationDir: destDir)
                }.value
                StatusBarTaskItem.post(StatusBarTaskItem(
                    id: taskID,
                    kind: L("压缩", "Compress"),
                    title: L("已生成 \(zipURL.lastPathComponent)", "Created \(zipURL.lastPathComponent)"),
                    detail: destDir.lastPathComponent,
                    completed: count,
                    total: count,
                    fraction: 1.0,
                    isFinished: true,
                    tone: .success
                ))
                guard let self else { return }
                self.refresh()
                self.delegate?.pane(self, didUpdateStatusText: L("已生成压缩包：\(zipURL.lastPathComponent)", "Created archive: \(zipURL.lastPathComponent)"))
            } catch {
                StatusBarTaskItem.post(StatusBarTaskItem(
                    id: taskID,
                    kind: L("压缩", "Compress"),
                    title: L("压缩失败", "Compression Failed"),
                    detail: error.localizedDescription,
                    completed: 0,
                    total: count,
                    fraction: 1.0,
                    isFinished: true,
                    tone: .warning
                ))
                NSAlert(error: error).runModal()
            }
        }
    }

    @objc private func ctxCreateAlias() {
        guard currentArchiveContext == nil, virtualViewMode != .unifiedTrash else { return }
        let items = selectedFileItems().filter { $0.archivePath == nil && !FileOperationQueue.isInsideTrash($0.url) }
        guard !items.isEmpty else { return }
        let targetDir: URL? = (virtualViewMode == .none) ? currentURL : nil
        do {
            let created = try FileOperationQueue.shared.createFinderAliases(for: items.map(\.url), in: targetDir)
            if !created.isEmpty {
                refresh()
                delegate?.pane(self, didUpdateStatusText: L("已创建 \(created.count) 个快捷方式 / 替身 (Alias)", "Created \(created.count) aliases"))
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func ctxPrintSelectedOrDirectory() {
        printSelectedOrCurrentDirectory()
    }

    public func printSelectedOrCurrentDirectory() {
        PrismPrintService.printItems(
            selectedFileItems(),
            inDirectory: currentURL,
            isRemote: currentRemoteContext != nil,
            isArchive: currentArchiveContext != nil,
            fromWindow: view.window
        ) { [weak self] msg in
            guard let self else { return }
            self.delegate?.pane(self, didUpdateStatusText: msg)
        }
    }

    @objc private func ctxToggleLockSelected() {
        toggleLockForSelected()
    }

    public func toggleLockForSelected() {
        guard currentArchiveContext == nil, currentRemoteContext == nil, virtualViewMode != .unifiedTrash else { return }
        let targets = selectedFileItems().filter { $0.archivePath == nil && !FileOperationQueue.isInsideTrash($0.url) }.map(\.url)
        guard !targets.isEmpty else { return }
        let allLocked = targets.allSatisfy { FileOperationQueue.isUserImmutable($0) }
        let targetLocked = !allLocked
        let res = FileOperationQueue.setUserImmutable(targetLocked, for: targets)
        if res.failed.isEmpty {
            delegate?.pane(self, didUpdateStatusText: targetLocked
                ? L("已锁定 \(res.succeeded) 个项目（防误删）", "Locked \(res.succeeded) item(s)")
                : L("已解锁 \(res.succeeded) 个项目", "Unlocked \(res.succeeded) item(s)"))
        } else {
            NSSound.beep()
            let errText = res.failed.first?.1.localizedDescription ?? ""
            delegate?.pane(self, didUpdateStatusText: L(
                "锁定/解锁失败（成功 \(res.succeeded)，失败 \(res.failed.count)）：\(errText)",
                "Lock/Unlock failed (\(res.succeeded) ok, \(res.failed.count) failed): \(errText)"
            ))
        }
        refresh()
    }

    public func openSelectedInNewTab() { ctxOpenInNewTab() }

    // MARK: - Public Menu Bar Bridges
    public func compressSelectedToZip() { ctxCompressZip() }
    public func copySelectedFilenamesToClipboard() {
        let items = selectedFileItems()
        let names = items.isEmpty ? [currentURL.lastPathComponent] : items.map(\.name)
        let joined = names.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(joined, forType: .string)
        delegate?.pane(self, didUpdateStatusText: L("已复制 \(names.count) 个文件名到剪贴板", "Copied \(names.count) filenames to clipboard"))
    }
    public func createAliasForSelected() { ctxCreateAlias() }
    public func shareSelectedItems() { ctxNativeShare() }
    public func triggerAirDrop() { ctxAirDrop() }
    public func makeSortSubmenu() -> NSMenu { buildSortSubmenu() }
    public func makeGroupingSubmenu() -> NSMenu { buildGroupingSubmenu() }

    public func revealSelectedOriginal() {
        guard let first = selectedFileItems().first(where: { $0.archivePath == nil }) else {
            delegate?.pane(self, didUpdateStatusText: L("请先选择一个替身或符号链接", "Please select an alias or symbolic link first"))
            return
        }
        let resolved = resolveAliasOrSymlink(for: first.url).standardizedFileURL
        if resolved == first.url.standardizedFileURL {
            delegate?.pane(self, didUpdateStatusText: L("所选项目不是替身或符号链接", "Selected item is not an alias or symbolic link"))
            return
        }
        let parent = resolved.deletingLastPathComponent()
        navigate(to: parent)
        delegate?.pane(self, didUpdateStatusText: L("已定位原身：\(resolved.lastPathComponent)", "Revealed original: \(resolved.lastPathComponent)"))
    }

    public func ejectSelectedOrCurrentVolume() {
        let candidate = selectedFileItems().first(where: { $0.archivePath == nil })?.url ?? currentURL
        let vals = try? candidate.resourceValues(forKeys: [.volumeURLKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey, .volumeNameKey])
        guard let volURL = vals?.volume else {
            delegate?.pane(self, didUpdateStatusText: L("未找到可推出的磁盘或卷", "No ejectable disk or volume found"))
            return
        }
        let isRoot = volURL.standardizedFileURL.path == "/"
        let canEject = !isRoot && (vals?.volumeIsEjectable == true || vals?.volumeIsRemovable == true || vals?.volumeIsInternal == false || volURL.path.hasPrefix("/Volumes/"))
        guard canEject else {
            delegate?.pane(self, didUpdateStatusText: L("当前位置不可推出（仅支持外置磁盘或可移动卷）", "Cannot eject current location (external/removable volumes only)"))
            return
        }
        let volName = vals?.volumeName ?? volURL.lastPathComponent
        let curPath = currentURL.standardizedFileURL.path
        let volPath = volURL.standardizedFileURL.path
        let isInsideVol = (curPath == volPath) || curPath.hasPrefix(volPath == "/" ? "/" : volPath + "/")
        if isInsideVol {
            stopDirectoryWatcher()
        }
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: volURL)
            if isInsideVol {
                navigate(to: FileManager.default.homeDirectoryForCurrentUser, recordHistory: false)
            }
            delegate?.pane(self, didUpdateStatusText: L("已安全推出「\(volName)」", "Safely ejected \"\(volName)\""))
        } catch {
            if isInsideVol {
                startDirectoryWatcher(for: currentURL)
            }
            NSAlert(error: error).runModal()
        }
    }

    @objc private func ctxSetStarRating(_ sender: NSMenuItem) {
        let rating = sender.tag
        let items = selectedFileItems().filter { $0.archivePath == nil }
        guard !items.isEmpty else { return }
        for item in items {
            FileRatingStore.shared.setRating(rating, for: item.url)
        }
        let label = rating == 0 ? L("未评级", "Unrated") : FileRatingStore.starsString(for: rating)
        delegate?.pane(self, didUpdateStatusText: L("已将 \(items.count) 项设为 \(label)", "Set \(items.count) items to \(label)"))
    }
    @objc private func ctxToggleExecutable() {
        let items = selectedFileItems().filter { $0.archivePath == nil }
        guard !items.isEmpty else { return }
        for it in items {
            let hasX = (it.posixPermissions & 0o111) != 0
            let next = hasX ? (it.posixPermissions & ~0o111) : (it.posixPermissions | 0o111)
            _ = FileItem.setPosixPermissions(next, for: it.url)
        }
        updateItemsInPlace(urls: items.map(\.url))
        delegate?.pane(self, didUpdateStatusText: L("已切换 \(items.count) 项 POSIX 可执行权限 (+x)", "Toggled POSIX executable bit (+x) on \(items.count) items"))
    }
    @objc private func ctxCopyToOtherPane() { transferSelectedToOtherPane(move: false) }
    @objc private func ctxMoveToOtherPane() { transferSelectedToOtherPane(move: true) }

    @objc private func ctxToggleNamedTag(_ sender: NSMenuItem) {
        guard let tagName = sender.representedObject as? String else { return }
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        _ = FileMetadataTagService.toggleNamedTag(tagName, for: urls)
        updateItemsInPlace(urls: urls)
        refreshColumnPreviewTags(for: urls)
    }

    private func refreshColumnPreviewTags(for urls: [URL]) {
        if urls.count == 1, let single = urls.first, columnPreviewCurrentURL == single {
            let refreshed = FileItem.from(url: single, includePosix: true, includeComment: true, refreshMetadata: true)
            syncColumnPreviewQuickCard(for: refreshed)
            updateColumnPreview(for: refreshed)
        } else if !columnPreviewMultiURLs.isEmpty {
            syncMultiSelectionQuickCard(for: columnPreviewMultiURLs)
        }
    }

    @objc private func ctxCreateCustomColorTag() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        let sheet = TagColorPickerSheet()
        sheet.onTagCreated = { [weak self] newTag in
            let stdColor = FinderTagColor.color(forTagName: newTag.name)
            let resolvedName = (stdColor != .none) ? FileMetadataTagService.preferredSystemTagName(for: stdColor) : newTag.name
            for u in urls {
                let current = FileMetadataTagService.deduplicatedTags(FileMetadataTagService.readTags(for: u))
                if !current.contains(where: { $0.matchesTagName(newTag.name) }) {
                    var updated = current
                    updated.append(FinderTagEntry(name: resolvedName, color: stdColor))
                    _ = FileMetadataTagService.writeTags(updated, for: u)
                }
            }
            self?.rebuildContextMenus()
            self?.updateItemsInPlace(urls: urls)
            self?.refreshColumnPreviewTags(for: urls)
        }
        self.tagPickerSheet = sheet
        sheet.window?.center()
        sheet.showWindow(nil)
    }

    @objc private func ctxClearAllTags() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        for u in urls {
            _ = FileMetadataTagService.writeTags([], for: u)
        }
        updateItemsInPlace(urls: urls)
        refreshColumnPreviewTags(for: urls)
    }

    @objc private func ctxMarkCleanup(_ sender: NSMenuItem) {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        for u in urls {
            if sender.tag < 0 {
                JunkCleanerService.shared.unmarkItem(url: u)
            } else if sender.tag == 0 {
                JunkCleanerService.shared.markItem(url: u, note: L("手动标记待删", "Marked for cleanup"), dueDate: nil)
            } else {
                let due = Date().addingTimeInterval(Double(sender.tag) * 86400)
                JunkCleanerService.shared.markItem(url: u, note: L("\(sender.tag) 天后定时清理", "Scheduled cleanup in \(sender.tag) days"), dueDate: due)
            }
        }
        delegate?.pane(self, didUpdateStatusText: sender.tag < 0 ? L("已取消 \(urls.count) 项清理标记", "Removed cleanup mark from \(urls.count) items") : L("已将 \(urls.count) 项加入待清理清单", "Added \(urls.count) items to cleanup list"))
    }
    @objc private func ctxCopyPaths() {
        let paths = selectedFileItems().map(\.url.path).joined(separator: "\n")
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths, forType: .string)
    }
    public func openBatchRenameForSelection() {
        ctxBatchRename()
    }

    @objc private func ctxBatchRename() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        delegate?.pane(self, didRequestBatchRename: urls)
    }
    @objc private func ctxAddToShelf() {
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        guard !urls.isEmpty else { return }
        delegate?.pane(self, didRequestAddToDropShelf: urls)
    }
    @objc private func ctxCompareTwoFiles() {
        let items = selectedFileItems().filter { $0.archivePath == nil }
        guard items.count == 2 else { return }
        PrismFileConflictPrompt.showStandaloneComparison(
            fileA: items[0].url,
            fileB: items[1].url,
            onReveal: { [weak self] targetURL in
                guard let self else { return }
                self.pendingSelectionIDOverride = [targetURL.path]
                self.navigate(to: targetURL.deletingLastPathComponent())
            }
        )
    }

    @objc private func ctxComputeSHA256() {
        guard let item = selectedFileItems().first, !item.isDirectory else { return }
        Task { @MainActor [weak self] in
            let hash = await Task.detached(priority: .userInitiated) {
                (try? HashEngine.sha256Stream(url: item.url)) ?? L("计算失败", "Calculation failed")
            }.value
            guard let self else { return }
            if let idx = self.allItems.firstIndex(where: { $0.id == item.id }) {
                self.allItems[idx].sha256Hash = hash
                self.applyFilterAndSort()
            }
            let alert = NSAlert()
            alert.messageText = L("SHA-256 校验值", "SHA-256 Checksum")
            alert.informativeText = "\(item.name)\n\n\(hash)"
            alert.addButton(withTitle: L("复制哈希", "Copy Hash"))
            alert.addButton(withTitle: L("关闭", "Close"))
            if alert.runModal() == .alertFirstButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hash, forType: .string)
            }
        }
    }
    @objc private func ctxExtractArchive() {
        performArchiveExtraction(forceSubfolder: true)
    }

    @objc private func ctxExtractArchiveHere() {
        performArchiveExtraction(forceSubfolder: false)
    }

    @objc private func ctxExtractArchiveToFolder() {
        performArchiveExtraction(forceSubfolder: true)
    }

    @MainActor private static var activeExtractionTasks: [String: Task<Void, Never>] = [:]
    @MainActor private static var cachedAppIcons16: [String: NSImage] = [:]

    @MainActor
    public static func cancelExtractionTask(id: String) {
        activeExtractionTasks[id]?.cancel()
    }

    @MainActor
    private static func appIcon16(forPath path: String) -> NSImage {
        if let cached = cachedAppIcons16[path] {
            return cached
        }
        let icon = (NSWorkspace.shared.icon(forFile: path).copy() as? NSImage) ?? NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 16, height: 16)
        if cachedAppIcons16.count >= 64 {
            cachedAppIcons16.removeAll(keepingCapacity: true)
        }
        cachedAppIcons16[path] = icon
        return icon
    }

    @objc private func ctxExtractWithArchiveUtility() {
        guard currentArchiveContext == nil else { return }
        let targets = selectedFileItems().filter { !$0.isDirectory && $0.archivePath == nil && Self.isSupportedArchiveURL($0.url) }.map(\.url)
        guard !targets.isEmpty else { return }
        let res = SystemIntegrationService.openWithArchiveUtility(urls: targets) { [weak self] err in
            guard let err else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.delegate?.pane(self, didUpdateStatusText: L("系统归档实用工具启动失败：\(err.localizedDescription)", "Failed to launch Archive Utility: \(err.localizedDescription)"))
            }
        }
        if res.opened > 0 {
            let skipNote = res.skippedDataless > 0 ? L("（已跳过 \(res.skippedDataless) 个云端未下载文件）", " (skipped \(res.skippedDataless) cloud-only files)") : ""
            delegate?.pane(self, didUpdateStatusText: L("已调用系统归档实用工具解压 \(res.opened) 个压缩包\(skipNote)", "Opened \(res.opened) archives with Archive Utility\(skipNote)"))
        } else if res.skippedDataless > 0 {
            delegate?.pane(self, didUpdateStatusText: L("所选压缩包均为未下载的云端占位文件，请先下载到本地后再解压", "All selected archives are cloud-only placeholders; download them locally first."))
        } else {
            delegate?.pane(self, didUpdateStatusText: L("未能启动系统归档实用工具", "Could not launch Archive Utility"))
        }
    }

    private func performArchiveExtraction(forceSubfolder: Bool) {
        guard currentArchiveContext == nil else { return }
        let targets = selectedFileItems().filter { !$0.isDirectory && $0.archivePath == nil && Self.isSupportedArchiveURL($0.url) }
        guard !targets.isEmpty else { return }
        // 静态快照触发解压时的目录与视图模式，避免多选解压中途切目录导致后续压缩包错解到新目录
        let initialVirtualMode = virtualViewMode
        let initialDir = currentURL
        let destParent = (initialVirtualMode == .none) ? initialDir : targets[0].url.deletingLastPathComponent()
        let taskID = "extract-\(UUID().uuidString.prefix(8))"
        let totalCount = targets.count
        let titleSummary = totalCount == 1 ? targets[0].name : L("\(totalCount) 个压缩包", "\(totalCount) archives")

        StatusBarTaskItem.post(StatusBarTaskItem(
            id: taskID,
            kind: L("解压", "Extract"),
            title: L("解压 \(titleSummary)", "Extract \(titleSummary)"),
            detail: destParent.lastPathComponent,
            completed: 0,
            total: totalCount,
            fraction: -1.0,
            canCancel: true,
            tone: .accent
        ))
        delegate?.pane(self, didUpdateStatusText: L("正在解压 \(titleSummary)…", "Extracting \(titleSummary)…"))

        let task = Task { @MainActor [weak self] in
            defer { Self.activeExtractionTasks.removeValue(forKey: taskID) }
            var succeededCount = 0
            var cancelledCount = 0
            var lastError: String? = nil
            var lastOutputName: String? = nil

            for (idx, item) in targets.enumerated() {
                if Task.isCancelled {
                    cancelledCount += (totalCount - idx)
                    break
                }
                let parent = (initialVirtualMode == .none) ? initialDir : item.url.deletingLastPathComponent()
                var pwd = ArchivePasswordStore.shared.password(for: item.url)
                var attempt = await Task.detached(priority: .userInitiated) {
                    ArchiveService.extractCleanSmart(archiveURL: item.url, to: parent, forceSubfolder: forceSubfolder, password: pwd)
                }.value

                var userCancelledThis = false
                var retries = 0
                while !attempt.ok && retries < 3 && (attempt.message.contains(L("密码", "Password")) || attempt.message.lowercased().contains("password")) {
                    guard let liveSelf = self, liveSelf.view.window != nil else {
                        userCancelledThis = true
                        break
                    }
                    let retryHint: String? = (retries > 0 || pwd != nil)
                        ? L("密码不正确，请重新输入「\(item.name)」的解压密码（剩余 \(3 - retries) 次机会）：", "Incorrect password. Re-enter password for \"\(item.name)\" (\(3 - retries) attempts left):")
                        : nil
                    guard let entered = liveSelf.promptArchivePassword(
                        for: item.url,
                        retryMessage: retryHint,
                        confirmTitle: L("开始解压", "Extract"),
                        purpose: L("解压该压缩包", "extract this archive")
                    ) else {
                        userCancelledThis = true
                        break
                    }
                    retries += 1
                    pwd = entered
                    attempt = await Task.detached(priority: .userInitiated) {
                        ArchiveService.extractCleanSmart(archiveURL: item.url, to: parent, forceSubfolder: forceSubfolder, password: entered)
                    }.value
                    if attempt.ok {
                        ArchivePasswordStore.shared.setPassword(entered, for: item.url)
                    }
                }

                if attempt.ok {
                    succeededCount += 1
                    lastOutputName = attempt.outputURL?.lastPathComponent
                } else if userCancelledThis {
                    cancelledCount += 1
                } else {
                    lastError = "\(item.name)：\(attempt.message)"
                }
                StatusBarTaskItem.post(StatusBarTaskItem(
                    id: taskID,
                    kind: L("解压", "Extract"),
                    title: L("解压 \(titleSummary)", "Extract \(titleSummary)"),
                    detail: item.name,
                    completed: idx + 1,
                    total: totalCount,
                    fraction: Double(idx + 1) / Double(totalCount),
                    canCancel: true,
                    tone: .accent
                ))
            }

            let allOK = succeededCount == totalCount
            let onlyCancelled = lastError == nil && cancelledCount > 0
            let finishTitle: String
            let finishDetail: String
            let finishTone: StatusBarTaskItem.Tone
            if allOK {
                finishTitle = L("解压完成：\(titleSummary)", "Extraction complete: \(titleSummary)")
                finishDetail = lastOutputName ?? destParent.lastPathComponent
                finishTone = .success
            } else if onlyCancelled {
                finishTitle = succeededCount > 0 ? L("已解压 \(succeededCount)/\(totalCount)（其余已取消）", "Extracted \(succeededCount)/\(totalCount) (rest cancelled)") : L("已取消解压", "Extraction cancelled")
                finishDetail = lastOutputName ?? destParent.lastPathComponent
                finishTone = .accent
            } else {
                finishTitle = L("解压完成 \(succeededCount)/\(totalCount)", "Extracted \(succeededCount)/\(totalCount)")
                finishDetail = lastError ?? L("部分失败", "Partially failed")
                finishTone = .warning
            }
            StatusBarTaskItem.post(StatusBarTaskItem(
                id: taskID,
                kind: L("解压", "Extract"),
                title: finishTitle,
                detail: finishDetail,
                completed: succeededCount,
                total: totalCount,
                fraction: 1.0,
                isFinished: true,
                tone: finishTone
            ))
            guard let self else { return }
            if self.currentURL == initialDir && succeededCount > 0 {
                self.refresh()
            }
            if allOK {
                self.delegate?.pane(self, didUpdateStatusText: L("已解压：\(lastOutputName ?? titleSummary)", "Extracted: \(lastOutputName ?? titleSummary)"))
            } else if onlyCancelled {
                self.delegate?.pane(self, didUpdateStatusText: finishTitle)
            } else if let err = lastError, self.view.window != nil {
                let alert = NSAlert()
                alert.messageText = L("解压失败", "Extraction Failed")
                alert.informativeText = err
                alert.runModal()
            }
        }
        Self.activeExtractionTasks[taskID] = task
    }
    @objc private func ctxRunFFmpeg(_ sender: NSMenuItem) {
        guard let item = selectedFileItems().first, !item.isDirectory else { return }
        let actions = FFmpegQuickAction.allCases
        guard sender.tag >= 0 && sender.tag < actions.count else { return }
        let action = actions[sender.tag]
        let taskID = "ffmpeg-\(UUID().uuidString.prefix(8))"
        let fileName = item.name
        delegate?.pane(self, didUpdateStatusText: L("FFmpeg 正在执行：\(action.localizedName)…", "FFmpeg running: \(action.localizedName)…"))
        StatusBarTaskItem.post(StatusBarTaskItem(
            id: taskID,
            kind: L("转码", "Transcode"),
            title: "\(action.localizedName)：\(fileName)",
            detail: item.url.deletingLastPathComponent().lastPathComponent,
            fraction: -1.0,
            tone: .media
        ))
        Task { @MainActor [weak self] in
            let (outURL, err) = await Task.detached(priority: .userInitiated) {
                MediaProbeService.runQuickAction(action, on: item.url)
            }.value
            StatusBarTaskItem.post(StatusBarTaskItem(
                id: taskID,
                kind: L("转码", "Transcode"),
                title: outURL != nil ? L("转码完成：\(outURL!.lastPathComponent)", "Transcode complete: \(outURL!.lastPathComponent)") : L("转码失败：\(fileName)", "Transcode failed: \(fileName)"),
                detail: outURL?.lastPathComponent ?? (err ?? L("未知错误", "Unknown error")),
                fraction: 1.0,
                isFinished: true,
                tone: outURL != nil ? .success : .warning
            ))
            self?.refresh()
            let alert = NSAlert()
            if let outURL {
                alert.messageText = L("FFmpeg 处理完成", "FFmpeg Processing Complete")
                alert.informativeText = L("已输出到：\(outURL.lastPathComponent)", "Output saved to: \(outURL.lastPathComponent)")
            } else {
                alert.messageText = L("FFmpeg 执行失败", "FFmpeg Execution Failed")
                alert.informativeText = err ?? L("未知错误", "Unknown error")
            }
            alert.runModal()
        }
    }
    @objc private func ctxRunPlugin(_ sender: NSMenuItem) {
        let plugins = PluginManager.shared.plugins(of: .action)
        guard sender.tag >= 0 && sender.tag < plugins.count else { return }
        let plugin = plugins[sender.tag]
        if plugin.id == VisionAddonBridge.addonID {
            delegate?.paneDidRequestSmartVisualClassify(self)
            return
        }
        if plugin.id == PrismBuiltInAIAddonInstaller.addonID {
            delegate?.paneDidRequestAIAssistant(self)
            return
        }
        let urls = selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        let cwd = currentURL
        AddonExecutionCoordinator.runActionPlugin(
            plugin,
            selectedURLs: urls,
            currentDirectory: cwd,
            hostWindow: self.view.window,
            onTaskProgress: { [weak self] item in
                guard let self else { return }
                self.delegate?.pane(self, didUpdateTaskProgress: item)
            },
            onStatusText: { [weak self] text in
                guard let self else { return }
                self.delegate?.pane(self, didUpdateStatusText: text)
            },
            onRefreshRequested: { [weak self] in
                self?.refresh()
            }
        )
    }
    @objc private func ctxRevealInSystemViewer() {
        let urls = selectedFileItems().map(\.url)
        SystemIntegrationService.revealInSystemNativeFileViewer(urls: urls.isEmpty ? [currentURL] : urls)
    }

    // MARK: - SearchFieldDelegate / PathField History
    public func controlTextDidBeginEditing(_ obj: Notification) {
        if (obj.object as? NSTextField) === pathField {
            beginEditingPathFieldIfNeeded()
            if pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                showPathHistoryMenu(from: pathField)
            }
        }
    }

    public func controlTextDidChange(_ obj: Notification) {
        if let tf = obj.object as? NSTextField {
            if tf === inlineRenameField {
                return
            }
            if tf === pathField {
                if pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    showPathHistoryMenu(from: pathField)
                }
                return
            }
        }
        applyFilterAndSort()
        updateStatusBar()
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        if let tf = obj.object as? NSTextField, tf === pathField {
            let movement = (obj.userInfo?["NSTextMovement"] as? Int) ?? 0
            if isSubmittingPathField || movement == NSTextMovement.return.rawValue {
                return
            }
            endEditingPathField()
            return
        }
        if let tf = obj.object as? NSTextField, tf === inlineRenameField {
            if isActivatingInlineRename {
                return
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - inlineRenameStartTime
            if elapsed < 0.15 && inlineRenameRefocusAttempts < 2 {
                inlineRenameRefocusAttempts += 1
                DispatchQueue.main.async { [weak self, weak tf] in
                    guard let self, let tf, self.inlineRenameField === tf, let target = self.inlineRenameTargetItem else { return }
                    self.activateInlineRenameEditor(tf, item: target)
                }
                return
            }
            finishInlineRename(commit: true)
        }
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if let tf = control as? NSTextField, tf === inlineRenameField {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                finishInlineRename(commit: true)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                finishInlineRename(commit: false)
                return true
            }
        }
        if control === pathField && commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submitPathFieldInput(textView.string)
            return true
        }
        if control === pathField && commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            endEditingPathField()
            restoreContentFocus()
            return true
        }
        if control === pathField && commandSelector == #selector(NSResponder.moveDown(_:)) {
            showPathHistoryMenu(from: pathField)
            return true
        }
        return false
    }

    // MARK: - NSTableViewDataSource / Delegate (List View + Column View)
    public func numberOfRows(in tableView: NSTableView) -> Int {
        displayedItems.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < displayedItems.count else { return nil }
        let item = displayedItems[row]

        if tableView === columnTableView {
            let cellID = NSUserInterfaceItemIdentifier("col_cell")
            let cell = (tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView) ?? {
                let v = NSTableCellView()
                v.identifier = cellID
                let iv = NSImageView()
                iv.translatesAutoresizingMaskIntoConstraints = false
                iv.unregisterDraggedTypes()
                let tf = NSTextField(labelWithString: "")
                tf.lineBreakMode = .byTruncatingMiddle
                tf.translatesAutoresizingMaskIntoConstraints = false
                v.imageView = iv
                v.textField = tf
                v.addSubview(iv)
                v.addSubview(tf)
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 6),
                    iv.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 18),
                    iv.heightAnchor.constraint(equalToConstant: 18),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                    tf.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -6),
                    tf.centerYAnchor.constraint(equalTo: v.centerYAnchor)
                ])
                return v
            }()
            cell.imageView?.image = archiveThumbnail(for: item) ?? archiveIcon(for: item) ?? ThumbnailCacheDB.shared.fileIcon(for: item.url)
            cell.textField?.font = .systemFont(ofSize: theme.fontSize)
            if let tf = cell.textField {
                if theme.showcasePrivacyMode {
                    PrismRedactedPillHelper.apply(to: tf, seed: item.name, active: true, minWidth: 46, maxWidth: 150)
                } else {
                    PrismRedactedPillHelper.clear(from: tf)
                    tf.textColor = .labelColor
                    tf.stringValue = item.name
                }
            }
            return cell
        }

        guard let colID = tableColumn?.identifier.rawValue else { return nil }
        let iconSz = CGFloat(theme.listIconSize)
        let cellID = NSUserInterfaceItemIdentifier("cell_\(colID)")
        let cell = (tableView.makeView(withIdentifier: cellID, owner: self) as? PrismListCellView) ?? {
            let v = PrismListCellView()
            v.identifier = cellID
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingTail
            tf.translatesAutoresizingMaskIntoConstraints = false
            v.textField = tf
            v.addSubview(tf)
            if colID == "name" {
                let iv = NSImageView()
                iv.imageScaling = .scaleProportionallyUpOrDown
                iv.translatesAutoresizingMaskIntoConstraints = false
                v.imageView = iv
                v.addSubview(iv)
                let wC = iv.widthAnchor.constraint(equalToConstant: iconSz)
                let hC = iv.heightAnchor.constraint(equalToConstant: iconSz)
                v.iconWidthConstraint = wC
                v.iconHeightConstraint = hC
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 20),
                    iv.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                    wC,
                    hC,
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
                    tf.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: v.centerYAnchor)
                ])
            } else {
                NSLayoutConstraint.activate([
                    tf.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 4),
                    tf.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: v.centerYAnchor)
                ])
            }
            return v
        }()

        // Cut dimming is owned exclusively by rowView to prevent double-alpha (0.45 * 0.45 = 0.2025)
        cell.alphaValue = 1.0
        cell.textField?.font = .systemFont(ofSize: theme.fontSize)

        if colID == "tags" && !item.finderTags.isEmpty {
            let dedupedTags = FileMetadataTagService.deduplicatedTagNames(item.finderTags)
            let attr = NSMutableAttributedString()
            let font = NSFont.systemFont(ofSize: theme.fontSize - 1)
            for (idx, tagName) in dedupedTags.enumerated() {
                let tagColor = CustomTagStore.shared.color(forTagName: tagName)
                let displayTag = theme.showcasePrivacyMode ? "••••" : FileMetadataTagService.localizedTagDisplayName(for: tagName)
                if idx > 0 { attr.append(NSAttributedString(string: " ")) }
                attr.append(NSAttributedString(string: "●", attributes: [.foregroundColor: tagColor, .font: font]))
                attr.append(NSAttributedString(string: displayTag, attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: font]))
            }
            if let tf = cell.textField { PrismRedactedPillHelper.clear(from: tf) }
            cell.textField?.attributedStringValue = attr
        } else {
            var val = ColumnDefinition.displayValue(for: colID, item: item, dateFormatter: dateFormatter)
            if colID == "name" && item.isSymlink {
                val += " ↗"
            }
            let redactListCell = theme.showcasePrivacyMode && (colID == "name" || colID == "comment" || colID == "path")
            if redactListCell, let tf = cell.textField {
                tf.font = .systemFont(ofSize: theme.fontSize)
                let seed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                if seed.isEmpty || seed == "--" {
                    PrismRedactedPillHelper.clear(from: tf)
                    tf.stringValue = val
                } else {
                    let minW: CGFloat = (colID == "name") ? 52 : 40
                    let maxW: CGFloat = (colID == "name") ? 175 : 145
                    PrismRedactedPillHelper.apply(to: tf, seed: seed, active: true, minWidth: minW, maxWidth: maxW)
                }
                cell.toolTip = nil
            } else {
                if let tf = cell.textField { PrismRedactedPillHelper.clear(from: tf) }
                if colID == "name", item.archivePath == nil, let cleanup = JunkCleanerService.shared.isMarked(url: item.url) {
                    let badge = cleanup.badgeDisplay()
                    let attr = NSMutableAttributedString(string: val, attributes: [.font: NSFont.systemFont(ofSize: theme.fontSize), .foregroundColor: NSColor.labelColor])
                    let badgeColor: NSColor = (cleanup.dueDate == nil || badge.isUrgent) ? .systemRed : .systemOrange
                    attr.append(NSAttributedString(string: "  [\(badge.shortText)]", attributes: [
                        .font: NSFont.systemFont(ofSize: max(10, theme.fontSize - 2), weight: .semibold),
                        .foregroundColor: badgeColor
                    ]))
                    cell.textField?.attributedStringValue = attr
                    cell.toolTip = badge.tooltip
                } else {
                    cell.textField?.stringValue = val
                    cell.toolTip = nil
                }
            }
            if colID == "name" {
                cell.iconWidthConstraint?.constant = iconSz
                cell.iconHeightConstraint?.constant = iconSz
                ThumbnailCacheDB.shared.cancelThumbnailToken(cell.activeThumbToken)
                cell.activeThumbToken = nil
                cell.loadedThumbBucket = 0
                let targetPath = item.url.path
                let isSameRepresentedItem = (cell.representedPath == targetPath && cell.imageView?.image != nil)
                cell.representedPath = targetPath
                if let arch = archiveThumbnail(for: item) {
                    cell.imageView?.image = arch
                } else if let archIcon = archiveIcon(for: item) {
                    cell.imageView?.image = archIcon
                } else if iconSz >= 28 && !item.isDirectory && item.archivePath == nil {
                    cell.loadedThumbBucket = Int(iconSz)
                    if !item.isSymlink, let l1 = ThumbnailCacheDB.shared.cachedMemoryThumbnail(for: item.url, knownMtime: item.modificationDate, knownSize: item.size) {
                        cell.imageView?.image = l1
                    } else {
                        if !isSameRepresentedItem {
                            cell.imageView?.image = ThumbnailCacheDB.shared.fileIconFast(for: item.url, isDirectory: item.isDirectory, isPackage: item.isPackage, isSymlink: item.isSymlink)
                        }
                        cell.activeThumbToken = ThumbnailCacheDB.shared.requestThumbnailAsync(
                            for: item.url,
                            knownMtime: item.modificationDate,
                            knownSize: item.size,
                            isSymlink: item.isSymlink,
                            size: CGSize(width: iconSz * 2, height: iconSz * 2)
                        ) { [weak cell] img in
                            guard let cell, cell.representedPath == targetPath else { return }
                            cell.imageView?.image = img
                        }
                    }
                } else {
                    cell.imageView?.image = ThumbnailCacheDB.shared.fileIconFast(for: item.url, isDirectory: item.isDirectory, isPackage: item.isPackage, isSymlink: item.isSymlink)
                }
                if !redactListCell {
                    cell.textField?.textColor = item.isSymlink ? .systemTeal : .labelColor
                }
            } else if colID == "gitStatus" {
                if item.gitSummary != nil && item.gitStatus == .clean {
                    cell.textField?.textColor = .systemTeal
                } else {
                    switch item.gitStatus {
                    case .modified: cell.textField?.textColor = .systemOrange
                    case .added, .untracked: cell.textField?.textColor = .systemGreen
                    case .deleted, .conflict: cell.textField?.textColor = .systemRed
                    default: cell.textField?.textColor = .secondaryLabelColor
                    }
                }
            } else if !redactListCell {
                cell.textField?.textColor = .secondaryLabelColor
            }
        }
        return cell
    }

    public func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        guard (tableView === self.tableView || tableView === self.columnTableView),
              row >= 0, row < displayedItems.count else { return }
        let isCut = FileOperationQueue.shared.isMarkedCut(displayedItems[row].url)
        rowView.alphaValue = isCut ? 0.45 : 1.0
    }

    public func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard tableView === self.tableView, let desc = tableView.sortDescriptors.first, let key = desc.key else { return }
        sortColumnID = key
        sortAscending = desc.ascending
        if currentArchiveContext == nil && virtualViewMode == .none {
            theme.setSortPreference(DirectorySortPreference(columnID: sortColumnID, ascending: sortAscending), for: currentURL.path, persist: true)
        }
        applyFilterAndSort()
    }

    public func tableViewColumnDidMove(_ notification: Notification) {
        guard !isRebuildingTableColumns,
              let tv = notification.object as? NSTableView, tv === self.tableView,
              currentArchiveContext == nil, virtualViewMode == .none else { return }
        let orderedIDs = tv.tableColumns.map(\.identifier.rawValue)
        guard !orderedIDs.isEmpty else { return }
        DirectoryColumnStore.shared.setColumnIDs(orderedIDs, for: currentURL.path)
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        delegate?.paneDidBecomeActive(self)
        updateStatusBar()
        let selected = selectedFileItems()
        refreshUniversalPreviewForCurrentSelection()
        UltraPreviewCoordinator.shared.updateSelection(for: selected)
    }

    // MARK: - Drag & Drop Helpers (Grid / List / Column / Gallery / Breadcrumb Path Bar)
    private func extractDraggedFileURLs(from info: NSDraggingInfo) -> [URL] {
        DragSessionPayloadCache.shared.entry(for: info).urls
    }

    private func isCopyDrag(info: NSDraggingInfo, urls: [URL], destination: URL) -> Bool {
        let mods = NSEvent.modifierFlags
        if mods.contains(.option) { return true }
        if mods.contains(.command) { return false }
        if info.draggingSourceOperationMask == .copy { return true }
        let payload = DragSessionPayloadCache.shared.entry(for: info)
        return !payload.isSameVolume(as: destination)
    }

    private func canAcceptDrop(info: NSDraggingInfo, into destination: URL, isCopy: Bool) -> Bool {
        DragSessionPayloadCache.shared.entry(for: info).canAcceptDrop(into: destination, isCopy: isCopy)
    }

    /// 批量拖拽（例如 50–200+ 项）时仅保留前 3 张原生堆叠图层给 WindowServer 合成，其余项返回共享 1×1 透明占位组件（避免 `{ [] }` 破坏 AppKit 拖拽源隐藏/回弹状态机，确保 List 多选可正常拖拽、Grid 跨应用释放或取消不丢图标）。
    private func capDragPileImages(for session: NSDraggingSession, totalCount: Int, maxVisible: Int = 3) {
        guard totalCount > maxVisible else { return }
        var seen = 0
        session.enumerateDraggingItems(options: [], for: nil, classes: [NSURL.self, NSFilePromiseProvider.self], searchOptions: [:]) { draggingItem, _, _ in
            if seen >= maxVisible {
                draggingItem.imageComponentsProvider = {
                    GridDragVisibilityHelper.makeTransparentPlaceholderComponents()
                }
            }
            seen += 1
        }
    }

    private func performFileDrop(urls: [URL], to destination: URL, move: Bool) {
        let destStd = destination.standardizedFileURL
        let destReal = destination.resolvingSymlinksInPath().standardizedFileURL
        let validURLs = urls.filter { src in
            let s = src.standardizedFileURL
            let sReal = src.resolvingSymlinksInPath().standardizedFileURL
            if s == destStd || destStd.path.hasPrefix(s.path == "/" ? "/" : s.path + "/") { return false }
            if sReal == destReal || destReal.path.hasPrefix(sReal.path == "/" ? "/" : sReal.path + "/") { return false }
            if move && (s.deletingLastPathComponent().standardizedFileURL == destStd || s.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == destReal) { return false }
            return true
        }
        guard !validURLs.isEmpty else { return }
        let actionName = move ? L("移动", "Move") : L("复制", "Copy")
        delegate?.pane(self, didUpdateStatusText: L("正在\(actionName) \(validURLs.count) 项到「\(destStd.lastPathComponent)」…", "\(actionName) \(validURLs.count) items to \"\(destStd.lastPathComponent)\"…"))
        Task { @MainActor [weak self] in
            do {
                let resolver = PrismFileConflictPrompt.makeResolver(isMove: move)
                let (transferredCount, mergePairs) = try await FileOperationQueue.shared.transferAsync(urls: validURLs, to: destStd, move: move, conflictResolver: resolver)
                guard let self else { return }
                for (src, dst) in mergePairs {
                    self.delegate?.pane(self, didRequestFolderMerge: src, destination: dst, moveSource: move)
                }
                self.refresh()
                if transferredCount > 0 {
                    self.delegate?.pane(self, didUpdateStatusText: L("已\(actionName) \(transferredCount) 项到「\(destStd.lastPathComponent)」", "\(actionName) completed: \(transferredCount) items to \"\(destStd.lastPathComponent)\""))
                } else {
                    self.delegate?.pane(self, didUpdateStatusText: L("就绪", "Ready"))
                }
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    private func makeArchivePromiseWriter(for item: FileItem) -> (any NSPasteboardWriting)? {
        guard let vPath = item.archivePath, !item.isDirectory else { return nil }
        let fileType = UTType(filenameExtension: item.fileExtension)?.identifier ?? UTType.data.identifier
        let provider = NSFilePromiseProvider(fileType: fileType, delegate: archivePromiseDelegate)
        provider.userInfo = PrismArchivePromisePayload(
            archiveURL: vPath.archiveURL,
            innerPath: vPath.innerPath,
            fileName: item.name,
            sharedExtractRoot: archiveSessionRoot
        )
        return provider
    }

    public func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard row >= 0, row < displayedItems.count else { return nil }
        let item = displayedItems[row]
        if item.archivePath != nil {
            return makeArchivePromiseWriter(for: item)
        }
        guard currentArchiveContext == nil else { return nil }
        return item.url as NSURL
    }

    public func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        session.draggingFormation = .pile
        session.animatesToStartingPositionsOnCancelOrFail = true
        capDragPileImages(for: session, totalCount: rowIndexes.count)
    }

    public func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        cancelSpringLoad()
        DragSessionPayloadCache.shared.clearIfMatches(session.draggingSequenceNumber)
    }

    public func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard tableView === self.tableView || tableView === self.columnTableView else {
            cancelSpringLoad()
            return []
        }
        let urls = extractDraggedFileURLs(from: info)
        guard !urls.isEmpty else {
            cancelSpringLoad()
            return []
        }
        if currentRemoteContext != nil {
            tableView.setDropRow(-1, dropOperation: .on)
            cancelSpringLoad()
            info.numberOfValidItemsForDrop = urls.count
            return .copy
        }
        if let archCtx = currentArchiveContext {
            tableView.setDropRow(-1, dropOperation: .on)
            cancelSpringLoad()
            if ArchiveMutationService.editSupport(for: archCtx.archiveURL).isWritable {
                info.numberOfValidItemsForDrop = urls.count
                return .copy
            }
            return []
        }

        var targetDir = currentURL
        var hoveringSubfolder = false
        if dropOperation == .on, row >= 0, row < displayedItems.count {
            let item = displayedItems[row]
            if item.isDirectory && !item.isPackage && item.archivePath == nil {
                targetDir = item.url
                hoveringSubfolder = true
            } else {
                tableView.setDropRow(-1, dropOperation: .on)
            }
        } else {
            tableView.setDropRow(-1, dropOperation: .on)
        }

        if virtualViewMode == .unifiedTrash || FileOperationQueue.isInsideTrash(targetDir) || (virtualViewMode != .none && !hoveringSubfolder) {
            cancelSpringLoad()
            return []
        }
        if urls.allSatisfy({ $0.path.hasPrefix("/prism-remote/") }) {
            info.numberOfValidItemsForDrop = urls.count
            return .copy
        }
        let isCopy = isCopyDrag(info: info, urls: urls, destination: targetDir)
        guard canAcceptDrop(info: info, into: targetDir, isCopy: isCopy) else {
            cancelSpringLoad()
            return []
        }
        if hoveringSubfolder {
            scheduleSpringLoad(for: targetDir)
        } else {
            cancelSpringLoad()
        }
        info.numberOfValidItemsForDrop = urls.count
        return isCopy ? .copy : .move
    }

    public func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        cancelSpringLoad()
        guard tableView === self.tableView || tableView === self.columnTableView else { return false }
        let urls = extractDraggedFileURLs(from: info)
        guard !urls.isEmpty else { return false }

        if let rctx = currentRemoteContext {
            DragSessionPayloadCache.shared.clearIfMatches(info.draggingSequenceNumber)
            enqueueLocalUploadsToRemote(urls: urls, context: rctx)
            return true
        }
        if let archCtx = currentArchiveContext {
            guard ArchiveMutationService.editSupport(for: archCtx.archiveURL).isWritable else { return false }
            DragSessionPayloadCache.shared.clearIfMatches(info.draggingSequenceNumber)
            addLocalURLsToArchive(urls: urls, archiveContext: archCtx)
            return true
        }

        var targetDir = currentURL
        var droppedOnSubfolder = false
        if dropOperation == .on, row >= 0, row < displayedItems.count {
            let item = displayedItems[row]
            if item.isDirectory && !item.isPackage && item.archivePath == nil {
                targetDir = item.url
                droppedOnSubfolder = true
            }
        }
        if virtualViewMode == .unifiedTrash || FileOperationQueue.isInsideTrash(targetDir) || (virtualViewMode != .none && !droppedOnSubfolder) { return false }
        if urls.contains(where: { $0.path.hasPrefix("/prism-remote/") }) {
            DragSessionPayloadCache.shared.clearIfMatches(info.draggingSequenceNumber)
            return enqueueRemoteSyntheticDrops(urls, to: targetDir)
        }
        let isCopy = isCopyDrag(info: info, urls: urls, destination: targetDir)
        guard canAcceptDrop(info: info, into: targetDir, isCopy: isCopy) else { return false }
        DragSessionPayloadCache.shared.clearIfMatches(info.draggingSequenceNumber)
        performFileDrop(urls: urls, to: targetDir, move: !isCopy)
        return true
    }

    // MARK: - NSCollectionViewDataSource / Delegate (Grid Mode + Gallery Strip)
    public func numberOfSections(in collectionView: NSCollectionView) -> Int {
        if collectionView === self.collectionView && theme.groupByKind {
            return groupedGridSections.count
        }
        return 1
    }

    public func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        if collectionView === self.collectionView && theme.groupByKind {
            return visibleItemCount(forSection: section)
        }
        return displayedItems.count
    }

    public func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind, at indexPath: IndexPath) -> NSView {
        guard kind == NSCollectionView.elementKindSectionHeader,
              collectionView === self.collectionView,
              theme.groupByKind,
              indexPath.section >= 0,
              indexPath.section < groupedGridSections.count else {
            return NSView()
        }
        let header = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: PrismGridSectionHeader.identifier, for: indexPath) as! PrismGridSectionHeader
        let section = groupedGridSections[indexPath.section]
        let totalCount = section.items.count
        let visibleCount = visibleItemCount(forSection: indexPath.section)
        let limit = max(2, theme.gridGroupPreviewLimit)
        let canToggleCollapse = totalCount > limit
        let isExpanded = !collapsedGroupTitles.contains(section.title) && (!theme.gridGroupCollapsePreview || expandedGroupTitles.contains(section.title))
        let sectionTitle = section.title
        header.configure(
            title: sectionTitle,
            totalCount: totalCount,
            visibleCount: visibleCount,
            isExpanded: isExpanded,
            canToggleCollapse: canToggleCollapse,
            onToggleExpand: { [weak self] in
                guard let self else { return }
                let currentlyExpanded = !self.collapsedGroupTitles.contains(sectionTitle)
                    && (!self.theme.gridGroupCollapsePreview || self.expandedGroupTitles.contains(sectionTitle))
                if currentlyExpanded {
                    self.expandedGroupTitles.remove(sectionTitle)
                    self.collapsedGroupTitles.insert(sectionTitle)
                } else {
                    self.collapsedGroupTitles.remove(sectionTitle)
                    self.expandedGroupTitles.insert(sectionTitle)
                }
                self.reloadActiveView()
            },
            onSelectSection: { [weak self] isAdditive in
                self?.selectAllInGridSection(sectionTitle: sectionTitle, sectionIndex: indexPath.section, isAdditive: isAdditive)
            }
        )
        return header
    }

    private func selectAllInGridSection(sectionTitle: String, sectionIndex: Int, isAdditive: Bool) {
        guard theme.groupByKind, sectionIndex >= 0, sectionIndex < groupedGridSections.count else { return }
        let totalCount = groupedGridSections[sectionIndex].items.count
        guard totalCount > 0 else { return }
        let previousSelection = collectionView.selectionIndexPaths
        if visibleItemCount(forSection: sectionIndex) < totalCount {
            collapsedGroupTitles.remove(sectionTitle)
            expandedGroupTitles.insert(sectionTitle)
            reloadActiveView()
        }
        let sectionPaths = Set((0..<totalCount).map { IndexPath(item: $0, section: sectionIndex) })
        let current = isAdditive ? previousSelection : collectionView.selectionIndexPaths
        let next: Set<IndexPath>
        if isAdditive {
            if sectionPaths.isSubset(of: current) {
                next = current.subtracting(sectionPaths)
            } else {
                next = current.union(sectionPaths)
            }
        } else {
            next = (current == sectionPaths) ? [] : sectionPaths
        }
        collectionView.selectionIndexPaths = next
        view.window?.makeFirstResponder(collectionView)
        updateStatusBar()
    }

    public func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        guard let viewItem = collectionView.makeItem(withIdentifier: PrismGridItem.identifier, for: indexPath) as? PrismGridItem else {
            return NSCollectionViewItem()
        }
        let resolvedFile: FileItem?
        if collectionView === self.collectionView {
            if let g = gridItem(at: indexPath) {
                resolvedFile = g
            } else if !theme.groupByKind && indexPath.item >= 0 && indexPath.item < displayedItems.count {
                resolvedFile = displayedItems[indexPath.item]
            } else {
                resolvedFile = nil
            }
        } else if indexPath.item >= 0 && indexPath.item < displayedItems.count {
            resolvedFile = displayedItems[indexPath.item]
        } else {
            resolvedFile = nil
        }
        guard let file = resolvedFile else {
            return viewItem
        }
        let isMainGrid = (collectionView === self.collectionView)
        viewItem.configure(
            with: file,
            archiveThumbnail: archiveThumbnail(for: file),
            archiveIcon: archiveIcon(for: file),
            showFolderThumbnails: theme.showFolderThumbnails,
            gridSubtitleFields: isMainGrid ? theme.gridSubtitleFields : [],
            dateFormatter: dateFormatter,
            showcasePrivacyMode: theme.showcasePrivacyMode
        )
        viewItem.onDoubleClick = { [weak self] in
            self?.openSelectedItems()
        }
        viewItem.onCmdDoubleClick = { [weak self] in
            self?.openItemInNewTabIfFolder(file)
        }
        viewItem.onSpacedSecondClickRename = { [weak self] in
            self?.renameSelectedItem()
        }
        viewItem.isInlineRenaming = { [weak self] in
            self?.inlineRenameField != nil
        }
        return viewItem
    }

    public func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
        if collectionView === self.collectionView || collectionView === self.galleryStripCollection {
            isGridDragSessionActive = true
            gridDragSessionGeneration &+= 1
            let generation = gridDragSessionGeneration
            let tracked = indexPaths.map { ip -> GridDragVisibilityHelper.TrackedItem in
                let item = collectionView.item(at: ip)
                let file: FileItem? = (collectionView === self.collectionView)
                    ? self.gridItem(at: ip)
                    : (ip.item < self.displayedItems.count ? self.displayedItems[ip.item] : nil)
                let path = file?.url.path ?? (item as? PrismGridItem)?.representedPath ?? ""
                return GridDragVisibilityHelper.TrackedItem(
                    sessionGeneration: generation,
                    collectionView: collectionView,
                    item: item,
                    indexPath: ip,
                    expectedPath: path
                )
            }
            trackedDraggedGridItems.removeAll { $0.collectionView == nil }
            trackedDraggedGridItems.append(contentsOf: tracked)
        }
        session.draggingFormation = .pile
        session.animatesToStartingPositionsOnCancelOrFail = true
        capDragPileImages(for: session, totalCount: indexPaths.count)
    }

    /// 安全恢复网格与画廊中当前可见项与被追踪拖拽项的可见状态（在禁用隐式动画的 CATransaction 内执行，绝不遍历 subviews，也不暴力 reloadData()）
    public func restoreDraggedItemsVisibility() {
        GridDragVisibilityHelper.restoreAll(
            collectionViews: [collectionView, galleryStripCollection],
            trackedItems: &trackedDraggedGridItems,
            representedPathProvider: { ($0 as? PrismGridItem)?.representedPath }
        )
        refreshCutDimmingInPlace()
    }

    public func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
        setGridDropTargetHighlight(nil)
        cancelSpringLoad()
        DragSessionPayloadCache.shared.clearIfMatches(session.draggingSequenceNumber)
        isGridDragSessionActive = false
        let endedGeneration = gridDragSessionGeneration
        let shouldReloadAfterDrag = hasPendingDirectoryReloadAfterDrag
        hasPendingDirectoryReloadAfterDrag = false
        // 同步 + 下一 RunLoop + 0.12s 延迟三重安全恢复可见项，等延迟兜底完成后再清理当前会话追踪项，防止跨应用释放或取消拖拽导致源图标隐身留白
        restoreDraggedItemsVisibility()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !self.isGridDragSessionActive || self.gridDragSessionGeneration == endedGeneration {
                self.restoreDraggedItemsVisibility()
            }
            if shouldReloadAfterDrag && self.currentArchiveContext == nil && self.virtualViewMode == .none {
                if self.isGridDragSessionActive {
                    self.hasPendingDirectoryReloadAfterDrag = true
                } else {
                    self.loadCurrentDirectory()
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            if !self.isGridDragSessionActive || self.gridDragSessionGeneration == endedGeneration {
                self.restoreDraggedItemsVisibility()
            }
            GridDragVisibilityHelper.pruneTrackedItems(
                &self.trackedDraggedGridItems,
                completedSessionGeneration: endedGeneration
            )
        }
    }

    public func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
        let resolve: (IndexPath) -> FileItem? = { ip in
            if collectionView === self.collectionView { return self.gridItem(at: ip) }
            return ip.item < self.displayedItems.count ? self.displayedItems[ip.item] : nil
        }
        if currentArchiveContext != nil {
            return indexPaths.contains { ip in
                guard let item = resolve(ip) else { return false }
                return item.archivePath != nil && !item.isDirectory
            }
        }
        return indexPaths.contains { ip in
            guard let item = resolve(ip) else { return false }
            return item.archivePath == nil
        }
    }

    public func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
        let item: FileItem? = (collectionView === self.collectionView)
            ? gridItem(at: indexPath)
            : (indexPath.item < displayedItems.count ? displayedItems[indexPath.item] : nil)
        guard let item else { return nil }
        if item.archivePath != nil {
            return makeArchivePromiseWriter(for: item)
        }
        guard currentArchiveContext == nil else { return nil }
        return item.url as NSURL
    }

    /// 直接承接网格视图的 NSDraggingDestination 校验与松手落盘，彻底绕开 NSCollectionViewFlowLayout 在同目录 .on 拖拽松手时否决 acceptDrop 的 AppKit 限制
    private func validateDirectGridDrop(_ draggingInfo: any NSDraggingInfo) -> NSDragOperation {
        let urls = extractDraggedFileURLs(from: draggingInfo)
        guard !urls.isEmpty else {
            setGridDropTargetHighlight(nil)
            cancelSpringLoad()
            return []
        }
        if currentRemoteContext != nil {
            setGridDropTargetHighlight(nil)
            cancelSpringLoad()
            draggingInfo.numberOfValidItemsForDrop = urls.count
            return .copy
        }
        if let archCtx = currentArchiveContext {
            setGridDropTargetHighlight(nil)
            cancelSpringLoad()
            if ArchiveMutationService.editSupport(for: archCtx.archiveURL).isWritable {
                draggingInfo.numberOfValidItemsForDrop = urls.count
                return .copy
            }
            return []
        }

        let dropPoint = collectionView.convert(draggingInfo.draggingLocation, from: nil)
        var targetDir = currentURL
        var hoveringSubfolder = false
        var hoveredFolderIP: IndexPath? = nil

        if let hitIP = collectionView.indexPathForItem(at: dropPoint), let item = gridItem(at: hitIP) {
            if item.isDirectory && !item.isPackage && item.archivePath == nil {
                targetDir = item.url
                hoveringSubfolder = true
                hoveredFolderIP = hitIP
            }
        }

        if virtualViewMode == .unifiedTrash || FileOperationQueue.isInsideTrash(targetDir) || (virtualViewMode != .none && !hoveringSubfolder) {
            setGridDropTargetHighlight(nil)
            cancelSpringLoad()
            return []
        }
        if urls.allSatisfy({ $0.path.hasPrefix("/prism-remote/") }) {
            draggingInfo.numberOfValidItemsForDrop = urls.count
            return .copy
        }
        let isCopy = isCopyDrag(info: draggingInfo, urls: urls, destination: targetDir)
        guard canAcceptDrop(info: draggingInfo, into: targetDir, isCopy: isCopy) else {
            setGridDropTargetHighlight(nil)
            cancelSpringLoad()
            return []
        }
        if hoveringSubfolder {
            setGridDropTargetHighlight(hoveredFolderIP)
            scheduleSpringLoad(for: targetDir)
        } else {
            setGridDropTargetHighlight(nil)
            cancelSpringLoad()
        }
        draggingInfo.numberOfValidItemsForDrop = urls.count
        return isCopy ? .copy : .move
    }

    private func performDirectGridDrop(_ draggingInfo: any NSDraggingInfo) -> Bool {
        let fallbackHoverIP = hoveredGridDropIndexPath
        setGridDropTargetHighlight(nil)
        cancelSpringLoad()
        let urls = extractDraggedFileURLs(from: draggingInfo)
        guard !urls.isEmpty else { return false }

        if let rctx = currentRemoteContext {
            DragSessionPayloadCache.shared.clearIfMatches(draggingInfo.draggingSequenceNumber)
            enqueueLocalUploadsToRemote(urls: urls, context: rctx)
            return true
        }
        if let archCtx = currentArchiveContext {
            guard ArchiveMutationService.editSupport(for: archCtx.archiveURL).isWritable else { return false }
            DragSessionPayloadCache.shared.clearIfMatches(draggingInfo.draggingSequenceNumber)
            addLocalURLsToArchive(urls: urls, archiveContext: archCtx)
            return true
        }

        let dropPoint = collectionView.convert(draggingInfo.draggingLocation, from: nil)
        var targetDir = currentURL
        var droppedOnSubfolder = false
        if let hitIP = collectionView.indexPathForItem(at: dropPoint), let item = gridItem(at: hitIP), item.isDirectory && !item.isPackage && item.archivePath == nil {
            targetDir = item.url
            droppedOnSubfolder = true
        } else if let hoverIP = fallbackHoverIP, let item = gridItem(at: hoverIP), item.isDirectory && !item.isPackage && item.archivePath == nil {
            targetDir = item.url
            droppedOnSubfolder = true
        }
        if virtualViewMode == .unifiedTrash || FileOperationQueue.isInsideTrash(targetDir) || (virtualViewMode != .none && !droppedOnSubfolder) { return false }
        if urls.contains(where: { $0.path.hasPrefix("/prism-remote/") }) {
            DragSessionPayloadCache.shared.clearIfMatches(draggingInfo.draggingSequenceNumber)
            return enqueueRemoteSyntheticDrops(urls, to: targetDir)
        }
        let isCopy = isCopyDrag(info: draggingInfo, urls: urls, destination: targetDir)
        guard canAcceptDrop(info: draggingInfo, into: targetDir, isCopy: isCopy) else { return false }
        DragSessionPayloadCache.shared.clearIfMatches(draggingInfo.draggingSequenceNumber)
        performFileDrop(urls: urls, to: targetDir, move: !isCopy)
        return true
    }

    public func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: any NSDraggingInfo, proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>, dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        guard collectionView === self.collectionView else { return [] }
        let dropPoint = collectionView.convert(draggingInfo.draggingLocation, from: nil)
        if let hitIP = collectionView.indexPathForItem(at: dropPoint), let item = gridItem(at: hitIP), item.isDirectory && !item.isPackage && item.archivePath == nil {
            proposedDropIndexPath.pointee = hitIP as NSIndexPath
            proposedDropOperation.pointee = .on
        }
        return validateDirectGridDrop(draggingInfo)
    }

    public func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: any NSDraggingInfo, indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        guard collectionView === self.collectionView else { return false }
        return performDirectGridDrop(draggingInfo)
    }

    public func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        delegate?.paneDidBecomeActive(self)
        updateStatusBar()
        let selected = selectedFileItems()
        if collectionView === galleryStripCollection, let first = selected.first {
            updateGalleryStage(for: first)
        }
        refreshUniversalPreviewForCurrentSelection()
        UltraPreviewCoordinator.shared.updateSelection(for: selected)
    }

    public func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        updateStatusBar()
        refreshUniversalPreviewForCurrentSelection()
    }
}

/// 支持稳定复用、原位图标缩放与离屏取消缩略图的列表单元格
@MainActor
private final class PrismListCellView: NSTableCellView {
    var iconWidthConstraint: NSLayoutConstraint?
    var iconHeightConstraint: NSLayoutConstraint?
    var representedPath: String = ""
    var loadedThumbBucket: Int = 0
    var activeThumbToken: UUID?

    override func prepareForReuse() {
        super.prepareForReuse()
        ThumbnailCacheDB.shared.cancelThumbnailToken(activeThumbToken)
        activeThumbToken = nil
        representedPath = ""
        loadedThumbBucket = 0
    }
}

/// 触控板双指滑动前进/后退时的悬浮进度胶囊（「继续滑动以返回」→「松手返回上一页」）
@MainActor
private final class PrismSwipeNavigationOverlayPill: NSVisualEffectView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let trackBg = NSView()
    private let trackFill = NSView()
    private var fillWidthConstraint: NSLayoutConstraint?

    /// 纯视觉 HUD 提示胶囊，绝不拦截任何鼠标点击、悬停或触控板双指滚动事件
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.masksToBounds = true
        layer?.borderWidth = 1.2
        layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        addSubview(iconView)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleLabel.textColor = .labelColor
        addSubview(titleLabel)

        trackBg.translatesAutoresizingMaskIntoConstraints = false
        trackBg.wantsLayer = true
        trackBg.layer?.cornerRadius = 2
        trackBg.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
        addSubview(trackBg)

        trackFill.translatesAutoresizingMaskIntoConstraints = false
        trackFill.wantsLayer = true
        trackFill.layer?.cornerRadius = 2
        trackFill.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        trackBg.addSubview(trackFill)

        let fw = trackFill.widthAnchor.constraint(equalToConstant: 0)
        fillWidthConstraint = fw

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 44),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 176),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),

            trackBg.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            trackBg.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            trackBg.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 5),
            trackBg.heightAnchor.constraint(equalToConstant: 4),

            trackFill.leadingAnchor.constraint(equalTo: trackBg.leadingAnchor),
            trackFill.topAnchor.constraint(equalTo: trackBg.topAnchor),
            trackFill.bottomAnchor.constraint(equalTo: trackBg.bottomAnchor),
            fw
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(direction: TrackpadSwipeDirection, text: String, progress: CGFloat, armed: Bool) {
        let sym = (direction == .back) ? "chevron.left.circle.fill" : "chevron.right.circle.fill"
        iconView.image = NSImage(systemSymbolName: sym, accessibilityDescription: text)
        iconView.contentTintColor = armed ? .controlAccentColor : .secondaryLabelColor
        titleLabel.stringValue = text
        titleLabel.textColor = armed ? .controlAccentColor : .labelColor
        layer?.borderColor = (armed ? NSColor.controlAccentColor.withAlphaComponent(0.75) : NSColor.white.withAlphaComponent(0.22)).cgColor
        let trackW = max(120, trackBg.bounds.width)
        fillWidthConstraint?.constant = trackW * min(1.0, max(0.0, progress))
    }
}

/// 支持审慎触控板两指左右滑导航（列表横向溢出边缘锁定 + 悬浮进度提示 + 达阈值与触发双段触控板震动反馈）
@MainActor
private final class PrismNavScrollView: NSScrollView {
    var isListView: Bool = false
    var isSwipeEnabledProvider: (() -> Bool)?
    var hapticStrengthProvider: (() -> TrackpadSwipeHapticStrength)?
    var canGoBackProvider: (() -> Bool)?
    var canGoForwardProvider: (() -> Bool)?
    var onSwipeFeedbackChanged: ((TrackpadSwipeFeedbackState) -> Void)?
    var onSwipeRightBack: (() -> Void)?
    var onSwipeLeftForward: (() -> Void)?

    private var stateMachine = TrackpadSwipeNavStateMachine()
    private var lastCommittedTime: TimeInterval = 0
    private var lastRatchetHapticTime: TimeInterval = 0

    override func scrollWheel(with event: NSEvent) {
        if (isSwipeEnabledProvider?() ?? true), event.hasPreciseScrollingDeltas {
            let now = ProcessInfo.processInfo.systemUptime
            // 刚触发导航后的短暂惯性阶段直接吞掉，防止松手惯性导致多余滚动或连跳
            if !event.momentumPhase.isEmpty {
                if (now - lastCommittedTime) < 0.45 {
                    return
                }
                super.scrollWheel(with: event)
                return
            }

            let visibleOriginX = contentView.bounds.origin.x
            let docW = documentView?.frame.width ?? 0
            let maxOriginX = max(0, docW - contentView.bounds.width)
            let hasHorizontalOverflow = maxOriginX > 2.0
            let atLeftEdge = visibleOriginX <= 1.5
            let atRightEdge = visibleOriginX >= maxOriginX - 1.5

            switch event.phase {
            case .began:
                lastRatchetHapticTime = 0
                stateMachine.begin(
                    atLeftEdge: atLeftEdge,
                    atRightEdge: atRightEdge,
                    hasHorizontalOverflow: hasHorizontalOverflow,
                    isListView: isListView
                )
                onSwipeFeedbackChanged?(.hidden)

            case .changed:
                let state = stateMachine.update(
                    deltaX: event.scrollingDeltaX,
                    deltaY: event.scrollingDeltaY,
                    atLeftEdge: atLeftEdge,
                    atRightEdge: atRightEdge,
                    canGoBack: canGoBackProvider?() ?? true,
                    canGoForward: canGoForwardProvider?() ?? true
                )
                onSwipeFeedbackChanged?(state)
                if case .tracking = state {
                    let hapticEvent = stateMachine.lastHapticEvent
                    if hapticEvent != .none {
                        performSwipeHaptic(hapticEvent, now: now)
                    }
                    return
                }

            case .ended:
                let endState = stateMachine.end()
                onSwipeFeedbackChanged?(.hidden)
                if case .committed(let dir) = endState, (now - lastCommittedTime) > 0.25 {
                    lastCommittedTime = now
                    // 所有触感反馈已在手指接触触控板的滑动与到达临界点瞬间完成，松手后不再补震
                    if dir == .back {
                        onSwipeRightBack?()
                    } else {
                        onSwipeLeftForward?()
                    }
                    return
                }

            case .cancelled:
                _ = stateMachine.cancel()
                onSwipeFeedbackChanged?(.hidden)

            default:
                break
            }
        }
        super.scrollWheel(with: event)
    }

    private func performSwipeHaptic(_ event: TrackpadSwipeHapticEvent, now: TimeInterval) {
        let strength = hapticStrengthProvider?() ?? .medium
        guard strength != .off else { return }
        let performer = NSHapticFeedbackManager.defaultPerformer

        switch event {
        case .none:
            return
        case .ratchetTick(let intensity):
            // macOS WindowServer / Taptic Engine 硬件消抖窗口约 50ms；采用 55ms 最小脉冲间距，
            // 保证每一格刻度脉冲都能真实传达到线性马达，不再被系统静默丢弃。
            guard (now - lastRatchetHapticTime) >= 0.055 else { return }
            lastRatchetHapticTime = now
            switch strength {
            case .off:
                return
            case .light:
                performer.perform(.alignment, performanceTime: .now)
            case .medium:
                let pattern: NSHapticFeedbackManager.FeedbackPattern = intensity >= 0.55 ? .levelChange : .alignment
                performer.perform(pattern, performanceTime: .now)
            case .strong:
                // 强震动随上弦进度逐级加重：alignment → levelChange → generic 重拨，真正体会“由轻到重”的棘轮紧绷感
                let pattern: NSHapticFeedbackManager.FeedbackPattern
                if intensity >= 0.70 {
                    pattern = .generic
                } else if intensity >= 0.35 {
                    pattern = .levelChange
                } else {
                    pattern = .alignment
                }
                performer.perform(pattern, performanceTime: .now)
            }
        case .armedLock:
            // 到位锁止壁：前序刻度已在 84% 收尾留出 ≥70ms 静默带；
            // 后续脉冲严格间隔 65ms（大于 WindowServer 消抖阈值），让双响重击清晰落到指腹。
            lastRatchetHapticTime = now
            switch strength {
            case .off:
                return
            case .light:
                performer.perform(.generic, performanceTime: .now)
            case .medium:
                performer.perform(.generic, performanceTime: .now)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) {
                    NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                }
            case .strong:
                performer.perform(.generic, performanceTime: .now)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) {
                    NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                }
            }
        case .disarmUnlock:
            lastRatchetHapticTime = now
            let pattern: NSHapticFeedbackManager.FeedbackPattern = (strength == .strong) ? .levelChange : .alignment
            performer.perform(pattern, performanceTime: .now)
        }
    }
}

/// 禁用焦点环与第一响应者抢占、且支持拖拽文件投放到任意父级目录段落地的底部面包屑路径条
@MainActor
private final class PrismPathTextField: NSTextField {
    var onWillBeginEditing: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        onWillBeginEditing?()
        return super.becomeFirstResponder()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        if flags == .command {
            switch chars {
            case "a":
                if NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self) { return true }
            case "c":
                if NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self) { return true }
            case "v":
                if NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self) { return true }
            case "x":
                if NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self) { return true }
            case "z":
                if NSApp.sendAction(Selector(("undo:")), to: nil, from: self) { return true }
            default:
                break
            }
        } else if flags == [.command, .shift], chars == "z" {
            if NSApp.sendAction(Selector(("redo:")), to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
private final class PrismNonFocusingPathControl: NSPathControl {
    var pathPrivacyMode: PathPrivacyMode = .off
    var onDropFiles: (([URL], URL, Bool) -> Void)?
    var onDragHoverStatus: ((String?) -> Void)?
    private var lastHoverStatus: String?

    private func emitHoverStatus(_ text: String?) {
        guard text != lastHoverStatus else { return }
        lastHoverStatus = text
        onDragHoverStatus?(text)
    }

    private let dropHighlightLayer = CALayer()
    private var hoveredTargetURL: URL?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupDragSupport()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupDragSupport()
    }

    private func setupDragSupport() {
        wantsLayer = true
        dropHighlightLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.24).cgColor
        dropHighlightLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
        dropHighlightLayer.borderWidth = 1.2
        dropHighlightLayer.cornerRadius = 5
        dropHighlightLayer.isHidden = true
        layer?.addSublayer(dropHighlightLayer)
        registerForDraggedTypes([.fileURL])
    }

    override var acceptsFirstResponder: Bool { false }
    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    private func extractDraggedURLs(from sender: NSDraggingInfo) -> [URL] {
        DragSessionPayloadCache.shared.entry(for: sender).urls
    }

    private func hoveredComponent(at localPoint: NSPoint) -> (url: URL, rect: NSRect)? {
        guard let pathCell = cell as? NSPathCell else { return nil }
        if let comp = pathCell.pathComponentCell(at: localPoint, withFrame: bounds, in: self), let url = comp.url {
            let rect = pathCell.rect(of: comp, withFrame: bounds, in: self)
            return (url.standardizedFileURL, rect)
        }
        return nil
    }

    private func isCopyOperation(sender: NSDraggingInfo, urls: [URL], destination: URL) -> Bool {
        let mods = NSEvent.modifierFlags
        if mods.contains(.option) { return true }
        if mods.contains(.command) { return false }
        if sender.draggingSourceOperationMask == .copy { return true }
        return !DragSessionPayloadCache.shared.entry(for: sender).isSameVolume(as: destination)
    }

    private func updateDropHighlight(rect: NSRect?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let rect {
            dropHighlightLayer.frame = rect.insetBy(dx: -3, dy: 0)
            dropHighlightLayer.isHidden = false
        } else {
            dropHighlightLayer.isHidden = true
        }
        CATransaction.commit()
    }

    private func evaluateDrag(_ sender: NSDraggingInfo) -> NSDragOperation {
        let local = convert(sender.draggingLocation, from: nil)
        let payload = DragSessionPayloadCache.shared.entry(for: sender)
        let urls = payload.urls
        guard let hit = hoveredComponent(at: local) else {
            hoveredTargetURL = nil
            updateDropHighlight(rect: nil)
            emitHoverStatus(nil)
            return []
        }
        let isCopy = isCopyOperation(sender: sender, urls: urls, destination: hit.url)
        guard payload.canAcceptDrop(into: hit.url, isCopy: isCopy) else {
            hoveredTargetURL = nil
            updateDropHighlight(rect: nil)
            emitHoverStatus(nil)
            return []
        }
        hoveredTargetURL = hit.url
        updateDropHighlight(rect: hit.rect)
        sender.numberOfValidItemsForDrop = urls.count
        let verb = isCopy ? L("复制到", "Copy to") : L("移动到", "Move to")
        let tip = isCopy ? "" : L("（按住 ⌥ 复制）", " (hold ⌥ to copy)")
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let folderLabel = (hit.url.standardizedFileURL.path == homePath)
            ? PathPrivacyFormatter.displayUsername(hit.url.lastPathComponent, mode: pathPrivacyMode)
            : hit.url.lastPathComponent
        emitHoverStatus(L("松开以\(verb)「\(folderLabel)」\(urls.count) 项\(tip)", "Release to \(verb) \"\(folderLabel)\" (\(urls.count) items)\(tip)"))
        return isCopy ? .copy : .move
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        evaluateDrag(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        evaluateDrag(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        hoveredTargetURL = nil
        updateDropHighlight(rect: nil)
        emitHoverStatus(nil)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        hoveredTargetURL != nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let local = convert(sender.draggingLocation, from: nil)
        let payload = DragSessionPayloadCache.shared.entry(for: sender)
        let urls = payload.urls
        let targetURL = hoveredComponent(at: local)?.url ?? hoveredTargetURL
        hoveredTargetURL = nil
        updateDropHighlight(rect: nil)
        emitHoverStatus(nil)
        guard let targetURL else { return false }
        let isCopy = isCopyOperation(sender: sender, urls: urls, destination: targetURL)
        guard payload.canAcceptDrop(into: targetURL, isCopy: isCopy) else { return false }
        DragSessionPayloadCache.shared.clearIfMatches(sender.draggingSequenceNumber)
        onDropFiles?(urls, targetURL, !isCopy)
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        hoveredTargetURL = nil
        updateDropHighlight(rect: nil)
        onDragHoverStatus?(nil)
    }
}

@MainActor
private final class PrismKeyTableView: NSTableView, @preconcurrency NSServicesMenuRequestor {
    var onSpacePressed: (() -> Void)?
    var onReturnPressed: (() -> Void)?
    var onRenamePressed: (() -> Void)?
    var onDeletePressed: (() -> Void)?
    var onPermanentDeletePressed: (() -> Void)?
    var onTypeAheadChar: ((String) -> Void)?
    var onSlashPressed: (() -> Void)?
    var onCmdUp: (() -> Void)?
    var onCmdDown: (() -> Void)?
    var onCmdLeft: (() -> Void)?
    var onCmdRight: (() -> Void)?
    var onArrowLeft: (() -> Void)?
    var onArrowRight: (() -> Void)?
    var onF5CopyToOtherPane: (() -> Void)?
    var onF6MoveToOtherPane: (() -> Void)?
    var onF7NewFolder: (() -> Void)?
    var onF8Trash: (() -> Void)?
    var onContextSelectionChanged: (() -> Void)?
    var onSelectedServiceURLs: (() -> [URL])?
    var onSpacedSecondClickRename: (() -> Void)?
    var isInlineRenaming: (() -> Bool)?
    var onCmdDoubleClickRow: ((Int) -> Void)?

    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? {
        if returnType == nil,
           SystemIntegrationService.supportsServiceSendType(sendType),
           let urls = onSelectedServiceURLs?(), !urls.isEmpty {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let urls = onSelectedServiceURLs?(), !urls.isEmpty else { return false }
        return SystemIntegrationService.writeServiceSelection(urls, to: pboard, types: types)
    }
    /// 最左侧安全留白宽度（点击取消所有选中，按住左键拖拽实现框选）
    var leftGutterWidth: CGFloat = 0
    private var marqueeLayer: CALayer?
    private var renameGate = SpacedClickRenameGate()
    private var pendingRenameWorkItem: DispatchWorkItem?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func cancelPendingRename() {
        pendingRenameWorkItem?.cancel()
        pendingRenameWorkItem = nil
        renameGate.reset()
    }

    override func mouseDown(with event: NSEvent) {
        pendingRenameWorkItem?.cancel()
        pendingRenameWorkItem = nil
        // 若当前已处于内联重命名编辑状态，点击表格任意位置应提交保存（由焦点转移触发 controlTextDidEndEditing），绝不再次触发重命名
        let wasInlineRenaming = (isInlineRenaming?() == true)
        if wasInlineRenaming {
            cancelPendingRename()
            super.mouseDown(with: event)
            return
        }
        let startPt = convert(event.locationInWindow, from: nil)
        let hitRow = row(at: startPt)
        let inLeftGutter = leftGutterWidth > 0 && startPt.x < leftGutterWidth
        if !inLeftGutter && hitRow >= 0 {
            if event.clickCount == 2 && event.modifierFlags.contains(.command) {
                cancelPendingRename()
                selectRowIndexes(IndexSet(integer: hitRow), byExtendingSelection: false)
                onCmdDoubleClickRow?(hitRow)
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            let wasAlreadySingleSelected = (selectedRowIndexes.count == 1 && selectedRowIndexes.contains(hitRow))
            let hasMods = !event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
            let decision = renameGate.evaluateClick(
                targetID: "row-\(hitRow)",
                clickCount: event.clickCount,
                hasModifierKeys: hasMods,
                wasAlreadySingleSelected: wasAlreadySingleSelected,
                isCurrentlyRenaming: wasInlineRenaming,
                now: now,
                doubleClickInterval: NSEvent.doubleClickInterval
            )
            let startScreenPt = NSEvent.mouseLocation
            super.mouseDown(with: event)
            let endScreenPt = NSEvent.mouseLocation
            let didMoveDuringMouseDown = hypot(endScreenPt.x - startScreenPt.x, endScreenPt.y - startScreenPt.y) >= 4.0
            if didMoveDuringMouseDown {
                cancelPendingRename()
                return
            }
            if case .scheduleRename(let delay) = decision {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.pendingRenameWorkItem != nil else { return }
                    self.pendingRenameWorkItem = nil
                    guard self.selectedRowIndexes.count == 1, self.selectedRowIndexes.contains(hitRow) else { return }
                    self.onSpacedSecondClickRename?()
                }
                pendingRenameWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
            return
        }
        cancelPendingRename()

        window?.makeFirstResponder(self)
        if !selectedRowIndexes.isEmpty {
            deselectAll(nil)
            onContextSelectionChanged?()
        }

        guard let win = window else { return }
        wantsLayer = true
        var didDrag = false

        while true {
            guard let nextEvent = win.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(timeIntervalSinceNow: 0.25), inMode: .eventTracking, dequeue: true) else {
                if !NSApp.isActive || (NSEvent.pressedMouseButtons & 1) == 0 { break }
                continue
            }
            if nextEvent.type == .leftMouseUp {
                break
            }
            let curPt = convert(nextEvent.locationInWindow, from: nil)
            let dx = abs(curPt.x - startPt.x)
            let dy = abs(curPt.y - startPt.y)
            if !didDrag && max(dx, dy) >= 4 {
                didDrag = true
                let mLayer = CALayer()
                mLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
                mLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
                mLayer.borderWidth = 1.0
                mLayer.cornerRadius = 2.0
                layer?.addSublayer(mLayer)
                marqueeLayer = mLayer
            }
            if didDrag {
                let selRect = NSRect(
                    x: min(startPt.x, curPt.x),
                    y: min(startPt.y, curPt.y),
                    width: abs(curPt.x - startPt.x),
                    height: abs(curPt.y - startPt.y)
                )
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                marqueeLayer?.frame = selRect
                CATransaction.commit()
                autoscroll(with: nextEvent)

                let range = rows(in: selRect)
                if range.length > 0 {
                    let idxSet = IndexSet(integersIn: range.location ..< (range.location + range.length))
                    selectRowIndexes(idxSet, byExtendingSelection: false)
                } else if !selectedRowIndexes.isEmpty {
                    deselectAll(nil)
                }
                onContextSelectionChanged?()
            }
        }

        marqueeLayer?.removeFromSuperlayer()
        marqueeLayer = nil
        if didDrag {
            onContextSelectionChanged?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        cancelPendingRename()
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        let clicked = row(at: pt)
        if clicked >= 0 {
            if !selectedRowIndexes.contains(clicked) {
                selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
            }
            onContextSelectionChanged?()
        } else {
            if !selectedRowIndexes.isEmpty {
                deselectAll(nil)
            }
            onContextSelectionChanged?()
        }
        return super.menu(for: event)
    }

    override func keyDown(with event: NSEvent) {
        cancelPendingRename()
        let mods = event.modifierFlags.intersection([.shift, .command, .option, .control])
        switch event.keyCode {
        case 49:
            if !event.isARepeat { onSpacePressed?() }
        case 36, 76: onReturnPressed?()
        case 120: onRenamePressed?()
        case 123 where mods == .command: onCmdLeft?()
        case 124 where mods == .command: onCmdRight?()
        case 125 where mods == .command: onCmdDown?()
        case 126 where mods == .command: onCmdUp?()
        case 123 where mods.isEmpty:
            if let onArrowLeft { onArrowLeft() } else { super.keyDown(with: event) }
        case 124 where mods.isEmpty:
            if let onArrowRight { onArrowRight() } else { super.keyDown(with: event) }
        case 51:
            if mods == [.command, .option] { onPermanentDeletePressed?() }
            else if mods == .command { onDeletePressed?() }
            else { super.keyDown(with: event) }
        case 44:
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty { onSlashPressed?() }
            else { super.keyDown(with: event) }
        case 96: onF5CopyToOtherPane?()
        case 97: onF6MoveToOtherPane?()
        case 98: onF7NewFolder?()
        case 100: onF8Trash?()
        default:
            if mods.subtracting(.shift).isEmpty,
               let chars = event.characters,
               chars.count == 1,
               let scalar = chars.unicodeScalars.first,
               CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" || scalar == "." {
                onTypeAheadChar?(chars)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}

/// 支持空格预览、回车打开、F2 重命名、二维方向键（含行首/行尾跨行折返）、⌘+方向键导航、F5-F8、键盘直打定位以及完整框选/Shift多选的网格集合视图
@MainActor
private final class PrismKeyCollectionView: NSCollectionView, @preconcurrency NSServicesMenuRequestor {
    var onSpacePressed: (() -> Void)?
    var onReturnPressed: (() -> Void)?
    var onRenamePressed: (() -> Void)?
    var onDeletePressed: (() -> Void)?
    var onPermanentDeletePressed: (() -> Void)?
    var onTypeAheadChar: ((String) -> Void)?
    var onSlashPressed: (() -> Void)?
    var onCmdUp: (() -> Void)?
    var onCmdDown: (() -> Void)?
    var onCmdLeft: (() -> Void)?
    var onCmdRight: (() -> Void)?
    var onF5CopyToOtherPane: (() -> Void)?
    var onF6MoveToOtherPane: (() -> Void)?
    var onF7NewFolder: (() -> Void)?
    var onF8Trash: (() -> Void)?
    var onArrowPressed: ((UInt16) -> Void)?
    var onContextSelectionChanged: (() -> Void)?
    var onSelectedServiceURLs: (() -> [URL])?
    var onDraggingExited: (() -> Void)?
    var onValidateGridDrop: ((any NSDraggingInfo) -> NSDragOperation)?
    var onPerformGridDrop: ((any NSDraggingInfo) -> Bool)?

    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? {
        if returnType == nil,
           SystemIntegrationService.supportsServiceSendType(sendType),
           let urls = onSelectedServiceURLs?(), !urls.isEmpty {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let urls = onSelectedServiceURLs?(), !urls.isEmpty else { return false }
        return SystemIntegrationService.writeServiceSelection(urls, to: pboard, types: types)
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var usesDirectGridDrop: Bool {
        onValidateGridDrop != nil && onPerformGridDrop != nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if usesDirectGridDrop, let validator = onValidateGridDrop {
            return validator(sender)
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if usesDirectGridDrop, let validator = onValidateGridDrop {
            return validator(sender)
        }
        return super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if usesDirectGridDrop, let validator = onValidateGridDrop {
            return !validator(sender).isEmpty
        }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if usesDirectGridDrop, let performer = onPerformGridDrop {
            return performer(sender)
        }
        return super.performDragOperation(sender)
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        onDraggingExited?()
        if usesDirectGridDrop {
            return
        }
        super.concludeDragOperation(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDraggingExited?()
        if usesDirectGridDrop {
            return
        }
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onDraggingExited?()
        if usesDirectGridDrop {
            return
        }
        super.draggingEnded(sender)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        if let clickedIP = indexPathForItem(at: pt) {
            if !selectionIndexPaths.contains(clickedIP) {
                selectionIndexPaths = [clickedIP]
            }
            onContextSelectionChanged?()
        } else {
            if !selectionIndexPaths.isEmpty {
                selectionIndexPaths = []
            }
            onContextSelectionChanged?()
        }
        return super.menu(for: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.shift, .command, .option, .control])
        switch event.keyCode {
        case 49:
            if !event.isARepeat { onSpacePressed?() }
        case 36, 76: onReturnPressed?()
        case 120: onRenamePressed?()
        case 123, 124, 125, 126:
            if mods == .command {
                switch event.keyCode {
                case 123: onCmdLeft?()
                case 124: onCmdRight?()
                case 125: onCmdDown?()
                case 126: onCmdUp?()
                default: break
                }
            } else if mods.isEmpty, let onArrowPressed {
                onArrowPressed(event.keyCode)
            } else {
                super.keyDown(with: event)
            }
        case 51:
            if mods == [.command, .option] { onPermanentDeletePressed?() }
            else if mods == .command { onDeletePressed?() }
            else { super.keyDown(with: event) }
        case 44:
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty { onSlashPressed?() }
            else { super.keyDown(with: event) }
        case 96: onF5CopyToOtherPane?()
        case 97: onF6MoveToOtherPane?()
        case 98: onF7NewFolder?()
        case 100: onF8Trash?()
        default:
            if mods.subtracting(.shift).isEmpty,
               let chars = event.characters,
               chars.count == 1,
               let scalar = chars.unicodeScalars.first,
               CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" || scalar == "." {
                onTypeAheadChar?(chars)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}

@MainActor
/// 允许在 QuickLook / 媒体预览浮窗持有焦点时首次左键单击直接穿透生效的网格项根视图
private final class PrismFirstMouseView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class PrismGridItem: NSCollectionViewItem {
    private static let fallbackDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()
    static let identifier = NSUserInterfaceItemIdentifier("PrismGridItem")
    private let thumbView = NSImageView()
    private let tagDotsStack = NSStackView()
    private let starBadgeLabel = NSTextField(labelWithString: "")
    private let cleanupBadgeStack = NSStackView()
    private let cleanupBadgeIcon = NSImageView()
    private let cleanupBadgeLabel = NSTextField(labelWithString: "")
    private let gitBadgeLabel = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var subtitleHeightConstraint: NSLayoutConstraint?
    private var subtitleSizeLineIndex: Int? = nil
    private var subtitleLinesSnapshot: [String] = []
    var representedPath: String = ""
    private var activeThumbToken: UUID?
    private var renameGate = SpacedClickRenameGate()
    private var pendingRenameWorkItem: DispatchWorkItem?
    var nameLabelFrameInItemView: NSRect { nameLabel.frame }
    var onDoubleClick: (() -> Void)?
    var onCmdDoubleClick: (() -> Void)?
    var onSpacedSecondClickRename: (() -> Void)?
    var isInlineRenaming: (() -> Bool)?

    override func loadView() {
        let root = PrismFirstMouseView(frame: NSRect(x: 0, y: 0, width: 118, height: 132))
        root.wantsLayer = true
        root.layerContentsRedrawPolicy = .onSetNeedsDisplay
        root.layer?.cornerRadius = 8

        thumbView.translatesAutoresizingMaskIntoConstraints = false
        thumbView.wantsLayer = true
        thumbView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        // 关键修复：NSImageView 默认自动注册图片/文件拖拽接收器，会吞掉图标区域的拖放事件（导致只能拖到下方文字标签区）
        thumbView.unregisterDraggedTypes()
        root.addSubview(thumbView)

        tagDotsStack.orientation = .horizontal
        tagDotsStack.spacing = 3
        tagDotsStack.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        tagDotsStack.translatesAutoresizingMaskIntoConstraints = false
        tagDotsStack.wantsLayer = true
        tagDotsStack.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.52).cgColor
        tagDotsStack.layer?.cornerRadius = 6
        tagDotsStack.isHidden = true
        root.addSubview(tagDotsStack)

        starBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        starBadgeLabel.font = .systemFont(ofSize: 9.5, weight: .bold)
        starBadgeLabel.textColor = .systemYellow
        starBadgeLabel.alignment = .center
        starBadgeLabel.wantsLayer = true
        starBadgeLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        starBadgeLabel.layer?.cornerRadius = 4
        starBadgeLabel.isHidden = true
        root.addSubview(starBadgeLabel)

        // 左下角待清理/定时删除角标胶囊（与左上颜色标签、右上星级、右下 Git 四角对称，不遮挡缩略图主体）
        cleanupBadgeIcon.translatesAutoresizingMaskIntoConstraints = false
        cleanupBadgeIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .bold)
        cleanupBadgeIcon.contentTintColor = .white
        cleanupBadgeIcon.unregisterDraggedTypes()
        cleanupBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        cleanupBadgeLabel.font = .systemFont(ofSize: 9.0, weight: .semibold)
        cleanupBadgeLabel.textColor = .white
        cleanupBadgeLabel.lineBreakMode = .byClipping
        cleanupBadgeStack.orientation = .horizontal
        cleanupBadgeStack.alignment = .centerY
        cleanupBadgeStack.spacing = 2.5
        cleanupBadgeStack.edgeInsets = NSEdgeInsets(top: 1.5, left: 4.5, bottom: 1.5, right: 5.0)
        cleanupBadgeStack.translatesAutoresizingMaskIntoConstraints = false
        cleanupBadgeStack.wantsLayer = true
        cleanupBadgeStack.layer?.cornerRadius = 5.5
        cleanupBadgeStack.layer?.borderWidth = 0.5
        cleanupBadgeStack.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        cleanupBadgeStack.addArrangedSubview(cleanupBadgeIcon)
        cleanupBadgeStack.addArrangedSubview(cleanupBadgeLabel)
        cleanupBadgeStack.isHidden = true
        root.addSubview(cleanupBadgeStack)

        gitBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        gitBadgeLabel.font = .monospacedSystemFont(ofSize: 9.5, weight: .bold)
        gitBadgeLabel.textColor = .white
        gitBadgeLabel.alignment = .center
        gitBadgeLabel.lineBreakMode = .byTruncatingTail
        gitBadgeLabel.wantsLayer = true
        gitBadgeLabel.layer?.cornerRadius = 4
        gitBadgeLabel.isHidden = true
        root.addSubview(gitBadgeLabel)

        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.alignment = .center
        nameLabel.font = .systemFont(ofSize: 11)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 2
        root.addSubview(nameLabel)

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.alignment = .center
        subtitleLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 3
        subtitleLabel.isHidden = true
        root.addSubview(subtitleLabel)

        let subH = subtitleLabel.heightAnchor.constraint(equalToConstant: 0)
        subtitleHeightConstraint = subH

        NSLayoutConstraint.activate([
            thumbView.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            thumbView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            thumbView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            thumbView.bottomAnchor.constraint(equalTo: nameLabel.topAnchor, constant: -4),

            tagDotsStack.topAnchor.constraint(equalTo: thumbView.topAnchor, constant: 2),
            tagDotsStack.leadingAnchor.constraint(equalTo: thumbView.leadingAnchor, constant: 2),

            starBadgeLabel.topAnchor.constraint(equalTo: thumbView.topAnchor, constant: 2),
            starBadgeLabel.trailingAnchor.constraint(equalTo: thumbView.trailingAnchor, constant: -2),

            cleanupBadgeStack.bottomAnchor.constraint(equalTo: thumbView.bottomAnchor, constant: -2),
            cleanupBadgeStack.leadingAnchor.constraint(equalTo: thumbView.leadingAnchor, constant: 2),

            gitBadgeLabel.bottomAnchor.constraint(equalTo: thumbView.bottomAnchor, constant: -2),
            gitBadgeLabel.trailingAnchor.constraint(equalTo: thumbView.trailingAnchor, constant: -2),
            gitBadgeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: thumbView.leadingAnchor, constant: 2),

            nameLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            nameLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            nameLabel.bottomAnchor.constraint(equalTo: subtitleLabel.topAnchor, constant: -2),
            nameLabel.heightAnchor.constraint(equalToConstant: 28),

            subtitleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            subtitleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            subtitleLabel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -4),
            subH
        ])

        self.view = root
    }

    private func cancelPendingRename() {
        pendingRenameWorkItem?.cancel()
        pendingRenameWorkItem = nil
        renameGate.reset()
    }

    override func mouseDown(with event: NSEvent) {
        pendingRenameWorkItem?.cancel()
        pendingRenameWorkItem = nil
        // 若当前已处于内联重命名编辑状态，再次点击项目应提交保存，绝不先退出又重新进入重命名
        let wasInlineRenaming = (isInlineRenaming?() == true)
        if wasInlineRenaming {
            cancelPendingRename()
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 && event.modifierFlags.contains(.command) {
            cancelPendingRename()
            onCmdDoubleClick?()
            return
        }
        let wasAlreadySingleSelected = isSelected && (collectionView?.selectionIndexPaths.count == 1)
        let hasMods = !event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
        let now = ProcessInfo.processInfo.systemUptime
        let decision = renameGate.evaluateClick(
            targetID: representedPath,
            clickCount: event.clickCount,
            hasModifierKeys: hasMods,
            wasAlreadySingleSelected: wasAlreadySingleSelected,
            isCurrentlyRenaming: wasInlineRenaming,
            now: now,
            doubleClickInterval: NSEvent.doubleClickInterval
        )
        let startScreenPt = NSEvent.mouseLocation
        super.mouseDown(with: event)
        let endScreenPt = NSEvent.mouseLocation
        let didMoveDuringMouseDown = hypot(endScreenPt.x - startScreenPt.x, endScreenPt.y - startScreenPt.y) >= 4.0
        if event.clickCount == 2 {
            cancelPendingRename()
            onDoubleClick?()
        } else if didMoveDuringMouseDown {
            cancelPendingRename()
        } else if case .scheduleRename(let delay) = decision {
            let expectedPath = representedPath
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.pendingRenameWorkItem != nil else { return }
                self.pendingRenameWorkItem = nil
                guard self.isSelected, self.representedPath == expectedPath, self.collectionView?.selectionIndexPaths.count == 1 else { return }
                self.onSpacedSecondClickRename?()
            }
            pendingRenameWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelPendingRename()
        ThumbnailCacheDB.shared.cancelThumbnailToken(activeThumbToken)
        activeThumbToken = nil
        representedPath = ""
        isDropTarget = false
        GridDragVisibilityHelper.restoreItemVisibility(self)
        thumbView.image = nil
        nameLabel.stringValue = ""
        subtitleLinesSnapshot = []
        subtitleSizeLineIndex = nil
        onDoubleClick = nil
        onCmdDoubleClick = nil
        onSpacedSecondClickRename = nil
        isInlineRenaming = nil
        for v in tagDotsStack.arrangedSubviews {
            tagDotsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        tagDotsStack.isHidden = true
        starBadgeLabel.isHidden = true
        cleanupBadgeStack.isHidden = true
        cleanupBadgeStack.toolTip = nil
        gitBadgeLabel.isHidden = true
        gitBadgeLabel.stringValue = ""
        subtitleLabel.stringValue = ""
        subtitleLabel.isHidden = true
        subtitleHeightConstraint?.constant = 0
        updateSelectionVisual()
    }

    var isDropTarget: Bool = false {
        didSet {
            if oldValue != isDropTarget { updateSelectionVisual() }
        }
    }

    override var isSelected: Bool {
        didSet {
            if !isSelected { cancelPendingRename() }
            updateSelectionVisual()
        }
    }

    override var highlightState: NSCollectionViewItem.HighlightState {
        didSet { updateSelectionVisual() }
    }

    private func updateSelectionVisual() {
        if isDropTarget || highlightState == .asDropTarget {
            view.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor
            view.layer?.borderWidth = 2.0
            view.layer?.borderColor = NSColor.controlAccentColor.cgColor
            return
        }
        let active = (isSelected && highlightState != .forDeselection) || highlightState == .forSelection
        if active {
            view.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor
            view.layer?.borderWidth = (highlightState == .forSelection) ? 1.5 : 0
            view.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
        } else {
            view.layer?.backgroundColor = NSColor.clear.cgColor
            view.layer?.borderWidth = 0
            view.layer?.borderColor = nil
        }
    }

    private func applyGitBadge(status: GitFileBadge, summary: String?) {
        // 子 Git 仓库外层同时显示分支与脏变更标识（例如 ⎇ main · M），一眼识别未提交项目
        if let summary, !summary.isEmpty, status != .clean && status != .ignored {
            let stripped = summary
                .replacingOccurrences(of: " · M", with: "")
                .replacingOccurrences(of: " · !", with: "")
            let cleanBranch = stripped.hasPrefix("⎇") ? stripped : "⎇ \(stripped)"
            let shortBranch = cleanBranch.count > 10 ? String(cleanBranch.prefix(9)) + "…" : cleanBranch
            let tag = (status == .conflict) ? "!" : "M"
            gitBadgeLabel.stringValue = " \(shortBranch) · \(tag) "
            gitBadgeLabel.layer?.backgroundColor = (status == .conflict
                ? NSColor.systemRed.withAlphaComponent(0.95)
                : NSColor.systemOrange.withAlphaComponent(0.92)).cgColor
            gitBadgeLabel.isHidden = false
            return
        }
        switch status {
        case .modified:
            gitBadgeLabel.stringValue = " M "
            gitBadgeLabel.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.90).cgColor
            gitBadgeLabel.isHidden = false
        case .added:
            gitBadgeLabel.stringValue = " A "
            gitBadgeLabel.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.90).cgColor
            gitBadgeLabel.isHidden = false
        case .untracked:
            gitBadgeLabel.stringValue = " ? "
            gitBadgeLabel.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.85).cgColor
            gitBadgeLabel.isHidden = false
        case .deleted:
            gitBadgeLabel.stringValue = " D "
            gitBadgeLabel.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.90).cgColor
            gitBadgeLabel.isHidden = false
        case .conflict:
            gitBadgeLabel.stringValue = " ! "
            gitBadgeLabel.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.95).cgColor
            gitBadgeLabel.isHidden = false
        case .renamed:
            gitBadgeLabel.stringValue = " R "
            gitBadgeLabel.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.90).cgColor
            gitBadgeLabel.isHidden = false
        case .clean, .ignored:
            if let summary, !summary.isEmpty {
                let cleanLabel = summary.hasPrefix("⎇") ? summary : "⎇ \(summary)"
                let shortLabel = cleanLabel.count > 12 ? String(cleanLabel.prefix(11)) + "…" : cleanLabel
                gitBadgeLabel.stringValue = " \(shortLabel) "
                gitBadgeLabel.layer?.backgroundColor = NSColor.systemTeal.withAlphaComponent(0.88).cgColor
                gitBadgeLabel.isHidden = false
            } else {
                gitBadgeLabel.isHidden = true
            }
        }
    }

    func updateGitBadgeIfMatching(path: String, status: GitFileBadge, summary: String?) {
        guard representedPath == path else { return }
        applyGitBadge(status: status, summary: summary)
    }

    private func applyCleanupBadge(for url: URL, isArchiveEntry: Bool) {
        guard !isArchiveEntry, let mark = JunkCleanerService.shared.isMarked(url: url) else {
            cleanupBadgeStack.isHidden = true
            cleanupBadgeStack.toolTip = nil
            return
        }
        let info = mark.badgeDisplay()
        cleanupBadgeIcon.image = NSImage(systemSymbolName: info.symbolName, accessibilityDescription: nil)
        cleanupBadgeLabel.stringValue = info.shortText
        cleanupBadgeStack.toolTip = info.tooltip
        let bg: NSColor
        if mark.dueDate == nil {
            bg = NSColor.systemRed.withAlphaComponent(0.88)
        } else if info.isUrgent {
            bg = NSColor.systemRed.withAlphaComponent(0.92)
        } else {
            bg = NSColor.systemOrange.withAlphaComponent(0.88)
        }
        cleanupBadgeStack.layer?.backgroundColor = bg.cgColor
        cleanupBadgeStack.isHidden = false
    }

    func refreshCleanupBadge() {
        guard !representedPath.isEmpty else { return }
        applyCleanupBadge(for: URL(fileURLWithPath: representedPath), isArchiveEntry: false)
    }

    func configure(
        with item: FileItem,
        archiveThumbnail: NSImage? = nil,
        archiveIcon: NSImage? = nil,
        showFolderThumbnails: Bool = true,
        gridSubtitleFields: [String] = [],
        dateFormatter: DateFormatter? = nil,
        showcasePrivacyMode: Bool = false
    ) {
        ThumbnailCacheDB.shared.cancelThumbnailToken(activeThumbToken)
        activeThumbToken = nil
        let targetPath = item.url.path
        let isSameRepresentedItem = (representedPath == targetPath && thumbView.image != nil)
        representedPath = targetPath
        if showcasePrivacyMode {
            PrismRedactedPillHelper.apply(to: nameLabel, seed: item.name, active: true, minWidth: 46, maxWidth: 112, centered: true)
        } else {
            PrismRedactedPillHelper.clear(from: nameLabel)
            nameLabel.textColor = .labelColor
            nameLabel.stringValue = item.name
        }
        updateSelectionVisual()

        // 网格视图左上角渲染真实彩色标签圆点（最多 4 个）
        for v in tagDotsStack.arrangedSubviews {
            tagDotsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let visibleTags = Array(FileMetadataTagService.deduplicatedTagNames(item.finderTags).prefix(4))
        if visibleTags.isEmpty {
            tagDotsStack.isHidden = true
        } else {
            for tagName in visibleTags {
                let dot = NSView()
                dot.translatesAutoresizingMaskIntoConstraints = false
                dot.wantsLayer = true
                dot.layer?.cornerRadius = 4
                dot.layer?.backgroundColor = CustomTagStore.shared.color(forTagName: tagName).cgColor
                NSLayoutConstraint.activate([
                    dot.widthAnchor.constraint(equalToConstant: 8),
                    dot.heightAnchor.constraint(equalToConstant: 8)
                ])
                tagDotsStack.addArrangedSubview(dot)
            }
            tagDotsStack.isHidden = false
            tagDotsStack.needsLayout = true
            view.needsLayout = true
        }

        if item.starRating > 0 {
            starBadgeLabel.stringValue = " \(FileRatingStore.starsString(for: item.starRating)) "
            starBadgeLabel.isHidden = false
        } else {
            starBadgeLabel.isHidden = true
        }
        applyCleanupBadge(for: item.url, isArchiveEntry: item.archivePath != nil)
        applyGitBadge(status: item.gitStatus, summary: item.gitSummary)

        if let arch = archiveThumbnail {
            thumbView.image = arch
        } else if let archIcon = archiveIcon {
            thumbView.image = archIcon
        } else if !item.isDirectory && item.archivePath == nil {
            // L1 内存命中直出，零磁盘 I/O 与零二次图层重绘；未命中时若已是同一条目则保留当前缩略图避免闪白
            if !item.isSymlink, let l1 = ThumbnailCacheDB.shared.cachedMemoryThumbnail(for: item.url, knownMtime: item.modificationDate, knownSize: item.size) {
                thumbView.image = l1
            } else {
                if !isSameRepresentedItem {
                    thumbView.image = ThumbnailCacheDB.shared.fileIconFast(for: item.url, isDirectory: item.isDirectory, isPackage: item.isPackage, isSymlink: item.isSymlink)
                }
                activeThumbToken = ThumbnailCacheDB.shared.requestThumbnailAsync(
                    for: item.url,
                    knownMtime: item.modificationDate,
                    knownSize: item.size,
                    isSymlink: item.isSymlink,
                    size: CGSize(width: 220, height: 200)
                ) { [weak self] img in
                    guard let self, self.representedPath == targetPath else { return }
                    self.thumbView.image = img
                }
            }
        } else {
            if !isSameRepresentedItem {
                thumbView.image = ThumbnailCacheDB.shared.fileIconFast(for: item.url, isDirectory: item.isDirectory, isPackage: item.isPackage, isSymlink: item.isSymlink)
            }
            if item.isDirectory && !item.isPackage && item.archivePath == nil && showFolderThumbnails {
                ThumbnailCacheDB.shared.requestFolderCollageThumbnail(for: item.url, size: CGSize(width: 220, height: 196)) { [weak self] img in
                    guard let self, self.representedPath == targetPath, let img else { return }
                    self.thumbView.image = img
                }
            }
        }

        // 网格图标下方自定义元信息行
        let fields = Array(gridSubtitleFields.prefix(3))
        if fields.isEmpty {
            subtitleLabel.stringValue = ""
            subtitleLabel.isHidden = true
            subtitleHeightConstraint?.constant = 0
        } else {
            let df = dateFormatter ?? Self.fallbackDateFormatter
            var lines: [String] = []
            var needsAsyncFolderCount = false
            var countLineIndex: Int? = nil
            subtitleSizeLineIndex = nil
            for f in fields {
                switch f {
                case "sizeOrCount":
                    if item.isDirectory && !item.isPackage && item.archivePath == nil {
                        if let cached = FolderChildCountCache.shared.cachedCount(for: targetPath) {
                            lines.append(L("\(cached) 项", "\(cached) items"))
                        } else {
                            countLineIndex = lines.count
                            lines.append("…")
                            needsAsyncFolderCount = true
                        }
                    } else if item.isPackage && !item.isSymlink && item.archivePath == nil && item.size <= 0 {
                        subtitleSizeLineIndex = lines.count
                        lines.append("…")
                    } else {
                        subtitleSizeLineIndex = lines.count
                        lines.append(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    }
                case "modifiedDate":
                    if let d = item.modificationDate { lines.append(df.string(from: d)) }
                case "createdDate":
                    if let d = item.creationDate { lines.append(df.string(from: d)) }
                case "dimensions":
                    if let dim = item.mediaMetadata?.dimensionsText, !dim.isEmpty {
                        lines.append(dim)
                    }
                case "rating":
                    if item.starRating > 0 {
                        lines.append(FileRatingStore.starsString(for: item.starRating))
                    }
                default:
                    break
                }
            }
            subtitleLinesSnapshot = lines
            if lines.isEmpty {
                subtitleLabel.stringValue = ""
                subtitleLabel.isHidden = true
                subtitleHeightConstraint?.constant = 0
            } else {
                subtitleLabel.stringValue = lines.joined(separator: "\n")
                subtitleLabel.isHidden = false
                subtitleHeightConstraint?.constant = CGFloat(lines.count) * 13.0
                if needsAsyncFolderCount, let idx = countLineIndex {
                    let folderURL = item.url
                    let snapshotLines = lines
                    Task { @MainActor [weak self] in
                        let cnt = await Task.detached(priority: .utility) {
                            FolderChildCountCache.shared.computeCount(for: folderURL)
                        }.value
                        guard let self, self.representedPath == targetPath else { return }
                        var updated = snapshotLines
                        if idx < updated.count {
                            updated[idx] = L("\(cnt) 项", "\(cnt) items")
                            self.subtitleLinesSnapshot = updated
                            self.subtitleLabel.stringValue = updated.joined(separator: "\n")
                        }
                    }
                }
            }
        }
    }

    func updateSizeIfMatching(path: String, size: Int64) {
        guard representedPath == path, let idx = subtitleSizeLineIndex, idx < subtitleLinesSnapshot.count else { return }
        subtitleLinesSnapshot[idx] = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        subtitleLabel.stringValue = subtitleLinesSnapshot.joined(separator: "\n")
    }

    func updateThumbnailIfMatching(path: String, image: NSImage) {
        guard representedPath == path else { return }
        thumbView.image = image
    }
}

/// 支持右键弹出自定义菜单的工具栏按钮
@MainActor
private final class PrismRightClickButton: NSButton {
    var onRightClick: ((NSButton) -> Void)?

    override func rightMouseDown(with event: NSEvent) {
        if let onRightClick {
            onRightClick(self)
        } else {
            super.rightMouseDown(with: event)
        }
    }
}

/// 支持左键单击导航、长按（0.35s）及右键弹出历史/上级目录跳转菜单的导航按钮
@MainActor
private final class PrismNavHistoryButton: NSButton {
    var onShowMenu: ((NSButton) -> Void)?

    override func rightMouseDown(with event: NSEvent) {
        guard isEnabled, let onShowMenu else {
            super.rightMouseDown(with: event)
            return
        }
        onShowMenu(self)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        guard let onShowMenu else {
            super.mouseDown(with: event)
            return
        }
        highlight(true)
        let deadline = Date().addingTimeInterval(0.35)
        var triggeredMenu = false
        while true {
            if deadline.timeIntervalSinceNow <= 0 {
                triggeredMenu = true
                break
            }
            guard let next = window?.nextEvent(
                matching: [.leftMouseUp, .leftMouseDragged],
                until: deadline,
                inMode: .eventTracking,
                dequeue: true
            ) else {
                triggeredMenu = true
                break
            }
            if next.type == .leftMouseUp {
                let pt = convert(next.locationInWindow, from: nil)
                highlight(false)
                if bounds.contains(pt) {
                    sendAction(action, to: target)
                }
                return
            } else if next.type == .leftMouseDragged {
                let pt = convert(next.locationInWindow, from: nil)
                highlight(bounds.contains(pt))
            }
        }
        highlight(false)
        if triggeredMenu {
            onShowMenu(self)
        }
    }
}

/// 网格分组标题行：无灰底块，左侧类别名称区单击全选/⌘ 多选，中间横线与右侧收起/展开组成一体化交互按钮
@MainActor
private final class PrismGridSectionHeader: NSView, NSCollectionViewElement {
    static let identifier = NSUserInterfaceItemIdentifier("PrismGridSectionHeader")

    private enum HoverZone {
        case none
        case select
        case collapse
    }

    private let selectPillView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")

    private let collapseZoneView = NSView()
    private let dividerLine = NSView()
    private let togglePillView = NSView()
    private let toggleLabel = NSTextField(labelWithString: "")

    private var onToggleExpand: (() -> Void)?
    private var onSelectSection: ((Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?
    private var hoverZone: HoverZone = .none
    private var canToggleCollapseState = false

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        selectPillView.wantsLayer = true
        selectPillView.layer?.cornerRadius = 6
        addSubview(selectPillView)

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        selectPillView.addSubview(titleLabel)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.textColor = .tertiaryLabelColor
        selectPillView.addSubview(countLabel)

        collapseZoneView.wantsLayer = true
        addSubview(collapseZoneView)

        dividerLine.wantsLayer = true
        collapseZoneView.addSubview(dividerLine)

        togglePillView.wantsLayer = true
        togglePillView.layer?.cornerRadius = 5
        collapseZoneView.addSubview(togglePillView)

        toggleLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        toggleLabel.textColor = .controlAccentColor
        togglePillView.addSubview(toggleLabel)

        applyHoverAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        repositionSubviews()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onToggleExpand = nil
        onSelectSection = nil
        hoverZone = .none
        canToggleCollapseState = false
        titleLabel.stringValue = ""
        countLabel.stringValue = ""
        toggleLabel.stringValue = ""
        togglePillView.isHidden = true
        selectPillView.toolTip = nil
        collapseZoneView.toolTip = nil
        toolTip = nil
        applyHoverAppearance()
    }

    private func repositionSubviews() {
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        titleLabel.sizeToFit()
        countLabel.sizeToFit()

        let titleSize = titleLabel.frame.size
        let countSize = countLabel.frame.size
        let pillH: CGFloat = min(22, h)
        let pillY = floor((h - pillH) / 2)
        let reservedRight: CGFloat = canToggleCollapseState ? 90 : 20
        let maxSelectW = max(60, w - 28 - 14 - reservedRight)
        let desiredSelectW = 6 + titleSize.width + 5 + countSize.width + 6
        let selectW = min(desiredSelectW, maxSelectW)
        let clampedTitleW = max(20, selectW - 12 - 5 - countSize.width)

        // 左侧留白与网格卡片左缘（sectionInset.left = 34）对齐：28 + 6 = 34
        selectPillView.frame = NSRect(x: 28, y: pillY, width: selectW, height: pillH)
        titleLabel.frame = NSRect(
            x: 6,
            y: floor((pillH - titleSize.height) / 2),
            width: clampedTitleW,
            height: titleSize.height
        )
        countLabel.frame = NSRect(
            x: 6 + clampedTitleW + 5,
            y: floor((pillH - countSize.height) / 2),
            width: countSize.width,
            height: countSize.height
        )

        let czX = selectPillView.frame.maxX + 6
        let czW = max(0, w - 14 - czX)
        collapseZoneView.frame = NSRect(x: czX, y: 0, width: czW, height: h)

        let lineY = floor(h / 2)
        if canToggleCollapseState && !togglePillView.isHidden {
            toggleLabel.sizeToFit()
            let toggleSize = toggleLabel.frame.size
            let togglePillW = toggleSize.width + 12
            let togglePillH: CGFloat = min(20, h)
            let togglePillY = floor((h - togglePillH) / 2)
            let togglePillX = max(0, czW - togglePillW)

            togglePillView.frame = NSRect(x: togglePillX, y: togglePillY, width: togglePillW, height: togglePillH)
            toggleLabel.frame = NSRect(
                x: 6,
                y: floor((togglePillH - toggleSize.height) / 2),
                width: toggleSize.width,
                height: toggleSize.height
            )

            let lineW = max(0, togglePillX - 8 - 4)
            dividerLine.frame = NSRect(x: 4, y: lineY, width: lineW, height: 1)
        } else {
            let lineW = max(0, czW - 4)
            dividerLine.frame = NSRect(x: 4, y: lineY, width: lineW, height: 1)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyHoverAppearance()
    }

    private func applyHoverAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch hoverZone {
            case .select:
                selectPillView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
                titleLabel.textColor = .controlAccentColor
                countLabel.textColor = .controlAccentColor.withAlphaComponent(0.85)
                dividerLine.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.75).cgColor
                togglePillView.layer?.backgroundColor = NSColor.clear.cgColor
                toggleLabel.textColor = .controlAccentColor
            case .collapse:
                selectPillView.layer?.backgroundColor = NSColor.clear.cgColor
                titleLabel.textColor = .secondaryLabelColor
                countLabel.textColor = .tertiaryLabelColor
                dividerLine.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.65).cgColor
                togglePillView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
                toggleLabel.textColor = .controlAccentColor
            case .none:
                selectPillView.layer?.backgroundColor = NSColor.clear.cgColor
                titleLabel.textColor = .secondaryLabelColor
                countLabel.textColor = .tertiaryLabelColor
                dividerLine.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.75).cgColor
                togglePillView.layer?.backgroundColor = NSColor.clear.cgColor
                toggleLabel.textColor = .controlAccentColor
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func hitZone(at pt: NSPoint) -> HoverZone {
        guard bounds.contains(pt) else { return .none }
        if selectPillView.frame.contains(pt) {
            return .select
        }
        if canToggleCollapseState && collapseZoneView.frame.contains(pt) {
            return .collapse
        }
        return .none
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let nextZone = hitZone(at: pt)
        if nextZone != hoverZone {
            hoverZone = nextZone
            applyHoverAppearance()
            if nextZone == .none {
                NSCursor.arrow.set()
            } else {
                NSCursor.pointingHand.set()
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoverZone != .none {
            hoverZone = .none
            applyHoverAppearance()
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        switch hitZone(at: pt) {
        case .select:
            let isAdditive = event.modifierFlags.contains(.command)
            onSelectSection?(isAdditive)
        case .collapse:
            onToggleExpand?()
        case .none:
            super.mouseDown(with: event)
        }
    }

    func configure(
        title: String,
        totalCount: Int,
        visibleCount: Int,
        isExpanded: Bool,
        canToggleCollapse: Bool,
        onToggleExpand: @escaping () -> Void,
        onSelectSection: ((Bool) -> Void)? = nil
    ) {
        titleLabel.stringValue = title
        if canToggleCollapse && !isExpanded {
            countLabel.stringValue = "(\(visibleCount) / \(totalCount))"
        } else {
            countLabel.stringValue = "(\(totalCount))"
        }
        self.canToggleCollapseState = canToggleCollapse
        self.onToggleExpand = onToggleExpand
        self.onSelectSection = onSelectSection
        self.hoverZone = .none
        self.toolTip = nil

        selectPillView.toolTip = L(
            "点击全选「\(title)」全部 \(totalCount) 项；按住 ⌘ 点击可多选多个类别",
            "Click to select all \(totalCount) items in \"\(title)\"; ⌘-click to multi-select categories"
        )

        if canToggleCollapse {
            togglePillView.isHidden = false
            toggleLabel.stringValue = isExpanded ? L("收起", "Collapse") : L("显示全部 (\(totalCount))", "Show All (\(totalCount))")
            collapseZoneView.toolTip = isExpanded
                ? L("点击收起「\(title)」", "Click to collapse \"\(title)\"")
                : L("点击展开「\(title)」全部 \(totalCount) 项", "Click to show all \(totalCount) items in \"\(title)\"")
        } else {
            togglePillView.isHidden = true
            toggleLabel.stringValue = ""
            collapseZoneView.toolTip = nil
        }

        applyHoverAppearance()
        repositionSubviews()
    }
}

private struct PrismArchivePromisePayload: Sendable {
    let archiveURL: URL
    let innerPath: String
    let fileName: String
    let sharedExtractRoot: URL?
}

/// 支持从压缩包虚拟目录直接将单个文件拖出到桌面、任意目录或其他应用（基于原生 NSFilePromiseProvider 按需解压）
private final class PrismArchiveFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private let workQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.nickel9740.prism.archivePromiseQueue"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInitiated
        return q
    }()

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        if let payload = filePromiseProvider.userInfo as? PrismArchivePromisePayload {
            return payload.fileName
        }
        return "extracted_file"
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        workQueue
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let payload = filePromiseProvider.userInfo as? PrismArchivePromisePayload else {
            completionHandler(NSError(domain: "com.nickel9740.prism", code: -1, userInfo: [NSLocalizedDescriptionKey: L("无效的压缩包拖拽载荷", "Invalid archive drag payload")]))
            return
        }
        let fm = FileManager.default
        let sourceURL: URL?
        var tempRootToClean: URL? = nil
        let pwd = ArchivePasswordStore.shared.password(for: payload.archiveURL)

        if let shared = payload.sharedExtractRoot {
            if let direct = ArchiveService.validatedContainedURL(base: shared, relativePath: payload.innerPath),
               fm.fileExists(atPath: direct.path) {
                sourceURL = direct
            } else {
                sourceURL = ArchiveService.extractEntryForReader(archiveURL: payload.archiveURL, innerPath: payload.innerPath, cacheRoot: shared, password: pwd)
            }
        } else {
            let tmp = fm.temporaryDirectory.appendingPathComponent("PrismPromise_\(UUID().uuidString)", isDirectory: true)
            tempRootToClean = tmp
            sourceURL = ArchiveService.extractEntryForReader(archiveURL: payload.archiveURL, innerPath: payload.innerPath, cacheRoot: tmp, password: pwd)
        }

        defer {
            if let tmp = tempRootToClean {
                try? fm.removeItem(at: tmp)
            }
        }

        guard let extracted = sourceURL, fm.fileExists(atPath: extracted.path) else {
            completionHandler(NSError(domain: "com.nickel9740.prism", code: -2, userInfo: [NSLocalizedDescriptionKey: L("无法从压缩包提取文件：\(payload.fileName)", "Failed to extract file from archive: \(payload.fileName)")]))
            return
        }

        do {
            let tempDest = url.deletingLastPathComponent().appendingPathComponent(".prism_extract_\(UUID().uuidString)")
            try fm.copyItem(at: extracted, to: tempDest)
            if fm.fileExists(atPath: url.path) {
                do {
                    _ = try fm.replaceItemAt(url, withItemAt: tempDest)
                } catch {
                    try? fm.removeItem(at: tempDest)
                    throw error
                }
            } else {
                do {
                    try fm.moveItem(at: tempDest, to: url)
                } catch {
                    try? fm.removeItem(at: tempDest)
                    throw error
                }
            }
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}

/// 分栏右侧固定画框内的等比自适应居中预览视图（纯 CALayer 渲染，零隐式动画、零拉伸、零闪烁）
/// 横图自动水平贴合（Fit Horizontally），竖图自动垂直贴合（Fit Vertically），图标回退居中限制在 96×96 以免模糊放大
private final class PrismAspectFitPreviewView: NSView {
    private let imageLayer = CALayer()
    private var isIconFallback: Bool = true
    public private(set) var hasImage: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayer()
    }

    private func setupLayer() {
        wantsLayer = true
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.masksToBounds = true
        imageLayer.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull()
        ]
        layer?.addSublayer(imageLayer)
    }

    public func setImage(_ image: NSImage?, isIconFallback: Bool) {
        self.isIconFallback = isIconFallback
        self.hasImage = (image != nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image {
            var proposedRect = CGRect(origin: .zero, size: image.size)
            if let cg = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
                imageLayer.contents = cg
            } else {
                imageLayer.contents = image
            }
            imageLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        } else {
            imageLayer.contents = nil
        }
        layoutImageLayer()
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutImageLayer()
        CATransaction.commit()
    }

    private func layoutImageLayer() {
        let insetBounds = bounds.insetBy(dx: 14, dy: 14)
        guard insetBounds.width > 4, insetBounds.height > 4 else {
            imageLayer.frame = .zero
            return
        }
        if isIconFallback {
            let side = min(96, min(insetBounds.width, insetBounds.height))
            imageLayer.frame = CGRect(
                x: bounds.midX - side / 2.0,
                y: bounds.midY - side / 2.0,
                width: side,
                height: side
            )
        } else {
            imageLayer.frame = insetBounds
        }
    }
}

/// 多列级联分栏（Miller Columns）中的单个祖先目录列视图
@MainActor
private final class PrismMillerAncestorTableView: NSTableView {
    var onArrowLeft: (() -> Void)?
    var onArrowRight: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.shift, .command, .option, .control])
        if mods.isEmpty {
            if event.keyCode == 123, let onArrowLeft { onArrowLeft(); return }
            if event.keyCode == 124, let onArrowRight { onArrowRight(); return }
        }
        super.keyDown(with: event)
    }
}

private final class PrismMillerAncestorColumnView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let directoryURL: URL
    private var selectedChildPath: String
    private var items: [FileItem] = []
    private let scrollView = NSScrollView()
    private let tableView = PrismMillerAncestorTableView()
    private let rightSeparator = NSBox()
    public var onSelectItem: ((FileItem) -> Void)?
    public var onArrowLeft: (() -> Void)?
    public var onArrowRight: (() -> Void)?
    public var showcasePrivacyMode: Bool = false {
        didSet {
            guard oldValue != showcasePrivacyMode else { return }
            tableView.reloadData()
        }
    }

    init(directoryURL: URL, selectedChildPath: String) {
        self.directoryURL = directoryURL
        self.selectedChildPath = selectedChildPath
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("miller_col"))
        col.width = 198
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowHeight = 25
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.onArrowLeft = { [weak self] in self?.onArrowLeft?() }
        tableView.onArrowRight = { [weak self] in self?.onArrowRight?() }
        scrollView.documentView = tableView

        rightSeparator.translatesAutoresizingMaskIntoConstraints = false
        rightSeparator.boxType = .separator

        addSubview(scrollView)
        addSubview(rightSeparator)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: rightSeparator.leadingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            rightSeparator.topAnchor.constraint(equalTo: topAnchor),
            rightSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightSeparator.bottomAnchor.constraint(equalTo: bottomAnchor),
            rightSeparator.widthAnchor.constraint(equalToConstant: 1)
        ])
    }

    func update(items: [FileItem], selectedChildPath: String) {
        self.items = items
        self.selectedChildPath = selectedChildPath
        tableView.reloadData()
        if let idx = items.firstIndex(where: { $0.url.standardizedFileURL.path == selectedChildPath }) {
            tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            tableView.scrollRowToVisible(idx)
        }
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard row >= 0, row < items.count else { return }
        onSelectItem?(items[row])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count else { return nil }
        let item = items[row]
        let cellID = NSUserInterfaceItemIdentifier("MillerAncestorCell")
        let cell = (tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView) ?? {
            let c = NSTableCellView()
            c.identifier = cellID
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.unregisterDraggedTypes()
            iv.imageScaling = .scaleProportionallyUpOrDown
            let tf = NSTextField(labelWithString: "")
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.lineBreakMode = .byTruncatingMiddle
            tf.font = .systemFont(ofSize: 12.5)
            let chev = NSImageView()
            chev.translatesAutoresizingMaskIntoConstraints = false
            chev.tag = 77
            chev.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
            chev.contentTintColor = .tertiaryLabelColor
            c.addSubview(iv)
            c.addSubview(tf)
            c.addSubview(chev)
            c.imageView = iv
            c.textField = tf
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 6),
                iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: chev.leadingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                chev.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -6),
                chev.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                chev.widthAnchor.constraint(equalToConstant: 10),
                chev.heightAnchor.constraint(equalToConstant: 10)
            ])
            return c
        }()
        if let tf = cell.textField {
            if showcasePrivacyMode {
                PrismRedactedPillHelper.apply(to: tf, seed: item.name, active: true, minWidth: 44, maxWidth: 128)
            } else {
                PrismRedactedPillHelper.clear(from: tf)
                tf.textColor = .labelColor
                tf.stringValue = item.name
            }
        }
        cell.imageView?.image = ThumbnailCacheDB.shared.fileIcon(for: item.url)
        (cell.viewWithTag(77) as? NSImageView)?.isHidden = !(item.isDirectory && !item.isPackage)
        return cell
    }
}

/// 支持在模态弹窗（NSAlert）及原地内联编辑框中稳定响应 ⌘A / ⌘C / ⌘V / ⌘X / ⌘Z / ⇧⌘Z 的专用文本框
private final class PrismEditableTextField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        if flags == .command {
            switch chars {
            case "a":
                if NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self) { return true }
            case "c":
                if NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self) { return true }
            case "v":
                if NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self) { return true }
            case "x":
                if NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self) { return true }
            case "z":
                if NSApp.sendAction(Selector(("undo:")), to: nil, from: self) { return true }
            default:
                break
            }
        } else if flags == [.command, .shift], chars == "z" {
            if NSApp.sendAction(Selector(("redo:")), to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 支持点击或右键放大镜图标弹出「当前目录 / 智能全局」持久切换菜单的工具栏搜索框
private final class PrismInlineSearchField: NSSearchField {
    var onRightClickScopeMenu: (() -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        if let scopeMenu = onRightClickScopeMenu?() {
            return scopeMenu
        }
        return super.menu(for: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let scopeMenu = onRightClickScopeMenu?() {
            NSMenu.popUpContextMenu(scopeMenu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }
}

