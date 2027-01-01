import Foundation
import AppKit
import Quartz
import PrismCore
import PrismPDFStudio

@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate, PaneViewControllerDelegate {
    private var theme: ThemeConfig
    private var keybindings: KeybindingConfig
    private var connectServerSheetController: ConnectServerSheetController?

    private let wallpaperView = PrismWallpaperView()
    private let glassView = NSVisualEffectView()
    private let themeBackdropView = PrismThemeBackdropView()
    // 动态目录壁纸与幻灯片轮播运行态
    private var wallpaperResolveGeneration: Int = 0
    private var currentWallpaperDirectoryPath: String? = nil
    private var currentWallpaperDirective: ResolvedWallpaperDirective? = nil
    private var currentRenderedWallpaperPath: String? = nil
    private var wallpaperSlideshowTimer: Timer? = nil
    private var wallpaperSlideshowURLs: [URL] = []
    private var wallpaperSlideshowIndex: Int = 0
    private var wallpaperSlideshowShuffle: Bool = true
    private var wallpaperSlideshowOpacity: Double? = nil
    private let outerSplit = PrismSplitView()
    private let mainVerticalSplit = PrismSplitView()
    private let panesHostContainer = NSView()
    private let panesSplit = PrismSplitView()

    private let sidebarVC = SidebarTreeController()
    private let leftPane: PaneViewController
    private var rightPane: PaneViewController?
    private weak var activePane: PaneViewController?

    private let gitVC = GitPanelController()
    private let terminalVC = TerminalDrawerController()
    private var isGitPanelOpen = false
    private var isTerminalOpen = false
    private var savedSidebarWidthBeforeGit: CGFloat = 220

    // 底部状态栏（可折叠隐藏）：项目统计 + 磁盘可用空间 + 列表/网格双模式图标缩放滑块 + RAM 释放按钮
    private let statusBar = NSView()
    private var statusBarHeightConstraint: NSLayoutConstraint?
    private let statusLabel = NSTextField(labelWithString: L("Prism 就绪", "Prism Ready"))
    private let statusTaskStrip = StatusBarTaskStripView()
    private var reportedTerminalRemoteTransferIDs: Set<UUID> = []
    private var lastTransferTaskTitle: String = ""
    private var lastTransferTaskTotal: Int = 0
    private let showcaseExitPillBtn = NSButton()
    private let iconZoomSlider = NSSlider(value: 0.35, minValue: 0.0, maxValue: 1.0, target: nil, action: nil)
    private let memoryBadgeBtn = NSButton(title: "RAM: --", target: nil, action: nil)
    private var appearanceObservation: NSKeyValueObservation?
    private var lastObservedSystemIsDark: Bool?

    // 顶部悬浮传输进度浮条（仅在复制/移动进行时显示，空闲时完全隐藏，零常驻开销）
    // 顶部旧版 transferHUD 已彻底移除，文件传输进度统一由底栏 statusTaskStrip 承载
    private var transferIsPaused: Bool = false
    private var transferObserverID: UUID?

    // 底部居中轻量操作提示气泡（用于撤销/重做等即时视觉反馈，完全鼠标穿透不拦截任何交互）
    private var operationToastHUD: NSVisualEffectView?
    private var operationToastIcon: NSImageView?
    private var operationToastLabel: NSTextField?
    private var operationToastHideWorkItem: DispatchWorkItem?

    private var commandPalette: CommandPaletteWindow?
    private var dropShelf: DropShelfPanel?
    private var addonLauncherPopover: NSPopover?
    private var addonLauncherPopoverVC: AddonLauncherPopoverController?
    private var settingsWC: SettingsWindowController?
    private var introTourController: IntroTourOverlayController?
    private var mobileDevicePane: MobileDevicePaneViewController?
    // 多槽持有活跃附属窗口，避免打开新面板时静默释放前一个仍在显示的窗口控制器
    private var activeSheetWCs: [NSWindowController] = []
    private var activeSheetWC: NSWindowController? {
        get { activeSheetWCs.last }
        set {
            if let v = newValue {
                activeSheetWCs.removeAll { $0.window == nil || $0.window?.isVisible == false || $0 === v }
                activeSheetWCs.append(v)
            } else {
                activeSheetWCs.removeAll()
            }
        }
    }
    private var isEmptyingTrash: Bool = false
    private var activeDiskUsageSheets: [DiskUsageSheet] = []
    private var activeSmartClassifySheet: SmartClassifySheet?
    private var memoryTimer: Timer?
    private var zoomSaveWorkItem: DispatchWorkItem?
    private var hasAppliedLaunchAutoFill: Bool = false

    public var onWindowClosed: ((MainWindowController) -> Void)?
    public var onRequestNewTab: ((NSWindow?, URL) -> Void)?
    public var onThemeUpdated: ((ThemeConfig) -> Void)?

    public init(initialURL: URL, theme: ThemeConfig, keybindings: KeybindingConfig) {
        self.theme = theme
        self.keybindings = keybindings
        self.leftPane = PaneViewController(initialURL: initialURL, theme: theme)

        PerformanceEngine.shared.configure(profile: theme.performanceProfile, enableMetalGPU: theme.enableMetalGPU)

        let win = PrismMainWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Prism — \(initialURL.lastPathComponent)"
        win.titleVisibility = .visible
        win.titlebarAppearsTransparent = true
        win.titlebarSeparatorStyle = .none
        win.collectionBehavior = [.fullScreenPrimary]
        win.tabbingMode = .preferred
        win.minSize = NSSize(width: 860, height: 520)

        super.init(window: win)
        win.delegate = self

        setupToolbar()
        setupLayout()
        applyTheme(theme, shouldRefreshPanes: false)

        activePane = leftPane
        leftPane.delegate = self
        sidebarVC.autoCollapseOtherBranches = theme.sidebarAutoCollapseOtherBranches
        sidebarVC.treeStyle = theme.sidebarTreeStyle
        sidebarVC.horizontalScrollEnabled = theme.sidebarHorizontalScrollEnabled
        sidebarVC.enableSmoothAnimations = theme.enableSmoothAnimations
        sidebarVC.showcasePrivacyMode = theme.showcasePrivacyMode
        sidebarVC.onSelectTreeStyle = { [weak self] style in
            guard let self else { return }
            let updated = ThemeConfig.update { $0.sidebarTreeStyle = style }
            self.applyTheme(updated)
        }
        sidebarVC.onSelectFolder = { [weak self] url in
            self?.hideMobileDevicePaneIfNeeded()
            self?.activePane?.navigate(to: url)
        }
        sidebarVC.onSelectColorTag = { [weak self] tagName in
            self?.hideMobileDevicePaneIfNeeded()
            self?.activePane?.navigateToGlobalColorTag(tagName)
        }
        sidebarVC.onSelectRating = { [weak self] minStars, label in
            self?.hideMobileDevicePaneIfNeeded()
            self?.activePane?.navigateToGlobalRating(minStars: minStars, label: label)
        }
        sidebarVC.onSelectRatingSet = { [weak self] stars in
            self?.hideMobileDevicePaneIfNeeded()
            self?.activePane?.navigateToGlobalRatingSet(stars)
        }
        sidebarVC.onPinFolderToFavorites = { [weak self] folderURL in
            self?.pinFolderURLToSidebar(folderURL)
        }
        sidebarVC.onSelectRecents = { [weak self] in
            self?.hideMobileDevicePaneIfNeeded()
            self?.activePane?.navigateToRecents()
        }
        sidebarVC.onSelectTrash = { [weak self] in
            self?.hideMobileDevicePaneIfNeeded()
            self?.activePane?.navigateToUnifiedTrash()
        }
        sidebarVC.onSelectMobileDevice = { [weak self] device in
            self?.showMobileDevicePane(for: device)
        }
        sidebarVC.onRemovePinnedPath = { [weak self] path in
            self?.removePinnedSidebarPath(path)
        }
        sidebarVC.onDidEjectVolume = { [weak self] volumeURL, displayName in
            guard let self else { return }
            self.statusLabel.stringValue = L("已安全推出「\(displayName)」", "Ejected \"\(displayName)\"")
            let volPath = volumeURL.standardizedFileURL.path
            let volPrefix = (volPath == "/") ? "/" : (volPath + "/")
            let home = FileManager.default.homeDirectoryForCurrentUser
            let leftPath = self.leftPane.currentURL.standardizedFileURL.path
            if leftPath == volPath || leftPath.hasPrefix(volPrefix) {
                self.leftPane.navigate(to: home, recordHistory: false)
            }
            if let rp = self.rightPane {
                let rightPath = rp.currentURL.standardizedFileURL.path
                if rightPath == volPath || rightPath.hasPrefix(volPrefix) {
                    rp.navigate(to: home, recordHistory: false)
                }
            }
        }
        sidebarVC.onDragHoverStatus = { [weak self] hint in
            guard let self else { return }
            if let hint {
                self.statusLabel.stringValue = hint
            } else {
                self.activePaneController().refreshStatusBarOnly()
            }
        }
        sidebarVC.onDropFiles = { [weak self] urls, destination, forceCopy in
            self?.performSidebarDrop(urls: urls, to: destination, forceCopy: forceCopy)
        }
        sidebarVC.onOpenFolderInNewTab = { [weak self] url in
            self?.onRequestNewTab?(self?.window, url)
        }
        sidebarVC.onShowInspectorForURL = { [weak self] url in
            guard let self else { return }
            self.pane(self.activePaneController(), didRequestInspectorFor: url)
        }
        sidebarVC.onOpenTerminalAtFolder = { [weak self] url in
            guard let self else { return }
            if !self.isTerminalOpen {
                self.setTerminalOpen(true, directory: url)
            } else {
                self.terminalVC.ensureStarted(at: url)
                self.terminalVC.syncDirectory(url)
                self.terminalVC.focusTerminal()
            }
        }
        sidebarVC.onRequestSelectedURLs = { [weak self] in
            guard let self else { return [] }
            return self.activePaneController().selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        }
        sidebarVC.onDidMutateDirectory = { [weak self] mutatedURL in
            self?.sidebarVC.refreshDirectory(at: mutatedURL)
            self?.leftPane.refresh()
            self?.rightPane?.refresh()
        }
        sidebarVC.onPinnedSectionsChanged = { [weak self] pinnedIDs in
            guard let self else { return }
            let updated = ThemeConfig.update { $0.pinnedSidebarSections = pinnedIDs }
            self.applyTheme(updated, shouldRefreshPanes: false)
            self.onThemeUpdated?(updated)
        }
        sidebarVC.onHideSectionKey = { [weak self] sectionKey in
            guard let self else { return }
            let updated = ThemeConfig.update { $0.sidebarVisibleItems.removeAll { $0 == sectionKey } }
            self.applyTheme(updated, shouldRefreshPanes: false)
            self.onThemeUpdated?(updated)
        }
        sidebarVC.onRequestOpenSidebarSettings = { [weak self] in
            self?.showSettingsCategory(3)
        }
        sidebarVC.onRequestConnectServer = { [weak self] in
            self?.showConnectServerSheet()
        }
        sidebarVC.onSelectServerBookmark = { [weak self] bookmark in
            self?.connectServerBookmark(bookmark)
        }
        gitVC.onGitMutated = { [weak self] in
            self?.leftPane.refresh()
            self?.rightPane?.refresh()
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRemoteTransferQueueChanged),
            name: RemoteTransferQueue.didChangeNotification,
            object: nil
        )

        memoryTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateMemoryBadge()
            }
        }
        updateMemoryBadge()

        transferObserverID = FileOperationQueue.shared.addProgressObserver { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.updateTransferHUD(progress)
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalWallpaperChanged),
            name: ThemeConfig.wallpaperDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalThemeChanged(_:)),
            name: ThemeConfig.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(advanceWallpaperSlideshowNext),
            name: Notification.Name("com.nickel9740.prism.wallpaperSlideshowNext"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalTaskProgress(_:)),
            name: StatusBarTaskItem.progressNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalTaskDismiss(_:)),
            name: StatusBarTaskItem.dismissNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePluginsDidChange),
            name: PluginManager.didChangeNotification,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleSystemAppearanceNotification),
            name: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil
        )
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                self?.handleSystemAppearanceDidChange()
            }
        }
        for existingItem in StatusBarTaskStore.shared.activeItems {
            statusTaskStrip.upsertTask(existingItem)
        }
        if theme.enableFeatureDiscoveryTips && !theme.hasCompletedIntroTour {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self, self.theme.enableFeatureDiscoveryTips, !self.theme.hasCompletedIntroTour, !IntroTourOverlayController.isActive else { return }
                self.presentIntroTour()
            }
        }
    }

    public func replayIntroTour() {
        window?.makeKeyAndOrderFront(nil)
        presentIntroTour()
    }

    private func presentIntroTour() {
        guard let win = window, !IntroTourOverlayController.isActive else { return }
        let anchors = IntroTourOverlayController.Anchors(
            sidebarView: sidebarVC.view,
            mainPaneView: activePaneController().view,
            previewAnchorView: activePaneController().previewPaneView
        )
        let tour = IntroTourOverlayController(
            window: win,
            currentTheme: theme,
            anchors: anchors,
            onPreviewPreset: { [weak self] preset in
                guard let self else { return }
                var previewTheme = self.theme
                previewTheme.preset = preset
                self.applyTheme(previewTheme, shouldRefreshPanes: false)
            }
        ) { [weak self] chosenPreset, chosenTakeover in
            guard let self else { return }
            self.introTourController = nil
            let previousTakeover = self.theme.useAsDefaultFileBrowser
            let updated = ThemeConfig.update {
                $0.hasCompletedIntroTour = true
                if let preset = chosenPreset {
                    $0.preset = preset
                }
                if let takeover = chosenTakeover {
                    $0.useAsDefaultFileBrowser = takeover
                    if takeover {
                        $0.restoreSystemViewerOnQuit = true
                    }
                }
            }
            if let takeover = chosenTakeover, takeover != previousTakeover {
                SystemIntegrationService.setAsDefaultFileBrowser(takeover)
            }
            self.applyTheme(updated)
            self.onThemeUpdated?(updated)
        }
        self.introTourController = tour
        tour.present()
    }

    deinit {
        appearanceObservation?.invalidate()
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func handleSystemAppearanceNotification() {
        DispatchQueue.main.async { [weak self] in
            self?.handleSystemAppearanceDidChange()
        }
    }

    private func handleSystemAppearanceDidChange() {
        let pal = theme.palette
        guard pal.followsSystemAppearance else { return }
        let effectiveIsDark = (window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            ?? NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])) == .darkAqua
        guard lastObservedSystemIsDark != effectiveIsDark else { return }
        lastObservedSystemIsDark = effectiveIsDark

        // 模仿原生 macOS 深浅色快速渐变过渡，同步刷新窗口实底、侧边栏与右侧预览栏的自定义图层颜色
        if let layer = window?.contentView?.layer {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.25
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(transition, forKey: "prismSystemAppearanceFade")
        }
        applyWallpaperBackdropOpacity(hasWallpaper: wallpaperView.image != nil, customOpacity: nil)
        sidebarVC.applyBackdrop(isDark: effectiveIsDark, isNativeSystem: pal.isNativeSystem, sidebarColor: pal.sidebarColor)
        leftPane.refreshSystemAppearance()
        rightPane?.refreshSystemAppearance()
    }

    @objc private func handleExternalTaskProgress(_ note: Notification) {
        guard let item = note.object as? StatusBarTaskItem else { return }
        statusTaskStrip.upsertTask(item)
    }

    @objc private func handleExternalTaskDismiss(_ note: Notification) {
        guard let taskID = note.object as? String else { return }
        statusTaskStrip.removeTask(id: taskID)
    }

    @objc private func handleExternalWallpaperChanged() {
        let latest = ThemeConfig.load()
        currentWallpaperDirectoryPath = nil
        currentWallpaperDirective = nil
        applyTheme(latest, shouldRefreshPanes: false)
    }

    @objc private func handleExternalThemeChanged(_ note: Notification) {
        let latest = (note.object as? ThemeConfig) ?? ThemeConfig.load()
        applyTheme(latest, shouldRefreshPanes: false)
    }

    @objc private func handleLanguageChanged() {
        refreshToolbarLocalization()
        iconZoomSlider.toolTip = L("图标与缩略图大小缩放（同时支持列表视图与网格视图）", "Icon & Thumbnail Zoom (List and Grid views)")
        memoryBadgeBtn.toolTip = L("点击立即主动释放 CPU + Metal GPU 内存缓存", "Click to purge CPU + Metal GPU memory caches now")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        ensureSidebarVisibilityConsistent()
        if theme.autoFillWindowOnLaunch && !hasAppliedLaunchAutoFill {
            hasAppliedLaunchAutoFill = true
            DispatchQueue.main.async { [weak self] in
                (self?.window as? PrismMainWindow)?.fillWindowIfNeeded()
            }
        }
    }

    public func collapseCurrentTreeBranch() {
        sidebarVC.collapseCurrentTreeBranch()
    }

    public func collapseAllTreeBranches() {
        sidebarVC.collapseAllTreeBranches()
    }

    /// 填充窗口到当前屏幕可见区域（类似 macOS Fill），再次触发恢复原尺寸；不会进入全屏空间
    @objc public func toggleFillWindow() {
        (window as? PrismMainWindow)?.toggleFillWindow()
    }

    public func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }

    public func windowWillEnterFullScreen(_ notification: Notification) {
        scheduleFullScreenToolbarTransparencySync()
    }

    public func windowDidEnterFullScreen(_ notification: Notification) {
        scheduleFullScreenToolbarTransparencySync()
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        window?.titlebarAppearsTransparent = true
        window?.titlebarSeparatorStyle = .none
    }

    public func windowDidResize(_ notification: Notification) {
        if window?.styleMask.contains(.fullScreen) == true {
            applyFullScreenToolbarTransparency()
        }
    }

    private func scheduleFullScreenToolbarTransparencySync() {
        applyFullScreenToolbarTransparency()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.applyFullScreenToolbarTransparency()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
            self?.applyFullScreenToolbarTransparency()
        }
    }

    /// 消除 macOS 原生全屏下 NSToolbarFullScreenWindow 自动生成的深色不透明底色，使全屏顶部工具栏与普通窗口保持一致的通透壁纸融合效果
    private func applyFullScreenToolbarTransparency() {
        guard let window, window.styleMask.contains(.fullScreen) else { return }
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none

        var candidates: [NSWindow] = []
        if let children = window.childWindows {
            candidates.append(contentsOf: children)
        }
        for w in NSApp.windows where !candidates.contains(where: { $0 === w }) {
            candidates.append(w)
        }

        for tbWin in candidates {
            let cls = String(describing: type(of: tbWin))
            guard cls.contains("ToolbarFullScreen") else { continue }
            guard tbWin.parent === window || tbWin.screen === window.screen else { continue }
            tbWin.isOpaque = false
            tbWin.backgroundColor = .clear
            tbWin.hasShadow = false
            if let root = tbWin.contentView?.superview ?? tbWin.contentView {
                clearOpaqueTitlebarBackdrops(in: root)
            }
        }
    }

    private func clearOpaqueTitlebarBackdrops(in view: NSView) {
        let cls = String(describing: type(of: view))
        // 不触碰工具栏按钮与内容视图本身
        if cls.contains("NSToolbarView") || cls.contains("ToolbarItemViewer") {
            return
        }
        if view is NSVisualEffectView
            || cls.contains("TitlebarBackground")
            || cls.contains("TitlebarDecoration")
            || cls.contains("TitlebarSeparator")
            || cls.contains("ToolbarBackground") {
            view.alphaValue = 0
            view.isHidden = true
            return
        }
        if cls.contains("Titlebar") || cls.contains("FullScreen") {
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.clear.cgColor
        }
        for sub in view.subviews {
            clearOpaqueTitlebarBackdrops(in: sub)
        }
    }

    /// 确保侧边栏视图可见性与 NSSplitView 宽度严格一致（修复关窗重开后侧边栏宽度归零的隐性折叠 Bug）
    private func ensureSidebarVisibilityConsistent() {
        let shouldShow = theme.showSidebar
        sidebarVC.view.isHidden = !shouldShow
        outerSplit.adjustSubviews()
        if shouldShow && (outerSplit.isSubviewCollapsed(sidebarVC.view) || sidebarVC.view.frame.width < 140) {
            outerSplit.setPosition(220, ofDividerAt: 0)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let wantShow = self.theme.showSidebar
            self.sidebarVC.view.isHidden = !wantShow
            self.outerSplit.adjustSubviews()
            if wantShow && (self.outerSplit.isSubviewCollapsed(self.sidebarVC.view) || self.sidebarVC.view.frame.width < 140) {
                self.outerSplit.setPosition(220, ofDividerAt: 0)
            }
        }
    }

    private func setupToolbar() {
        guard let window else { return }
        let toolbar = NSToolbar(identifier: "PrismMainToolbarV2")
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        toolbar.delegate = self
        window.toolbar = toolbar
        applyToolbarDisplayMode(theme.toolbarDisplayMode)
        syncAddonLauncherToolbarVisibility(show: theme.showAddonLauncherInToolbar)
        removeSupersededAddonToolbarItems()
    }

    private func removeSupersededAddonToolbarItems() {
        guard let toolbar = window?.toolbar else { return }
        for idx in stride(from: toolbar.items.count - 1, through: 0, by: -1) {
            let rawID = toolbar.items[idx].itemIdentifier.rawValue
            guard rawID.hasPrefix(Self.addonToolbarPrefix) else { continue }
            let pluginID = String(rawID.dropFirst(Self.addonToolbarPrefix.count))
            if PluginManager.supersededNativePluginIDs.contains(pluginID) {
                toolbar.removeItem(at: idx)
            }
        }
    }

    public func syncAddonLauncherToolbarVisibility(show: Bool) {
        guard let toolbar = window?.toolbar else { return }
        let launcherID = NSToolbarItem.Identifier("addonLauncher")
        let currentIndex = toolbar.items.firstIndex(where: { $0.itemIdentifier == launcherID })
        if show {
            if currentIndex == nil {
                let settingsIdx = toolbar.items.firstIndex(where: { $0.itemIdentifier.rawValue == "settings" })
                let insertIdx = settingsIdx ?? toolbar.items.count
                toolbar.insertItem(withItemIdentifier: launcherID, at: insertIdx)
            }
        } else if let idx = currentIndex {
            addonLauncherPopover?.performClose(nil)
            toolbar.removeItem(at: idx)
        }
    }

    @objc private func handlePluginsDidChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.removeSupersededAddonToolbarItems()
            self.addonLauncherPopoverVC?.reloadAddons()
            self.refreshToolbarLocalization()
        }
    }

    private func applyToolbarDisplayMode(_ mode: String) {
        guard let window, let toolbar = window.toolbar else { return }
        switch mode {
        case "iconOnly":
            toolbar.displayMode = .iconOnly
            window.toolbarStyle = .unified
        case "labelOnly":
            toolbar.displayMode = .labelOnly
            window.toolbarStyle = .expanded
        default:
            toolbar.displayMode = .iconAndLabel
            window.toolbarStyle = .expanded
        }
    }

    private func refreshToolbarLocalization() {
        guard let toolbar = window?.toolbar else { return }
        for item in toolbar.items {
            let rawID = item.itemIdentifier.rawValue
            if rawID.hasPrefix(Self.addonToolbarPrefix) {
                let pluginID = String(rawID.dropFirst(Self.addonToolbarPrefix.count))
                if let plugin = PluginManager.shared.plugin(id: pluginID, includeDisabled: true) {
                    let meta = Self.addonToolbarDisplayMeta(for: plugin)
                    item.label = meta.shortName
                    item.paletteLabel = meta.paletteTitle
                    item.toolTip = meta.tipText
                }
            } else if let meta = Self.toolbarItemMeta(for: rawID) {
                item.label = meta.label
                item.paletteLabel = meta.label
                item.toolTip = meta.tooltip
            }
        }
    }

    private func setupLayout() {
        guard let contentView = window?.contentView else { return }

        wallpaperView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(wallpaperView)

        glassView.translatesAutoresizingMaskIntoConstraints = false
        glassView.blendingMode = .behindWindow
        glassView.material = .hudWindow
        glassView.state = .active
        contentView.addSubview(glassView)

        themeBackdropView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(themeBackdropView)

        outerSplit.translatesAutoresizingMaskIntoConstraints = false
        outerSplit.isVertical = true
        outerSplit.dividerStyle = .thin
        outerSplit.delegate = self
        contentView.addSubview(outerSplit)

        sidebarVC.view.frame = NSRect(x: 0, y: 0, width: 220, height: 760)
        outerSplit.addArrangedSubview(sidebarVC.view)

        mainVerticalSplit.isVertical = false
        mainVerticalSplit.dividerStyle = .thin

        panesSplit.isVertical = true
        panesSplit.dividerStyle = .thin
        panesSplit.translatesAutoresizingMaskIntoConstraints = false
        panesSplit.addArrangedSubview(leftPane.view)
        panesHostContainer.addSubview(panesSplit)
        NSLayoutConstraint.activate([
            panesSplit.topAnchor.constraint(equalTo: panesHostContainer.topAnchor),
            panesSplit.bottomAnchor.constraint(equalTo: panesHostContainer.bottomAnchor),
            panesSplit.leadingAnchor.constraint(equalTo: panesHostContainer.leadingAnchor),
            panesSplit.trailingAnchor.constraint(equalTo: panesHostContainer.trailingAnchor)
        ])
        mainVerticalSplit.addArrangedSubview(panesHostContainer)
        outerSplit.addArrangedSubview(mainVerticalSplit)

        outerSplit.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        outerSplit.setHoldingPriority(.defaultLow, forSubviewAt: 1)

        statusBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(statusBar)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusBar.addSubview(statusLabel)

        statusTaskStrip.onTogglePauseTask = { [weak self] taskID in
            if taskID == "file-transfer" {
                self?.toggleTransferPause()
            } else if taskID.hasPrefix("remote-xfer-"),
                      let uuid = UUID(uuidString: String(taskID.dropFirst("remote-xfer-".count))) {
                if let snap = RemoteTransferQueue.shared.allSnapshots().first(where: { $0.id == uuid }) {
                    if snap.status == .paused {
                        RemoteTransferQueue.shared.resume(id: uuid)
                    } else {
                        RemoteTransferQueue.shared.pause(id: uuid)
                    }
                }
            }
        }
        statusTaskStrip.onCancelTask = { [weak self] taskID in
            if taskID == "file-transfer" {
                self?.cancelActiveTransfer()
            } else if taskID.hasPrefix("remote-xfer-"),
                      let uuid = UUID(uuidString: String(taskID.dropFirst("remote-xfer-".count))) {
                RemoteTransferQueue.shared.cancel(id: uuid)
            } else if taskID.hasPrefix("smart-classify-") {
                if let sheet = SmartClassifyBackgroundManager.shared.sheet(forTaskID: taskID) ?? self?.activeSmartClassifySheet {
                    sheet.cancelFromStatusBar()
                } else {
                    StatusBarTaskItem.dismiss(id: taskID)
                }
            } else if taskID.hasPrefix("extract-") {
                PaneViewController.cancelExtractionTask(id: taskID)
            } else if taskID.hasPrefix("addon-") {
                PluginManager.shared.cancelActiveTask(id: taskID)
            } else if taskID.hasPrefix("smart-dup-") || taskID.hasPrefix("disk-usage-") {
                if let sheet = DiskUsageSheet.activeSheet(forTaskID: taskID) {
                    sheet.cancelTaskFromStatusBar(taskID: taskID)
                } else {
                    StatusBarTaskItem.dismiss(id: taskID)
                }
            }
        }
        statusTaskStrip.onClickTask = { [weak self] taskID in
            guard let self else { return }
            if taskID.hasPrefix("smart-classify-"),
               let sheet = SmartClassifyBackgroundManager.shared.sheet(forTaskID: taskID) ?? self.activeSmartClassifySheet {
                self.activeSmartClassifySheet = sheet
                sheet.restoreFromStatusBar(fromAnchorRect: self.statusTaskStrip.screenRect(forTaskID: taskID))
            } else if (taskID.hasPrefix("smart-dup-") || taskID.hasPrefix("disk-usage-")),
                      let sheet = DiskUsageSheet.activeSheet(forTaskID: taskID) {
                sheet.focusFromStatusBar(taskID: taskID)
            }
        }
        statusBar.addSubview(statusTaskStrip)

        showcaseExitPillBtn.translatesAutoresizingMaskIntoConstraints = false
        showcaseExitPillBtn.bezelStyle = .recessed
        showcaseExitPillBtn.controlSize = .small
        showcaseExitPillBtn.font = .systemFont(ofSize: 11, weight: .semibold)
        showcaseExitPillBtn.image = NSImage(systemSymbolName: "eye.slash.fill", accessibilityDescription: L("退出展示模式", "Exit Showcase Mode"))?.withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        showcaseExitPillBtn.imagePosition = .imageLeading
        showcaseExitPillBtn.contentTintColor = .systemOrange
        showcaseExitPillBtn.title = L("展示模式 · 点击退出", "Showcase · Exit")
        showcaseExitPillBtn.toolTip = L("当前处于一键展示模式（仅隐藏显示，点击或按 ⌃⌥⌘P 立即恢复）", "Presentation Mode active (display-only; click or press ⌃⌥⌘P to exit)")
        showcaseExitPillBtn.target = self
        showcaseExitPillBtn.action = #selector(toggleShowcasePrivacyMode)
        showcaseExitPillBtn.isHidden = !theme.showcasePrivacyMode
        statusBar.addSubview(showcaseExitPillBtn)

        iconZoomSlider.translatesAutoresizingMaskIntoConstraints = false
        iconZoomSlider.controlSize = .mini
        iconZoomSlider.toolTip = L("图标与缩略图大小缩放（同时支持列表视图与网格视图）", "Icon & Thumbnail Zoom (List and Grid views)")
        iconZoomSlider.target = self
        iconZoomSlider.action = #selector(zoomSliderChanged)
        statusBar.addSubview(iconZoomSlider)

        memoryBadgeBtn.translatesAutoresizingMaskIntoConstraints = false
        memoryBadgeBtn.bezelStyle = .recessed
        memoryBadgeBtn.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        memoryBadgeBtn.toolTip = L("点击立即主动释放 CPU + Metal GPU 内存缓存", "Click to purge CPU + Metal GPU memory caches now")
        memoryBadgeBtn.target = self
        memoryBadgeBtn.action = #selector(purgeMemoryNow)
        statusBar.addSubview(memoryBadgeBtn)

        let sbHeight = statusBar.heightAnchor.constraint(equalToConstant: 26)
        statusBarHeightConstraint = sbHeight

        NSLayoutConstraint.activate([
            wallpaperView.topAnchor.constraint(equalTo: contentView.topAnchor),
            wallpaperView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            wallpaperView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            wallpaperView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            glassView.topAnchor.constraint(equalTo: contentView.topAnchor),
            glassView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            glassView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            themeBackdropView.topAnchor.constraint(equalTo: contentView.topAnchor),
            themeBackdropView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            themeBackdropView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            themeBackdropView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            outerSplit.topAnchor.constraint(equalTo: contentView.safeAreaLayoutGuide.topAnchor),
            outerSplit.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            outerSplit.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            outerSplit.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

            statusBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            sbHeight,

            statusLabel.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 12),
            statusLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusTaskStrip.leadingAnchor, constant: -10),

            statusTaskStrip.leadingAnchor.constraint(greaterThanOrEqualTo: statusLabel.trailingAnchor, constant: 10),
            statusTaskStrip.trailingAnchor.constraint(lessThanOrEqualTo: iconZoomSlider.leadingAnchor, constant: -10),
            statusTaskStrip.centerXAnchor.constraint(equalTo: statusBar.centerXAnchor),
            statusTaskStrip.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusTaskStrip.heightAnchor.constraint(equalToConstant: 20),

            showcaseExitPillBtn.trailingAnchor.constraint(equalTo: iconZoomSlider.leadingAnchor, constant: -8),
            showcaseExitPillBtn.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),

            iconZoomSlider.trailingAnchor.constraint(equalTo: memoryBadgeBtn.leadingAnchor, constant: -10),
            iconZoomSlider.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            iconZoomSlider.widthAnchor.constraint(equalToConstant: 88),

            memoryBadgeBtn.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -10),
            memoryBadgeBtn.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor)
        ])

        outerSplit.adjustSubviews()
        outerSplit.setPosition(220, ofDividerAt: 0)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.sidebarVC.view.isHidden else { return }
            self.outerSplit.setPosition(220, ofDividerAt: 0)
        }

    }

    private func updateTransferHUD(_ progress: TransferProgress?) {
        guard let progress, progress.totalItems > 0, !progress.isCancelled else {
            transferIsPaused = false
            if lastTransferTaskTotal > 0 {
                let finishedTitle = lastTransferTaskTitle.isEmpty ? L("文件传输", "File Transfer") : lastTransferTaskTitle
                let isCopy = finishedTitle.contains("复制") || finishedTitle.localizedCaseInsensitiveContains("copy")
                let isDel = finishedTitle.contains("删除") || finishedTitle.contains("废纸篓") || finishedTitle.localizedCaseInsensitiveContains("delete") || finishedTitle.localizedCaseInsensitiveContains("trash")
                let finishedKind = isCopy ? L("复制", "Copy") : (isDel ? L("删除", "Delete") : L("移动", "Move"))
                statusTaskStrip.upsertTask(StatusBarTaskItem(
                    id: "file-transfer",
                    kind: finishedKind,
                    title: finishedTitle,
                    detail: L("全部处理完成", "All items completed"),
                    completed: lastTransferTaskTotal,
                    total: lastTransferTaskTotal,
                    fraction: 1.0,
                    isFinished: true,
                    tone: .success
                ))
                lastTransferTaskTotal = 0
                lastTransferTaskTitle = ""
            }
            return
        }
        transferIsPaused = progress.isPaused

        lastTransferTaskTitle = progress.title
        lastTransferTaskTotal = progress.totalItems
        let isCopy = progress.title.contains("复制") || progress.title.localizedCaseInsensitiveContains("copy")
        let isDel = progress.title.contains("删除") || progress.title.contains("废纸篓") || progress.title.localizedCaseInsensitiveContains("delete") || progress.title.localizedCaseInsensitiveContains("trash")
        let kind = isCopy ? L("复制", "Copy") : (isDel ? L("删除", "Delete") : L("移动", "Move"))
        let tone: StatusBarTaskItem.Tone = isDel ? .warning : .accent
        statusTaskStrip.upsertTask(StatusBarTaskItem(
            id: "file-transfer",
            kind: kind,
            title: progress.isPaused ? L("已暂停 · \(progress.title)", "Paused · \(progress.title)") : progress.title,
            detail: progress.isPaused
                ? L("传输已暂停", "Transfer paused")
                : L("正在处理第 \(min(progress.completedItems + 1, progress.totalItems)) / \(progress.totalItems) 项", "Processing item \(min(progress.completedItems + 1, progress.totalItems)) / \(progress.totalItems)"),
            completed: progress.completedItems,
            total: progress.totalItems,
            isFinished: false,
            isPaused: progress.isPaused,
            canPause: true,
            canCancel: true,
            tone: tone
        ))
    }

    @objc private func toggleTransferPause() {
        if transferIsPaused {
            FileOperationQueue.shared.resume()
        } else {
            FileOperationQueue.shared.pause()
        }
    }

    @objc private func cancelActiveTransfer() {
        FileOperationQueue.shared.cancelCurrent()
    }

    public func applyTheme(_ newTheme: ThemeConfig, shouldRefreshPanes: Bool = true) {
        let prevShowAddonLauncher = self.theme.showAddonLauncherInToolbar
        let prevShowcaseMode = self.theme.showcasePrivacyMode
        self.theme = newTheme
        LocalizationManager.shared.setLanguage(newTheme.appLanguage)
        PrismSoundService.shared.isEnabled = newTheme.enableSoundEffects
        applyToolbarDisplayMode(newTheme.toolbarDisplayMode)
        if prevShowAddonLauncher != newTheme.showAddonLauncherInToolbar {
            syncAddonLauncherToolbarVisibility(show: newTheme.showAddonLauncherInToolbar)
        }
        sidebarVC.showcasePrivacyMode = newTheme.showcasePrivacyMode
        showcaseExitPillBtn.title = L("展示模式 · 点击退出", "Showcase · Exit")
        showcaseExitPillBtn.isHidden = !newTheme.showcasePrivacyMode
        if let tbItems = window?.toolbar?.items {
            for tbItem in tbItems where tbItem.itemIdentifier.rawValue == "showcaseMode" {
                let sym = newTheme.showcasePrivacyMode ? "eye.slash.circle.fill" : "eye.slash.circle"
                tbItem.image = NSImage(systemSymbolName: sym, accessibilityDescription: tbItem.label)
            }
        }
        if prevShowcaseMode != newTheme.showcasePrivacyMode {
            window?.title = newTheme.showcasePrivacyMode ? "Prism" : "Prism — \(activePaneController().currentURL.lastPathComponent)"
        }
        refreshToolbarLocalization()
        PerformanceEngine.shared.configure(profile: newTheme.performanceProfile, enableMetalGPU: newTheme.enableMetalGPU)

        // 同步缩略图预览类别开关、混合高效缓存策略、统一画质与预加载模式
        let policy = ThumbnailCacheDB.PreviewPolicy(
            mode: newTheme.thumbnailCacheMode,
            quality: newTheme.thumbnailQuality,
            preloadMode: newTheme.thumbnailPreloadMode,
            previewImages: newTheme.previewImages,
            previewVideos: newTheme.previewVideos,
            previewPDFAndDocs: newTheme.previewPDFAndDocs,
            previewTextAndCode: newTheme.previewTextAndCode,
            previewArchives: newTheme.previewArchives,
            archiveIconThumbnailCount: newTheme.archiveIconThumbnailCount,
            deepPreviewFolderPaths: Set(newTheme.deepPreviewFolderPaths)
        )
        let customFile = newTheme.customThumbnailCacheFile ?? newTheme.customThumbnailCacheDir.map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("PrismCache.sqlite").path
        }
        ThumbnailCacheDB.shared.configurePreviewPolicy(policy, customCacheFilePath: customFile)

        let pal = newTheme.palette
        if pal.followsSystemAppearance {
            window?.appearance = nil
            glassView.material = .windowBackground
        } else if pal.isNativeSystem {
            window?.appearance = NSAppearance(named: pal.isDark ? .darkAqua : .aqua)
            glassView.material = .windowBackground
        } else if pal.isDark {
            window?.appearance = NSAppearance(named: .darkAqua)
            glassView.material = .hudWindow
        } else {
            window?.appearance = NSAppearance(named: .aqua)
            glassView.material = .underWindowBackground
        }

        wallpaperView.fillMode = newTheme.wallpaperFillMode
        wallpaperView.zoom = CGFloat(newTheme.wallpaperZoom)
        wallpaperView.focusX = CGFloat(newTheme.wallpaperFocusX)
        wallpaperView.focusY = CGFloat(newTheme.wallpaperFocusY)
        let initialDir = activePane?.currentURL ?? leftPane.currentURL
        currentWallpaperDirectoryPath = nil
        currentWallpaperDirective = nil
        refreshDynamicWallpaper(for: initialDir, animated: false, forceReload: true)
        applyWallpaperBackdropOpacity(hasWallpaper: wallpaperView.image != nil, customOpacity: nil)

        // 真彩色主题渐变层与顶部强调色细线，让每个主题 presets 都有鲜明且高级的视觉辨识度
        let hasWallpaper = (wallpaperView.image != nil)
        let effectiveTintAlpha = hasWallpaper ? min(pal.tintAlpha, 0.45) : pal.tintAlpha
        themeBackdropView.apply(palette: pal, effectiveAlpha: effectiveTintAlpha)

        let effectiveIsDark: Bool = {
            if pal.followsSystemAppearance {
                return (window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) ?? NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])) == .darkAqua
            }
            return pal.isDark
        }()
        lastObservedSystemIsDark = effectiveIsDark
        sidebarVC.applyBackdrop(isDark: effectiveIsDark, isNativeSystem: pal.isNativeSystem, sidebarColor: pal.sidebarColor)
        outerSplit.showsDividerLine = newTheme.showSplitDividers
        mainVerticalSplit.showsDividerLine = newTheme.showSplitDividers
        panesSplit.showsDividerLine = newTheme.showSplitDividers

        sidebarVC.autoCollapseOtherBranches = newTheme.sidebarAutoCollapseOtherBranches
        sidebarVC.treeStyle = newTheme.sidebarTreeStyle
        sidebarVC.horizontalScrollEnabled = newTheme.sidebarHorizontalScrollEnabled
        sidebarVC.enableSmoothAnimations = newTheme.enableSmoothAnimations
        sidebarVC.applySidebarConfig(
            visibleItems: newTheme.sidebarVisibleItems,
            pinnedPaths: newTheme.pinnedSidebarPaths,
            pinnedSections: newTheme.pinnedSidebarSections,
            pathPrivacyMode: newTheme.pathPrivacyMode
        )
        ensureSidebarVisibilityConsistent()
        statusBar.isHidden = !newTheme.showBottomStatusBar
        statusBarHeightConstraint?.constant = newTheme.showBottomStatusBar ? 26 : 0

        let norm: Double
        if activePaneController().viewMode == .list {
            norm = (newTheme.listIconSize - 16.0) / (64.0 - 16.0)
        } else {
            norm = (newTheme.gridIconSize - 76.0) / (200.0 - 76.0)
        }
        iconZoomSlider.doubleValue = max(0, min(1, norm))

        leftPane.applyTheme(newTheme, shouldRefresh: shouldRefreshPanes)
        rightPane?.applyTheme(newTheme, shouldRefresh: shouldRefreshPanes)
    }

    public func currentDirectory() -> URL {
        activePane?.currentURL ?? leftPane.currentURL
    }

    public func activePaneController() -> PaneViewController {
        activePane ?? leftPane
    }

    private func otherPaneController(from pane: PaneViewController) -> PaneViewController? {
        guard let right = rightPane else { return nil }
        return pane === leftPane ? right : leftPane
    }

    // MARK: - Window Actions
    @objc private func zoomSliderChanged() {
        let t = max(0.0, min(1.0, iconZoomSlider.doubleValue))
        // 同时映射网格图标大小 (76~200px) 与列表图标/缩略图大小 (16~64px)
        let gridSize = CGFloat(76.0 + t * (200.0 - 76.0))
        let listSize = CGFloat(16.0 + t * (64.0 - 16.0))
        theme.gridIconSize = Double(gridSize)
        theme.listIconSize = Double(listSize)

        zoomSaveWorkItem?.cancel()
        let savedGridSize = gridSize
        let savedListSize = listSize
        let work = DispatchWorkItem { [weak self] in
            let updated = ThemeConfig.update {
                $0.gridIconSize = savedGridSize
                $0.listIconSize = savedListSize
            }
            self?.theme = updated
        }
        zoomSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)

        let pane = activePaneController()
        if pane.viewMode == .list {
            leftPane.setListIconSize(listSize)
            rightPane?.setListIconSize(listSize)
        } else {
            leftPane.setGridIconSize(gridSize)
            rightPane?.setGridIconSize(gridSize)
        }
    }

    @objc public func openNewTabInWindow() {
        onRequestNewTab?(window, currentDirectory())
    }

    @objc public func toggleSidebar() {
        let currentlyVisible = !sidebarVC.view.isHidden
            && !outerSplit.isSubviewCollapsed(sidebarVC.view)
            && sidebarVC.view.frame.width >= 40
        let nextShowSidebar = !currentlyVisible
        theme = ThemeConfig.update { $0.showSidebar = nextShowSidebar }
        applyTheme(theme, shouldRefreshPanes: false)
    }

    @objc public func togglePreviewPane() {
        let currentlyVisible = activePaneController().isPreviewPaneVisible
        let nextShowPreview = !currentlyVisible
        theme = ThemeConfig.update { $0.showPreviewPane = nextShowPreview }
        leftPane.setPreviewPaneVisible(nextShowPreview)
        rightPane?.setPreviewPaneVisible(nextShowPreview)
        if nextShowPreview {
            FeatureDiscoveryManager.shared.showIfNeeded(.rightPreviewPane, relativeTo: activePaneController().view, preferredEdge: .maxX)
        }
    }

    @objc public func toggleDualPane() {
        if let right = rightPane {
            right.cleanupArchiveBrowseSession()
            right.view.removeFromSuperview()
            rightPane = nil
            activePane = leftPane
        } else {
            let right = PaneViewController(initialURL: leftPane.currentURL, theme: theme)
            right.delegate = self
            rightPane = right
            panesSplit.addArrangedSubview(right.view)
            panesSplit.setPosition(panesSplit.bounds.width / 2.0, ofDividerAt: 0)
        }
    }

    private func setTerminalOpen(_ open: Bool, directory: URL? = nil) {
        guard open != isTerminalOpen else { return }
        isTerminalOpen = open
        let termView = terminalVC.view
        if open {
            termView.isHidden = false
            if !mainVerticalSplit.arrangedSubviews.contains(termView) {
                mainVerticalSplit.addArrangedSubview(termView)
            }
            mainVerticalSplit.adjustSubviews()
            mainVerticalSplit.setPosition(max(200, mainVerticalSplit.bounds.height - 240), ofDividerAt: 0)
            let targetDir = directory ?? currentDirectory()
            terminalVC.ensureStarted(at: targetDir)
            terminalVC.syncDirectory(targetDir)
            terminalVC.focusTerminal()
        } else {
            if mainVerticalSplit.arrangedSubviews.contains(termView) {
                mainVerticalSplit.removeArrangedSubview(termView)
            }
            termView.removeFromSuperview()
            mainVerticalSplit.adjustSubviews()
            mainVerticalSplit.layoutSubtreeIfNeeded()
            mainVerticalSplit.needsDisplay = true
        }
    }

    @objc public func toggleTerminal() {
        setTerminalOpen(!isTerminalOpen)
    }

    @objc public func shareSelectedFromToolbar(_ sender: Any?) {
        guard let pane = activePane else { return }
        let selURLs = pane.selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        let urls = selURLs.isEmpty ? [pane.currentURL] : selURLs
        let anchorView = pane.view
        let anchorRect = NSRect(x: anchorView.bounds.midX - 10, y: anchorView.bounds.maxY - 36, width: 20, height: 20)
        SystemIntegrationService.showNativeSharePicker(items: urls, relativeTo: anchorRect, of: anchorView)
    }

    @objc public func toggleGitPanel() {
        let willShow = !isGitPanelOpen
        isGitPanelOpen = willShow
        let gitView = gitVC.view

        if !sidebarVC.view.isHidden && sidebarVC.view.frame.width >= 140 {
            savedSidebarWidthBeforeGit = sidebarVC.view.frame.width
        }

        if willShow {
            if theme.autoCollapseSidebarOnGitOpen {
                sidebarVC.view.isHidden = true
            }
            gitView.isHidden = false
            if !outerSplit.arrangedSubviews.contains(gitView) {
                outerSplit.addArrangedSubview(gitView)
                outerSplit.setHoldingPriority(.defaultHigh, forSubviewAt: outerSplit.arrangedSubviews.count - 1)
            }
            outerSplit.adjustSubviews()
            let totalW = outerSplit.bounds.width
            let gitW: CGFloat = 340
            let sidebarW: CGFloat = sidebarVC.view.isHidden ? 0 : savedSidebarWidthBeforeGit
            if !sidebarVC.view.isHidden {
                outerSplit.setPosition(sidebarW, ofDividerAt: 0)
            }
            let gitDividerIdx = max(0, outerSplit.arrangedSubviews.count - 2)
            outerSplit.setPosition(max(sidebarW + 360, totalW - gitW), ofDividerAt: gitDividerIdx)
            outerSplit.layoutSubtreeIfNeeded()
            outerSplit.needsDisplay = true
            gitVC.updateDirectory(currentDirectory())
            gitVC.setPanelVisible(true)
        } else {
            gitVC.setPanelVisible(false)
            if outerSplit.arrangedSubviews.contains(gitView) {
                outerSplit.removeArrangedSubview(gitView)
            }
            gitView.removeFromSuperview()
            if theme.showSidebar && theme.autoCollapseSidebarOnGitOpen {
                sidebarVC.view.isHidden = false
            }
            let restoreSidebarW = savedSidebarWidthBeforeGit
            let relayoutOuterSplit: @MainActor @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                self.outerSplit.adjustSubviews()
                if !self.sidebarVC.view.isHidden {
                    self.outerSplit.setPosition(max(160, restoreSidebarW), ofDividerAt: 0)
                }
                self.outerSplit.layoutSubtreeIfNeeded()
                self.mainVerticalSplit.adjustSubviews()
                self.mainVerticalSplit.layoutSubtreeIfNeeded()
                self.panesSplit.adjustSubviews()
                self.panesSplit.layoutSubtreeIfNeeded()
                self.outerSplit.needsDisplay = true
                self.window?.contentView?.layoutSubtreeIfNeeded()
            }
            relayoutOuterSplit()
            DispatchQueue.main.async(execute: relayoutOuterSplit)
        }
    }

    @objc public func showCommandPalette() {
        if commandPalette == nil {
            let palette = CommandPaletteWindow(
                rootURL: currentDirectory(),
                onOpenURL: { [weak self] url in
                    guard let self else { return }
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                        self.window?.makeKeyAndOrderFront(nil)
                        self.activePaneController().navigate(to: url)
                    } else {
                        self.window?.makeKeyAndOrderFront(nil)
                        self.activePaneController().reveal(urls: [url], in: url.deletingLastPathComponent())
                    }
                },
                onRevealURL: { [weak self] url in
                    self?.window?.makeKeyAndOrderFront(nil)
                    self?.activePaneController().reveal(urls: [url], in: url.deletingLastPathComponent())
                }
            )
            commandPalette = palette
        } else {
            commandPalette?.reindex(root: currentDirectory())
        }
        commandPalette?.applyDefaultScope(theme.defaultSearchScope)
        commandPalette?.showAndFocus()
        FeatureDiscoveryManager.shared.showIfNeeded(.commandPaletteSearch, relativeTo: activePaneController().view, preferredEdge: .maxY)
    }

    @objc public func showClipboardHistory() {
        ClipboardPopover.shared.toggleAtCursor()
        FeatureDiscoveryManager.shared.showIfNeeded(.clipboardHistory, relativeTo: activePaneController().view, preferredEdge: .maxY)
    }

    @objc public func showDiskUsageAndDuplicates() {
        let sheet = DiskUsageSheet(rootURL: currentDirectory())
        sheet.onRevealInPrism = { [weak self] url in
            guard let self else { return }
            self.hideMobileDevicePaneIfNeeded()
            self.window?.makeKeyAndOrderFront(nil)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                self.activePaneController().navigate(to: url)
            } else {
                self.activePaneController().reveal(urls: [url], in: url.deletingLastPathComponent())
            }
        }
        activeDiskUsageSheets.append(sheet)
        sheet.onWindowClosed = { [weak self] closed in
            self?.activeDiskUsageSheets.removeAll { $0 === closed }
        }
        sheet.window?.center()
        sheet.showWindow(nil)
    }

    @objc public func showSmartVisualClassify() {
        let dir = currentDirectory()
        if let existing = SmartClassifyBackgroundManager.shared.existingSheet(forDirectory: dir)
            ?? (activeSmartClassifySheet.flatMap { ($0.isRunningTask || $0.isTuckedInStatusBar || $0.lastCompletedStatusTaskID != nil) ? $0 : nil }) {
            existing.statusBarAnchorRectProvider = { [weak self] taskID in
                self?.statusTaskStrip.screenRect(forTaskID: taskID)
            }
            existing.onTuckedToStatusBar = { [weak self] taskID in
                self?.statusTaskStrip.pulseTask(id: taskID)
                self?.statusLabel.stringValue = existing.isRunningTask
                    ? L("视觉分类已在后台继续运行 — 单击或双击底部状态栏进度条可随时弹出窗口", "Visual Sort running in background — click status bar pill to reopen")
                    : L("视觉分类已完成 — 单击底部绿色进度条可随时查看结果", "Visual Sort completed — click the green status pill to view results")
            }
            activeSmartClassifySheet = existing
            let anchorID = existing.activeStatusTaskID ?? existing.lastCompletedStatusTaskID
            let anchor = anchorID.flatMap { statusTaskStrip.screenRect(forTaskID: $0) }
            existing.restoreFromStatusBar(fromAnchorRect: anchor)
            return
        }
        let sheet = SmartClassifySheet(targetDirectory: dir) { [weak self] in
            self?.leftPane.refresh()
            self?.rightPane?.refresh()
        }
        sheet.statusBarAnchorRectProvider = { [weak self] taskID in
            self?.statusTaskStrip.screenRect(forTaskID: taskID)
        }
        sheet.onTuckedToStatusBar = { [weak self, weak sheet] taskID in
            self?.statusTaskStrip.pulseTask(id: taskID)
            self?.statusLabel.stringValue = (sheet?.isRunningTask == true)
                ? L("视觉分类已在后台继续运行 — 单击或双击底部状态栏进度条可随时弹出窗口", "Visual Sort running in background — click status bar pill to reopen")
                : L("视觉分类已完成 — 单击底部绿色进度条可随时查看结果", "Visual Sort completed — click the green status pill to view results")
        }
        sheet.onClosedCompletely = { [weak self, weak sheet] in
            if self?.activeSmartClassifySheet === sheet {
                self?.activeSmartClassifySheet = nil
            }
        }
        activeSmartClassifySheet = sheet
        activeSheetWC = sheet
        sheet.window?.center()
        sheet.showWindow(nil)
    }

    @objc public func showJunkCleaner(initialTab: Int = 0, preselectedAppURL: URL? = nil) {
        let sheet = JunkCleanerSheet(currentDirectory: currentDirectory(), initialTab: initialTab, preselectedAppURL: preselectedAppURL) { [weak self] in
            self?.leftPane.refresh()
            self?.rightPane?.refresh()
        }
        activeSheetWC = sheet
        sheet.window?.center()
        sheet.showWindow(nil)
    }

    public func showAppUninstaller(preselectedAppURL: URL? = nil) {
        showJunkCleaner(initialTab: 2, preselectedAppURL: preselectedAppURL)
    }

    @objc public func showUltraInspector() {
        let pane = activePaneController()
        guard pane.currentRemoteContext == nil else {
            NSSound.beep()
            return
        }
        let selectedLocal = pane.selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        if selectedLocal.count > 1 {
            openSummaryInspector(for: selectedLocal)
            return
        }
        let target = selectedLocal.first ?? pane.currentURL
        openInspector(for: target)
    }

    @objc public func showSummaryInspector() {
        let pane = activePaneController()
        guard pane.currentRemoteContext == nil else {
            NSSound.beep()
            return
        }
        let selectedLocal = pane.selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        let targets = selectedLocal.isEmpty ? [pane.currentURL] : selectedLocal
        openSummaryInspector(for: targets)
    }

    public func openSummaryInspector(for urls: [URL]) {
        guard !urls.isEmpty else { return }
        let wc = PrismSummaryInspectorWindowController(urls: urls) { [weak self] in
            self?.leftPane.refresh()
            self?.rightPane?.refresh()
        }
        activeSheetWC = wc
        wc.window?.center()
        wc.showWindow(nil)
    }

    public func openInspector(for url: URL) {
        let wc = UltraInspectorWindowController(fileURL: url, useFFprobe: theme.enableFFprobeDeepInspector) { [weak self] in
            self?.leftPane.refresh()
            self?.rightPane?.refresh()
        }
        activeSheetWC = wc
        wc.window?.center()
        wc.showWindow(nil)
    }

    @objc public func printSelectedOrCurrentDirectory() {
        activePaneController().printSelectedOrCurrentDirectory()
    }

    @objc public func toggleLockForSelected() {
        activePaneController().toggleLockForSelected()
    }

    @objc public func invertSelection() {
        activePaneController().invertSelection()
    }

    @objc public func openSelectedInNewTab() {
        activePaneController().openSelectedInNewTab()
    }

    @objc public func showDropShelf() {
        if dropShelf == nil {
            let shelf = DropShelfPanel()
            shelf.destinationProvider = { [weak self] in self?.currentDirectory() ?? FileManager.default.homeDirectoryForCurrentUser }
            shelf.onTransferred = { [weak self] in
                self?.leftPane.refresh()
                self?.rightPane?.refresh()
            }
            dropShelf = shelf
        }
        dropShelf?.showWindow(nil)
    }

    @objc public func showDeviceManager(initialTab: Int = 0) {
        let preferredKind: MobileDeviceKind? = (initialTab >= 2) ? .android : .iOS
        let devices = MobileDevicePresenceMonitor.shared.connectedDevices()
        let matched = devices.first { $0.kind == preferredKind } ?? devices.first
        showMobileDevicePane(for: matched, initialTab: initialTab)
    }

    public func showMobileDevicePane(for device: DetectedMobileDevice?, initialTab: Int? = nil) {
        let vc: MobileDevicePaneViewController
        if let existing = mobileDevicePane {
            vc = existing
        } else {
            vc = MobileDevicePaneViewController()
            vc.onRequestClose = { [weak self] in
                self?.hideMobileDevicePaneIfNeeded()
            }
            vc.onOpenLocalDirectory = { [weak self] dirURL in
                self?.hideMobileDevicePaneIfNeeded()
                self?.activePaneController().navigate(to: dirURL)
                self?.window?.makeKeyAndOrderFront(nil)
            }
            vc.onStatusUpdate = { [weak self] msg in
                self?.statusLabel.stringValue = msg
            }
            vc.view.translatesAutoresizingMaskIntoConstraints = false
            panesHostContainer.addSubview(vc.view)
            NSLayoutConstraint.activate([
                vc.view.topAnchor.constraint(equalTo: panesHostContainer.topAnchor),
                vc.view.bottomAnchor.constraint(equalTo: panesHostContainer.bottomAnchor),
                vc.view.leadingAnchor.constraint(equalTo: panesHostContainer.leadingAnchor),
                vc.view.trailingAnchor.constraint(equalTo: panesHostContainer.trailingAnchor)
            ])
            mobileDevicePane = vc
        }
        panesSplit.isHidden = true
        vc.view.isHidden = false
        vc.activate(device: device, initialTab: initialTab)
        window?.title = theme.showcasePrivacyMode ? "Prism" : "Prism — \(device?.name ?? L("移动设备", "Mobile Device"))"
    }

    public func hideMobileDevicePaneIfNeeded() {
        guard let vc = mobileDevicePane else { return }
        vc.deactivate()
        vc.view.removeFromSuperview()
        mobileDevicePane = nil
        panesSplit.isHidden = false
        window?.title = theme.showcasePrivacyMode ? "Prism" : "Prism — \(activePaneController().currentURL.lastPathComponent)"
        activePaneController().refreshStatusBarOnly()
    }

    @objc private func showDeviceManagerFromToolbar() {
        showDeviceManager(initialTab: 0)
    }

    @objc public func showAIAssistant() {
        PrismBuiltInAIAddonInstaller.ensureUpToDateIfInstalled()
        AIAssistantWindowController.showOrOpen(
            currentDirectory: currentDirectory(),
            onOpenAddonSettings: { [weak self] in
                self?.showAddonCenter()
            },
            onMutatedDirectory: { [weak self] in
                self?.leftPane.refresh()
                self?.rightPane?.refresh()
            },
            onRevealDirectory: { [weak self] dirURL in
                guard let self else { return }
                self.hideMobileDevicePaneIfNeeded()
                self.activePaneController().navigate(to: dirURL)
                self.window?.makeKeyAndOrderFront(nil)
            },
            onRequestMainWindowDirectory: { [weak self] in
                self?.currentDirectory()
            }
        )
    }

    @objc public func showAddonCenter() {
        showSettingsCategory(11)
    }

    @objc public func showSettings() {
        showSettingsCategory(0)
    }

    public func showSettingsCategory(_ initialCategoryIndex: Int, searchQuery: String? = nil) {
        let wc = SettingsWindowController(theme: theme, keybindings: keybindings, initialCategoryIndex: initialCategoryIndex) { [weak self] updated in
            self?.applyTheme(updated)
            self?.onThemeUpdated?(updated)
        }
        wc.onOpenDeviceManager = { [weak self] tab in
            self?.showDeviceManager(initialTab: tab)
        }
        wc.onOpenAIAssistant = { [weak self] in
            self?.showAIAssistant()
        }
        wc.onOpenSmartVisualClassify = { [weak self] in
            self?.showSmartVisualClassify()
        }
        wc.onOpenConnectServer = { [weak self] in
            self?.showConnectServerSheet()
        }
        wc.onReplayIntroTour = { [weak self, weak wc] in
            wc?.close()
            self?.replayIntroTour()
        }
        settingsWC = wc
        wc.window?.center()
        wc.showWindow(nil)
        if let query = searchQuery, !query.isEmpty {
            wc.focusSearchQuery(query)
        }
    }

    @objc public func purgeMemoryNow() {
        commandPalette?.purgeIndex()
        let snap = MemoryManager.shared.purgeMemory(aggressive: true)
        memoryBadgeBtn.title = "RAM: \(snap.formattedString)"
        statusLabel.stringValue = L("已主动释放 CPU + Metal GPU 内存缓存 → 当前物理占用 \(snap.formattedString)", "Purged CPU + Metal GPU caches → RAM: \(snap.formattedString)")
    }

    private final class PrismClickThroughToastHUD: NSVisualEffectView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @objc public func performUndo() {
        do {
            if let title = try FileOperationQueue.shared.performUndo() {
                let message = L("已撤销：\(title)", "Undid: \(title)")
                statusLabel.stringValue = message
                showOperationToast(message, symbolName: "arrow.uturn.backward.circle.fill")
                leftPane.refresh()
                rightPane?.refresh()
            } else {
                NSSound.beep()
                showOperationToast(L("没有可撤销的操作", "Nothing to Undo"), symbolName: "arrow.uturn.backward.circle")
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc public func performRedo() {
        do {
            if let title = try FileOperationQueue.shared.performRedo() {
                let message = L("已重做：\(title)", "Redid: \(title)")
                statusLabel.stringValue = message
                showOperationToast(message, symbolName: "arrow.uturn.forward.circle.fill")
                leftPane.refresh()
                rightPane?.refresh()
            } else {
                NSSound.beep()
                showOperationToast(L("没有可重做的操作", "Nothing to Redo"), symbolName: "arrow.uturn.forward.circle")
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// 显示点击穿透的轻量操作提示气泡（不拦截鼠标/触控板手势），2.4 秒后自动淡出
    public func showOperationToast(_ text: String, symbolName: String) {
        guard let contentView = window?.contentView else { return }
        let hud: NSVisualEffectView
        let iconView: NSImageView
        let label: NSTextField
        if let existing = operationToastHUD, let existingIcon = operationToastIcon, let existingLabel = operationToastLabel {
            hud = existing
            iconView = existingIcon
            label = existingLabel
        } else {
            let created = PrismClickThroughToastHUD()
            created.material = .hudWindow
            created.blendingMode = .withinWindow
            created.state = .active
            created.wantsLayer = true
            created.layer?.cornerRadius = 15
            created.layer?.masksToBounds = true
            created.layer?.borderWidth = 0.75
            created.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
            created.translatesAutoresizingMaskIntoConstraints = false
            created.alphaValue = 0
            created.isHidden = true

            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
            iv.contentTintColor = .controlAccentColor

            let lbl = NSTextField(labelWithString: "")
            lbl.font = .systemFont(ofSize: 12.5, weight: .medium)
            lbl.textColor = .labelColor
            lbl.lineBreakMode = .byTruncatingMiddle
            lbl.translatesAutoresizingMaskIntoConstraints = false
            lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let stack = NSStackView(views: [iv, lbl])
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 7
            stack.translatesAutoresizingMaskIntoConstraints = false
            created.addSubview(stack)
            contentView.addSubview(created)

            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: created.leadingAnchor, constant: 13),
                stack.trailingAnchor.constraint(equalTo: created.trailingAnchor, constant: -14),
                stack.topAnchor.constraint(equalTo: created.topAnchor, constant: 7),
                stack.bottomAnchor.constraint(equalTo: created.bottomAnchor, constant: -7),
                created.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                created.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -46),
                created.widthAnchor.constraint(lessThanOrEqualToConstant: 520)
            ])

            operationToastHUD = created
            operationToastIcon = iv
            operationToastLabel = lbl
            hud = created
            iconView = iv
            label = lbl
        }

        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        label.stringValue = text
        operationToastHideWorkItem?.cancel()
        hud.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            hud.animator().alphaValue = 1.0
        }
        let hideItem = DispatchWorkItem { [weak self, weak hud] in
            guard let self, let hud else { return }
            NSAnimationContext.runAnimationGroup({
                ctx in
                ctx.duration = 0.28
                hud.animator().alphaValue = 0.0
            }, completionHandler: { [weak hud] in
                Task { @MainActor in
                    if hud?.alphaValue == 0 {
                        hud?.isHidden = true
                    }
                }
            })
            self.operationToastHideWorkItem = nil
        }
        operationToastHideWorkItem = hideItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: hideItem)
    }

    /// 将所选文件夹（或当前目录）固定添加到侧边栏常用收藏（⌃⌘T）
    public func pinSelectedOrCurrentFolderToSidebar() {
        let pane = activePaneController()
        let targetDir: URL
        if let selDir = pane.selectedFileItems().first(where: { $0.isDirectory && !$0.isPackage && $0.archivePath == nil }) {
            targetDir = selDir.url.standardizedFileURL
        } else {
            targetDir = pane.currentURL.standardizedFileURL
        }
        pinFolderURLToSidebar(targetDir)
    }

    public func pinFolderURLToSidebar(_ folderURL: URL) {
        let targetDir = folderURL.standardizedFileURL
        let stdPath = targetDir.path
        let updated = ThemeConfig.load()
        if !updated.pinnedSidebarPaths.contains(where: { ($0 as NSString).standardizingPath == stdPath }) {
            let latest = ThemeConfig.update {
                if !$0.pinnedSidebarPaths.contains(where: { ($0 as NSString).standardizingPath == stdPath }) {
                    $0.pinnedSidebarPaths.append(stdPath)
                }
            }
            applyTheme(latest, shouldRefreshPanes: false)
            onThemeUpdated?(latest)
            statusLabel.stringValue = L("已添加到侧边栏：「\(targetDir.lastPathComponent)」", "Pinned to Sidebar: \"\(targetDir.lastPathComponent)\"")
        } else {
            statusLabel.stringValue = L("「\(targetDir.lastPathComponent)」已在侧边栏常用收藏中", "\"\(targetDir.lastPathComponent)\" is already pinned to Favorites")
        }
    }

    public func removePinnedSidebarPath(_ path: String) {
        let std = (path as NSString).standardizingPath
        let updated = ThemeConfig.update {
            $0.pinnedSidebarPaths.removeAll { ($0 as NSString).standardizingPath == std }
        }
        applyTheme(updated, shouldRefreshPanes: false)
        onThemeUpdated?(updated)
        statusLabel.stringValue = L("已从侧边栏移除：「\(URL(fileURLWithPath: std).lastPathComponent)」", "Removed from Sidebar: \"\(URL(fileURLWithPath: std).lastPathComponent)\"")
    }

    public func emptyTrashWithConfirmation() {
        guard !isEmptyingTrash else {
            statusLabel.stringValue = L("正在清倒废纸篓，请稍候…", "Already emptying Trash…")
            return
        }
        let trashDirs = FileOperationQueue.allTrashDirectoryURLs()
        let items: [URL] = trashDirs.flatMap { dir -> [URL] in
            let entries = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])) ?? []
            return entries.filter { $0.lastPathComponent != ".DS_Store" }
        }
        guard !items.isEmpty else {
            statusLabel.stringValue = L("废纸篓已为空", "Trash is already empty")
            return
        }
        if theme.warnBeforeEmptyingTrash {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("确定要永久抹掉废纸篓中的 \(items.count) 个项目吗？", "Permanently erase \(items.count) item(s) in Trash?")
            alert.informativeText = L("此操作将同时清理本机与已挂载外置卷的废纸篓且无法撤销（可在偏好设置中关闭清倒前警告提示）。", "This empties Trash on local and mounted external volumes and cannot be undone (warning can be toggled in Settings).")
            alert.addButton(withTitle: L("清倒废纸篓", "Empty Trash"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        isEmptyingTrash = true
        statusLabel.stringValue = L("正在清倒废纸篓…", "Emptying Trash…")
        let totalTrash = items.count
        statusTaskStrip.upsertTask(StatusBarTaskItem(
            id: "empty-trash",
            kind: L("清倒废纸篓", "Empty Trash"),
            title: L("正在永久释放废纸篓项目", "Permanently removing Trash items"),
            detail: L("共 \(totalTrash) 个项目", "\(totalTrash) item(s)"),
            completed: 0,
            total: totalTrash,
            isFinished: false,
            tone: .warning
        ))
        Task { @MainActor [weak self] in
            let outcome: (count: Int, removedURLs: [URL]) = await Task.detached(priority: .userInitiated) {
                var count = 0
                var removedURLs: [URL] = []
                let step = max(1, totalTrash / 20)
                for (idx, url) in items.enumerated() {
                    if (try? FileManager.default.removeItem(at: url)) != nil {
                        count += 1
                        removedURLs.append(url)
                    }
                    if (idx + 1) % step == 0 {
                        let done = idx + 1
                        await MainActor.run { [weak self] in
                            self?.statusTaskStrip.upsertTask(StatusBarTaskItem(
                                id: "empty-trash",
                                kind: L("清倒废纸篓", "Empty Trash"),
                                title: L("正在永久释放废纸篓项目", "Permanently removing Trash items"),
                                detail: url.lastPathComponent,
                                completed: done,
                                total: totalTrash,
                                isFinished: false,
                                tone: .warning
                            ))
                        }
                    }
                }
                if !removedURLs.isEmpty {
                    FileLifecycleCoordinator.shared.emit(.permanentlyDeleted(removedURLs))
                }
                return (count, removedURLs)
            }.value
            self?.isEmptyingTrash = false
            let removed = outcome.count
            let failedCount = max(0, totalTrash - removed)
            PrismSoundService.shared.play(.emptyTrash)
            if failedCount > 0 {
                let warn = NSAlert()
                warn.alertStyle = .warning
                warn.messageText = L("废纸篓部分项目未能清空（失败 \(failedCount) / \(totalTrash) 项）", "Some Trash items could not be removed (\(failedCount) of \(totalTrash) failed)")
                warn.informativeText = L("已成功清除 \(removed) 项；剩余项目可能正被其他进程占用或权限受限。", "Removed \(removed) item(s); remaining items may be in use or permission-protected.")
                warn.addButton(withTitle: L("知道了", "OK"))
                warn.runModal()
            }
            self?.statusTaskStrip.upsertTask(StatusBarTaskItem(
                id: "empty-trash",
                kind: L("清倒废纸篓", "Empty Trash"),
                title: L("废纸篓已清空", "Trash Emptied"),
                detail: L("共释放 \(removed) 个项目", "Removed \(removed) item(s)"),
                completed: totalTrash,
                total: totalTrash,
                fraction: 1.0,
                isFinished: true,
                tone: .success
            ))
            self?.statusLabel.stringValue = L("已清倒废纸篓（共释放 \(removed) 个项目）", "Emptied Trash (\(removed) item(s) removed)")
            self?.leftPane.refresh()
            self?.rightPane?.refresh()
        }
    }

    private func updateMemoryBadge() {
        let snap = MemoryManager.shared.currentSnapshot()
        memoryBadgeBtn.title = "RAM: \(snap.formattedString)"
        MemoryManager.shared.checkSoftLimit(limitMB: theme.memorySoftLimitMB)
    }

    // MARK: - PaneViewControllerDelegate
    public func paneDidBecomeActive(_ pane: PaneViewController) {
        let previousPane = activePane
        activePane = pane
        window?.title = theme.showcasePrivacyMode ? "Prism" : "Prism — \(pane.currentURL.lastPathComponent)"
        let targetPath = pane.currentURL.standardizedFileURL.path
        if previousPane !== pane || targetPath != currentWallpaperDirectoryPath {
            refreshDynamicWallpaper(for: pane.currentURL, animated: true)
        }
        AIAssistantWindowController.notifyMainDirectoryChanged(pane.currentURL)
    }

    // MARK: - 分目录动态壁纸与幻灯片轮播引擎
    private func applyWallpaperBackdropOpacity(hasWallpaper: Bool, customOpacity: Double?) {
        let pal = theme.palette
        wallpaperView.alphaValue = hasWallpaper ? (customOpacity ?? theme.wallpaperOpacity) : 0.0
        // 系统原生预设默认不穿透窗口背后（默认使用不透明窗口背景），若用户主动设置壁纸则正常显示壁纸
        let isSolidNative = pal.isNativeSystem && !hasWallpaper
        let blockBehind = (hasWallpaper && theme.blockBehindWindowWithWallpaper) || isSolidNative
        let effectiveIsDark: Bool = {
            if pal.followsSystemAppearance {
                return (window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
                    ?? NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])) == .darkAqua
            }
            return pal.isDark
        }()
        let solidBaseColor: NSColor
        if isSolidNative || pal.followsSystemAppearance {
            solidBaseColor = effectiveIsDark
                ? NSColor(calibratedRed: 0.118, green: 0.118, blue: 0.118, alpha: 1.0)
                : .white
        } else {
            solidBaseColor = pal.isDark ? pal.bottomColor : pal.topColor
        }
        window?.isOpaque = blockBehind
        window?.backgroundColor = blockBehind ? solidBaseColor : .clear
        window?.contentView?.wantsLayer = true
        window?.contentView?.layer?.backgroundColor = blockBehind ? solidBaseColor.cgColor : NSColor.clear.cgColor
        glassView.blendingMode = blockBehind ? .withinWindow : .behindWindow
        glassView.alphaValue = isSolidNative ? 0.0 : (blockBehind ? min(theme.glassOpacity, 0.35) : theme.glassOpacity)
        glassView.wantsLayer = true
        glassView.layer?.backgroundColor = NSColor.clear.cgColor
        let effectiveTintAlpha = hasWallpaper ? min(pal.tintAlpha, 0.45) : pal.tintAlpha
        themeBackdropView.apply(palette: pal, effectiveAlpha: effectiveTintAlpha)
    }

    private func stopWallpaperSlideshowTimer() {
        wallpaperSlideshowTimer?.invalidate()
        wallpaperSlideshowTimer = nil
        wallpaperSlideshowURLs = []
        wallpaperSlideshowIndex = 0
    }

    public func refreshDynamicWallpaper(for directoryURL: URL, animated: Bool, forceReload: Bool = false) {
        let targetURL = directoryURL.standardizedFileURL
        let targetPath = targetURL.path
        if !forceReload, targetPath == currentWallpaperDirectoryPath, currentWallpaperDirective != nil {
            return
        }
        currentWallpaperDirectoryPath = targetPath
        wallpaperResolveGeneration += 1
        let gen = wallpaperResolveGeneration
        let cfg = theme

        // 壁纸总开关关闭时同步立即清场并停播幻灯片，避免异步解析前残留上一帧或定时器空转
        if !cfg.wallpaperEnabled {
            stopWallpaperSlideshowTimer()
            currentWallpaperDirective = ResolvedWallpaperDirective.none
            currentRenderedWallpaperPath = nil
            wallpaperView.setImage(nil, animated: false)
            applyWallpaperBackdropOpacity(hasWallpaper: false, customOpacity: nil)
            return
        }

        Task { @MainActor [weak self] in
            let directive: ResolvedWallpaperDirective = await Task.detached(priority: .utility) {
                DirectoryWallpaperService.shared.resolveDirective(for: targetURL, config: cfg)
            }.value
            guard let self, self.wallpaperResolveGeneration == gen else { return }
            if directive == self.currentWallpaperDirective, self.wallpaperView.image != nil || directive == .none {
                let preservedOpacity: Double?
                switch directive {
                case .staticImage(_, _, let op): preservedOpacity = op
                case .slideshow(_, _, _, _, _, let op): preservedOpacity = op
                case .none: preservedOpacity = nil
                }
                self.applyWallpaperBackdropOpacity(hasWallpaper: self.wallpaperView.image != nil, customOpacity: preservedOpacity)
                return
            }
            self.currentWallpaperDirective = directive

            switch directive {
            case .none:
                self.stopWallpaperSlideshowTimer()
                self.currentRenderedWallpaperPath = nil
                self.wallpaperView.setImage(nil, animated: animated)
                self.applyWallpaperBackdropOpacity(hasWallpaper: false, customOpacity: nil)

            case .staticImage(let imgURL, _, let customOpacity):
                self.stopWallpaperSlideshowTimer()
                let path = imgURL.standardizedFileURL.path
                if path == self.currentRenderedWallpaperPath, self.wallpaperView.image != nil {
                    self.applyWallpaperBackdropOpacity(hasWallpaper: true, customOpacity: customOpacity)
                    return
                }
                let imageData: Data? = await Task.detached(priority: .utility) {
                    let targetURL = URL(fileURLWithPath: path)
                    guard !CloudGuard.isDatalessOrSymlinkTargetDataless(targetURL) else { return nil }
                    return try? Data(contentsOf: targetURL, options: .mappedIfSafe)
                }.value
                guard self.wallpaperResolveGeneration == gen else { return }
                let loadedImage = imageData.flatMap { NSImage(data: $0) }
                self.currentRenderedWallpaperPath = loadedImage != nil ? path : nil
                self.wallpaperView.setImage(loadedImage, animated: animated)
                self.applyWallpaperBackdropOpacity(hasWallpaper: loadedImage != nil, customOpacity: customOpacity)

            case .slideshow(let folderURL, let interval, let shuffle, let includeSubfolders, _, let customOpacity):
                self.stopWallpaperSlideshowTimer()
                let images: [URL] = await Task.detached(priority: .utility) {
                    var list = DirectoryWallpaperService.shared.collectSlideshowImages(
                        in: folderURL,
                        includeSubfolders: includeSubfolders,
                        maxCount: 300
                    )
                    if shuffle { list.shuffle() }
                    return list
                }.value
                guard self.wallpaperResolveGeneration == gen else { return }
                guard !images.isEmpty else {
                    self.currentRenderedWallpaperPath = nil
                    self.wallpaperView.setImage(nil, animated: animated)
                    self.applyWallpaperBackdropOpacity(hasWallpaper: false, customOpacity: nil)
                    return
                }
                self.wallpaperSlideshowURLs = images
                self.wallpaperSlideshowIndex = 0
                self.wallpaperSlideshowShuffle = shuffle
                self.wallpaperSlideshowOpacity = customOpacity
                self.displaySlideshowFrame(at: 0, animated: animated)

                if images.count > 1 {
                    let safeInterval = max(2.0, interval)
                    self.wallpaperSlideshowTimer = Timer.scheduledTimer(withTimeInterval: safeInterval, repeats: true) { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.window?.isVisible == true else { return }
                            self.advanceWallpaperSlideshowNext()
                        }
                    }
                }
            }
        }
    }

    private func displaySlideshowFrame(at index: Int, animated: Bool) {
        guard theme.wallpaperEnabled, wallpaperSlideshowURLs.indices.contains(index) else { return }
        let path = wallpaperSlideshowURLs[index].standardizedFileURL.path
        let gen = wallpaperResolveGeneration
        let customOpacity = wallpaperSlideshowOpacity
        Task { @MainActor [weak self] in
            let imageData: Data? = await Task.detached(priority: .utility) {
                let targetURL = URL(fileURLWithPath: path)
                guard !CloudGuard.isDatalessOrSymlinkTargetDataless(targetURL) else { return nil }
                return try? Data(contentsOf: targetURL, options: .mappedIfSafe)
            }.value
            guard let self, self.wallpaperResolveGeneration == gen else { return }
            if let img = imageData.flatMap({ NSImage(data: $0) }) {
                self.currentRenderedWallpaperPath = path
                self.wallpaperView.setImage(img, animated: animated)
                self.applyWallpaperBackdropOpacity(hasWallpaper: true, customOpacity: customOpacity)
            }
        }
    }

    @objc public func advanceWallpaperSlideshowNext() {
        guard theme.wallpaperEnabled, !wallpaperSlideshowURLs.isEmpty else {
            stopWallpaperSlideshowTimer()
            return
        }
        wallpaperSlideshowIndex += 1
        if wallpaperSlideshowIndex >= wallpaperSlideshowURLs.count {
            if wallpaperSlideshowShuffle { wallpaperSlideshowURLs.shuffle() }
            wallpaperSlideshowIndex = 0
        }
        displaySlideshowFrame(at: wallpaperSlideshowIndex, animated: true)
    }

    private func performSidebarDrop(urls: [URL], to destination: URL, forceCopy: Bool) {
        let destStd = destination.standardizedFileURL
        let isCrossVolume = urls.contains { !SidebarTreeController.isSameVolume($0, destStd) }
        let move: Bool
        if forceCopy {
            move = false
        } else if isCrossVolume {
            let alert = NSAlert()
            alert.messageText = L("跨磁盘拖放", "Cross-Volume Drop")
            alert.informativeText = L("源项目与目标文件夹「\(destStd.lastPathComponent)」位于不同的磁盘/卷。请选择要执行的操作：", "Source items and \"\(destStd.lastPathComponent)\" are on different volumes. Choose an action:")
            alert.addButton(withTitle: L("移动到目标磁盘", "Move to Volume"))
            alert.addButton(withTitle: L("复制到目标磁盘", "Copy to Volume"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                move = true
            } else if resp == .alertSecondButtonReturn {
                move = false
            } else {
                return
            }
        } else {
            move = true
        }

        let validURLs = urls.filter { src in
            let s = src.standardizedFileURL
            if s == destStd || destStd.path.hasPrefix(s.path + "/") { return false }
            if move && s.deletingLastPathComponent().standardizedFileURL == destStd { return false }
            return true
        }
        guard !validURLs.isEmpty else { return }
        let verb = move ? L("移动", "Moving") : L("复制", "Copying")
        let doneVerb = move ? L("已移动", "Moved") : L("已复制", "Copied")
        statusLabel.stringValue = L("正在\(verb) \(validURLs.count) 项到「\(destStd.lastPathComponent)」…", "\(verb) \(validURLs.count) item(s) to \"\(destStd.lastPathComponent)\"…")
        Task { @MainActor [weak self] in
            do {
                let resolver = PrismFileConflictPrompt.makeResolver(isMove: move)
                let (_, mergePairs) = try await FileOperationQueue.shared.transferAsync(urls: validURLs, to: destStd, move: move, conflictResolver: resolver)
                guard let self else { return }
                for (src, dst) in mergePairs {
                    self.pane(self.activePaneController(), didRequestFolderMerge: src, destination: dst, moveSource: move)
                }
                self.leftPane.refresh()
                self.rightPane?.refresh()
                self.statusLabel.stringValue = L("\(doneVerb) \(validURLs.count) 项到「\(destStd.lastPathComponent)」", "\(doneVerb) \(validURLs.count) item(s) to \"\(destStd.lastPathComponent)\"")
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    public func pane(_ pane: PaneViewController, didChangeDirectory url: URL) {
        window?.title = theme.showcasePrivacyMode ? "Prism" : "Prism — \(url.lastPathComponent)"
        if pane === activePane || activePane == nil {
            refreshDynamicWallpaper(for: url, animated: true)
        }
        if theme.syncSidebarTreeWithPane && !sidebarVC.view.isHidden {
            sidebarVC.revealAndSelect(url: url)
        }
        if isGitPanelOpen {
            gitVC.updateDirectory(url)
        }
        if isTerminalOpen {
            terminalVC.syncDirectory(url)
        }
        // 仅当激活窗格且当前窗口为主窗口（或无其他主窗口）时同步 AI 跟随工作区，避免非激活分屏/后台窗口劫持
        if (pane === activePane || activePane == nil) && (window?.isMainWindow == true || NSApp.mainWindow == nil) {
            AIAssistantWindowController.notifyMainDirectoryChanged(url)
        }
    }

    public func pane(_ pane: PaneViewController, didReloadDirectoryContents url: URL) {
        sidebarVC.refreshDirectory(at: url)
    }

    public func pane(_ pane: PaneViewController, didRequestOpenInNewTab url: URL) {
        onRequestNewTab?(window, url)
    }

    public func paneOtherLocalDirectory(_ pane: PaneViewController) -> URL? {
        guard let other = otherPaneController(from: pane),
              other.currentRemoteContext == nil,
              other.currentArchiveContext == nil else {
            return nil
        }
        return other.currentURL
    }

    public func pane(_ pane: PaneViewController, didRequestTransferToOtherPane urls: [URL], move: Bool) {
        guard let targetPane = otherPaneController(from: pane) else {
            statusLabel.stringValue = L("提示：请先开启双栏分屏 (⌘\\) 再使用 F5/F6 跨栏传输", "Tip: Enable Dual Pane (⌘\\) before using F5/F6 cross-pane transfer")
            return
        }
        let dest = targetPane.currentURL
        Task { @MainActor [weak self] in
            do {
                let resolver = PrismFileConflictPrompt.makeResolver(isMove: move)
                let (_, mergePairs) = try await FileOperationQueue.shared.transferAsync(urls: urls, to: dest, move: move, conflictResolver: resolver)
                guard let self else { return }
                for (src, dst) in mergePairs {
                    self.pane(targetPane, didRequestFolderMerge: src, destination: dst, moveSource: move)
                }
                self.leftPane.refresh()
                self.rightPane?.refresh()
                self.statusLabel.stringValue = L("\(move ? "F6 已移动" : "F5 已复制") \(urls.count) 项到 \(dest.lastPathComponent)", "\(move ? "F6 Moved" : "F5 Copied") \(urls.count) item(s) to \(dest.lastPathComponent)")
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    public func openFolderCompareMergeStudio(left: URL, right: URL, moveMode: Bool = true) {
        let studio = FolderCompareMergeWindowController(
            left: left,
            right: right,
            moveMode: moveMode,
            onComplete: { [weak self] finalURL in
                self?.leftPane.refresh()
                self?.rightPane?.refresh()
                self?.leftPane.restoreDraggedItemsVisibility()
                self?.rightPane?.restoreDraggedItemsVisibility()
                self?.statusLabel.stringValue = L("对比合并完成：\(finalURL.lastPathComponent)", "Compare & Merge complete: \(finalURL.lastPathComponent)")
            },
            onCancel: { [weak self] in
                self?.leftPane.restoreDraggedItemsVisibility()
                self?.rightPane?.restoreDraggedItemsVisibility()
            }
        )
        activeSheetWC = studio
        studio.window?.center()
        studio.showWindow(nil)
    }

    @objc public func openCompareMergeForDualPanes() {
        let active = activePaneController()
        let selectedFolders = active.selectedFileItems()
            .filter { $0.isDirectory && !$0.isPackage && $0.archivePath == nil }
            .map(\.url)
        if selectedFolders.count == 2 {
            openFolderCompareMergeStudio(left: selectedFolders[0], right: selectedFolders[1], moveMode: true)
            return
        }
        if let right = rightPane {
            let leftDir = leftPane.selectedFileItems()
                .first(where: { $0.isDirectory && !$0.isPackage && $0.archivePath == nil })?.url ?? leftPane.currentURL
            let rightDir = right.selectedFileItems()
                .first(where: { $0.isDirectory && !$0.isPackage && $0.archivePath == nil })?.url ?? right.currentURL
            if leftDir.standardizedFileURL != rightDir.standardizedFileURL {
                openFolderCompareMergeStudio(left: leftDir, right: rightDir, moveMode: true)
                return
            }
        }
        let panel = NSOpenPanel()
        panel.title = L("选择要与当前目录对比并合并的目标文件夹", "Choose Folder to Compare & Merge with Current Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = active.currentURL.deletingLastPathComponent()
        if panel.runModal() == .OK, let other = panel.url {
            let baseDir = selectedFolders.first ?? active.currentURL
            openFolderCompareMergeStudio(left: baseDir, right: other, moveMode: true)
        }
    }

    public func pane(_ pane: PaneViewController, didRequestFolderCompareMerge left: URL, right: URL) {
        openFolderCompareMergeStudio(left: left, right: right, moveMode: true)
    }

    public func pane(_ pane: PaneViewController, didRequestFolderMerge source: URL, destination: URL, moveSource: Bool) {
        if FolderMergeEngine.isPackageBundle(source) || FolderMergeEngine.isPackageBundle(destination) {
            handlePackageConflict(source: source, destination: destination, moveSource: moveSource)
            return
        }
        let sheet = FolderMergeSheet(
            source: source,
            destination: destination,
            moveSource: moveSource,
            onOpenCompareStudio: { [weak self] in
                self?.openFolderCompareMergeStudio(left: source, right: destination, moveMode: moveSource)
            },
            onCancel: { [weak self] in
                self?.leftPane.restoreDraggedItemsVisibility()
                self?.rightPane?.restoreDraggedItemsVisibility()
            },
            onCompleted: { [weak self] in
                self?.leftPane.refresh()
                self?.rightPane?.refresh()
                self?.leftPane.restoreDraggedItemsVisibility()
                self?.rightPane?.restoreDraggedItemsVisibility()
            }
        )
        activeSheetWC = sheet
        sheet.window?.center()
        sheet.showWindow(nil)
    }

    private func handlePackageConflict(source: URL, destination: URL, moveSource: Bool) {
        let alert = NSAlert()
        alert.messageText = L("「\(source.lastPathComponent)」已存在于目标位置", "\"\(source.lastPathComponent)\" already exists at destination")
        let srcVer = FileItem.bundleVersionInfo(for: source)?.displayString
        let dstVer = FileItem.bundleVersionInfo(for: destination)?.displayString
        var detailLines: [String] = []
        if srcVer != nil || dstVer != nil {
            let unk = L("未知", "Unknown")
            detailLines.append(L("源版本：\(srcVer ?? unk)   →   目标已有版本：\(dstVer ?? unk)", "Source version: \(srcVer ?? unk)   →   Existing version: \(dstVer ?? unk)"))
        }
        let verb = moveSource ? L("移动", "move") : L("复制", "copy")
        detailLines.append(L("应用程序与软件包需整包处理以保护代码签名。选择「整包替换」会先将目标旧包安全移入废纸篓，再整包\(verb)新包。", "Apps and packages must be replaced as a whole to preserve code signatures. \"Replace Package\" moves the existing bundle to Trash before \(verb)ing the new one."))
        alert.informativeText = detailLines.joined(separator: "\n\n")
        alert.addButton(withTitle: L("整包替换", "Replace Package"))
        alert.addButton(withTitle: L("保留两者", "Keep Both"))
        alert.addButton(withTitle: L("取消", "Cancel"))

        let response = alert.runModal()
        let resolution = GridDragVisibilityHelper.resolvePackageConflictDecision(alertResponse: response) {
            self.leftPane.restoreDraggedItemsVisibility()
            self.rightPane?.restoreDraggedItemsVisibility()
        }
        guard resolution != .cancelled else { return }
        let replaceExisting = (resolution == .replaceExisting)
        Task { @MainActor [weak self] in
            do {
                let finalURL = try await Task.detached(priority: .userInitiated) {
                    try FolderMergeEngine.resolvePackageConflict(
                        source: source,
                        destination: destination,
                        moveSource: moveSource,
                        replaceExisting: replaceExisting
                    )
                }.value
                guard let self else { return }
                self.leftPane.refresh()
                self.rightPane?.refresh()
                self.leftPane.restoreDraggedItemsVisibility()
                self.rightPane?.restoreDraggedItemsVisibility()
                let actionDesc = replaceExisting ? L("已整包替换", "Replaced package") : L("已保留两者", "Kept both")
                self.statusLabel.stringValue = "\(actionDesc)：\(finalURL.lastPathComponent)"
            } catch {
                self?.leftPane.restoreDraggedItemsVisibility()
                self?.rightPane?.restoreDraggedItemsVisibility()
                NSAlert(error: error).runModal()
            }
        }
    }

    public func pane(_ pane: PaneViewController, didRequestBatchRename urls: [URL]) {
        let sheet = BatchRenameSheet(urls: urls) { [weak self] in
            self?.leftPane.refresh()
            self?.rightPane?.refresh()
        }
        activeSheetWC = sheet
        sheet.window?.center()
        sheet.showWindow(nil)
    }

    public func pane(_ pane: PaneViewController, didRequestAddToDropShelf urls: [URL]) {
        showDropShelf()
        dropShelf?.addURLs(urls)
    }

    public func pane(_ pane: PaneViewController, didRequestInspectorFor url: URL) {
        openInspector(for: url)
    }

    public func pane(_ pane: PaneViewController, didRequestRunScript scriptURL: URL, in directory: URL) {
        if !isTerminalOpen {
            setTerminalOpen(true)
        }
        let cmd = CustomScriptsService.shellCommand(for: scriptURL)
        terminalVC.runCommand(cmd, in: directory)
        statusLabel.stringValue = L("已在内置终端启动脚本：\(scriptURL.lastPathComponent)", "Running script in terminal: \(scriptURL.lastPathComponent)")
    }

    public func pane(_ pane: PaneViewController, didRequestOpenTerminalIn directory: URL) {
        if !isTerminalOpen {
            setTerminalOpen(true)
        }
        terminalVC.ensureStarted(at: directory)
        terminalVC.syncDirectory(directory)
        terminalVC.focusTerminal()
    }

    public func pane(_ pane: PaneViewController, didUpdateStatusText text: String) {
        statusLabel.stringValue = text
    }

    public func pane(_ pane: PaneViewController, didUpdateTaskProgress item: StatusBarTaskItem) {
        statusTaskStrip.upsertTask(item)
    }

    public func pane(_ pane: PaneViewController, didRequestOpenSettingsCategory categoryIndex: Int) {
        showSettingsCategory(categoryIndex)
    }

    public func pane(_ pane: PaneViewController, didRequestPinFoldersToSidebar urls: [URL]) {
        for u in urls { pinFolderURLToSidebar(u) }
    }

    public func pane(_ pane: PaneViewController, didRequestMultiFolderMerge folders: [URL], in parentDir: URL) {
        let sheet = MultiFolderMergeSheet(sourceFolders: folders, parentDirectory: parentDir, onComplete: { [weak self] _ in
            self?.leftPane.refresh()
            self?.rightPane?.refresh()
        })
        activeSheetWC = sheet
        sheet.window?.center()
        sheet.showWindow(self)
    }

    public func paneDidRequestSmartVisualClassify(_ pane: PaneViewController) {
        showSmartVisualClassify()
    }

    public func paneDidRequestAIAssistant(_ pane: PaneViewController) {
        showAIAssistant()
    }

    public func pane(_ pane: PaneViewController, didRequestUninstallApp appURL: URL) {
        showAppUninstaller(preselectedAppURL: appURL)
    }

    public func pane(_ pane: PaneViewController, didRequestOpenPDFStudio url: URL) {
        PDFStudioWindowController.open(url: url, relativeTo: window)
    }

    // MARK: - NSWindowDelegate
    public func windowDidBecomeMain(_ notification: Notification) {
        AIAssistantWindowController.notifyMainDirectoryChanged(currentDirectory())
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        AIAssistantWindowController.notifyMainDirectoryChanged(currentDirectory())
    }

    /// 应用终止前同步清理 PTY 终端、压缩包挂载、移动设备与定时器，防止僵尸子进程
    public func prepareForTermination() {
        memoryTimer?.invalidate()
        memoryTimer = nil
        stopWallpaperSlideshowTimer()
        statusTaskStrip.shutdown()
        sidebarVC.shutdown()
        zoomSaveWorkItem?.cancel()
        zoomSaveWorkItem = nil
        leftPane.cleanupArchiveBrowseSession()
        rightPane?.cleanupArchiveBrowseSession()
        gitVC.setPanelVisible(false)
        terminalVC.stopForMemoryPurge()
        mobileDevicePane?.deactivate()
    }

    public func windowWillClose(_ notification: Notification) {
        addonLauncherPopover?.performClose(nil)
        addonLauncherPopover = nil
        addonLauncherPopoverVC = nil
        introTourController?.dismiss(applyChoices: false)
        introTourController = nil
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        if let obsID = transferObserverID {
            FileOperationQueue.shared.removeProgressObserver(obsID)
            transferObserverID = nil
        }
        memoryTimer?.invalidate()
        memoryTimer = nil
        stopWallpaperSlideshowTimer()
        wallpaperView.setImage(nil, animated: false)
        currentRenderedWallpaperPath = nil
        statusTaskStrip.shutdown()
        sidebarVC.shutdown()
        zoomSaveWorkItem?.cancel()
        zoomSaveWorkItem = nil
        leftPane.cleanupArchiveBrowseSession()
        rightPane?.cleanupArchiveBrowseSession()
        gitVC.setPanelVisible(false)
        terminalVC.stopForMemoryPurge()
        commandPalette?.purgeIndex()
        commandPalette = nil
        dropShelf = nil
        settingsWC = nil
        // 主窗口关闭时显式关闭其衍生的磁盘分析/去重面板，确保扫描任务与 QuickLook 干净释放
        let sheetsToClose = activeDiskUsageSheets
        activeDiskUsageSheets.removeAll()
        sheetsToClose.forEach { $0.close() }
        mobileDevicePane?.deactivate()
        mobileDevicePane?.view.removeFromSuperview()
        mobileDevicePane = nil
        // 关闭主窗口时绝不中断正在后台运行的视觉分类任务（由 SmartClassifyBackgroundManager 独立保活并在完成后推送系统通知与状态栏绿色胶囊）
        activeSmartClassifySheet = nil
        activeSheetWC = nil
        leftPane.delegate = nil
        rightPane?.delegate = nil
        activePane = nil
        sidebarVC.onSelectFolder = nil
        sidebarVC.onSelectRecents = nil
        sidebarVC.onSelectTrash = nil
        sidebarVC.onSelectMobileDevice = nil
        sidebarVC.onRemovePinnedPath = nil
        sidebarVC.onSelectColorTag = nil
        sidebarVC.onSelectRating = nil
        sidebarVC.onSelectRatingSet = nil
        sidebarVC.onPinFolderToFavorites = nil
        sidebarVC.onDidEjectVolume = nil
        sidebarVC.onSelectTreeStyle = nil
        sidebarVC.onDropFiles = nil
        sidebarVC.onDragHoverStatus = nil
        sidebarVC.onOpenFolderInNewTab = nil
        sidebarVC.onShowInspectorForURL = nil
        sidebarVC.onOpenTerminalAtFolder = nil
        sidebarVC.onRequestSelectedURLs = nil
        sidebarVC.onDidMutateDirectory = nil
        sidebarVC.onPinnedSectionsChanged = nil
        sidebarVC.onHideSectionKey = nil
        sidebarVC.onRequestOpenSidebarSettings = nil
        sidebarVC.onRequestConnectServer = nil
        sidebarVC.onSelectServerBookmark = nil
        gitVC.onGitMutated = nil
        onRequestNewTab = nil
        onThemeUpdated = nil
        let closedCallback = onWindowClosed
        onWindowClosed = nil
        closedCallback?(self)
    }

    // MARK: - NSSplitViewDelegate
    public func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        return false
    }

    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        guard splitView === outerSplit else { return proposedMinimumPosition }
        let hasGit = isGitPanelOpen && splitView.arrangedSubviews.contains(gitVC.view)
        if dividerIndex == 0 { return 140 }
        if hasGit && dividerIndex == 1 { return max(380, splitView.bounds.width - 560) }
        return proposedMinimumPosition
    }

    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        guard splitView === outerSplit else { return proposedMaximumPosition }
        let hasGit = isGitPanelOpen && splitView.arrangedSubviews.contains(gitVC.view)
        if dividerIndex == 0 {
            let reserve: CGFloat = hasGit ? 580 : 280
            return max(260, splitView.bounds.width - reserve)
        }
        if hasGit && dividerIndex == 1 { return max(420, splitView.bounds.width - 280) }
        return proposedMaximumPosition
    }

    // MARK: - ⌘K Server Center

    public func showConnectServerSheet(initialBookmark: ServerBookmark? = nil) {
        guard let win = window else { return }
        let sheet = ConnectServerSheetController(initialBookmark: initialBookmark)
        sheet.onDidMountLocalVolume = { [weak self] mountURL, _ in
            self?.activePane?.navigate(to: mountURL)
        }
        sheet.onDidConnectRemoteBookmark = { [weak self] bookmark, secret in
            self?.openRemoteVFSBookmark(bookmark, explicitSecret: secret)
        }
        connectServerSheetController = sheet
        sheet.present(asSheetOn: win)
    }

    public func connectServerBookmark(_ bookmark: ServerBookmark) {
        if bookmark.proto.isNativeMountProtocol {
            let pwd = ServerKeychainVault.shared.loadSecret(for: bookmark.id, kind: .password)
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let mountURL = try await NetFSMountService.shared.mount(bookmark: bookmark, password: pwd)
                    ServerBookmarkStore.shared.touchLastConnected(id: bookmark.id)
                    self.activePane?.navigate(to: mountURL)
                } catch {
                    self.showConnectServerSheet(initialBookmark: bookmark)
                }
            }
        } else {
            openRemoteVFSBookmark(bookmark, explicitSecret: nil)
        }
    }

    public func openRemoteVFSBookmark(_ bookmark: ServerBookmark, explicitSecret: String?) {
        let secretKind: ServerSecretKind = bookmark.proto == .s3 ? .s3SecretKey : .password
        let resolvedSecret = explicitSecret ?? ServerKeychainVault.shared.loadSecret(for: bookmark.id, kind: secretKind)
        let tofuApprover: SSHHostKeyApprovalHandler = { host, port, fingerprint in
            await MainActor.run {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L("确认 SSH 主机公钥指纹（首次连接）", "Confirm SSH Host Key Fingerprint (First Connection)")
                alert.informativeText = L(
                    "主机 \(host):\(port) 尚不在 Prism 已知主机列表中。\n\n指纹：\(fingerprint)\n\n请核对服务器指纹后再信任并保存至 Prism 独立 known_hosts。",
                    "Host \(host):\(port) is not yet in Prism's known_hosts.\n\nFingerprint: \(fingerprint)\n\nVerify this fingerprint before trusting and saving it."
                )
                alert.addButton(withTitle: L("信任并连接", "Trust & Connect"))
                alert.addButton(withTitle: L("取消", "Cancel"))
                return alert.runModal() == .alertFirstButtonReturn
            }
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let provider = try await RemoteSessionManager.shared.connect(
                    bookmark: bookmark,
                    secret: resolvedSecret,
                    tofuApprover: tofuApprover
                )
                ServerBookmarkStore.shared.touchLastConnected(id: bookmark.id)
                self.activePane?.navigateIntoRemote(provider: provider, remotePath: bookmark.initialPath)
            } catch {
                let errAlert = NSAlert()
                errAlert.alertStyle = .warning
                errAlert.messageText = L("远程服务器连接失败", "Remote Connection Failed")
                errAlert.informativeText = error.localizedDescription
                errAlert.runModal()
            }
        }
    }

    @objc private func handleRemoteTransferQueueChanged() {
        let snapshots = RemoteTransferQueue.shared.allSnapshots()
        for snap in snapshots {
            let taskID = "remote-xfer-\(snap.id.uuidString)"
            switch snap.status {
            case .queued, .running, .paused:
                let detail = snap.retryCount > 0
                    ? L("重试 \(snap.retryCount)/\(snap.maxRetries) · \(snap.remotePath)", "Retry \(snap.retryCount)/\(snap.maxRetries) · \(snap.remotePath)")
                    : snap.remotePath
                statusTaskStrip.upsertTask(StatusBarTaskItem(
                    id: taskID,
                    kind: "remote-transfer",
                    title: snap.title,
                    detail: detail,
                    fraction: snap.totalBytes != nil ? snap.progressFraction : -1.0,
                    isFinished: false,
                    isPaused: snap.status == .paused,
                    canPause: true,
                    canCancel: true,
                    tone: .accent
                ))
            case .completed:
                guard reportedTerminalRemoteTransferIDs.insert(snap.id).inserted else { continue }
                statusTaskStrip.upsertTask(StatusBarTaskItem(
                    id: taskID,
                    kind: "remote-transfer",
                    title: snap.title,
                    detail: L("已完成", "Completed"),
                    fraction: 1.0,
                    isFinished: true,
                    tone: .success
                ))
            case .cancelled:
                guard reportedTerminalRemoteTransferIDs.insert(snap.id).inserted else { continue }
                statusTaskStrip.removeTask(id: taskID)
            case .failed(let msg):
                guard reportedTerminalRemoteTransferIDs.insert(snap.id).inserted else { continue }
                statusTaskStrip.upsertTask(StatusBarTaskItem(
                    id: taskID,
                    kind: "remote-transfer",
                    title: snap.title,
                    detail: msg,
                    fraction: 1.0,
                    isFinished: true,
                    tone: .warning
                ))
            }
        }
    }
}

extension MainWindowController: NSToolbarDelegate {
    private static let defaultItemIDs: [NSToolbarItem.Identifier] = [
        .init("sidebar"), .init("dualPane"), .space,
        .init("share"), .init("inspector"), .init("search"), .space,
        .init("terminal"), .init("git"), .init("junk"), .flexibleSpace,
        .init("clipboard"), .init("diskUsage"), .init("shelf"), .init("addonLauncher"), .space,
        .init("settings"), .init("newTab")
    ]

    private static let allowedItemIDs: [NSToolbarItem.Identifier] = [
        .init("sidebar"), .init("dualPane"), .init("share"), .init("inspector"), .init("search"),
        .init("terminal"), .init("git"), .init("junk"), .init("clipboard"), .init("diskUsage"),
        .init("shelf"), .init("addonLauncher"), .init("addonInlineToggle"), .init("showcaseMode"), .init("connectServer"), .init("devices"), .init("purge"), .init("settings"), .init("newTab"),
        .space, .flexibleSpace
    ]

    static func toolbarItemMeta(for id: String) -> (label: String, tooltip: String, symbol: String, action: Selector)? {
        switch id {
        case "sidebar":   return (L10n("toolbar.sidebar", "侧边栏"), L10n("toolbar.sidebar.tip", "显示或隐藏左侧边栏 (⌃⌘S)"), "sidebar.left", #selector(toggleSidebar))
        case "dualPane":  return (L10n("toolbar.dualPane", "双栏"), L10n("toolbar.dualPane.tip", "开启或关闭双栏分屏 (⌘\\)"), "rectangle.split.2x1", #selector(toggleDualPane))
        case "share":     return (L10n("toolbar.share", "共享"), L10n("toolbar.share.tip", "通过 AirDrop、系统共享或局域网传输分享选中项目"), "square.and.arrow.up", #selector(shareSelectedFromToolbar(_:)))
        case "search":    return (L10n("toolbar.search", "搜索"), L10n("toolbar.search.tip", "全局搜索 (⌘P)"), "magnifyingglass", #selector(showCommandPalette))
        case "inspector": return (L10n("toolbar.inspector", "属性"), L10n("toolbar.inspector.tip", "详细属性 (⌘I)"), "info.circle", #selector(showUltraInspector))
        case "junk":      return (L10n("toolbar.junk", "清理"), L10n("toolbar.junk.tip", "垃圾清理、定时删与应用卸载"), "trash.slash", #selector(showJunkCleanerFromToolbar))
        case "git":       return (L10n("toolbar.git", "Git"), L10n("toolbar.git.tip", "Git 可视化面板"), "arrow.triangle.branch", #selector(toggleGitPanel))
        case "terminal":  return (L10n("toolbar.terminal", "终端"), L10n("toolbar.terminal.tip", "内置交互式系统终端"), "terminal", #selector(toggleTerminal))
        case "clipboard": return (L10n("toolbar.clipboard", "剪贴板"), L10n("toolbar.clipboard.tip", "剪贴板历史"), "doc.on.clipboard", #selector(showClipboardHistory))
        case "diskUsage": return (L10n("toolbar.diskUsage", "存储分析"), L10n("toolbar.diskUsage.tip", "存储分析中心（空间透视 / 智能去重 / 膨胀雷达）"), "chart.pie", #selector(showDiskUsageAndDuplicates))
        case "shelf":     return (L10n("toolbar.shelf", "暂存架"), L10n("toolbar.shelf.tip", "悬浮文件暂存架"), "tray.and.arrow.down", #selector(showDropShelf))
        case "addonLauncher": return (L("插件", "Addons"), L("打开插件九宫格收集器（常用固定与更多插件）", "Open Addon 9-Dot Launcher (Favorites & More Addons)"), "square.grid.3x3.fill", #selector(toggleAddonLauncherPopover(_:)))
        case "addonInlineToggle": return (L("展开插件", "Toggle Addons"), L("展开或收起工具栏平铺的插件图标", "Expand or collapse inline Addon toolbar icons"), "chevron.left.forwardslash.chevron.right", #selector(toggleToolbarInlineAddons(_:)))
        case "showcaseMode": return (L("展示模式", "Showcase"), L("一键展示模式：纯视觉隐藏文件名与敏感路径 (⌃⌥⌘P)", "Presentation Mode: Hide filenames & paths for screenshots (⌃⌥⌘P)"), "eye.slash.circle", #selector(toggleShowcasePrivacyMode))
        case "connectServer": return (L("服务器", "Servers"), L("连接远程服务器与云存储 (SMB/SFTP/WebDAV/S3/FTP, ⌘K)", "Connect to Server & Cloud Storage (SMB/SFTP/WebDAV/S3/FTP, ⌘K)"), "externaldrive.connected.to.line.below", #selector(showConnectServerSheetFromToolbar))
        case "devices":   return (L("移动设备", "Devices"), L("移动设备管理 (iOS 原画质/Live Photo & Android ADB/MTP)", "Mobile Devices (iOS Live Photo & Android ADB/MTP)"), "iphone.and.arrow.forward", #selector(showDeviceManagerFromToolbar))
        case "purge":     return (L10n("toolbar.purge", "释放内存"), L10n("toolbar.purge.tip", "立即释放缓存与 GPU 内存"), "bolt.heart", #selector(purgeMemoryNow))
        case "settings":  return (L10n("toolbar.settings", "设置"), L10n("toolbar.settings.tip", "外观、语言、缓存与快捷键设置 (⌘,)"), "gearshape", #selector(showSettings))
        case "newTab":    return (L10n("toolbar.newTab", "新标签"), L10n("toolbar.newTab.tip", "新建标签页 (⌘T)"), "plus", #selector(openNewTabInWindow))
        default:          return nil
        }
    }

    private static let addonToolbarPrefix = "addon:"

    private static func addonToolbarDisplayMeta(for plugin: PrismPluginManifest) -> (shortName: String, paletteTitle: String, tipText: String) {
        if plugin.id == PrismBuiltInAIAddonInstaller.addonID {
            return (L("AI 助手", "AI Agent"), L("AI 助手", "AI Assistant"), L("AI 助手 — 离线/在线智能文件整理与 Addon 开发", "AI Assistant — Smart file organization & Addon development"))
        } else if plugin.id == VisionAddonBridge.addonID {
            return (L("视觉分类", "Visual Sort"), L("视觉分类", "Visual Sort"), L("智能视觉分类 — 离线 GPU 图片与截图自动分类", "Visual Sort — Offline GPU photo & screenshot organizer"))
        } else {
            let displayName = plugin.localizedName
            let displayDesc = plugin.localizedDescription
            let shortName = displayName.count > 12 ? String(displayName.prefix(12)) + "…" : displayName
            let paletteTitle = displayName.count > 16 ? String(displayName.prefix(16)) + "…" : displayName
            let tipText = displayDesc.isEmpty ? displayName : "\(displayName) — \(displayDesc)"
            return (shortName, paletteTitle, tipText)
        }
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let dynamicAddons = PluginManager.shared
            .plugins(includeDisabled: false)
            .map { NSToolbarItem.Identifier("\(Self.addonToolbarPrefix)\($0.id)") }
        return Self.allowedItemIDs + dynamicAddons
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.defaultItemIDs }

    private static func resolveAddonToolbarIcon(for plugin: PrismPluginManifest) -> NSImage? {
        AddonToolbarHelper.resolveIcon(for: plugin, size: NSSize(width: 18, height: 18))
    }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let rawID = itemIdentifier.rawValue
        if rawID.hasPrefix(Self.addonToolbarPrefix) {
            let pluginID = String(rawID.dropFirst(Self.addonToolbarPrefix.count))
            if PluginManager.supersededNativePluginIDs.contains(pluginID) { return nil }
            guard let plugin = PluginManager.shared.plugin(id: pluginID, includeDisabled: true) else { return nil }
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let meta = Self.addonToolbarDisplayMeta(for: plugin)
            item.label = meta.shortName
            item.paletteLabel = meta.paletteTitle
            item.toolTip = meta.tipText
            item.isBordered = true
            item.image = Self.resolveAddonToolbarIcon(for: plugin)
            item.target = self
            item.action = #selector(runAddonFromToolbar(_:))
            // 为窄窗口 » 溢出菜单提供带 16×16 图标与完整标题的 menuFormRepresentation
            let menuItem = NSMenuItem(title: meta.paletteTitle, action: #selector(runAddonFromMenuItem(_:)), keyEquivalent: "")
            menuItem.target = self
            menuItem.representedObject = plugin.id
            menuItem.image = AddonToolbarHelper.resolveIcon(for: plugin, size: NSSize(width: 16, height: 16))
            item.menuFormRepresentation = menuItem
            return item
        }

        guard let meta = Self.toolbarItemMeta(for: rawID) else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = meta.label
        item.paletteLabel = meta.label
        item.toolTip = meta.tooltip
        item.isBordered = true
        item.image = NSImage(systemSymbolName: meta.symbol, accessibilityDescription: meta.label)
        item.target = self
        item.action = meta.action
        if rawID == "addonLauncher" {
            let menuItem = NSMenuItem(title: L("插件收集器", "Addon Launcher"), action: #selector(toggleAddonLauncherPopover(_:)), keyEquivalent: "")
            menuItem.target = self
            if let sym = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: meta.label) {
                sym.size = NSSize(width: 16, height: 16)
                menuItem.image = sym
            }
            item.menuFormRepresentation = menuItem
        } else if rawID == "addonInlineToggle" {
            let menuItem = NSMenuItem(title: meta.label, action: #selector(toggleToolbarInlineAddons(_:)), keyEquivalent: "")
            menuItem.target = self
            if let sym = NSImage(systemSymbolName: meta.symbol, accessibilityDescription: meta.label) {
                sym.size = NSSize(width: 16, height: 16)
                menuItem.image = sym
            }
            item.menuFormRepresentation = menuItem
        } else if rawID == "showcaseMode" {
            let symName = theme.showcasePrivacyMode ? "eye.slash.circle.fill" : "eye.slash.circle"
            item.image = NSImage(systemSymbolName: symName, accessibilityDescription: meta.label)
            let menuItem = NSMenuItem(title: L("一键展示模式（隐藏文件名）", "Presentation Mode (Hide Filenames)"), action: #selector(toggleShowcasePrivacyMode), keyEquivalent: "")
            menuItem.target = self
            if let sym = NSImage(systemSymbolName: symName, accessibilityDescription: meta.label) {
                sym.size = NSSize(width: 16, height: 16)
                menuItem.image = sym
            }
            item.menuFormRepresentation = menuItem
        } else if rawID == "connectServer" {
            let menuItem = NSMenuItem(title: L("连接服务器 (⌘K)", "Connect to Server (⌘K)"), action: #selector(showConnectServerSheetFromToolbar), keyEquivalent: "")
            menuItem.target = self
            if let sym = NSImage(systemSymbolName: "externaldrive.connected.to.line.below", accessibilityDescription: meta.label) {
                sym.size = NSSize(width: 16, height: 16)
                menuItem.image = sym
            }
            item.menuFormRepresentation = menuItem
        }
        return item
    }

    @objc public func toggleShowcasePrivacyMode() {
        let updated = ThemeConfig.update { $0.showcasePrivacyMode.toggle() }
        applyTheme(updated, shouldRefreshPanes: false)
        onThemeUpdated?(updated)
    }

    @objc private func toggleAddonLauncherPopover(_ sender: Any?) {
        if let pop = addonLauncherPopover, pop.isShown {
            pop.performClose(sender)
            return
        }
        let vc = addonLauncherPopoverVC ?? AddonLauncherPopoverController(
            onLaunchPlugin: { [weak self] plugin in
                self?.addonLauncherPopover?.performClose(nil)
                self?.executePluginByID(plugin.id)
            },
            onManageAddons: { [weak self] in
                self?.addonLauncherPopover?.performClose(nil)
                self?.showSettingsCategory(11)
            },
            onExportDevSkill: { [weak self] in
                self?.addonLauncherPopover?.performClose(nil)
                self?.showSettingsCategory(11, searchQuery: "SKILL.md")
            },
            onConfigChanged: { [weak self] in
                let latest = ThemeConfig.load()
                self?.theme = latest
                self?.onThemeUpdated?(latest)
            },
            onPreferredSizeChanged: { [weak self] newSize in
                if let pop = self?.addonLauncherPopover, pop.isShown {
                    pop.contentSize = newSize
                }
            }
        )
        addonLauncherPopoverVC = vc
        vc.loadViewIfNeeded()
        vc.reloadAddons()

        let pop = addonLauncherPopover ?? NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentViewController = vc
        pop.contentSize = vc.preferredContentSize
        addonLauncherPopover = pop

        // 优先使用 macOS 原生 NSToolbarItem 锚定（精准指向「插件」按钮下方，不遮挡工具栏且兼容透明标题栏与溢出菜单）
        if let toolbarItem = (sender as? NSToolbarItem)
            ?? window?.toolbar?.items.first(where: { $0.itemIdentifier.rawValue == "addonLauncher" }) {
            pop.show(relativeTo: toolbarItem)
            return
        }
        if let viewSender = sender as? NSView, viewSender.window === self.window {
            pop.show(relativeTo: viewSender.bounds, of: viewSender, preferredEdge: .maxY)
            return
        }
        if let contentView = window?.contentView {
            let topInset = contentView.safeAreaInsets.top
            let anchorY = max(0, contentView.bounds.height - topInset - 4)
            let anchorRect = NSRect(x: max(12, contentView.bounds.width - 120), y: anchorY, width: 32, height: 4)
            pop.show(relativeTo: anchorRect, of: contentView, preferredEdge: .minY)
        }
    }

    @objc private func toggleToolbarInlineAddons(_ sender: Any?) {
        let updated = ThemeConfig.update { $0.toolbarInlineAddonsExpanded.toggle() }
        self.theme = updated
        onThemeUpdated?(updated)
        guard let toolbar = window?.toolbar else { return }
        let enabledIDs = PluginManager.shared.plugins(includeDisabled: false).map(\.id)
        let pinned = theme.favoriteAddonIDs.isEmpty ? enabledIDs : theme.favoriteAddonIDs.filter { enabledIDs.contains($0) }
        let split = AddonLauncherState.visibleInlineToolbarAddonIDs(
            allPinnedIDs: pinned,
            expanded: theme.toolbarInlineAddonsExpanded,
            maxVisible: theme.toolbarInlineAddonMaxVisible
        )
        let visibleSet = Set(split.visible.map { "\(Self.addonToolbarPrefix)\($0)" })
        // 收起超出上限的平铺插件，或展开补齐
        for idx in stride(from: toolbar.items.count - 1, through: 0, by: -1) {
            let id = toolbar.items[idx].itemIdentifier.rawValue
            if id.hasPrefix(Self.addonToolbarPrefix), !visibleSet.contains(id) {
                toolbar.removeItem(at: idx)
            }
        }
        if theme.toolbarInlineAddonsExpanded {
            let existing = Set(toolbar.items.map { $0.itemIdentifier.rawValue })
            let anchorIdx = toolbar.items.firstIndex(where: { $0.itemIdentifier.rawValue == "addonInlineToggle" }) ?? toolbar.items.count
            var insertAt = anchorIdx
            for pid in split.visible {
                let raw = "\(Self.addonToolbarPrefix)\(pid)"
                if !existing.contains(raw) {
                    toolbar.insertItem(withItemIdentifier: NSToolbarItem.Identifier(raw), at: insertAt)
                    insertAt += 1
                }
            }
        }
    }

    @objc private func runAddonFromMenuItem(_ sender: NSMenuItem) {
        guard let pluginID = sender.representedObject as? String else { return }
        executePluginByID(pluginID)
    }

    @objc private func runAddonFromToolbar(_ sender: NSToolbarItem) {
        let rawID = sender.itemIdentifier.rawValue
        guard rawID.hasPrefix(Self.addonToolbarPrefix) else { return }
        let pluginID = String(rawID.dropFirst(Self.addonToolbarPrefix.count))
        executePluginByID(pluginID)
    }

    private func executePluginByID(_ pluginID: String) {
        if pluginID == PrismBuiltInAIAddonInstaller.addonID {
            showAIAssistant()
            return
        }
        if pluginID == VisionAddonBridge.addonID {
            showSmartVisualClassify()
            return
        }
        guard let plugin = PluginManager.shared.plugin(id: pluginID, includeDisabled: false) else {
            statusLabel.stringValue = L("该 Addon 未启用或已卸载", "This Addon is disabled or uninstalled")
            return
        }
        let pane = activePaneController()
        let selectedURLs = pane.selectedFileItems().filter { $0.archivePath == nil }.map(\.url)
        let dir = pane.currentURL
        AddonExecutionCoordinator.runActionPlugin(
            plugin,
            selectedURLs: selectedURLs,
            currentDirectory: dir,
            hostWindow: self.window,
            onTaskProgress: { [weak self] item in
                self?.statusTaskStrip.upsertTask(item)
            },
            onStatusText: { [weak self] text in
                self?.statusLabel.stringValue = text
            },
            onRefreshRequested: { [weak self] in
                self?.leftPane.refresh()
                self?.rightPane?.refresh()
            }
        )
    }

    @objc private func showJunkCleanerFromToolbar() {
        showJunkCleaner(initialTab: 0)
    }

    @objc private func showConnectServerSheetFromToolbar() {
        showConnectServerSheet()
    }
}

/// 可开关分界线的 SplitView（保留 1pt 拖拽热区；开启时绘制克制的主题自适应 1px 细线，关闭时完全隐形）
@MainActor
internal final class PrismSplitView: NSSplitView {
    var showsDividerLine: Bool = true {
        didSet {
            if showsDividerLine != oldValue {
                needsDisplay = true
            }
        }
    }
    override var dividerThickness: CGFloat { 1.0 }
    override var dividerColor: NSColor { .clear }
    override func drawDivider(in rect: NSRect) {
        guard showsDividerLine else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let lineColor = isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.14)
        lineColor.setFill()
        rect.fill()
    }
}

/// 真彩色主题渐变与顶部强调色细线背景层（让每个预设主题呈现鲜明且协调的视觉氛围）
@MainActor
private final class PrismThemeBackdropView: NSView {
    private let gradientLayer = CAGradientLayer()
    private let accentLineLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        gradientLayer.startPoint = CGPoint(x: 0.0, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.0)
        layer?.addSublayer(gradientLayer)
        layer?.addSublayer(accentLineLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        accentLineLayer.frame = CGRect(x: 0, y: max(0, bounds.height - 2), width: bounds.width, height: 2)
        CATransaction.commit()
    }

    func apply(palette: ThemePalette, effectiveAlpha: CGFloat) {
        if palette.isNativeSystem {
            isHidden = true
            return
        }
        isHidden = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.colors = [
            palette.topColor.withAlphaComponent(effectiveAlpha).cgColor,
            palette.bottomColor.withAlphaComponent(effectiveAlpha).cgColor
        ]
        accentLineLayer.backgroundColor = palette.accentColor.withAlphaComponent(0.75).cgColor
        CATransaction.commit()
    }
}

/// 支持双击顶部标题栏/工具栏空白区域一键 Fill 填充窗口（非全屏）并支持原生全屏的主窗口
@MainActor
private final class PrismMainWindow: NSWindow {
    private var preFillFrame: NSRect?

    func fillWindowIfNeeded() {
        guard !styleMask.contains(.fullScreen) else { return }
        guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return }
        preFillFrame = frame
        setFrame(visible, display: true, animate: false)
    }

    func toggleFillWindow() {
        guard !styleMask.contains(.fullScreen) else { return }
        guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let isAlreadyFilled = abs(frame.origin.x - visible.origin.x) <= 8
            && abs(frame.origin.y - visible.origin.y) <= 8
            && abs(frame.size.width - visible.size.width) <= 8
            && abs(frame.size.height - visible.size.height) <= 8
        if isAlreadyFilled, let saved = preFillFrame {
            preFillFrame = nil
            setFrame(saved, display: true, animate: true)
        } else {
            preFillFrame = frame
            setFrame(visible, display: true, animate: true)
        }
    }

    private func isInteractiveToolbarControl(at windowPoint: NSPoint) -> Bool {
        guard let themeFrame = contentView?.superview,
              let hit = themeFrame.hitTest(windowPoint) else {
            return false
        }
        var cursor: NSView? = hit
        for _ in 0..<4 {
            guard let v = cursor else { break }
            if v is NSButton || v is NSSegmentedControl || v is NSSearchField || v is NSPopUpButton {
                return true
            }
            if let tf = v as? NSTextField, tf.isEditable {
                return true
            }
            cursor = v.superview
        }
        return false
    }

    // 原生接管 QuickLook 响应链控制权，确保点击主窗口切换文件或按方向键时 QLPreviewPanel 绝不解绑 dataSource/delegate
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = UltraPreviewCoordinator.shared
        panel.delegate = UltraPreviewCoordinator.shared
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        // 面板真正关闭或交出控制权且不可见时清理本地事件监听与临时解包文件
        if panel?.isVisible != true {
            UltraPreviewCoordinator.shared.handleQuickLookDidClose()
        }
    }

    override func sendEvent(_ event: NSEvent) {
        // 当焦点临时落在 QuickLook 或媒体预览浮窗上时，单击主窗口任意文件项直接 1 次切回焦点并穿透派发点击事件
        if event.type == .leftMouseDown,
           !isKeyWindow,
           attachedSheet == nil,
           NSApp.isActive,
           UltraPreviewCoordinator.shared.isPreviewPanelKeyWindow {
            makeKey()
        }
        if event.type == .leftMouseDown,
           event.clickCount == 2,
           !styleMask.contains(.fullScreen),
           event.locationInWindow.y > contentLayoutRect.maxY,
           !isInteractiveToolbarControl(at: event.locationInWindow) {
            toggleFillWindow()
            return
        }
        super.sendEvent(event)
    }
}
