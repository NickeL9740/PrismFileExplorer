import Foundation
import AppKit
import PrismCore

/// 嵌入主窗口窗格的移动设备浏览器（模仿普通文件目录体验：网格缩略图 / 列表切换、文件夹层级浏览、紧凑导出设置 Popover）
/// 严格按需冷启动：仅在用户点击侧边栏「磁盘与卷」中的 iPhone / Android 设备时激活会话；切回普通目录或关窗立即释放全部会话。
@MainActor
public final class MobileDevicePaneViewController: NSViewController {
    public var onRequestClose: (() -> Void)?
    public var onOpenLocalDirectory: ((URL) -> Void)?
    public var onStatusUpdate: ((String) -> Void)?

    private enum Mode: Int {
        case iosPhotos = 0
        case iosAppSharing = 1
        case androidADB = 2
        case androidMTP = 3
    }

    private enum MediaFilter: Int {
        case all = 0
        case photos = 1
        case livePhotos = 2
        case videos = 3
    }

    private var currentDevice: DetectedMobileDevice?
    private var currentMode: Mode = .iosPhotos
    private var isGridView: Bool = true
    private var mediaFilter: MediaFilter = .all
    private var exportTemplate = ExportFilenameTemplate.load()

    // iOS data
    private var iosDevices: [IOSConnectedDeviceInfo] = []
    private var allMediaItems: [IOSMediaItem] = []
    private var filteredMediaItems: [IOSMediaItem] = []
    private var iosApps: [IOSAppSharingBridge.SharedAppEntry] = []
    private var activeIOSUDID: String?

    // Android data
    private var androidDevices: [AndroidDeviceInfo] = []
    private var androidPath: String = "/sdcard"
    private var androidEntries: [AndroidRemoteEntry] = []
    private var mtpFiles: [AndroidRemoteEntry] = []

