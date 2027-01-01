import Foundation
import AppKit
import PrismCore

/// 移动设备管理窗口（iOS 原画质/Live Photo 导出 + iOS App 文件共享 + Android ADB/MTP 双模式）
/// 严格按需冷启动：打开窗口点击扫描后才启动硬件枚举，关闭窗口立即彻底释放会话（平时 0 MB / 0% CPU）。
@MainActor
public final class DeviceManagerWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    public var onOpenLocalDirectory: ((URL) -> Void)?

    private let tabView = NSTabView()
    private var exportTemplate = ExportFilenameTemplate.load()

    // MARK: - Tab 1: iOS Photos & Videos
    private let iosDevicePopup = NSPopUpButton()
    private let iosFilterSegment = NSSegmentedControl(labels: [L("全部", "All"), L("照片", "Photos"), "Live Photo", L("视频", "Videos")], trackingMode: .selectOne, target: nil, action: nil)
    private let iosStatusLabel = NSTextField(labelWithString: L("待命：点击「开始扫描」连接已信任的 iPhone / iPad（未扫描时零后台驻留）", "Idle: Click \"Start Scan\" to connect a trusted iPhone / iPad (zero background footprint when idle)"))
    private let iosTable = NSTableView()
    private let iosProgress = NSProgressIndicator()
    private let iosExportSelectedBtn = NSButton(title: L("导出所选（原画质）…", "Export Selected (Original)…"), target: nil, action: nil)
    private let iosExportAllBtn = NSButton(title: L("导出全部…", "Export All…"), target: nil, action: nil)

    private let templatePresetPopup = NSPopUpButton()
    private let templatePatternField = NSTextField()
    private let livePhotoModePopup = NSPopUpButton()
    private let dateSubfolderCheck = NSButton(checkboxWithTitle: L("按拍摄年月分目录 (YYYY-MM)", "Organize into Year-Month Subfolders (YYYY-MM)"), target: nil, action: nil)
    private let templatePreviewLabel = NSTextField(labelWithString: "")

    private var iosDevices: [IOSConnectedDeviceInfo] = []
    private var iosAllMedia: [IOSMediaItem] = []
    private var iosFilteredMedia: [IOSMediaItem] = []
    private var isIOSExporting = false

    // MARK: - Tab 2: iOS App File Sharing
    private let appShareToolLabel = NSTextField(wrappingLabelWithString: "")
    private let appShareDevicePopup = NSPopUpButton()
    private let appShareTable = NSTableView()
    private let appShareStatusLabel = NSTextField(labelWithString: L("点击「扫描可共享 App」检测已连接设备", "Click \"Scan Shareable Apps\" to detect connected devices"))
    private var appShareUDIDs: [String] = []
    private var appShareEntries: [IOSAppSharingBridge.SharedAppEntry] = []

    // MARK: - Tab 3: Android (ADB + MTP)
    private let androidModeSegment = NSSegmentedControl(labels: [L("ADB 高速调试模式", "ADB High-Speed Debug Mode"), L("MTP 媒体传输模式", "MTP Media Transfer Mode")], trackingMode: .selectOne, target: nil, action: nil)
    private let androidToolLabel = NSTextField(labelWithString: "")
    private let androidCopyBrewBtn = NSButton(title: L("复制安装命令", "Copy Install Command"), target: nil, action: nil)
    private let androidReleaseLockBtn = NSButton(title: L("释放系统 USB 占用", "Release System USB Lock"), target: nil, action: nil)
    private let androidDevicePopup = NSPopUpButton()
    private let androidPathField = NSTextField()
    private let androidUpBtn = NSButton(title: L("上级", "Up"), target: nil, action: nil)
    private let androidTable = NSTableView()
    private let androidApplyTemplateCheck = NSButton(checkboxWithTitle: L("导出时套用命名模板", "Apply naming template on export"), target: nil, action: nil)
    private let androidStatusLabel = NSTextField(labelWithString: L("待命：选择 ADB 或 MTP 模式后点击「扫描设备」", "Idle: Choose ADB or MTP mode and click \"Scan Devices\""))

    private var androidMode: AndroidTransportMode = .adb
    private var androidDevices: [AndroidDeviceInfo] = []
    private var androidCurrentPath: String = "/sdcard"
    private var androidEntries: [AndroidRemoteEntry] = []

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    public init(initialTab: Int = 0) {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("Prism 移动设备管理 (iOS / Android)", "Prism Mobile Device Manager (iOS / Android)")
        win.minSize = NSSize(width: 820, height: 560)
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self

        buildUI()
        if initialTab >= 0 && initialTab < tabView.numberOfTabViewItems {
            tabView.selectTabViewItem(at: initialTab)
        }
        refreshAppShareToolStatus()
        refreshAndroidToolStatus()
        updateTemplatePreview()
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
        window?.title = L("Prism 移动设备管理 (iOS / Android)", "Prism Mobile Device Manager (iOS / Android)")
        iosFilterSegment.setLabel(L("全部", "All"), forSegment: 0)
        iosFilterSegment.setLabel(L("照片", "Photos"), forSegment: 1)
        iosFilterSegment.setLabel(L("视频", "Videos"), forSegment: 3)
        iosExportSelectedBtn.title = L("导出所选（原画质）…", "Export Selected (Original)…")
        iosExportAllBtn.title = L("导出全部…", "Export All…")
        dateSubfolderCheck.title = L("按拍摄年月分目录 (YYYY-MM)", "Organize into Year-Month Subfolders (YYYY-MM)")
        androidModeSegment.setLabel(L("ADB 高速调试模式", "ADB High-Speed Debug Mode"), forSegment: 0)
        androidModeSegment.setLabel(L("MTP 媒体传输模式", "MTP Media Transfer Mode"), forSegment: 1)
        refreshAppShareToolStatus()
        refreshAndroidToolStatus()
        updateTemplatePreview()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public func windowWillClose(_ notification: Notification) {
        let svc = IOSDeviceService.shared
        svc.onDevicesChanged = nil
        svc.onMediaItemsChanged = nil
        svc.onStatusMessage = nil
        svc.stopBrowsing()
    }

    // MARK: - UI Construction
    private func buildUI() {
        guard let content = window?.contentView else { return }

        let banner = NSView()
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.09).cgColor
        banner.layer?.cornerRadius = 8
        banner.translatesAutoresizingMaskIntoConstraints = false

        let bannerIcon = NSImageView()
        bannerIcon.image = NSImage(systemSymbolName: "iphone.and.arrow.forward", accessibilityDescription: nil)
        bannerIcon.contentTintColor = .controlAccentColor
        bannerIcon.translatesAutoresizingMaskIntoConstraints = false

        let bannerText = NSTextField(labelWithString: L("按需冷启动架构：平时 0 MB 内存 / 0% CPU 驻留，仅在打开本窗口并点击扫描时枚举外设；关闭窗口后立即彻底释放全部会话。", "On-demand cold-start architecture: 0 MB RAM / 0% CPU when idle. Devices are only enumerated on scan, and all sessions are released immediately on close."))
        bannerText.font = .systemFont(ofSize: 11.5, weight: .medium)
        bannerText.textColor = .secondaryLabelColor
        bannerText.lineBreakMode = .byTruncatingTail
        bannerText.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(bannerIcon)
        banner.addSubview(bannerText)
        content.addSubview(banner)

        tabView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(tabView)

        let iosPhotosItem = NSTabViewItem(identifier: "iosPhotos")
        iosPhotosItem.label = L("iOS 照片与视频（原画质 & Live Photo）", "iOS Photos & Videos (Original & Live Photo)")
        iosPhotosItem.view = buildIOSPhotosTab()
        tabView.addTabViewItem(iosPhotosItem)

        let iosAppsItem = NSTabViewItem(identifier: "iosApps")
        iosAppsItem.label = L("iOS App 文件共享", "iOS App File Sharing")
        iosAppsItem.view = buildIOSAppSharingTab()
        tabView.addTabViewItem(iosAppsItem)

        let androidItem = NSTabViewItem(identifier: "android")
        androidItem.label = L("Android 设备（ADB + MTP）", "Android Devices (ADB + MTP)")
        androidItem.view = buildAndroidTab()
        tabView.addTabViewItem(androidItem)

        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            banner.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            banner.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            banner.heightAnchor.constraint(equalToConstant: 32),

            bannerIcon.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 10),
            bannerIcon.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            bannerIcon.widthAnchor.constraint(equalToConstant: 16),
            bannerIcon.heightAnchor.constraint(equalToConstant: 16),

            bannerText.leadingAnchor.constraint(equalTo: bannerIcon.trailingAnchor, constant: 8),
            bannerText.trailingAnchor.constraint(lessThanOrEqualTo: banner.trailingAnchor, constant: -10),
            bannerText.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            tabView.topAnchor.constraint(equalTo: banner.bottomAnchor, constant: 10),
            tabView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            tabView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            tabView.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14)
        ])
    }

    // MARK: - Tab 1: iOS Photos & Videos
    private func buildIOSPhotosTab() -> NSView {
        let root = NSView()

        // Top toolbar
        iosDevicePopup.addItem(withTitle: L("未检测到已连接 iOS 设备", "No connected iOS device detected"))
        iosDevicePopup.target = self
        iosDevicePopup.action = #selector(iosDeviceSelectionChanged)
        iosDevicePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true

        let scanBtn = NSButton(title: L("开始扫描 / 刷新", "Start Scan / Refresh"), target: self, action: #selector(startIOSScan))
        scanBtn.bezelStyle = .rounded
        let stopBtn = NSButton(title: L("断开释放", "Disconnect"), target: self, action: #selector(stopIOSScan))
        stopBtn.bezelStyle = .rounded

        iosFilterSegment.selectedSegment = 0
        iosFilterSegment.target = self
        iosFilterSegment.action = #selector(iosFilterChanged)

        let selectAllBtn = NSButton(title: L("全选", "Select All"), target: self, action: #selector(iosSelectAll))
        selectAllBtn.bezelStyle = .recessed
        selectAllBtn.controlSize = .small
        let selectLiveBtn = NSButton(title: L("仅选 Live Photo", "Live Photos Only"), target: self, action: #selector(iosSelectOnlyLivePhotos))
        selectLiveBtn.bezelStyle = .recessed
        selectLiveBtn.controlSize = .small

        let topBar = NSStackView(views: [iosDevicePopup, scanBtn, stopBtn, iosFilterSegment, selectAllBtn, selectLiveBtn])
        topBar.orientation = .horizontal
        topBar.spacing = 8
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        // Media Table
        let cols: [(String, String, CGFloat)] = [
            ("name", L("原文件名", "Original Filename"), 280),
            ("kind", L("类型与格式", "Type & Format"), 170),
            ("size", L("原文件大小", "Original Size"), 110),
            ("date", L("拍摄时间", "Date Taken"), 160)
        ]
        for (id, title, width) in cols {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            iosTable.addTableColumn(col)
        }
        iosTable.allowsMultipleSelection = true
        iosTable.usesAlternatingRowBackgroundColors = true
        iosTable.rowHeight = 24
        iosTable.dataSource = self
        iosTable.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = iosTable
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)

        // Template & Export Panel
        let exportBox = NSBox()
        exportBox.title = L("原画质零转码导出 · 自定义命名格式与 Live Photo 策略", "Lossless Original Export · Custom Naming & Live Photo Policy")
        exportBox.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(exportBox)

        let boxContent = NSView()
        boxContent.translatesAutoresizingMaskIntoConstraints = false
        exportBox.contentView = boxContent

        for (title, _) in ExportFilenameTemplate.presets {
            templatePresetPopup.addItem(withTitle: title)
        }
        templatePresetPopup.target = self
        templatePresetPopup.action = #selector(templatePresetChanged)

        templatePatternField.stringValue = exportTemplate.pattern
        templatePatternField.placeholderString = "{YYYY}{MM}{DD}_{HH}{mm}{ss}_{name}"
        templatePatternField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        templatePatternField.delegate = self

        let tokensHint = NSTextField(labelWithString: L("可用变量：{YYYY} {MM} {DD} {HH} {mm} {ss} {name} {seq} {seq4} {device}", "Variables: {YYYY} {MM} {DD} {HH} {mm} {ss} {name} {seq} {seq4} {device}"))
        tokensHint.font = .systemFont(ofSize: 11)
        tokensHint.textColor = .tertiaryLabelColor

        for mode in LivePhotoExportMode.allCases {
            livePhotoModePopup.addItem(withTitle: mode.localizedName)
        }
        if let idx = LivePhotoExportMode.allCases.firstIndex(of: exportTemplate.livePhotoMode) {
            livePhotoModePopup.selectItem(at: idx)
        }
        livePhotoModePopup.target = self
        livePhotoModePopup.action = #selector(livePhotoModeChanged)

        dateSubfolderCheck.state = exportTemplate.createDateSubfolder ? .on : .off
        dateSubfolderCheck.target = self
        dateSubfolderCheck.action = #selector(dateSubfolderToggled)

        templatePreviewLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        templatePreviewLabel.textColor = .controlAccentColor
        templatePreviewLabel.lineBreakMode = .byTruncatingMiddle

        let row1 = NSStackView(views: [
            NSTextField(labelWithString: L("快捷模板：", "Quick Preset:")), templatePresetPopup,
            NSTextField(labelWithString: L("格式编辑：", "Custom Format:")), templatePatternField
        ])
        row1.orientation = .horizontal
        row1.spacing = 8
        templatePatternField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

        let row2 = NSStackView(views: [
            NSTextField(labelWithString: L("Live Photo 导出：", "Live Photo Export:")), livePhotoModePopup, dateSubfolderCheck
        ])
        row2.orientation = .horizontal
        row2.spacing = 10

        iosProgress.style = .bar
        iosProgress.isIndeterminate = false
        iosProgress.minValue = 0
        iosProgress.maxValue = 1
        iosProgress.isHidden = true
        iosProgress.widthAnchor.constraint(equalToConstant: 180).isActive = true

        iosExportSelectedBtn.bezelStyle = .rounded
        iosExportSelectedBtn.keyEquivalent = "\r"
        iosExportSelectedBtn.target = self
        iosExportSelectedBtn.action = #selector(exportSelectedIOSMedia)

        iosExportAllBtn.bezelStyle = .rounded
        iosExportAllBtn.target = self
        iosExportAllBtn.action = #selector(exportAllIOSMedia)

        iosStatusLabel.font = .systemFont(ofSize: 11.5)
        iosStatusLabel.textColor = .secondaryLabelColor
        iosStatusLabel.lineBreakMode = .byTruncatingMiddle

        let row3 = NSStackView(views: [iosStatusLabel, iosProgress, iosExportAllBtn, iosExportSelectedBtn])
        row3.orientation = .horizontal
        row3.spacing = 8
        iosStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let vStack = NSStackView(views: [row1, tokensHint, row2, templatePreviewLabel, row3])
        vStack.orientation = .vertical
        vStack.alignment = .leading
        vStack.spacing = 7
        vStack.translatesAutoresizingMaskIntoConstraints = false
        boxContent.addSubview(vStack)

        NSLayoutConstraint.activate([
            vStack.topAnchor.constraint(equalTo: boxContent.topAnchor, constant: 8),
            vStack.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor, constant: 10),
            vStack.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor, constant: -10),
            vStack.bottomAnchor.constraint(equalTo: boxContent.bottomAnchor, constant: -8),
            row1.widthAnchor.constraint(equalTo: vStack.widthAnchor),
            row3.widthAnchor.constraint(equalTo: vStack.widthAnchor),

            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            topBar.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -10),

            scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: exportBox.topAnchor, constant: -10),

            exportBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            exportBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            exportBox.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        return root
    }

    // MARK: - Tab 2: iOS App File Sharing
    private func buildIOSAppSharingTab() -> NSView {
        let root = NSView()

        appShareToolLabel.font = .systemFont(ofSize: 12)
        appShareToolLabel.textColor = .secondaryLabelColor
        appShareToolLabel.translatesAutoresizingMaskIntoConstraints = false

        let copyBrewBtn = NSButton(title: L("复制 libimobiledevice 安装命令", "Copy libimobiledevice Install Command"), target: self, action: #selector(copyIOSAppShareBrewCmd))
        copyBrewBtn.bezelStyle = .rounded
        copyBrewBtn.controlSize = .small

        let scanAppsBtn = NSButton(title: L("扫描可共享 App", "Scan Shareable Apps"), target: self, action: #selector(scanIOSAppSharing))
        scanAppsBtn.bezelStyle = .rounded

        let mountBtn = NSButton(title: L("挂载并在 Prism 中打开…", "Mount & Open in Prism…"), target: self, action: #selector(mountSelectedIOSApp))
        mountBtn.bezelStyle = .rounded

        appShareDevicePopup.addItem(withTitle: L("未检测到设备 UDID", "No device UDID detected"))
        appShareDevicePopup.target = self
        appShareDevicePopup.action = #selector(appShareDeviceChanged)
        appShareDevicePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true

        let topBar = NSStackView(views: [appShareDevicePopup, scanAppsBtn, mountBtn, copyBrewBtn])
        topBar.orientation = .horizontal
        topBar.spacing = 8
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let col1 = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("appName"))
        col1.title = L("App 名称", "App Name")
        col1.width = 260
        let col2 = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("bundleID"))
        col2.title = "Bundle Identifier"
        col2.width = 360
        appShareTable.addTableColumn(col1)
        appShareTable.addTableColumn(col2)
        appShareTable.usesAlternatingRowBackgroundColors = true
        appShareTable.rowHeight = 24
        appShareTable.dataSource = self
        appShareTable.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = appShareTable
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        appShareStatusLabel.font = .systemFont(ofSize: 11.5)
        appShareStatusLabel.textColor = .secondaryLabelColor
        appShareStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(appShareToolLabel)
        root.addSubview(topBar)
        root.addSubview(scroll)
        root.addSubview(appShareStatusLabel)

        NSLayoutConstraint.activate([
            appShareToolLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            appShareToolLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            appShareToolLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            topBar.topAnchor.constraint(equalTo: appShareToolLabel.bottomAnchor, constant: 8),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            topBar.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -10),

            scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: appShareStatusLabel.topAnchor, constant: -8),

            appShareStatusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            appShareStatusLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            appShareStatusLabel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        return root
    }

    // MARK: - Tab 3: Android (ADB + MTP)
    private func buildAndroidTab() -> NSView {
        let root = NSView()

        androidModeSegment.selectedSegment = 0
        androidModeSegment.target = self
        androidModeSegment.action = #selector(androidModeChanged)

        androidToolLabel.font = .systemFont(ofSize: 11.5)
        androidToolLabel.textColor = .secondaryLabelColor

        androidCopyBrewBtn.bezelStyle = .rounded
        androidCopyBrewBtn.controlSize = .small
        androidCopyBrewBtn.target = self
        androidCopyBrewBtn.action = #selector(copyAndroidBrewCommand)

        androidReleaseLockBtn.bezelStyle = .rounded
        androidReleaseLockBtn.controlSize = .small
        androidReleaseLockBtn.target = self
        androidReleaseLockBtn.action = #selector(releaseMTPSystemLock)
        androidReleaseLockBtn.isHidden = true

        let modeBar = NSStackView(views: [androidModeSegment, androidToolLabel, androidCopyBrewBtn, androidReleaseLockBtn])
        modeBar.orientation = .horizontal
        modeBar.spacing = 8
        modeBar.translatesAutoresizingMaskIntoConstraints = false

        androidDevicePopup.addItem(withTitle: L("未检测到 Android 设备", "No Android device detected"))
        androidDevicePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true

        let scanBtn = NSButton(title: L("扫描设备", "Scan Devices"), target: self, action: #selector(scanAndroidDevices))
        scanBtn.bezelStyle = .rounded

        androidUpBtn.bezelStyle = .rounded
        androidUpBtn.target = self
        androidUpBtn.action = #selector(androidNavigateUp)

        androidPathField.stringValue = androidCurrentPath
        androidPathField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        androidPathField.target = self
        androidPathField.action = #selector(androidPathSubmitted)

        let dcimBtn = NSButton(title: L("相册 DCIM", "Camera DCIM"), target: self, action: #selector(androidQuickJumpDCIM))
        dcimBtn.bezelStyle = .recessed
        dcimBtn.controlSize = .small
        let dlBtn = NSButton(title: "Download", target: self, action: #selector(androidQuickJumpDownload))
        dlBtn.bezelStyle = .recessed
        dlBtn.controlSize = .small

        let navBar = NSStackView(views: [androidDevicePopup, scanBtn, androidUpBtn, androidPathField, dcimBtn, dlBtn])
        navBar.orientation = .horizontal
        navBar.spacing = 6
        navBar.translatesAutoresizingMaskIntoConstraints = false

        let cols: [(String, String, CGFloat)] = [
            ("aName", L("名称", "Name"), 380),
            ("aSize", L("大小", "Size"), 120),
            ("aDate", L("修改日期", "Date Modified"), 160)
        ]
        for (id, title, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = w
            androidTable.addTableColumn(c)
        }
        androidTable.allowsMultipleSelection = true
        androidTable.usesAlternatingRowBackgroundColors = true
        androidTable.rowHeight = 24
        androidTable.dataSource = self
        androidTable.delegate = self
        androidTable.target = self
        androidTable.doubleAction = #selector(androidTableDoubleClicked)

        let scroll = NSScrollView()
        scroll.documentView = androidTable
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let pullBtn = NSButton(title: L("导出所选到 Mac…", "Export Selected to Mac…"), target: self, action: #selector(androidPullSelected))
        pullBtn.bezelStyle = .rounded
        let pushBtn = NSButton(title: L("导入文件到设备…", "Import Files to Device…"), target: self, action: #selector(androidPushFiles))
        pushBtn.bezelStyle = .rounded
        let mkdirBtn = NSButton(title: L("新建远程文件夹…", "New Remote Folder…"), target: self, action: #selector(androidCreateFolder))
        mkdirBtn.bezelStyle = .rounded

        androidApplyTemplateCheck.state = .off
        androidStatusLabel.font = .systemFont(ofSize: 11.5)
        androidStatusLabel.textColor = .secondaryLabelColor
        androidStatusLabel.lineBreakMode = .byTruncatingMiddle

        let bottomBar = NSStackView(views: [androidStatusLabel, androidApplyTemplateCheck, mkdirBtn, pushBtn, pullBtn])
        bottomBar.orientation = .horizontal
        bottomBar.spacing = 8
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        androidStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        root.addSubview(modeBar)
        root.addSubview(navBar)
        root.addSubview(scroll)
        root.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            modeBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            modeBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            modeBar.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -10),

            navBar.topAnchor.constraint(equalTo: modeBar.bottomAnchor, constant: 8),
            navBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            navBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            scroll.topAnchor.constraint(equalTo: navBar.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -8),

            bottomBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        return root
    }

    // MARK: - iOS Photos Actions
    @objc private func startIOSScan() {
        let svc = IOSDeviceService.shared
        svc.onDevicesChanged = { [weak self] devices in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.iosDevices = devices
                self.iosDevicePopup.removeAllItems()
                if devices.isEmpty {
                    self.iosDevicePopup.addItem(withTitle: L("未检测到已连接 iOS 设备", "No connected iOS device detected"))
                } else {
                    for d in devices {
                        self.iosDevicePopup.addItem(withTitle: "\(d.name) (\(d.transportDescription))")
                    }
                }
            }
        }
        svc.onMediaItemsChanged = { [weak self] items in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.iosAllMedia = items
                self.applyIOSFilter()
            }
        }
        svc.onStatusMessage = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.iosStatusLabel.stringValue = msg
            }
        }
        svc.startBrowsing()
    }

    @objc private func stopIOSScan() {
        IOSDeviceService.shared.stopBrowsing()
        iosDevices.removeAll()
        iosAllMedia.removeAll()
        iosFilteredMedia.removeAll()
        iosDevicePopup.removeAllItems()
        iosDevicePopup.addItem(withTitle: L("已断开（零后台驻留）", "Disconnected (zero background footprint)"))
        iosTable.reloadData()
        iosStatusLabel.stringValue = L("已断开并彻底释放 ImageCaptureCore 会话。", "Disconnected and released ImageCaptureCore session.")
    }

    @objc private func iosDeviceSelectionChanged() {
        let idx = iosDevicePopup.indexOfSelectedItem
        guard idx >= 0 && idx < iosDevices.count else { return }
        IOSDeviceService.shared.selectDevice(id: iosDevices[idx].id)
    }

    @objc private func iosFilterChanged() {
        applyIOSFilter()
    }

    private func applyIOSFilter() {
        switch iosFilterSegment.selectedSegment {
        case 1:
            iosFilteredMedia = iosAllMedia.filter { !$0.isVideo }
        case 2:
            iosFilteredMedia = iosAllMedia.filter { $0.isLivePhoto }
        case 3:
            iosFilteredMedia = iosAllMedia.filter { $0.isVideo }
        default:
            iosFilteredMedia = iosAllMedia
        }
        iosTable.reloadData()
    }

    @objc private func iosSelectAll() {
        iosTable.selectAll(nil)
    }

    @objc private func iosSelectOnlyLivePhotos() {
        var set = IndexSet()
        for (i, item) in iosFilteredMedia.enumerated() where item.isLivePhoto {
            set.insert(i)
        }
        iosTable.selectRowIndexes(set, byExtendingSelection: false)
    }

    @objc private func templatePresetChanged() {
        let idx = templatePresetPopup.indexOfSelectedItem
        guard idx >= 0 && idx < ExportFilenameTemplate.presets.count else { return }
        let pat = ExportFilenameTemplate.presets[idx].pattern
        exportTemplate.pattern = pat
        templatePatternField.stringValue = pat
        exportTemplate.save()
        updateTemplatePreview()
    }

    @objc private func livePhotoModeChanged() {
        let idx = livePhotoModePopup.indexOfSelectedItem
        guard idx >= 0 && idx < LivePhotoExportMode.allCases.count else { return }
        exportTemplate.livePhotoMode = LivePhotoExportMode.allCases[idx]
        exportTemplate.save()
        updateTemplatePreview()
    }

    @objc private func dateSubfolderToggled() {
        exportTemplate.createDateSubfolder = (dateSubfolderCheck.state == .on)
        exportTemplate.save()
        updateTemplatePreview()
    }

    public func controlTextDidChange(_ obj: Notification) {
        if let tf = obj.object as? NSTextField, tf === templatePatternField {
            exportTemplate.pattern = tf.stringValue
            exportTemplate.save()
            updateTemplatePreview()
        }
    }

    private func updateTemplatePreview() {
        let sampleDate = Date()
        let selectedIdx = iosDevicePopup.indexOfSelectedItem
        let devName = (selectedIdx >= 0 && selectedIdx < iosDevices.count) ? iosDevices[selectedIdx].name : (iosDevices.first?.name ?? "iPhone")
        let sub = exportTemplate.createDateSubfolder ? "\(Self.yearMonth(sampleDate))/" : ""
        let stillName = exportTemplate.renderFilename(originalFilename: "IMG_4021.HEIC", date: sampleDate, sequenceIndex: 1, deviceName: devName)
        let movName = exportTemplate.renderFilename(originalFilename: "IMG_4021.MOV", date: sampleDate, sequenceIndex: 1, deviceName: devName)
        switch exportTemplate.livePhotoMode {
        case .fullPair:
            templatePreviewLabel.stringValue = L("实时命名预览：\(sub)\(stillName)  +  \(sub)\(movName)（Live Photo 配套同名原文件）", "Live preview: \(sub)\(stillName)  +  \(sub)\(movName) (paired Live Photo originals)")
        case .stillOnly:
            templatePreviewLabel.stringValue = L("实时命名预览：\(sub)\(stillName)（仅保留静态原图）", "Live preview: \(sub)\(stillName) (still image only)")
        case .videoOnly:
            templatePreviewLabel.stringValue = L("实时命名预览：\(sub)\(movName)（仅提取 Live 动态视频）", "Live preview: \(sub)\(movName) (Live motion video only)")
        }
    }

    private static let yearMonthFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM"
        return df
    }()

    private static func yearMonth(_ d: Date) -> String {
        yearMonthFormatter.string(from: d)
    }

    @objc private func exportSelectedIOSMedia() {
        let rows = iosTable.selectedRowIndexes
        let items = rows.compactMap { $0 < iosFilteredMedia.count ? iosFilteredMedia[$0] : nil }
        guard !items.isEmpty else {
            iosStatusLabel.stringValue = L("请先在列表中选中至少 1 张照片或视频。", "Select at least 1 photo or video first.")
            return
        }
        runIOSExport(items: items)
    }

    @objc private func exportAllIOSMedia() {
        guard !iosFilteredMedia.isEmpty else {
            iosStatusLabel.stringValue = L("当前列表为空，请先扫描已连接的 iOS 设备。", "The list is empty. Scan a connected iOS device first.")
            return
        }
        runIOSExport(items: iosFilteredMedia)
    }

    private func runIOSExport(items: [IOSMediaItem]) {
        guard !isIOSExporting else { return }
        let panel = NSOpenPanel()
        panel.title = L("选择原画质导出目标文件夹", "Choose Destination Folder for Original Export")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destDir = panel.url else { return }

        isIOSExporting = true
        iosExportSelectedBtn.isEnabled = false
        iosExportAllBtn.isEnabled = false
        iosProgress.isHidden = false
        iosProgress.doubleValue = 0

        let selectedIdx = iosDevicePopup.indexOfSelectedItem
        let devName = (selectedIdx >= 0 && selectedIdx < iosDevices.count) ? iosDevices[selectedIdx].name : (iosDevices.first?.name ?? "iPhone")
        let tpl = exportTemplate

        IOSDeviceService.shared.exportItems(
            items,
            to: destDir,
            template: tpl,
            deviceName: devName,
            onProgress: { [weak self] current, total, name in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.iosProgress.doubleValue = Double(current) / Double(max(1, total))
                    self.iosStatusLabel.stringValue = L("原画质导出中 (\(current)/\(total))：\(name)", "Exporting original (\(current)/\(total)): \(name)")
                }
            },
            completion: { [weak self] exportedCount, errors in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isIOSExporting = false
                    self.iosExportSelectedBtn.isEnabled = true
                    self.iosExportAllBtn.isEnabled = true
                    self.iosProgress.isHidden = true
                    if errors.isEmpty {
                        self.iosStatusLabel.stringValue = L("✓ 导出完成：共 \(exportedCount) 项原文件已保存至 \(destDir.lastPathComponent)", "✓ Export complete: \(exportedCount) original files saved to \(destDir.lastPathComponent)")
                    } else {
                        self.iosStatusLabel.stringValue = L("已导出 \(exportedCount) 项，\(errors.count) 项失败（首条：\(errors.first ?? "")）", "Exported \(exportedCount) items, \(errors.count) failed (first: \(errors.first ?? ""))")
                    }
                }
            }
        )
    }

    // MARK: - iOS App Sharing Actions
    private func refreshAppShareToolStatus() {
        let t = IOSAppSharingBridge.detectTools()
        let hasCore = t.ideviceID != nil && t.ideviceInstaller != nil
        if hasCore {
            let fuseState = t.ifuse != nil ? L("ifuse 已就绪（可直接挂载目录）", "ifuse ready (direct mounting supported)") : L("未检测到 ifuse（可列举 App，挂载需 ifuse）", "ifuse not detected (listing works; mounting requires ifuse)")
            appShareToolLabel.stringValue = L("✓ 已检测到 libimobiledevice 工具链 · \(fuseState)", "✓ libimobiledevice toolchain detected · \(fuseState)")
        } else {
            appShareToolLabel.stringValue = L("可选增强模块：当前未安装 libimobiledevice（零常驻占用）。如需在 Prism 内直接挂载 iOS App 共享文档目录，可一键复制 Homebrew 安装命令；未安装时仍可随时使用系统默认设备视图。", "Optional add-on: libimobiledevice is not installed (zero background footprint). Copy the Homebrew command to mount iOS App shared folders directly in Prism.")
        }
    }

    @objc private func copyIOSAppShareBrewCmd() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("brew install libimobiledevice ideviceinstaller", forType: .string)
        appShareStatusLabel.stringValue = L("已复制命令到剪贴板：brew install libimobiledevice ideviceinstaller", "Copied to clipboard: brew install libimobiledevice ideviceinstaller")
    }

    @objc private func scanIOSAppSharing() {
        refreshAppShareToolStatus()
        appShareStatusLabel.stringValue = L("正在扫描已连接的 iOS 设备与可共享 App…", "Scanning connected iOS devices and shareable apps…")
        Task { @MainActor [weak self] in
            let result: ([String], [IOSAppSharingBridge.SharedAppEntry]) = await Task.detached(priority: .userInitiated) {
                let udids = IOSAppSharingBridge.connectedUDIDs()
                let apps = udids.first.map { IOSAppSharingBridge.listUserApps(udid: $0) } ?? []
                return (udids, apps)
            }.value
            guard let self else { return }
            self.appShareUDIDs = result.0
            self.appShareEntries = result.1
            self.appShareDevicePopup.removeAllItems()
            if result.0.isEmpty {
                self.appShareDevicePopup.addItem(withTitle: L("未检测到设备 UDID（请确认已安装 libimobiledevice 并信任电脑）", "No device UDID detected (verify libimobiledevice is installed and computer is trusted)"))
                self.appShareStatusLabel.stringValue = L("未检测到设备或尚未安装 libimobiledevice。", "No device detected or libimobiledevice is not installed.")
            } else {
                for u in result.0 { self.appShareDevicePopup.addItem(withTitle: u) }
                self.appShareStatusLabel.stringValue = L("已发现 \(result.1.count) 个用户 App。", "Found \(result.1.count) user apps.")
            }
            self.appShareTable.reloadData()
        }
    }

    @objc private func appShareDeviceChanged() {
        let idx = appShareDevicePopup.indexOfSelectedItem
        guard idx >= 0, idx < appShareUDIDs.count else { return }
        let udid = appShareUDIDs[idx]
        appShareStatusLabel.stringValue = L("正在读取所选设备 App 列表…", "Loading apps for selected device…")
        Task { @MainActor [weak self] in
            let apps = await Task.detached(priority: .userInitiated) {
                IOSAppSharingBridge.listUserApps(udid: udid)
            }.value
            guard let self else { return }
            self.appShareEntries = apps
            self.appShareTable.reloadData()
            self.appShareStatusLabel.stringValue = L("已发现 \(apps.count) 个用户 App。", "Found \(apps.count) user apps.")
        }
    }

    @objc private func mountSelectedIOSApp() {
        let row = appShareTable.selectedRow
        let devIdx = appShareDevicePopup.indexOfSelectedItem
        let selectedUDID: String? = (devIdx >= 0 && devIdx < appShareUDIDs.count) ? appShareUDIDs[devIdx] : appShareUDIDs.first
        guard row >= 0, row < appShareEntries.count, let udid = selectedUDID else {
            appShareStatusLabel.stringValue = L("请先扫描并在列表中选中一个 App。", "Scan and select an app from the list first.")
            return
        }
        let app = appShareEntries[row]
        guard let mountDir = IOSAppSharingBridge.safeMountPoint(forBundleID: app.id) else {
            appShareStatusLabel.stringValue = L("非法 App Bundle ID，已拒绝挂载。", "Invalid App Bundle ID; mount refused.")
            return
        }
        appShareStatusLabel.stringValue = L("正在挂载「\(app.displayName)」的共享文档目录…", "Mounting shared documents folder for \"\(app.displayName)\"…")
        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                IOSAppSharingBridge.mountAppDocuments(udid: udid, bundleID: app.id, mountPoint: mountDir)
            }.value
            guard let self else { return }
            self.appShareStatusLabel.stringValue = res.message
            if res.ok {
                self.onOpenLocalDirectory?(mountDir)
            }
        }
    }

    // MARK: - Android Actions
    private func refreshAndroidToolStatus() {
        let tools = AndroidDeviceService.checkTools()
        androidReleaseLockBtn.isHidden = (androidMode != .mtp)
        androidUpBtn.isEnabled = (androidMode == .adb)
        androidPathField.isEnabled = (androidMode == .adb)

        switch androidMode {
        case .adb:
            if let p = tools.adbPath {
                androidToolLabel.stringValue = L("✓ ADB 已就绪（\(p)）", "✓ ADB ready (\(p))")
                androidCopyBrewBtn.isHidden = true
            } else {
                androidToolLabel.stringValue = L("未检测到 adb（零常驻，按需通过 Homebrew 安装）", "adb not detected (zero footprint; install on demand via Homebrew)")
                androidCopyBrewBtn.title = L("复制 brew install android-platform-tools", "Copy brew install android-platform-tools")
                androidCopyBrewBtn.isHidden = false
            }
        case .mtp:
            if tools.hasMTP {
                androidToolLabel.stringValue = L("✓ libmtp 已就绪（免开 USB 调试）", "✓ libmtp ready (no USB Debugging required)")
                androidCopyBrewBtn.isHidden = true
            } else {
                androidToolLabel.stringValue = L("未检测到 libmtp（零常驻，按需通过 Homebrew 安装）", "libmtp not detected (zero footprint; install on demand via Homebrew)")
                androidCopyBrewBtn.title = L("复制 brew install libmtp", "Copy brew install libmtp")
                androidCopyBrewBtn.isHidden = false
            }
        }
    }

    @objc private func androidModeChanged() {
        androidMode = (androidModeSegment.selectedSegment == 0) ? .adb : .mtp
        androidEntries.removeAll()
        androidTable.reloadData()
        refreshAndroidToolStatus()
        androidStatusLabel.stringValue = L("已切换至「\(androidMode.localizedName)」，点击「扫描设备」开始连接。", "Switched to \"\(androidMode.localizedName)\". Click \"Scan Devices\" to connect.")
    }

    @objc private func copyAndroidBrewCommand() {
        let cmd = (androidMode == .adb) ? "brew install android-platform-tools" : "brew install libmtp"
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(cmd, forType: .string)
        androidStatusLabel.stringValue = L("已复制到剪贴板：\(cmd)", "Copied to clipboard: \(cmd)")
    }

    @objc private func releaseMTPSystemLock() {
        AndroidDeviceService.releasePTPCameraLock()
        androidStatusLabel.stringValue = L("已释放系统 PTPCamera 对 USB MTP 的独占锁，请重新点击「扫描设备」。", "Released system PTPCamera USB MTP lock. Click \"Scan Devices\" again.")
    }

    @objc private func scanAndroidDevices() {
        refreshAndroidToolStatus()
        let mode = androidMode
        androidStatusLabel.stringValue = L("正在按需枚举 \(mode.localizedName) 设备…", "Enumerating \(mode.localizedName) devices on demand…")
        Task { @MainActor [weak self] in
            let devices = await Task.detached(priority: .userInitiated) {
                mode == .adb ? AndroidDeviceService.listADBDevices() : AndroidDeviceService.listMTPDevices()
            }.value
            guard let self else { return }
            self.androidDevices = devices
            self.androidDevicePopup.removeAllItems()
            if devices.isEmpty {
                self.androidDevicePopup.addItem(withTitle: L("未检测到设备", "No device detected"))
                self.androidEntries.removeAll()
                self.androidTable.reloadData()
                self.androidStatusLabel.stringValue = mode == .adb
                    ? L("未检测到 ADB 设备（请确认手机已开启 USB 调试并点击授权）。", "No ADB device detected (enable USB Debugging and authorize on your phone).")
                    : L("未检测到 MTP 设备（请将手机 USB 模式设为「文件传输」，若被占用可点击「释放系统 USB 占用」）。", "No MTP device detected (set USB mode to \"File Transfer\", or click \"Release System USB Lock\").")
                return
            }
            for d in devices {
                self.androidDevicePopup.addItem(withTitle: "\(d.name) [\(d.status)]")
            }
            self.loadAndroidFiles()
        }
    }

    private func loadAndroidFiles() {
        let idx = max(0, androidDevicePopup.indexOfSelectedItem)
        guard idx < androidDevices.count else { return }
        let dev = androidDevices[idx]
        let path = androidCurrentPath
        androidStatusLabel.stringValue = L("正在读取「\(dev.name)」目录…", "Reading folder on \"\(dev.name)\"…")
        Task { @MainActor [weak self] in
            let entries = await Task.detached(priority: .userInitiated) {
                dev.mode == .adb
                    ? AndroidDeviceService.listADBDirectory(serial: dev.id, path: path)
                    : AndroidDeviceService.listMTPFiles()
            }.value
            guard let self else { return }
            self.androidEntries = entries
            self.androidTable.reloadData()
            self.androidStatusLabel.stringValue = L("已加载 \(entries.count) 项（\(dev.mode == .adb ? path : "MTP 存储")）", "Loaded \(entries.count) items (\(dev.mode == .adb ? path : "MTP Storage"))")
        }
    }

    @objc private func androidPathSubmitted() {
        guard androidMode == .adb else { return }
        let p = androidPathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        androidCurrentPath = p.isEmpty ? "/sdcard" : p
        loadAndroidFiles()
    }

    @objc private func androidNavigateUp() {
        guard androidMode == .adb else { return }
        let parent = (androidCurrentPath as NSString).deletingLastPathComponent
        androidCurrentPath = parent.isEmpty ? "/" : parent
        androidPathField.stringValue = androidCurrentPath
        loadAndroidFiles()
    }

    @objc private func androidQuickJumpDCIM() {
        guard androidMode == .adb else { return }
        androidCurrentPath = "/sdcard/DCIM/Camera"
        androidPathField.stringValue = androidCurrentPath
        loadAndroidFiles()
    }

    @objc private func androidQuickJumpDownload() {
        guard androidMode == .adb else { return }
        androidCurrentPath = "/sdcard/Download"
        androidPathField.stringValue = androidCurrentPath
        loadAndroidFiles()
    }

    @objc private func androidTableDoubleClicked() {
        guard androidMode == .adb else { return }
        let row = androidTable.clickedRow
        guard row >= 0, row < androidEntries.count else { return }
        let entry = androidEntries[row]
        if entry.isDirectory {
            androidCurrentPath = entry.fullPath
            androidPathField.stringValue = androidCurrentPath
            loadAndroidFiles()
        }
    }

    @objc private func androidPullSelected() {
        let devIdx = max(0, androidDevicePopup.indexOfSelectedItem)
        guard devIdx < androidDevices.count else {
            androidStatusLabel.stringValue = L("请先扫描并选择已连接的 Android 设备。", "Scan and select a connected Android device first.")
            return
        }
        let rows = androidTable.selectedRowIndexes
        let selected = rows.compactMap { $0 < androidEntries.count ? androidEntries[$0] : nil }
        guard !selected.isEmpty else {
            androidStatusLabel.stringValue = L("请先选中至少 1 个文件或文件夹。", "Select at least 1 file or folder first.")
            return
        }

        let panel = NSOpenPanel()
        panel.title = L("选择导出到 Mac 的目标文件夹", "Choose Destination Folder on Mac")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destDir = panel.url else { return }

        let dev = androidDevices[devIdx]
        let tpl: ExportFilenameTemplate? = (androidApplyTemplateCheck.state == .on) ? exportTemplate : nil
        androidStatusLabel.stringValue = L("正在导出 \(selected.count) 项到 \(destDir.lastPathComponent)…", "Exporting \(selected.count) items to \(destDir.lastPathComponent)…")

        Task { @MainActor [weak self] in
            let summary: (Int, [String]) = await Task.detached(priority: .userInitiated) {
                var ok = 0
                var errs: [String] = []
                for (i, item) in selected.enumerated() {
                    let res = dev.mode == .adb
                        ? AndroidDeviceService.pullADBEntry(serial: dev.id, entry: item, toBaseDirectory: destDir, template: tpl, sequenceIndex: i + 1, deviceName: dev.name)
                        : AndroidDeviceService.pullMTPEntry(entry: item, toBaseDirectory: destDir, template: tpl, sequenceIndex: i + 1, deviceName: dev.name)
                    if res.ok { ok += 1 } else { errs.append("\(item.name): \(res.message)") }
                }
                return (ok, errs)
            }.value
            guard let self else { return }
            if summary.1.isEmpty {
                self.androidStatusLabel.stringValue = L("✓ 导出完成：共 \(summary.0) 项已保存到 \(destDir.lastPathComponent)", "✓ Export complete: \(summary.0) items saved to \(destDir.lastPathComponent)")
            } else {
                self.androidStatusLabel.stringValue = L("已导出 \(summary.0) 项，\(summary.1.count) 项失败（\(summary.1.first ?? "")）", "Exported \(summary.0) items, \(summary.1.count) failed (\(summary.1.first ?? ""))")
            }
        }
    }

    @objc private func androidPushFiles() {
        let devIdx = max(0, androidDevicePopup.indexOfSelectedItem)
        guard devIdx < androidDevices.count else {
            androidStatusLabel.stringValue = L("请先扫描并选择已连接的 Android 设备。", "Scan and select a connected Android device first.")
            return
        }
        let dev = androidDevices[devIdx]
        let panel = NSOpenPanel()
        panel.title = L("选择要导入到 Android 设备的文件", "Choose Files to Import to Android Device")
        panel.canChooseFiles = true
        panel.canChooseDirectories = (dev.mode == .adb)
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        let urls = panel.urls
        let remoteDir = androidCurrentPath
        androidStatusLabel.stringValue = L("正在导入 \(urls.count) 项到「\(dev.name)」…", "Importing \(urls.count) items to \"\(dev.name)\"…")

        Task { @MainActor [weak self] in
            let result: (Int, [String]) = await Task.detached(priority: .userInitiated) {
                if dev.mode == .adb {
                    return AndroidDeviceService.pushADBFiles(serial: dev.id, localURLs: urls, remoteDirectory: remoteDir)
                } else {
                    var ok = 0
                    var errs: [String] = []
                    for u in urls {
                        let r = AndroidDeviceService.pushMTPFile(localURL: u)
                        if r.ok { ok += 1 } else { errs.append(r.message) }
                    }
                    return (ok, errs)
                }
            }.value
            guard let self else { return }
            if result.1.isEmpty {
                self.androidStatusLabel.stringValue = L("✓ 已导入 \(result.0) 项到设备", "✓ Imported \(result.0) items to device")
                self.loadAndroidFiles()
            } else {
                self.androidStatusLabel.stringValue = L("已导入 \(result.0) 项，\(result.1.count) 项失败（\(result.1.first ?? "")）", "Imported \(result.0) items, \(result.1.count) failed (\(result.1.first ?? ""))")
            }
        }
    }

    @objc private func androidCreateFolder() {
        guard androidMode == .adb else {
            androidStatusLabel.stringValue = L("新建目录仅支持 ADB 模式。", "Creating remote folders is only supported in ADB mode.")
            return
        }
        let devIdx = max(0, androidDevicePopup.indexOfSelectedItem)
        guard devIdx < androidDevices.count else { return }
        let dev = androidDevices[devIdx]

        let alert = NSAlert()
        alert.messageText = L("在 Android 设备中新建文件夹", "New Folder on Android Device")
        alert.informativeText = L("当前路径：\(androidCurrentPath)", "Current path: \(androidCurrentPath)")
        alert.addButton(withTitle: L("创建", "Create"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        tf.placeholderString = L("输入文件夹名称", "Enter folder name")
        alert.accessoryView = tf
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let full = androidCurrentPath.hasSuffix("/") ? "\(androidCurrentPath)\(name)" : "\(androidCurrentPath)/\(name)"
        Task { @MainActor [weak self] in
            let ok = await Task.detached(priority: .userInitiated) {
                AndroidDeviceService.makeADBDirectory(serial: dev.id, remotePath: full)
            }.value
            guard let self else { return }
            self.androidStatusLabel.stringValue = ok ? L("已创建目录 \(name)", "Created folder \(name)") : L("创建目录失败", "Failed to create folder")
            if ok { self.loadAndroidFiles() }
        }
    }

    // MARK: - NSTableViewDataSource & Delegate
    public func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === iosTable { return iosFilteredMedia.count }
        if tableView === appShareTable { return appShareEntries.count }
        if tableView === androidTable { return androidEntries.count }
        return 0
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let colID = tableColumn?.identifier.rawValue ?? ""
        let text: String
        var color: NSColor = .labelColor

        if tableView === iosTable, row < iosFilteredMedia.count {
            let item = iosFilteredMedia[row]
            switch colID {
            case "name":
                text = item.name
            case "kind":
                text = item.kindBadge
                if item.isLivePhoto { color = .systemOrange }
                else if item.isVideo { color = .systemPurple }
            case "size":
                text = item.formattedSize
                color = .secondaryLabelColor
            case "date":
                text = item.creationDate.map { Self.dateFormatter.string(from: $0) } ?? "--"
                color = .secondaryLabelColor
            default:
                text = ""
            }
        } else if tableView === appShareTable, row < appShareEntries.count {
            let entry = appShareEntries[row]
            text = (colID == "appName") ? entry.displayName : entry.id
            if colID == "bundleID" { color = .secondaryLabelColor }
        } else if tableView === androidTable, row < androidEntries.count {
            let entry = androidEntries[row]
            switch colID {
            case "aName":
                text = entry.isDirectory ? "📁 \(entry.name)" : entry.name
            case "aSize":
                text = entry.formattedSize
                color = .secondaryLabelColor
            case "aDate":
                text = entry.modificationDate.map { Self.dateFormatter.string(from: $0) } ?? "--"
                color = .secondaryLabelColor
            default:
                text = ""
            }
        } else {
            text = ""
        }

        let cellID = NSUserInterfaceItemIdentifier("DeviceMgrCell")
        let cell: NSTableCellView
        let tf: NSTextField
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView,
           let existingTF = reused.textField {
            cell = reused
            tf = existingTF
        } else {
            cell = NSTableCellView()
            cell.identifier = cellID
            tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingMiddle
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf)
            cell.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        tf.stringValue = text
        tf.font = (colID == "bundleID" || colID == "size" || colID == "aSize")
            ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            : .systemFont(ofSize: 12.5)
        tf.textColor = color
        return cell
    }
}
