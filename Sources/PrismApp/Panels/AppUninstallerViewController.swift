import Foundation
import AppKit
import PrismCore

/// 严格贴合内容高度的自定义头部卡片容器（替代 NSBox，彻底避免 Auto Layout 垂直撑爆与底部表格重叠）
private final class UninstallerHeaderCardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.cornerRadius = 10
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
        }
    }
}

/// 原生 macOS 应用卸载与残留清理分栏视图（嵌入在清理中心第 3 标签页，全部通过废纸篓安全卸载支持 ⌘Z 撤销）
@MainActor
public final class AppUninstallerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {

    public var onUninstalled: (() -> Void)?

    private enum AppSortMode: Int {
        case name = 0
        case size = 1
    }

    /// 规范化版本号展示（避免 `v2.36.0` 被重复拼接为 `vv2.36.0`）
    public static func formatVersionDisplay(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return trimmed
        }
        return "v\(trimmed)"
    }

    // MARK: - 数据状态

    private var allApps: [InstalledAppEntry] = []
    private var filteredApps: [InstalledAppEntry] = []
    private var selectedApp: InstalledAppEntry?
    private var currentPlan: AppUninstallPlan?
    private var checkedRemnantIDs = Set<String>()
    private var pendingSelectAppURL: URL?
    private var sortMode: AppSortMode = .name

    private var discoverTask: Task<Void, Never>?
    private var sizeCalcTask: Task<Void, Never>?
    private var planTask: Task<Void, Never>?
    private var uninstallTask: Task<Void, Never>?
    private var discoverGeneration: Int = 0
    private var planGeneration: Int = 0
    private var localizationObserver: NSObjectProtocol?

    // MARK: - 左侧控件

    private let searchField = NSSearchField()
    private let sortPopup = NSPopUpButton()
    private let addCustomDirBtn = NSButton(title: "", target: nil, action: nil)
    private let refreshBtn = NSButton(title: "", target: nil, action: nil)
    private let appListStatusLabel = NSTextField(labelWithString: "")
    private let appsTableView = NSTableView()

    // MARK: - 右侧控件

    private let headerCard = UninstallerHeaderCardView()
    private let appIconView = NSImageView()
    private let appTitleLabel = NSTextField(labelWithString: "")
    private let appMetaLabel = NSTextField(labelWithString: "")
    private let runningBadgeLabel = NSTextField(labelWithString: "")
    private let missingBundleIDBannerLabel = NSTextField(wrappingLabelWithString: "")
    private let revealAppBtn = NSButton(title: "", target: nil, action: nil)

    private let remnantsHeaderLabel = NSTextField(labelWithString: "")
    private let selectAllRemnantsBtn = NSButton(title: "", target: nil, action: nil)
    private let selectHighOnlyBtn = NSButton(title: "", target: nil, action: nil)
    private let clearSelectionBtn = NSButton(title: "", target: nil, action: nil)
    private let remnantsTableView = NSTableView()
    private let remnantsSpinner = NSProgressIndicator()

    private let summaryLabel = NSTextField(labelWithString: "")
    private let uninstallBtn = NSButton(title: "", target: nil, action: nil)

    // MARK: - 生命周期

    public init(preselectedAppURL: URL? = nil, onUninstalled: (() -> Void)? = nil) {
        self.pendingSelectAppURL = preselectedAppURL?.standardizedFileURL
        self.onUninstalled = onUninstalled
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let obs = localizationObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func cancelActiveTasks() {
        discoverGeneration += 1
        planGeneration += 1
        discoverTask?.cancel()
        sizeCalcTask?.cancel()
        planTask?.cancel()
        uninstallTask?.cancel()
        discoverTask = nil
        sizeCalcTask = nil
        planTask = nil
        uninstallTask = nil
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 820, height: 470))
        root.autoresizingMask = [.width, .height]
        self.view = root
        buildLayout(in: root)
        applyLocalizedStrings()

        localizationObserver = NotificationCenter.default.addObserver(
            forName: LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyLocalizedStrings() }
        }

        reloadInstalledApps()
    }

    /// 供外部入口（如右键 `.app` → 彻底卸载）定位并选中指定应用
    public func selectApp(at appURL: URL) {
        let target = appURL.standardizedFileURL
        pendingSelectAppURL = target
        guard isViewLoaded else { return }
        if !allApps.isEmpty {
            applyPendingSelectionIfNeeded()
        } else {
            reloadInstalledApps()
        }
    }

    // MARK: - UI 搭建

    private func buildLayout(in root: NSView) {
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(split)

        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: root.topAnchor),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        ])

        let leftPane = buildLeftPane()
        let rightPane = buildRightPane()
        split.addArrangedSubview(leftPane)
        split.addArrangedSubview(rightPane)
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 1)

        leftPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        leftPane.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        rightPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 420).isActive = true
        split.setPosition(295, ofDividerAt: 0)
    }

    private func buildLeftPane() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.controlSize = .regular
        searchField.translatesAutoresizingMaskIntoConstraints = false

        sortPopup.controlSize = .small
        sortPopup.target = self
        sortPopup.action = #selector(sortModeChanged)
        sortPopup.translatesAutoresizingMaskIntoConstraints = false

        addCustomDirBtn.bezelStyle = .rounded
        addCustomDirBtn.controlSize = .small
        addCustomDirBtn.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
        addCustomDirBtn.imagePosition = .imageOnly
        addCustomDirBtn.target = self
        addCustomDirBtn.action = #selector(addCustomScanDirectory)
        addCustomDirBtn.translatesAutoresizingMaskIntoConstraints = false

        refreshBtn.bezelStyle = .rounded
        refreshBtn.controlSize = .small
        refreshBtn.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        refreshBtn.imagePosition = .imageOnly
        refreshBtn.target = self
        refreshBtn.action = #selector(reloadInstalledApps)
        refreshBtn.translatesAutoresizingMaskIntoConstraints = false

        let filterRow = NSStackView(views: [sortPopup, NSView(), addCustomDirBtn, refreshBtn])
        filterRow.orientation = .horizontal
        filterRow.alignment = .centerY
        filterRow.spacing = 6
        filterRow.translatesAutoresizingMaskIntoConstraints = false

        appListStatusLabel.font = .systemFont(ofSize: 11)
        appListStatusLabel.textColor = .secondaryLabelColor
        appListStatusLabel.usesSingleLineMode = false
        appListStatusLabel.maximumNumberOfLines = 2
        appListStatusLabel.lineBreakMode = .byTruncatingTail
        appListStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        appListStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        col.resizingMask = .autoresizingMask
        appsTableView.addTableColumn(col)
        appsTableView.headerView = nil
        appsTableView.rowHeight = 48
        appsTableView.style = .sourceList
        appsTableView.selectionHighlightStyle = .regular
        appsTableView.dataSource = self
        appsTableView.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = appsTableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(searchField)
        container.addSubview(filterRow)
        container.addSubview(appListStatusLabel)
        container.addSubview(scroll)

        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            searchField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            searchField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),

            filterRow.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 6),
            filterRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            filterRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),

            appListStatusLabel.topAnchor.constraint(equalTo: filterRow.bottomAnchor, constant: 4),
            appListStatusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            appListStatusLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),

            scroll.topAnchor.constraint(equalTo: appListStatusLabel.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8)
        ])

        return container
    }

    private func buildRightPane() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        // 1. 顶部应用信息卡片（普通 layer-backed NSView + 严格垂直内容贴合，彻底杜绝撑爆重叠）
        headerCard.translatesAutoresizingMaskIntoConstraints = false
        headerCard.setContentHuggingPriority(.required, for: .vertical)
        headerCard.setContentCompressionResistancePriority(.required, for: .vertical)

        appIconView.imageScaling = .scaleProportionallyUpOrDown
        appIconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            appIconView.widthAnchor.constraint(equalToConstant: 44),
            appIconView.heightAnchor.constraint(equalToConstant: 44)
        ])

        appTitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        appTitleLabel.lineBreakMode = .byTruncatingMiddle

        appMetaLabel.font = .systemFont(ofSize: 11.5)
        appMetaLabel.textColor = .secondaryLabelColor
        appMetaLabel.lineBreakMode = .byTruncatingMiddle

        runningBadgeLabel.font = .systemFont(ofSize: 11, weight: .medium)
        runningBadgeLabel.textColor = .systemOrange
        runningBadgeLabel.isHidden = true

        missingBundleIDBannerLabel.font = .systemFont(ofSize: 11, weight: .medium)
        missingBundleIDBannerLabel.textColor = .systemOrange
        missingBundleIDBannerLabel.maximumNumberOfLines = 2
        missingBundleIDBannerLabel.isHidden = true

        let titleStack = NSStackView(views: [appTitleLabel, appMetaLabel, runningBadgeLabel, missingBundleIDBannerLabel])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2
        titleStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        revealAppBtn.bezelStyle = .rounded
        revealAppBtn.controlSize = .small
        revealAppBtn.target = self
        revealAppBtn.action = #selector(revealSelectedApp)

        let headerRow = NSStackView(views: [appIconView, titleStack, NSView(), revealAppBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerCard.addSubview(headerRow)
        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: headerCard.topAnchor, constant: 10),
            headerRow.bottomAnchor.constraint(equalTo: headerCard.bottomAnchor, constant: -10),
            headerRow.leadingAnchor.constraint(equalTo: headerCard.leadingAnchor, constant: 12),
            headerRow.trailingAnchor.constraint(equalTo: headerCard.trailingAnchor, constant: -12)
        ])

        // 2. 残留工具栏
        remnantsHeaderLabel.font = .systemFont(ofSize: 12, weight: .medium)
        remnantsHeaderLabel.textColor = .labelColor

        remnantsSpinner.style = .spinning
        remnantsSpinner.controlSize = .small
        remnantsSpinner.isDisplayedWhenStopped = false

        selectAllRemnantsBtn.bezelStyle = .rounded
        selectAllRemnantsBtn.controlSize = .small
        selectAllRemnantsBtn.target = self
        selectAllRemnantsBtn.action = #selector(selectAllRemnants)

        selectHighOnlyBtn.bezelStyle = .rounded
        selectHighOnlyBtn.controlSize = .small
        selectHighOnlyBtn.target = self
        selectHighOnlyBtn.action = #selector(selectHighConfidenceRemnants)

        clearSelectionBtn.bezelStyle = .rounded
        clearSelectionBtn.controlSize = .small
        clearSelectionBtn.target = self
        clearSelectionBtn.action = #selector(clearRemnantSelection)

        let remnantsBar = NSStackView(views: [remnantsHeaderLabel, remnantsSpinner, NSView(), selectHighOnlyBtn, selectAllRemnantsBtn, clearSelectionBtn])
        remnantsBar.orientation = .horizontal
        remnantsBar.alignment = .centerY
        remnantsBar.spacing = 6
        remnantsBar.translatesAutoresizingMaskIntoConstraints = false
        remnantsBar.setContentHuggingPriority(.required, for: .vertical)

        // 3. 残留列表 TableView
        let checkCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("check"))
        checkCol.width = 28
        checkCol.minWidth = 28
        checkCol.maxWidth = 28
        checkCol.resizingMask = []
        checkCol.title = ""

        let pathCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        pathCol.width = 460
        pathCol.minWidth = 220
        pathCol.maxWidth = 2000
        pathCol.resizingMask = [.autoresizingMask, .userResizingMask]

        let confCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("confidence"))
        confCol.width = 148
        confCol.minWidth = 110
        confCol.maxWidth = 260
        confCol.resizingMask = .userResizingMask

        let sizeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
        sizeCol.width = 88
        sizeCol.minWidth = 68
        sizeCol.maxWidth = 140
        sizeCol.resizingMask = .userResizingMask

        remnantsTableView.addTableColumn(checkCol)
        remnantsTableView.addTableColumn(pathCol)
        remnantsTableView.addTableColumn(confCol)
        remnantsTableView.addTableColumn(sizeCol)
        remnantsTableView.columnAutoresizingStyle = .sequentialColumnAutoresizingStyle
        remnantsTableView.rowHeight = 34
        remnantsTableView.usesAlternatingRowBackgroundColors = true
        remnantsTableView.dataSource = self
        remnantsTableView.delegate = self

        let ctxMenu = NSMenu()
        let revealItem = NSMenuItem(title: L("在系统位置显示", "Reveal in System File Viewer"), action: #selector(revealClickedRemnant), keyEquivalent: "")
        revealItem.target = self
        ctxMenu.addItem(revealItem)
        remnantsTableView.menu = ctxMenu

        let remnantsScroll = NSScrollView()
        remnantsScroll.documentView = remnantsTableView
        remnantsScroll.hasVerticalScroller = true
        remnantsScroll.hasHorizontalScroller = true
        remnantsScroll.borderType = .bezelBorder
        remnantsScroll.translatesAutoresizingMaskIntoConstraints = false
        remnantsScroll.setContentHuggingPriority(NSLayoutConstraint.Priority(200), for: .vertical)

        // 4. 底部操作栏
        summaryLabel.font = .systemFont(ofSize: 12)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.lineBreakMode = .byTruncatingTail

        uninstallBtn.bezelStyle = .rounded
        uninstallBtn.contentTintColor = .systemRed
        uninstallBtn.target = self
        uninstallBtn.action = #selector(confirmAndUninstall)
        uninstallBtn.isEnabled = false

        let bottomBar = NSStackView(views: [summaryLabel, NSView(), uninstallBtn])
        bottomBar.orientation = .horizontal
        bottomBar.alignment = .centerY
        bottomBar.spacing = 10
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.setContentHuggingPriority(.required, for: .vertical)

        container.addSubview(headerCard)
        container.addSubview(remnantsBar)
        container.addSubview(remnantsScroll)
        container.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            headerCard.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            headerCard.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            headerCard.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),

            remnantsBar.topAnchor.constraint(equalTo: headerCard.bottomAnchor, constant: 10),
            remnantsBar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            remnantsBar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),

            remnantsScroll.topAnchor.constraint(equalTo: remnantsBar.bottomAnchor, constant: 6),
            remnantsScroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            remnantsScroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            remnantsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            remnantsScroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -10),

            bottomBar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            bottomBar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            bottomBar.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8)
        ])

        updateEmptyRightPane()
        return container
    }

    public func applyLocalizedStrings() {
        searchField.placeholderString = L("搜索已安装应用或 Bundle ID…", "Search installed apps or Bundle ID…")
        let prevSort = sortMode.rawValue
        sortPopup.removeAllItems()
        sortPopup.addItems(withTitles: [
            L("按名称排序", "Sort by Name"),
            L("按占用体积排序", "Sort by Size")
        ])
        sortPopup.selectItem(at: prevSort)
        addCustomDirBtn.toolTip = L("添加应用目录…", "Add App Folder…")
        refreshBtn.toolTip = L("重新扫描已安装应用", "Rescan installed apps")
        revealAppBtn.title = L("在系统位置显示", "Reveal in System File Viewer")
        selectHighOnlyBtn.title = L("仅高把握", "High Only")
        selectAllRemnantsBtn.title = L("全选残留", "Select All")
        clearSelectionBtn.title = L("取消全选", "Clear Selection")
        uninstallBtn.title = L("移入废纸篓并卸载（支持 ⌘Z 撤销）", "Move to Trash & Uninstall (⌘Z Undoable)")

        for col in remnantsTableView.tableColumns {
            switch col.identifier.rawValue {
            case "path": col.title = L("残留路径与分类", "Remnant Path & Category")
            case "confidence": col.title = L("匹配置信度", "Confidence")
            case "size": col.title = L("大小", "Size")
            default: break
            }
        }
        if let menuItem = remnantsTableView.menu?.items.first {
            menuItem.title = L("在系统位置显示", "Reveal in System File Viewer")
        }
        updateHeaderAndSummary()
        appsTableView.reloadData()
        remnantsTableView.reloadData()
    }

    // MARK: - 数据加载

    @objc public func reloadInstalledApps() {
        discoverGeneration += 1
        let gen = discoverGeneration
        discoverTask?.cancel()
        sizeCalcTask?.cancel()
        appListStatusLabel.stringValue = L("正在扫描已安装应用…", "Scanning installed apps…")

        let customDirs = ThemeConfig.load().customAppScanDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) }

        discoverTask = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                AppUninstallerService.shared.discoverInstalledApps(customDirectories: customDirs)
            }
            let apps = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled, self.discoverGeneration == gen else { return }
            self.allApps = apps
            self.applyPendingSelectionIfNeeded()
            self.applyFilterAndSort(preserveSelectedID: self.selectedApp?.id)
            self.appListStatusLabel.stringValue = L("共扫描到 \(self.allApps.count) 个第三方应用（已自动保护系统应用与 Prism）", "Found \(self.allApps.count) third-party apps (System apps & Prism protected)")
            self.startBackgroundSizeCalculation(generation: gen)
        }
    }

    private func startBackgroundSizeCalculation(generation gen: Int) {
        sizeCalcTask?.cancel()
        let pending = allApps.filter { $0.sizeBytes == 0 && !$0.isSymlink }
        guard !pending.isEmpty else { return }

        sizeCalcTask = Task { @MainActor [weak self] in
            var idx = 0
            let batchSize = 8
            while idx < pending.count {
                if Task.isCancelled { return }
                let end = min(idx + batchSize, pending.count)
                let batch = Array(pending[idx..<end])
                idx = end

                let computed: [(String, Int64)] = await Task.detached(priority: .utility) {
                    var out: [(String, Int64)] = []
                    for entry in batch {
                        if Task.isCancelled { break }
                        let sz = PackageSizeCache.shared.computeFallback(for: entry.url)
                        let bytes = sz.physical > 0 ? sz.physical : sz.logical
                        if bytes > 0 {
                            out.append((entry.id, bytes))
                        }
                    }
                    return out
                }.value

                guard let self, !Task.isCancelled, self.discoverGeneration == gen else { return }
                guard !computed.isEmpty else { continue }

                var changed = false
                for (id, bytes) in computed {
                    if let aIdx = self.allApps.firstIndex(where: { $0.id == id }) {
                        let old = self.allApps[aIdx]
                        if old.sizeBytes == 0 {
                            let updated = InstalledAppEntry(
                                id: old.id, url: old.url, name: old.name,
                                bundleIdentifier: old.bundleIdentifier,
                                versionString: old.versionString, sizeBytes: bytes,
                                sourceScope: old.sourceScope, isRunning: old.isRunning,
                                isSystemProtected: old.isSystemProtected, isSymlink: old.isSymlink
                            )
                            self.allApps[aIdx] = updated
                            if self.selectedApp?.id == id {
                                self.selectedApp = updated
                            }
                            changed = true
                        }
                    }
                }
                if changed {
                    if self.sortMode == .size {
                        self.applyFilterAndSort(preserveSelectedID: self.selectedApp?.id)
                    } else {
                        var rowsToReload = IndexSet()
                        for (id, bytes) in computed {
                            if let fIdx = self.filteredApps.firstIndex(where: { $0.id == id }) {
                                let old = self.filteredApps[fIdx]
                                if old.sizeBytes == 0 {
                                    self.filteredApps[fIdx] = InstalledAppEntry(
                                        id: old.id, url: old.url, name: old.name,
                                        bundleIdentifier: old.bundleIdentifier,
                                        versionString: old.versionString, sizeBytes: bytes,
                                        sourceScope: old.sourceScope, isRunning: old.isRunning,
                                        isSystemProtected: old.isSystemProtected, isSymlink: old.isSymlink
                                    )
                                    rowsToReload.insert(fIdx)
                                }
                            }
                        }
                        if !rowsToReload.isEmpty {
                            self.appsTableView.reloadData(forRowIndexes: rowsToReload, columnIndexes: IndexSet(integer: 0))
                        }
                    }
                }
            }
        }
    }

    @objc private func addCustomScanDirectory() {
        let panel = NSOpenPanel()
        panel.title = L("添加应用目录…", "Add App Folder…")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK, let dirURL = panel.url else { return }
        let path = dirURL.standardizedFileURL.path
        ThemeConfig.update { cfg in
            if !cfg.customAppScanDirectories.contains(path) {
                cfg.customAppScanDirectories.append(path)
            }
        }
        reloadInstalledApps()
    }

    private func applyPendingSelectionIfNeeded() {
        guard let target = pendingSelectAppURL else { return }
        pendingSelectAppURL = nil

        if let existing = allApps.first(where: { $0.url.standardizedFileURL.path == target.path }) {
            selectedApp = existing
            applyFilterAndSort(preserveSelectedID: existing.id)
            loadPlan(for: existing)
            return
        }

        // 支持右键自定义路径下的第三方 .app 直接加入顶部并选中
        if let customEntry = AppUninstallerService.shared.inspectApp(at: target) {
            allApps.insert(customEntry, at: 0)
            selectedApp = customEntry
            applyFilterAndSort(preserveSelectedID: customEntry.id)
            loadPlan(for: customEntry)
        }
    }

    private func applyFilterAndSort(preserveSelectedID: String?) {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = allApps
        if !query.isEmpty {
            list = list.filter { app in
                app.name.lowercased().contains(query)
                    || (app.bundleIdentifier?.lowercased().contains(query) ?? false)
            }
        }
        switch sortMode {
        case .name:
            list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .size:
            list.sort { lhs, rhs in
                if lhs.sizeBytes != rhs.sizeBytes { return lhs.sizeBytes > rhs.sizeBytes }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
        filteredApps = list
        appsTableView.reloadData()

        if let id = preserveSelectedID, let idx = filteredApps.firstIndex(where: { $0.id == id }) {
            appsTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            appsTableView.scrollRowToVisible(idx)
        } else if selectedApp == nil, let first = filteredApps.first {
            selectedApp = first
            appsTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            loadPlan(for: first)
        } else if filteredApps.isEmpty {
            selectedApp = nil
            currentPlan = nil
            checkedRemnantIDs.removeAll()
            updateEmptyRightPane()
            remnantsTableView.reloadData()
        }
    }

    private func loadPlan(for app: InstalledAppEntry) {
        planGeneration += 1
        let gen = planGeneration
        planTask?.cancel()
        currentPlan = nil
        checkedRemnantIDs.removeAll()
        remnantsTableView.reloadData()
        remnantsSpinner.startAnimation(nil)
        uninstallBtn.isEnabled = false
        remnantsHeaderLabel.stringValue = L("正在安全扫描关联残留（跳过云端占位与符号链接）…", "Scanning associated remnants safely (skipping cloud placeholders & symlinks)…")
        updateHeaderAndSummary()

        let installedSnapshot = allApps
        planTask = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                AppUninstallerService.shared.buildUninstallPlan(for: app, allInstalledApps: installedSnapshot)
            }
            let plan = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled, self.planGeneration == gen else { return }
            self.remnantsSpinner.stopAnimation(nil)
            self.currentPlan = plan
            self.selectedApp = plan.app
            if let idx = self.allApps.firstIndex(where: { $0.id == plan.app.id }) {
                self.allApps[idx] = plan.app
            }
            if let fIdx = self.filteredApps.firstIndex(where: { $0.id == plan.app.id }) {
                self.filteredApps[fIdx] = plan.app
                self.appsTableView.reloadData(forRowIndexes: IndexSet(integer: fIdx), columnIndexes: IndexSet(integer: 0))
            }
            // 默认仅勾选可写且非跨应用共享的高把握项（严格跳过 requiresAdmin 系统只读项、共享组件与中把握项）
            self.checkedRemnantIDs = Set(plan.remnants.filter { !$0.requiresAdmin && $0.confidence == .high && !$0.isSharedWithOtherApps }.map(\.id))
            self.remnantsTableView.reloadData()
            self.updateHeaderAndSummary()
        }
    }

    private func updateEmptyRightPane() {
        appIconView.image = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)
        appTitleLabel.stringValue = L("请从左侧选择要卸载的应用", "Select an app on the left to inspect")
        appMetaLabel.stringValue = L("所有卸载操作均通过废纸篓执行，支持 ⌘Z 一键撤销还原", "All uninstallations move items to Trash and support ⌘Z Undo")
        runningBadgeLabel.isHidden = true
        missingBundleIDBannerLabel.isHidden = true
        revealAppBtn.isEnabled = false
        remnantsHeaderLabel.stringValue = L("关联残留文件", "Associated Leftovers")
        selectAllRemnantsBtn.isEnabled = false
        selectHighOnlyBtn.isEnabled = false
        clearSelectionBtn.isEnabled = false
        uninstallBtn.isEnabled = false
        summaryLabel.stringValue = ""
    }

    private func updateHeaderAndSummary() {
        guard let app = selectedApp else {
            updateEmptyRightPane()
            return
        }
        appIconView.image = NSWorkspace.shared.icon(forFile: app.url.path)
        appTitleLabel.stringValue = app.name
        var metaParts: [String] = []
        if let bid = app.bundleIdentifier, !bid.isEmpty { metaParts.append(bid) }
        let ver = Self.formatVersionDisplay(app.versionString)
        if !ver.isEmpty { metaParts.append(ver) }
        if app.isSymlink {
            metaParts.append(L("替身/软链", "Symlink"))
        } else {
            metaParts.append(app.formattedSize)
        }
        metaParts.append(app.sourceScope.localizedName)
        appMetaLabel.stringValue = metaParts.joined(separator: "  ·  ")

        let isRunning = currentPlan?.isAppRunning ?? app.isRunning
        runningBadgeLabel.isHidden = !isRunning
        runningBadgeLabel.stringValue = L("● 正在运行（卸载前将自动请求安全退出）", "● Running (will gracefully quit before uninstall)")
        let missingBundleID = (app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        missingBundleIDBannerLabel.isHidden = !missingBundleID
        missingBundleIDBannerLabel.stringValue = L("⚠️ 未检测到 Bundle ID，残留仅按应用名保守匹配，请仔细核对勾选", "⚠️ Missing Bundle ID: leftovers are matched conservatively by app name — please review carefully")
        revealAppBtn.isEnabled = true

        guard let plan = currentPlan else {
            selectAllRemnantsBtn.isEnabled = false
            selectHighOnlyBtn.isEnabled = false
            clearSelectionBtn.isEnabled = false
            uninstallBtn.isEnabled = false
            summaryLabel.stringValue = L("正在计算空间占用…", "Calculating disk usage…")
            return
        }

        let selectableRemnants = plan.remnants.filter { !$0.requiresAdmin }
        let selectedRemnants = selectableRemnants.filter { checkedRemnantIDs.contains($0.id) }
        let remnantsBytes = selectedRemnants.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let appDisplayBytes = plan.app.isSymlink ? 0 : plan.app.sizeBytes
        let totalSelectedBytes = appDisplayBytes + remnantsBytes
        let totalStr = ByteCountFormatter.string(fromByteCount: totalSelectedBytes, countStyle: .file)

        let sharedCount = selectableRemnants.filter { $0.isSharedWithOtherApps }.count
        if plan.remnants.isEmpty {
            remnantsHeaderLabel.stringValue = L("未发现关联残留文件（仅卸载应用本体）", "No associated leftovers found (app bundle only)")
        } else if sharedCount > 0 {
            remnantsHeaderLabel.stringValue = L(
                "发现 \(plan.remnants.count) 项关联残留（已选 \(selectedRemnants.count) 项，含 \(sharedCount) 项共享组件已自动保护不勾）",
                "Found \(plan.remnants.count) leftovers (\(selectedRemnants.count) selected, \(sharedCount) shared protected)"
            )
        } else {
            remnantsHeaderLabel.stringValue = L("发现 \(plan.remnants.count) 项关联残留（已选 \(selectedRemnants.count) 项）", "Found \(plan.remnants.count) leftovers (\(selectedRemnants.count) selected)")
        }
        selectAllRemnantsBtn.isEnabled = !selectableRemnants.isEmpty
        selectHighOnlyBtn.isEnabled = selectableRemnants.contains(where: { $0.confidence == .high && !$0.isSharedWithOtherApps })
        clearSelectionBtn.isEnabled = !selectedRemnants.isEmpty
        uninstallBtn.isEnabled = true
        summaryLabel.stringValue = L("应用本体 + \(selectedRemnants.count) 项残留 · 预计释放 \(totalStr)", "App + \(selectedRemnants.count) leftovers · \(totalStr) to free")
    }

    // MARK: - 交互动作

    @objc private func sortModeChanged() {
        sortMode = AppSortMode(rawValue: sortPopup.indexOfSelectedItem) ?? .name
        applyFilterAndSort(preserveSelectedID: selectedApp?.id)
    }

    public func controlTextDidChange(_ obj: Notification) {
        applyFilterAndSort(preserveSelectedID: selectedApp?.id)
    }

    @objc private func revealSelectedApp() {
        guard let app = selectedApp else { return }
        SystemIntegrationService.revealInSystemNativeFileViewer(urls: [app.url])
    }

    @objc private func revealClickedRemnant() {
        let row = remnantsTableView.clickedRow >= 0 ? remnantsTableView.clickedRow : remnantsTableView.selectedRow
        guard let plan = currentPlan, row >= 0, row < plan.remnants.count else { return }
        SystemIntegrationService.revealInSystemNativeFileViewer(urls: [plan.remnants[row].url])
    }

    @objc private func selectAllRemnants() {
        guard let plan = currentPlan else { return }
        checkedRemnantIDs = Set(plan.remnants.filter { !$0.requiresAdmin }.map(\.id))
        remnantsTableView.reloadData()
        updateHeaderAndSummary()
    }

    @objc private func selectHighConfidenceRemnants() {
        guard let plan = currentPlan else { return }
        checkedRemnantIDs = Set(plan.remnants.filter { !$0.requiresAdmin && $0.confidence == .high && !$0.isSharedWithOtherApps }.map(\.id))
        remnantsTableView.reloadData()
        updateHeaderAndSummary()
    }

    @objc private func clearRemnantSelection() {
        checkedRemnantIDs.removeAll()
        remnantsTableView.reloadData()
        updateHeaderAndSummary()
    }

    @objc private func toggleRemnantCheck(_ sender: NSButton) {
        guard let plan = currentPlan, sender.tag >= 0, sender.tag < plan.remnants.count else { return }
        let item = plan.remnants[sender.tag]
        if item.requiresAdmin {
            sender.state = .off
            return
        }
        if sender.state == .on {
            checkedRemnantIDs.insert(item.id)
        } else {
            checkedRemnantIDs.remove(item.id)
        }
        updateHeaderAndSummary()
    }

    @objc private func confirmAndUninstall() {
        guard let plan = currentPlan else { return }
        let selectedRemnants = plan.remnants.filter { !$0.requiresAdmin && checkedRemnantIDs.contains($0.id) }
        let appDisplayBytes = plan.app.isSymlink ? 0 : plan.app.sizeBytes
        let totalBytes = appDisplayBytes + selectedRemnants.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let totalStr = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)

        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = L("确认将「\(plan.app.name)」及 \(selectedRemnants.count) 项残留移入废纸篓？", "Move \"\(plan.app.name)\" and \(selectedRemnants.count) leftover(s) to Trash?")
        var infoLines: [String] = [
            L("预计释放空间：\(totalStr)（全部移入废纸篓，可通过 ⌘Z 撤销还原）。", "Estimated space freed: \(totalStr). All items are moved to Trash and can be undone with ⌘Z.")
        ]
        if plan.app.isSymlink {
            infoLines.append(L("该应用为符号链接：仅移走该符号链接本身，不删除外部真实目标目录。", "This app is a symlink: only the symlink itself will be moved to Trash; the external target directory will not be deleted."))
        }
        if plan.isAppRunning {
            infoLines.append(L("该应用当前正在运行，卸载前将自动请求安全退出。", "This app is currently running and will be gracefully quit before moving to Trash."))
        }
        confirm.informativeText = infoLines.joined(separator: "\n")
        confirm.addButton(withTitle: L("移入废纸篓并卸载", "Move to Trash & Uninstall"))
        confirm.addButton(withTitle: L("取消", "Cancel"))
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        uninstallBtn.isEnabled = false
        appsTableView.isEnabled = false
        remnantsSpinner.startAnimation(nil)
        summaryLabel.stringValue = L("正在安全移入废纸篓…", "Moving items safely to Trash…")

        let appEntry = plan.app
        uninstallTask = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                AppUninstallerService.shared.uninstall(
                    app: appEntry,
                    selectedRemnants: selectedRemnants,
                    terminateIfRunning: true
                )
            }.value

            guard let self else { return }
            self.appsTableView.isEnabled = true
            self.remnantsSpinner.stopAnimation(nil)
            let freedStr = ByteCountFormatter.string(fromByteCount: result.freedBytes, countStyle: .file)
            let alert = NSAlert()
            alert.messageText = result.errors.isEmpty
                ? L("应用卸载完成", "App Uninstalled")
                : L("应用卸载完成（含部分提示）", "App Uninstalled (With Warnings)")
            var msg = L("已安全移入废纸篓：\(result.trashedCount) 项（约 \(freedStr)），随时可按 ⌘Z 撤销。", "Moved \(result.trashedCount) item(s) to Trash (\(freedStr)). Press ⌘Z anytime to undo.")
            if !result.errors.isEmpty {
                msg += "\n\n" + result.errors.prefix(4).joined(separator: "\n")
            }
            alert.informativeText = msg
            if let win = self.view.window {
                alert.beginSheetModal(for: win) { [weak self] _ in
                    self?.onUninstalled?()
                    self?.selectedApp = nil
                    self?.currentPlan = nil
                    self?.reloadInstalledApps()
                }
            } else {
                alert.runModal()
                self.onUninstalled?()
                self.selectedApp = nil
                self.currentPlan = nil
                self.reloadInstalledApps()
            }
        }
    }

    // MARK: - NSTableViewDataSource & Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === appsTableView {
            return filteredApps.count
        }
        return currentPlan?.remnants.count ?? 0
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === appsTableView {
            guard row < filteredApps.count else { return nil }
            let app = filteredApps[row]
            let cell = NSView()

            let iv = NSImageView()
            iv.image = NSWorkspace.shared.icon(forFile: app.url.path)
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.translatesAutoresizingMaskIntoConstraints = false

            let titleText = app.isRunning ? "\(app.name)  ●" : app.name
            let titleLbl = NSTextField(labelWithString: titleText)
            titleLbl.font = .systemFont(ofSize: 12.5, weight: .medium)
            titleLbl.lineBreakMode = .byTruncatingTail
            if app.isRunning {
                let attr = NSMutableAttributedString(string: titleText, attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: NSColor.labelColor])
                if let range = titleText.range(of: "●") {
                    attr.addAttribute(.foregroundColor, value: NSColor.systemGreen, range: NSRange(range, in: titleText))
                }
                titleLbl.attributedStringValue = attr
            }

            var subParts: [String] = []
            let ver = Self.formatVersionDisplay(app.versionString)
            if !ver.isEmpty { subParts.append(ver) }
            if app.isSymlink {
                subParts.append(L("替身/软链", "Symlink"))
            } else if app.sizeBytes > 0 {
                subParts.append(app.formattedSize)
            }
            if subParts.isEmpty { subParts.append(app.sourceScope.localizedName) }

            let subLbl = NSTextField(labelWithString: subParts.joined(separator: " · "))
            subLbl.font = .systemFont(ofSize: 10.5)
            subLbl.textColor = .secondaryLabelColor
            subLbl.lineBreakMode = .byTruncatingTail

            let textStack = NSStackView(views: [titleLbl, subLbl])
            textStack.orientation = .vertical
            textStack.alignment = .leading
            textStack.spacing = 1
            textStack.translatesAutoresizingMaskIntoConstraints = false

            cell.addSubview(iv)
            cell.addSubview(textStack)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 30),
                iv.heightAnchor.constraint(equalToConstant: 30),

                textStack.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
                textStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                textStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }

        // 残留列表单元格
        guard let plan = currentPlan, row < plan.remnants.count else { return nil }
        let item = plan.remnants[row]
        switch tableColumn?.identifier.rawValue {
        case "check":
            let btn = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleRemnantCheck(_:)))
            if item.requiresAdmin {
                btn.isEnabled = false
                btn.state = .off
            } else {
                btn.isEnabled = true
                btn.state = checkedRemnantIDs.contains(item.id) ? .on : .off
            }
            btn.tag = row
            return btn
        case "path":
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 1

            let pathLbl = NSTextField(labelWithString: item.relativeDisplayPath)
            pathLbl.font = .systemFont(ofSize: 11.5)
            pathLbl.lineBreakMode = .byTruncatingMiddle
            pathLbl.toolTip = item.relativeDisplayPath

            let catLbl = NSTextField(labelWithString: item.category.localizedName)
            catLbl.font = .systemFont(ofSize: 10)
            catLbl.textColor = .secondaryLabelColor

            stack.addArrangedSubview(pathLbl)
            stack.addArrangedSubview(catLbl)
            return stack
        case "confidence":
            if item.requiresAdmin {
                let lbl = NSTextField(labelWithString: L("需管理员 · 仅定位", "Admin · Reveal Only"))
                lbl.font = .systemFont(ofSize: 11, weight: .medium)
                lbl.textColor = .secondaryLabelColor
                lbl.lineBreakMode = .byTruncatingTail
                return lbl
            }
            let lbl = NSTextField(labelWithString: "")
            lbl.font = .systemFont(ofSize: 11, weight: .medium)
            lbl.lineBreakMode = .byTruncatingTail
            if item.isSharedWithOtherApps {
                let names = item.sharedWithApps.prefix(2).joined(separator: "、")
                lbl.stringValue = L("与「\(names)」共享 · 慎删", "Shared with \(names)")
                lbl.textColor = .systemOrange
                lbl.toolTip = L("该组件同时被本机其他已安装应用使用（\(item.sharedWithApps.joined(separator: "、"))），默认不勾选以防误删。", "Also used by installed app(s): \(item.sharedWithApps.joined(separator: ", ")). Left unchecked by default.")
            } else if item.confidence == .high {
                lbl.stringValue = item.matchSource.isEmpty
                    ? item.confidence.localizedName
                    : L("高把握 (\(item.matchSource))", "High (\(item.matchSource))")
                lbl.textColor = .systemGreen
            } else {
                lbl.stringValue = item.confidence.localizedName
                lbl.textColor = .systemOrange
            }
            return lbl
        case "size":
            let lbl = NSTextField(labelWithString: item.formattedSize)
            lbl.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            lbl.alignment = .right
            lbl.textColor = .secondaryLabelColor
            return lbl
        default:
            return nil
        }
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView, tv === appsTableView else { return }
        let row = appsTableView.selectedRow
        guard row >= 0, row < filteredApps.count else { return }
        let app = filteredApps[row]
        if selectedApp?.id != app.id {
            selectedApp = app
            loadPlan(for: app)
        }
    }
}