    // Top compact bar (38px)
    private let topBar = NSVisualEffectView()
    private let backBtn = NSButton()
    private let deviceIconView = NSImageView()
    private let deviceTitleLabel = NSTextField(labelWithString: L("移动设备", "Mobile Devices"))
    private let modeSegment = NSSegmentedControl(labels: [L("照片与视频", "Photos & Videos"), L("App 文件共享", "App File Sharing")], trackingMode: .selectOne, target: nil, action: nil)
    private let filterSegment = NSSegmentedControl(labels: [L("全部", "All"), L("照片", "Photos"), "Live", L("视频", "Videos")], trackingMode: .selectOne, target: nil, action: nil)
    private let viewToggle = NSSegmentedControl(images: [
        NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: L("网格", "Grid")) ?? NSImage(),
        NSImage(systemSymbolName: "list.bullet", accessibilityDescription: L("列表", "List")) ?? NSImage()
    ], trackingMode: .selectOne, target: nil, action: nil)
    private let exportSettingsBtn = NSButton(title: L("导出设置…", "Export Settings…"), target: nil, action: nil)
    private let exportPrimaryBtn = NSButton(title: L("原画质导出…", "Export Original…"), target: nil, action: nil)
    private let refreshBtn = NSButton()

    // Android sub-toolbar (only visible in Android ADB/MTP mode)
    private let androidPathBar = NSView()
    private var androidPathBarHeight: NSLayoutConstraint?
    private let androidUpBtn = NSButton(title: L("↑ 上级", "↑ Up"), target: nil, action: nil)
    private let androidPathLabel = NSTextField(labelWithString: "/sdcard")
    private let androidPullBtn = NSButton(title: L("导出到电脑…", "Export to Mac…"), target: nil, action: nil)
    private let androidPushBtn = NSButton(title: L("上传文件…", "Upload Files…"), target: nil, action: nil)

    // Content container
    private let contentContainer = NSView()

    // iOS Grid (NSCollectionView)
    private let gridScroll = NSScrollView()
    private let collectionView = NSCollectionView()

    // Shared List Table (iOS List / iOS Apps / Android ADB / Android MTP)
    private let listScroll = NSScrollView()
    private let tableView = NSTableView()

    // Empty / status overlay inside content area
    private let emptyOverlay = NSStackView()
    private let emptyIconView = NSImageView()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptySubLabel = NSTextField(wrappingLabelWithString: "")
    private let emptyActionBtn = NSButton(title: L("重新扫描", "Rescan"), target: nil, action: nil)

    // Bottom status strip (24px)
    private let bottomBar = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()

    private var exportPopover: NSPopover?
    private var isExporting = false
    private var isAndroidTransferring = false
    private var loadGeneration: Int = 0
    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    public override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        self.view = root
        buildUI(in: root)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleLanguageChanged() {
        backBtn.title = L("返回", "Back")
        exportSettingsBtn.title = L("导出设置", "Export Settings")
        if let dev = currentDevice {
            if dev.kind == .iOS {
                configureSegmentsForIOS()
            } else {
                configureSegmentsForAndroid()
            }
        }
        tableView.reloadData()
        collectionView.reloadData()
        updateEmptyState()
    }

    // MARK: - Lifecycle
    public func activate(device: DetectedMobileDevice?, initialTab: Int? = nil) {
        _ = self.view // ensure loadView() has run
        self.currentDevice = device

        if let device {
            deviceIconView.image = NSImage(systemSymbolName: device.symbolName, accessibilityDescription: device.name)
            deviceTitleLabel.stringValue = device.name
            if device.kind == .iOS {
                configureSegmentsForIOS()
                currentMode = (initialTab == 1) ? .iosAppSharing : .iosPhotos
                modeSegment.selectedSegment = (currentMode == .iosAppSharing) ? 1 : 0
            } else {
                configureSegmentsForAndroid()
                currentMode = (initialTab == 3) ? .androidMTP : .androidADB
                modeSegment.selectedSegment = (currentMode == .androidMTP) ? 1 : 0
            }
        } else {
            deviceIconView.image = NSImage(systemSymbolName: "iphone.and.arrow.forward", accessibilityDescription: L("移动设备", "Mobile Devices"))
            deviceTitleLabel.stringValue = L("移动设备", "Mobile Devices")
            configureSegmentsForAll()
            switch initialTab ?? 0 {
            case 1: currentMode = .iosAppSharing; modeSegment.selectedSegment = 1
            case 2: currentMode = .androidADB; modeSegment.selectedSegment = 2
            case 3: currentMode = .androidMTP; modeSegment.selectedSegment = 3
            default: currentMode = .iosPhotos; modeSegment.selectedSegment = 0
            }
        }

        wireIOSCallbacks()
        switchToCurrentMode()
    }

    public func deactivate() {
        exportPopover?.close()
        exportPopover = nil
        IOSDeviceService.shared.onDevicesChanged = nil
        IOSDeviceService.shared.onMediaItemsChanged = nil
        IOSDeviceService.shared.onStatusMessage = nil
        IOSDeviceService.shared.onThumbnailReady = nil
        IOSDeviceService.shared.stopBrowsing()
        iosDevices.removeAll()
        allMediaItems.removeAll()
        filteredMediaItems.removeAll()
        iosApps.removeAll()
        androidDevices.removeAll()
        androidEntries.removeAll()
        mtpFiles.removeAll()
    }

    // MARK: - UI Construction
    private func buildUI(in root: NSView) {
        // 1. Top 38px bar
        topBar.material = .headerView
        topBar.blendingMode = .withinWindow
        topBar.state = .active
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        backBtn.title = L("返回", "Back")
        backBtn.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: L("返回", "Back"))
        backBtn.imagePosition = .imageLeading
        backBtn.bezelStyle = .recessed
        backBtn.controlSize = .small
        backBtn.font = .systemFont(ofSize: 12, weight: .medium)
        backBtn.target = self
        backBtn.action = #selector(handleClose)
        backBtn.translatesAutoresizingMaskIntoConstraints = false

        deviceIconView.contentTintColor = .controlAccentColor
        deviceIconView.translatesAutoresizingMaskIntoConstraints = false

        deviceTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        deviceTitleLabel.lineBreakMode = .byTruncatingTail
        deviceTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        deviceTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        modeSegment.controlSize = .small
        modeSegment.target = self
        modeSegment.action = #selector(handleModeSegmentChanged)
        modeSegment.translatesAutoresizingMaskIntoConstraints = false

        filterSegment.controlSize = .small
        filterSegment.selectedSegment = 0
        filterSegment.target = self
        filterSegment.action = #selector(handleFilterChanged)
        filterSegment.translatesAutoresizingMaskIntoConstraints = false

        viewToggle.controlSize = .small
        viewToggle.selectedSegment = 0
        viewToggle.target = self
        viewToggle.action = #selector(handleViewToggleChanged)
        viewToggle.translatesAutoresizingMaskIntoConstraints = false

        exportSettingsBtn.bezelStyle = .rounded
        exportSettingsBtn.controlSize = .small
        exportSettingsBtn.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: L("导出设置", "Export Settings"))
        exportSettingsBtn.imagePosition = .imageLeading
        exportSettingsBtn.target = self
        exportSettingsBtn.action = #selector(handleShowExportSettingsPopover(_:))
        exportSettingsBtn.translatesAutoresizingMaskIntoConstraints = false

        exportPrimaryBtn.bezelStyle = .rounded
        exportPrimaryBtn.controlSize = .small
        exportPrimaryBtn.keyEquivalent = ""
        exportPrimaryBtn.contentTintColor = .controlAccentColor
        exportPrimaryBtn.target = self
        exportPrimaryBtn.action = #selector(handleExportPrimary)
        exportPrimaryBtn.translatesAutoresizingMaskIntoConstraints = false

        refreshBtn.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: L("刷新", "Refresh"))
        refreshBtn.bezelStyle = .recessed
        refreshBtn.controlSize = .small
        refreshBtn.toolTip = L("刷新设备内容", "Refresh device contents")
        refreshBtn.target = self
        refreshBtn.action = #selector(handleRefresh)
        refreshBtn.translatesAutoresizingMaskIntoConstraints = false

        let topStack = NSStackView(views: [
            backBtn, deviceIconView, deviceTitleLabel, modeSegment,
            NSView(), // flexible spacer
            filterSegment, viewToggle, exportSettingsBtn, exportPrimaryBtn, refreshBtn
        ])
        topStack.orientation = .horizontal
        topStack.alignment = .centerY
        topStack.spacing = 8
        topStack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        topStack.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(topStack)

        let topLine = NSView()
        topLine.wantsLayer = true
        topLine.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        topLine.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(topLine)

        // 2. Android secondary path bar (hidden by default)
        androidPathBar.translatesAutoresizingMaskIntoConstraints = false
        androidPathBar.isHidden = true
        root.addSubview(androidPathBar)

        androidUpBtn.bezelStyle = .recessed
        androidUpBtn.controlSize = .small
        androidUpBtn.target = self
        androidUpBtn.action = #selector(handleAndroidUp)

        androidPathLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        androidPathLabel.textColor = .secondaryLabelColor
        androidPathLabel.lineBreakMode = .byTruncatingMiddle

        androidPullBtn.bezelStyle = .rounded
        androidPullBtn.controlSize = .small
        androidPullBtn.target = self
        androidPullBtn.action = #selector(handleAndroidPull)

        androidPushBtn.bezelStyle = .rounded
        androidPushBtn.controlSize = .small
        androidPushBtn.target = self
        androidPushBtn.action = #selector(handleAndroidPush)

        let androidStack = NSStackView(views: [androidUpBtn, androidPathLabel, NSView(), androidPullBtn, androidPushBtn])
        androidStack.orientation = .horizontal
        androidStack.alignment = .centerY
        androidStack.spacing = 8
        androidStack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        androidStack.translatesAutoresizingMaskIntoConstraints = false
        androidPathBar.addSubview(androidStack)

        // 3. Content container
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentContainer)

        // 3a. Grid collection view
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 138, height: 158)
        layout.minimumInteritemSpacing = 12
        layout.minimumLineSpacing = 14
        layout.sectionInset = NSEdgeInsets(top: 14, left: 16, bottom: 16, right: 16)
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(MobileMediaGridItem.self, forItemWithIdentifier: MobileMediaGridItem.identifier)
        collectionView.menu = buildGridContextMenu()

        gridScroll.documentView = collectionView
        gridScroll.hasVerticalScroller = true
        gridScroll.drawsBackground = false
        gridScroll.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(gridScroll)

        // 3b. List table view
        let colName = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        colName.title = L("名称", "Name")
        colName.width = 280
        let colKind = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("kind"))
        colKind.title = L("类型", "Type")
        colKind.width = 145
        let colSize = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
        colSize.title = L("大小", "Size")
        colSize.width = 95
        let colDate = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("date"))
        colDate.title = L("时间", "Date")
        colDate.width = 145
        tableView.addTableColumn(colName)
        tableView.addTableColumn(colKind)
        tableView.addTableColumn(colSize)
        tableView.addTableColumn(colDate)
        tableView.rowHeight = 28
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = .clear
        tableView.allowsMultipleSelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.doubleAction = #selector(handleTableDoubleClick)
        tableView.target = self

        listScroll.documentView = tableView
        listScroll.hasVerticalScroller = true
        listScroll.drawsBackground = false
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.isHidden = true
        contentContainer.addSubview(listScroll)

        // 3c. Empty / connecting overlay
        emptyOverlay.orientation = .vertical
        emptyOverlay.alignment = .centerX
        emptyOverlay.spacing = 10
        emptyOverlay.translatesAutoresizingMaskIntoConstraints = false
        emptyOverlay.isHidden = true

        emptyIconView.contentTintColor = .secondaryLabelColor
        emptyIconView.translatesAutoresizingMaskIntoConstraints = false
        emptyTitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        emptyTitleLabel.textColor = .labelColor
        emptySubLabel.font = .systemFont(ofSize: 12)
        emptySubLabel.textColor = .secondaryLabelColor
        emptySubLabel.alignment = .center
        emptySubLabel.preferredMaxLayoutWidth = 420
        emptyActionBtn.bezelStyle = .rounded
        emptyActionBtn.controlSize = .regular
        emptyActionBtn.target = self
        emptyActionBtn.action = #selector(handleRefresh)

        emptyOverlay.addArrangedSubview(emptyIconView)
        emptyOverlay.addArrangedSubview(emptyTitleLabel)
        emptyOverlay.addArrangedSubview(emptySubLabel)
        emptyOverlay.addArrangedSubview(emptyActionBtn)
        contentContainer.addSubview(emptyOverlay)

        // 4. Bottom 24px bar
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bottomBar)

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(statusLabel)

        progressBar.style = .bar
        progressBar.controlSize = .mini
        progressBar.isIndeterminate = false
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(progressBar)

        let androidH = androidPathBar.heightAnchor.constraint(equalToConstant: 0)
        androidPathBarHeight = androidH

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 38),

            topStack.topAnchor.constraint(equalTo: topBar.topAnchor),
            topStack.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            topStack.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            topStack.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),

            deviceIconView.widthAnchor.constraint(equalToConstant: 16),
            deviceIconView.heightAnchor.constraint(equalToConstant: 16),

            topLine.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            topLine.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            topLine.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            topLine.heightAnchor.constraint(equalToConstant: 0.5),

            androidPathBar.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            androidPathBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            androidPathBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            androidH,

            androidStack.topAnchor.constraint(equalTo: androidPathBar.topAnchor),
            androidStack.bottomAnchor.constraint(equalTo: androidPathBar.bottomAnchor),
            androidStack.leadingAnchor.constraint(equalTo: androidPathBar.leadingAnchor),
            androidStack.trailingAnchor.constraint(equalTo: androidPathBar.trailingAnchor),

            contentContainer.topAnchor.constraint(equalTo: androidPathBar.bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            gridScroll.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            gridScroll.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            gridScroll.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            gridScroll.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),

            listScroll.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            listScroll.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            listScroll.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            listScroll.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),

            emptyOverlay.centerXAnchor.constraint(equalTo: contentContainer.centerXAnchor),
            emptyOverlay.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
            emptyIconView.widthAnchor.constraint(equalToConstant: 36),
            emptyIconView.heightAnchor.constraint(equalToConstant: 36),

            bottomBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bottomBar.heightAnchor.constraint(equalToConstant: 24),

            statusLabel.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 12),
            statusLabel.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: progressBar.leadingAnchor, constant: -10),

            progressBar.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -12),
            progressBar.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),
            progressBar.widthAnchor.constraint(equalToConstant: 140)
        ])
    }

    private func buildGridContextMenu() -> NSMenu {
        let menu = NSMenu()
        let exp = NSMenuItem(title: L("原画质导出所选…", "Export Selected (Original)…"), action: #selector(handleExportPrimary), keyEquivalent: "")
        exp.target = self
        menu.addItem(exp)
        let selAll = NSMenuItem(title: L("全选", "Select All"), action: #selector(handleSelectAllMedia), keyEquivalent: "a")
        selAll.target = self
        menu.addItem(selAll)
        return menu
    }

    private func configureSegmentsForIOS() {
        modeSegment.segmentCount = 2
        modeSegment.setLabel(L("照片与视频", "Photos & Videos"), forSegment: 0)
        modeSegment.setLabel(L("App 文件共享", "App File Sharing"), forSegment: 1)
    }

    private func configureSegmentsForAndroid() {
        modeSegment.segmentCount = 2
        modeSegment.setLabel(L("ADB 文件", "ADB Files"), forSegment: 0)
        modeSegment.setLabel(L("MTP 媒体", "MTP Media"), forSegment: 1)
    }

    private func configureSegmentsForAll() {
        modeSegment.segmentCount = 4
        modeSegment.setLabel(L("iOS 照片", "iOS Photos"), forSegment: 0)
        modeSegment.setLabel(L("iOS 共享", "iOS Sharing"), forSegment: 1)
        modeSegment.setLabel("Android ADB", forSegment: 2)
        modeSegment.setLabel("Android MTP", forSegment: 3)
    }

    private func wireIOSCallbacks() {
        IOSDeviceService.shared.onDevicesChanged = { [weak self] list in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.iosDevices = list
                if let first = list.first {
                    self.deviceTitleLabel.stringValue = first.name
                }
                if self.currentMode == .iosPhotos && self.allMediaItems.isEmpty {
                    self.updateEmptyState()
                }
            }
        }
        IOSDeviceService.shared.onMediaItemsChanged = { [weak self] items in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.allMediaItems = items
                self.applyMediaFilterAndReload()
            }
        }
        IOSDeviceService.shared.onStatusMessage = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.setStatus(msg)
            }
        }
        IOSDeviceService.shared.onThumbnailReady = { [weak self] itemID, img in
            Task { @MainActor [weak self] in
                self?.applyThumbnail(img, forItemID: itemID)
            }
        }
    }

    private func setStatus(_ msg: String) {
        statusLabel.stringValue = msg
        onStatusUpdate?(msg)
    }

    private func switchToCurrentMode() {
        loadGeneration &+= 1
        let isIOSPhotoMode = (currentMode == .iosPhotos)
        let isAndroidMode = (currentMode == .androidADB || currentMode == .androidMTP)

        filterSegment.isHidden = !isIOSPhotoMode
        viewToggle.isHidden = !isIOSPhotoMode
        exportSettingsBtn.isHidden = !isIOSPhotoMode
        exportPrimaryBtn.isHidden = !isIOSPhotoMode

        androidPathBar.isHidden = !isAndroidMode
        androidPathBarHeight?.constant = isAndroidMode ? 32 : 0
        androidUpBtn.isHidden = (currentMode != .androidADB)
        androidPushBtn.isHidden = (currentMode != .androidADB)
        androidPullBtn.title = (currentMode == .androidADB) ? L("导出到电脑…", "Export to Mac…") : L("导出 MTP 媒体…", "Export MTP Media…")

        switch currentMode {
        case .iosPhotos:
            gridScroll.isHidden = !isGridView
            listScroll.isHidden = isGridView
            setStatus(L("正在连接 iOS 设备并加载原图目录…", "Connecting to iOS device and loading original media…"))
            IOSDeviceService.shared.startBrowsing()
            applyMediaFilterAndReload()

        case .iosAppSharing:
            gridScroll.isHidden = true
            listScroll.isHidden = false
            reloadIOSAppSharing()

        case .androidADB:
            gridScroll.isHidden = true
            listScroll.isHidden = false
            reloadAndroidADB()

        case .androidMTP:
            gridScroll.isHidden = true
            listScroll.isHidden = false
            reloadAndroidMTP()
        }
    }

    private func applyMediaFilterAndReload() {
        switch mediaFilter {
        case .all:
            filteredMediaItems = allMediaItems
        case .photos:
            filteredMediaItems = allMediaItems.filter { !$0.isVideo }
        case .livePhotos:
            filteredMediaItems = allMediaItems.filter { $0.isLivePhoto }
        case .videos:
            filteredMediaItems = allMediaItems.filter { $0.isVideo }
        }
        collectionView.reloadData()
        tableView.reloadData()
        updateExportPrimaryButtonTitle()
        updateEmptyState()
    }

    private func applyThumbnail(_ image: NSImage, forItemID itemID: String) {
        guard currentMode == .iosPhotos else { return }
        guard let idx = filteredMediaItems.firstIndex(where: { $0.id == itemID }) else { return }
        if isGridView {
            let ip = IndexPath(item: idx, section: 0)
            if let cell = collectionView.item(at: ip) as? MobileMediaGridItem {
                cell.setThumbnail(image)
            }
        } else {
            tableView.reloadData(forRowIndexes: IndexSet(integer: idx), columnIndexes: IndexSet(integer: 0))
        }
    }

    private func updateExportPrimaryButtonTitle() {
        guard currentMode == .iosPhotos else { return }
        let selectedCount = selectedIOSMediaItems().count
        if selectedCount > 0 {
            exportPrimaryBtn.title = L("原画质导出 (\(selectedCount))…", "Export Original (\(selectedCount))…")
            exportPrimaryBtn.isEnabled = !isExporting
        } else {
            exportPrimaryBtn.title = L("导出全部 (\(filteredMediaItems.count))…", "Export All (\(filteredMediaItems.count))…")
            exportPrimaryBtn.isEnabled = !isExporting && !filteredMediaItems.isEmpty
        }
    }

    private func selectedIOSMediaItems() -> [IOSMediaItem] {
        if isGridView {
            let indices = collectionView.selectionIndexPaths.map(\.item).sorted()
            return indices.compactMap { $0 < filteredMediaItems.count ? filteredMediaItems[$0] : nil }
        } else {
            return tableView.selectedRowIndexes.compactMap { $0 < filteredMediaItems.count ? filteredMediaItems[$0] : nil }
        }
    }

    private func updateEmptyState() {
        switch currentMode {
        case .iosPhotos:
            if !filteredMediaItems.isEmpty {
                emptyOverlay.isHidden = true
                return
            }
            emptyOverlay.isHidden = false
            let sym = NSImage.SymbolConfiguration(pointSize: 30, weight: .light)
            emptyIconView.image = NSImage(systemSymbolName: "iphone.gen3", accessibilityDescription: nil)?.withSymbolConfiguration(sym)
            if !allMediaItems.isEmpty {
                emptyTitleLabel.stringValue = L("当前筛选条件下没有媒体项目", "No media items match the current filter")
                emptySubLabel.stringValue = L("切换上方「全部 / 照片 / Live / 视频」以查看设备中的其他媒体。", "Switch between All / Photos / Live / Videos above to view other media on the device.")
                emptyActionBtn.isHidden = true
            } else if iosDevices.isEmpty {
                emptyTitleLabel.stringValue = L("正在等待 iPhone / iPad 授权…", "Waiting for iPhone / iPad authorization…")
                emptySubLabel.stringValue = L("请确保手机已解锁并在弹窗中点击「信任此电脑」。连接建立后，相册照片与视频会像本地文件夹一样以缩略图呈现。", "Unlock your device and tap \"Trust This Computer\". Once connected, photos and videos will appear as thumbnails like a local folder.")
                emptyActionBtn.title = L("重新扫描", "Rescan")
                emptyActionBtn.isHidden = false
            } else {
                emptyTitleLabel.stringValue = L("正在读取「\(iosDevices.first?.name ?? "iOS 设备")」原图目录…", "Reading original media from \"\(iosDevices.first?.name ?? "iOS Device")\"…")
                emptySubLabel.stringValue = L("首次读取大型相册可能需要数秒，请保持设备处于解锁状态。", "Initial loading of large photo libraries may take a few seconds. Keep your device unlocked.")
                emptyActionBtn.title = L("刷新", "Refresh")
                emptyActionBtn.isHidden = false
            }

        case .iosAppSharing:
            if !iosApps.isEmpty {
                emptyOverlay.isHidden = true
                return
            }
            emptyOverlay.isHidden = false
            let sym = NSImage.SymbolConfiguration(pointSize: 30, weight: .light)
            emptyIconView.image = NSImage(systemSymbolName: "folder.badge.gearshape", accessibilityDescription: nil)?.withSymbolConfiguration(sym)
            let tools = IOSAppSharingBridge.detectTools()
            if tools.ideviceID == nil || tools.ideviceInstaller == nil {
                emptyTitleLabel.stringValue = L("未检测到 libimobiledevice 扩展工具", "libimobiledevice tools not detected")
                emptySubLabel.stringValue = L("App 文件共享依赖开源组件，可在终端运行：\nbrew install libimobiledevice ideviceinstaller ifuse\n安装完成后点击下方刷新即可直接浏览与挂载 iOS App 共享目录。", "App File Sharing requires open-source tools. Run in Terminal:\nbrew install libimobiledevice ideviceinstaller ifuse\nThen click Refresh below to browse and mount iOS App shared folders.")
            } else {
                emptyTitleLabel.stringValue = L("未检测到已信任的 iOS 设备或可共享 App", "No trusted iOS device or shareable apps detected")
                emptySubLabel.stringValue = L("请解锁 iPhone 并点击「信任此电脑」，然后点击重新扫描。", "Unlock your iPhone, tap \"Trust This Computer\", then click Rescan.")
            }
            emptyActionBtn.title = L("重新扫描", "Rescan")
            emptyActionBtn.isHidden = false

        case .androidADB:
            if !androidEntries.isEmpty {
                emptyOverlay.isHidden = true
                return
            }
            emptyOverlay.isHidden = false
            let sym = NSImage.SymbolConfiguration(pointSize: 30, weight: .light)
            emptyIconView.image = NSImage(systemSymbolName: "candybarphone", accessibilityDescription: nil)?.withSymbolConfiguration(sym)
            let tools = AndroidDeviceService.checkTools()
            if tools.adbPath == nil {
                emptyTitleLabel.stringValue = L("未检测到 Android ADB 工具", "Android ADB tools not detected")
                emptySubLabel.stringValue = L("请在终端安装 Android Platform Tools：\nbrew install --cask android-platform-tools\n开启手机「USB 调试」后点击重新扫描即可像普通目录一样浏览手机文件。", "Install Android Platform Tools in Terminal:\nbrew install --cask android-platform-tools\nEnable \"USB Debugging\" on your phone and click Rescan to browse files like a normal folder.")
            } else if androidDevices.isEmpty {
                emptyTitleLabel.stringValue = L("未检测到已授权的 Android 设备", "No authorized Android device detected")
                emptySubLabel.stringValue = L("请在手机开发者选项中开启「USB 调试」，连接后在手机端点击允许。", "Enable \"USB Debugging\" in Developer Options and tap Allow on your device.")
            } else {
                emptyTitleLabel.stringValue = L("当前目录为空", "Current folder is empty")
                emptySubLabel.stringValue = androidPath
            }
            emptyActionBtn.title = L("重新扫描", "Rescan")
            emptyActionBtn.isHidden = false

        case .androidMTP:
            if !mtpFiles.isEmpty {
                emptyOverlay.isHidden = true
                return
            }
            emptyOverlay.isHidden = false
            let sym = NSImage.SymbolConfiguration(pointSize: 30, weight: .light)
            emptyIconView.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: nil)?.withSymbolConfiguration(sym)
            let tools = AndroidDeviceService.checkTools()
            if !tools.hasMTP {
                emptyTitleLabel.stringValue = L("未检测到 MTP 驱动工具 (libmtp)", "MTP tools (libmtp) not detected")
                emptySubLabel.stringValue = L("可在终端运行：\nbrew install libmtp\n并将手机 USB 模式切换为「文件传输 (MTP)」后重新扫描。", "Run in Terminal:\nbrew install libmtp\nSwitch your phone USB mode to \"File Transfer (MTP)\" and click Rescan.")
            } else {
                emptyTitleLabel.stringValue = L("未读取到 MTP 媒体文件", "No MTP media files found")
                emptySubLabel.stringValue = L("请确保 Android 设备已解锁并将 USB 连接用途设为「文件传输 / Android Auto」。", "Ensure your Android device is unlocked and USB mode is set to \"File Transfer / Android Auto\".")
            }
            emptyActionBtn.title = L("重新扫描", "Rescan")
            emptyActionBtn.isHidden = false
        }
    }

    // MARK: - iOS App Sharing & Android Loaders
    private func reloadIOSAppSharing() {
        loadGeneration &+= 1
        let gen = loadGeneration
        setStatus(L("正在读取 iOS App 文件共享列表…", "Loading iOS App File Sharing list…"))
        Task { @MainActor [weak self] in
            let result: (String?, [IOSAppSharingBridge.SharedAppEntry]) = await Task.detached(priority: .userInitiated) {
                let udids = IOSAppSharingBridge.connectedUDIDs()
                guard let first = udids.first else { return (nil, []) }
                let apps = IOSAppSharingBridge.listUserApps(udid: first)
                return (first, apps)
            }.value
            guard let self, self.loadGeneration == gen else { return }
            self.activeIOSUDID = result.0
            self.iosApps = result.1
            self.tableView.reloadData()
            self.updateEmptyState()
            if !result.1.isEmpty {
                self.setStatus(L("已发现 \(result.1.count) 个用户 App（双击可直接挂载并打开 Documents）", "Found \(result.1.count) user apps (double-click to mount and open Documents)"))
            }
        }
    }

    private func reloadAndroidADB() {
        loadGeneration &+= 1
        let gen = loadGeneration
        androidPathLabel.stringValue = androidPath
        setStatus(L("正在读取 Android 目录：\(androidPath)…", "Reading Android folder: \(androidPath)…"))
        let targetPath = androidPath
        Task { @MainActor [weak self] in
            let res: ([AndroidDeviceInfo], [AndroidRemoteEntry]) = await Task.detached(priority: .userInitiated) {
                let devs = AndroidDeviceService.listADBDevices()
                guard let first = devs.first else { return ([], []) }
                let entries = AndroidDeviceService.listADBDirectory(serial: first.id, path: targetPath)
                return (devs, entries)
            }.value
            guard let self, self.loadGeneration == gen else { return }
            self.androidDevices = res.0
            self.androidEntries = res.1
            if let first = res.0.first {
                self.deviceTitleLabel.stringValue = first.name
            }
            self.tableView.reloadData()
            self.updateEmptyState()
            if !res.0.isEmpty {
                self.setStatus(L("\(res.0[0].name) · \(targetPath)（\(res.1.count) 项）", "\(res.0[0].name) · \(targetPath) (\(res.1.count) items)"))
            }
        }
    }

    private func reloadAndroidMTP() {
        loadGeneration &+= 1
        let gen = loadGeneration
        androidPathLabel.stringValue = L("MTP 媒体视图", "MTP Media View")
        setStatus(L("正在通过 MTP 枚举媒体文件…", "Enumerating media files via MTP…"))
        Task { @MainActor [weak self] in
            let files: [AndroidRemoteEntry] = await Task.detached(priority: .userInitiated) {
                AndroidDeviceService.listMTPFiles()
            }.value
            guard let self, self.loadGeneration == gen else { return }
            self.mtpFiles = files
            self.tableView.reloadData()
            self.updateEmptyState()
            if !files.isEmpty {
                self.setStatus(L("MTP 共读取到 \(files.count) 个文件", "MTP loaded \(files.count) files"))
            }
        }
    }

    // MARK: - Actions
    @objc private func handleClose() {
        onRequestClose?()
    }

    @objc private func handleModeSegmentChanged() {
        let idx = modeSegment.selectedSegment
        if let dev = currentDevice {
            if dev.kind == .iOS {
                currentMode = (idx == 1) ? .iosAppSharing : .iosPhotos
            } else {
                currentMode = (idx == 1) ? .androidMTP : .androidADB
            }
        } else {
            currentMode = Mode(rawValue: idx) ?? .iosPhotos
        }
        switchToCurrentMode()
    }

    @objc private func handleFilterChanged() {
        mediaFilter = MediaFilter(rawValue: filterSegment.selectedSegment) ?? .all
        applyMediaFilterAndReload()
    }

    @objc private func handleViewToggleChanged() {
        isGridView = (viewToggle.selectedSegment == 0)
        gridScroll.isHidden = !isGridView
        listScroll.isHidden = isGridView
        if isGridView {
            collectionView.reloadData()
        } else {
            tableView.reloadData()
        }
        updateExportPrimaryButtonTitle()
    }

    @objc private func handleRefresh() {
        switch currentMode {
        case .iosPhotos:
            IOSDeviceService.shared.stopBrowsing()
            allMediaItems.removeAll()
            applyMediaFilterAndReload()
            IOSDeviceService.shared.startBrowsing()
        case .iosAppSharing:
            reloadIOSAppSharing()
        case .androidADB:
            reloadAndroidADB()
        case .androidMTP:
            reloadAndroidMTP()
        }
    }

    @objc private func handleSelectAllMedia() {
        guard currentMode == .iosPhotos else { return }
        if isGridView {
            let paths = Set((0..<filteredMediaItems.count).map { IndexPath(item: $0, section: 0) })
            collectionView.selectionIndexPaths = paths
        } else {
            tableView.selectAll(nil)
        }
        updateExportPrimaryButtonTitle()
    }

    @objc private func handleShowExportSettingsPopover(_ sender: NSButton) {
        if let pop = exportPopover, pop.isShown {
            pop.close()
            return
        }
        let vc = MobileExportSettingsPopoverVC(template: exportTemplate) { [weak self] updated in
            self?.exportTemplate = updated
            updated.save()
        }
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
        exportPopover = pop
    }

    @objc private func handleExportPrimary() {
        guard currentMode == .iosPhotos, !isExporting else { return }
        let selected = selectedIOSMediaItems()
        let targets = selected.isEmpty ? filteredMediaItems : selected
        guard !targets.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.title = L("选择原画质导出目标文件夹", "Choose Destination Folder for Original Export")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let destDir = panel.url else { return }

        isExporting = true
        updateExportPrimaryButtonTitle()
        progressBar.isHidden = false
        progressBar.minValue = 0
        progressBar.maxValue = Double(targets.count)
        progressBar.doubleValue = 0

        let devName = iosDevices.first?.name ?? currentDevice?.name ?? "iPhone"
        let tpl = exportTemplate
        setStatus(L("正在原画质导出 \(targets.count) 项媒体至「\(destDir.lastPathComponent)」…", "Exporting \(targets.count) original media items to \"\(destDir.lastPathComponent)\"…"))

        IOSDeviceService.shared.exportItems(
            targets,
            to: destDir,
            template: tpl,
            deviceName: devName,
            onProgress: { [weak self] seq, total, name in
                Task { @MainActor [weak self] in
                    self?.progressBar.doubleValue = Double(seq)
                    self?.setStatus(L("正在导出 (\(seq)/\(total))：\(name)", "Exporting (\(seq)/\(total)): \(name)"))
                }
            },
            completion: { [weak self] exported, errors in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isExporting = false
                    self.progressBar.isHidden = true
                    self.updateExportPrimaryButtonTitle()
                    if errors.isEmpty {
                        self.setStatus(L("原画质导出完成：共 \(exported) 项已保存至「\(destDir.lastPathComponent)」", "Original export complete: \(exported) items saved to \"\(destDir.lastPathComponent)\""))
                    } else {
                        self.setStatus(L("导出完成 \(exported) 项，失败 \(errors.count) 项", "Exported \(exported) items, \(errors.count) failed"))
                    }
                    let alert = NSAlert()
                    alert.messageText = errors.isEmpty ? L("原画质导出完成", "Original Export Complete") : L("导出完成（部分失败）", "Export Complete (Partial Errors)")
                    alert.informativeText = errors.isEmpty
                        ? L("已将 \(exported) 项原画质媒体保存至：\(destDir.path)", "Saved \(exported) original media items to: \(destDir.path)")
                        : L("成功 \(exported) 项，失败 \(errors.count) 项：\n\(errors.prefix(5).joined(separator: "\n"))", "Succeeded: \(exported), Failed: \(errors.count):\n\(errors.prefix(5).joined(separator: "\n"))")
                    alert.addButton(withTitle: L("在 Prism 中打开目标目录", "Open Destination in Prism"))
                    alert.addButton(withTitle: L("好", "OK"))
                    if alert.runModal() == .alertFirstButtonReturn {
                        self.onRequestClose?()
                        self.onOpenLocalDirectory?(destDir)
                    }
                }
            }
        )
    }

    @objc private func handleAndroidUp() {
        guard currentMode == .androidADB else { return }
        if androidPath == "/" || androidPath == "/sdcard" { return }
        let parent = (androidPath as NSString).deletingLastPathComponent
        androidPath = parent.isEmpty ? "/" : parent
        reloadAndroidADB()
    }

    @objc private func handleAndroidPull() {
        guard !isAndroidTransferring else { return }
        if currentMode == .androidADB {
            guard let dev = androidDevices.first else { return }
            let rows = tableView.selectedRowIndexes
            guard !rows.isEmpty else {
                setStatus(L("请先在列表中选择要导出的 Android 文件或文件夹", "Select Android files or folders to export first"))
                return
            }
            let targets = rows.compactMap { $0 < androidEntries.count ? androidEntries[$0] : nil }
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let destDir = panel.url else { return }
            isAndroidTransferring = true
            setStatus(L("正在从 Android 导出 \(targets.count) 项…", "Exporting \(targets.count) items from Android…"))
            Task { @MainActor [weak self] in
                defer { self?.isAndroidTransferring = false }
                let results: [String] = await Task.detached(priority: .userInitiated) {
                    var errs: [String] = []
                    for (idx, entry) in targets.enumerated() {
                        let r = AndroidDeviceService.pullADBEntry(serial: dev.id, entry: entry, toBaseDirectory: destDir, template: nil, sequenceIndex: idx + 1, deviceName: dev.name)
                        if !r.ok { errs.append("\(entry.name): \(r.message)") }
                    }
                    return errs
                }.value
                guard let self else { return }
                self.setStatus(results.isEmpty ? L("已导出 \(targets.count) 项至 \(destDir.lastPathComponent)", "Exported \(targets.count) items to \(destDir.lastPathComponent)") : L("导出失败：\(results.first ?? "")", "Export failed: \(results.first ?? "")"))
            }
        } else if currentMode == .androidMTP {
            let rows = tableView.selectedRowIndexes
            let targets = rows.compactMap { $0 < mtpFiles.count ? mtpFiles[$0] : nil }
            guard !targets.isEmpty else {
                setStatus(L("请先在列表中选择要导出的 MTP 文件", "Select MTP files to export first"))
                return
            }
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let destDir = panel.url else { return }
            let devName = currentDevice?.name ?? "Android"
            isAndroidTransferring = true
            setStatus(L("正在通过 MTP 导出 \(targets.count) 项…", "Exporting \(targets.count) items via MTP…"))
            Task { @MainActor [weak self] in
                defer { self?.isAndroidTransferring = false }
                let errs: [String] = await Task.detached(priority: .userInitiated) {
                    var e: [String] = []
                    for (idx, f) in targets.enumerated() {
                        let r = AndroidDeviceService.pullMTPEntry(entry: f, toBaseDirectory: destDir, template: nil, sequenceIndex: idx + 1, deviceName: devName)
                        if !r.ok { e.append("\(f.name): \(r.message)") }
                    }
                    return e
                }.value
                self?.setStatus(errs.isEmpty ? L("MTP 导出完成：\(targets.count) 项", "MTP export complete: \(targets.count) items") : L("MTP 导出失败：\(errs.first ?? "")", "MTP export failed: \(errs.first ?? "")"))
            }
        }
    }

    @objc private func handleAndroidPush() {
        guard !isAndroidTransferring, currentMode == .androidADB, let dev = androidDevices.first else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let dest = androidPath
        let urls = panel.urls
        isAndroidTransferring = true
        setStatus(L("正在上传 \(urls.count) 项到 Android：\(dest)…", "Uploading \(urls.count) items to Android: \(dest)…"))
        Task { @MainActor [weak self] in
            defer { self?.isAndroidTransferring = false }
            let res = await Task.detached(priority: .userInitiated) {
                AndroidDeviceService.pushADBFiles(serial: dev.id, localURLs: urls, remoteDirectory: dest)
            }.value
            guard let self else { return }
            self.setStatus(res.errors.isEmpty ? L("上传完成：\(res.count) 项", "Upload complete: \(res.count) items") : L("上传失败：\(res.errors.first ?? "")", "Upload failed: \(res.errors.first ?? "")"))
            self.reloadAndroidADB()
        }
    }

    @objc private func handleTableDoubleClick() {
        let row = tableView.clickedRow
        guard row >= 0 else { return }
        switch currentMode {
        case .androidADB:
            guard row < androidEntries.count else { return }
            let entry = androidEntries[row]
            if entry.isDirectory {
                androidPath = entry.fullPath
                reloadAndroidADB()
            }
        case .iosAppSharing:
            guard row < iosApps.count, let udid = activeIOSUDID else { return }
            let app = iosApps[row]
            guard let mountDir = IOSAppSharingBridge.safeMountPoint(forBundleID: app.id) else {
                setStatus(L("非法 App Bundle ID，已拒绝挂载", "Invalid App Bundle ID; mount refused"))
                return
            }
            setStatus(L("正在挂载「\(app.displayName)」共享目录…", "Mounting shared folder for \"\(app.displayName)\"…"))
            Task { @MainActor [weak self] in
                let r = await Task.detached(priority: .userInitiated) {
                    IOSAppSharingBridge.mountAppDocuments(udid: udid, bundleID: app.id, mountPoint: mountDir)
                }.value
                guard let self else { return }
                self.setStatus(r.message)
                if r.ok {
                    self.onRequestClose?()
                    self.onOpenLocalDirectory?(mountDir)
                }
            }
        default:
            break
        }
    }
}

