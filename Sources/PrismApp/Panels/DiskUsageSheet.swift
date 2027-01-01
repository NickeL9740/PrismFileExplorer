import Foundation
import AppKit
import ImageIO
import Quartz
import PrismCore

/// 支持原生 QuickLook（空格）与快捷键分拣的智能去重专用窗口
@MainActor
private final class DiskUsageStudioWindow: NSWindow {
    weak var studioController: DiskUsageSheet?

    override func keyDown(with event: NSEvent) {
        if let ctrl = studioController, ctrl.handleStudioKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        return studioController?.acceptsStudioPreviewPanel() ?? false
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        studioController?.beginStudioPreviewPanel(panel)
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        studioController?.endStudioPreviewPanel(panel)
    }
}

/// NSOutlineView 节点引用包装（FastScanNode 为值类型，使用稳定对象身份支持目录树展开/折叠）
@MainActor
private final class UsageOutlineNodeBox {
    let node: FastScanNode
    weak var parent: UsageOutlineNodeBox?
    var children: [UsageOutlineNodeBox]?
    init(node: FastScanNode, parent: UsageOutlineNodeBox?) {
        self.node = node
        self.parent = parent
    }
}

/// WizTree 风格占比进度条单元格
@MainActor
private final class UsageShareBarCellView: NSView {
    private let barLayer = CALayer()
    private let trackLayer = CALayer()
    private let label = NSTextField(labelWithString: "")
    private var fraction: CGFloat = 0

    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        trackLayer.cornerRadius = 3
        layer?.addSublayer(trackLayer)
        barLayer.cornerRadius = 3
        layer?.addSublayer(barLayer)

        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.alignment = .right
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(equalToConstant: 44)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(percent: Double, rgb: (r: Double, g: Double, b: Double)) {
        fraction = CGFloat(max(0, min(1, percent / 100.0)))
        barLayer.backgroundColor = NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.85).cgColor
        label.stringValue = String(format: "%.1f%%", percent)
        needsLayout = true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.trackLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let trackW = max(12, bounds.width - 54)
        let trackH: CGFloat = 7
        let trackY = (bounds.height - trackH) / 2.0
        trackLayer.frame = CGRect(x: 4, y: trackY, width: trackW, height: trackH)
        barLayer.frame = CGRect(x: 4, y: trackY, width: max(fraction > 0 ? 2 : 0, trackW * fraction), height: trackH)
    }
}

/// 文件类型侧栏彩色圆点 + 扩展名单元格
@MainActor
private final class UsageExtDotCellView: NSView {
    private let dotView = NSView()
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4
        dotView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dotView)

        label.font = .monospacedSystemFont(ofSize: 11.5, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 8),
            dotView.heightAnchor.constraint(equalToConstant: 8),
            label.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(ext: String, rgb: (r: Double, g: Double, b: Double), isHighlighted: Bool) {
        dotView.layer?.backgroundColor = NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0).cgColor
        label.stringValue = ext
        label.textColor = isHighlighted ? .controlAccentColor : .labelColor
    }
}

