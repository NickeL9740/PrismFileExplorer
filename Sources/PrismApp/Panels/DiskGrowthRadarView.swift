import Foundation
import AppKit
import PrismCore

// MARK: - Custom Lightweight Visual Components

/// 双段水平磁盘占用条（已用空间 + 系统可清除空间），剩余 < 20 GB 自动切警示红
private final class RadarDiskMeterView: NSView {
    private var usedFraction: CGFloat = 0
    private var purgeableFraction: CGFloat = 0
    private var isTight: Bool = false

    override var intrinsicContentSize: NSSize { NSSize(width: 120, height: 7) }

    func update(totalBytes: Int64, availableBytes: Int64, purgeableBytes: Int64) {
        guard totalBytes > 0 else {
            usedFraction = 0
            purgeableFraction = 0
            isTight = false
            needsDisplay = true
            return
        }
        let used = max(Int64(0), totalBytes - availableBytes)
        usedFraction = min(1.0, max(0.0, CGFloat(used) / CGFloat(totalBytes)))
        purgeableFraction = min(1.0 - usedFraction, max(0.0, CGFloat(purgeableBytes) / CGFloat(totalBytes)))
        isTight = availableBytes < 20 * 1_000_000_000
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        let radius = r.height / 2.0
        let bgPath = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        bgPath.fill()

        NSGraphicsContext.saveGraphicsState()
        bgPath.addClip()

        let usedW = r.width * usedFraction
        if usedW > 0 {
            let fillColor: NSColor = isTight ? .systemRed : .controlAccentColor
            fillColor.setFill()
            NSRect(x: r.minX, y: r.minY, width: usedW, height: r.height).fill()
        }

        let purgeW = r.width * purgeableFraction
        if purgeW > 0 {
            NSColor.systemOrange.withAlphaComponent(0.9).setFill()
            NSRect(x: r.minX + usedW, y: r.minY, width: purgeW, height: r.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// 表格内 4pt 圆角增长占比进度条（红=高占比热点 / 绿=缩减 / 蓝=常规）
private final class RadarGrowthBarView: NSView {
    enum Tone { case normal, hot, shrunk }

    var fraction: CGFloat = 0 { didSet { needsDisplay = true } }
    var tone: Tone = .normal { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 4) }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        let radius = r.height / 2.0
        let track = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        NSColor.labelColor.withAlphaComponent(0.11).setFill()
        track.fill()

        let clamped = min(1.0, max(0.0, fraction))
        guard clamped > 0 else { return }
        let fillW = max(r.height, r.width * clamped)
        let fillRect = NSRect(x: r.minX, y: r.minY, width: min(r.width, fillW), height: r.height)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
        switch tone {
        case .hot: NSColor.systemRed.setFill()
        case .shrunk: NSColor.systemGreen.setFill()
        case .normal: NSColor.controlAccentColor.setFill()
        }
        fillPath.fill()
    }
}

/// 紧凑胶囊标签（用于分类胶囊按钮、表格内分类徽章、新增徽章、APFS 状态胶囊）
private final class RadarPillButton: NSButton {
    var pillActive: Bool = false { didSet { updateStyle() } }
    var customTint: NSColor? { didSet { updateStyle() } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        font = .systemFont(ofSize: 11.5, weight: .medium)
        updateStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 20, height: 24)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }

    private func updateStyle() {
        guard let layer else { return }
        layer.cornerRadius = 12
        layer.borderWidth = 1
        if let tint = customTint {
            layer.backgroundColor = tint.withAlphaComponent(0.16).cgColor
            layer.borderColor = tint.withAlphaComponent(0.38).cgColor
            contentTintColor = tint
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [.font: font ?? .systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: tint]
            )
        } else if pillActive {
            layer.backgroundColor = NSColor.controlAccentColor.cgColor
            layer.borderColor = NSColor.controlAccentColor.cgColor
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white]
            )
        } else {
            layer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
            layer.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]
            )
        }
    }
}

/// 表格内紧贴文件名的微型彩色徽章（缓存 / 开发/模型 / 日志 / 媒体/包 / 新增）
private final class RadarInlineBadge: NSView {
    private let label = NSTextField(labelWithString: "")
    private var tint: NSColor = .secondaryLabelColor

    init(text: String, tint: NSColor) {
        self.tint = tint
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        label.stringValue = text
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = tint
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1.5)
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        layer?.backgroundColor = tint.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = tint.withAlphaComponent(0.32).cgColor
        label.textColor = tint
    }
}

/// 行内紧凑操作按钮（定位 / 忽略 / 废纸篓）
private final class RadarRowActionButton: NSButton {
    var isDestructive: Bool = false { didSet { refreshAppearance() } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        font = .systemFont(ofSize: 11, weight: .medium)
        refreshAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: max(40, base.width + 14), height: 22)
    }

    override var isEnabled: Bool {
        didSet { refreshAppearance() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        guard let layer else { return }
        layer.cornerRadius = 5
        layer.borderWidth = 1
        let alpha: CGFloat = isEnabled ? 1.0 : 0.35
        if isDestructive {
            let red = NSColor.systemRed
            layer.backgroundColor = red.withAlphaComponent(0.14 * alpha).cgColor
            layer.borderColor = red.withAlphaComponent(0.32 * alpha).cgColor
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: red.withAlphaComponent(alpha)
                ]
            )
        } else {
            layer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06 * alpha).cgColor
            layer.borderColor = NSColor.labelColor.withAlphaComponent(0.16 * alpha).cgColor
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: NSColor.labelColor.withAlphaComponent(0.88 * alpha)
                ]
            )
        }
    }
}

// MARK: - Whitelist Management Sheet