// MARK: - NSCollectionViewDataSource & Delegate (iOS 照片网格)
extension MobileDevicePaneViewController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    public func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        currentMode == .iosPhotos ? filteredMediaItems.count : 0
    }

    public func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: MobileMediaGridItem.identifier, for: indexPath)
        guard let gridItem = item as? MobileMediaGridItem, indexPath.item < filteredMediaItems.count else {
            return item
        }
        let media = filteredMediaItems[indexPath.item]
        let cached = IOSDeviceService.shared.cachedThumbnail(for: media.id)
        gridItem.configure(with: media, thumbnail: cached)
        if cached == nil {
            IOSDeviceService.shared.requestThumbnail(for: media.id)
        }
        return gridItem
    }

    public func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        updateExportPrimaryButtonTitle()
    }

    public func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        updateExportPrimaryButtonTitle()
    }
}

// MARK: - NSTableViewDataSource & Delegate (列表模式 / iOS App 共享 / Android 文件)
extension MobileDevicePaneViewController: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int {
        switch currentMode {
        case .iosPhotos: return filteredMediaItems.count
        case .iosAppSharing: return iosApps.count
        case .androidADB: return androidEntries.count
        case .androidMTP: return mtpFiles.count
        }
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let colID = tableColumn?.identifier.rawValue ?? "name"
        let cell = NSTableCellView()
        let tf = NSTextField(labelWithString: "")
        tf.font = .systemFont(ofSize: 12.5)
        tf.lineBreakMode = .byTruncatingMiddle
        tf.translatesAutoresizingMaskIntoConstraints = false

