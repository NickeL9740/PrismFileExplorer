import Foundation
import AppKit
import Quartz
import PrismCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var windows: [MainWindowController] = []
    private var theme = ThemeConfig.load()
    private var keybindings = KeybindingConfig.load()
    private var statusItem: NSStatusItem?

    // 动态菜单引用（打开菜单时实时同步撤销/重做操作名、勾选状态、分组/排序子菜单与最近访问目录）
    private weak var editMenuRef: NSMenu?
    private weak var undoMenuItem: NSMenuItem?
    private weak var redoMenuItem: NSMenuItem?
    private weak var viewMenuRef: NSMenu?
    private weak var groupBySubmenuRef: NSMenu?
    private weak var sortBySubmenuRef: NSMenu?
    private weak var recentFoldersSubmenuRef: NSMenu?
    private weak var statusMenuRef: NSMenu?
    private weak var statusPasteQueueItem: NSMenuItem?

    private weak var viewGridItem: NSMenuItem?
    private weak var viewListItem: NSMenuItem?
    private weak var viewColumnItem: NSMenuItem?
    private weak var viewGalleryItem: NSMenuItem?
    private weak var useGroupsItem: NSMenuItem?
    private weak var previewPaneItem: NSMenuItem?
    private weak var showcaseModeItem: NSMenuItem?
    private var notificationObservers: [NSObjectProtocol] = []

    public func applicationDidFinishLaunching(_ notification: Notification) {
        LocalizationManager.shared.setLanguage(theme.appLanguage)
        setupMainMenu()
        // 向 macOS 系统注册原生 Services 发送类型（仅文件类型 fileURL + NSFilenamesPboardType，避免纯文本服务污染）并后台预热快速操作缓存
        NSApp.registerServicesMenuSendTypes(SystemIntegrationService.serviceSendTypes, returnTypes: [])
        SystemIntegrationService.refreshQuickActionsCache(force: true)

        notificationObservers.append(
            NotificationCenter.default.addObserver(forName: KeybindingConfig.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.keybindings = KeybindingConfig.load()
                    self.setupMainMenu()
                }
            }
        )
        notificationObservers.append(
            NotificationCenter.default.addObserver(forName: LocalizationManager.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.setupMainMenu()
                    self.updateStatusBarItem()
                }
            }
        )
        ClipboardHistoryService.shared.applySettings(
            maxEntries: theme.clipboardMaxEntries,
            maxImageMB: theme.clipboardMaxImageMB,
            ignoreSensitiveApps: theme.clipboardIgnoreSensitiveApps,
            preserveRichText: theme.clipboardPreserveRichText,
            autoOCRImages: theme.clipboardAutoOCRImages,
            autoExpireHours: theme.clipboardAutoExpireHours,
            useKeychainKey: theme.clipboardUseKeychainKey
        )
        if theme.clipboardMonitoringEnabled {
            ClipboardHistoryService.shared.startMonitoring()
        }
        NotchClipboardController.shared.setEnabled(theme.clipboardNotchUIEnabled)
        updateStatusBarItem()
        PrismBuiltInAIAddonInstaller.ensureUpToDateIfInstalled()
        VisionAddonBridge.ensureCLIUpToDateIfInstalled()

        // 若用户开启了可逆默认文件浏览器模式，启动时自动激活接管
        if theme.useAsDefaultFileBrowser {
            _ = SystemIntegrationService.setAsDefaultFileBrowser(true)
        }

        // 启动时静默收紧遗留缓存 SQLite 数据库及 WAL/SHM 权限至 0600，防止同机其他账户读取历史缓存
        tightenLegacyCacheDatabasePermissions()

        // 启动时后台主动迁移遗留明文 AI 配置与会话记录至 PrismCryptoVault 密文存储（幂等）
        // 同时若本地已存在旧版 v1 全盘路径索引库，则在后台低优先级自动完成 v1→v2 压缩迁移与 VACUUM 瘦身（无库时不创建）
        DispatchQueue.global(qos: .utility).async {
            _ = try? PrismCryptoVault.shared.migratePlaintextFileIfNeeded(
                at: AIAgentConfig.configFileURL,
                addonID: PrismBuiltInAIAddonInstaller.addonID,
                aadContext: AIAgentConfig.vaultAADContext
            )
            _ = try? PrismCryptoVault.shared.migratePlaintextFileIfNeeded(
                at: AIHarnessSessionStore.shared.storeFileURL,
                addonID: PrismBuiltInAIAddonInstaller.addonID,
                aadContext: AIHarnessSessionStore.vaultAADContext
            )
            if FileManager.default.fileExists(atPath: EverythingIndexService.defaultDatabaseURL.path) {
                _ = EverythingIndexService.shared.schemaVersion
            }
        }

        // 注册零权限 Carbon 全局快捷键：⌥Space 呼出快速搜索，⇧⌘V / ⌃V 呼出剪贴板历史
        GlobalHotkeyManager.shared.onQuickSearch = { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            let wc = self.activeWC() ?? self.openNewWindow(at: FileManager.default.homeDirectoryForCurrentUser)
            wc.showCommandPalette()
        }
        GlobalHotkeyManager.shared.onClipboardHistory = { [weak self] in
            if self?.theme.clipboardNotchUIEnabled == true {
                NotchClipboardController.shared.toggleExpanded()
            } else {
                ClipboardPopover.shared.toggleAtCursor()
            }
        }
        FeatureDiscoveryManager.shared.onOpenSettings = { [weak self] catIndex, query in
            guard let self else { return }
            let wc = self.activeWC() ?? self.openNewWindow(at: FileManager.default.homeDirectoryForCurrentUser)
            wc.showSettingsCategory(catIndex, searchQuery: query)
        }
        GlobalHotkeyManager.shared.registerDefaults(enableControlVClipboard: theme.enableGlobalClipboardHotkey, preset: theme.globalClipboardHotkeyPreset, customShortcut: theme.customGlobalClipboardHotkey)

        // 按启动配置恢复目录与多标签页
        let startupURLs = theme.resolvedStartupURLs()
        if let first = startupURLs.first {
            let mainWC = openNewWindow(at: first)
            for extra in startupURLs.dropFirst() {
                openNewWindow(at: extra, asTabOf: mainWC.window)
            }
        } else {
            openNewWindow(at: FileManager.default.homeDirectoryForCurrentUser)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    public func applicationWillTerminate(_ notification: Notification) {
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        notificationObservers.removeAll()
        // 退出前统一注销全局热键、停止剪贴板监听、回收全部窗口 PTY/子窗与 iOS FUSE 挂载
        GlobalHotkeyManager.shared.unregisterAll()
        ClipboardHistoryService.shared.stopMonitoring()
        NotchClipboardController.shared.stop()
        AddonPanelWindowController.closeAllPanels()
        AddonVaultServer.shared.stop()
        persistOpenSessionTabs()
        for w in windows {
            w.prepareForTermination()
        }
        IOSDeviceService.unmountAllTrackedMounts()
        ClipboardHistoryService.shared.flushSaveSync()
        ArchiveService.cleanAllPreviewCaches()
        let tmpDir = FileManager.default.temporaryDirectory
        if let items = try? FileManager.default.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent.hasPrefix("PrismArchiveSession-") {
                try? FileManager.default.removeItem(at: item)
            }
        }
        let latestTheme = ThemeConfig.load()
        if latestTheme.useAsDefaultFileBrowser && latestTheme.restoreSystemViewerOnQuit {
            SystemIntegrationService.restoreSystemDefaultFileViewer()
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 保持驻留以便秒开，同时在所有窗口关闭后深度释放内存至 <100MB
        false
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            let urls = theme.resolvedStartupURLs()
            if let first = urls.first {
                let mainWC = openNewWindow(at: first)
                for extra in urls.dropFirst() {
                    openNewWindow(at: extra, asTabOf: mainWC.window)
                }
            } else {
                openNewWindow(at: FileManager.default.homeDirectoryForCurrentUser)
            }
        }
        return true
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }

        var addonURLs: [URL] = []
        var orderedDirs: [URL] = []
        var revealMap: [URL: [URL]] = [:]

        for rawURL in urls {
            let std = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: std.path, isDirectory: &isDir)
            if exists && !isDir.boolValue && std.pathExtension.lowercased() == "prismaddon" {
                addonURLs.append(std)
                continue
            }
            let isRealFolder = exists && isDir.boolValue && !NSWorkspace.shared.isFilePackage(atPath: std.path)
            let dir: URL
            if isRealFolder {
                dir = std
            } else {
                dir = std.deletingLastPathComponent().standardizedFileURL
                revealMap[dir, default: []].append(std)
            }
            if !orderedDirs.contains(dir) {
                orderedDirs.append(dir)
            }
        }

        for dir in orderedDirs {
            let targetWC: MainWindowController
            if let existing = windows.first(where: { $0.currentDirectory().standardizedFileURL == dir }) {
                targetWC = existing
            } else if let baseWin = activeWC()?.window {
                targetWC = openNewWindow(at: dir, asTabOf: baseWin)
            } else {
                targetWC = openNewWindow(at: dir)
            }
            targetWC.window?.makeKeyAndOrderFront(nil)
            if let files = revealMap[dir], !files.isEmpty {
                targetWC.activePaneController().reveal(urls: files, in: dir)
            }
        }
        NSApp.activate(ignoringOtherApps: true)

        for addonURL in addonURLs {
            Self.presentAddonInstallPrompt(for: addonURL, anchorWindow: activeWC()?.window)
        }
    }

    private struct PendingAddonInstallRequest {
        let addonURL: URL
        let anchorWindow: NSWindow?
        let onInstalled: ((PrismPluginManifest) -> Void)?
    }
    private static var pendingAddonInstallQueue: [PendingAddonInstallRequest] = []
    private static var isPresentingAddonInstall = false

    private static func drainNextAddonInstallIfNeeded() {
        guard !isPresentingAddonInstall, !pendingAddonInstallQueue.isEmpty else { return }
        let next = pendingAddonInstallQueue.removeFirst()
        isPresentingAddonInstall = true
        presentSingleAddonInstallPrompt(next)
    }

    /// 统一的 `.prismaddon` 安装确认弹窗（不可变 SHA-256 暂存消除 TOCTOU，串行队列防多包叠加 sheet）
    public static func presentAddonInstallPrompt(
        for addonURL: URL,
        anchorWindow: NSWindow? = nil,
        onInstalled: ((PrismPluginManifest) -> Void)? = nil
    ) {
        pendingAddonInstallQueue.append(PendingAddonInstallRequest(addonURL: addonURL, anchorWindow: anchorWindow, onInstalled: onInstalled))
        drainNextAddonInstallIfNeeded()
    }

    private static func presentSingleAddonInstallPrompt(_ req: PendingAddonInstallRequest) {
        let addonURL = req.addonURL
        let anchorWindow = req.anchorWindow
        let onInstalled = req.onInstalled
        Task.detached(priority: .userInitiated) {
            let inspectResult: Result<PluginManager.StagedAddonPackage, Error>
            do {
                let staged = try PluginManager.shared.stageAndInspectAddonPackage(at: addonURL)
                inspectResult = .success(staged)
            } catch {
                inspectResult = .failure(error)
            }

            await MainActor.run {
                let finishAndNext: () -> Void = {
                    Self.isPresentingAddonInstall = false
                    Self.drainNextAddonInstallIfNeeded()
                }
                let staged: PluginManager.StagedAddonPackage
                switch inspectResult {
                case .success(let s):
                    staged = s
                case .failure(let error):
                    let errAlert = NSAlert()
                    errAlert.alertStyle = .warning
                    errAlert.messageText = L("无法识别 Prism 插件包", "Unrecognized Prism Addon Package")
                    errAlert.informativeText = "\(addonURL.lastPathComponent)\n\n\(error.localizedDescription)"
                    errAlert.addButton(withTitle: L("好", "OK"))
                    if let win = anchorWindow {
                        errAlert.beginSheetModal(for: win) { _ in finishAndNext() }
                    } else {
                        errAlert.runModal()
                        finishAndNext()
                    }
                    return
                }

                let manifest = staged.manifest
                let existing = PluginManager.shared.plugin(id: manifest.id, includeDisabled: true)
                let isUpdate = (existing != nil)
                let confirm = NSAlert()
                confirm.alertStyle = .warning
                if let docIcon = ThumbnailCacheDB.prismAddonDocIcon {
                    confirm.icon = docIcon
                }
                let safeName = AddonPanelSecurityPolicy.sanitizeDisplayText(manifest.name, maxLength: 120)
                let safeID = AddonPanelSecurityPolicy.sanitizeDisplayText(manifest.id, maxLength: 80)
                let safeVersion = AddonPanelSecurityPolicy.sanitizeDisplayText(manifest.version, maxLength: 40)
                confirm.messageText = isUpdate
                    ? L("更新 Prism 插件「\(safeName)」？", "Update Prism Addon \"\(safeName)\"?")
                    : L("安装 Prism 插件「\(safeName)」？", "Install Prism Addon \"\(safeName)\"?")
                let authorText = (manifest.author?.trimmingCharacters(in: .whitespacesAndNewlines))
                    .flatMap { $0.isEmpty ? nil : AddonPanelSecurityPolicy.sanitizeDisplayText($0, maxLength: 120) } ?? L("未知", "Unknown")
                var capsList: [String] = []
                if manifest.supports(.action) { capsList.append("action") }
                if manifest.supports(.preview) { capsList.append("preview") }
                if manifest.supports(.column) { capsList.append("column") }
                if capsList.isEmpty { capsList.append(manifest.kind.rawValue) }
                let shaShort = staged.sha256Hex.isEmpty ? L("无", "N/A") : String(staged.sha256Hex.prefix(16))
                let safeExecs = staged.declaredExecutables.map { AddonPanelSecurityPolicy.sanitizeDisplayText($0, maxLength: 120) }
                let defaultPolicy = AddonPermissionPolicy()
                let defaultPermText = L("\(defaultPolicy.level.displayName)（默认禁网，安装后可在设置中调整）", "\(defaultPolicy.level.displayName) (network disabled by default, adjustable in Settings)")
                var details: [String] = [
                    L("标识符：\(safeID)", "ID: \(safeID)"),
                    isUpdate
                        ? L("版本：v\(existing?.version ?? "?") → v\(safeVersion)", "Version: v\(existing?.version ?? "?") → v\(safeVersion)")
                        : L("版本：v\(safeVersion)", "Version: v\(safeVersion)"),
                    L("作者：\(authorText)", "Author: \(authorText)"),
                    L("能力槽：\(capsList.joined(separator: ", "))", "Capabilities: \(capsList.joined(separator: ", "))"),
                    L("声明可执行脚本：\(safeExecs.joined(separator: ", "))", "Declared Executables: \(safeExecs.joined(separator: ", "))"),
                    L("默认权限等级：\(defaultPermText)", "Default Permission Level: \(defaultPermText)"),
                    L("包校验 SHA-256（前 16 位）：\(shaShort)", "Package SHA-256 (first 16): \(shaShort)")
                ]
                let safeDesc = AddonPanelSecurityPolicy.sanitizeDisplayText(manifest.description, maxLength: 320)
                if !safeDesc.isEmpty {
                    details.append(L("说明：\(safeDesc)", "Description: \(safeDesc)"))
                }
                details.append(L("⚠️ 风险提示：第三方插件包含未经过 Apple 公证（Notarization）的本地脚本或二进制程序，仅在您确认来源可信时继续。Prism 将严格安装本次已校验的不可变暂存副本。", "⚠️ Risk notice: Third-party Addons contain unnotarized local scripts or binaries. Only install from trusted sources. Prism installs strictly from this verified immutable staged copy."))
                confirm.informativeText = details.joined(separator: "\n")
                confirm.addButton(withTitle: isUpdate ? L("更新插件", "Update Addon") : L("安装插件", "Install Addon"))
                confirm.addButton(withTitle: L("取消", "Cancel"))

                let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
                    guard response == .alertFirstButtonReturn else {
                        staged.cleanup()
                        finishAndNext()
                        return
                    }
                    Task.detached(priority: .userInitiated) {
                        let installResult: Result<PrismPluginManifest, Error>
                        do {
                            let installed = try PluginManager.shared.installStagedAddon(staged)
                            installResult = .success(installed)
                        } catch {
                            installResult = .failure(error)
                        }
                        await MainActor.run {
                            switch installResult {
                            case .success(let installed):
                                onInstalled?(installed)
                                let okAlert = NSAlert()
                                okAlert.alertStyle = .informational
                                if let docIcon = ThumbnailCacheDB.prismAddonDocIcon {
                                    okAlert.icon = docIcon
                                }
                                okAlert.messageText = isUpdate
                                    ? L("已更新插件「\(installed.name)」(v\(installed.version))", "Updated Addon \"\(installed.name)\" (v\(installed.version))")
                                    : L("已安装插件「\(installed.name)」(v\(installed.version))", "Installed Addon \"\(installed.name)\" (v\(installed.version))")
                                okAlert.informativeText = L("插件已就绪，现在即可在右键菜单或设置 → Addon 插件中心中使用。", "Ready to use from the context menu or Settings → Addon Center.")
                                okAlert.addButton(withTitle: L("好", "OK"))
                                if let win = anchorWindow {
                                    okAlert.beginSheetModal(for: win) { _ in finishAndNext() }
                                } else {
                                    okAlert.runModal()
                                    finishAndNext()
                                }
                            case .failure(let error):
                                let failAlert = NSAlert()
                                failAlert.alertStyle = .critical
                                failAlert.messageText = L("安装插件失败", "Failed to Install Addon")
                                failAlert.informativeText = error.localizedDescription
                                failAlert.addButton(withTitle: L("好", "OK"))
                                if let win = anchorWindow {
                                    failAlert.beginSheetModal(for: win) { _ in finishAndNext() }
                                } else {
                                    failAlert.runModal()
                                    finishAndNext()
                                }
                            }
                        }
                    }
                }

                if let win = anchorWindow {
                    confirm.beginSheetModal(for: win, completionHandler: handleResponse)
                } else {
                    handleResponse(confirm.runModal())
                }
            }
        }
    }

    private func persistOpenSessionTabs() {
        let paths = windows.map { $0.currentDirectory().path }
        guard !paths.isEmpty else { return }
        theme = ThemeConfig.update { $0.lastSessionTabPaths = paths }
    }

    @discardableResult
    public func openNewWindow(at url: URL, asTabOf parent: NSWindow? = nil) -> MainWindowController {
        ClipboardHistoryService.shared.setIdleMode(false)
        theme = ThemeConfig.load()
        let wc = MainWindowController(initialURL: url, theme: theme, keybindings: keybindings)
        wc.onRequestNewTab = { [weak self] baseWin, dirURL in
            self?.openNewWindow(at: dirURL, asTabOf: baseWin)
        }
        wc.onThemeUpdated = { [weak self, weak wc] updated in
            guard let self, let wc else { return }
            self.theme = updated
            ClipboardHistoryService.shared.applySettings(
                maxEntries: updated.clipboardMaxEntries,
                maxImageMB: updated.clipboardMaxImageMB,
                ignoreSensitiveApps: updated.clipboardIgnoreSensitiveApps,
                preserveRichText: updated.clipboardPreserveRichText,
                autoOCRImages: updated.clipboardAutoOCRImages,
                autoExpireHours: updated.clipboardAutoExpireHours,
                useKeychainKey: updated.clipboardUseKeychainKey
            )
            self.updateStatusBarItem()
            NotchClipboardController.shared.setEnabled(updated.clipboardNotchUIEnabled)
            GlobalHotkeyManager.shared.registerDefaults(enableControlVClipboard: updated.enableGlobalClipboardHotkey, preset: updated.globalClipboardHotkeyPreset, customShortcut: updated.customGlobalClipboardHotkey)
            for w in self.windows where w !== wc {
                w.applyTheme(updated, shouldRefreshPanes: true)
            }
        }
        wc.onWindowClosed = { [weak self] closed in
            guard let self else { return }
            // 在移除前保存最后一次打开的标签页路径
            self.persistOpenSessionTabs()
            self.windows.removeAll { $0 === closed }
            if self.windows.isEmpty {
                ClipboardHistoryService.shared.setIdleMode(true)
                if self.theme.autoPurgeOnAllWindowsClosed {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self, self.windows.isEmpty else { return }
                        _ = MemoryManager.shared.purgeMemory(aggressive: true)
                    }
                }
            } else {
                MemoryManager.shared.scheduleGentleTrim(delaySeconds: 5.0)
            }
        }
        windows.append(wc)
        if let parent, let newWin = wc.window {
            parent.addTabbedWindow(newWin, ordered: .above)
            newWin.makeKeyAndOrderFront(nil)
        } else {
            wc.window?.center()
            wc.showWindow(nil)
        }
        return wc
    }

    private func activeWC() -> MainWindowController? {
        if let key = NSApp.keyWindow, let match = windows.first(where: { $0.window === key }) {
            return match
        }
        return windows.last
    }

    /// 判断当前第一响应者是否为文本输入框/搜索框（NSTextView / NSTextField 编辑器）
    private var isEditingTextInput: Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        return responder is NSTextView || responder is NSText
    }

    /// 判断 QuickLook 或自研媒体预览浮窗当前是否处于可见状态
    private var isQuickLookOrMediaPreviewVisible: Bool {
        let qlVisible = QLPreviewPanel.sharedPreviewPanelExists() && (QLPreviewPanel.shared()?.isVisible ?? false)
        return qlVisible || MediaPlayerPreviewPanel.shared.isVisible
    }

    /// 当焦点位于文本输入框、或当前 keyWindow 并非主文件窗口（如 NSOpenPanel/NSSavePanel/附着 Sheet/设置弹窗）时，交还系统响应链处理 ⌘C/⌘V/⌘X/⌘A/⌘Z
    private var shouldForwardEditActionToResponderChain: Bool {
        if isEditingTextInput { return true }
        guard let keyWin = NSApp.keyWindow else { return true }
        return !windows.contains { $0.window === keyWin }
    }

    private func addMenuItem(
        to menu: NSMenu,
        title: String,
        action: Selector?,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [.command],
        symbolName: String? = nil,
        representedObject: Any? = nil
    ) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: keyEquivalent)
        if !keyEquivalent.isEmpty {
            item.keyEquivalentModifierMask = modifiers
        }
        if let symbolName, let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            img.isTemplate = true
            item.image = img
        }
        item.representedObject = representedObject
        return item
    }

    private func addBoundMenuItem(
        to menu: NSMenu,
        title: String,
        action: Selector?,
        command: PrismActionID,
        symbolName: String? = nil
    ) -> NSMenuItem {
        let sc = keybindings.shortcut(for: command)
        return addMenuItem(
            to: menu,
            title: title,
            action: action,
            keyEquivalent: sc.menuKeyEquivalent,
            modifiers: sc.modifierMask,
            symbolName: symbolName
        )
    }

    // MARK: - Menu Bar
    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let upArrowKey = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let deleteKey = "\u{08}"

        // 1. Prism App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        _ = addMenuItem(to: appMenu, title: L("关于 Prism", "About Prism"), action: #selector(menuAboutPrism))
        _ = addMenuItem(to: appMenu, title: L("检查更新…", "Check for Updates…"), action: #selector(menuCheckForUpdates))
        appMenu.addItem(.separator())
        _ = addMenuItem(to: appMenu, title: L("偏好设置与自定义…", "Settings…"), action: #selector(menuSettings), keyEquivalent: ",")
        _ = addBoundMenuItem(to: appMenu, title: L("立即释放内存缓存", "Purge Memory Cache Now"), action: #selector(menuPurgeMemory), command: .purgeMemory)
        appMenu.addItem(.separator())
        let servicesTitle = L("服务", "Services")
        let servicesItem = NSMenuItem(title: servicesTitle, action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: servicesTitle)
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("退出 Prism", "Quit Prism"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // 2. 文件 (File)
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: L("文件", "File"))
        _ = addMenuItem(to: fileMenu, title: L("新建窗口", "New Window"), action: #selector(menuNewWindow), keyEquivalent: "n")
        _ = addBoundMenuItem(to: fileMenu, title: L("新建文件夹", "New Folder"), action: #selector(menuNewFolder), command: .newFolder)
        _ = addMenuItem(to: fileMenu, title: L("用所选项目新建文件夹", "New Folder with Selection"), action: #selector(menuNewFolderWithSelection), keyEquivalent: "n", modifiers: [.command, .control])
        _ = addBoundMenuItem(to: fileMenu, title: L("新建标签页", "New Tab"), action: #selector(menuNewTab), command: .newTab)
        _ = addBoundMenuItem(to: fileMenu, title: L("新建空白文件…", "New File…"), action: #selector(menuNewFile), command: .newFile)
        fileMenu.addItem(.separator())
        _ = addBoundMenuItem(to: fileMenu, title: L("打开", "Open"), action: #selector(menuOpenSelected), command: .openSelected)
        _ = addMenuItem(to: fileMenu, title: L("在新标签页中打开", "Open in New Tab"), action: #selector(menuOpenInNewTab))
        fileMenu.addItem(withTitle: L("关闭窗口", "Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenu.addItem(.separator())
        _ = addBoundMenuItem(to: fileMenu, title: L("详细属性", "Get Info"), action: #selector(menuInspector), command: .showInspector)
        _ = addMenuItem(to: fileMenu, title: L("显示汇总简介", "Get Summary Info"), action: #selector(menuSummaryInspector), keyEquivalent: "i", modifiers: [.command, .control])
        _ = addMenuItem(to: fileMenu, title: L("锁定 / 解锁", "Lock / Unlock"), action: #selector(menuToggleLock))
        _ = addMenuItem(to: fileMenu, title: L("重命名 (F2)", "Rename (F2)"), action: #selector(menuRenameSelected))
        _ = addBoundMenuItem(to: fileMenu, title: L("批量重命名…", "Batch Rename…"), action: #selector(menuBatchRename), command: .batchRename)
        _ = addMenuItem(to: fileMenu, title: L("压缩为 ZIP", "Compress to ZIP"), action: #selector(menuCompressZip))
        _ = addMenuItem(to: fileMenu, title: L("制作副本", "Duplicate"), action: #selector(menuDuplicate), keyEquivalent: "d")
        _ = addMenuItem(to: fileMenu, title: L("制作替身", "Make Alias"), action: #selector(menuCreateAlias), keyEquivalent: "a", modifiers: [.command, .control])
        _ = addMenuItem(to: fileMenu, title: L("快速查看", "Quick Look"), action: #selector(menuQuickLook), keyEquivalent: "y")
        _ = addMenuItem(to: fileMenu, title: L("共享…", "Share…"), action: #selector(menuShareSelected))
        _ = addBoundMenuItem(to: fileMenu, title: L("打印…", "Print…"), action: #selector(menuPrintSelected), command: .printSelected)
        fileMenu.addItem(.separator())
        _ = addMenuItem(to: fileMenu, title: L("显示原身", "Show Original"), action: #selector(menuRevealOriginal), keyEquivalent: "r", modifiers: [.command, .control])
        _ = addMenuItem(to: fileMenu, title: L("添加到侧边栏", "Add to Sidebar"), action: #selector(menuAddToSidebar), keyEquivalent: "t", modifiers: [.command, .control])
        fileMenu.addItem(.separator())
        _ = addMenuItem(to: fileMenu, title: L("移至废纸篓", "Move to Trash"), action: #selector(menuMoveToTrash), keyEquivalent: deleteKey, modifiers: [.command])
        _ = addMenuItem(to: fileMenu, title: L("立即永久删除…", "Delete Immediately…"), action: #selector(menuPermanentDelete), keyEquivalent: deleteKey, modifiers: [.command, .option])
        _ = addMenuItem(to: fileMenu, title: L("清倒废纸篓…", "Empty Trash…"), action: #selector(menuEmptyTrash), keyEquivalent: deleteKey, modifiers: [.command, .shift])
        _ = addMenuItem(to: fileMenu, title: L("推出", "Eject"), action: #selector(menuEjectVolume), keyEquivalent: "e")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // 3. 编辑 (Edit)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L("编辑", "Edit"))
        editMenu.delegate = self
        editMenuRef = editMenu
        undoMenuItem = addMenuItem(to: editMenu, title: L("撤销", "Undo"), action: #selector(menuUndo), keyEquivalent: "z")
        redoMenuItem = addMenuItem(to: editMenu, title: L("重做", "Redo"), action: #selector(menuRedo), keyEquivalent: "z", modifiers: [.command, .shift])
        editMenu.addItem(.separator())
        _ = addMenuItem(to: editMenu, title: L("剪切", "Cut"), action: #selector(menuCut), keyEquivalent: "x")
        _ = addMenuItem(to: editMenu, title: L("复制", "Copy"), action: #selector(menuCopy), keyEquivalent: "c")
        _ = addMenuItem(to: editMenu, title: L("复制文件名", "Copy File Names"), action: #selector(menuCopyFilenames), keyEquivalent: "c", modifiers: [.command, .shift, .option])
        _ = addMenuItem(to: editMenu, title: L("粘贴", "Paste"), action: #selector(menuPaste), keyEquivalent: "v")
        _ = addMenuItem(to: editMenu, title: L("将项目移动到此处", "Move Items Here"), action: #selector(menuMovePaste), keyEquivalent: "v", modifiers: [.command, .option])
        _ = addMenuItem(to: editMenu, title: L("全选", "Select All"), action: #selector(menuSelectAll), keyEquivalent: "a")
        _ = addMenuItem(to: editMenu, title: L("反选", "Invert Selection"), action: #selector(menuInvertSelection))
        editMenu.addItem(.separator())
        _ = addBoundMenuItem(to: editMenu, title: L("剪贴板历史", "Clipboard History"), action: #selector(menuClipboard), command: .clipboardHistory)
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // 4. 视图 (View)
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: L("视图", "View"))
        viewMenu.delegate = self
        viewMenuRef = viewMenu

        viewGridItem = addMenuItem(to: viewMenu, title: L("网格视图", "as Icons"), action: #selector(menuViewGrid), keyEquivalent: "1")
        viewListItem = addMenuItem(to: viewMenu, title: L("列表视图", "as List"), action: #selector(menuViewList), keyEquivalent: "2")
        viewColumnItem = addMenuItem(to: viewMenu, title: L("分栏视图", "as Columns"), action: #selector(menuViewColumn), keyEquivalent: "3")
        viewGalleryItem = addMenuItem(to: viewMenu, title: L("画廊视图", "as Gallery"), action: #selector(menuViewGallery), keyEquivalent: "4")
        viewMenu.addItem(.separator())

        useGroupsItem = addBoundMenuItem(to: viewMenu, title: L("使用分组", "Use Groups"), action: #selector(menuToggleUseGroups), command: .toggleGroupByKind)
        let groupByTitle = L("分组方式", "Group By")
        let groupByItem = NSMenuItem(title: groupByTitle, action: nil, keyEquivalent: "")
        let groupBySub = NSMenu(title: groupByTitle)
        groupBySub.delegate = self
        groupBySubmenuRef = groupBySub
        groupByItem.submenu = groupBySub
        viewMenu.addItem(groupByItem)

        let sortByTitle = L("排序方式", "Sort By")
        let sortByItem = NSMenuItem(title: sortByTitle, action: nil, keyEquivalent: "")
        let sortBySub = NSMenu(title: sortByTitle)
        sortBySub.delegate = self
        sortBySubmenuRef = sortBySub
        sortByItem.submenu = sortBySub
        viewMenu.addItem(sortByItem)
        viewMenu.addItem(.separator())

        let tabBarItem = viewMenu.addItem(withTitle: L("显示/隐藏标签页栏", "Show/Hide Tab Bar"), action: #selector(NSWindow.toggleTabBar(_:)), keyEquivalent: "t")
        tabBarItem.keyEquivalentModifierMask = [.command, .shift]
        let allTabsItem = viewMenu.addItem(withTitle: L("显示所有标签页", "Show All Tabs"), action: #selector(NSWindow.toggleTabOverview(_:)), keyEquivalent: "\\")
        allTabsItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(.separator())

        _ = addBoundMenuItem(to: viewMenu, title: L("显示/隐藏侧边栏", "Show/Hide Sidebar"), action: #selector(menuToggleSidebar), command: .toggleSidebar)
        _ = addMenuItem(to: viewMenu, title: L("收起当前目录树分支", "Collapse Current Tree Branch"), action: #selector(menuCollapseCurrentTreeBranch), keyEquivalent: "[", modifiers: [.command, .option])
        _ = addMenuItem(to: viewMenu, title: L("一键收起所有目录树", "Collapse All Tree Branches"), action: #selector(menuCollapseAllTreeBranches), keyEquivalent: "[", modifiers: [.command, .option, .shift])
        previewPaneItem = addMenuItem(to: viewMenu, title: L("显示预览面板", "Show Preview Pane"), action: #selector(menuTogglePreviewPane), keyEquivalent: "p", modifiers: [.command, .shift])
        let toolbarItem = viewMenu.addItem(withTitle: L("显示/隐藏工具栏", "Show/Hide Toolbar"), action: #selector(NSWindow.toggleToolbarShown(_:)), keyEquivalent: "t")
        toolbarItem.keyEquivalentModifierMask = [.command, .option]
        _ = addMenuItem(to: viewMenu, title: L("显示/隐藏顶部地址栏", "Show/Hide Top Address Bar"), action: #selector(menuToggleTopAddressBar))
        _ = addMenuItem(to: viewMenu, title: L("显示/隐藏路径栏", "Show/Hide Path Bar"), action: #selector(menuToggleBottomPathBar), keyEquivalent: "p", modifiers: [.command, .option])
        _ = addMenuItem(to: viewMenu, title: L("显示/隐藏状态栏", "Show/Hide Status Bar"), action: #selector(menuToggleBottomStatusBar), keyEquivalent: "/")
        showcaseModeItem = addMenuItem(to: viewMenu, title: L("一键展示模式（隐藏文件名）", "Presentation Mode (Hide Filenames)"), action: #selector(menuToggleShowcasePrivacyMode), keyEquivalent: "p", modifiers: [.command, .option, .control])
        viewMenu.addItem(.separator())

        viewMenu.addItem(withTitle: L("自定义工具栏…", "Customize Toolbar…"), action: #selector(NSWindow.runToolbarCustomizationPalette(_:)), keyEquivalent: "")
        _ = addMenuItem(to: viewMenu, title: L("显示视图选项", "Show View Options"), action: #selector(menuShowViewOptions), keyEquivalent: "j")
        viewMenu.addItem(.separator())

        _ = addMenuItem(to: viewMenu, title: L("刷新当前目录", "Refresh Current Folder"), action: #selector(menuRefresh), keyEquivalent: "r")
        _ = addMenuItem(to: viewMenu, title: L("复制当前路径 (POSIX)", "Copy Current Path (POSIX)"), action: #selector(menuCopyCurrentPath), keyEquivalent: "c", modifiers: [.command, .option])
        _ = addMenuItem(to: viewMenu, title: L("粘贴路径并直达", "Paste Path & Go"), action: #selector(menuPasteAndGo), keyEquivalent: "g", modifiers: [.command, .option])
        viewMenu.addItem(.separator())
        let fsItem = viewMenu.addItem(withTitle: L("进入全屏幕", "Enter Full Screen"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fsItem.keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // 5. 前往 (Go)
        let goItem = NSMenuItem()
        let goMenu = NSMenu(title: L("前往", "Go"))
        _ = addBoundMenuItem(to: goMenu, title: L("后退", "Back"), action: #selector(menuGoBack), command: .goBack)
        _ = addBoundMenuItem(to: goMenu, title: L("前进", "Forward"), action: #selector(menuGoForward), command: .goForward)
        _ = addBoundMenuItem(to: goMenu, title: L("上层文件夹", "Enclosing Folder"), action: #selector(menuGoEnclosingFolder), command: .goUp)
        _ = addMenuItem(to: goMenu, title: L("在新窗口中打开上层文件夹", "Open Enclosing Folder in New Window"), action: #selector(menuGoEnclosingFolderInNewWindow), keyEquivalent: upArrowKey, modifiers: [.command, .control])
        goMenu.addItem(.separator())

        _ = addMenuItem(to: goMenu, title: L("最近使用", "Recents"), action: #selector(menuGoRecents), keyEquivalent: "f", modifiers: [.command, .shift], symbolName: "clock")
        _ = addMenuItem(to: goMenu, title: L("文稿", "Documents"), action: #selector(menuGoDocuments), keyEquivalent: "o", modifiers: [.command, .shift], symbolName: "doc")
        _ = addMenuItem(to: goMenu, title: L("桌面", "Desktop"), action: #selector(menuGoDesktop), keyEquivalent: "d", modifiers: [.command, .shift], symbolName: "menubar.dock.rectangle")
        _ = addMenuItem(to: goMenu, title: L("下载", "Downloads"), action: #selector(menuGoDownloads), keyEquivalent: "l", modifiers: [.command, .option], symbolName: "arrow.down.circle")
        _ = addMenuItem(to: goMenu, title: L("个人主目录", "Home"), action: #selector(menuGoHome), keyEquivalent: "h", modifiers: [.command, .shift], symbolName: "house")
        _ = addMenuItem(to: goMenu, title: L("资源库", "Library"), action: #selector(menuGoLibrary), keyEquivalent: "l", modifiers: [.command, .shift], symbolName: "building.columns")
        _ = addMenuItem(to: goMenu, title: L("电脑", "Computer"), action: #selector(menuGoComputer), keyEquivalent: "c", modifiers: [.command, .shift], symbolName: "desktopcomputer")
        _ = addMenuItem(to: goMenu, title: L("网络", "Network"), action: #selector(menuGoNetwork), keyEquivalent: "k", modifiers: [.command, .shift], symbolName: "network")
        _ = addMenuItem(to: goMenu, title: L("iCloud 云盘", "iCloud Drive"), action: #selector(menuGoICloud), keyEquivalent: "i", modifiers: [.command, .shift], symbolName: "icloud")
        _ = addMenuItem(to: goMenu, title: L("废纸篓", "Trash"), action: #selector(menuGoTrash), symbolName: "trash")
        _ = addMenuItem(to: goMenu, title: L("应用程序", "Applications"), action: #selector(menuGoApplications), keyEquivalent: "a", modifiers: [.command, .shift], symbolName: "app.badge")
        _ = addMenuItem(to: goMenu, title: L("实用工具", "Utilities"), action: #selector(menuGoUtilities), keyEquivalent: "u", modifiers: [.command, .shift], symbolName: "wrench.and.screwdriver")
        goMenu.addItem(.separator())

        let recentTitle = L("最近访问的文件夹", "Recent Folders")
        let recentItem = NSMenuItem(title: recentTitle, action: nil, keyEquivalent: "")
        let recentSub = NSMenu(title: recentTitle)
        recentSub.delegate = self
        recentFoldersSubmenuRef = recentSub
        recentItem.submenu = recentSub
        goMenu.addItem(recentItem)
        goMenu.addItem(.separator())

        _ = addMenuItem(to: goMenu, title: L("前往文件夹…", "Go to Folder…"), action: #selector(menuAddressBar), keyEquivalent: "g", modifiers: [.command, .shift])
        _ = addMenuItem(to: goMenu, title: L("连接服务器…", "Connect to Server…"), action: #selector(menuConnectToServer), keyEquivalent: "k")
        goItem.submenu = goMenu
        mainMenu.addItem(goItem)

        // 6. 工具 (Tools)
        let toolsItem = NSMenuItem()
        let toolsMenu = NSMenu(title: L("工具", "Tools"))
        _ = addBoundMenuItem(to: toolsMenu, title: L("全局搜索", "Quick Search"), action: #selector(menuCommandPalette), command: .commandPalette)
        _ = addBoundMenuItem(to: toolsMenu, title: L("当前目录筛选（支持 /正则/）", "Filter Current Folder (Regex /…/)"), action: #selector(menuFilter), command: .filterCurrentFolder)
        _ = addBoundMenuItem(to: toolsMenu, title: L("聚焦地址栏", "Focus Address Bar"), action: #selector(menuAddressBar), command: .focusAddressBar)
        toolsMenu.addItem(.separator())
        _ = addBoundMenuItem(to: toolsMenu, title: L("切换双栏分屏", "Toggle Dual Pane"), action: #selector(menuDualPane), command: .toggleDualPane)
        _ = addBoundMenuItem(to: toolsMenu, title: L("切换内置终端", "Toggle Built-in Terminal"), action: #selector(menuTerminal), command: .toggleTerminal)
        _ = addBoundMenuItem(to: toolsMenu, title: L("切换 Git 可视化面板", "Toggle Git Panel"), action: #selector(menuGit), command: .toggleGitPanel)
        toolsMenu.addItem(.separator())
        _ = addMenuItem(to: toolsMenu, title: L("AI 智能助手（冷启动 Addon）…", "AI Assistant (Cold-Start Addon)…"), action: #selector(menuAIAssistant), keyEquivalent: "a", modifiers: [.command, .option], symbolName: "sparkles")
        _ = addMenuItem(to: toolsMenu, title: L("智能视觉分类（离线整理图片/截图）…", "Visual Sort (Offline Image Organizer)…"), action: #selector(menuSmartVisualClassify), symbolName: "eye.trianglebadge.exclamationmark")
        _ = addMenuItem(to: toolsMenu, title: L("移动设备管理 (iOS / Android)…", "Mobile Devices (iOS / Android)…"), action: #selector(menuDeviceManager), symbolName: "iphone.and.arrow.forward")
        _ = addMenuItem(to: toolsMenu, title: L("Addon 插件中心与 AI Skill…", "Addon Center & AI Skill…"), action: #selector(menuAddonCenter), symbolName: "puzzlepiece.extension")
        toolsMenu.addItem(.separator())
        _ = addMenuItem(to: toolsMenu, title: L("对比并合并两个目录…", "Compare & Merge Two Folders…"), action: #selector(menuCompareMergeFolders), symbolName: "rectangle.split.2x1")
        _ = addBoundMenuItem(to: toolsMenu, title: L("存储分析中心", "Storage Center"), action: #selector(menuDiskUsage), command: .diskUsage)
        _ = addMenuItem(to: toolsMenu, title: L("智能垃圾清理与定时删", "Smart Junk Cleaner"), action: #selector(menuJunkCleaner), keyEquivalent: "k", modifiers: [.command, .option])
        _ = addBoundMenuItem(to: toolsMenu, title: L("文件悬浮暂存架", "Drop Shelf"), action: #selector(menuDropShelf), command: .dropShelf)
        _ = addBoundMenuItem(to: toolsMenu, title: L("在系统终端打开当前目录", "Open in System Terminal"), action: #selector(menuExternalTerminal), command: .openInExternalTerminal)
        _ = addBoundMenuItem(to: toolsMenu, title: L("显示/隐藏隐藏文件", "Show/Hide Hidden Files"), action: #selector(menuToggleHidden), command: .toggleHiddenFiles)
        toolsItem.submenu = toolsMenu
        mainMenu.addItem(toolsItem)

        // 7. 窗口 (Window)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: L("窗口", "Window"))
        windowMenu.addItem(withTitle: L("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: L("填充窗口 (Fill)", "Fill Window"), action: #selector(menuToggleFillWindow), keyEquivalent: "")
        windowMenu.addItem(withTitle: L("缩放", "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let prevTab = windowMenu.addItem(withTitle: L("显示上一个标签页", "Show Previous Tab"), action: #selector(NSWindow.selectPreviousTab(_:)), keyEquivalent: "\t")
        prevTab.keyEquivalentModifierMask = [.control, .shift]
        let nextTab = windowMenu.addItem(withTitle: L("显示下一个标签页", "Show Next Tab"), action: #selector(NSWindow.selectNextTab(_:)), keyEquivalent: "\t")
        nextTab.keyEquivalentModifierMask = [.control]
        windowMenu.addItem(withTitle: L("将标签页移到新窗口", "Move Tab to New Window"), action: #selector(NSWindow.moveTabToNewWindow(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: L("合并所有窗口", "Merge All Windows"), action: #selector(NSWindow.mergeAllWindows(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: L("全部置于前置", "Bring All to Front"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        // 8. 帮助 (Help)
        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: L("帮助", "Help"))
        helpMenu.addItem(withTitle: L("欢迎导览…", "Welcome Tour…"), action: #selector(menuReplayIntroTour), keyEquivalent: "")
        helpItem.submenu = helpMenu
        mainMenu.addItem(helpItem)
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func menuReplayIntroTour() {
        activeWC()?.replayIntroTour()
    }

    // MARK: - NSMenuDelegate & NSMenuItemValidation
    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(menuUndo) {
            if shouldForwardEditActionToResponderChain {
                menuItem.title = L("撤销", "Undo")
                return true
            }
            if let opTitle = FileOperationQueue.shared.nextUndoActionTitle {
                menuItem.title = L("撤销「\(opTitle)」", "Undo \"\(opTitle)\"")
                return true
            }
            menuItem.title = L("撤销", "Undo")
            return false
        }
        if menuItem.action == #selector(menuRedo) {
            if shouldForwardEditActionToResponderChain {
                menuItem.title = L("重做", "Redo")
                return true
            }
            if let opTitle = FileOperationQueue.shared.nextRedoActionTitle {
                menuItem.title = L("重做「\(opTitle)」", "Redo \"\(opTitle)\"")
                return true
            }
            menuItem.title = L("重做", "Redo")
            return false
        }
        if menuItem.action == #selector(menuMoveToTrash) {
            if !isEditingTextInput && isQuickLookOrMediaPreviewVisible {
                return true
            }
            if shouldForwardEditActionToResponderChain {
                return false
            }
        } else if menuItem.action == #selector(menuPermanentDelete)
            || menuItem.action == #selector(menuEmptyTrash)
            || menuItem.action == #selector(menuDuplicate) {
            if shouldForwardEditActionToResponderChain {
                return false
            }
        }
        return true
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === statusMenuRef {
            let qCount = ClipboardHistoryService.shared.pasteQueueCount()
            if qCount > 0 {
                statusPasteQueueItem?.title = L("顺序粘贴下一项（队列剩余 \(qCount) 项）", "Paste Next in Queue (\(qCount) left)")
                statusPasteQueueItem?.isEnabled = true
            } else {
                statusPasteQueueItem?.title = L("顺序粘贴队列（空）", "Paste Queue (Empty)")
                statusPasteQueueItem?.isEnabled = false
            }
            return
        }
        if menu === editMenuRef {
            if let undoItem = undoMenuItem {
                undoItem.isEnabled = validateMenuItem(undoItem)
            }
            if let redoItem = redoMenuItem {
                redoItem.isEnabled = validateMenuItem(redoItem)
            }
            return
        }
        if menu === viewMenuRef {
            if let pane = activeWC()?.activePaneController() {
                viewGridItem?.state = (pane.viewMode == .grid) ? .on : .off
                viewListItem?.state = (pane.viewMode == .list) ? .on : .off
                viewColumnItem?.state = (pane.viewMode == .column) ? .on : .off
                viewGalleryItem?.state = (pane.viewMode == .gallery) ? .on : .off
                previewPaneItem?.title = pane.isPreviewPaneVisible ? L("隐藏预览面板", "Hide Preview Pane") : L("显示预览面板", "Show Preview Pane")
            }
            let currentTheme = ThemeConfig.load()
            useGroupsItem?.state = currentTheme.groupByKind ? .on : .off
            showcaseModeItem?.state = currentTheme.showcasePrivacyMode ? .on : .off
            return
        }

        if menu === groupBySubmenuRef {
            menu.removeAllItems()
            if let pane = activeWC()?.activePaneController() {
                let built = pane.makeGroupingSubmenu()
                let items = built.items
                built.removeAllItems()
                for it in items { menu.addItem(it) }
            }
            return
        }

        if menu === sortBySubmenuRef {
            menu.removeAllItems()
            if let pane = activeWC()?.activePaneController() {
                let built = pane.makeSortSubmenu()
                let items = built.items
                built.removeAllItems()
                for it in items { menu.addItem(it) }
            }
            return
        }

        if menu === recentFoldersSubmenuRef {
            menu.removeAllItems()
            var seen = Set<String>()
            var paths: [String] = []
            let saved = ThemeConfig.load().navigationHistoryPaths
            for p in saved where !seen.contains(p) && FileManager.default.fileExists(atPath: p) {
                seen.insert(p)
                paths.append(p)
            }
            for w in windows {
                let p = w.currentDirectory().path
                if !seen.contains(p) && FileManager.default.fileExists(atPath: p) {
                    seen.insert(p)
                    paths.append(p)
                }
            }
            if paths.isEmpty {
                let empty = menu.addItem(withTitle: L("暂无最近访问的文件夹", "No Recent Folders"), action: nil, keyEquivalent: "")
                empty.isEnabled = false
            } else {
                for p in paths.prefix(15) {
                    let url = URL(fileURLWithPath: p)
                    let item = menu.addItem(withTitle: url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent, action: #selector(menuGoToRecentFolder(_:)), keyEquivalent: "")
                    item.toolTip = p
                    item.representedObject = url
                    let icon = NSWorkspace.shared.icon(forFile: p)
                    icon.size = NSSize(width: 16, height: 16)
                    item.image = icon
                }
                menu.addItem(.separator())
                menu.addItem(withTitle: L("清除历史记录", "Clear Menu"), action: #selector(menuClearRecentFolders), keyEquivalent: "")
            }
        }
    }

    // MARK: - File Menu Actions
    @objc private func menuNewWindow() { openNewWindow(at: activeWC()?.currentDirectory() ?? FileManager.default.homeDirectoryForCurrentUser) }
    @objc public func menuNewTab() {
        let base = activeWC()
        openNewWindow(at: base?.currentDirectory() ?? FileManager.default.homeDirectoryForCurrentUser, asTabOf: base?.window)
    }
    @objc private func menuNewFolder() { activeWC()?.activePaneController().createNewFolder() }
    @objc private func menuNewFolderWithSelection() { activeWC()?.activePaneController().createNewFolderWithSelection() }
    @objc private func menuNewFile() { activeWC()?.activePaneController().createNewFile() }
    @objc private func menuOpenSelected() { activeWC()?.activePaneController().openSelectedItems() }
    @objc private func menuRenameSelected() { activeWC()?.activePaneController().renameSelectedItem() }
    @objc private func menuBatchRename() { activeWC()?.activePaneController().openBatchRenameForSelection() }
    @objc private func menuCompressZip() { activeWC()?.activePaneController().compressSelectedToZip() }
    @objc private func menuDuplicate() {
        guard !shouldForwardEditActionToResponderChain else { return }
        activeWC()?.activePaneController().duplicateSelectedItems()
    }
    @objc private func menuCreateAlias() { activeWC()?.activePaneController().createAliasForSelected() }
    @objc private func menuQuickLook() { activeWC()?.activePaneController().triggerQuickLook() }
    @objc private func menuShareSelected() { activeWC()?.activePaneController().shareSelectedItems() }
    @objc private func menuRevealOriginal() { activeWC()?.activePaneController().revealSelectedOriginal() }
    @objc private func menuAddToSidebar() { activeWC()?.pinSelectedOrCurrentFolderToSidebar() }
    @objc private func menuMoveToTrash() {
        if !isEditingTextInput && isQuickLookOrMediaPreviewVisible {
            UltraPreviewCoordinator.shared.onDeleteShortcut?()
            return
        }
        if shouldForwardEditActionToResponderChain {
            if isEditingTextInput {
                NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
            }
            return
        }
        activeWC()?.activePaneController().trashSelectedItems()
    }
    @objc private func menuPermanentDelete() {
        guard !shouldForwardEditActionToResponderChain else { return }
        activeWC()?.activePaneController().permanentlyDeleteSelectedItems()
    }
    @objc private func menuEmptyTrash() {
        guard !shouldForwardEditActionToResponderChain else { return }
        activeWC()?.emptyTrashWithConfirmation()
    }
    @objc private func menuEjectVolume() { activeWC()?.activePaneController().ejectSelectedOrCurrentVolume() }
    @objc private func menuCopyFilenames() { activeWC()?.activePaneController().copySelectedFilenamesToClipboard() }
    @objc private func menuOpenInNewTab() { activeWC()?.openSelectedInNewTab() }
    @objc private func menuInspector() { activeWC()?.showUltraInspector() }
    @objc private func menuSummaryInspector() { activeWC()?.showSummaryInspector() }
    @objc private func menuToggleLock() { activeWC()?.toggleLockForSelected() }
    @objc private func menuPrintSelected() { activeWC()?.printSelectedOrCurrentDirectory() }
    @objc private func menuInvertSelection() { activeWC()?.invertSelection() }
    @objc private func menuToggleFillWindow() { activeWC()?.toggleFillWindow() }

    // MARK: - View Menu Actions
    @objc private func menuViewGrid() { activeWC()?.activePaneController().setViewMode(.grid) }
    @objc private func menuViewList() { activeWC()?.activePaneController().setViewMode(.list) }
    @objc private func menuViewColumn() { activeWC()?.activePaneController().setViewMode(.column) }
    @objc private func menuViewGallery() { activeWC()?.activePaneController().setViewMode(.gallery) }
    @objc private func menuTogglePreviewPane() { activeWC()?.togglePreviewPane() }
    @objc private func menuToggleUseGroups() { activeWC()?.activePaneController().toggleGroupByKind() }
    @objc private func menuShowViewOptions() { activeWC()?.showSettingsCategory(4) }
    @objc private func menuRefresh() { activeWC()?.activePaneController().refresh() }

    // MARK: - Go Menu Actions
    private func navigateActivePane(to url: URL) {
        if let wc = activeWC() {
            wc.activePaneController().navigate(to: url)
        } else {
            openNewWindow(at: url)
        }
    }

    @objc private func menuGoBack() { activeWC()?.activePaneController().goBack() }
    @objc private func menuGoForward() { activeWC()?.activePaneController().goForward() }
    @objc private func menuGoEnclosingFolder() { activeWC()?.activePaneController().goUp() }
    @objc private func menuGoEnclosingFolderInNewWindow() {
        let cur = activeWC()?.currentDirectory() ?? FileManager.default.homeDirectoryForCurrentUser
        let parent = cur.deletingLastPathComponent()
        openNewWindow(at: parent)
    }
    @objc private func menuGoRecents() { activeWC()?.activePaneController().navigateToRecents() }
    @objc private func menuGoDocuments() {
        navigateActivePane(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents"))
    }
    @objc private func menuGoDesktop() {
        navigateActivePane(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop"))
    }
    @objc private func menuGoDownloads() {
        navigateActivePane(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"))
    }
    @objc private func menuGoHome() {
        navigateActivePane(to: FileManager.default.homeDirectoryForCurrentUser)
    }
    @objc private func menuGoLibrary() {
        navigateActivePane(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"))
    }
    @objc private func menuGoComputer() {
        navigateActivePane(to: URL(fileURLWithPath: "/Volumes", isDirectory: true))
    }
    @objc private func menuGoNetwork() {
        let netURL = URL(fileURLWithPath: "/Network", isDirectory: true)
        if FileManager.default.fileExists(atPath: netURL.path) {
            navigateActivePane(to: netURL)
        } else {
            navigateActivePane(to: URL(fileURLWithPath: "/Volumes", isDirectory: true))
        }
    }
    @objc private func menuCheckForUpdates() {
        if let url = URL(string: "https://github.com/NickeL9740/PrismFileExplorer")?.appendingPathComponent("releases") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func menuAboutPrism() {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineSpacing = 4
        let credits = NSAttributedString(
            string: L(
                "开发者：NickeL9740\nnickel9740@gmail.com\n\n纯原生 Swift 6 / AppKit / Metal GPU 文件管理器",
                "Developer: NickeL9740\nnickel9740@gmail.com\n\nPure native Swift 6 / AppKit / Metal GPU File Manager"
            ),
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: para
            ]
        )
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: credits,
            .init(rawValue: "Copyright"): "Copyright © 2026 NickeL9740 (nickel9740@gmail.com)"
        ])
    }
    @objc private func menuGoICloud() {
        let icloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        if FileManager.default.fileExists(atPath: icloud.path) {
            navigateActivePane(to: icloud)
        } else {
            let alert = NSAlert()
            alert.messageText = L("未找到 iCloud 云盘目录", "iCloud Drive Not Found")
            alert.informativeText = L("请确认当前系统已登录 iCloud 并开启 iCloud 云盘同步。", "Please verify that iCloud is signed in and iCloud Drive is enabled in System Settings.")
            alert.runModal()
        }
    }
    @objc private func menuGoTrash() {
        if let wc = activeWC() {
            wc.activePaneController().navigateToUnifiedTrash()
        } else {
            let wc = openNewWindow(at: FileManager.default.homeDirectoryForCurrentUser)
            wc.activePaneController().navigateToUnifiedTrash()
        }
    }
    @objc private func menuGoApplications() {
        navigateActivePane(to: URL(fileURLWithPath: "/Applications", isDirectory: true))
    }
    @objc private func menuGoUtilities() {
        navigateActivePane(to: URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true))
    }
    @objc private func menuGoToRecentFolder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        navigateActivePane(to: url)
    }
    @objc private func menuClearRecentFolders() {
        theme = ThemeConfig.update { $0.clearNavigationHistory(persist: false) }
    }

    @objc private func menuConnectToServer() {
        let wc = activeWC() ?? openNewWindow(at: FileManager.default.homeDirectoryForCurrentUser)
        wc.showConnectServerSheet()
    }

    // MARK: - Edit Menu Actions
    @objc private func menuUndo() {
        if shouldForwardEditActionToResponderChain {
            NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
            return
        }
        activeWC()?.performUndo()
    }

    @objc private func menuRedo() {
        if shouldForwardEditActionToResponderChain {
            NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
            return
        }
        activeWC()?.performRedo()
    }

    @objc private func menuCut() {
        if shouldForwardEditActionToResponderChain {
            NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
            return
        }
        activeWC()?.activePaneController().cutSelected()
    }

    @objc private func menuCopy() {
        if shouldForwardEditActionToResponderChain {
            NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
            return
        }
        activeWC()?.activePaneController().copySelected()
    }

    @objc private func menuPaste() {
        if shouldForwardEditActionToResponderChain {
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
            return
        }
        activeWC()?.activePaneController().pasteIntoCurrent()
    }

    @objc private func menuMovePaste() {
        if shouldForwardEditActionToResponderChain { return }
        activeWC()?.activePaneController().movePasteIntoCurrent()
    }

    @objc private func menuSelectAll() {
        if shouldForwardEditActionToResponderChain {
            NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            return
        }
        activeWC()?.activePaneController().selectAllItems()
    }

    // MARK: - Tools & Layout Actions
    @objc private func menuClipboard() {
        if theme.clipboardNotchUIEnabled {
            NotchClipboardController.shared.toggleExpanded()
        } else {
            ClipboardPopover.shared.toggleAtCursor()
        }
    }
    @objc private func menuCommandPalette() { activeWC()?.showCommandPalette() }
    @objc private func menuFilter() { activeWC()?.activePaneController().focusFilter() }
    @objc private func menuAddressBar() { activeWC()?.activePaneController().focusAddressBar() }
    @objc private func menuCopyCurrentPath() { activeWC()?.activePaneController().copyCurrentPathToClipboard() }
    @objc private func menuPasteAndGo() { activeWC()?.activePaneController().pastePathAndNavigate() }
    @objc private func menuDualPane() { activeWC()?.toggleDualPane() }
    @objc private func menuTerminal() { activeWC()?.toggleTerminal() }
    @objc private func menuGit() { activeWC()?.toggleGitPanel() }
    @objc private func menuAIAssistant() { activeWC()?.showAIAssistant() }
    @objc private func menuDeviceManager() { activeWC()?.showDeviceManager(initialTab: 0) }
    @objc private func menuAddonCenter() { activeWC()?.showAddonCenter() }
    @objc private func menuSmartVisualClassify() { activeWC()?.showSmartVisualClassify() }
    @objc private func menuCompareMergeFolders() { activeWC()?.openCompareMergeForDualPanes() }
    @objc private func menuDiskUsage() { activeWC()?.showDiskUsageAndDuplicates() }
    @objc private func menuJunkCleaner() { activeWC()?.showJunkCleaner(initialTab: 0) }
    @objc private func menuDropShelf() { activeWC()?.showDropShelf() }
    @objc private func menuExternalTerminal() { activeWC()?.activePaneController().openCurrentInExternalTerminal() }
    @objc private func menuSettings() { activeWC()?.showSettings() }
    @objc private func menuPurgeMemory() {
        if let wc = activeWC() {
            wc.purgeMemoryNow()
        } else {
            _ = MemoryManager.shared.purgeMemory(aggressive: true)
        }
    }
    @objc private func menuToggleHidden() {
        theme = ThemeConfig.update { $0.showHiddenFiles.toggle() }
        for w in windows { w.applyTheme(theme) }
    }
    @objc private func menuToggleSidebar() {
        theme = ThemeConfig.update { $0.showSidebar.toggle() }
        for w in windows { w.applyTheme(theme, shouldRefreshPanes: false) }
    }
    @objc private func menuToggleTopAddressBar() {
        theme = ThemeConfig.update { $0.showTopAddressBar.toggle() }
        for w in windows { w.applyTheme(theme, shouldRefreshPanes: false) }
    }
    @objc private func menuToggleBottomPathBar() {
        theme = ThemeConfig.update { $0.showBottomPathBar.toggle() }
        for w in windows { w.applyTheme(theme, shouldRefreshPanes: false) }
    }
    @objc private func menuToggleBottomStatusBar() {
        theme = ThemeConfig.update { $0.showBottomStatusBar.toggle() }
        for w in windows { w.applyTheme(theme, shouldRefreshPanes: false) }
    }

    @objc private func menuToggleShowcasePrivacyMode() {
        theme = ThemeConfig.update { $0.showcasePrivacyMode.toggle() }
        for w in windows { w.applyTheme(theme, shouldRefreshPanes: false) }
    }

    @objc private func menuCollapseCurrentTreeBranch() {
        activeWC()?.collapseCurrentTreeBranch()
    }

    @objc private func menuCollapseAllTreeBranches() {
        activeWC()?.collapseAllTreeBranches()
    }

    // MARK: - 菜单栏常驻小工具 (NSStatusItem)
    private func updateStatusBarItem() {
        if theme.showMenuBarStatusItem {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
                if let btn = item.button {
                    let img = NSImage(systemSymbolName: "diamond.inset.filled", accessibilityDescription: "Prism")
                        ?? NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Prism")
                    img?.isTemplate = true
                    btn.image = img
                    btn.toolTip = L("Prism 文件管理器", "Prism File Manager")
                }
                statusItem = item
            }
            statusItem?.button?.toolTip = L("Prism 文件管理器", "Prism File Manager")
            statusItem?.menu = buildStatusBarMenu()
        } else {
            if let existing = statusItem {
                NSStatusBar.system.removeStatusItem(existing)
                statusItem = nil
            }
        }
    }

    private func buildStatusBarMenu() -> NSMenu {
        let m = NSMenu()
        m.delegate = self
        statusMenuRef = m
        _ = addMenuItem(to: m, title: L("打开 Prism 窗口", "Open Prism Window"), action: #selector(statusOpenMainWindow), symbolName: "macwindow")
        _ = addMenuItem(to: m, title: L("新建窗口", "New Window"), action: #selector(menuNewWindow), symbolName: "plus.rectangle")
        m.addItem(.separator())
        _ = addMenuItem(to: m, title: L("剪贴板历史 (\(theme.activeGlobalClipboardHotkeyLabel))", "Clipboard History (\(theme.activeGlobalClipboardHotkeyLabel))"), action: #selector(statusShowClipboard), symbolName: "doc.on.clipboard")
        statusPasteQueueItem = addMenuItem(to: m, title: L("顺序粘贴队列（空）", "Paste Queue (Empty)"), action: #selector(statusPasteNextFromQueue), symbolName: "list.number")
        _ = addMenuItem(to: m, title: L("全局快速搜索 (⌥Space)", "Quick Search (⌥Space)"), action: #selector(statusShowQuickSearch), symbolName: "magnifyingglass")
        m.addItem(.separator())

        let quickGoTitle = L("快速前往", "Quick Go")
        let quickGoItem = NSMenuItem(title: quickGoTitle, action: nil, keyEquivalent: "")
        let quickGo = NSMenu(title: quickGoTitle)
        _ = addMenuItem(to: quickGo, title: L("桌面", "Desktop"), action: #selector(statusGoDesktop), symbolName: "menubar.dock.rectangle")
        _ = addMenuItem(to: quickGo, title: L("下载", "Downloads"), action: #selector(statusGoDownloads), symbolName: "arrow.down.circle")
        _ = addMenuItem(to: quickGo, title: L("文稿", "Documents"), action: #selector(statusGoDocuments), symbolName: "doc.text")
        _ = addMenuItem(to: quickGo, title: L("个人主目录", "Home"), action: #selector(statusGoHome), symbolName: "house")
        _ = addMenuItem(to: quickGo, title: L("废纸篓", "Trash"), action: #selector(statusGoTrash), symbolName: "trash")
        quickGoItem.submenu = quickGo
        m.addItem(quickGoItem)
        m.addItem(.separator())

        _ = addMenuItem(to: m, title: L("立即释放内存缓存", "Purge Memory Cache Now"), action: #selector(menuPurgeMemory), symbolName: "bolt.heart")
        _ = addMenuItem(to: m, title: L("偏好设置…", "Settings…"), action: #selector(statusOpenSettings), symbolName: "gearshape")
        m.addItem(.separator())
        m.addItem(withTitle: L("退出 Prism", "Quit Prism"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return m
    }

    @objc private func statusOpenMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let wc = activeWC() {
            wc.window?.makeKeyAndOrderFront(nil)
        } else {
            openNewWindow(at: FileManager.default.homeDirectoryForCurrentUser)
        }
    }

    @objc private func statusShowClipboard() {
        if theme.clipboardNotchUIEnabled {
            NotchClipboardController.shared.toggleExpanded()
        } else {
            ClipboardPopover.shared.toggleAtCursor()
        }
    }

    @objc private func statusPasteNextFromQueue() {
        ClipboardPopover.shared.pasteNextFromQueue()
    }

    @objc private func statusShowQuickSearch() {
        NSApp.activate(ignoringOtherApps: true)
        let wc = activeWC() ?? openNewWindow(at: FileManager.default.homeDirectoryForCurrentUser)
        wc.showCommandPalette()
    }

    @objc private func statusOpenSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let wc = activeWC() ?? openNewWindow(at: FileManager.default.homeDirectoryForCurrentUser)
        wc.showSettings()
    }

    @objc private func statusGoDesktop() {
        NSApp.activate(ignoringOtherApps: true)
        navigateActivePane(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop"))
    }

    @objc private func statusGoDownloads() {
        NSApp.activate(ignoringOtherApps: true)
        navigateActivePane(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"))
    }

    @objc private func statusGoDocuments() {
        NSApp.activate(ignoringOtherApps: true)
        navigateActivePane(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents"))
    }

    @objc private func statusGoHome() {
        NSApp.activate(ignoringOtherApps: true)
        navigateActivePane(to: FileManager.default.homeDirectoryForCurrentUser)
    }

    @objc private func statusGoTrash() {
        NSApp.activate(ignoringOtherApps: true)
        menuGoTrash()
    }

    private func tightenLegacyCacheDatabasePermissions() {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            if let cachesDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
                let prismCacheDir = cachesDir.appendingPathComponent("com.nickel9740.prism", isDirectory: true)
                if let enumerator = fm.enumerator(
                    at: prismCacheDir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsPackageDescendants]
                ) {
                    let dbExtensions: Set<String> = ["sqlite", "sqlite-wal", "sqlite-shm", "db", "db-wal", "db-shm"]
                    while let url = enumerator.nextObject() as? URL {
                        let name = url.lastPathComponent.lowercased()
                        let isDB = dbExtensions.contains(where: { name.hasSuffix(".\($0)") })
                        guard isDB else { continue }
                        var st = stat()
                        if lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
                            if (st.st_mode & 0o777) != 0o600 {
                                PrismAtomicFileWriter.tightenPermissionsNoFollow(at: url)
                            }
                        }
                    }
                }
            }

            // 无 TOCTOU 目录权限收紧辅助（open O_RDONLY|O_DIRECTORY|O_NOFOLLOW + fchmod）
            func tightenDirectoryNoFollow(at url: URL, mode: mode_t = 0o700) {
                let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard fd >= 0 else { return }
                defer { close(fd) }
                var st = stat()
                if fstat(fd, &st) == 0 && (st.st_mode & 0o777) != mode {
                    _ = fchmod(fd, mode)
                }
            }

            // 同步收紧 ~/Library/Application Support/Prism 下私有目录（0700）与配置/数据库/密钥/插件文件权限
            if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let prismSupport = appSupport.appendingPathComponent("Prism", isDirectory: true)
                let visionTempPrefix = prismSupport.appendingPathComponent("VisionTemp", isDirectory: true).path + "/"
                let pluginsPrefix = prismSupport.appendingPathComponent("Plugins", isDirectory: true).path + "/"
                tightenDirectoryNoFollow(at: prismSupport, mode: 0o700)
                let sensitiveSuffixes = [".json", ".npz", ".sqlite", ".sqlite-wal", ".sqlite-shm", ".prismcb", ".prismcb-wal", ".prismcb-shm", ".key", ".jsonl"]
                if let enumerator = fm.enumerator(
                    at: prismSupport,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                    options: [.skipsPackageDescendants]
                ) {
                    while let url = enumerator.nextObject() as? URL {
                        var st = stat()
                        guard lstat(url.path, &st) == 0 else { continue }
                        let mode = st.st_mode & S_IFMT
                        let lowerName = url.lastPathComponent.lowercased()
                        if mode == S_IFREG {
                            if sensitiveSuffixes.contains(where: { lowerName.hasSuffix($0) }) {
                                if (st.st_mode & 0o777) != 0o600 {
                                    PrismAtomicFileWriter.tightenPermissionsNoFollow(at: url)
                                }
                            } else if url.path.hasPrefix(pluginsPrefix) && (st.st_mode & 0o077) != 0 {
                                // 剥离 Plugins 下脚本/资源文件的组与其他用户权限位，保留属主可执行位
                                let ownerMode = mode_t(st.st_mode & 0o700)
                                PrismAtomicFileWriter.tightenPermissionsNoFollow(at: url, mode: ownerMode)
                            }
                        } else if mode == S_IFDIR && (
                            url.deletingLastPathComponent().path == prismSupport.path ||
                            url.path.hasPrefix(visionTempPrefix) ||
                            url.path.hasPrefix(pluginsPrefix)
                        ) {
                            tightenDirectoryNoFollow(at: url, mode: 0o700)
                        }
                    }
                }
            }
        }
    }
}