@MainActor
private final class RadarWhitelistSheetController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let service: DiskGrowthRadarService
    private var entries: [String] = []
    private let inputField = NSTextField()
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: L("暂无白名单规则", "No whitelist entries"))
    var onWhitelistChanged: (() -> Void)?

    init(service: DiskGrowthRadarService) {
        self.service = service
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 340),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = L("白名单管理（扫描与展示时忽略）", "Whitelist Manager (Excluded from Scan & Results)")
        panel.minSize = NSSize(width: 440, height: 280)
        super.init(window: panel)
        self.entries = service.loadWhitelist()
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        guard let content = window?.contentView else { return }

        let hint = NSTextField(wrappingLabelWithString: L(
            "支持填写完整路径（如 ~/Movies）或目录/文件名（如 node_modules、.git），加入后立即生效且不再扫描。",
            "Supports full paths (e.g. ~/Movies) or folder/file names (e.g. node_modules, .git). Takes effect immediately."
        ))
        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = .secondaryLabelColor
        hint.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(hint)

        inputField.placeholderString = L("输入路径（如 ~/Movies）或目录名（如 node_modules）…", "Enter path (~/Movies) or folder name (node_modules)…")
        inputField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        inputField.target = self
        inputField.action = #selector(addFromInput)
        inputField.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(inputField)

        let pickBtn = NSButton(title: L("选择…", "Browse…"), target: self, action: #selector(pickFolderToAdd))
        pickBtn.bezelStyle = .rounded
        pickBtn.controlSize = .small
        pickBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(pickBtn)

        let addBtn = NSButton(title: L("添加", "Add"), target: self, action: #selector(addFromInput))
        addBtn.bezelStyle = .rounded
        addBtn.bezelColor = .controlAccentColor
        addBtn.controlSize = .small
        addBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(addBtn)

        let colPath = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        colPath.title = L("已忽略的路径或名称", "Ignored Path or Name")
        colPath.resizingMask = .autoresizingMask
        tableView.addTableColumn(colPath)

        let colAct = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("act"))
        colAct.title = ""
        colAct.width = 64
        colAct.minWidth = 64
        colAct.maxWidth = 64
        tableView.addTableColumn(colAct)

        tableView.headerView = nil
        tableView.rowHeight = 28
        tableView.dataSource = self
        tableView.delegate = self

        let listContainer = NSView()
        listContainer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(listContainer)

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        listContainer.addSubview(scroll)

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        listContainer.addSubview(emptyLabel)

        let clearBtn = NSButton(title: L("清空全部", "Clear All"), target: self, action: #selector(clearAll))
        clearBtn.bezelStyle = .rounded
        clearBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(clearBtn)

        let doneBtn = NSButton(title: L("完成", "Done"), target: self, action: #selector(closeSheet))
        doneBtn.bezelStyle = .rounded
        doneBtn.keyEquivalent = "\u{1b}"
        doneBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(doneBtn)

        NSLayoutConstraint.activate([
            hint.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            hint.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            hint.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            inputField.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 10),
            inputField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            inputField.trailingAnchor.constraint(equalTo: pickBtn.leadingAnchor, constant: -6),

            pickBtn.centerYAnchor.constraint(equalTo: inputField.centerYAnchor),
            pickBtn.trailingAnchor.constraint(equalTo: addBtn.leadingAnchor, constant: -6),

            addBtn.centerYAnchor.constraint(equalTo: inputField.centerYAnchor),
            addBtn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            listContainer.topAnchor.constraint(equalTo: inputField.bottomAnchor, constant: 10),
            listContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            listContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            listContainer.bottomAnchor.constraint(equalTo: doneBtn.topAnchor, constant: -12),

            scroll.topAnchor.constraint(equalTo: listContainer.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: listContainer.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: listContainer.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: listContainer.centerYAnchor),

            clearBtn.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            clearBtn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),

            doneBtn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            doneBtn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            doneBtn.widthAnchor.constraint(equalToConstant: 76)
        ])

        refreshList()
    }

    private func refreshList() {
        entries = service.loadWhitelist()
        emptyLabel.isHidden = !entries.isEmpty
        tableView.reloadData()
        onWhitelistChanged?()
    }

    @objc private func addFromInput() {
        let raw = inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        service.addToWhitelist(raw)
        inputField.stringValue = ""
        refreshList()
    }

    @objc private func pickFolderToAdd() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = L("加入白名单", "Add to Whitelist")
        if panel.runModal() == .OK {
            for u in panel.urls {
                service.addToWhitelist(u.path)
            }
            refreshList()
        }
    }

    @objc private func removeRow(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < entries.count else { return }
        service.removeFromWhitelist(entries[idx])
        refreshList()
    }

    @objc private func clearAll() {
        service.clearWhitelist()
        refreshList()
    }

    @objc private func closeSheet() {
        if let w = window, let parent = w.sheetParent {
            parent.endSheet(w)
        } else {
            window?.close()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < entries.count else { return nil }
        let entry = entries[row]
        if tableColumn?.identifier.rawValue == "act" {
            let btn = NSButton(title: L("移除", "Remove"), target: self, action: #selector(removeRow(_:)))
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.tag = row
            return btn
        }
        let tf = NSTextField(labelWithString: (entry as NSString).abbreviatingWithTildeInPath)
        tf.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        tf.lineBreakMode = .byTruncatingMiddle
        tf.toolTip = entry
        return tf
    }
}

// MARK: - Main DiskGrowthRadarView

/// 原生 AppKit 磁盘膨胀追踪雷达面板（嵌入 DiskUsageSheet Tab 2）
/// 完整复刻并原生升级原版雷达的全部功能与视觉精致度：
/// - 完整内存目录树 + 0ms 切换（82% 热点折叠 / 逐层下钻 / 面包屑 / 阈值 / 分类 / 快照对比）
/// - 双段可视化磁盘占用条 + 可展开只读 APFS 本地快照详情 + 自动快照开关（30m 冷却）
/// - 行内 4pt 占比进度条 + 原生图标 + 彩色内联分类/新增徽章 + 行内「定位 / 忽略 / 废纸篓」按钮
@MainActor
public final class DiskGrowthRadarView: NSView, NSTableViewDataSource, NSTableViewDelegate {

    public var onRevealInPrism: ((URL) -> Void)?

    private let service: DiskGrowthRadarService
    private let initialRootURL: URL
    private var scanRootURL: URL
    private var currentBrowsePath: String

    // 状态
    private var currentMode: DiskGrowthBrowseMode = .lookback
    private var currentView: DiskGrowthBrowseView = .hotspots
    private var currentWindow: DiskGrowthWindow = .days7
    private var currentCategory: DiskGrowthCategory = .all
    private var currentMinBytes: Int64 = 10 * 1024 * 1024 // 默认 ≥ 10 MB

    private enum EmptyActionKind {
        case none
        case startScan
        case saveSnapshot
    }

    private var cachedScans: [DiskGrowthScanResult] = []
    private var lastScan: DiskGrowthScanResult?
    private var lastBrowse: DiskGrowthBrowseResult?
    private var displayedItems: [DiskGrowthBrowseItem] = []
    private var sortColumnID: String = "growth"
    private var sortAscending: Bool = false
    private var lastDiagnostics: DiskGrowthVolumeDiagnostics?
    private var snapshots: [DiskGrowthSnapshotMeta] = []
    private var selectedSnapshotID: String?
    private var trashedPaths: Set<String> = []
    private var isScanning: Bool = false
    private var scanGeneration: Int = 0
    private var activeScanTask: Task<Void, Never>?
    private var activeScanCancelFlag: DiskGrowthRadarService.ScanCancelFlag?
    private var whitelistSheet: RadarWhitelistSheetController?
    nonisolated(unsafe) private var localizationObserver: NSObjectProtocol?
    nonisolated(unsafe) private var memoryPurgeToken: UUID?
    private var currentEmptyAction: EmptyActionKind = .none

    // Row 1: 范围切换 + 可编辑路径栏 + 选目录 + 扫描/取消 + 白名单
    private let scopeControl = NSSegmentedControl(
        labels: [L("当前目录", "Current Folder"), L("用户主目录 (~)", "Home (~)")],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let pathField = NSTextField()
    private let pickFolderBtn = NSButton()
    private let scanBtn = NSButton(title: L("开始扫描", "Start Scan"), target: nil, action: nil)
    private let cancelScanBtn = NSButton(title: L("取消扫描", "Cancel"), target: nil, action: nil)
    private let whitelistBtn = NSButton(title: L("白名单 (0)", "Whitelist (0)"), target: nil, action: nil)

    // Row 2: 模式 + 时间窗 / 快照对比控件 + 视图模式（直达膨胀源头/逐层浏览）+ 最小体积
    private let modeControl = NSSegmentedControl(
        labels: [L("即时回溯", "Lookback"), L("快照对比", "Snapshot Diff"), L("近期大文件", "Large Files")],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let windowControl = NSSegmentedControl(
        labels: DiskGrowthWindow.allCases.map(\.displayTitle),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let diffControlsStack = NSStackView()
    private let snapshotPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let saveSnapDiffBtn = NSButton(title: L("保存轻量快照", "Save Snapshot"), target: nil, action: nil)
    private let deleteSnapBtn = NSButton(title: L("删除", "Delete"), target: nil, action: nil)
    private let autoSnapCheck = NSButton(checkboxWithTitle: L("自动快照 (≥30m)", "Auto (≥30m)"), target: nil, action: nil)

    private let viewControl = NSSegmentedControl(
        labels: [L("直达膨胀源头", "Hotspots"), L("逐层浏览", "Tree")],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let minSizePopup = NSPopUpButton(frame: .zero, pullsDown: false)

    // Row 3: 磁盘与 APFS 只读诊断条 + 可展开 APFS 快照详情
    private let diagBar = NSView()
    private let diskMeter = RadarDiskMeterView()
    private let diskInfoLabel = NSTextField(labelWithString: L("正在读取磁盘诊断…", "Reading volume diagnostics…"))
    private let apfsPillBtn = RadarPillButton()
    private let quickSaveSnapBtn = NSButton(title: L("存快照", "Snapshot"), target: nil, action: nil)
    private let apfsDetailBox = NSView()
    private let apfsDetailLabel = NSTextField(wrappingLabelWithString: "")
    private var apfsDetailsExpanded = false

    // Live Scan Progress Strip (仅扫描时可见)
    private let progressStrip = NSView()
    private let progressIndicator = NSProgressIndicator()
    private let progressStatsLabel = NSTextField(labelWithString: "")
    private let progressDirLabel = NSTextField(labelWithString: "")

    // Row 4: 5 个紧凑分类胶囊 + 右侧扫描完成统计
    private let categoryStack = NSStackView()
    private var categoryPills: [DiskGrowthCategory: RadarPillButton] = [:]
    private let scanMetaLabel = NSTextField(labelWithString: "")

    // Row 5: 可点击面包屑 + 右侧当前范围摘要
    private let crumbBar = NSView()
    private let crumbStack = NSStackView()
    private let scopeSummaryLabel = NSTextField(labelWithString: "")

    // 主表格 + 空状态层（包裹在独立 tableContainer 中，避免 NSScrollView.tile() 扰动覆盖层位置）
    private let tableContainer = NSView()
    private let tableScroll = NSScrollView()
    private let tableView = NSTableView()
    private let emptyStateView = NSView()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptySubLabel = NSTextField(wrappingLabelWithString: "")
    private let emptyActionBtn = NSButton(title: L("开始扫描", "Start Scan"), target: nil, action: nil)

    // 动态约束用于优雅折叠 APFS 详情与扫描进度条
    private var mainContentStack = NSStackView()

    private let snapshotDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MM/dd HH:mm"
        return df
    }()

    public init(initialRootURL: URL, service: DiskGrowthRadarService = .shared) {
        self.service = service
        let std = initialRootURL.standardizedFileURL
        self.initialRootURL = std
        self.scanRootURL = std
        self.currentBrowsePath = std.path
        super.init(frame: .zero)
        setupUI()
        refreshWhitelistButton()
        refreshDiagnosticsAsync()
        reloadSnapshotsUI()
        syncControlVisibility()
        showReadyToScanState()
        localizationObserver = NotificationCenter.default.addObserver(
            forName: LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyLocalizedStrings()
            }
        }
        registerMemoryPurgeHandlerIfNeeded()
    }

    private func registerMemoryPurgeHandlerIfNeeded() {
        guard memoryPurgeToken == nil else { return }
        memoryPurgeToken = MemoryManager.shared.registerPurgeHandler { [weak self] aggressive in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if aggressive {
                    self.cachedScans.removeAll()
                } else if self.cachedScans.count > 1 {
                    self.cachedScans = Array(self.cachedScans.prefix(1))
                }
            }
        }
    }

    deinit {
        if let obs = localizationObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let token = memoryPurgeToken {
            MemoryManager.shared.unregisterPurgeHandler(token)
        }
    }

    private func applyLocalizedStrings() {
        scopeControl.setLabel(L("当前目录", "Current Folder"), forSegment: 0)
        scopeControl.setLabel(L("用户主目录 (~)", "Home (~)"), forSegment: 1)
        modeControl.setLabel(L("即时回溯", "Lookback"), forSegment: 0)
        modeControl.setLabel(L("快照对比", "Snapshot Diff"), forSegment: 1)
        modeControl.setLabel(L("近期大文件", "Large Files"), forSegment: 2)
        viewControl.setLabel(L("直达膨胀源头", "Hotspots"), forSegment: 0)
        viewControl.setLabel(L("逐层浏览", "Tree"), forSegment: 1)
        quickSaveSnapBtn.title = L("存快照", "Snapshot")
        saveSnapDiffBtn.title = L("保存轻量快照", "Save Snapshot")
        deleteSnapBtn.title = L("删除", "Delete")
        autoSnapCheck.title = L("自动快照 (≥30m)", "Auto (≥30m)")
        for (cat, pill) in categoryPills {
            pill.title = cat.displayTitle
        }
        if let nameCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("name")) {
            nameCol.title = L("目录 / 文件", "Folder / File")
        }
        if let actCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("activity")) {
            actCol.title = L("最近活跃", "Last Active")
        }
        if let opsCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("actions")) {
            opsCol.title = L("操作", "Actions")
        }
        refreshWhitelistButton()
        syncControlVisibility()
        tableView.reloadData()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 切换到「膨胀追踪雷达」标签页时仅刷新磁盘诊断，绝不擅自自动扫描；若内存已有覆盖当前目录的缓存则直接 0ms 复用
    public func startInitialScanIfNeeded() {
        registerMemoryPurgeHandlerIfNeeded()
        refreshDiagnosticsAsync()
        if lastScan == nil && !isScanning {
            _ = tryApplyCachedScan(for: scanRootURL.path, window: currentWindow)
        }
    }

    public func cancelAndCleanup() {
        scanGeneration += 1
        activeScanCancelFlag?.cancel()
        activeScanCancelFlag = nil
        activeScanTask?.cancel()
        activeScanTask = nil
        if let token = memoryPurgeToken {
            MemoryManager.shared.unregisterPurgeHandler(token)
            memoryPurgeToken = nil
        }
        isScanning = false
        progressIndicator.stopAnimation(nil)
        // 关闭窗口时释放内存目录树缓存，保持平时 0 字节常驻
        cachedScans.removeAll()
        lastScan = nil
        lastBrowse = nil
    }

    // MARK: - UI Setup

    private func setupUI() {
        // 顶部垂直主容器，便于进度条与 APFS 展开框平滑显示/隐藏（零重叠）
        mainContentStack.orientation = .vertical
        mainContentStack.alignment = .leading
        mainContentStack.spacing = 8
        mainContentStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mainContentStack)

        NSLayoutConstraint.activate([
            mainContentStack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            mainContentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            mainContentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            mainContentStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])

        buildRow1PathAndActions()
        buildRow2ModeAndFilters()
        buildRow3DiagnosticsBar()
        buildAPFSDetailsBox()
        buildProgressStrip()
        buildRow4CategoryPills()
        buildRow5BreadcrumbBar()
        buildMainTable()
    }

    private func buildRow1PathAndActions() {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        mainContentStack.addArrangedSubview(row)

        scopeControl.selectedSegment = 0
        scopeControl.controlSize = .regular
        scopeControl.target = self
        scopeControl.action = #selector(scopeChanged)
        scopeControl.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(scopeControl)

        pathField.stringValue = scanRootURL.path
        pathField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        pathField.bezelStyle = .roundedBezel
        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.placeholderString = L("输入要追踪的目录路径，按回车立即扫描…", "Enter directory path and press Return to scan…")
        pathField.target = self
        pathField.action = #selector(pathFieldSubmitted)
        pathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathField.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(pathField)

        pickFolderBtn.image = NSImage(systemSymbolName: "folder", accessibilityDescription: L("选择目录", "Choose Folder"))
        pickFolderBtn.bezelStyle = .rounded
        pickFolderBtn.toolTip = L("选择其他扫描目录…", "Choose another folder to scan…")
        pickFolderBtn.target = self
        pickFolderBtn.action = #selector(pickCustomFolder)
        pickFolderBtn.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(pickFolderBtn)

        scanBtn.bezelStyle = .rounded
        scanBtn.bezelColor = .controlAccentColor
        scanBtn.target = self
        scanBtn.action = #selector(scanButtonClicked)
        scanBtn.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(scanBtn)

        cancelScanBtn.bezelStyle = .rounded
        cancelScanBtn.bezelColor = .systemRed
        cancelScanBtn.target = self
        cancelScanBtn.action = #selector(cancelScanClicked)
        cancelScanBtn.isHidden = true
        cancelScanBtn.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(cancelScanBtn)

        whitelistBtn.bezelStyle = .rounded
        whitelistBtn.target = self
        whitelistBtn.action = #selector(openWhitelistSheet)
        whitelistBtn.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(whitelistBtn)

        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo: mainContentStack.widthAnchor),
            row.heightAnchor.constraint(equalToConstant: 28),

            scopeControl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            scopeControl.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            pathField.leadingAnchor.constraint(equalTo: scopeControl.trailingAnchor, constant: 8),
            pathField.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            pathField.trailingAnchor.constraint(equalTo: pickFolderBtn.leadingAnchor, constant: -6),

            pickFolderBtn.trailingAnchor.constraint(equalTo: scanBtn.leadingAnchor, constant: -8),
            pickFolderBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            pickFolderBtn.widthAnchor.constraint(equalToConstant: 32),

            scanBtn.trailingAnchor.constraint(equalTo: whitelistBtn.leadingAnchor, constant: -6),
            scanBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            scanBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 78),

            cancelScanBtn.trailingAnchor.constraint(equalTo: whitelistBtn.leadingAnchor, constant: -6),
            cancelScanBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            cancelScanBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 78),

            whitelistBtn.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            whitelistBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
    }

    private func buildRow2ModeAndFilters() {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        mainContentStack.addArrangedSubview(row)

        modeControl.selectedSegment = 0
        modeControl.controlSize = .regular
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(modeControl)

        windowControl.selectedSegment = 2 // 7d
        windowControl.controlSize = .regular
        windowControl.target = self
        windowControl.action = #selector(windowChanged)
        windowControl.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(windowControl)

        // 快照对比专属控件组
        diffControlsStack.orientation = .horizontal
        diffControlsStack.alignment = .centerY
        diffControlsStack.spacing = 6
        diffControlsStack.isHidden = true
        diffControlsStack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(diffControlsStack)

        snapshotPopup.controlSize = .small
        snapshotPopup.target = self
        snapshotPopup.action = #selector(snapshotSelectionChanged)
        snapshotPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        diffControlsStack.addArrangedSubview(snapshotPopup)

        saveSnapDiffBtn.bezelStyle = .rounded
        saveSnapDiffBtn.controlSize = .small
        saveSnapDiffBtn.target = self
        saveSnapDiffBtn.action = #selector(saveSnapshotClicked)
        diffControlsStack.addArrangedSubview(saveSnapDiffBtn)

        deleteSnapBtn.bezelStyle = .rounded
        deleteSnapBtn.controlSize = .small
        deleteSnapBtn.target = self
        deleteSnapBtn.action = #selector(deleteSnapshotClicked)
        diffControlsStack.addArrangedSubview(deleteSnapBtn)

        autoSnapCheck.controlSize = .small
        autoSnapCheck.state = service.isAutoSaveSnapshotEnabled() ? .on : .off
        autoSnapCheck.toolTip = L("扫描完成且距上次快照已超过 30 分钟时自动保存一份轻量快照（仅几十 KB）", "Auto-save a lightweight snapshot when a scan finishes and >=30m elapsed since the last one")
        autoSnapCheck.target = self
        autoSnapCheck.action = #selector(autoSnapToggled)
        diffControlsStack.addArrangedSubview(autoSnapCheck)

        viewControl.selectedSegment = 0
        viewControl.controlSize = .regular
        viewControl.target = self
        viewControl.action = #selector(viewModeChanged)
        viewControl.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(viewControl)

        minSizePopup.controlSize = .small
        for title in ["≥ 1 MB", "≥ 10 MB", "≥ 50 MB", "≥ 100 MB"] {
            minSizePopup.addItem(withTitle: title)
        }
        minSizePopup.selectItem(at: 1) // 默认 ≥ 10 MB
        minSizePopup.target = self
        minSizePopup.action = #selector(minSizeChanged)
        minSizePopup.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(minSizePopup)

        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo: mainContentStack.widthAnchor),
            row.heightAnchor.constraint(equalToConstant: 28),

            modeControl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            modeControl.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            windowControl.leadingAnchor.constraint(equalTo: modeControl.trailingAnchor, constant: 10),
            windowControl.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            diffControlsStack.leadingAnchor.constraint(equalTo: modeControl.trailingAnchor, constant: 10),
            diffControlsStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            diffControlsStack.trailingAnchor.constraint(lessThanOrEqualTo: viewControl.leadingAnchor, constant: -10),

            snapshotPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 215),

            viewControl.trailingAnchor.constraint(equalTo: minSizePopup.leadingAnchor, constant: -8),
            viewControl.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            minSizePopup.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            minSizePopup.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            minSizePopup.widthAnchor.constraint(equalToConstant: 96)
        ])
    }

    private func buildRow3DiagnosticsBar() {
        diagBar.wantsLayer = true
        diagBar.layer?.cornerRadius = 7
        diagBar.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.04).cgColor
        diagBar.translatesAutoresizingMaskIntoConstraints = false
        mainContentStack.addArrangedSubview(diagBar)

        diskMeter.translatesAutoresizingMaskIntoConstraints = false
        diagBar.addSubview(diskMeter)

        diskInfoLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        diskInfoLabel.lineBreakMode = .byTruncatingTail
        diskInfoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        diskInfoLabel.translatesAutoresizingMaskIntoConstraints = false
        diagBar.addSubview(diskInfoLabel)

        apfsPillBtn.title = L("检测 APFS 快照…", "Checking APFS…")
        apfsPillBtn.target = self
        apfsPillBtn.action = #selector(toggleAPFSDetails)
        apfsPillBtn.translatesAutoresizingMaskIntoConstraints = false
        diagBar.addSubview(apfsPillBtn)

        quickSaveSnapBtn.bezelStyle = .rounded
        quickSaveSnapBtn.controlSize = .small
        quickSaveSnapBtn.toolTip = L("保存当前目录树的轻量压缩快照（仅几十 KB），供日后对比净增量", "Save a lightweight compressed snapshot (~tens of KB) for future diffing")
        quickSaveSnapBtn.target = self
        quickSaveSnapBtn.action = #selector(saveSnapshotClicked)
        quickSaveSnapBtn.translatesAutoresizingMaskIntoConstraints = false
        diagBar.addSubview(quickSaveSnapBtn)

        NSLayoutConstraint.activate([
            diagBar.widthAnchor.constraint(equalTo: mainContentStack.widthAnchor),
            diagBar.heightAnchor.constraint(equalToConstant: 34),

            diskMeter.leadingAnchor.constraint(equalTo: diagBar.leadingAnchor, constant: 10),
            diskMeter.centerYAnchor.constraint(equalTo: diagBar.centerYAnchor),
            diskMeter.widthAnchor.constraint(equalToConstant: 120),
            diskMeter.heightAnchor.constraint(equalToConstant: 7),

            diskInfoLabel.leadingAnchor.constraint(equalTo: diskMeter.trailingAnchor, constant: 10),
            diskInfoLabel.centerYAnchor.constraint(equalTo: diagBar.centerYAnchor),
            diskInfoLabel.trailingAnchor.constraint(lessThanOrEqualTo: apfsPillBtn.leadingAnchor, constant: -10),

            apfsPillBtn.trailingAnchor.constraint(equalTo: quickSaveSnapBtn.leadingAnchor, constant: -8),
            apfsPillBtn.centerYAnchor.constraint(equalTo: diagBar.centerYAnchor),

            quickSaveSnapBtn.trailingAnchor.constraint(equalTo: diagBar.trailingAnchor, constant: -8),
            quickSaveSnapBtn.centerYAnchor.constraint(equalTo: diagBar.centerYAnchor)
        ])
    }

    private func buildAPFSDetailsBox() {
        apfsDetailBox.wantsLayer = true
        apfsDetailBox.layer?.cornerRadius = 7
        apfsDetailBox.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.08).cgColor
        apfsDetailBox.layer?.borderWidth = 0.5
        apfsDetailBox.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.28).cgColor
        apfsDetailBox.isHidden = true
        apfsDetailBox.translatesAutoresizingMaskIntoConstraints = false
        mainContentStack.addArrangedSubview(apfsDetailBox)

        apfsDetailLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        apfsDetailLabel.textColor = .secondaryLabelColor
        apfsDetailLabel.isSelectable = true
        apfsDetailLabel.translatesAutoresizingMaskIntoConstraints = false
        apfsDetailBox.addSubview(apfsDetailLabel)

        NSLayoutConstraint.activate([
            apfsDetailBox.widthAnchor.constraint(equalTo: mainContentStack.widthAnchor),
            apfsDetailLabel.topAnchor.constraint(equalTo: apfsDetailBox.topAnchor, constant: 8),
            apfsDetailLabel.bottomAnchor.constraint(equalTo: apfsDetailBox.bottomAnchor, constant: -8),
            apfsDetailLabel.leadingAnchor.constraint(equalTo: apfsDetailBox.leadingAnchor, constant: 10),
            apfsDetailLabel.trailingAnchor.constraint(equalTo: apfsDetailBox.trailingAnchor, constant: -10)
        ])
    }

    private func buildProgressStrip() {
        progressStrip.wantsLayer = true
        progressStrip.layer?.cornerRadius = 7
        progressStrip.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        progressStrip.isHidden = true
        progressStrip.translatesAutoresizingMaskIntoConstraints = false
        mainContentStack.addArrangedSubview(progressStrip)

        progressIndicator.style = .bar
        progressIndicator.isIndeterminate = true
        progressIndicator.controlSize = .small
        progressIndicator.translatesAutoresizingMaskIntoConstraints = false
        progressStrip.addSubview(progressIndicator)

        progressStatsLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        progressStatsLabel.textColor = .labelColor
        progressStatsLabel.translatesAutoresizingMaskIntoConstraints = false
        progressStrip.addSubview(progressStatsLabel)

        progressDirLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        progressDirLabel.textColor = .secondaryLabelColor
        progressDirLabel.lineBreakMode = .byTruncatingMiddle
        progressDirLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progressDirLabel.translatesAutoresizingMaskIntoConstraints = false
        progressStrip.addSubview(progressDirLabel)

        NSLayoutConstraint.activate([
            progressStrip.widthAnchor.constraint(equalTo: mainContentStack.widthAnchor),
            progressStrip.heightAnchor.constraint(equalToConstant: 44),

            progressIndicator.topAnchor.constraint(equalTo: progressStrip.topAnchor, constant: 6),
            progressIndicator.leadingAnchor.constraint(equalTo: progressStrip.leadingAnchor, constant: 10),
            progressIndicator.trailingAnchor.constraint(equalTo: progressStrip.trailingAnchor, constant: -10),

            progressStatsLabel.topAnchor.constraint(equalTo: progressIndicator.bottomAnchor, constant: 4),
            progressStatsLabel.leadingAnchor.constraint(equalTo: progressStrip.leadingAnchor, constant: 10),

            progressDirLabel.centerYAnchor.constraint(equalTo: progressStatsLabel.centerYAnchor),
            progressDirLabel.leadingAnchor.constraint(equalTo: progressStatsLabel.trailingAnchor, constant: 12),
            progressDirLabel.trailingAnchor.constraint(lessThanOrEqualTo: progressStrip.trailingAnchor, constant: -10)
        ])
    }

    private func buildRow4CategoryPills() {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        mainContentStack.addArrangedSubview(row)

        categoryStack.orientation = .horizontal
        categoryStack.alignment = .centerY
        categoryStack.spacing = 6
        categoryStack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(categoryStack)

        for (idx, cat) in DiskGrowthCategory.filterPillCases.enumerated() {
            let pill = RadarPillButton()
            pill.title = cat.displayTitle
            pill.tag = idx
            pill.pillActive = (cat == currentCategory)
            pill.target = self
            pill.action = #selector(categoryPillClicked(_:))
            categoryPills[cat] = pill
            categoryStack.addArrangedSubview(pill)
        }

        scanMetaLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        scanMetaLabel.textColor = .secondaryLabelColor
        scanMetaLabel.alignment = .right
        scanMetaLabel.lineBreakMode = .byTruncatingHead
        scanMetaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scanMetaLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(scanMetaLabel)

        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalTo: mainContentStack.widthAnchor),
            row.heightAnchor.constraint(equalToConstant: 26),

            categoryStack.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            categoryStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            scanMetaLabel.leadingAnchor.constraint(greaterThanOrEqualTo: categoryStack.trailingAnchor, constant: 10),
            scanMetaLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            scanMetaLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
    }

    private func buildRow5BreadcrumbBar() {
        crumbBar.translatesAutoresizingMaskIntoConstraints = false
        mainContentStack.addArrangedSubview(crumbBar)

        crumbStack.orientation = .horizontal
        crumbStack.alignment = .centerY
        crumbStack.spacing = 2
        crumbStack.translatesAutoresizingMaskIntoConstraints = false
        crumbBar.addSubview(crumbStack)

        scopeSummaryLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        scopeSummaryLabel.textColor = .secondaryLabelColor
        scopeSummaryLabel.alignment = .right
        scopeSummaryLabel.lineBreakMode = .byTruncatingMiddle
        scopeSummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        crumbBar.addSubview(scopeSummaryLabel)

        NSLayoutConstraint.activate([
            crumbBar.widthAnchor.constraint(equalTo: mainContentStack.widthAnchor),
            crumbBar.heightAnchor.constraint(equalToConstant: 22),

            crumbStack.leadingAnchor.constraint(equalTo: crumbBar.leadingAnchor),
            crumbStack.centerYAnchor.constraint(equalTo: crumbBar.centerYAnchor),
            crumbStack.trailingAnchor.constraint(lessThanOrEqualTo: scopeSummaryLabel.leadingAnchor, constant: -12),

            scopeSummaryLabel.trailingAnchor.constraint(equalTo: crumbBar.trailingAnchor),
            scopeSummaryLabel.centerYAnchor.constraint(equalTo: crumbBar.centerYAnchor)
        ])
    }

    private func buildMainTable() {
        let cols: [(String, String, CGFloat, CGFloat, NSTableColumn.ResizingOptions)] = [
            ("name", L("目录 / 文件", "Folder / File"), 410, 260, .autoresizingMask),
            ("growth", L("近期新增/改动", "Recent Growth"), 185, 145, .userResizingMask),
            ("total", L("目录总大小", "Total Size"), 102, 84, .userResizingMask),
            ("activity", L("最近活跃", "Last Active"), 94, 76, .userResizingMask),
            ("actions", L("操作", "Actions"), 172, 164, [])
        ]
        for (id, title, w, minW, resize) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = w
            c.minWidth = minW
            c.resizingMask = resize
            if id == "actions" {
                c.headerCell.alignment = .right
            } else {
                // 除纯操作列外，所有属性列均可点击表头升降序排序（名称默认升序，数值/时间默认降序）
                c.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name")
            }
            tableView.addTableColumn(c)
        }

        tableView.dataSource = self
        tableView.delegate = self
        tableView.sortDescriptors = [NSSortDescriptor(key: sortColumnID, ascending: sortAscending)]
        tableView.rowHeight = 48
        tableView.intercellSpacing = NSSize(width: 8, height: 0)
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = [.solidHorizontalGridLineMask]
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.target = self
        tableView.action = #selector(tableSingleClicked)
        tableView.doubleAction = #selector(tableDoubleClicked)
        tableView.menu = buildContextMenu()

        tableContainer.translatesAutoresizingMaskIntoConstraints = false
        tableContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        tableContainer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        mainContentStack.addArrangedSubview(tableContainer)

        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = false
        tableScroll.borderType = .bezelBorder
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableContainer.addSubview(tableScroll)

        // 空状态覆盖层放在独立的 tableContainer 内居中，绝不作为 NSScrollView 的直接子视图
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.isHidden = true
        tableContainer.addSubview(emptyStateView)

        emptyTitleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        emptyTitleLabel.textColor = .secondaryLabelColor
        emptyTitleLabel.alignment = .center
        emptyTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addSubview(emptyTitleLabel)

        emptySubLabel.font = .systemFont(ofSize: 11.5)
        emptySubLabel.textColor = .tertiaryLabelColor
        emptySubLabel.alignment = .center
        emptySubLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addSubview(emptySubLabel)

        emptyActionBtn.bezelStyle = .rounded
        emptyActionBtn.bezelColor = .controlAccentColor
        emptyActionBtn.target = self
        emptyActionBtn.action = #selector(emptyActionButtonClicked)
        emptyActionBtn.isHidden = true
        emptyActionBtn.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addSubview(emptyActionBtn)

        NSLayoutConstraint.activate([
            tableContainer.widthAnchor.constraint(equalTo: mainContentStack.widthAnchor),
            tableContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),

            tableScroll.topAnchor.constraint(equalTo: tableContainer.topAnchor),
            tableScroll.leadingAnchor.constraint(equalTo: tableContainer.leadingAnchor),
            tableScroll.trailingAnchor.constraint(equalTo: tableContainer.trailingAnchor),
            tableScroll.bottomAnchor.constraint(equalTo: tableContainer.bottomAnchor),

            emptyStateView.centerXAnchor.constraint(equalTo: tableContainer.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: tableContainer.centerYAnchor),
            emptyStateView.widthAnchor.constraint(lessThanOrEqualToConstant: 460),

            emptyTitleLabel.topAnchor.constraint(equalTo: emptyStateView.topAnchor),
            emptyTitleLabel.leadingAnchor.constraint(equalTo: emptyStateView.leadingAnchor),
            emptyTitleLabel.trailingAnchor.constraint(equalTo: emptyStateView.trailingAnchor),

            emptySubLabel.topAnchor.constraint(equalTo: emptyTitleLabel.bottomAnchor, constant: 6),
            emptySubLabel.leadingAnchor.constraint(equalTo: emptyStateView.leadingAnchor),
            emptySubLabel.trailingAnchor.constraint(equalTo: emptyStateView.trailingAnchor),

            emptyActionBtn.topAnchor.constraint(equalTo: emptySubLabel.bottomAnchor, constant: 12),
            emptyActionBtn.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            emptyActionBtn.bottomAnchor.constraint(equalTo: emptyStateView.bottomAnchor)
        ])
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: L("雷达操作", "Radar Actions"))
        let items: [(String, Selector)] = [
            (L("进入此目录逐层查看", "Browse Inside Folder"), #selector(ctxDrillInto)),
            (L("在 Prism 中定位", "Reveal in Prism"), #selector(ctxRevealInPrism)),
            (L("在系统位置显示", "Reveal in System"), #selector(ctxRevealInSystem)),
            (L("复制完整路径", "Copy Full Path"), #selector(ctxCopyPath)),
            (L("加入白名单（不再展示）", "Add to Whitelist"), #selector(ctxIgnore)),
            (L("移至废纸篓 (支持 ⌘Z)", "Move to Trash (⌘Z)"), #selector(ctxTrash))
        ]
        for (title, sel) in items {
            let mi = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            mi.target = self
            menu.addItem(mi)
        }
        return menu
    }

    // MARK: - Control Visibility & Column Headers

    private func syncControlVisibility() {
        let isDiff = (currentMode == .diff)
        let isFiles = (currentMode == .files)

        windowControl.isHidden = isDiff
        diffControlsStack.isHidden = !isDiff
        viewControl.isHidden = isFiles

        scanBtn.isHidden = isScanning
        cancelScanBtn.isHidden = !isScanning
        progressStrip.isHidden = !isScanning

        if let growthCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("growth")) {
            switch currentMode {
            case .lookback:
                growthCol.title = L("近期新增/改动", "Recent Growth")
            case .diff:
                growthCol.title = L("快照净变化", "Snapshot Delta")
            case .files:
                growthCol.title = L("文件体积", "File Size")
            }
        }
        if let totalCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("total")) {
            totalCol.title = isFiles ? L("占用空间", "Disk Usage") : L("目录总大小", "Total Size")
        }
    }

    // MARK: - In-Memory Scan Cache (0ms Ancestor / Subdirectory Reuse)

    private func cacheScanResult(_ result: DiskGrowthScanResult) {
        guard !result.wasCancelled else { return }
        cachedScans.removeAll { $0.rootPath == result.rootPath && $0.window == result.window }
        cachedScans.insert(result, at: 0)
        if cachedScans.count > 3 {
            cachedScans = Array(cachedScans.prefix(3))
        }
    }

    /// 查找内存缓存中已覆盖目标路径的扫描结果：优先精确命中，其次命中包含该子目录的最深祖先扫描（如已扫 ~ 则切换 ~/Desktop 零毫秒直出）
    private func findCachedScan(covering path: String, window: DiskGrowthWindow) -> DiskGrowthScanResult? {
        if let exact = cachedScans.first(where: { $0.window == window && $0.rootPath == path }) {
            return exact
        }
        let ancestorMatches = cachedScans.filter { $0.window == window && $0.dirNodes[path] != nil }
        if let deepest = ancestorMatches.max(by: { $0.rootPath.count < $1.rootPath.count }) {
            return deepest
        }
        if currentMode == .diff {
            if let exactDiff = cachedScans.first(where: { $0.rootPath == path }) {
                return exactDiff
            }
            return cachedScans
                .filter { $0.dirNodes[path] != nil }
                .max(by: { $0.rootPath.count < $1.rootPath.count })
        }
        return nil
    }

    @discardableResult
    private func tryApplyCachedScan(for path: String, window: DiskGrowthWindow) -> Bool {
        guard let hit = findCachedScan(covering: path, window: window) else { return false }
        lastScan = hit
        currentBrowsePath = path
        scanBtn.title = L("重新扫描", "Rescan")
        if hit.rootPath == path {
            scanMetaLabel.stringValue = L(
                "已复用内存缓存 (0ms) · 点「重新扫描」可刷新",
                "Reused memory cache (0ms) · Click Rescan to refresh"
            )
        } else {
            let parentShort = (hit.rootPath as NSString).abbreviatingWithTildeInPath
            scanMetaLabel.stringValue = L(
                "已复用 \(parentShort) 内存缓存 (0ms) · 点「重新扫描」可刷新",
                "Reused \(parentShort) cache (0ms) · Click Rescan to refresh"
            )
        }
        refreshBrowseView()
        return true
    }

    private func cancelInFlightScanQuietly() {
        guard isScanning else { return }
        scanGeneration += 1
        activeScanTask?.cancel()
        activeScanTask = nil
        isScanning = false
        progressIndicator.stopAnimation(nil)
        syncControlVisibility()
    }

    private func showReadyToScanState() {
        let shortPath = (scanRootURL.path as NSString).abbreviatingWithTildeInPath
        scanBtn.title = L("开始扫描", "Start Scan")
        scanMetaLabel.stringValue = L("待扫描", "Ready")
        renderEmptyState(
            title: L("已选定 \(shortPath)，点击「开始扫描」定位膨胀源头", "Ready to scan \(shortPath)"),
            subtitle: L("按需扫描 · 零后台驻留 · 扫完后切入任意子目录将自动 0ms 复用内存结果", "On-demand scan · Zero background overhead · Subfolders reuse memory in 0ms"),
            action: .startScan
        )
    }

    private func handleTargetOrWindowChange(autoStartIfMiss: Bool) {
        cancelInFlightScanQuietly()
        reloadSnapshotsUI()
        if tryApplyCachedScan(for: scanRootURL.path, window: currentWindow) {
            return
        }
        if autoStartIfMiss {
            startScan()
        } else {
            lastScan = nil
            lastBrowse = nil
            displayedItems = []
            rebuildBreadcrumbs(crumbs: [])
            scopeSummaryLabel.stringValue = ""
            tableView.reloadData()
            showReadyToScanState()
        }
    }

    // MARK: - Scan Execution

    private func startScan(bypassCache: Bool = false) {
        scanGeneration += 1
        let gen = scanGeneration
        activeScanTask?.cancel()

        let root = scanRootURL
        let win = currentWindow
        let svc = service
        trashedPaths.removeAll()
        currentBrowsePath = root.path

        isScanning = true
        emptyStateView.isHidden = true
        syncControlVisibility()
        progressIndicator.startAnimation(nil)
        progressStatsLabel.stringValue = L("正在启动并发扫描…", "Starting parallel scan…")
        progressDirLabel.stringValue = (root.path as NSString).abbreviatingWithTildeInPath
        scanMetaLabel.stringValue = L("扫描中…", "Scanning…")

        activeScanCancelFlag?.cancel()
        let cancelFlag = DiskGrowthRadarService.ScanCancelFlag()
        activeScanCancelFlag = cancelFlag
        activeScanTask = Task { @MainActor [weak self] in
            let progressCB: @Sendable (DiskGrowthScanProgress) -> Void = { [weak self] prog in
                Task { @MainActor [weak self] in
                    guard let self, self.scanGeneration == gen else { return }
                    let cloudStr = prog.skippedCloudCount > 0
                        ? L(" · 跳过 \(prog.skippedCloudCount) iCloud 占位", " · \(prog.skippedCloudCount) iCloud skipped")
                        : ""
                    self.progressStatsLabel.stringValue = String(
                        format: L("已扫 %d 目录 · %d 文件%@ · %.1fs", "Scanned %d dirs · %d files%@ · %.1fs"),
                        prog.scannedDirs, prog.scannedFiles, cloudStr, prog.elapsedSeconds
                    )
                    self.progressDirLabel.stringValue = (prog.currentDir as NSString).abbreviatingWithTildeInPath
                }
            }

            let worker = Task.detached(priority: .userInitiated) {
                svc.scan(
                    rootURL: root,
                    window: win,
                    minFileBytes: 1_048_576,
                    bypassCache: bypassCache,
                    isCancelled: { cancelFlag.isCancelled },
                    onProgress: progressCB
                )
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                cancelFlag.cancel()
                worker.cancel()
            }

            guard let self, !Task.isCancelled, self.scanGeneration == gen else { return }
            if self.activeScanCancelFlag === cancelFlag {
                self.activeScanCancelFlag = nil
            }
            self.isScanning = false
            self.progressIndicator.stopAnimation(nil)
            self.lastScan = result
            self.currentBrowsePath = result.rootPath
            self.scanBtn.title = L("重新扫描", "Rescan")
            self.cacheScanResult(result)
            self.syncControlVisibility()

            // 自动快照（开启且超过 30 分钟冷却时静默保存轻量快照）
            if !result.wasCancelled {
                _ = svc.autoSaveSnapshotIfNeeded(from: result)
            }

            let cloudSuffix = result.skippedCloudCount > 0
                ? L(" · 跳过 \(result.skippedCloudCount) iCloud 占位", " · \(result.skippedCloudCount) iCloud skipped")
                : ""
            let statusWord = result.wasCancelled ? L("已取消", "Cancelled") : L("完成", "Done")
            self.scanMetaLabel.stringValue = String(
                format: L("%@ (%.2fs) · %@ 目录 · %@ 文件%@", "%@ (%.2fs) · %@ dirs · %@ files%@"),
                statusWord,
                result.elapsedSeconds,
                Self.formatCount(result.totalDirs),
                Self.formatCount(result.totalFiles),
                cloudSuffix
            )

            self.reloadSnapshotsUI()
            self.refreshDiagnosticsAsync()
            self.refreshBrowseView()
        }
    }

    // MARK: - 0ms In-Memory Browse Refresh

    private func refreshBrowseView() {
        guard let scan = lastScan else {
            lastBrowse = nil
            displayedItems = []
            rebuildBreadcrumbs(crumbs: [])
            scopeSummaryLabel.stringValue = ""
            tableView.reloadData()
            if !isScanning {
                showReadyToScanState()
            }
            return
        }

        let res = service.browse(
            scan: scan,
            path: currentBrowsePath,
            mode: currentMode,
            view: currentView,
            snapshotID: selectedSnapshotID,
            category: currentCategory,
            minBytes: currentMinBytes,
            trashedPaths: trashedPaths
        )
        lastBrowse = res
        currentBrowsePath = res.currentPath

        rebuildBreadcrumbs(crumbs: res.breadcrumbs)
        updateScopeSummary(res)
        applySortAndReload()

        if res.items.isEmpty {
            if currentMode == .diff && res.baselineMeta == nil {
                renderEmptyState(
                    title: L("当前目录还没有基准快照", "No baseline snapshot for this folder yet"),
                    subtitle: L("点击下方按钮保存一份轻量快照（仅几十 KB），下次扫描即可一键对比每个目录的精确净增量。", "Save a lightweight snapshot (~tens of KB) now to track exact folder growth on future scans."),
                    action: .saveSnapshot
                )
            } else {
                renderEmptyState(
                    title: L("当前筛选条件下暂无匹配项", "No matching items for current filters"),
                    subtitle: L("可尝试降低最小体积阈值（如 ≥ 1 MB）、切换「逐层浏览」或点击「全部」分类查看。", "Try lowering the minimum size threshold (e.g. ≥ 1 MB), switching to Tree view, or selecting All categories."),
                    action: .none
                )
            }
        } else {
            emptyStateView.isHidden = true
        }
    }

    private func renderEmptyState(title: String, subtitle: String, action: EmptyActionKind) {
        currentEmptyAction = action
        emptyTitleLabel.stringValue = title
        emptySubLabel.stringValue = subtitle
        switch action {
        case .none:
            emptyActionBtn.isHidden = true
        case .startScan:
            emptyActionBtn.title = L("开始扫描", "Start Scan")
            emptyActionBtn.isHidden = false
        case .saveSnapshot:
            emptyActionBtn.title = L("立即保存轻量快照", "Save Snapshot Now")
            emptyActionBtn.isHidden = false
        }
        emptyStateView.isHidden = false
    }

    private func rebuildBreadcrumbs(crumbs: [DiskGrowthBreadcrumb]) {
        for v in crumbStack.arrangedSubviews {
            crumbStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard !crumbs.isEmpty else { return }

        for (idx, c) in crumbs.enumerated() {
            if idx > 0 {
                let sep = NSTextField(labelWithString: "›")
                sep.font = .systemFont(ofSize: 12, weight: .regular)
                sep.textColor = .tertiaryLabelColor
                crumbStack.addArrangedSubview(sep)
            }
            let isLast = (idx == crumbs.count - 1)
            let btn = NSButton(title: c.name, target: self, action: #selector(breadcrumbClicked(_:)))
            btn.isBordered = false
            btn.tag = idx
            btn.toolTip = c.path
            btn.font = .systemFont(ofSize: 12, weight: isLast ? .semibold : .medium)
            btn.contentTintColor = isLast ? .labelColor : .secondaryLabelColor
            crumbStack.addArrangedSubview(btn)
        }
    }

    private func updateScopeSummary(_ res: DiskGrowthBrowseResult) {
        let totalStr = Self.formatBytes(res.scopeTotalBytes)
        let attr = NSMutableAttributedString()
        let dimAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let boldAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]

        if res.mode == .diff, let delta = res.scopeDeltaBytes {
            attr.append(NSAttributedString(string: L("当前总计 ", "Total "), attributes: dimAttrs))
            attr.append(NSAttributedString(string: totalStr, attributes: boldAttrs))
            attr.append(NSAttributedString(string: L("  ·  较基准快照 ", "  ·  vs. Snapshot "), attributes: dimAttrs))
            let sign = delta >= 0 ? "+" : "−"
            let dColor: NSColor = delta > 0 ? .systemRed : (delta < 0 ? .systemGreen : .secondaryLabelColor)
            attr.append(NSAttributedString(
                string: "\(sign)\(Self.formatBytes(abs(delta)))",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
                    .foregroundColor: dColor
                ]
            ))
        } else {
            let recentStr = Self.formatBytes(res.scopeRecentBytes)
            attr.append(NSAttributedString(string: L("当前范围总计 ", "Scope Total "), attributes: dimAttrs))
            attr.append(NSAttributedString(string: totalStr, attributes: boldAttrs))
            attr.append(NSAttributedString(string: L("  ·  近期活跃 ", "  ·  Recent "), attributes: dimAttrs))
            attr.append(NSAttributedString(string: recentStr, attributes: boldAttrs))
            attr.append(NSAttributedString(
                string: L(" (\(Self.formatCount(res.scopeRecentFiles)) 文件)", " (\(Self.formatCount(res.scopeRecentFiles)) files)"),
                attributes: dimAttrs
            ))
        }
        scopeSummaryLabel.attributedStringValue = attr
    }

    // MARK: - Diagnostics & Snapshots UI

    private func refreshDiagnosticsAsync() {
        let targetURL = scanRootURL
        Task.detached(priority: .utility) { [weak self] in
            let diag = DiskGrowthRadarService.readVolumeDiagnostics(for: targetURL)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.lastDiagnostics = diag
                self.renderDiagnostics(diag)
            }
        }
    }

    private func renderDiagnostics(_ diag: DiskGrowthVolumeDiagnostics) {
        diskMeter.update(totalBytes: diag.totalBytes, availableBytes: diag.availableBytes, purgeableBytes: diag.purgeableBytes)

        let availStr = Self.formatBytes(diag.availableBytes)
        let totalStr = Self.formatBytes(diag.totalBytes)
        let purgeStr = Self.formatBytes(diag.purgeableBytes)
        let isTight = diag.availableBytes < 20 * 1_000_000_000

        let dimAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let availAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: isTight ? NSColor.systemRed : NSColor.labelColor
        ]
        let boldAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]

        let attr = NSMutableAttributedString()
        attr.append(NSAttributedString(string: L("可用 ", "Available "), attributes: dimAttrs))
        attr.append(NSAttributedString(string: availStr, attributes: availAttrs))
        attr.append(NSAttributedString(string: " / \(totalStr)", attributes: dimAttrs))
        if diag.purgeableBytes > 0 {
            attr.append(NSAttributedString(string: L("    系统可清除 ", "    Purgeable "), attributes: dimAttrs))
            attr.append(NSAttributedString(string: purgeStr, attributes: boldAttrs))
        }
        diskInfoLabel.attributedStringValue = attr

        if diag.localSnapshotNames.isEmpty {
            apfsPillBtn.title = L("无 APFS 本地快照", "No APFS Snapshots")
            apfsPillBtn.customTint = .systemGreen
            apfsDetailLabel.stringValue = L(
                "当前系统卷未检测到 APFS 本地时间机器快照（只读诊断，不执行任何删除）。",
                "No local APFS Time Machine snapshots detected on this volume (read-only check)."
            )
        } else {
            apfsPillBtn.title = L("APFS 本地快照：\(diag.localSnapshotNames.count) 个（只读）", "APFS Snapshots: \(diag.localSnapshotNames.count) (Read-Only)")
            apfsPillBtn.customTint = .systemOrange
            let listText = diag.localSnapshotNames.map { "• \($0)" }.joined(separator: "\n")
            apfsDetailLabel.stringValue = L(
                "检测到以下 APFS 本地快照（macOS 会在空间紧张时自动清理；本面板严格只读，不自动执行 thinlocalsnapshots）：\n\(listText)",
                "Detected local APFS snapshots (macOS purges these automatically when needed; read-only view):\n\(listText)"
            )
        }
    }

    private func reloadSnapshotsUI() {
        snapshots = service.listSnapshots(forRoot: scanRootURL.path)
        snapshotPopup.removeAllItems()
        if snapshots.isEmpty {
            snapshotPopup.addItem(withTitle: L("暂无基准快照", "No Snapshots"))
            snapshotPopup.isEnabled = false
            deleteSnapBtn.isEnabled = false
            selectedSnapshotID = nil
        } else {
            snapshotPopup.isEnabled = true
            deleteSnapBtn.isEnabled = true
            for meta in snapshots {
                let ts = snapshotDateFormatter.string(from: Date(timeIntervalSince1970: meta.createdAt))
                let tot = Self.formatBytes(meta.totalBytes)
                let kb = Self.formatBytes(meta.fileSizeBytes)
                snapshotPopup.addItem(withTitle: "\(ts) · \(tot) (\(kb))")
            }
            if let sel = selectedSnapshotID, let idx = snapshots.firstIndex(where: { $0.id == sel }) {
                snapshotPopup.selectItem(at: idx)
            } else {
                selectedSnapshotID = snapshots.first?.id
                snapshotPopup.selectItem(at: 0)
            }
        }
    }

    private func refreshWhitelistButton() {
        let count = service.loadWhitelist().count
        whitelistBtn.title = L("白名单 (\(count))", "Whitelist (\(count))")
    }

    // MARK: - Actions

    @objc private func emptyActionButtonClicked() {
        switch currentEmptyAction {
        case .startScan:
            scanButtonClicked()
        case .saveSnapshot:
            saveSnapshotClicked()
        case .none:
            break
        }
    }

    @objc private func scopeChanged() {
        let target: URL = (scopeControl.selectedSegment == 0)
            ? initialRootURL
            : FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        scanRootURL = target
        currentBrowsePath = target.path
        pathField.stringValue = target.path
        handleTargetOrWindowChange(autoStartIfMiss: false)
    }

    @objc private func pathFieldSubmitted() {
        let raw = pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let expanded = (raw as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            NSSound.beep()
            return
        }
        let target = URL(fileURLWithPath: expanded).standardizedFileURL
        scanRootURL = target
        currentBrowsePath = target.path
        pathField.stringValue = target.path
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if target.path == initialRootURL.path {
            scopeControl.selectedSegment = 0
        } else if target.path == homePath {
            scopeControl.selectedSegment = 1
        }
        handleTargetOrWindowChange(autoStartIfMiss: true)
    }

    @objc private func pickCustomFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = scanRootURL
        panel.prompt = L("追踪此目录", "Track This Folder")
        if panel.runModal() == .OK, let url = panel.url?.standardizedFileURL {
            scanRootURL = url
            currentBrowsePath = url.path
            pathField.stringValue = url.path
            handleTargetOrWindowChange(autoStartIfMiss: false)
        }
    }

    @objc private func scanButtonClicked() {
        // 如果用户在路径栏改了路径但没按回车，点扫描时也同步生效
        let raw = pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                scanRootURL = URL(fileURLWithPath: expanded).standardizedFileURL
                pathField.stringValue = scanRootURL.path
            }
        }
        startScan(bypassCache: lastScan != nil)
    }

    @objc private func cancelScanClicked() {
        cancelInFlightScanQuietly()
        if lastScan != nil {
            refreshBrowseView()
            scanMetaLabel.stringValue = L("已取消扫描", "Scan cancelled")
        } else {
            showReadyToScanState()
            scanMetaLabel.stringValue = L("已取消扫描", "Scan cancelled")
        }
    }

    @objc private func openWhitelistSheet() {
        let sheet = RadarWhitelistSheetController(service: service)
        sheet.onWhitelistChanged = { [weak self] in
            guard let self else { return }
            self.refreshWhitelistButton()
            self.refreshBrowseView()
        }
        self.whitelistSheet = sheet
        if let parentWin = window, let sheetWin = sheet.window {
            parentWin.beginSheet(sheetWin) { [weak self] _ in
                self?.whitelistSheet = nil
            }
        } else {
            sheet.showWindow(nil)
        }
    }

    @objc private func modeChanged() {
        switch modeControl.selectedSegment {
        case 0: currentMode = .lookback
        case 1: currentMode = .diff
        default: currentMode = .files
        }
        syncControlVisibility()
        if lastScan == nil && !isScanning {
            _ = tryApplyCachedScan(for: scanRootURL.path, window: currentWindow)
        } else {
            refreshBrowseView()
        }
    }

    @objc private func windowChanged() {
        let idx = max(0, min(DiskGrowthWindow.allCases.count - 1, windowControl.selectedSegment))
        currentWindow = DiskGrowthWindow.allCases[idx]
        handleTargetOrWindowChange(autoStartIfMiss: false)
    }

    @objc private func viewModeChanged() {
        currentView = (viewControl.selectedSegment == 0) ? .hotspots : .tree
        refreshBrowseView()
    }

    @objc private func minSizeChanged() {
        let map: [Int64] = [1_048_576, 10_485_760, 52_428_800, 104_857_600]
        let idx = max(0, min(map.count - 1, minSizePopup.indexOfSelectedItem))
        currentMinBytes = map[idx]
        // 0ms 内存实时筛选，绝不重扫磁盘！
        refreshBrowseView()
    }

    @objc private func categoryPillClicked(_ sender: NSButton) {
        let cases = DiskGrowthCategory.filterPillCases
        guard sender.tag >= 0, sender.tag < cases.count else { return }
        currentCategory = cases[sender.tag]
        for (cat, pill) in categoryPills {
            pill.pillActive = (cat == currentCategory)
        }
        refreshBrowseView()
    }

    @objc private func toggleAPFSDetails() {
        apfsDetailsExpanded.toggle()
        apfsDetailBox.isHidden = !apfsDetailsExpanded
    }

    @objc private func snapshotSelectionChanged() {
        let idx = snapshotPopup.indexOfSelectedItem
        guard idx >= 0, idx < snapshots.count else { return }
        selectedSnapshotID = snapshots[idx].id
        refreshBrowseView()
    }

    @objc private func saveSnapshotClicked() {
        guard let scan = lastScan else {
            NSSound.beep()
            return
        }
        do {
            let meta = try service.saveSnapshot(from: scan)
            selectedSnapshotID = meta.id
            reloadSnapshotsUI()
            refreshBrowseView()
            let sizeStr = Self.formatBytes(meta.fileSizeBytes)
            scanMetaLabel.stringValue = L("✓ 已存轻量快照（\(meta.dirCount) 目录 · 仅 \(sizeStr)）", "✓ Snapshot saved (\(meta.dirCount) dirs · \(sizeStr))")
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func deleteSnapshotClicked() {
        guard let id = selectedSnapshotID else { return }
        service.deleteSnapshot(id: id)
        selectedSnapshotID = nil
        reloadSnapshotsUI()
        refreshBrowseView()
    }

    @objc private func autoSnapToggled() {
        service.setAutoSaveSnapshotEnabled(autoSnapCheck.state == .on)
    }

    @objc private func breadcrumbClicked(_ sender: NSButton) {
        guard let crumbs = lastBrowse?.breadcrumbs, sender.tag >= 0, sender.tag < crumbs.count else { return }
        currentBrowsePath = crumbs[sender.tag].path
        refreshBrowseView()
    }

    // MARK: - Row Interactions (Drill-Down + Inline Buttons + Context Menu)

    private func applySortAndReload() {
        guard let rawItems = lastBrowse?.items else {
            displayedItems = []
            tableView.reloadData()
            return
        }
        let key = sortColumnID
        let asc = sortAscending
        displayedItems = rawItems.sorted { a, b in
            let cmp: ComparisonResult
            switch key {
            case "name":
                cmp = a.name.localizedStandardCompare(b.name)
            case "total":
                if a.totalBytes != b.totalBytes {
                    cmp = a.totalBytes < b.totalBytes ? .orderedAscending : .orderedDescending
                } else {
                    cmp = .orderedSame
                }
            case "activity":
                if a.latestActivity != b.latestActivity {
                    cmp = a.latestActivity < b.latestActivity ? .orderedAscending : .orderedDescending
                } else {
                    cmp = .orderedSame
                }
            default: // "growth"
                if a.growthBytes != b.growthBytes {
                    cmp = a.growthBytes < b.growthBytes ? .orderedAscending : .orderedDescending
                } else {
                    cmp = .orderedSame
                }
            }
            if cmp != .orderedSame {
                return asc ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            }
            if a.growthBytes != b.growthBytes { return a.growthBytes > b.growthBytes }
            if a.totalBytes != b.totalBytes { return a.totalBytes > b.totalBytes }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        tableView.reloadData()
    }

    private func item(at row: Int) -> DiskGrowthBrowseItem? {
        guard row >= 0, row < displayedItems.count else { return nil }
        return displayedItems[row]
    }

    private func drillInto(_ item: DiskGrowthBrowseItem) {
        guard item.isDirectory else { return }
        currentBrowsePath = item.path
        if currentView == .hotspots {
            currentView = .tree
            viewControl.selectedSegment = 1
        }
        refreshBrowseView()
    }

    @objc private func tableSingleClicked() {
        // 仅点击名称列中的目录时直接下钻（与原版交互一致），点击操作列不误触
        let row = tableView.clickedRow
        let col = tableView.clickedColumn
        guard col == 0, let it = item(at: row), it.isDirectory else { return }
        drillInto(it)
    }

    @objc private func tableDoubleClicked() {
        let row = tableView.clickedRow
        guard let it = item(at: row) else { return }
        if it.isDirectory {
            drillInto(it)
        } else {
            revealItemInPrism(it)
        }
    }

    private func revealItemInPrism(_ item: DiskGrowthBrowseItem) {
        if let onRevealInPrism {
            onRevealInPrism(item.url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        }
    }

    private func ignoreItem(_ item: DiskGrowthBrowseItem) {
        service.addToWhitelist(item.path)
        refreshWhitelistButton()
        refreshBrowseView()
    }

    private func trashItem(_ item: DiskGrowthBrowseItem) {
        guard !item.isProtected else {
            NSSound.beep()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("将「\(item.name)」移至废纸篓？", "Move \"\(item.name)\" to Trash?")
        alert.informativeText = L(
            "路径：\((item.path as NSString).abbreviatingWithTildeInPath)\n占用：\(Self.formatBytes(item.totalBytes))\n移入系统废纸篓后仍可随时按 ⌘Z 撤销恢复。",
            "Path: \((item.path as NSString).abbreviatingWithTildeInPath)\nSize: \(Self.formatBytes(item.totalBytes))\nCan be restored anytime via ⌘Z Undo."
        )
        alert.addButton(withTitle: L("移至废纸篓", "Move to Trash"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            _ = try FileOperationQueue.shared.trashItems([item.url])
            trashedPaths.insert(item.path)
            refreshBrowseView()
            refreshDiagnosticsAsync()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func rowRevealBtnClicked(_ sender: NSButton) {
        guard let it = item(at: sender.tag) else { return }
        revealItemInPrism(it)
    }

    @objc private func rowIgnoreBtnClicked(_ sender: NSButton) {
        guard let it = item(at: sender.tag) else { return }
        ignoreItem(it)
    }

    @objc private func rowTrashBtnClicked(_ sender: NSButton) {
        guard let it = item(at: sender.tag) else { return }
        trashItem(it)
    }

    private func contextTargetItem() -> DiskGrowthBrowseItem? {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        return item(at: row)
    }

    @objc private func ctxDrillInto() {
        guard let it = contextTargetItem(), it.isDirectory else { return }
        drillInto(it)
    }

    @objc private func ctxRevealInPrism() {
        guard let it = contextTargetItem() else { return }
        revealItemInPrism(it)
    }

    @objc private func ctxRevealInSystem() {
        guard let it = contextTargetItem() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([it.url])
    }

    @objc private func ctxCopyPath() {
        guard let it = contextTargetItem() else { return }
        ClipboardHistoryService.shared.writePlainStringToPasteboard(it.path, suppressCapture: true)
    }

    @objc private func ctxIgnore() {
        guard let it = contextTargetItem() else { return }
        ignoreItem(it)
    }

    @objc private func ctxTrash() {
        guard let it = contextTargetItem() else { return }
        trashItem(it)
    }

    // MARK: - NSTableViewDataSource / Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        displayedItems.count
    }

    public func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let desc = tableView.sortDescriptors.first, let key = desc.key else { return }
        sortColumnID = key
        sortAscending = desc.ascending
        applySortAndReload()
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let it = item(at: row), let colID = tableColumn?.identifier.rawValue else { return nil }

        switch colID {
        case "name":
            return makeNameCell(for: it)
        case "growth":
            return makeGrowthCell(for: it, maxGrowth: lastBrowse?.maxGrowthBytes ?? 1)
        case "total":
            let container = NSView()
            let tf = NSTextField(labelWithString: Self.formatBytes(it.totalBytes))
            tf.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            tf.textColor = .secondaryLabelColor
            tf.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(tf)
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -2),
                tf.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            return container
        case "activity":
            let container = NSView()
            let tf = NSTextField(labelWithString: Self.formatRelativeTime(it.latestActivity))
            tf.font = .systemFont(ofSize: 11.5)
            tf.textColor = .secondaryLabelColor
            tf.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(tf)
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -2),
                tf.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            return container
        case "actions":
            return makeActionsCell(for: it, row: row)
        default:
            return nil
        }
    }

    private func makeNameCell(for item: DiskGrowthBrowseItem) -> NSView {
        let cell = NSView()
        cell.toolTip = item.path

        let iconView = NSImageView()
        let symName = item.isDirectory ? "folder.fill" : "doc.fill"
        if let img = NSImage(systemSymbolName: symName, accessibilityDescription: nil) {
            iconView.image = img
            iconView.contentTintColor = item.isDirectory ? .secondaryLabelColor : .tertiaryLabelColor
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(iconView)

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(titleRow)

        let titleLbl = NSTextField(labelWithString: item.name)
        titleLbl.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLbl.textColor = .labelColor
        titleLbl.lineBreakMode = .byTruncatingMiddle
        titleLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleRow.addArrangedSubview(titleLbl)

        if item.isNew {
            titleRow.addArrangedSubview(RadarInlineBadge(text: L("新增", "NEW"), tint: .systemRed))
        }

        if let (tagText, tagColor) = Self.categoryBadgeInfo(item.category) {
            titleRow.addArrangedSubview(RadarInlineBadge(text: tagText, tint: tagColor))
        }

        let subLbl = NSTextField(labelWithString: item.relPath)
        subLbl.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        subLbl.textColor = .tertiaryLabelColor
        subLbl.lineBreakMode = .byTruncatingMiddle
        subLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subLbl.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(subLbl)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            iconView.topAnchor.constraint(equalTo: cell.topAnchor, constant: 9),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            titleRow.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleRow.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            titleRow.topAnchor.constraint(equalTo: cell.topAnchor, constant: 7),

            subLbl.leadingAnchor.constraint(equalTo: iconView.leadingAnchor),
            subLbl.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            subLbl.topAnchor.constraint(equalTo: titleRow.bottomAnchor, constant: 3)
        ])
        return cell
    }

    private func makeGrowthCell(for item: DiskGrowthBrowseItem, maxGrowth: Int64) -> NSView {
        let cell = NSView()
        let denom = max(Int64(1), maxGrowth)
        let ratio = min(1.0, max(0.02, Double(abs(item.growthBytes)) / Double(denom)))
        let isShrunk = (currentMode == .diff && item.growthBytes < 0)
        let isHot = !isShrunk && ratio >= 0.60

        let valueText: String
        if currentMode == .diff {
            let sign = item.growthBytes >= 0 ? "+" : "−"
            valueText = "\(sign)\(Self.formatBytes(abs(item.growthBytes)))"
        } else {
            valueText = Self.formatBytes(item.growthBytes)
        }

        let valLbl = NSTextField(labelWithString: valueText)
        valLbl.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        if isShrunk {
            valLbl.textColor = .systemGreen
        } else if isHot {
            valLbl.textColor = .systemRed
        } else {
            valLbl.textColor = .labelColor
        }
        valLbl.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(valLbl)

        let bar = RadarGrowthBarView()
        bar.fraction = CGFloat(ratio)
        bar.tone = isShrunk ? .shrunk : (isHot ? .hot : .normal)
        bar.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(bar)

        NSLayoutConstraint.activate([
            valLbl.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            valLbl.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            valLbl.topAnchor.constraint(equalTo: cell.topAnchor, constant: 9),

            bar.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            bar.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            bar.topAnchor.constraint(equalTo: valLbl.bottomAnchor, constant: 6),
            bar.heightAnchor.constraint(equalToConstant: 4)
        ])
        return cell
    }

    private func makeActionsCell(for item: DiskGrowthBrowseItem, row: Int) -> NSView {
        let cell = NSView()
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)

        let revealBtn = RadarRowActionButton()
        revealBtn.title = L("定位", "Reveal")
        revealBtn.tag = row
        revealBtn.target = self
        revealBtn.action = #selector(rowRevealBtnClicked(_:))
        revealBtn.toolTip = L("在 Prism 标签页中定位", "Reveal in Prism")
        revealBtn.refreshAppearance()
        stack.addArrangedSubview(revealBtn)

        let ignoreBtn = RadarRowActionButton()
        ignoreBtn.title = L("忽略", "Ignore")
        ignoreBtn.tag = row
        ignoreBtn.target = self
        ignoreBtn.action = #selector(rowIgnoreBtnClicked(_:))
        ignoreBtn.toolTip = L("加入白名单，不再追踪此项", "Add to whitelist")
        ignoreBtn.refreshAppearance()
        stack.addArrangedSubview(ignoreBtn)

        let trashBtn = RadarRowActionButton()
        trashBtn.title = L("废纸篓", "Trash")
        trashBtn.isDestructive = true
        trashBtn.isEnabled = !item.isProtected
        trashBtn.tag = row
        trashBtn.target = self
        trashBtn.action = #selector(rowTrashBtnClicked(_:))
        trashBtn.toolTip = item.isProtected
            ? L("系统核心保护路径，禁止直接移入废纸篓", "Protected system path")
            : L("移至系统废纸篓（支持 ⌘Z 撤销）", "Move to Trash (⌘Z Undo)")
        trashBtn.refreshAppearance()
        stack.addArrangedSubview(trashBtn)

        NSLayoutConstraint.activate([
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    // MARK: - Formatting Helpers

    private static func categoryBadgeInfo(_ cat: DiskGrowthCategory) -> (String, NSColor)? {
        switch cat {
        case .cache: return (cat.shortTag, .systemOrange)
        case .devModel: return (cat.shortTag, .systemPurple)
        case .logs: return (cat.shortTag, .systemTeal)
        case .mediaArchive: return (cat.shortTag, .systemBlue)
        case .all, .other: return nil
        }
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func formatCount(_ n: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)
    }

    private static func formatRelativeTime(_ ts: Double) -> String {
        guard ts > 0 else { return "—" }
        let delta = max(0, Date().timeIntervalSince1970 - ts)
        if delta < 60 { return L("刚刚", "Just now") }
        if delta < 3600 { return L("\(Int(delta / 60)) 分钟前", "\(Int(delta / 60))m ago") }
        if delta < 86400 { return L("\(Int(delta / 3600)) 小时前", "\(Int(delta / 3600))h ago") }
        return L("\(Int(delta / 86400)) 天前", "\(Int(delta / 86400))d ago")
    }
}