        switch currentMode {
        case .iosPhotos:
            guard row < filteredMediaItems.count else { return nil }
            let item = filteredMediaItems[row]
            if colID == "name" {
                let iv = NSImageView()
                iv.imageScaling = .scaleProportionallyUpOrDown
                iv.wantsLayer = true
                iv.layer?.cornerRadius = 3
                iv.layer?.masksToBounds = true
                iv.translatesAutoresizingMaskIntoConstraints = false
                if let thumb = IOSDeviceService.shared.cachedThumbnail(for: item.id) {
                    iv.image = thumb
                } else {
                    iv.image = NSImage(systemSymbolName: item.isVideo ? "film" : "photo", accessibilityDescription: nil)
                    IOSDeviceService.shared.requestThumbnail(for: item.id)
                }
                tf.stringValue = item.name
                cell.addSubview(iv)
                cell.addSubview(tf)
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 22),
                    iv.heightAnchor.constraint(equalToConstant: 22),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
                return cell
            } else if colID == "kind" {
                tf.stringValue = item.kindBadge
                tf.textColor = item.isLivePhoto ? .systemYellow : .secondaryLabelColor
            } else if colID == "size" {
                tf.stringValue = item.formattedSize
                tf.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                tf.textColor = .secondaryLabelColor
            } else {
                tf.stringValue = item.creationDate.map { dateFormatter.string(from: $0) } ?? "--"
                tf.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                tf.textColor = .secondaryLabelColor
            }