/// 磁盘占用空间分析 + Apple Silicon 智能去重中心（精确 / 相似图片 ANE / 重复文件夹 / 相似视频 Metal SSIM / 相似音频）
@MainActor
public final class DiskUsageSheet: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate, NSSplitViewDelegate, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private final class WeakSheetBox {
        weak var sheet: DiskUsageSheet?
        init(_ sheet: DiskUsageSheet) { self.sheet = sheet }
    }
    private static var taskRegistry: [String: WeakSheetBox] = [:]

    public static func activeSheet(forTaskID id: String) -> DiskUsageSheet? {
        taskRegistry = taskRegistry.filter { $0.value.sheet != nil }
        return taskRegistry[id]?.sheet
    }

    public var onWindowClosed: ((DiskUsageSheet) -> Void)?
    public var onRevealInPrism: ((URL) -> Void)? {
        didSet { radarView.onRevealInPrism = onRevealInPrism }
    }
    private let initialRootURL: URL
    private var usageRootURL: URL
    private var scanRoots: [URL]
    private var excludedRoots: [URL] = DiskUsageSheet.loadExcludedRoots()
    private var lastClickedCheckboxRow: Int?
    private var activeDupStatusTaskID: String?
    private var activeUsageStatusTaskID: String?

    // 顶层标签页：0 = 磁盘空间透视，1 = 智能去重中心，2 = 膨胀追踪雷达
    private let modeControl = NSSegmentedControl(labels: [L("磁盘空间透视", "Disk Usage"), L("智能去重中心", "Smart Dedupe"), L("膨胀追踪雷达", "Growth Radar")], trackingMode: .selectOne, target: nil, action: nil)
    private let usageContainer = NSView()
    private let dupContainer = NSView()
    private let radarView: DiskGrowthRadarView

    // MARK: - Tab 0: 磁盘空间透视（WizTree 经典上下双区 + 原生 C PrismFastScan + CoreGraphics Cushion Treemap）
    private let usageRootPathLabel = NSTextField(labelWithString: "")
    private let usageChangeRootBtn = NSButton(title: L("更换目录…", "Change Folder…"), target: nil, action: nil)
    private let usageActionBtn = NSButton(title: L("刷新", "Refresh"), target: nil, action: nil)
    private let usageUpperModeControl = NSSegmentedControl(labels: [L("树形视图", "Tree View"), L("文件排行", "Top Files")], trackingMode: .selectOne, target: nil, action: nil)
    private let usageSizeMetricControl = NSSegmentedControl(labels: [L("实际占盘", "Allocated"), L("逻辑大小", "Logical")], trackingMode: .selectOne, target: nil, action: nil)
    private let usageColorModeControl = NSSegmentedControl(labels: [L("按类型", "By Type"), L("按层级", "By Depth")], trackingMode: .selectOne, target: nil, action: nil)
    private let usageSearchField = NSSearchField()
    private let usageToggleTypesBtn = NSButton(title: L("文件类型", "File Types"), target: nil, action: nil)
    private let usageStatusLabel = NSTextField(labelWithString: L("正在扫描…", "Scanning…"))
    private let usageHighlightPillBtn = NSButton(title: "", target: nil, action: nil)

    private let usageMainSplitView = NSSplitView()
    private let usageUpperSplitView = NSSplitView()
    private let usageUpperLeftContainer = NSView()
    private let usageOutlineScroll = NSScrollView()
    private let usageOutlineView = NSOutlineView()
    private let usageTopFilesScroll = NSScrollView()
    private let usageTopFilesTableView = NSTableView()
    private let usageTypesScroll = NSScrollView()
    private let usageTypesTableView = NSTableView()

    private let usageBottomContainer = NSView()
    private let usageUpLevelBtn = NSButton(title: L("↑ 上一级", "↑ Up"), target: nil, action: nil)
    private let usageBreadcrumbStack = NSStackView()
    private let usageTreemapView = DiskTreemapView()

    private let usageRevealPrismBtn = NSButton(title: L("在 Prism 打开", "Reveal in Prism"), target: nil, action: nil)
    private let usageRevealSysBtn = NSButton(title: L("在系统位置显示", "Reveal in System"), target: nil, action: nil)
    private let usageQuickLookBtn = NSButton(title: L("快速查看 (Space)", "Quick Look (Space)"), target: nil, action: nil)
    private let usageTrashBtn = NSButton(title: L("移至废纸篓 (⌘Z)", "Move to Trash (⌘Z)"), target: nil, action: nil)

    private var usageSnapshot: FastScanSnapshot?
    private var usageCurrentNode: FastScanNode?
    private var usageOutlineRootBoxes: [UsageOutlineNodeBox] = []
    private var usageFilteredTypes: [FastScanTypeBucket] = []
    private var usageFilteredTopFiles: [FastScanFileItem] = []
    private var usageTypesSidebarVisible: Bool = true
    private var usageScanGeneration: Int = 0
    private var activeUsageTask: Task<Void, Never>?
    private var usageCancelToken: FastScanCancelToken?
    private var isScanningUsage: Bool = false

    // MARK: - Tab 1: 智能去重中心
    private let rootsLabel = NSTextField(labelWithString: "")
    private let changeRootBtn = NSButton(title: L("更换目录…", "Change Folder…"), target: nil, action: nil)
    private let addRootBtn = NSButton(title: L("+ 添加目录…", "+ Add Folder…"), target: nil, action: nil)
    private let manageRootsPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let dupModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let imgAlgoPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let simLabel = NSTextField(labelWithString: L("相似度 86%", "Similarity 86%"))
    private let simSlider = NSSlider(value: 0.86, minValue: 0.65, maxValue: 0.99, target: nil, action: nil)
    private let scanActionBtn = NSButton(title: L("开始扫描", "Start Scan"), target: nil, action: nil)

    private let dupViewModeControl = NSSegmentedControl(labels: [L("列表视图", "List View"), L("并排对比", "Side-by-Side")], trackingMode: .selectOne, target: nil, action: nil)
    private let assistantPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let filterField = NSSearchField()
    private let dupProgressBar = NSProgressIndicator()
    private let dupStatusLabel = NSTextField(labelWithString: L("选择去重模式并点击「开始扫描」", "Choose a dedupe mode and click \"Start Scan\""))

    private let dupSplitView = NSSplitView()
    private let dupTableScroll = NSScrollView()
    private let dupTableView = NSTableView()
    private let sideBySideView = DuplicateSideBySideReviewView()
    private var quickLookURLs: [URL] = []

    // 右侧实时预览与快速对比面板
    private let previewPane = NSView()
    private let previewThumbBox = NSView()
    private let previewImageView = AspectFitImageView()
    private let previewNameLabel = NSTextField(labelWithString: L("未选择文件", "No File Selected"))
    private let previewMetaLabel = NSTextField(wrappingLabelWithString: L("点击左侧任意重复项查看缩略图、分辨率与路径详情", "Click any duplicate item on the left to inspect its thumbnail, resolution, and path"))
    private let compareWithMasterBtn = NSButton(title: L("与组内主文件深度对比…", "Compare with Group Primary…"), target: nil, action: nil)
    private let openSelectedBtn = NSButton(title: L("打开", "Open"), target: nil, action: nil)
    private let revealSelectedBtn = NSButton(title: L("在系统位置显示", "Reveal in System"), target: nil, action: nil)

    // 底部批处理操作栏
    private let markedSummaryLabel = NSTextField(labelWithString: L("已勾选 0 项 · 可释放 0 KB", "0 selected · 0 KB reclaimable"))
    private let trashMarkedBtn = NSButton(title: L("移至废纸篓 (支持 ⌘Z)", "Move to Trash (⌘Z)"), target: nil, action: nil)
    private let replaceMarkedBtn = NSButton(title: L("用保留项取代已勾选", "Replace Selected with Kept"), target: nil, action: nil)
    private let moveMarkedBtn = NSButton(title: L("移动到文件夹…", "Move to Folder…"), target: nil, action: nil)
    private let apfsCloneBtn = NSButton(title: L("APFS 克隆省空间", "APFS Clone Dedupe"), target: nil, action: nil)
    private let copyReportBtn = NSButton(title: L("复制报告", "Copy Report"), target: nil, action: nil)

    private enum DupRowKind {
        case groupHeader(groupIndex: Int)
        case member(groupIndex: Int, itemIndex: Int)
    }

    private var lastReport: DuplicateScanReport?
    private var filteredGroups: [SmartDuplicateGroup] = []
    private var flattenedRows: [DupRowKind] = []
    private var collapsedGroupIDs = Set<String>()
    private var markedIDs = Set<String>()
    private var dupScanGeneration: Int = 0
    private var activeDupTask: Task<Void, Never>?
    private var isScanningDuplicates: Bool = false
    private var isRunningBatchAction: Bool = false
    private var previewGeneration: Int = 0
    private let rowDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()
    private let previewDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()
    private var selectedPreviewContext: (group: SmartDuplicateGroup, item: DuplicateCandidateItem)?

    public init(rootURL: URL, initialTab: Int = 0) {
        self.initialRootURL = rootURL.standardizedFileURL
        self.usageRootURL = rootURL.standardizedFileURL
        self.scanRoots = [rootURL.standardizedFileURL]
        self.radarView = DiskGrowthRadarView(initialRootURL: rootURL)
        let win = DiskUsageStudioWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 700),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("存储分析中心 — \(rootURL.lastPathComponent)", "Storage Center — \(rootURL.lastPathComponent)")
        win.minSize = NSSize(width: 900, height: 560)
        super.init(window: win)
        win.studioController = self
        win.delegate = self
        setupUI()
        modeControl.selectedSegment = max(0, min(2, initialTab))
        syncTabVisibility()
        if modeControl.selectedSegment == 0 {
            runUsageScan()
        } else if modeControl.selectedSegment == 2 {
            radarView.startInitialScanIfNeeded()
        }
        localizationObserver = NotificationCenter.default.addObserver(
            forName: LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyLocalizedStrings() }
        }
    }

    nonisolated(unsafe) private var localizationObserver: NSObjectProtocol?

    deinit {
        if let obs = localizationObserver { NotificationCenter.default.removeObserver(obs) }
    }

    private func applyLocalizedStrings() {
        window?.title = L("存储分析中心 — \(usageRootURL.lastPathComponent)", "Storage Center — \(usageRootURL.lastPathComponent)")
        modeControl.setLabel(L("磁盘空间透视", "Disk Usage"), forSegment: 0)
        modeControl.setLabel(L("智能去重中心", "Smart Dedupe"), forSegment: 1)
        modeControl.setLabel(L("膨胀追踪雷达", "Growth Radar"), forSegment: 2)
        usageUpperModeControl.setLabel(L("树形视图", "Tree View"), forSegment: 0)
        usageUpperModeControl.setLabel(L("文件排行", "Top Files"), forSegment: 1)
        usageSizeMetricControl.setLabel(L("实际占盘", "Allocated"), forSegment: 0)
        usageSizeMetricControl.setLabel(L("逻辑大小", "Logical"), forSegment: 1)
        usageColorModeControl.setLabel(L("按类型", "By Type"), forSegment: 0)
        usageColorModeControl.setLabel(L("按层级", "By Depth"), forSegment: 1)
        usageOutlineView.reloadData()
        usageTypesTableView.reloadData()
        usageTopFilesTableView.reloadData()
        usageTreemapView.needsDisplay = true
        dupTableView.reloadData()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public func windowWillClose(_ notification: Notification) {
        usageScanGeneration += 1
        usageCancelToken?.cancel()
        usageCancelToken = nil
        activeUsageTask?.cancel()
        activeUsageTask = nil
        if let tid = activeUsageStatusTaskID {
            Self.taskRegistry.removeValue(forKey: tid)
            StatusBarTaskItem.dismiss(id: tid)
            activeUsageStatusTaskID = nil
        }
        dupScanGeneration += 1
        activeDupTask?.cancel()
        activeDupTask = nil
        if let tid = activeDupStatusTaskID {
            Self.taskRegistry.removeValue(forKey: tid)
            StatusBarTaskItem.dismiss(id: tid)
            activeDupStatusTaskID = nil
        }
        previewGeneration += 1
        previewImageView.image = nil
        sideBySideView.cancelPendingLoads()
        radarView.cancelAndCleanup()
        teardownQuickLookIfOwned()
        onWindowClosed?(self)
        onWindowClosed = nil
    }

    public func focusFromStatusBar(taskID: String) {
        if taskID.hasPrefix("smart-dup-") {
            modeControl.selectedSegment = 1
            syncTabVisibility()
        } else if taskID.hasPrefix("disk-usage-") {
            modeControl.selectedSegment = 0
            syncTabVisibility()
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let item = StatusBarTaskStore.shared.activeItems.first(where: { $0.id == taskID }), item.isFinished {
            StatusBarTaskItem.dismiss(id: taskID)
        }
    }

    public func cancelTaskFromStatusBar(taskID: String) {
        if taskID == activeDupStatusTaskID && isScanningDuplicates {
            toggleDuplicateScan()
        } else if taskID == activeUsageStatusTaskID {
            if isScanningUsage {
                toggleUsageScan()
            } else {
                Self.taskRegistry.removeValue(forKey: taskID)
                StatusBarTaskItem.dismiss(id: taskID)
                activeUsageStatusTaskID = nil
            }
        } else {
            StatusBarTaskItem.dismiss(id: taskID)
        }
    }

    // MARK: - UI Setup

    private func setupUI() {
        guard let root = window?.contentView else { return }

        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeSwitched)
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(modeControl)

        let closeBtn = NSButton(title: L("关闭", "Close"), target: self, action: #selector(closeWin))
        closeBtn.keyEquivalent = "\u{1b}"
        closeBtn.bezelStyle = .rounded
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(closeBtn)

        usageContainer.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.translatesAutoresizingMaskIntoConstraints = false
        radarView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(usageContainer)
        root.addSubview(dupContainer)
        root.addSubview(radarView)

        NSLayoutConstraint.activate([
            modeControl.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            modeControl.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            modeControl.widthAnchor.constraint(equalToConstant: 420),

            closeBtn.centerYAnchor.constraint(equalTo: modeControl.centerYAnchor),
            closeBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            closeBtn.widthAnchor.constraint(equalToConstant: 72),

            usageContainer.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 10),
            usageContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            usageContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            usageContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            dupContainer.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 10),
            dupContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            dupContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            dupContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            radarView.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 10),
            radarView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            radarView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            radarView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        setupUsageTab()
        setupDuplicateTab()
    }

    private func buildUsageContextMenu(includeDrillDown: Bool) -> NSMenu {
        let menu = NSMenu(title: L("磁盘透视操作", "Disk Usage Actions"))
        if includeDrillDown {
            let drill = NSMenuItem(title: L("下钻查看此文件夹", "Drill Into Folder"), action: #selector(usageContextMenuDrillDown), keyEquivalent: "")
            drill.target = self
            menu.addItem(drill)
            menu.addItem(.separator())
        }
        let entries: [(String, Selector)] = [
            (L("在 Prism 主窗口打开 / 定位", "Reveal in Prism"), #selector(revealUsageSelectedInPrism)),
            (L("在系统位置显示", "Reveal in System"), #selector(revealUsageSelected)),
            (L("快速查看 (Quick Look)", "Quick Look"), #selector(quickLookUsageSelected)),
            (L("复制完整路径", "Copy Full Path"), #selector(usageContextMenuCopyPath))
        ]
        for (title, sel) in entries {
            let mi = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            mi.target = self
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        let trash = NSMenuItem(title: L("移入废纸篓（支持 ⌘Z 撤销）", "Move to Trash (⌘Z Undoable)"), action: #selector(trashUsageSelected), keyEquivalent: "")
        trash.target = self
        menu.addItem(trash)
        return menu
    }

    private func setupUsageTab() {
        // Row 1: 根目录 + 更换目录 + 刷新/停止 + [树形|排行] + [占盘|逻辑] + [按类型|按层级] + ⌘F 搜索 + 文件类型侧栏开关
        usageRootPathLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        usageRootPathLabel.textColor = .labelColor
        usageRootPathLabel.lineBreakMode = .byTruncatingMiddle
        usageRootPathLabel.stringValue = (usageRootURL.path as NSString).abbreviatingWithTildeInPath
        usageRootPathLabel.toolTip = usageRootURL.path
        usageRootPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        usageRootPathLabel.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageRootPathLabel)

        usageChangeRootBtn.bezelStyle = .rounded
        usageChangeRootBtn.controlSize = .small
        usageChangeRootBtn.target = self
        usageChangeRootBtn.action = #selector(changeUsageRoot)
        usageChangeRootBtn.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageChangeRootBtn)

        usageActionBtn.bezelStyle = .rounded
        usageActionBtn.controlSize = .small
        usageActionBtn.target = self
        usageActionBtn.action = #selector(toggleUsageScan)
        usageActionBtn.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageActionBtn)

        usageUpperModeControl.selectedSegment = 0
        usageUpperModeControl.controlSize = .small
        usageUpperModeControl.target = self
        usageUpperModeControl.action = #selector(usageUpperModeSwitched)
        usageUpperModeControl.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageUpperModeControl)

        usageSizeMetricControl.selectedSegment = 0
        usageSizeMetricControl.controlSize = .small
        usageSizeMetricControl.target = self
        usageSizeMetricControl.action = #selector(usageSizeMetricSwitched)
        usageSizeMetricControl.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageSizeMetricControl)

        usageColorModeControl.selectedSegment = 0
        usageColorModeControl.controlSize = .small
        usageColorModeControl.target = self
        usageColorModeControl.action = #selector(usageColorModeSwitched)
        usageColorModeControl.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageColorModeControl)

        usageSearchField.placeholderString = L("搜索 (⌘F)…", "Search (⌘F)…")
        usageSearchField.controlSize = .small
        usageSearchField.delegate = self
        usageSearchField.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageSearchField)

        usageToggleTypesBtn.bezelStyle = .rounded
        usageToggleTypesBtn.controlSize = .small
        usageToggleTypesBtn.setButtonType(.pushOnPushOff)
        usageToggleTypesBtn.state = .on
        usageToggleTypesBtn.target = self
        usageToggleTypesBtn.action = #selector(toggleUsageTypesSidebar)
        usageToggleTypesBtn.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageToggleTypesBtn)

        // Row 2: 实时统计 + 缓存命中徽标 + 后缀高亮可点清除胶囊
        usageStatusLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        usageStatusLabel.textColor = .secondaryLabelColor
        usageStatusLabel.lineBreakMode = .byTruncatingMiddle
        usageStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        usageStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageStatusLabel)

        usageHighlightPillBtn.bezelStyle = .recessed
        usageHighlightPillBtn.controlSize = .small
        usageHighlightPillBtn.font = .systemFont(ofSize: 11, weight: .semibold)
        usageHighlightPillBtn.target = self
        usageHighlightPillBtn.action = #selector(clearUsageExtensionHighlight)
        usageHighlightPillBtn.isHidden = true
        usageHighlightPillBtn.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageHighlightPillBtn)

        // 主上下分栏（WizTree 经典布局：上区 48% 目录树+文件类型 / 下区 52% 全宽 Cushion Treemap）
        usageMainSplitView.isVertical = false
        usageMainSplitView.dividerStyle = .thin
        usageMainSplitView.delegate = self
        usageMainSplitView.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageMainSplitView)

        // 上区左右分栏（左 72% 树形视图/文件排行，右 28% 文件类型侧栏）
        usageUpperSplitView.isVertical = true
        usageUpperSplitView.dividerStyle = .thin
        usageUpperSplitView.delegate = self
        usageUpperSplitView.translatesAutoresizingMaskIntoConstraints = true
        usageUpperSplitView.autoresizingMask = [.width, .height]

        usageUpperLeftContainer.translatesAutoresizingMaskIntoConstraints = true
        usageUpperLeftContainer.autoresizingMask = [.width, .height]

        // 上左视图 0: 6 列可展开目录树 NSOutlineView
        let outlineCols: [(String, String, CGFloat)] = [
            ("name", L("名称", "Name"), 240),
            ("share", L("占比", "Share"), 126),
            ("alloc", L("实际占盘", "Allocated"), 88),
            ("logical", L("逻辑大小", "Logical"), 88),
            ("items", L("项目数", "Items"), 76),
            ("mtime", L("修改时间", "Modified"), 118)
        ]
        for (idx, (id, title, w)) in outlineCols.enumerated() {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = w
            c.minWidth = idx == 0 ? 140 : 62
            usageOutlineView.addTableColumn(c)
            if idx == 0 { usageOutlineView.outlineTableColumn = c }
        }
        usageOutlineView.dataSource = self
        usageOutlineView.delegate = self
        usageOutlineView.rowHeight = 24
        usageOutlineView.indentationPerLevel = 14
        usageOutlineView.usesAlternatingRowBackgroundColors = true
        usageOutlineView.target = self
        usageOutlineView.doubleAction = #selector(usageOutlineDoubleClicked)
        usageOutlineView.menu = buildUsageContextMenu(includeDrillDown: true)

        usageOutlineScroll.documentView = usageOutlineView
        usageOutlineScroll.hasVerticalScroller = true
        usageOutlineScroll.hasHorizontalScroller = true
        usageOutlineScroll.borderType = .bezelBorder
        usageOutlineScroll.translatesAutoresizingMaskIntoConstraints = false
        usageUpperLeftContainer.addSubview(usageOutlineScroll)

        // 上左视图 1: Top 2,000 大文件排行榜
        for (id, title, w) in [("name", L("文件名", "File"), 210.0), ("size", L("实际占盘", "Allocated"), 88.0), ("logical", L("逻辑大小", "Logical"), 88.0), ("cat", L("分类", "Category"), 96.0), ("path", L("所在目录", "Folder"), 260.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = w
            usageTopFilesTableView.addTableColumn(c)
        }
        usageTopFilesTableView.dataSource = self
        usageTopFilesTableView.delegate = self
        usageTopFilesTableView.rowHeight = 24
        usageTopFilesTableView.usesAlternatingRowBackgroundColors = true
        usageTopFilesTableView.target = self
        usageTopFilesTableView.doubleAction = #selector(usageTopFilesDoubleClicked)
        usageTopFilesTableView.menu = buildUsageContextMenu(includeDrillDown: false)

        usageTopFilesScroll.documentView = usageTopFilesTableView
        usageTopFilesScroll.hasVerticalScroller = true
        usageTopFilesScroll.hasHorizontalScroller = true
        usageTopFilesScroll.borderType = .bezelBorder
        usageTopFilesScroll.isHidden = true
        usageTopFilesScroll.translatesAutoresizingMaskIntoConstraints = false
        usageUpperLeftContainer.addSubview(usageTopFilesScroll)

        NSLayoutConstraint.activate([
            usageOutlineScroll.topAnchor.constraint(equalTo: usageUpperLeftContainer.topAnchor),
            usageOutlineScroll.leadingAnchor.constraint(equalTo: usageUpperLeftContainer.leadingAnchor),
            usageOutlineScroll.trailingAnchor.constraint(equalTo: usageUpperLeftContainer.trailingAnchor),
            usageOutlineScroll.bottomAnchor.constraint(equalTo: usageUpperLeftContainer.bottomAnchor),

            usageTopFilesScroll.topAnchor.constraint(equalTo: usageUpperLeftContainer.topAnchor),
            usageTopFilesScroll.leadingAnchor.constraint(equalTo: usageUpperLeftContainer.leadingAnchor),
            usageTopFilesScroll.trailingAnchor.constraint(equalTo: usageUpperLeftContainer.trailingAnchor),
            usageTopFilesScroll.bottomAnchor.constraint(equalTo: usageUpperLeftContainer.bottomAnchor)
        ])

        // 上右视图: 文件类型侧栏（点击某行即高亮下方 Treemap 对应后缀）
        for (id, title, w) in [("ext", L("扩展名", "Ext"), 96.0), ("size", L("占用", "Size"), 82.0), ("count", L("文件数", "Files"), 64.0), ("pct", L("占比", "Share"), 56.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = w
            usageTypesTableView.addTableColumn(c)
        }
        usageTypesTableView.dataSource = self
        usageTypesTableView.delegate = self
        usageTypesTableView.rowHeight = 23
        usageTypesTableView.usesAlternatingRowBackgroundColors = true
        usageTypesTableView.target = self
        usageTypesTableView.action = #selector(usageTypesTableClicked)

        usageTypesScroll.documentView = usageTypesTableView
        usageTypesScroll.hasVerticalScroller = true
        usageTypesScroll.borderType = .bezelBorder
        usageTypesScroll.translatesAutoresizingMaskIntoConstraints = true
        usageTypesScroll.autoresizingMask = [.width, .height]

        usageUpperSplitView.addSubview(usageUpperLeftContainer)
        usageUpperSplitView.addSubview(usageTypesScroll)
        usageUpperSplitView.adjustSubviews()

        // 下区: 面包屑导航（含「↑ 上一级」）+ 全宽 CoreGraphics Cushion Treemap
        usageBottomContainer.translatesAutoresizingMaskIntoConstraints = true
        usageBottomContainer.autoresizingMask = [.width, .height]

        usageUpLevelBtn.bezelStyle = .recessed
        usageUpLevelBtn.controlSize = .small
        usageUpLevelBtn.font = .systemFont(ofSize: 11, weight: .medium)
        usageUpLevelBtn.target = self
        usageUpLevelBtn.action = #selector(usageNavigateUpLevel)
        usageUpLevelBtn.isEnabled = false
        usageUpLevelBtn.translatesAutoresizingMaskIntoConstraints = false
        usageBottomContainer.addSubview(usageUpLevelBtn)

        usageBreadcrumbStack.orientation = .horizontal
        usageBreadcrumbStack.alignment = .centerY
        usageBreadcrumbStack.spacing = 4
        usageBreadcrumbStack.translatesAutoresizingMaskIntoConstraints = false
        usageBottomContainer.addSubview(usageBreadcrumbStack)

        usageTreemapView.translatesAutoresizingMaskIntoConstraints = false
        usageTreemapView.onSelectNode = { [weak self] node in
            guard let self else { return }
            if self.usageUpperModeControl.selectedSegment == 1 {
                if let idx = self.usageFilteredTopFiles.firstIndex(where: { $0.path == node.path }) {
                    self.usageTopFilesTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
                    self.usageTopFilesTableView.scrollRowToVisible(idx)
                } else {
                    self.usageTopFilesTableView.deselectAll(nil)
                }
            } else {
                self.selectOutlineItem(path: node.path)
            }
            self.updateUsageActionButtons()
            self.refreshQuickLookIfVisible()
        }
        usageTreemapView.onDrillDown = { [weak self] node in
            self?.navigateUsage(to: node)
        }
        usageTreemapView.onRevealInPrism = { [weak self] url in
            self?.onRevealInPrism?(url)
        }
        usageTreemapView.onQuickLook = { [weak self] url in
            self?.toggleOrOpenQuickLook(url: url)
        }
        usageTreemapView.onMoveToTrash = { [weak self] node in
            self?.moveUsageItemToTrash(url: URL(fileURLWithPath: node.path, isDirectory: node.isDirectory), name: node.name)
        }
        usageTreemapView.onClearHighlight = { [weak self] in
            self?.clearUsageExtensionHighlight()
        }
        usageBottomContainer.addSubview(usageTreemapView)

        NSLayoutConstraint.activate([
            usageUpLevelBtn.topAnchor.constraint(equalTo: usageBottomContainer.topAnchor, constant: 4),
            usageUpLevelBtn.leadingAnchor.constraint(equalTo: usageBottomContainer.leadingAnchor, constant: 2),
            usageUpLevelBtn.heightAnchor.constraint(equalToConstant: 20),

            usageBreadcrumbStack.centerYAnchor.constraint(equalTo: usageUpLevelBtn.centerYAnchor),
            usageBreadcrumbStack.leadingAnchor.constraint(equalTo: usageUpLevelBtn.trailingAnchor, constant: 8),
            usageBreadcrumbStack.trailingAnchor.constraint(lessThanOrEqualTo: usageBottomContainer.trailingAnchor, constant: -4),
            usageBreadcrumbStack.heightAnchor.constraint(equalToConstant: 22),

            usageTreemapView.topAnchor.constraint(equalTo: usageUpLevelBtn.bottomAnchor, constant: 4),
            usageTreemapView.leadingAnchor.constraint(equalTo: usageBottomContainer.leadingAnchor),
            usageTreemapView.trailingAnchor.constraint(equalTo: usageBottomContainer.trailingAnchor),
            usageTreemapView.bottomAnchor.constraint(equalTo: usageBottomContainer.bottomAnchor)
        ])

        usageMainSplitView.addSubview(usageUpperSplitView)
        usageMainSplitView.addSubview(usageBottomContainer)
        usageMainSplitView.adjustSubviews()

        // 底部快捷操作栏
        usageRevealPrismBtn.bezelStyle = .rounded
        usageRevealPrismBtn.target = self
        usageRevealPrismBtn.action = #selector(revealUsageSelectedInPrism)
        usageRevealPrismBtn.isEnabled = false
        usageRevealPrismBtn.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageRevealPrismBtn)

        usageRevealSysBtn.bezelStyle = .rounded
        usageRevealSysBtn.target = self
        usageRevealSysBtn.action = #selector(revealUsageSelected)
        usageRevealSysBtn.isEnabled = false
        usageRevealSysBtn.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageRevealSysBtn)

        usageQuickLookBtn.bezelStyle = .rounded
        usageQuickLookBtn.target = self
        usageQuickLookBtn.action = #selector(quickLookUsageSelected)
        usageQuickLookBtn.isEnabled = false
        usageQuickLookBtn.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageQuickLookBtn)

        usageTrashBtn.bezelStyle = .rounded
        usageTrashBtn.bezelColor = .systemRed
        usageTrashBtn.target = self
        usageTrashBtn.action = #selector(trashUsageSelected)
        usageTrashBtn.isEnabled = false
        usageTrashBtn.translatesAutoresizingMaskIntoConstraints = false
        usageContainer.addSubview(usageTrashBtn)

        NSLayoutConstraint.activate([
            // Row 1: 路径标题（左）+ 换目录 / 刷新 / 搜索 / 文件类型侧栏开关（右）
            usageRootPathLabel.topAnchor.constraint(equalTo: usageContainer.topAnchor, constant: 4),
            usageRootPathLabel.leadingAnchor.constraint(equalTo: usageContainer.leadingAnchor, constant: 16),
            usageRootPathLabel.trailingAnchor.constraint(lessThanOrEqualTo: usageChangeRootBtn.leadingAnchor, constant: -10),

            usageToggleTypesBtn.centerYAnchor.constraint(equalTo: usageRootPathLabel.centerYAnchor),
            usageToggleTypesBtn.trailingAnchor.constraint(equalTo: usageContainer.trailingAnchor, constant: -16),

            usageSearchField.centerYAnchor.constraint(equalTo: usageRootPathLabel.centerYAnchor),
            usageSearchField.trailingAnchor.constraint(equalTo: usageToggleTypesBtn.leadingAnchor, constant: -6),
            usageSearchField.widthAnchor.constraint(equalToConstant: 148),

            usageActionBtn.centerYAnchor.constraint(equalTo: usageRootPathLabel.centerYAnchor),
            usageActionBtn.trailingAnchor.constraint(equalTo: usageSearchField.leadingAnchor, constant: -6),
            usageActionBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),

            usageChangeRootBtn.centerYAnchor.constraint(equalTo: usageRootPathLabel.centerYAnchor),
            usageChangeRootBtn.trailingAnchor.constraint(equalTo: usageActionBtn.leadingAnchor, constant: -6),

            // Row 2: 视图模式 / 计容口径 / 配色模式（左）+ 实时状态（中）+ 后缀高亮胶囊（右）
            usageUpperModeControl.topAnchor.constraint(equalTo: usageRootPathLabel.bottomAnchor, constant: 8),
            usageUpperModeControl.leadingAnchor.constraint(equalTo: usageContainer.leadingAnchor, constant: 16),

            usageSizeMetricControl.centerYAnchor.constraint(equalTo: usageUpperModeControl.centerYAnchor),
            usageSizeMetricControl.leadingAnchor.constraint(equalTo: usageUpperModeControl.trailingAnchor, constant: 8),

            usageColorModeControl.centerYAnchor.constraint(equalTo: usageUpperModeControl.centerYAnchor),
            usageColorModeControl.leadingAnchor.constraint(equalTo: usageSizeMetricControl.trailingAnchor, constant: 8),

            usageStatusLabel.centerYAnchor.constraint(equalTo: usageUpperModeControl.centerYAnchor),
            usageStatusLabel.leadingAnchor.constraint(equalTo: usageColorModeControl.trailingAnchor, constant: 10),
            usageStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: usageHighlightPillBtn.leadingAnchor, constant: -8),

            usageHighlightPillBtn.centerYAnchor.constraint(equalTo: usageUpperModeControl.centerYAnchor),
            usageHighlightPillBtn.trailingAnchor.constraint(equalTo: usageContainer.trailingAnchor, constant: -16),

            usageMainSplitView.topAnchor.constraint(equalTo: usageUpperModeControl.bottomAnchor, constant: 8),
            usageMainSplitView.leadingAnchor.constraint(equalTo: usageContainer.leadingAnchor, constant: 16),
            usageMainSplitView.trailingAnchor.constraint(equalTo: usageContainer.trailingAnchor, constant: -16),
            usageMainSplitView.bottomAnchor.constraint(equalTo: usageRevealPrismBtn.topAnchor, constant: -10),

            usageRevealPrismBtn.leadingAnchor.constraint(equalTo: usageContainer.leadingAnchor, constant: 16),
            usageRevealPrismBtn.bottomAnchor.constraint(equalTo: usageContainer.bottomAnchor, constant: -14),

            usageRevealSysBtn.leadingAnchor.constraint(equalTo: usageRevealPrismBtn.trailingAnchor, constant: 8),
            usageRevealSysBtn.centerYAnchor.constraint(equalTo: usageRevealPrismBtn.centerYAnchor),

            usageQuickLookBtn.leadingAnchor.constraint(equalTo: usageRevealSysBtn.trailingAnchor, constant: 8),
            usageQuickLookBtn.centerYAnchor.constraint(equalTo: usageRevealPrismBtn.centerYAnchor),

            usageTrashBtn.trailingAnchor.constraint(equalTo: usageContainer.trailingAnchor, constant: -16),
            usageTrashBtn.centerYAnchor.constraint(equalTo: usageRevealPrismBtn.centerYAnchor)
        ])

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let mainH = self.usageMainSplitView.bounds.height
            if mainH > 100 {
                self.usageMainSplitView.setPosition(round(mainH * 0.48), ofDividerAt: 0)
            }
            let upperW = self.usageUpperSplitView.bounds.width
            if upperW > 200 {
                self.usageUpperSplitView.setPosition(round(upperW * 0.72), ofDividerAt: 0)
            }
        }
    }

    private func setupDuplicateTab() {
        // Row 1: 扫描目录 + 模式 + 算法 + 相似度 + 开始按钮
        rootsLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        rootsLabel.textColor = .secondaryLabelColor
        rootsLabel.lineBreakMode = .byTruncatingMiddle
        rootsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rootsLabel.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(rootsLabel)

        changeRootBtn.bezelStyle = .rounded
        changeRootBtn.controlSize = .small
        changeRootBtn.target = self
        changeRootBtn.action = #selector(replaceScanRoot)
        changeRootBtn.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(changeRootBtn)

        addRootBtn.bezelStyle = .rounded
        addRootBtn.controlSize = .small
        addRootBtn.target = self
        addRootBtn.action = #selector(addScanRoot)
        addRootBtn.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(addRootBtn)

        manageRootsPopup.bezelStyle = .rounded
        manageRootsPopup.controlSize = .small
        manageRootsPopup.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(manageRootsPopup)

        for mode in DuplicateScanMode.allCases {
            dupModePopup.addItem(withTitle: mode.displayTitle)
        }
        dupModePopup.selectItem(at: 1) // 默认「相似图片 (M 芯片 ANE)」，一键可切精确/文件夹/视频/音频
        dupModePopup.target = self
        dupModePopup.action = #selector(dupModeChanged)
        dupModePopup.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(dupModePopup)

        for algo in SimilarImageAlgorithm.allCases {
            imgAlgoPopup.addItem(withTitle: algo.displayTitle)
        }
        imgAlgoPopup.selectItem(at: 0)
        imgAlgoPopup.controlSize = .small
        imgAlgoPopup.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(imgAlgoPopup)

        simLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        simLabel.textColor = .secondaryLabelColor
        simLabel.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(simLabel)

        simSlider.controlSize = .small
        simSlider.isContinuous = true
        simSlider.target = self
        simSlider.action = #selector(simSliderChanged)
        simSlider.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(simSlider)

        scanActionBtn.bezelStyle = .rounded
        scanActionBtn.bezelColor = .controlAccentColor
        scanActionBtn.target = self
        scanActionBtn.action = #selector(toggleDuplicateScan)
        scanActionBtn.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(scanActionBtn)

        // Row 2: 视图切换（列表 / 并排对比）+ 智能勾选助手 + 筛选框 + 进度条 + 状态摘要
        dupViewModeControl.selectedSegment = 0
        dupViewModeControl.controlSize = .small
        dupViewModeControl.target = self
        dupViewModeControl.action = #selector(dupViewModeSwitched)
        dupViewModeControl.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(dupViewModeControl)

        buildSelectionAssistantMenu()
        assistantPopup.bezelStyle = .rounded
        assistantPopup.controlSize = .small
        assistantPopup.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(assistantPopup)

        filterField.placeholderString = L("筛选文件名或路径…", "Filter by filename or path…")
        filterField.controlSize = .small
        filterField.delegate = self
        filterField.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(filterField)

        dupProgressBar.style = .bar
        dupProgressBar.isIndeterminate = false
        dupProgressBar.minValue = 0
        dupProgressBar.maxValue = 1
        dupProgressBar.controlSize = .small
        dupProgressBar.isHidden = true
        dupProgressBar.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(dupProgressBar)

        dupStatusLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        dupStatusLabel.textColor = .secondaryLabelColor
        dupStatusLabel.lineBreakMode = .byTruncatingMiddle
        dupStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        dupStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(dupStatusLabel)

        // 中部 SplitView：左表格（分组）+ 右可自由拖拽调宽预览侧栏
        dupSplitView.isVertical = true
        dupSplitView.dividerStyle = .thin
        dupSplitView.delegate = self
        dupSplitView.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(dupSplitView)

        let dupCols: [(String, String, CGFloat)] = [
            ("check", L("选", "Sel"), 32),
            ("name", L("名称 / 分组", "Name / Group"), 230),
            ("sim", L("相似度", "Similarity"), 62),
            ("meta", L("画质 / 详情", "Quality / Details"), 140),
            ("size", L("大小", "Size"), 80),
            ("date", L("修改时间", "Modified"), 116),
            ("folder", L("所在文件夹", "Folder"), 210)
        ]
        for (id, title, w) in dupCols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = w
            dupTableView.addTableColumn(c)
        }
        dupTableView.dataSource = self
        dupTableView.delegate = self
        dupTableView.rowHeight = 26
        dupTableView.allowsMultipleSelection = true
        dupTableView.usesAlternatingRowBackgroundColors = false
        dupTableView.doubleAction = #selector(dupTableDoubleClicked)
        dupTableView.target = self
        dupTableView.menu = buildDupTableContextMenu()

        dupTableScroll.documentView = dupTableView
        dupTableScroll.hasVerticalScroller = true
        dupTableScroll.hasHorizontalScroller = true
        dupTableScroll.borderType = .bezelBorder
        dupTableScroll.translatesAutoresizingMaskIntoConstraints = true
        dupTableScroll.autoresizingMask = [.width, .height]

        setupPreviewPane()
        dupSplitView.addSubview(dupTableScroll)
        dupSplitView.addSubview(previewPane)
        dupSplitView.adjustSubviews()

        // 大屏左右并排对比审阅视图
        sideBySideView.translatesAutoresizingMaskIntoConstraints = false
        sideBySideView.isHidden = true
        sideBySideView.onSelectWinner = { [weak self] group, winner, losers, actionMode in
            self?.handleReviewSelectWinner(group: group, winner: winner, losers: losers, actionMode: actionMode)
        }
        sideBySideView.onKeepAllVisible = { [weak self] group, visibleItems in
            self?.handleReviewKeepAllVisible(group: group, visibleItems: visibleItems)
        }
        sideBySideView.onRequestQuickLook = { [weak self] urls, startIndex in
            self?.openQuickLook(urls: urls, startIndex: startIndex)
        }
        sideBySideView.onRequestDeepCompare = { leftURL, rightURL in
            PrismFileConflictPrompt.showStandaloneComparison(fileA: leftURL, fileB: rightURL)
        }
        sideBySideView.onRequestOpen = { url in
            NSWorkspace.shared.open(url)
        }
        sideBySideView.onRequestReveal = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        dupContainer.addSubview(sideBySideView)

        // 底部批处理操作栏
        markedSummaryLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        markedSummaryLabel.textColor = .labelColor
        markedSummaryLabel.lineBreakMode = .byTruncatingTail
        markedSummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        markedSummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(markedSummaryLabel)

        trashMarkedBtn.bezelStyle = .rounded
        trashMarkedBtn.bezelColor = .systemRed
        trashMarkedBtn.target = self
        trashMarkedBtn.action = #selector(trashMarkedAction)
        trashMarkedBtn.isEnabled = false
        trashMarkedBtn.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(trashMarkedBtn)

        replaceMarkedBtn.bezelStyle = .rounded
        replaceMarkedBtn.toolTip = L("将已勾选的低画质/旧版副本移入废纸篓（支持 ⌘Z 撤销），并在原位使用同组最优保留项的 APFS 写时复制克隆取代", "Move selected lower-quality/older copies to Trash (supports ⌘Z Undo) and replace them in place with APFS copy-on-write clones of the kept primary item")
        replaceMarkedBtn.target = self
        replaceMarkedBtn.action = #selector(replaceMarkedAction)
        replaceMarkedBtn.isEnabled = false
        replaceMarkedBtn.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(replaceMarkedBtn)

        moveMarkedBtn.bezelStyle = .rounded
        moveMarkedBtn.target = self
        moveMarkedBtn.action = #selector(moveMarkedAction)
        moveMarkedBtn.isEnabled = false
        moveMarkedBtn.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(moveMarkedBtn)

        apfsCloneBtn.bezelStyle = .rounded
        apfsCloneBtn.toolTip = L("仅精确重复可用：保留所有原路径，通过 APFS 写时复制 clonefile 零风险释放重复磁盘块", "Exact duplicates only: keep all original paths while reclaiming duplicate disk blocks safely via APFS copy-on-write clonefile")
        apfsCloneBtn.target = self
        apfsCloneBtn.action = #selector(apfsCloneDedupAction)
        apfsCloneBtn.isEnabled = false
        apfsCloneBtn.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(apfsCloneBtn)

        copyReportBtn.bezelStyle = .rounded
        copyReportBtn.target = self
        copyReportBtn.action = #selector(copyDuplicateReportAction)
        copyReportBtn.isEnabled = false
        copyReportBtn.translatesAutoresizingMaskIntoConstraints = false
        dupContainer.addSubview(copyReportBtn)

        NSLayoutConstraint.activate([
            rootsLabel.topAnchor.constraint(equalTo: dupContainer.topAnchor, constant: 2),
            rootsLabel.leadingAnchor.constraint(equalTo: dupContainer.leadingAnchor, constant: 16),
            rootsLabel.trailingAnchor.constraint(lessThanOrEqualTo: changeRootBtn.leadingAnchor, constant: -10),

            manageRootsPopup.centerYAnchor.constraint(equalTo: rootsLabel.centerYAnchor),
            manageRootsPopup.trailingAnchor.constraint(equalTo: dupContainer.trailingAnchor, constant: -16),
            manageRootsPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),

            addRootBtn.centerYAnchor.constraint(equalTo: rootsLabel.centerYAnchor),
            addRootBtn.trailingAnchor.constraint(equalTo: manageRootsPopup.leadingAnchor, constant: -6),

            changeRootBtn.centerYAnchor.constraint(equalTo: rootsLabel.centerYAnchor),
            changeRootBtn.trailingAnchor.constraint(equalTo: addRootBtn.leadingAnchor, constant: -6),

            dupModePopup.topAnchor.constraint(equalTo: rootsLabel.bottomAnchor, constant: 8),
            dupModePopup.leadingAnchor.constraint(equalTo: dupContainer.leadingAnchor, constant: 16),
            dupModePopup.widthAnchor.constraint(equalToConstant: 200),

            imgAlgoPopup.centerYAnchor.constraint(equalTo: dupModePopup.centerYAnchor),
            imgAlgoPopup.leadingAnchor.constraint(equalTo: dupModePopup.trailingAnchor, constant: 8),
            imgAlgoPopup.widthAnchor.constraint(equalToConstant: 230),

            simLabel.centerYAnchor.constraint(equalTo: dupModePopup.centerYAnchor),
            simLabel.leadingAnchor.constraint(equalTo: imgAlgoPopup.trailingAnchor, constant: 10),
            simLabel.widthAnchor.constraint(equalToConstant: 78),

            simSlider.centerYAnchor.constraint(equalTo: dupModePopup.centerYAnchor),
            simSlider.leadingAnchor.constraint(equalTo: simLabel.trailingAnchor, constant: 4),
            simSlider.widthAnchor.constraint(equalToConstant: 110),

            scanActionBtn.centerYAnchor.constraint(equalTo: dupModePopup.centerYAnchor),
            scanActionBtn.trailingAnchor.constraint(equalTo: dupContainer.trailingAnchor, constant: -16),
            scanActionBtn.widthAnchor.constraint(equalToConstant: 96),

            dupViewModeControl.topAnchor.constraint(equalTo: dupModePopup.bottomAnchor, constant: 8),
            dupViewModeControl.leadingAnchor.constraint(equalTo: dupContainer.leadingAnchor, constant: 16),

            assistantPopup.centerYAnchor.constraint(equalTo: dupViewModeControl.centerYAnchor),
            assistantPopup.leadingAnchor.constraint(equalTo: dupViewModeControl.trailingAnchor, constant: 8),
            assistantPopup.widthAnchor.constraint(equalToConstant: 138),

            filterField.centerYAnchor.constraint(equalTo: dupViewModeControl.centerYAnchor),
            filterField.leadingAnchor.constraint(equalTo: assistantPopup.trailingAnchor, constant: 8),
            filterField.widthAnchor.constraint(equalToConstant: 168),

            dupProgressBar.centerYAnchor.constraint(equalTo: dupViewModeControl.centerYAnchor),
            dupProgressBar.leadingAnchor.constraint(equalTo: filterField.trailingAnchor, constant: 10),
            dupProgressBar.widthAnchor.constraint(equalToConstant: 110),

            dupStatusLabel.centerYAnchor.constraint(equalTo: dupViewModeControl.centerYAnchor),
            dupStatusLabel.leadingAnchor.constraint(equalTo: dupProgressBar.trailingAnchor, constant: 8),
            dupStatusLabel.trailingAnchor.constraint(equalTo: dupContainer.trailingAnchor, constant: -16),

            dupSplitView.topAnchor.constraint(equalTo: dupViewModeControl.bottomAnchor, constant: 10),
            dupSplitView.leadingAnchor.constraint(equalTo: dupContainer.leadingAnchor, constant: 16),
            dupSplitView.trailingAnchor.constraint(equalTo: dupContainer.trailingAnchor, constant: -16),
            dupSplitView.bottomAnchor.constraint(equalTo: trashMarkedBtn.topAnchor, constant: -12),

            sideBySideView.topAnchor.constraint(equalTo: dupViewModeControl.bottomAnchor, constant: 10),
            sideBySideView.leadingAnchor.constraint(equalTo: dupContainer.leadingAnchor, constant: 16),
            sideBySideView.trailingAnchor.constraint(equalTo: dupContainer.trailingAnchor, constant: -16),
            sideBySideView.bottomAnchor.constraint(equalTo: trashMarkedBtn.topAnchor, constant: -12),

            markedSummaryLabel.leadingAnchor.constraint(equalTo: dupContainer.leadingAnchor, constant: 16),
            markedSummaryLabel.centerYAnchor.constraint(equalTo: trashMarkedBtn.centerYAnchor),

            trashMarkedBtn.trailingAnchor.constraint(equalTo: dupContainer.trailingAnchor, constant: -16),
            trashMarkedBtn.bottomAnchor.constraint(equalTo: dupContainer.bottomAnchor, constant: -14),

            replaceMarkedBtn.trailingAnchor.constraint(equalTo: trashMarkedBtn.leadingAnchor, constant: -8),
            replaceMarkedBtn.centerYAnchor.constraint(equalTo: trashMarkedBtn.centerYAnchor),

            moveMarkedBtn.trailingAnchor.constraint(equalTo: replaceMarkedBtn.leadingAnchor, constant: -8),
            moveMarkedBtn.centerYAnchor.constraint(equalTo: trashMarkedBtn.centerYAnchor),

            apfsCloneBtn.trailingAnchor.constraint(equalTo: moveMarkedBtn.leadingAnchor, constant: -8),
            apfsCloneBtn.centerYAnchor.constraint(equalTo: trashMarkedBtn.centerYAnchor),

            copyReportBtn.trailingAnchor.constraint(equalTo: apfsCloneBtn.leadingAnchor, constant: -8),
            copyReportBtn.centerYAnchor.constraint(equalTo: trashMarkedBtn.centerYAnchor)
        ])

        refreshRootsLabel()
        syncDupModeControls()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dupSplitView.setPosition(max(520, self.dupSplitView.bounds.width - 300), ofDividerAt: 0)
        }
    }

    private func setupPreviewPane() {
        previewPane.translatesAutoresizingMaskIntoConstraints = true
        previewPane.autoresizingMask = [.width, .height]

        previewThumbBox.wantsLayer = true
        previewThumbBox.clipsToBounds = true
        previewThumbBox.layer?.cornerRadius = 10
        previewThumbBox.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        previewThumbBox.translatesAutoresizingMaskIntoConstraints = false
        previewPane.addSubview(previewThumbBox)

        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        previewThumbBox.addSubview(previewImageView)

        previewNameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        previewNameLabel.lineBreakMode = .byTruncatingMiddle
        previewNameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewNameLabel.translatesAutoresizingMaskIntoConstraints = false
        previewPane.addSubview(previewNameLabel)

        previewMetaLabel.font = .systemFont(ofSize: 11.5)
        previewMetaLabel.textColor = .secondaryLabelColor
        previewMetaLabel.isSelectable = true
        previewMetaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewMetaLabel.translatesAutoresizingMaskIntoConstraints = false
        previewPane.addSubview(previewMetaLabel)

        compareWithMasterBtn.bezelStyle = .rounded
        compareWithMasterBtn.controlSize = .small
        compareWithMasterBtn.target = self
        compareWithMasterBtn.action = #selector(compareSelectedWithMaster)
        compareWithMasterBtn.isEnabled = false
        compareWithMasterBtn.translatesAutoresizingMaskIntoConstraints = false
        previewPane.addSubview(compareWithMasterBtn)

        openSelectedBtn.bezelStyle = .rounded
        openSelectedBtn.controlSize = .small
        openSelectedBtn.target = self
        openSelectedBtn.action = #selector(openPreviewItem)
        openSelectedBtn.isEnabled = false
        openSelectedBtn.translatesAutoresizingMaskIntoConstraints = false
        previewPane.addSubview(openSelectedBtn)

        revealSelectedBtn.bezelStyle = .rounded
        revealSelectedBtn.controlSize = .small
        revealSelectedBtn.target = self
        revealSelectedBtn.action = #selector(revealPreviewItem)
        revealSelectedBtn.isEnabled = false
        revealSelectedBtn.translatesAutoresizingMaskIntoConstraints = false
        previewPane.addSubview(revealSelectedBtn)

        let proportionalH = previewThumbBox.heightAnchor.constraint(equalTo: previewThumbBox.widthAnchor, multiplier: 0.78)
        proportionalH.priority = .defaultLow
        NSLayoutConstraint.activate([
            previewThumbBox.topAnchor.constraint(equalTo: previewPane.topAnchor, constant: 6),
            previewThumbBox.leadingAnchor.constraint(equalTo: previewPane.leadingAnchor, constant: 10),
            previewThumbBox.trailingAnchor.constraint(equalTo: previewPane.trailingAnchor, constant: -6),
            previewThumbBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 185),
            previewThumbBox.heightAnchor.constraint(lessThanOrEqualToConstant: 420),
            proportionalH,

            previewImageView.topAnchor.constraint(equalTo: previewThumbBox.topAnchor, constant: 8),
            previewImageView.leadingAnchor.constraint(equalTo: previewThumbBox.leadingAnchor, constant: 8),
            previewImageView.trailingAnchor.constraint(equalTo: previewThumbBox.trailingAnchor, constant: -8),
            previewImageView.bottomAnchor.constraint(equalTo: previewThumbBox.bottomAnchor, constant: -8),

            previewNameLabel.topAnchor.constraint(equalTo: previewThumbBox.bottomAnchor, constant: 10),
            previewNameLabel.leadingAnchor.constraint(equalTo: previewPane.leadingAnchor, constant: 10),
            previewNameLabel.trailingAnchor.constraint(equalTo: previewPane.trailingAnchor, constant: -6),

            previewMetaLabel.topAnchor.constraint(equalTo: previewNameLabel.bottomAnchor, constant: 6),
            previewMetaLabel.leadingAnchor.constraint(equalTo: previewPane.leadingAnchor, constant: 10),
            previewMetaLabel.trailingAnchor.constraint(equalTo: previewPane.trailingAnchor, constant: -6),

            compareWithMasterBtn.topAnchor.constraint(equalTo: previewMetaLabel.bottomAnchor, constant: 12),
            compareWithMasterBtn.leadingAnchor.constraint(equalTo: previewPane.leadingAnchor, constant: 10),
            compareWithMasterBtn.trailingAnchor.constraint(equalTo: previewPane.trailingAnchor, constant: -6),

            openSelectedBtn.topAnchor.constraint(equalTo: compareWithMasterBtn.bottomAnchor, constant: 8),
            openSelectedBtn.leadingAnchor.constraint(equalTo: previewPane.leadingAnchor, constant: 10),
            openSelectedBtn.widthAnchor.constraint(equalToConstant: 72),

            revealSelectedBtn.centerYAnchor.constraint(equalTo: openSelectedBtn.centerYAnchor),
            revealSelectedBtn.leadingAnchor.constraint(equalTo: openSelectedBtn.trailingAnchor, constant: 8),
            revealSelectedBtn.trailingAnchor.constraint(lessThanOrEqualTo: previewPane.trailingAnchor, constant: -6)
        ])
    }

    private func buildDupTableContextMenu() -> NSMenu {
        let menu = NSMenu(title: L("去重列表操作", "Dedupe List Actions"))
        let entries: [(String, Selector)] = [
            (L("勾选所选项（保留每组至少 1 项）", "Check Selected (Keep at Least 1 per Group)"), #selector(ctxMarkSelected)),
            (L("取消勾选所选项", "Uncheck Selected"), #selector(ctxUnmarkSelected)),
            (L("快速预览所选项 (Space)", "Quick Look Selected (Space)"), #selector(ctxQuickLookSelected)),
            (L("在系统位置显示", "Reveal in System"), #selector(ctxRevealSelected))
        ]
        for (title, sel) in entries {
            let mi = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            mi.target = self
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        let ignoreItem = NSMenuItem(title: L("忽略所在目录（下次扫描排除）", "Ignore Parent Folder (Exclude Next Scan)"), action: #selector(ctxIgnoreParentFolder), keyEquivalent: "")
        ignoreItem.target = self
        menu.addItem(ignoreItem)
        return menu
    }

    private func buildSelectionAssistantMenu() {
        assistantPopup.removeAllItems()
        assistantPopup.addItem(withTitle: L("智能勾选助手 ▾", "Smart Select ▾"))
        let entries: [(String, Int)] = [
            (L("每组保留最高画质 / 最大分辨率（推荐）", "Keep Highest Quality / Resolution per Group (Recommended)"), 1),
            (L("每组保留体积最大", "Keep Largest File per Group"), 2),
            (L("每组保留体积最小", "Keep Smallest File per Group"), 3),
            (L("每组保留最新修改", "Keep Most Recently Modified per Group"), 4),
            (L("每组保留最早修改", "Keep Oldest Modified per Group"), 5),
            (L("每组保留路径最短 / 层级最浅", "Keep Shortest Path / Shallowest per Group"), 6),
            (L("每组保留路径最深", "Keep Deepest Path per Group"), 7),
            (L("优先保留指定文件夹内的副本…", "Prefer Keeping Copies in Specific Folder…"), 8),
            (L("优先勾选指定文件夹内的副本…", "Prefer Checking Copies in Specific Folder…"), 9),
            (L("清空全部勾选", "Clear All Checks"), 10)
        ]
        for (title, tag) in entries {
            let mi = NSMenuItem(title: title, action: #selector(applyAssistantRule(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = tag
            assistantPopup.menu?.addItem(mi)
        }
    }

    // MARK: - Tab & Control Sync

    private func syncTabVisibility() {
        let seg = modeControl.selectedSegment
        usageContainer.isHidden = (seg != 0)
        dupContainer.isHidden = (seg != 1)
        radarView.isHidden = (seg != 2)
        if seg != 0 && seg != 1 {
            teardownQuickLookIfOwned()
        }
    }

    private func currentDupMode() -> DuplicateScanMode {
        let idx = max(0, min(DuplicateScanMode.allCases.count - 1, dupModePopup.indexOfSelectedItem))
        return DuplicateScanMode.allCases[idx]
    }

    private func syncDupModeControls() {
        let mode = currentDupMode()
        let isSimilarImg = (mode == .similarImages)
        let hasSimSlider = (mode == .similarImages || mode == .similarVideos)
        imgAlgoPopup.isHidden = !isSimilarImg
        simLabel.isHidden = !hasSimSlider
        simSlider.isHidden = !hasSimSlider
        apfsCloneBtn.isHidden = (mode != .exactFiles)
        if !isScanningDuplicates && lastReport == nil {
            dupStatusLabel.stringValue = mode.shortDescription
        }
    }

    private func refreshRootsLabel() {
        let names = scanRoots.map { ($0.path as NSString).abbreviatingWithTildeInPath }
        let ignoreSuffix = excludedRoots.isEmpty ? "" : L("（已忽略 \(excludedRoots.count) 个目录）", " (\(excludedRoots.count) ignored)")
        rootsLabel.stringValue = L("扫描范围（\(scanRoots.count) 个目录）\(ignoreSuffix)：", "Scan Scope (\(scanRoots.count) folders)\(ignoreSuffix):") + names.joined(separator: "  +  ")
        var tipLines = [L("扫描目录：", "Scan Folders:")] + names
        if !excludedRoots.isEmpty {
            tipLines.append("")
            tipLines.append(L("忽略目录（扫描时自动跳过）：", "Ignored Folders (skipped during scan):"))
            tipLines.append(contentsOf: excludedRoots.map { ($0.path as NSString).abbreviatingWithTildeInPath })
        }
        rootsLabel.toolTip = tipLines.joined(separator: "\n")
        if let first = scanRoots.first {
            window?.title = scanRoots.count == 1
                ? L("存储分析中心 — \(first.lastPathComponent)", "Storage Center — \(first.lastPathComponent)")
                : L("存储分析中心 — \(first.lastPathComponent) 等 \(scanRoots.count) 个目录", "Storage Center — \(first.lastPathComponent) + \(scanRoots.count) folders")
        }
        rebuildManageRootsMenu()
    }

    private func rebuildManageRootsMenu() {
        manageRootsPopup.removeAllItems()
        manageRootsPopup.addItem(withTitle: excludedRoots.isEmpty ? L("范围管理 ▾", "Scope ▾") : L("范围/忽略(\(excludedRoots.count)) ▾", "Scope/Ignored (\(excludedRoots.count)) ▾"))
        for (idx, root) in scanRoots.enumerated() {
            let title = L("移除扫描目录「\(root.lastPathComponent)」", "Remove Scan Folder \"\(root.lastPathComponent)\"")
            let mi = NSMenuItem(title: title, action: #selector(removeScanRootAtTag(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = idx
            mi.isEnabled = scanRoots.count > 1
            manageRootsPopup.menu?.addItem(mi)
        }
        manageRootsPopup.menu?.addItem(.separator())
        let addIgnore = NSMenuItem(title: L("+ 添加忽略目录（扫描时排除）…", "+ Add Ignored Folder (Exclude from Scan)…"), action: #selector(addExcludedRoot), keyEquivalent: "")
        addIgnore.target = self
        manageRootsPopup.menu?.addItem(addIgnore)
        for (idx, dir) in excludedRoots.enumerated() {
            let title = L("取消忽略「\(dir.lastPathComponent)」", "Stop Ignoring \"\(dir.lastPathComponent)\"")
            let mi = NSMenuItem(title: title, action: #selector(removeExcludedRootAtTag(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = idx
            mi.toolTip = dir.path
            manageRootsPopup.menu?.addItem(mi)
        }
        if !excludedRoots.isEmpty {
            let clearIgnore = NSMenuItem(title: L("清空全部忽略目录", "Clear All Ignored Folders"), action: #selector(clearExcludedRoots), keyEquivalent: "")
            clearIgnore.target = self
            manageRootsPopup.menu?.addItem(clearIgnore)
        }
        manageRootsPopup.menu?.addItem(.separator())
        let resetItem = NSMenuItem(title: L("重置为初始目录（\(initialRootURL.lastPathComponent)）", "Reset to Initial Folder (\(initialRootURL.lastPathComponent))"), action: #selector(resetScanRoots), keyEquivalent: "")
        resetItem.target = self
        manageRootsPopup.menu?.addItem(resetItem)
    }

    private static let excludedRootsDefaultsKey = "com.nickel9740.prism.dupExcludedRoots.v1"

    private static func loadExcludedRoots() -> [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: excludedRootsDefaultsKey) ?? []
        return paths.map { URL(fileURLWithPath: $0).standardizedFileURL }
    }

    private func saveExcludedRoots() {
        UserDefaults.standard.set(excludedRoots.map(\.path), forKey: Self.excludedRootsDefaultsKey)
    }

    @objc private func addExcludedRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = scanRoots.first ?? initialRootURL
        panel.prompt = L("设为忽略目录", "Add to Ignored Folders")
        if panel.runModal() == .OK {
            var added = 0
            for u in panel.urls {
                let std = u.standardizedFileURL
                if !excludedRoots.contains(std) {
                    excludedRoots.append(std)
                    added += 1
                }
            }
            if added > 0 {
                saveExcludedRoots()
                refreshRootsLabel()
                dupStatusLabel.stringValue = L("已添加 \(added) 个忽略目录（共 \(excludedRoots.count) 个），下次扫描将自动排除", "Added \(added) ignored folders (\(excludedRoots.count) total); excluded from next scan")
            }
        }
    }

    @objc private func removeExcludedRootAtTag(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0, idx < excludedRoots.count else { return }
        excludedRoots.remove(at: idx)
        saveExcludedRoots()
        refreshRootsLabel()
    }

    @objc private func clearExcludedRoots() {
        excludedRoots.removeAll()
        saveExcludedRoots()
        refreshRootsLabel()
        dupStatusLabel.stringValue = L("已清空全部忽略目录", "Cleared all ignored folders")
    }

    // MARK: - Actions

    @objc private func modeSwitched() {
        syncTabVisibility()
        if modeControl.selectedSegment == 0 && usageSnapshot == nil && !isScanningUsage {
            runUsageScan()
        } else if modeControl.selectedSegment == 2 {
            radarView.startInitialScanIfNeeded()
        }
    }

    @objc private func closeWin() { window?.close() }

    @objc private func rescanUsage() { toggleUsageScan() }

    @objc private func changeUsageRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = usageRootURL
        panel.prompt = L("分析此目录", "Analyze This Folder")
        if panel.runModal() == .OK, let picked = panel.url?.standardizedFileURL {
            usageRootURL = picked
            usageRootPathLabel.stringValue = (picked.path as NSString).abbreviatingWithTildeInPath
            usageRootPathLabel.toolTip = picked.path
            scanRoots = [picked]
            refreshRootsLabel()
            runUsageScan()
        }
    }

    @objc private func replaceScanRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = scanRoots.first ?? initialRootURL
        panel.prompt = L("设为扫描范围", "Set as Scan Scope")
        if panel.runModal() == .OK && !panel.urls.isEmpty {
            scanRoots = panel.urls.map(\.standardizedFileURL)
            if let first = scanRoots.first { usageRootURL = first }
            refreshRootsLabel()
            if !isScanningDuplicates {
                dupStatusLabel.stringValue = L("已更换扫描范围（\(scanRoots.count) 个目录），点击「开始扫描」立即开始", "Updated scan scope (\(scanRoots.count) folders). Click \"Start Scan\" to begin")
            }
        }
    }

    @objc private func addScanRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = scanRoots.first ?? initialRootURL
        panel.prompt = L("加入扫描范围", "Add to Scan Scope")
        if panel.runModal() == .OK {
            for u in panel.urls {
                let std = u.standardizedFileURL
                if !scanRoots.contains(std) { scanRoots.append(std) }
            }
            refreshRootsLabel()
        }
    }

    @objc private func removeScanRootAtTag(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard scanRoots.count > 1, idx >= 0, idx < scanRoots.count else { return }
        scanRoots.remove(at: idx)
        refreshRootsLabel()
    }

    @objc private func resetScanRoots() {
        scanRoots = [initialRootURL]
        usageRootURL = initialRootURL
        refreshRootsLabel()
    }

    @objc private func dupViewModeSwitched() {
        let isSideBySide = (dupViewModeControl.selectedSegment == 1)
        dupSplitView.isHidden = isSideBySide
        sideBySideView.isHidden = !isSideBySide
        if isSideBySide {
            let targetGroupIdx = currentSelectedGroupIndex() ?? 0
            sideBySideView.updateData(groups: filteredGroups, markedIDs: markedIDs, preferredGroupIndex: targetGroupIdx)
            window?.makeFirstResponder(sideBySideView)
        } else {
            dupTableView.reloadData()
            window?.makeFirstResponder(dupTableView)
        }
        refreshQuickLookIfVisible()
    }

    @objc private func dupModeChanged() {
        syncDupModeControls()
    }

    @objc private func simSliderChanged() {
        let pct = Int((simSlider.doubleValue * 100.0).rounded())
        simLabel.stringValue = L("相似度 \(pct)%", "Similarity \(pct)%")
        guard let report = lastReport,
              !isScanningDuplicates,
              (report.mode == .similarImages || report.mode == .similarVideos) else { return }
        rebuildFilteredAndFlattenedRows()
        updateMarkedSummaryUI()
        let basePct = Int((report.scannedThreshold * 100.0).rounded())
        if simSlider.doubleValue < report.scannedThreshold - 0.005 {
            dupStatusLabel.stringValue = L("当前阈值 \(pct)% 低于本次扫描基准（\(basePct)%）：需点击「开始扫描」以发现更低相似度匹配", "Threshold \(pct)% is below scan baseline (\(basePct)%): click \"Start Scan\" to find lower-similarity matches")
        } else {
            let liveGroups = thresholdFilteredGroups()
            let liveItems = liveGroups.reduce(0) { $0 + $1.items.count }
            let reclaim = ByteCountFormatter.string(fromByteCount: liveGroups.reduce(0) { $0 + $1.reclaimableBytes }, countStyle: .file)
            dupStatusLabel.stringValue = L("实时筛选（≥\(pct)%）：\(liveGroups.count) 组 / \(liveItems) 项重复，预计可释放 \(reclaim)（扫描基准 \(basePct)%，无需重扫）", "Live filter (≥\(pct)%): \(liveGroups.count) groups / \(liveItems) duplicates, ~\(reclaim) reclaimable (baseline \(basePct)%, no rescan needed)")
        }
    }

    @objc private func toggleDuplicateScan() {
        if isScanningDuplicates {
            dupScanGeneration += 1
            activeDupTask?.cancel()
            activeDupTask = nil
            isScanningDuplicates = false
            scanActionBtn.title = L("开始扫描", "Start Scan")
            dupProgressBar.stopAnimation(nil)
            dupProgressBar.isHidden = true
            dupStatusLabel.stringValue = L("已停止扫描", "Scan stopped")
            if let tid = activeDupStatusTaskID {
                Self.taskRegistry.removeValue(forKey: tid)
                StatusBarTaskItem.post(StatusBarTaskItem(
                    id: tid, kind: L("智能去重", "Smart Dedupe"), title: L("智能去重扫描", "Smart Dedupe Scan"), detail: L("已停止", "Stopped"),
                    fraction: 1.0, isFinished: true, tone: .warning
                ))
                activeDupStatusTaskID = nil
            }
            updateMarkedSummaryUI()
            return
        }
        runSmartDuplicateScan()
    }

    @objc private func toggleUsageScan() {
        if isScanningUsage {
            usageScanGeneration += 1
            usageCancelToken?.cancel()
            usageCancelToken = nil
            activeUsageTask?.cancel()
            activeUsageTask = nil
            isScanningUsage = false
            usageActionBtn.title = L("刷新", "Refresh")
            usageStatusLabel.stringValue = L("已停止磁盘空间扫描", "Disk usage scan stopped")
            if let tid = activeUsageStatusTaskID {
                Self.taskRegistry.removeValue(forKey: tid)
                StatusBarTaskItem.post(StatusBarTaskItem(
                    id: tid, kind: L("磁盘分析", "Disk Analysis"), title: L("磁盘空间透视", "Disk Usage Analysis"),
                    detail: L("已停止", "Stopped"), fraction: 1.0, isFinished: true, tone: .warning
                ))
                activeUsageStatusTaskID = nil
            }
            updateUsageActionButtons()
            return
        }
        runUsageScan(bypassCache: true)
    }

    private func usageMetricBytes(for node: FastScanNode) -> Int64 {
        usageSizeMetricControl.selectedSegment == 1
            ? (node.logicalBytes > 0 ? node.logicalBytes : node.allocBytes)
            : (node.allocBytes > 0 ? node.allocBytes : node.logicalBytes)
    }

    private func usageMetricBytes(for bucket: FastScanTypeBucket) -> Int64 {
        usageSizeMetricControl.selectedSegment == 1
            ? (bucket.logicalBytes > 0 ? bucket.logicalBytes : bucket.allocBytes)
            : (bucket.allocBytes > 0 ? bucket.allocBytes : bucket.logicalBytes)
    }

    @objc private func usageUpperModeSwitched() {
        let showTop = (usageUpperModeControl.selectedSegment == 1)
        usageOutlineScroll.isHidden = showTop
        usageTopFilesScroll.isHidden = !showTop
        updateUsageActionButtons()
    }

    @objc private func usageSizeMetricSwitched() {
        usageTreemapView.sizeMetric = (usageSizeMetricControl.selectedSegment == 1) ? .logical : .allocated
        applyUsageFilter()
    }

    @objc private func usageColorModeSwitched() {
        usageTreemapView.colorMode = (usageColorModeControl.selectedSegment == 1) ? .byDepth : .byCategory
    }

    @objc private func toggleUsageTypesSidebar() {
        usageTypesSidebarVisible = (usageToggleTypesBtn.state == .on)
        usageTypesScroll.isHidden = !usageTypesSidebarVisible
        usageUpperSplitView.adjustSubviews()
        if usageTypesSidebarVisible {
            let w = usageUpperSplitView.bounds.width
            if w > 200 {
                usageUpperSplitView.setPosition(round(w * 0.72), ofDividerAt: 0)
            }
        }
    }

    @objc private func usageTypesTableClicked() {
        let row = usageTypesTableView.clickedRow >= 0 ? usageTypesTableView.clickedRow : usageTypesTableView.selectedRow
        guard row >= 0, row < usageFilteredTypes.count else {
            clearUsageExtensionHighlight()
            return
        }
        let ext = usageFilteredTypes[row].ext
        if usageTreemapView.highlightedExtension?.lowercased() == ext.lowercased() {
            clearUsageExtensionHighlight()
        } else {
            usageTreemapView.highlightedExtension = ext
            usageHighlightPillBtn.title = L("已高亮后缀: \(ext) ×", "Highlighted: \(ext) ×")
            usageHighlightPillBtn.isHidden = false
            usageTypesTableView.reloadData()
        }
    }

    @objc private func clearUsageExtensionHighlight() {
        usageTreemapView.highlightedExtension = nil
        usageHighlightPillBtn.isHidden = true
        usageTypesTableView.deselectAll(nil)
        usageTypesTableView.reloadData()
    }

    @objc private func usageNavigateUpLevel() {
        guard let root = usageSnapshot?.root, let current = usageCurrentNode, current.path != root.path else { return }
        let parentPath = (current.path as NSString).deletingLastPathComponent
        if let parent = root.node(atPath: parentPath) {
            navigateUsage(to: parent)
        } else {
            navigateUsage(to: root)
        }
    }

    private func selectOutlineItem(path: String) {
        guard usageUpperModeControl.selectedSegment == 0 else { return }
        func findAndExpand(in boxes: [UsageOutlineNodeBox], targetPath: String) -> UsageOutlineNodeBox? {
            for box in boxes {
                if box.node.path == targetPath { return box }
                let prefix = box.node.path == "/" ? "/" : (box.node.path + "/")
                if targetPath.hasPrefix(prefix), box.node.isDirectory {
                    if box.children == nil {
                        box.children = box.node.children.map { UsageOutlineNodeBox(node: $0, parent: box) }
                    }
                    usageOutlineView.expandItem(box)
                    if let found = findAndExpand(in: box.children ?? [], targetPath: targetPath) {
                        return found
                    }
                }
            }
            return nil
        }
        if let targetBox = findAndExpand(in: usageOutlineRootBoxes, targetPath: path) {
            let row = usageOutlineView.row(forItem: targetBox)
            if row >= 0 {
                usageOutlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                usageOutlineView.scrollRowToVisible(row)
            }
        }
    }

    private func rebuildUsageOutlineRoots(filterQuery q: String) {
        let baseNodes = usageCurrentNode?.children ?? []
        let sorted = baseNodes.sorted { usageMetricBytes(for: $0) > usageMetricBytes(for: $1) }
        let filtered: [FastScanNode]
        if q.isEmpty {
            filtered = sorted
        } else {
            filtered = sorted.filter { $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q) }
        }
        usageOutlineRootBoxes = filtered.map { UsageOutlineNodeBox(node: $0, parent: nil) }
        usageOutlineView.reloadData()
    }

    private func navigateUsage(to node: FastScanNode) {
        usageCurrentNode = node
        usageTreemapView.setRoot(node, selectedPath: nil)
        rebuildUsageBreadcrumb()
        applyUsageFilter()
        updateUsageActionButtons()
    }

    private func rebuildUsageBreadcrumb() {
        for v in usageBreadcrumbStack.arrangedSubviews {
            usageBreadcrumbStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let root = usageSnapshot?.root, let current = usageCurrentNode else {
            usageUpLevelBtn.isEnabled = false
            return
        }
        usageUpLevelBtn.isEnabled = (current.path != root.path)

        var trail: [FastScanNode] = [root]
        if current.path != root.path {
            let rootPrefix = root.path == "/" ? "/" : (root.path + "/")
            if current.path.hasPrefix(rootPrefix) {
                let rel = String(current.path.dropFirst(rootPrefix.count))
                let parts = rel.split(separator: "/").map(String.init)
                var cursor = root
                for part in parts {
                    if let next = cursor.children.first(where: { $0.name == part && $0.isDirectory }) {
                        trail.append(next)
                        cursor = next
                    } else {
                        break
                    }
                }
            }
        }

        for (idx, item) in trail.enumerated() {
            if idx > 0 {
                let sep = NSTextField(labelWithString: "›")
                sep.font = .systemFont(ofSize: 12, weight: .medium)
                sep.textColor = .tertiaryLabelColor
                usageBreadcrumbStack.addArrangedSubview(sep)
            }
            let btn = NSButton(title: item.name, target: self, action: #selector(usageBreadcrumbClicked(_:)))
            btn.bezelStyle = .recessed
            btn.controlSize = .small
            btn.font = .systemFont(ofSize: 11.5, weight: idx == trail.count - 1 ? .semibold : .regular)
            btn.toolTip = item.path
            btn.identifier = NSUserInterfaceItemIdentifier(item.path)
            usageBreadcrumbStack.addArrangedSubview(btn)
        }
    }

    @objc private func usageBreadcrumbClicked(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue,
              let target = usageSnapshot?.root.node(atPath: path) else { return }
        navigateUsage(to: target)
    }

    private func applyUsageFilter() {
        let q = usageSearchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let baseTypes = (usageSnapshot?.extensions ?? []).sorted { usageMetricBytes(for: $0) > usageMetricBytes(for: $1) }
        let baseTop = usageSnapshot?.topFiles ?? []

        if q.isEmpty {
            usageFilteredTypes = baseTypes
            usageFilteredTopFiles = baseTop
        } else {
            usageFilteredTypes = baseTypes.filter {
                $0.ext.lowercased().contains(q) || $0.category.localizedName.lowercased().contains(q)
            }
            usageFilteredTopFiles = baseTop.filter {
                $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q)
            }
        }
        rebuildUsageOutlineRoots(filterQuery: q)
        usageTypesTableView.reloadData()
        usageTopFilesTableView.reloadData()
    }

    private func runUsageScan(bypassCache: Bool = false) {
        usageScanGeneration += 1
        let gen = usageScanGeneration
        usageCancelToken?.cancel()
        activeUsageTask?.cancel()
        if let oldID = activeUsageStatusTaskID {
            Self.taskRegistry.removeValue(forKey: oldID)
            StatusBarTaskItem.dismiss(id: oldID)
        }

        let url = usageRootURL
        if !bypassCache, let cachedSnap = DiskAnalysisScanCache.shared.snapshot(for: url.path) {
            self.isScanningUsage = false
            self.usageCancelToken = nil
            self.usageActionBtn.title = L("刷新", "Refresh")
            self.usageSnapshot = cachedSnap
            self.navigateUsage(to: cachedSnap.root)
            self.usageStatusLabel.stringValue = String(
                format: L("⚡ 缓存命中 · 总占用：%@ ｜ %lld 文件 / %lld 目录（0.00s，点「刷新」重扫）", "⚡ Cache Hit · Total: %@ | %lld files / %lld folders (0.00s, click Refresh to rescan)"),
                cachedSnap.formattedTotalSize,
                cachedSnap.totalFiles,
                cachedSnap.totalDirs
            )
            self.updateUsageActionButtons()
            return
        }

        let token = FastScanCancelToken()
        usageCancelToken = token
        isScanningUsage = true
        usageActionBtn.title = L("停止", "Stop")
        updateUsageActionButtons()

        let taskID = "disk-usage-\(UUID().uuidString)"
        activeUsageStatusTaskID = taskID
        Self.taskRegistry[taskID] = WeakSheetBox(self)
        usageStatusLabel.stringValue = L("正在极速透视 \(url.path)…", "Fast-scanning \(url.path)…")
        StatusBarTaskItem.post(StatusBarTaskItem(
            id: taskID, kind: L("磁盘分析", "Disk Analysis"), title: L("磁盘空间透视", "Disk Usage Analysis"),
            detail: url.lastPathComponent, fraction: -1.0,
            isFinished: false, canCancel: true, canOpenWindow: true, tone: .loading
        ))

        final class ProgressThrottle: @unchecked Sendable {
            private let lock = NSLock()
            private var lastTime: TimeInterval = 0
            func shouldEmit(minInterval: TimeInterval) -> Bool {
                let now = CFAbsoluteTimeGetCurrent()
                lock.lock()
                defer { lock.unlock() }
                if now - lastTime < minInterval { return false }
                lastTime = now
                return true
            }
        }
        let throttle = ProgressThrottle()
        let onProgress: @Sendable (UInt64, UInt64, String) -> Void = { [weak self] files, bytes, _ in
            guard throttle.shouldEmit(minInterval: 0.12) else { return }
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
            Task { @MainActor [weak self] in
                guard let self, self.usageScanGeneration == gen, self.isScanningUsage else { return }
                self.usageStatusLabel.stringValue = L("已扫描 \(files) 个文件 · \(sizeText)…", "Scanned \(files) files · \(sizeText)…")
            }
        }

        activeUsageTask = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () -> FastScanSnapshot? in
                FastDiskScanner.scan(url: url, staySameVolume: true, cancelToken: token, onProgress: onProgress)
            }
            let snapshot = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                token.cancel()
                worker.cancel()
            }
            guard let self, !Task.isCancelled, self.usageScanGeneration == gen else { return }
            self.isScanningUsage = false
            self.usageCancelToken = nil
            self.usageActionBtn.title = L("刷新", "Refresh")

            guard let snapshot else {
                self.usageStatusLabel.stringValue = L("无法扫描该目录（可能为仅云端占位或无权限）", "Unable to scan folder (cloud-only placeholder or no permission)")
                Self.taskRegistry.removeValue(forKey: taskID)
                StatusBarTaskItem.dismiss(id: taskID)
                self.activeUsageStatusTaskID = nil
                self.updateUsageActionButtons()
                return
            }

            self.usageSnapshot = snapshot
            self.navigateUsage(to: snapshot.root)

            let elapsedSec = max(0.001, snapshot.elapsedMs / 1000.0)
            let rate = Int((Double(snapshot.totalFiles) / elapsedSec).rounded())
            let permSuffix = snapshot.permissionErrors > 0
                ? L(" ｜ 跳过受限 \(snapshot.permissionErrors) 处", " | \(snapshot.permissionErrors) restricted skipped")
                : ""
            self.usageStatusLabel.stringValue = String(
                format: L("总占用：%@ ｜ %lld 文件 / %lld 目录 ｜ %.2fs（%d 项/秒）%@", "Total: %@ | %lld files / %lld folders | %.2fs (%d items/s)%@"),
                snapshot.formattedTotalSize,
                snapshot.totalFiles,
                snapshot.totalDirs,
                elapsedSec,
                rate,
                permSuffix
            )

            let wasInactive = !(self.window?.isKeyWindow ?? false)
            StatusBarTaskItem.post(StatusBarTaskItem(
                id: taskID, kind: L("磁盘分析", "Disk Analysis"), title: L("磁盘空间透视", "Disk Usage Analysis"),
                detail: L("\(url.lastPathComponent) · \(snapshot.formattedTotalSize)（\(rate) 项/秒）", "\(url.lastPathComponent) · \(snapshot.formattedTotalSize) (\(rate) items/s)"),
                completed: Int(clamping: snapshot.totalFiles), total: Int(clamping: snapshot.totalFiles), fraction: 1.0,
                isFinished: true, canOpenWindow: true, keepUntilDismissed: wasInactive, tone: .success
            ))
            if !wasInactive {
                Self.taskRegistry.removeValue(forKey: taskID)
                self.activeUsageStatusTaskID = nil
            }
            self.updateUsageActionButtons()
        }
    }

    private func runSmartDuplicateScan() {
        dupScanGeneration += 1
        let gen = dupScanGeneration
        activeDupTask?.cancel()

        let shouldBypassCache = (lastReport != nil)
        let mode = currentDupMode()
        let algoIdx = max(0, min(SimilarImageAlgorithm.allCases.count - 1, imgAlgoPopup.indexOfSelectedItem))
        let config = DuplicateScanConfig(
            roots: scanRoots,
            excludedRoots: excludedRoots,
            mode: mode,
            similarityThreshold: simSlider.doubleValue,
            imageAlgorithm: SimilarImageAlgorithm.allCases[algoIdx],
            minimumFileSize: 1,
            ignoreHiddenFiles: true,
            ignoreSystemJunk: true,
            bypassScanCache: shouldBypassCache
        )

        isScanningDuplicates = true
        scanActionBtn.title = L("停止扫描", "Stop Scan")
        dupProgressBar.isHidden = false
        dupProgressBar.isIndeterminate = true
        dupProgressBar.startAnimation(nil)
        dupStatusLabel.stringValue = L("正在启动「\(mode.displayTitle)」扫描…", "Starting \"\(mode.displayTitle)\" scan…")
        lastReport = nil
        filteredGroups = []
        flattenedRows = []
        markedIDs.removeAll()
        collapsedGroupIDs.removeAll()
        dupTableView.reloadData()
        sideBySideView.updateData(groups: [], markedIDs: [])
        updateMarkedSummaryUI()

        if let oldID = activeDupStatusTaskID {
            Self.taskRegistry.removeValue(forKey: oldID)
            StatusBarTaskItem.dismiss(id: oldID)
        }
        let taskID = "smart-dup-\(UUID().uuidString)"
        activeDupStatusTaskID = taskID
        Self.taskRegistry[taskID] = WeakSheetBox(self)
        let scanStart = Date()
        var currentStageName = ""
        var stageStart = scanStart
        var lastStatusBarPost = Date.distantPast
        StatusBarTaskItem.post(StatusBarTaskItem(
            id: taskID, kind: L("智能去重", "Smart Dedupe"), title: L("智能去重（\(mode.displayTitle)）", "Smart Dedupe (\(mode.displayTitle))"),
            detail: L("正在扫描 \(scanRoots.first?.lastPathComponent ?? "")…", "Scanning \(scanRoots.first?.lastPathComponent ?? "")…"),
            fraction: -1.0, isFinished: false, canCancel: true, canOpenWindow: true, tone: .media
        ))

        activeDupTask = Task { @MainActor [weak self] in
            let progressHandler: @Sendable (DuplicateScanProgress) -> Void = { [weak self] prog in
                Task { @MainActor [weak self] in
                    guard let self, self.dupScanGeneration == gen else { return }
                    if prog.stage != currentStageName {
                        currentStageName = prog.stage
                        stageStart = Date()
                    }
                    let elapsed = max(0.05, Date().timeIntervalSince(stageStart))
                    let rate = prog.scannedCount > 0 ? Int((Double(prog.scannedCount) / elapsed).rounded()) : 0
                    let rateSuffix = rate > 0 ? L(" · \(rate) 项/秒", " · \(rate) items/s") : ""
                    if prog.totalCount > 0 {
                        self.dupProgressBar.isIndeterminate = false
                        self.dupProgressBar.doubleValue = prog.fraction
                        let pct = Int((prog.fraction * 100.0).rounded())
                        self.dupStatusLabel.stringValue = "\(prog.stage)：\(prog.scannedCount)/\(prog.totalCount)（\(pct)%\(rateSuffix)）"
                    } else {
                        self.dupStatusLabel.stringValue = "\(prog.stage)：\(prog.detail)\(rateSuffix)"
                    }
                    let now = Date()
                    if now.timeIntervalSince(lastStatusBarPost) >= 0.12 {
                        lastStatusBarPost = now
                        let barDetail = prog.totalCount > 0
                            ? "\(prog.stage) \(prog.scannedCount)/\(prog.totalCount)\(rateSuffix)"
                            : "\(prog.stage)\(rateSuffix)"
                        StatusBarTaskItem.post(StatusBarTaskItem(
                            id: taskID, kind: L("智能去重", "Smart Dedupe"), title: L("智能去重（\(mode.displayTitle)）", "Smart Dedupe (\(mode.displayTitle))"),
                            detail: barDetail, completed: prog.scannedCount, total: prog.totalCount,
                            fraction: prog.totalCount > 0 ? prog.fraction : -1.0,
                            isFinished: false, canCancel: true, canOpenWindow: true, tone: .media
                        ))
                    }
                }
            }
            let worker = Task.detached(priority: .userInitiated) {
                await SmartDuplicateEngine.scan(config: config, onProgress: progressHandler)
            }
            let report = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, !Task.isCancelled, self.dupScanGeneration == gen else { return }
            self.isScanningDuplicates = false
            self.scanActionBtn.title = L("开始扫描", "Start Scan")
            self.dupProgressBar.stopAnimation(nil)
            self.dupProgressBar.isIndeterminate = false
            self.dupProgressBar.doubleValue = 1.0
            self.dupProgressBar.isHidden = true
            self.lastReport = report

            // 扫描完成后默认套用「保留最高画质/最大分辨率」智能勾选，用户可随时更改或取消
            self.markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: report.groups, rule: .keepHighestQuality)
            self.rebuildFilteredAndFlattenedRows()

            let reclaimStr = ByteCountFormatter.string(fromByteCount: report.totalReclaimableBytes, countStyle: .file)
            let cloudHint = report.skippedCloudDatalessCount > 0 ? L("（已跳过 \(report.skippedCloudDatalessCount) 个仅云端占位）", " (skipped \(report.skippedCloudDatalessCount) cloud-only placeholders)") : ""
            let avgRate = report.elapsedSeconds > 0.001 ? Int((Double(report.totalScannedFiles) / report.elapsedSeconds).rounded()) : 0
            let rateStr = avgRate > 0 ? L(" · \(avgRate) 项/秒", " · \(avgRate) items/s") : ""
            self.dupStatusLabel.stringValue = String(
                format: L("扫描完成（%.2fs%@）：扫描 %d 项，检出 %d 组 / %d 项重复，预计可释放 %@%@", "Scan complete (%.2fs%@): scanned %d items, found %d groups / %d duplicates, ~%@ reclaimable%@"),
                report.elapsedSeconds,
                rateStr,
                report.totalScannedFiles,
                report.groups.count,
                report.totalDuplicateItems,
                reclaimStr,
                cloudHint
            )
            self.copyReportBtn.isEnabled = !report.groups.isEmpty
            self.updateMarkedSummaryUI()

            let wasInactive = !(self.window?.isKeyWindow ?? false)
            StatusBarTaskItem.post(StatusBarTaskItem(
                id: taskID, kind: L("智能去重", "Smart Dedupe"), title: L("智能去重已完成", "Smart Dedupe Complete"),
                detail: L("检出 \(report.groups.count) 组 / 可释放 \(reclaimStr)（\(String(format: "%.2fs", report.elapsedSeconds))\(rateStr)）", "Found \(report.groups.count) groups / \(reclaimStr) reclaimable (\(String(format: "%.2fs", report.elapsedSeconds))\(rateStr))"),
                completed: report.totalScannedFiles, total: report.totalScannedFiles,
                fraction: 1.0, isFinished: true, canOpenWindow: true,
                keepUntilDismissed: wasInactive, tone: .success
            ))
            if !wasInactive {
                Self.taskRegistry.removeValue(forKey: taskID)
                self.activeDupStatusTaskID = nil
            }
        }
    }

    /// 根据当前相似度滑块对内存中的扫描结果做实时二次上调筛选（无需重扫）
    private func thresholdFilteredGroups() -> [SmartDuplicateGroup] {
        guard let report = lastReport else { return [] }
        guard report.mode == .similarImages || report.mode == .similarVideos else { return report.groups }
        let liveThreshold = simSlider.doubleValue
        guard liveThreshold > report.scannedThreshold + 0.0005 else { return report.groups }
        return report.groups.compactMap { g in
            guard let master = g.items.first else { return nil }
            let qualified = g.items.dropFirst().filter { ($0.similarityToMaster ?? g.similarity) >= liveThreshold }
            guard !qualified.isEmpty else { return nil }
            let kept = [master] + qualified
            let topSim = qualified.compactMap(\.similarityToMaster).max() ?? g.similarity
            return SmartDuplicateGroup(
                id: g.id,
                mode: g.mode,
                similarity: topSim,
                matchReason: g.matchReason,
                items: kept
            )
        }
    }

    private func rebuildFilteredAndFlattenedRows() {
        let allGroups = thresholdFilteredGroups()
        // 实时阈值筛选后强制修复「每组至少保留 1 项」硬性不变量，防止滑块踢掉原保留项后把剩余组全删
        let enforced = DuplicateSelectionAssistant.enforceKeepAtLeastOnePerGroup(
            groups: allGroups,
            markedIDs: markedIDs
        )
        if enforced.autoUnmarkedCount > 0 {
            markedIDs = enforced.markedIDs
        }
        let q = filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            filteredGroups = allGroups
        } else {
            filteredGroups = allGroups.filter { g in
                g.items.contains {
                    $0.url.lastPathComponent.lowercased().contains(q)
                        || $0.url.deletingLastPathComponent().path.lowercased().contains(q)
                }
            }
        }
        var rows: [DupRowKind] = []
        for (gi, g) in filteredGroups.enumerated() {
            rows.append(.groupHeader(groupIndex: gi))
            if !collapsedGroupIDs.contains(g.id) {
                for ii in 0..<g.items.count {
                    rows.append(.member(groupIndex: gi, itemIndex: ii))
                }
            }
        }
        flattenedRows = rows
        lastClickedCheckboxRow = nil
        dupTableView.reloadData()
        sideBySideView.updateData(groups: filteredGroups, markedIDs: markedIDs)
    }

    public func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSSearchField) === filterField {
            rebuildFilteredAndFlattenedRows()
        } else if (obj.object as? NSSearchField) === usageSearchField {
            applyUsageFilter()
        }
    }

    @objc private func applyAssistantRule(_ sender: NSMenuItem) {
        let groups = filteredGroups.isEmpty ? thresholdFilteredGroups() : filteredGroups
        guard !groups.isEmpty else { return }
        switch sender.tag {
        case 1: markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: .keepHighestQuality)
        case 2: markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: .keepLargest)
        case 3: markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: .keepSmallest)
        case 4: markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: .keepNewest)
        case 5: markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: .keepOldest)
        case 6: markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: .keepShortestPath)
        case 7: markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: .keepLongestPath)
        case 8:
            if let folder = pickFolderForAssistant(prompt: L("选择优先保留的目录", "Choose Folder to Prefer Keeping")) {
                markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: .preferFolder(folder.path))
            }
        case 9:
            if let folder = pickFolderForAssistant(prompt: L("选择优先勾选清理的目录", "Choose Folder to Prefer Checking")) {
                markedIDs = DuplicateSelectionAssistant.computeMarkedIDs(groups: groups, rule: .markFolder(folder.path))
            }
        case 10:
            markedIDs.removeAll()
        default: break
        }
        dupTableView.reloadData()
        sideBySideView.updateData(groups: filteredGroups, markedIDs: markedIDs)
        updateMarkedSummaryUI()
    }

    private func pickFolderForAssistant(prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = scanRoots.first
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func allMarkedItems() -> [DuplicateCandidateItem] {
        // 所见即所删：批量操作始终作用于当前可见的 filteredGroups（包含实时相似度阈值与搜索过滤）
        return filteredGroups.flatMap(\.items).filter { markedIDs.contains($0.id) }
    }

    private func updateMarkedSummaryUI() {
        let items = allMarkedItems()
        let bytes = items.reduce(Int64(0)) { $0 + $1.fileSize }
        let sizeStr = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        markedSummaryLabel.stringValue = L("已勾选 \(items.count) 项 · 可释放 \(sizeStr)", "\(items.count) checked · \(sizeStr) reclaimable")
        let hasMarks = !items.isEmpty && !isScanningDuplicates && !isRunningBatchAction
        trashMarkedBtn.isEnabled = hasMarks
        replaceMarkedBtn.isEnabled = hasMarks && (lastReport?.mode != .duplicateFolders)
        moveMarkedBtn.isEnabled = hasMarks
        apfsCloneBtn.isEnabled = hasMarks && (lastReport?.mode == .exactFiles)
    }

    @objc private func trashMarkedAction() {
        guard !isRunningBatchAction else { return }
        let items = allMarkedItems()
        guard !items.isEmpty else { return }
        let sizeStr = ByteCountFormatter.string(fromByteCount: items.reduce(0) { $0 + $1.fileSize }, countStyle: .file)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("将已勾选的 \(items.count) 项重复项目移至废纸篓？", "Move \(items.count) checked duplicate items to Trash?")
        alert.informativeText = L("预计释放约 \(sizeStr)。全部项目均安全移入系统废纸篓，随时可按 ⌘Z 一键撤销恢复。", "Estimated space to reclaim: ~\(sizeStr). All items are moved safely to Trash and can be restored with ⌘Z Undo.")
        alert.addButton(withTitle: L("移至废纸篓", "Move to Trash"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isRunningBatchAction = true
        dupStatusLabel.stringValue = L("正在将 \(items.count) 项重复项目移入废纸篓…", "Moving \(items.count) duplicate items to Trash…")
        updateMarkedSummaryUI()
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<DuplicateBatchActionResult, Error>
            do {
                result = .success(try DuplicateBatchActionExecutor.trashMarked(items: items))
            } catch {
                result = .failure(error)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                defer {
                    self.isRunningBatchAction = false
                    self.updateMarkedSummaryUI()
                }
                switch result {
                case .success(let res):
                    self.pruneProcessedItems(res.processedIDs)
                    self.refreshQuickLookIfVisible()
                    let freed = ByteCountFormatter.string(fromByteCount: res.reclaimedBytes, countStyle: .file)
                    if res.errors.isEmpty {
                        self.dupStatusLabel.stringValue = L("已安全移入废纸篓 \(res.processedCount) 项，释放约 \(freed)（支持 ⌘Z 撤销恢复）", "Moved \(res.processedCount) items to Trash, reclaiming ~\(freed) (⌘Z Undo supported)")
                    } else {
                        self.dupStatusLabel.stringValue = L("已移入废纸篓 \(res.processedCount) 项（释放 \(freed)），\(res.errors.count) 项失败保留", "Moved \(res.processedCount) items to Trash (\(freed) reclaimed), \(res.errors.count) failed and kept")
                    }
                case .failure(let error):
                    NSAlert(error: error).runModal()
                }
            }
        }
    }

    @objc private func replaceMarkedAction() {
        guard !isRunningBatchAction, lastReport?.mode != .duplicateFolders else { return }
        let items = allMarkedItems()
        guard !items.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L("用同组保留项取代已勾选的 \(items.count) 项副本？", "Replace \(items.count) checked copies with each group's kept item?")
        alert.informativeText = L("被取代的旧文件将安全移入系统废纸篓，同时在原目录放置最优保留项的 APFS 写时复制克隆（自动沿用保留项扩展名以防格式错配）。全过程支持 ⌘Z 一键撤销恢复。", "Replaced files are moved safely to Trash and replaced in place with APFS copy-on-write clones of the kept primary item (matching its extension). Full ⌘Z Undo supported.")
        alert.addButton(withTitle: L("执行取代", "Replace Copies"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let targetGroups = filteredGroups
        let targetMarkedIDs = markedIDs
        isRunningBatchAction = true
        dupStatusLabel.stringValue = L("正在用保留项取代 \(items.count) 项重复副本…", "Replacing \(items.count) duplicate copies with kept items…")
        updateMarkedSummaryUI()
        Task.detached(priority: .userInitiated) { [weak self] in
            let res = DuplicateBatchActionExecutor.replaceMarkedWithKeepers(groups: targetGroups, markedIDs: targetMarkedIDs)
            await MainActor.run { [weak self] in
                guard let self else { return }
                defer {
                    self.isRunningBatchAction = false
                    self.updateMarkedSummaryUI()
                }
                self.pruneProcessedItems(res.processedIDs)
                self.refreshQuickLookIfVisible()
                if res.errors.isEmpty {
                    self.dupStatusLabel.stringValue = L("已用保留项安全取代 \(res.processedCount) 项副本（旧文件已入废纸篓，支持 ⌘Z 撤销）", "Replaced \(res.processedCount) copies safely (old files moved to Trash, ⌘Z Undo supported)")
                } else {
                    self.dupStatusLabel.stringValue = L("已取代 \(res.processedCount) 项，\(res.errors.count) 项跳过/失败：\(res.errors.first ?? "")", "Replaced \(res.processedCount) items, \(res.errors.count) skipped/failed: \(res.errors.first ?? "")")
                }
            }
        }
    }

    @objc private func moveMarkedAction() {
        guard !isRunningBatchAction else { return }
        let items = allMarkedItems()
        guard !items.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("移动到此文件夹", "Move to This Folder")
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        isRunningBatchAction = true
        updateMarkedSummaryUI()
        Task { @MainActor [weak self] in
            defer {
                self?.isRunningBatchAction = false
                self?.updateMarkedSummaryUI()
            }
            do {
                let res = try await DuplicateBatchActionExecutor.moveMarked(items: items, to: dest)
                guard let self else { return }
                self.pruneProcessedItems(res.processedIDs)
                if res.errors.isEmpty {
                    self.dupStatusLabel.stringValue = L("已移动 \(res.processedCount) 项重复文件至「\(dest.lastPathComponent)」（支持 ⌘Z 撤销）", "Moved \(res.processedCount) duplicates to \"\(dest.lastPathComponent)\" (⌘Z Undo supported)")
                } else {
                    self.dupStatusLabel.stringValue = L("已移动 \(res.processedCount) 项至「\(dest.lastPathComponent)」，\(res.errors.count) 项失败保留", "Moved \(res.processedCount) items to \"\(dest.lastPathComponent)\", \(res.errors.count) failed and kept")
                }
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    @objc private func apfsCloneDedupAction() {
        guard !isRunningBatchAction else { return }
        guard let report = lastReport, report.mode == .exactFiles else { return }
        let items = allMarkedItems()
        guard !items.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = L("对 \(items.count) 个精确重复文件执行 APFS 写时复制克隆去重？", "Run APFS copy-on-write clone deduplication on \(items.count) exact duplicates?")
        alert.informativeText = L("每个副本的原文件路径都会完整保留，底层通过 APFS clonefile 共享同一份物理数据块以立刻释放磁盘空间（替换前会二次校验 SHA-256，跨卷或非 APFS 卷将自动跳过）。", "All original paths remain intact while sharing physical data blocks via APFS clonefile (SHA-256 is re-verified before cloning; cross-volume or non-APFS items are skipped).")
        alert.addButton(withTitle: L("开始 APFS 克隆去重", "Start APFS Clone Dedupe"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let groups = filteredGroups
        let marks = markedIDs
        isRunningBatchAction = true
        updateMarkedSummaryUI()
        Task { @MainActor [weak self] in
            defer {
                self?.isRunningBatchAction = false
                self?.updateMarkedSummaryUI()
            }
            let res = await Task.detached(priority: .userInitiated) {
                DuplicateBatchActionExecutor.apfsCloneDedup(groups: groups, markedIDs: marks)
            }.value
            guard let self else { return }
            let freed = ByteCountFormatter.string(fromByteCount: res.reclaimedBytes, countStyle: .file)
            self.pruneProcessedItems(res.processedIDs)
            if res.errors.isEmpty {
                self.dupStatusLabel.stringValue = L("APFS 克隆去重完成：处理 \(res.processedCount) 项，释放约 \(freed)，跳过 \(res.skippedCount) 项", "APFS clone dedupe complete: \(res.processedCount) processed, ~\(freed) reclaimed, \(res.skippedCount) skipped")
            } else {
                self.dupStatusLabel.stringValue = L("APFS 克隆去重完成：处理 \(res.processedCount) 项（释放 \(freed)），跳过 \(res.skippedCount) 项，\(res.errors.count) 项失败", "APFS clone dedupe complete: \(res.processedCount) processed (\(freed) reclaimed), \(res.skippedCount) skipped, \(res.errors.count) failed")
            }
        }
    }

    @objc private func copyDuplicateReportAction() {
        guard let report = lastReport, !report.groups.isEmpty else { return }
        var lines: [String] = [
            L("=== Prism 智能去重报告 (\(report.mode.displayTitle)) ===", "=== Prism Smart Dedupe Report (\(report.mode.displayTitle)) ==="),
            L("检出 \(report.groups.count) 组 · 共 \(report.totalDuplicateItems) 项 · 预计可释放 \(ByteCountFormatter.string(fromByteCount: report.totalReclaimableBytes, countStyle: .file))", "Found \(report.groups.count) groups · \(report.totalDuplicateItems) items · ~\(ByteCountFormatter.string(fromByteCount: report.totalReclaimableBytes, countStyle: .file)) reclaimable"),
            ""
        ]
        for (idx, g) in report.groups.enumerated() {
            lines.append(L("[第 \(idx + 1) 组] \(g.items.count) 项 · 相似度 \(g.similarityPercentText) · \(g.matchReason)", "[Group \(idx + 1)] \(g.items.count) items · Similarity \(g.similarityPercentText) · \(g.matchReason)"))
            for item in g.items {
                let mark = markedIDs.contains(item.id) ? L("[已勾选]", "[Checked]") : L("[保留]", "[Keep]")
                lines.append("  \(mark) \(item.url.path) (\(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file)))")
            }
        }
        ClipboardHistoryService.shared.writePlainStringToPasteboard(lines.joined(separator: "\n"), suppressCapture: true)
        copyReportBtn.title = L("✓ 已复制", "✓ Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            self?.copyReportBtn.title = L("复制报告", "Copy Report")
        }
    }

    private func pruneProcessedItems(_ removedIDs: Set<String>) {
        guard let report = lastReport else { return }
        markedIDs.subtract(removedIDs)
        let newGroups: [SmartDuplicateGroup] = report.groups.compactMap { g in
            let remaining = g.items.filter { !removedIDs.contains($0.id) }
            guard remaining.count > 1 else { return nil }
            return SmartDuplicateGroup(id: g.id, mode: g.mode, similarity: g.similarity, matchReason: g.matchReason, items: remaining)
        }
        lastReport = DuplicateScanReport(
            mode: report.mode,
            groups: newGroups,
            totalScannedFiles: report.totalScannedFiles,
            skippedCloudDatalessCount: report.skippedCloudDatalessCount,
            elapsedSeconds: report.elapsedSeconds,
            wasCancelled: report.wasCancelled,
            scannedThreshold: report.scannedThreshold
        )
        selectedPreviewContext = nil
        updatePreviewPane(context: nil)
        rebuildFilteredAndFlattenedRows()
        updateMarkedSummaryUI()
    }

    // MARK: - Preview & Compare

    private func updatePreviewPane(context: (group: SmartDuplicateGroup, item: DuplicateCandidateItem)?) {
        selectedPreviewContext = context
        previewGeneration += 1
        let gen = previewGeneration
        guard let ctx = context else {
            previewImageView.image = nil
            previewNameLabel.stringValue = L("未选择文件", "No File Selected")
            previewMetaLabel.stringValue = L("点击左侧任意重复项查看缩略图、分辨率与路径详情", "Click any duplicate item on the left to inspect its thumbnail, resolution, and path")
            compareWithMasterBtn.isEnabled = false
            openSelectedBtn.isEnabled = false
            revealSelectedBtn.isEnabled = false
            return
        }

        let item = ctx.item
        previewNameLabel.stringValue = item.url.lastPathComponent
        let sizeStr = ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file)
        let dateStr = item.modificationDate.map { previewDateFormatter.string(from: $0) } ?? L("未知", "Unknown")
        var lines: [String] = []
        if let sim = item.similarityToMaster {
            if ctx.group.items.first?.id == item.id {
                lines.append(L("相似度：组内主项（基准 100%）", "Similarity: Group Primary (100% baseline)"))
            } else {
                let s = sim >= 0.9995 ? L("100%（完全一致）", "100% (Exact Match)") : String(format: "%.1f%%", sim * 100.0)
                lines.append(L("相似度：\(s)（与组内主项）", "Similarity: \(s) (vs. Group Primary)"))
            }
        }
        lines.append(L("大小：\(sizeStr)", "Size: \(sizeStr)"))
        lines.append(L("修改：\(dateStr)", "Modified: \(dateStr)"))
        if !item.mediaBadgeText.isEmpty { lines.append(L("参数：\(item.mediaBadgeText)", "Specs: \(item.mediaBadgeText)")) }
        lines.append(L("路径：\((item.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)", "Path: \((item.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)"))
        previewMetaLabel.stringValue = lines.joined(separator: "\n")

        openSelectedBtn.isEnabled = true
        revealSelectedBtn.isEnabled = true
        compareWithMasterBtn.isEnabled = (ctx.group.items.count > 1)

        previewImageView.image = NSWorkspace.shared.icon(forFile: item.url.path)
        let targetURL = item.url
        if !item.isDirectory && SmartDuplicateEngine.imageExtensions.contains(targetURL.pathExtension.lowercased()) {
            DispatchQueue.global(qos: .userInitiated).async {
                guard !CloudGuard.isDatalessOrSymlinkTargetDataless(targetURL),
                      let src = CGImageSourceCreateWithURL(targetURL as CFURL, nil) else { return }
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 960
                ]
                guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.previewGeneration == gen else { return }
                    self.previewImageView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
            }
        }
    }

    @objc private func compareSelectedWithMaster() {
        guard let ctx = selectedPreviewContext else { return }
        let peer = ctx.group.items.first(where: { !markedIDs.contains($0.id) && $0.id != ctx.item.id })
            ?? ctx.group.items.first(where: { $0.id != ctx.item.id })
        guard let other = peer else { return }
        PrismFileConflictPrompt.showStandaloneComparison(fileA: other.url, fileB: ctx.item.url)
    }

    @objc private func openPreviewItem() {
        guard let url = selectedPreviewContext?.item.url else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func revealPreviewItem() {
        guard let url = selectedPreviewContext?.item.url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func currentUsageSelectedURLAndName() -> (url: URL, name: String, isDir: Bool)? {
        if window?.firstResponder === usageTreemapView,
           let selPath = usageTreemapView.selectedPath,
           let node = usageSnapshot?.root.node(atPath: selPath) {
            return (URL(fileURLWithPath: node.path, isDirectory: node.isDirectory), node.name, node.isDirectory)
        }
        if usageUpperModeControl.selectedSegment == 1 {
            let r = usageTopFilesTableView.selectedRow
            if r >= 0, r < usageFilteredTopFiles.count {
                let item = usageFilteredTopFiles[r]
                return (URL(fileURLWithPath: item.path, isDirectory: false), item.name, false)
            }
        } else {
            let row = usageOutlineView.selectedRow
            if row >= 0, let box = usageOutlineView.item(atRow: row) as? UsageOutlineNodeBox {
                let node = box.node
                return (URL(fileURLWithPath: node.path, isDirectory: node.isDirectory), node.name, node.isDirectory)
            }
        }
        if let selPath = usageTreemapView.selectedPath, let node = usageSnapshot?.root.node(atPath: selPath) {
            return (URL(fileURLWithPath: node.path, isDirectory: node.isDirectory), node.name, node.isDirectory)
        }
        return nil
    }

    private func updateUsageActionButtons() {
        let hasSel = currentUsageSelectedURLAndName() != nil
        usageRevealPrismBtn.isEnabled = hasSel
        usageRevealSysBtn.isEnabled = hasSel
        usageQuickLookBtn.isEnabled = hasSel
        usageTrashBtn.isEnabled = hasSel && !isScanningUsage
    }

    @objc private func revealUsageSelected() {
        guard let target = currentUsageSelectedURLAndName() else { return }
        SystemIntegrationService.revealInSystemNativeFileViewer(urls: [target.url])
    }

    @objc private func revealUsageSelectedInPrism() {
        guard let target = currentUsageSelectedURLAndName() else { return }
        onRevealInPrism?(target.url)
    }

    @objc private func quickLookUsageSelected() {
        guard let target = currentUsageSelectedURLAndName() else { return }
        toggleOrOpenQuickLook(url: target.url)
    }

    @objc private func trashUsageSelected() {
        guard let target = currentUsageSelectedURLAndName() else { return }
        moveUsageItemToTrash(url: target.url, name: target.name)
    }

    @objc private func usageOutlineDoubleClicked() {
        let row = usageOutlineView.clickedRow
        guard row >= 0, let box = usageOutlineView.item(atRow: row) as? UsageOutlineNodeBox else { return }
        let node = box.node
        if node.isDirectory {
            navigateUsage(to: node)
        } else {
            openQuickLook(urls: [URL(fileURLWithPath: node.path)], startIndex: 0)
        }
    }

    @objc private func usageTopFilesDoubleClicked() {
        let row = usageTopFilesTableView.clickedRow
        guard row >= 0, row < usageFilteredTopFiles.count else { return }
        let item = usageFilteredTopFiles[row]
        openQuickLook(urls: [URL(fileURLWithPath: item.path)], startIndex: 0)
    }

    private func moveUsageItemToTrash(url: URL, name: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("将「\(name)」移至废纸篓？", "Move \"\(name)\" to Trash?")
        alert.informativeText = L("项目将安全移入系统废纸篓（支持 ⌘Z 撤销），且目录树与空间分布图将立即扣减其体积。", "The item will be safely moved to Trash (⌘Z Undo supported), and the tree and treemap will immediately deduct its size.")
        alert.addButton(withTitle: L("移至废纸篓", "Move to Trash"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let targetPath = url.standardizedFileURL.path
        Task.detached(priority: .userInitiated) { [weak self] in
            let res = FileOperationQueue.shared.trashItemsBestEffort([url])
            await MainActor.run { [weak self] in
                guard let self else { return }
                if !res.trashedOriginals.isEmpty {
                    let removedPaths = Set(res.trashedOriginals.map { $0.standardizedFileURL.path } + [targetPath])
                    if let snap = self.usageSnapshot {
                        let updated = snap.removing(paths: removedPaths)
                        self.usageSnapshot = updated
                        let curPath = self.usageCurrentNode?.path ?? updated.root.path
                        let nextNode = updated.root.node(atPath: curPath) ?? updated.root
                        self.navigateUsage(to: nextNode)
                    }
                    self.usageStatusLabel.stringValue = L("已将「\(name)」移入废纸篓（支持 ⌘Z 撤销），已实时更新空间占用", "Moved \"\(name)\" to Trash (⌘Z Undo supported); usage updated live")
                } else if let firstErr = res.errors.first {
                    let errAlert = NSAlert()
                    errAlert.alertStyle = .critical
                    errAlert.messageText = L("移入废纸篓失败", "Failed to Move to Trash")
                    errAlert.informativeText = firstErr
                    errAlert.runModal()
                }
            }
        }
    }

    @objc private func usageContextMenuDrillDown() {
        let row = usageOutlineView.clickedRow >= 0 ? usageOutlineView.clickedRow : usageOutlineView.selectedRow
        guard row >= 0, let box = usageOutlineView.item(atRow: row) as? UsageOutlineNodeBox else { return }
        if box.node.isDirectory { navigateUsage(to: box.node) }
    }

    @objc private func usageContextMenuCopyPath() {
        let path: String?
        if usageUpperModeControl.selectedSegment == 1,
           usageTopFilesTableView.clickedRow >= 0,
           usageTopFilesTableView.clickedRow < usageFilteredTopFiles.count {
            path = usageFilteredTopFiles[usageTopFilesTableView.clickedRow].path
        } else if usageOutlineView.clickedRow >= 0,
                  let box = usageOutlineView.item(atRow: usageOutlineView.clickedRow) as? UsageOutlineNodeBox {
            path = box.node.path
        } else {
            path = currentUsageSelectedURLAndName()?.url.path
        }
        if let p = path {
            ClipboardHistoryService.shared.writePlainStringToPasteboard(p, suppressCapture: true)
            usageStatusLabel.stringValue = L("已复制路径：\(p)", "Copied path: \(p)")
        }
    }

    @objc private func dupTableDoubleClicked() {
        let row = dupTableView.clickedRow
        guard row >= 0, row < flattenedRows.count else { return }
        switch flattenedRows[row] {
        case .groupHeader(let gi):
            let gid = filteredGroups[gi].id
            if collapsedGroupIDs.contains(gid) { collapsedGroupIDs.remove(gid) } else { collapsedGroupIDs.insert(gid) }
            rebuildFilteredAndFlattenedRows()
        case .member(let gi, let ii):
            NSWorkspace.shared.open(filteredGroups[gi].items[ii].url)
        }
    }

    @objc private func toggleMemberCheckbox(_ sender: NSButton) {
        let row = dupTableView.row(for: sender)
        guard row >= 0, row < flattenedRows.count,
              case .member(let gi, let ii) = flattenedRows[row] else { return }
        let wantMark = (sender.state == .on)

        // Shift + 左键勾选：对区间内所有成员执行范围批量勾选/取消勾选（仍严格遵守每组至少保留 1 项安全不变量）
        if NSEvent.modifierFlags.contains(.shift), let anchor = lastClickedCheckboxRow, anchor != row {
            let lo = max(0, min(anchor, row))
            let hi = min(flattenedRows.count - 1, max(anchor, row))
            var changedRows = IndexSet()
            var blockedAny = false
            for r in lo...hi {
                guard case .member(let rgi, let rii) = flattenedRows[r] else { continue }
                let g = filteredGroups[rgi]
                let it = g.items[rii]
                if wantMark {
                    let unmarkedOthers = g.items.filter { $0.id != it.id && !markedIDs.contains($0.id) }
                    if unmarkedOthers.isEmpty {
                        blockedAny = true
                        continue
                    }
                    markedIDs.insert(it.id)
                } else {
                    markedIDs.remove(it.id)
                }
                changedRows.insert(r)
            }
            if blockedAny {
                NSSound.beep()
                dupStatusLabel.stringValue = L("安全保护：每组至少需保留 1 份文件，Shift 批量勾选已自动跳过每组最后一项", "Safety guard: at least 1 file must remain kept per group; Shift-check skipped the last item in each group")
            }
            lastClickedCheckboxRow = row
            dupTableView.reloadData(forRowIndexes: changedRows, columnIndexes: IndexSet(integersIn: 0...1))
            sideBySideView.updateMarkedIDs(markedIDs)
            updateMarkedSummaryUI()
            return
        }

        let group = filteredGroups[gi]
        let item = group.items[ii]
        if wantMark {
            // 保护提示：尽量不把整组最后一份未勾选文件也删掉
            let unmarkedOthers = group.items.filter { $0.id != item.id && !markedIDs.contains($0.id) }
            if unmarkedOthers.isEmpty {
                NSSound.beep()
                sender.state = .off
                dupStatusLabel.stringValue = L("安全保护：每组至少需保留 1 份文件，已阻止全选整组", "Safety guard: at least 1 file must remain kept per group; selecting the entire group was blocked")
                return
            }
            markedIDs.insert(item.id)
        } else {
            markedIDs.remove(item.id)
        }
        lastClickedCheckboxRow = row
        dupTableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 1))
        sideBySideView.updateMarkedIDs(markedIDs)
        updateMarkedSummaryUI()
    }

    private func contextMenuTargetRows() -> IndexSet {
        let clicked = dupTableView.clickedRow
        if clicked >= 0 {
            if dupTableView.selectedRowIndexes.contains(clicked) {
                return dupTableView.selectedRowIndexes
            }
            return IndexSet(integer: clicked)
        }
        return dupTableView.selectedRowIndexes
    }

    @objc private func ctxMarkSelected() {
        let rows = contextMenuTargetRows()
        var changed = IndexSet()
        var blockedAny = false
        for r in rows {
            guard r >= 0, r < flattenedRows.count, case .member(let gi, let ii) = flattenedRows[r] else { continue }
            let g = filteredGroups[gi]
            let it = g.items[ii]
            let unmarkedOthers = g.items.filter { $0.id != it.id && !markedIDs.contains($0.id) }
            if unmarkedOthers.isEmpty {
                blockedAny = true
                continue
            }
            markedIDs.insert(it.id)
            changed.insert(r)
        }
        if blockedAny {
            NSSound.beep()
            dupStatusLabel.stringValue = L("安全保护：每组至少需保留 1 份文件，已跳过每组最后一项", "Safety guard: at least 1 file must remain kept per group; skipped the last item in each group")
        }
        if !changed.isEmpty {
            dupTableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0...1))
            sideBySideView.updateMarkedIDs(markedIDs)
            updateMarkedSummaryUI()
        }
    }

    @objc private func ctxUnmarkSelected() {
        let rows = contextMenuTargetRows()
        var changed = IndexSet()
        for r in rows {
            guard r >= 0, r < flattenedRows.count, case .member(let gi, let ii) = flattenedRows[r] else { continue }
            markedIDs.remove(filteredGroups[gi].items[ii].id)
            changed.insert(r)
        }
        if !changed.isEmpty {
            dupTableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0...1))
            sideBySideView.updateMarkedIDs(markedIDs)
            updateMarkedSummaryUI()
        }
    }

    @objc private func ctxQuickLookSelected() {
        let rows = contextMenuTargetRows()
        let urls: [URL] = rows.compactMap { r in
            guard r >= 0, r < flattenedRows.count, case .member(let gi, let ii) = flattenedRows[r] else { return nil }
            return filteredGroups[gi].items[ii].url
        }
        if !urls.isEmpty {
            openQuickLook(urls: urls, startIndex: 0)
        }
    }

    @objc private func ctxRevealSelected() {
        let rows = contextMenuTargetRows()
        let urls: [URL] = rows.compactMap { r in
            guard r >= 0, r < flattenedRows.count, case .member(let gi, let ii) = flattenedRows[r] else { return nil }
            return filteredGroups[gi].items[ii].url
        }
        if !urls.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    @objc private func ctxIgnoreParentFolder() {
        let rows = contextMenuTargetRows()
        var addedDirs: [URL] = []
        for r in rows {
            guard r >= 0, r < flattenedRows.count, case .member(let gi, let ii) = flattenedRows[r] else { continue }
            let dir = filteredGroups[gi].items[ii].url.deletingLastPathComponent().standardizedFileURL
            if !excludedRoots.contains(dir) {
                excludedRoots.append(dir)
                addedDirs.append(dir)
            }
        }
        if !addedDirs.isEmpty {
            saveExcludedRoots()
            refreshRootsLabel()
            let names = addedDirs.map(\.lastPathComponent).joined(separator: "、")
            dupStatusLabel.stringValue = L("已将「\(names)」加入忽略目录，下次扫描将自动跳过", "Added \"\(names)\" to ignored folders for future scans")
        }
    }

    // MARK: - NSOutlineViewDataSource / Delegate（磁盘透视 WizTree 可展开目录树）

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard outlineView === usageOutlineView else { return 0 }
        if item == nil { return usageOutlineRootBoxes.count }
        guard let box = item as? UsageOutlineNodeBox else { return 0 }
        if box.children == nil {
            let sorted = box.node.children.sorted { usageMetricBytes(for: $0) > usageMetricBytes(for: $1) }
            box.children = sorted.map { UsageOutlineNodeBox(node: $0, parent: box) }
        }
        return box.children?.count ?? 0
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return usageOutlineRootBoxes[index] }
        let box = item as! UsageOutlineNodeBox
        if box.children == nil {
            let sorted = box.node.children.sorted { usageMetricBytes(for: $0) > usageMetricBytes(for: $1) }
            box.children = sorted.map { UsageOutlineNodeBox(node: $0, parent: box) }
        }
        return box.children![index]
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let box = item as? UsageOutlineNodeBox else { return false }
        return box.node.isDirectory && !box.node.children.isEmpty
    }

    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let box = item as? UsageOutlineNodeBox else { return nil }
        let node = box.node
        let colID = tableColumn?.identifier.rawValue ?? ""
        if colID == "share" {
            let parentBytes: Int64
            if let p = box.parent {
                parentBytes = max(Int64(1), usageMetricBytes(for: p.node))
            } else if let cur = usageCurrentNode {
                parentBytes = max(Int64(1), usageMetricBytes(for: cur))
            } else {
                parentBytes = max(Int64(1), usageSnapshot?.displayTotalBytes ?? 1)
            }
            let pct = Double(usageMetricBytes(for: node)) / Double(parentBytes) * 100.0
            let cell = UsageShareBarCellView()
            cell.configure(percent: pct, rgb: node.category.rgb)
            return cell
        }
        let tf = NSTextField(labelWithString: "")
        tf.font = .systemFont(ofSize: 12)
        tf.lineBreakMode = .byTruncatingMiddle
        switch colID {
        case "name":
            let icon = node.isDirectory ? "📁 " : "📄 "
            tf.stringValue = icon + node.name
            tf.toolTip = node.path
        case "alloc":
            tf.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            tf.alignment = .right
            tf.stringValue = ByteCountFormatter.string(fromByteCount: node.allocBytes, countStyle: .file)
        case "logical":
            tf.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            tf.textColor = .secondaryLabelColor
            tf.alignment = .right
            tf.stringValue = ByteCountFormatter.string(fromByteCount: node.logicalBytes, countStyle: .file)
        case "items":
            tf.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            tf.textColor = .secondaryLabelColor
            tf.alignment = .right
            tf.stringValue = node.isDirectory ? "\(node.fileCount + node.dirCount)" : "1"
        case "mtime":
            tf.font = .monospacedDigitSystemFont(ofSize: 11.0, weight: .regular)
            tf.textColor = .secondaryLabelColor
            tf.stringValue = node.mtime > 0 ? rowDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(node.mtime))) : "—"
        default: break
        }
        return tf
    }

    public func outlineViewSelectionDidChange(_ notification: Notification) {
        guard (notification.object as? NSOutlineView) === usageOutlineView else { return }
        let row = usageOutlineView.selectedRow
        if row >= 0, let box = usageOutlineView.item(atRow: row) as? UsageOutlineNodeBox {
            usageTreemapView.setSelectedPath(box.node.path)
        } else {
            usageTreemapView.setSelectedPath(nil)
        }
        updateUsageActionButtons()
        refreshQuickLookIfVisible()
    }

    // MARK: - NSTableViewDataSource / Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === usageTypesTableView { return usageFilteredTypes.count }
        if tableView === usageTopFilesTableView { return usageFilteredTopFiles.count }
        return flattenedRows.count
    }

    public func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard tableView === dupTableView, row >= 0, row < flattenedRows.count else { return false }
        if case .groupHeader = flattenedRows[row] { return true }
        return false
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard tableView === dupTableView, row >= 0, row < flattenedRows.count else { return true }
        if case .groupHeader = flattenedRows[row] { return false }
        return true
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        if let tv = notification.object as? NSTableView, tv === usageTopFilesTableView {
            let r = usageTopFilesTableView.selectedRow
            if r >= 0, r < usageFilteredTopFiles.count {
                usageTreemapView.setSelectedPath(usageFilteredTopFiles[r].path)
            }
            updateUsageActionButtons()
            refreshQuickLookIfVisible()
            return
        }
        if let tv = notification.object as? NSTableView, tv === usageTypesTableView {
            return
        }
        guard (notification.object as? NSTableView) === dupTableView else { return }
        let row = dupTableView.selectedRow
        guard row >= 0, row < flattenedRows.count else {
            updatePreviewPane(context: nil)
            return
        }
        switch flattenedRows[row] {
        case .groupHeader(let gi):
            let g = filteredGroups[gi]
            if let first = g.items.first {
                updatePreviewPane(context: (g, first))
            }
        case .member(let gi, let ii):
            updatePreviewPane(context: (filteredGroups[gi], filteredGroups[gi].items[ii]))
        }
        refreshQuickLookIfVisible()
    }

    // MARK: - NSSplitViewDelegate（磁盘透视 WizTree 上下分栏 & 文件类型侧栏 / 智能去重预览侧栏）

    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if splitView === usageMainSplitView { return 140 }
        if splitView === usageUpperSplitView { return 360 }
        return 400
    }

    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if splitView === usageMainSplitView { return max(180, splitView.bounds.height - 150) }
        if splitView === usageUpperSplitView { return max(380, splitView.bounds.width - 180) }
        return max(440, splitView.bounds.width - 220)
    }

    public func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        if splitView === usageMainSplitView { return view === usageBottomContainer }
        if splitView === usageUpperSplitView { return view === usageUpperLeftContainer }
        return view === dupTableScroll
    }

    // MARK: - Side-by-Side Triage Decision & Keyboard Navigation / QuickLook

    private func currentSelectedGroupIndex() -> Int? {
        let row = dupTableView.selectedRow
        guard row >= 0, row < flattenedRows.count else { return nil }
        switch flattenedRows[row] {
        case .groupHeader(let gi), .member(let gi, _): return gi
        }
    }

    private func handleReviewSelectWinner(
        group: SmartDuplicateGroup,
        winner: DuplicateCandidateItem,
        losers: [DuplicateCandidateItem],
        actionMode: DuplicateReviewActionMode
    ) {
        markedIDs.remove(winner.id)
        switch actionMode {
        case .markOnly:
            for loser in losers {
                markedIDs.insert(loser.id)
            }
            // 维持安全不变量：每组至少保留 1 项未勾选
            if group.items.allSatisfy({ markedIDs.contains($0.id) }) {
                markedIDs.remove(winner.id)
            }
            sideBySideView.updateMarkedIDs(markedIDs)
            dupTableView.reloadData()
            updateMarkedSummaryUI()
            dupStatusLabel.stringValue = L("已选择保留「\(winner.url.lastPathComponent)」，其余 \(losers.count) 项已勾选待批量处理", "Kept \"\(winner.url.lastPathComponent)\"; checked remaining \(losers.count) items for batch action")

        case .trashLosersImmediately:
            guard !isRunningBatchAction, !losers.isEmpty else { return }
            let hiddenCount = sideBySideView.hiddenCountInCurrentGroup()
            let hiddenSuffix = hiddenCount > 0 ? L("（另有 \(hiddenCount) 项暂隐未动）", " (\(hiddenCount) hidden items untouched)") : ""
            let groupID = group.id
            isRunningBatchAction = true
            dupStatusLabel.stringValue = L("正在立即将 \(losers.count) 项淘汰副本移入废纸篓…", "Moving \(losers.count) eliminated copies to Trash…")
            updateMarkedSummaryUI()
            Task.detached(priority: .userInitiated) { [weak self] in
                let result: Result<DuplicateBatchActionResult, Error>
                do {
                    result = .success(try DuplicateBatchActionExecutor.trashMarked(items: losers))
                } catch {
                    result = .failure(error)
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    defer {
                        self.isRunningBatchAction = false
                        self.updateMarkedSummaryUI()
                    }
                    switch result {
                    case .success(let res):
                        self.pruneProcessedItems(res.processedIDs)
                        if res.processedCount > 0 {
                            self.sideBySideView.advanceAfterAsyncDecision(expectedGroupID: groupID)
                        }
                        self.refreshQuickLookIfVisible()
                        let freed = ByteCountFormatter.string(fromByteCount: res.reclaimedBytes, countStyle: .file)
                        if res.errors.isEmpty {
                            self.dupStatusLabel.stringValue = L("已保留「\(winner.url.lastPathComponent)」，立即移入废纸篓 \(res.processedCount) 项（释放 \(freed)，支持 ⌘Z 撤销）\(hiddenSuffix)", "Kept \"\(winner.url.lastPathComponent)\" and moved \(res.processedCount) items to Trash (\(freed) reclaimed, ⌘Z Undo)\(hiddenSuffix)")
                        } else {
                            self.dupStatusLabel.stringValue = L("已移入废纸篓 \(res.processedCount) 项，\(res.errors.count) 项失败保留\(hiddenSuffix)", "Moved \(res.processedCount) items to Trash, \(res.errors.count) failed and kept\(hiddenSuffix)")
                        }
                    case .failure(let error):
                        NSAlert(error: error).runModal()
                    }
                }
            }

        case .replaceLosersImmediately:
            guard !isRunningBatchAction, !losers.isEmpty else { return }
            if lastReport?.mode == .duplicateFolders {
                NSSound.beep()
                for loser in losers { markedIDs.insert(loser.id) }
                sideBySideView.updateMarkedIDs(markedIDs)
                dupTableView.reloadData()
                updateMarkedSummaryUI()
                dupStatusLabel.stringValue = L("重复文件夹模式不支持单文件取代，已改为勾选待处理", "Duplicate folder mode does not support single-file replacement; checked items instead")
                return
            }
            let hiddenCount = sideBySideView.hiddenCountInCurrentGroup()
            let hiddenSuffix = hiddenCount > 0 ? L("（另有 \(hiddenCount) 项暂隐未动）", " (\(hiddenCount) hidden items untouched)") : ""
            let groupID = group.id
            let syntheticGroup = SmartDuplicateGroup(
                id: group.id,
                mode: group.mode,
                similarity: group.similarity,
                matchReason: group.matchReason,
                items: [winner] + losers
            )
            let loserIDs = Set(losers.map { $0.id })
            isRunningBatchAction = true
            dupStatusLabel.stringValue = L("正在用「\(winner.url.lastPathComponent)」立即取代 \(losers.count) 项副本…", "Replacing \(losers.count) copies with \"\(winner.url.lastPathComponent)\"…")
            updateMarkedSummaryUI()
            Task.detached(priority: .userInitiated) { [weak self] in
                let res = DuplicateBatchActionExecutor.replaceMarkedWithKeepers(groups: [syntheticGroup], markedIDs: loserIDs)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    defer {
                        self.isRunningBatchAction = false
                        self.updateMarkedSummaryUI()
                    }
                    self.pruneProcessedItems(res.processedIDs)
                    if res.processedCount > 0 {
                        self.sideBySideView.advanceAfterAsyncDecision(expectedGroupID: groupID)
                    }
                    self.refreshQuickLookIfVisible()
                    if res.errors.isEmpty {
                        self.dupStatusLabel.stringValue = L("已用「\(winner.url.lastPathComponent)」立即取代 \(res.processedCount) 项副本（旧文件已入废纸篓，支持 ⌘Z 撤销）\(hiddenSuffix)", "Replaced \(res.processedCount) copies with \"\(winner.url.lastPathComponent)\" (old files moved to Trash, ⌘Z Undo)\(hiddenSuffix)")
                    } else {
                        self.dupStatusLabel.stringValue = L("已取代 \(res.processedCount) 项，\(res.errors.count) 项跳过/失败：\(res.errors.first ?? "")\(hiddenSuffix)", "Replaced \(res.processedCount) items, \(res.errors.count) skipped/failed: \(res.errors.first ?? "")\(hiddenSuffix)")
                    }
                }
            }
        }
    }

    private func handleReviewKeepAllVisible(group: SmartDuplicateGroup, visibleItems: [DuplicateCandidateItem]) {
        for item in visibleItems {
            markedIDs.remove(item.id)
        }
        sideBySideView.updateMarkedIDs(markedIDs)
        dupTableView.reloadData()
        updateMarkedSummaryUI()
        dupStatusLabel.stringValue = L("已将当前组 \(visibleItems.count) 项全部设为保留", "Kept all \(visibleItems.count) items in the current group")
    }

    fileprivate func handleStudioKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modeControl.selectedSegment == 0 {
            if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "f" {
                window?.makeFirstResponder(usageSearchField)
                return true
            }
            if window?.firstResponder is NSTextView { return false }
            if mods.isEmpty {
                if event.keyCode == 49 { // Spacebar -> Quick Look
                    toggleQuickLookFromKeyboard()
                    return true
                }
                if event.keyCode == 53 && usageTreemapView.highlightedExtension != nil {
                    clearUsageExtensionHighlight()
                    return true
                }
            } else if mods == .command && event.keyCode == 51 { // Cmd + Delete -> Move to Trash
                if currentUsageSelectedURLAndName() != nil {
                    trashUsageSelected()
                    return true
                }
            }
            return false
        }

        guard modeControl.selectedSegment == 1 else { return false }
        if window?.firstResponder is NSTextView { return false }
        if mods.contains(.command) || mods.contains(.control) || mods.contains(.option) { return false }

        let isSideBySide = (dupViewModeControl.selectedSegment == 1)
        if isSideBySide {
            if event.keyCode == 49 { // Spacebar -> QuickLook
                toggleQuickLookFromKeyboard()
                return true
            }
            if sideBySideView.handleReviewKeyEvent(event) {
                refreshQuickLookIfVisible()
                return true
            }
            return false
        }

        switch event.keyCode {
        case 49: // Spacebar -> QuickLook
            toggleQuickLookFromKeyboard()
            return true
        case 126: // Up arrow
            stepDuplicateMemberSelection(delta: -1)
            return true
        case 125: // Down arrow
            stepDuplicateMemberSelection(delta: 1)
            return true
        case 7: // 'X' -> toggle checkbox in list view
            toggleFocusedRowCheckbox()
            return true
        default:
            return false
        }
    }

    private func stepDuplicateMemberSelection(delta: Int) {
        guard !flattenedRows.isEmpty else { return }
        var idx = dupTableView.selectedRow
        if idx < 0 { idx = (delta > 0) ? -1 : flattenedRows.count }
        var probe = idx + delta
        while probe >= 0 && probe < flattenedRows.count {
            if case .member = flattenedRows[probe] {
                dupTableView.selectRowIndexes(IndexSet(integer: probe), byExtendingSelection: false)
                dupTableView.scrollRowToVisible(probe)
                return
            }
            probe += delta
        }
    }

    private func toggleFocusedRowCheckbox() {
        let selectedRows = dupTableView.selectedRowIndexes
        let targetRows: IndexSet = selectedRows.isEmpty
            ? (dupTableView.selectedRow >= 0 ? IndexSet(integer: dupTableView.selectedRow) : IndexSet())
            : selectedRows
        let memberRows: [(row: Int, group: SmartDuplicateGroup, item: DuplicateCandidateItem)] = targetRows.compactMap { r in
            guard r >= 0, r < flattenedRows.count, case .member(let gi, let ii) = flattenedRows[r] else { return nil }
            return (r, filteredGroups[gi], filteredGroups[gi].items[ii])
        }
        guard !memberRows.isEmpty else { return }

        // 若所选行中存在未勾选项则批量勾选（遵守每组至少保留 1 项），否则全部取消勾选
        let shouldMark = memberRows.contains { !markedIDs.contains($0.item.id) }
        var blockedAny = false
        for entry in memberRows {
            if shouldMark {
                let unmarkedAfter = entry.group.items.filter { $0.id != entry.item.id && !markedIDs.contains($0.id) }
                if unmarkedAfter.isEmpty {
                    blockedAny = true
                    continue
                }
                markedIDs.insert(entry.item.id)
            } else {
                markedIDs.remove(entry.item.id)
            }
        }
        if blockedAny {
            NSSound.beep()
            dupStatusLabel.stringValue = L("安全保护：每组至少需保留 1 份文件，已跳过每组最后一项", "Safety guard: at least 1 file must remain kept per group; skipped the last item in each group")
        }
        let reloadIndexSet = IndexSet(memberRows.map(\.row))
        dupTableView.reloadData(forRowIndexes: reloadIndexSet, columnIndexes: IndexSet(integersIn: 0...1))
        sideBySideView.updateMarkedIDs(markedIDs)
        updateMarkedSummaryUI()
    }

    private func selectedMemberURLsInListView() -> [URL] {
        let rows = dupTableView.selectedRowIndexes
        if rows.count > 1 {
            return rows.compactMap { r -> URL? in
                guard r >= 0, r < flattenedRows.count, case .member(let gi, let ii) = flattenedRows[r] else { return nil }
                return filteredGroups[gi].items[ii].url
            }
        }
        if let url = selectedPreviewContext?.item.url { return [url] }
        return []
    }

    fileprivate func toggleQuickLookFromKeyboard() {
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
            return
        }
        if modeControl.selectedSegment == 0 {
            if let target = currentUsageSelectedURLAndName() {
                openQuickLook(urls: [target.url], startIndex: 0)
            }
            return
        }
        if dupViewModeControl.selectedSegment == 1 {
            let visible = sideBySideView.currentVisibleURLs()
            openQuickLook(urls: visible.urls, startIndex: visible.startIndex)
        } else {
            let urls = selectedMemberURLsInListView()
            openQuickLook(urls: urls, startIndex: 0)
        }
    }

    private func toggleOrOpenQuickLook(url: URL) {
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible,
           quickLookURLs == [url] {
            panel.orderOut(nil)
            return
        }
        openQuickLook(urls: [url], startIndex: 0)
    }

    private func teardownQuickLookIfOwned() {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() else { return }
        if panel.dataSource === self || panel.delegate === self {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            if panel.dataSource === self { panel.dataSource = nil }
            if panel.delegate === self { panel.delegate = nil }
            quickLookURLs = []
        }
    }

    private func openQuickLook(urls: [URL], startIndex: Int) {
        let safeURLs = urls.filter { !CloudGuard.isDatalessOrSymlinkTargetDataless($0) }
        guard !safeURLs.isEmpty, let panel = QLPreviewPanel.shared() else {
            if !urls.isEmpty {
                let msg = L("已跳过仅云端占位文件的 QuickLook 预览，防止误触发云盘下载", "Skipped Quick Look for cloud-only placeholder to avoid triggering cloud download")
                if modeControl.selectedSegment == 0 {
                    usageStatusLabel.stringValue = msg
                } else {
                    dupStatusLabel.stringValue = msg
                }
            }
            return
        }
        quickLookURLs = safeURLs
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = min(max(0, startIndex), safeURLs.count - 1)
        panel.orderFront(nil)
    }

    private func refreshQuickLookIfVisible() {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible, panel.dataSource === self else { return }
        if modeControl.selectedSegment == 0 {
            if let target = currentUsageSelectedURLAndName(),
               !CloudGuard.isDatalessOrSymlinkTargetDataless(target.url) {
                quickLookURLs = [target.url]
                panel.reloadData()
                panel.currentPreviewItemIndex = 0
            } else {
                quickLookURLs = []
                panel.orderOut(nil)
            }
            return
        }
        if dupViewModeControl.selectedSegment == 1 {
            let visible = sideBySideView.currentVisibleURLs()
            let safeURLs = visible.urls.filter { !CloudGuard.isDatalessOrSymlinkTargetDataless($0) }
            guard !safeURLs.isEmpty else {
                quickLookURLs = []
                panel.orderOut(nil)
                return
            }
            quickLookURLs = safeURLs
            panel.reloadData()
            panel.currentPreviewItemIndex = min(max(0, visible.startIndex), safeURLs.count - 1)
        } else if let url = selectedPreviewContext?.item.url,
                  !CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
            quickLookURLs = [url]
            panel.reloadData()
            panel.currentPreviewItemIndex = 0
        } else {
            quickLookURLs = []
            panel.orderOut(nil)
        }
    }

    fileprivate func acceptsStudioPreviewPanel() -> Bool {
        return modeControl.selectedSegment == 0 || modeControl.selectedSegment == 1
    }

    fileprivate func beginStudioPreviewPanel(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    fileprivate func endStudioPreviewPanel(_ panel: QLPreviewPanel!) {
        if panel.dataSource === self { panel.dataSource = nil }
        if panel.delegate === self { panel.delegate = nil }
    }

    public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        return quickLookURLs.count
    }

    public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard index >= 0, index < quickLookURLs.count else { return nil }
        return quickLookURLs[index] as NSURL
    }

    public func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        if modeControl.selectedSegment == 0 {
            let delta = (event.keyCode == 126) ? -1 : (event.keyCode == 125 ? 1 : 0)
            guard delta != 0 else { return false }
            if usageUpperModeControl.selectedSegment == 1 {
                let total = usageTopFilesTableView.numberOfRows
                guard total > 0 else { return true }
                let next = max(0, min(total - 1, usageTopFilesTableView.selectedRow + delta))
                usageTopFilesTableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
                usageTopFilesTableView.scrollRowToVisible(next)
            } else {
                let total = usageOutlineView.numberOfRows
                guard total > 0 else { return true }
                let next = max(0, min(total - 1, usageOutlineView.selectedRow + delta))
                usageOutlineView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
                usageOutlineView.scrollRowToVisible(next)
            }
            return true
        }
        if event.keyCode == 126 { // Up
            if dupViewModeControl.selectedSegment == 1 {
                sideBySideView.navigateGroup(delta: -1)
                refreshQuickLookIfVisible()
            } else {
                stepDuplicateMemberSelection(delta: -1)
            }
            return true
        }
        if event.keyCode == 125 { // Down
            if dupViewModeControl.selectedSegment == 1 {
                sideBySideView.navigateGroup(delta: 1)
                refreshQuickLookIfVisible()
            } else {
                stepDuplicateMemberSelection(delta: 1)
            }
            return true
        }
        return false
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === usageTypesTableView {
            guard row < usageFilteredTypes.count else { return NSTextField(labelWithString: "") }
            let bucket = usageFilteredTypes[row]
            let colID = tableColumn?.identifier.rawValue ?? ""
            if colID == "ext" {
                let cell = UsageExtDotCellView()
                let isHL = usageTreemapView.highlightedExtension?.lowercased() == bucket.ext.lowercased()
                cell.configure(ext: bucket.ext, rgb: bucket.category.rgb, isHighlighted: isHL)
                return cell
            }
            let tf = NSTextField(labelWithString: "")
            tf.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            tf.lineBreakMode = .byTruncatingMiddle
            tf.alignment = .right
            let totalBytes = max(Int64(1), usageSnapshot.map { usageMetricBytes(for: $0.root) } ?? 1)
            let bBytes = usageMetricBytes(for: bucket)
            let pct = Double(bBytes) / Double(totalBytes) * 100.0
            switch colID {
            case "size":
                tf.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
                tf.stringValue = ByteCountFormatter.string(fromByteCount: bBytes, countStyle: .file)
            case "count":
                tf.textColor = .secondaryLabelColor
                tf.stringValue = "\(bucket.fileCount)"
            case "pct":
                tf.textColor = .secondaryLabelColor
                tf.stringValue = String(format: "%.1f%%", pct)
            default: break
            }
            return tf
        }

        if tableView === usageTopFilesTableView {
            let tf = NSTextField(labelWithString: "")
            tf.font = .systemFont(ofSize: 12)
            tf.lineBreakMode = .byTruncatingMiddle
            guard row < usageFilteredTopFiles.count else { return tf }
            let item = usageFilteredTopFiles[row]
            switch tableColumn?.identifier.rawValue {
            case "name":
                tf.stringValue = item.name
                tf.toolTip = item.path
            case "size":
                tf.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
                tf.alignment = .right
                tf.stringValue = ByteCountFormatter.string(fromByteCount: item.allocBytes, countStyle: .file)
            case "logical":
                tf.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
                tf.textColor = .secondaryLabelColor
                tf.alignment = .right
                tf.stringValue = ByteCountFormatter.string(fromByteCount: item.logicalBytes, countStyle: .file)
            case "cat":
                tf.textColor = .secondaryLabelColor
                tf.stringValue = item.category.localizedName
            case "path":
                tf.textColor = .secondaryLabelColor
                tf.stringValue = ((item.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
                tf.toolTip = item.path
            default: break
            }
            return tf
        }

        guard row >= 0, row < flattenedRows.count else { return nil }
        switch flattenedRows[row] {
        case .groupHeader(let gi):
            let g = filteredGroups[gi]
            let isCollapsed = collapsedGroupIDs.contains(g.id)
            let arrow = isCollapsed ? "▶" : "▼"
            let reclaim = ByteCountFormatter.string(fromByteCount: g.reclaimableBytes, countStyle: .file)
            let lbl = NSTextField(labelWithString: L(" \(arrow)  第 \(gi + 1) 组  ·  \(g.items.count) 项  ·  相似度 \(g.similarityPercentText)  ·  可释放 \(reclaim)  ·  \(g.matchReason)", " \(arrow)  Group \(gi + 1)  ·  \(g.items.count) items  ·  Similarity \(g.similarityPercentText)  ·  Reclaimable \(reclaim)  ·  \(g.matchReason)"))
            lbl.font = .systemFont(ofSize: 11.5, weight: .semibold)
            lbl.textColor = .controlAccentColor
            lbl.lineBreakMode = .byTruncatingTail
            return lbl

        case .member(let gi, let ii):
            let item = filteredGroups[gi].items[ii]
            let colID = tableColumn?.identifier.rawValue ?? ""
            if colID == "check" {
                let cb = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleMemberCheckbox(_:)))
                cb.state = markedIDs.contains(item.id) ? .on : .off
                cb.controlSize = .small
                return cb
            }
            let tf = NSTextField(labelWithString: "")
            tf.font = .systemFont(ofSize: 11.5)
            tf.lineBreakMode = .byTruncatingMiddle
            switch colID {
            case "name":
                let prefix = markedIDs.contains(item.id) ? "" : "★ "
                tf.stringValue = prefix + item.url.lastPathComponent
                tf.textColor = markedIDs.contains(item.id) ? .labelColor : .systemGreen
                tf.toolTip = item.url.path
            case "sim":
                let g = filteredGroups[gi]
                tf.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
                if ii == 0 {
                    tf.stringValue = L("主项", "Primary")
                    tf.textColor = .systemGreen
                } else {
                    let sim = item.similarityToMaster ?? g.similarity
                    tf.stringValue = sim >= 0.9995 ? "100%" : String(format: "%.1f%%", sim * 100.0)
                    tf.textColor = sim >= 0.9995 ? .systemGreen : .controlAccentColor
                }
            case "meta":
                tf.stringValue = item.mediaBadgeText
                tf.textColor = .secondaryLabelColor
            case "size":
                tf.stringValue = ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file)
            case "date":
                if let d = item.modificationDate {
                    tf.stringValue = rowDateFormatter.string(from: d)
                }
                tf.textColor = .secondaryLabelColor
            case "folder":
                tf.stringValue = (item.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
                tf.textColor = .secondaryLabelColor
                tf.toolTip = item.url.deletingLastPathComponent().path
            default: break
            }
            return tf
        }
    }
}