        case .iosAppSharing:
            guard row < iosApps.count else { return nil }
            let app = iosApps[row]
            if colID == "name" { tf.stringValue = app.displayName }
            else if colID == "kind" { tf.stringValue = app.id; tf.textColor = .secondaryLabelColor }
            else { tf.stringValue = "" }

        case .androidADB:
            guard row < androidEntries.count else { return nil }
            let entry = androidEntries[row]
            if colID == "name" {
                let iv = NSImageView()
                iv.image = NSImage(systemSymbolName: entry.isDirectory ? "folder.fill" : "doc", accessibilityDescription: nil)
                iv.contentTintColor = entry.isDirectory ? .systemBlue : .secondaryLabelColor
                iv.translatesAutoresizingMaskIntoConstraints = false
                tf.stringValue = entry.name
                cell.addSubview(iv)
                cell.addSubview(tf)
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 16),
                    iv.heightAnchor.constraint(equalToConstant: 16),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
                return cell
            } else if colID == "kind" {
                tf.stringValue = entry.isDirectory ? L("文件夹", "Folder") : L("文件", "File")
                tf.textColor = .secondaryLabelColor
            } else if colID == "size" {
                tf.stringValue = entry.formattedSize
                tf.textColor = .secondaryLabelColor
            } else {
                tf.stringValue = entry.modificationDate.map { dateFormatter.string(from: $0) } ?? "--"
                tf.textColor = .secondaryLabelColor
            }

        case .androidMTP:
            guard row < mtpFiles.count else { return nil }
            let f = mtpFiles[row]
            if colID == "name" { tf.stringValue = f.name }
            else if colID == "kind" { tf.stringValue = L("MTP 文件", "MTP File"); tf.textColor = .secondaryLabelColor }
            else if colID == "size" { tf.stringValue = f.formattedSize; tf.textColor = .secondaryLabelColor }
            else { tf.stringValue = "#\(f.id)"; tf.textColor = .secondaryLabelColor }
        }

        cell.addSubview(tf)
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        updateExportPrimaryButtonTitle()
    }
}

// MARK: - 仿目录网格缩略图单元
@MainActor
private final class MobileMediaGridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("MobileMediaGridItem")

    private let thumbBox = NSView()
    private let thumbImageView = NSImageView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 138, height: 158))
        root.wantsLayer = true
        root.layer?.cornerRadius = 8
        self.view = root

        thumbBox.wantsLayer = true
        thumbBox.layer?.cornerRadius = 6
        thumbBox.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.35).cgColor
        thumbBox.layer?.masksToBounds = true
        thumbBox.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(thumbBox)

        thumbImageView.imageScaling = .scaleProportionallyUpOrDown
        thumbImageView.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(thumbImageView)

        badgeLabel.font = .systemFont(ofSize: 9.5, weight: .bold)
        badgeLabel.textColor = .white
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.cornerRadius = 4
        badgeLabel.layer?.masksToBounds = true
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(badgeLabel)

        nameLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(nameLabel)

        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        sizeLabel.textColor = .secondaryLabelColor
        sizeLabel.alignment = .center
        sizeLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sizeLabel)

        NSLayoutConstraint.activate([
            thumbBox.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            thumbBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            thumbBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            thumbBox.heightAnchor.constraint(equalToConstant: 108),

            thumbImageView.topAnchor.constraint(equalTo: thumbBox.topAnchor),
            thumbImageView.bottomAnchor.constraint(equalTo: thumbBox.bottomAnchor),
            thumbImageView.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor),
            thumbImageView.trailingAnchor.constraint(equalTo: thumbBox.trailingAnchor),

            badgeLabel.topAnchor.constraint(equalTo: thumbBox.topAnchor, constant: 5),
            badgeLabel.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor, constant: 5),

            nameLabel.topAnchor.constraint(equalTo: thumbBox.bottomAnchor, constant: 5),
            nameLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            nameLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),

            sizeLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 1),
            sizeLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            sizeLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4)
        ])
    }

    override var isSelected: Bool {
        didSet {
            view.layer?.backgroundColor = isSelected
                ? NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor
                : NSColor.clear.cgColor
            view.layer?.borderWidth = isSelected ? 1.5 : 0
            view.layer?.borderColor = isSelected ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
        }
    }

    func configure(with item: IOSMediaItem, thumbnail: NSImage?) {
        nameLabel.stringValue = item.name
        sizeLabel.stringValue = item.formattedSize
        if let thumbnail {
            thumbImageView.image = thumbnail
            thumbImageView.imageScaling = .scaleProportionallyUpOrDown
        } else {
            let sym = item.isVideo ? "film" : "photo"
            thumbImageView.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            thumbImageView.imageScaling = .scaleNone
        }
        if item.isLivePhoto {
            badgeLabel.isHidden = false
            badgeLabel.stringValue = " LIVE "
            badgeLabel.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.88).cgColor
        } else if item.isVideo {
            badgeLabel.isHidden = false
            badgeLabel.stringValue = " VIDEO "
            badgeLabel.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.85).cgColor
        } else {
            badgeLabel.isHidden = true
        }
    }

    func setThumbnail(_ image: NSImage) {
        thumbImageView.image = image
        thumbImageView.imageScaling = .scaleProportionallyUpOrDown
    }
}

// MARK: - 紧凑导出命名与 Live Photo 策略设置 Popover
@MainActor
private final class MobileExportSettingsPopoverVC: NSViewController, NSTextFieldDelegate {
    private var template: ExportFilenameTemplate
    private let onChanged: (ExportFilenameTemplate) -> Void
    private var saveWorkItem: DispatchWorkItem?

    private let presetPopup = NSPopUpButton()
    private let patternField = NSTextField()
    private let liveModePopup = NSPopUpButton()
    private let subfolderCheck = NSButton(checkboxWithTitle: L("按拍摄年月分目录 (YYYY-MM)", "Organize into Year-Month Subfolders (YYYY-MM)"), target: nil, action: nil)
    private let previewLabel = NSTextField(wrappingLabelWithString: "")

    init(template: ExportFilenameTemplate, onChanged: @escaping (ExportFilenameTemplate) -> Void) {
        self.template = template
        self.onChanged = onChanged
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 410, height: 245))
        self.view = root

        let titleLbl = NSTextField(labelWithString: L("原画质导出命名与 Live Photo 设置", "Original Export Naming & Live Photo Settings"))
        titleLbl.font = .systemFont(ofSize: 13, weight: .semibold)

        for p in ExportFilenameTemplate.presets {
            presetPopup.addItem(withTitle: p.title)
        }
        presetPopup.addItem(withTitle: L("自定义格式", "Custom Format"))
        if let matchIdx = ExportFilenameTemplate.presets.firstIndex(where: { $0.pattern == template.pattern }) {
            presetPopup.selectItem(at: matchIdx)
        } else {
            presetPopup.selectItem(at: ExportFilenameTemplate.presets.count)
        }
        presetPopup.target = self
        presetPopup.action = #selector(presetChanged)

        patternField.stringValue = template.pattern
        patternField.placeholderString = "{YYYY}{MM}{DD}_{HH}{mm}{ss}_{name}"
        patternField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        patternField.delegate = self

        let varsHint = NSTextField(labelWithString: L("可用变量：{YYYY} {MM} {DD} {HH} {mm} {ss} {name} {seq} {seq4} {device}", "Variables: {YYYY} {MM} {DD} {HH} {mm} {ss} {name} {seq} {seq4} {device}"))
        varsHint.font = .systemFont(ofSize: 10.5)
        varsHint.textColor = .tertiaryLabelColor

        for m in LivePhotoExportMode.allCases {
            liveModePopup.addItem(withTitle: m.localizedName)
        }
        if let idx = LivePhotoExportMode.allCases.firstIndex(of: template.livePhotoMode) {
            liveModePopup.selectItem(at: idx)
        }
        liveModePopup.target = self
        liveModePopup.action = #selector(liveModeChanged)

        subfolderCheck.state = template.createDateSubfolder ? .on : .off
        subfolderCheck.target = self
        subfolderCheck.action = #selector(subfolderChanged)

        previewLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        previewLabel.textColor = .controlAccentColor
        previewLabel.preferredMaxLayoutWidth = 378

        let stack = NSStackView(views: [
            titleLbl,
            makeLabeled(L("命名模板：", "Naming Template:"), presetPopup),
            makeLabeled(L("自定义格式：", "Custom Format:"), patternField),
            varsHint,
            makeLabeled("Live Photo：", liveModePopup),
            subfolderCheck,
            previewLabel
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        ])

        refreshPreview()
    }

    private func makeLabeled(_ label: String, _ control: NSView) -> NSStackView {
        let lbl = NSTextField(labelWithString: label)
        lbl.font = .systemFont(ofSize: 12)
        lbl.textColor = .secondaryLabelColor
        lbl.widthAnchor.constraint(greaterThanOrEqualToConstant: 108).isActive = true
        let row = NSStackView(views: [lbl, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private func refreshPreview() {
        let now = Date()
        let still = template.renderFilename(originalFilename: "IMG_4021.HEIC", date: now, sequenceIndex: 1, deviceName: "iPhone")
        if template.livePhotoMode == .fullPair {
            let mov = template.renderFilename(originalFilename: "IMG_4021.MOV", date: now, sequenceIndex: 1, deviceName: "iPhone")
            previewLabel.stringValue = L("预览：\(still) + \(mov)", "Preview: \(still) + \(mov)")
        } else if template.livePhotoMode == .videoOnly {
            let mov = template.renderFilename(originalFilename: "IMG_4021.MOV", date: now, sequenceIndex: 1, deviceName: "iPhone")
            previewLabel.stringValue = L("预览：\(mov)", "Preview: \(mov)")
        } else {
            previewLabel.stringValue = L("预览：\(still)", "Preview: \(still)")
        }
        saveWorkItem?.cancel()
        let snapshot = template
        let work = DispatchWorkItem { [weak self] in
            self?.onChanged(snapshot)
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    @objc private func presetChanged() {
        let idx = presetPopup.indexOfSelectedItem
        if idx >= 0 && idx < ExportFilenameTemplate.presets.count {
            let pat = ExportFilenameTemplate.presets[idx].pattern
            template.pattern = pat
            patternField.stringValue = pat
            refreshPreview()
        }
    }

    public func controlTextDidChange(_ obj: Notification) {
        template.pattern = patternField.stringValue
        if let matchIdx = ExportFilenameTemplate.presets.firstIndex(where: { $0.pattern == template.pattern }) {
            presetPopup.selectItem(at: matchIdx)
        } else {
            presetPopup.selectItem(at: ExportFilenameTemplate.presets.count)
        }
        refreshPreview()
    }

    @objc private func liveModeChanged() {
        let idx = liveModePopup.indexOfSelectedItem
        if idx >= 0 && idx < LivePhotoExportMode.allCases.count {
            template.livePhotoMode = LivePhotoExportMode.allCases[idx]
            refreshPreview()
        }
    }

    @objc private func subfolderChanged() {
        template.createDateSubfolder = (subfolderCheck.state == .on)
        refreshPreview()
    }
}
