import Foundation
import AppKit
import PrismCore

/// 现代 macOS 系统设置风格的分栏可搜索偏好设置窗口
/// 左侧彩色图标分类导航 + ⌘F 实时搜索定位 + 右侧分组卡片、原生 NSSwitch 与实时数值反馈
@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum Category: Int, CaseIterable {
        case generalStartup = 0
        case appearanceLayout = 1
        case wallpaperManager = 2
        case sidebar = 3
        case browsingPreview = 4
        case performanceCache = 5
        case searchIndex = 6
        case colorTags = 7
        case clipboard = 8
        case gitAdvanced = 9
        case contextMenu = 10
        case addons = 11
        case about = 12

        var title: String {
            switch self {
            case .generalStartup: return L("常规与启动", "General & Startup")
            case .appearanceLayout: return L("界面与外观", "Appearance & Layout")
            case .wallpaperManager: return L("壁纸与背景", "Wallpaper & Backdrop")
            case .sidebar: return L("侧边栏", "Sidebar")
            case .browsingPreview: return L("浏览与预览", "Browsing & Preview")
            case .performanceCache: return L("性能与加速", "Performance & Cache")
            case .searchIndex: return L("搜索与索引", "Search & Indexing")
            case .colorTags: return L("标签与色彩", "Tags & Colors")
            case .clipboard: return L("剪贴板历史", "Clipboard History")
            case .gitAdvanced: return L("快捷键与高级", "Shortcuts & Advanced")
            case .contextMenu: return L("右键菜单", "Context Menu")
            case .addons: return L("Addon 插件中心", "Addon Center")
            case .about: return L("关于 Prism", "About Prism")
            }
        }

        var subtitle: String {
            switch self {
            case .generalStartup: return L("快速场景预设、启动位置、窗口铺满、菜单栏常驻与配置备份", "Quick presets, startup folder, window fill, menu bar icon & config backup")
            case .appearanceLayout: return L("视觉主题（含系统原生深/浅色）、界面语言与工具栏布局", "Visual themes (including System Native Light/Dark), language & toolbar layout")
            case .wallpaperManager: return L("全局壁纸取景与毛玻璃、分目录动态壁纸、母目录继承、幻灯片轮播与缓存管理", "Global wallpaper & glass framing, per-folder wallpapers, inheritance, slideshows & cache")
            case .sidebar: return L("定制左侧边栏常用收藏、磁盘卷宗、分区与固定目录", "Customize sidebar favorites, volumes, sections & pinned folders")
            case .browsingPreview: return L("安全警告、目录独立排序、系统杂项过滤、分组预览与缩略图", "Safety warnings, per-folder sorting, junk filtering, grouping & thumbnails")
            case .performanceCache: return L("Apple Silicon 性能调度、Metal GPU 加速与缩略图缓存库", "Apple Silicon performance scheduling, Metal GPU acceleration & cache DB")
            case .searchIndex: return L("全局搜索默认范围与离线图片视觉语义索引", "Default global search scope & offline visual semantic indexing")
            case .colorTags: return L("管理内置 7 色与自定义调色盘颜色标签", "Manage built-in 7 colors & custom palette color tags")
            case .clipboard: return L("自动直贴、富文本保留、离线 Vision OCR、分组收藏板、自动过期、AES-256-GCM 加密保险库与钥匙串托管", "Auto-paste, rich text, offline Vision OCR, pinboards, auto-expire & encrypted vault")
            case .gitAdvanced: return L("交互式快捷键录制、Git 面板习惯与插件扩展目录", "Interactive shortcut recorder, Git preferences & local plugins directory")
            case .contextMenu: return L("自定义右键菜单项显隐、排序、子菜单分组与分隔线（JSON Mod）", "Customize context menu visibility, order, submenu groups & separators (JSON Mod)")
            case .addons: return L("分标签独立管理已安装 Addon、视觉分类模型、AI 助手配置与设备/开发扩展", "Manage installed Addons, vision models, AI assistant & device/dev extensions")
            case .about: return L("版本信息、开发者信息与原生技术架构", "Version info, developer credits & native architecture")
            }
        }

        var symbol: String {
            switch self {
            case .generalStartup: return "gearshape.fill"
            case .appearanceLayout: return "paintbrush.fill"
            case .wallpaperManager: return "photo.on.rectangle.angled"
            case .sidebar: return "sidebar.left"
            case .browsingPreview: return "eye.fill"
            case .performanceCache: return "bolt.fill"
            case .searchIndex: return "magnifyingglass"
            case .colorTags: return "tag.fill"
            case .clipboard: return "doc.on.clipboard.fill"
            case .gitAdvanced: return "keyboard"
            case .contextMenu: return "contextualmenu.and.cursorarrow"
            case .addons: return "puzzlepiece.extension.fill"
            case .about: return "info.circle.fill"
            }
        }

        var badgeColor: NSColor {
            switch self {
            case .generalStartup: return .systemGray
            case .appearanceLayout: return .systemPink
            case .wallpaperManager: return .systemIndigo
            case .sidebar: return .systemBlue
            case .browsingPreview: return .systemTeal
            case .performanceCache: return .systemOrange
            case .searchIndex: return .systemIndigo
            case .colorTags: return .systemPurple
            case .clipboard: return .systemTeal
            case .gitAdvanced: return .systemGreen
            case .contextMenu: return .systemBrown
            case .addons: return .systemMint
            case .about: return .systemCyan
            }
        }

        var keywords: String {
            switch self {
            case .generalStartup:
                return "启动 目录 恢复 标签页 会话 隐藏文件 置顶 回车 默认视图 常规 历史 路径 记忆 清除 30 音效 声音 脚本 bin 导出 导入 备份 预设 办公 美学 开发 默认 文件浏览器 接管 可逆 退出 后台 铺满 窗口 菜单栏 剪贴板 control+v startup tab session history sound script backup preset default browser restore fill menubar clipboard"
            case .appearanceLayout:
                return "主题 预设 原生 经典 深色 浅色 地址栏 路径栏 状态栏 布局 模块化 外观 语言 中文 英语 英文 工具栏 theme native classic dark light macos language toolbar"
            case .wallpaperManager:
                return "壁纸 背景 管理 毛玻璃 透明度 穿透 透视 遮挡 不透明 取景 放大 偏移 焦点 分目录 动态 母目录 继承 子目录 幻灯片 轮播 随机 首张 实时 容器 缓存 空间 清理 一键 批量 wallpaper backdrop glass opaque behind crop focus zoom directory inherit slideshow cache container clear"
            case .sidebar:
                return "侧边栏 收藏 应用程序 桌面 文稿 下载 影片 音乐 图片 主目录 icloud 废纸篓 trash 硬盘 外置 磁盘 设备 iphone android 标签 评分 目录树 样式 缩进 竖线 彩虹 分支 色带 ide indent 固定 sidebar favorites disks pinned tree style indent"
            case .browsingPreview:
                return "文件夹 大小 计算 侧边栏 自动跟随 同步 折叠 分支 手风琴 分组 类别 种类 精简 展开 收起 截屏 录屏 图标 缩放 预览 媒体 ffprobe 详细属性 视频 hevc hev1 hvc1 hdr 播放器 四宫格 评分 星级 网格 附加信息 扩展名 警告 废纸篓 动画 触控板 手势 震动 触觉 反馈 排序 独立记忆 过滤 ds_store gitignore 隐藏 杂项 压缩包 漫画 阅读器 自动滚动 脉冲 速度 上次看到 进度 extension warning trash animation swipe haptic thumbnail sort junk archive manga reader autoscroll pulse 代码编辑器 语法高亮 压缩包编辑 code editor syntax editable archive zip 7z"
            case .performanceCache:
                return "性能 metal gpu 加速 内存 释放 缓存 缩略图 磁盘 外置硬盘 画质 预加载 sqlite 迁移 清空 performance cache ram quality preload"
            case .searchIndex:
                return "搜索 索引 语义 视觉 目录 混合 默认范围 当前文件夹 全盘 spotlight search index vision scope"
            case .colorTags:
                return "颜色 标签 自定义 调色盘 hex rgb 色板 tag color"
            case .clipboard:
                return "剪贴板 历史 上限 加密 保险库 图片 清空 隐私 密码 自动粘贴 直贴 富文本 rtf html ocr 队列 分组 收藏板 过期 钥匙串 刘海 灵动岛 clipboard history vault encrypt limit vacuum auto-paste queue board expire keychain notch overlay island"
            case .gitAdvanced:
                return "git 面板 折叠 gitignore 初始化 快捷键 录制 插件 高级 图谱 可视化 术语 存档 读档 悬浮 解释 工作台 keybinding plugin shortcut graph studio 网络 服务器 远程 连接服务器 smb nfs afp sftp webdav ftp ftps s3 r2 minio b2 keychain network server remote connect"
            case .contextMenu:
                return "右键 菜单 自定义 排序 分组 子菜单 个性化 壁纸 分隔线 json mod 导出 导入 隐藏 显示 context menu customize"
            case .addons:
                return "addon 插件 扩展 mod skill ai agent 视觉 分类 模型 siglip gpu vision model 下载 安装 移动 导出 分享 移动设备 ios android adb mtp live photo 照片 卸载 plugin extension skill.md"
            case .about:
                return "关于 版本 开发者 作者 邮箱 版权 架构 about version developer author email nickel9740 prism copyright"
            }
        }
    }

    private var theme: ThemeConfig
    // 记录上次同步基准，emitChange() 按字段 diff 增量合并，彻底消除 10 组设置静默回滚
    private var lastSyncedTheme: ThemeConfig
    private var keybindings: KeybindingConfig
    private var contextMenuConfig: ContextMenuConfig = ContextMenuConfig.load()
    private weak var systemJunkField: NSTextField?
    private weak var pathPrivacyPreviewLabel: NSTextField?
    private enum AddonSubTab: Int, CaseIterable {
        case overview = 0
        case vision = 1
        case aiAssistant = 2
        case builtInAndDev = 3

        var title: String {
            switch self {
            case .overview: return L("总览与安装", "Overview & Install")
            case .vision: return L("视觉分类", "Vision Classify")
            case .aiAssistant: return L("AI 助手", "AI Assistant")
            case .builtInAndDev: return L("设备与开发", "Devices & Dev")
            }
        }
    }

    private let onThemeChanged: (ThemeConfig) -> Void
    public var onOpenDeviceManager: ((Int) -> Void)?
    public var onOpenAIAssistant: (() -> Void)?
    public var onOpenSmartVisualClassify: (() -> Void)?
    public var onOpenConnectServer: (() -> Void)?
    public var onReplayIntroTour: (() -> Void)?
    private weak var exportLanguageSavePanel: NSSavePanel?
    private weak var exportLanguageSourcePopup: NSPopUpButton?
    private var selectedAddonSubTab: AddonSubTab = .overview
    private var addonHealthGeneration: Int = 0

    // 视觉分类 Addon 配置与下载状态
    private weak var visionCustomModelField: NSTextField?
    private weak var visionStatusLabel: NSTextField?
    private weak var visionCancelBtn: NSButton?
    private var visionDownloadTask: Task<Void, Never>?
    private var visionDownloadCancelToken: ToolLocator.ProcessCancelToken?
    private var visionIsDownloading: Bool = false
    private var visionStatusMessage: String = L("提示：日常识别 100% 本地离线运行；仅在点击「一键下载」时短暂联网拉取权重，可随时取消。", "Tip: Everyday classification runs 100% offline. Network is only used when clicking Download and can be canceled anytime.")
    private var visionStatusColor: NSColor = .secondaryLabelColor

    // AI Agent Addon 配置控件弱引用
    private var aiConfig: AIAgentConfig = AIAgentConfig.load()
    private weak var aiProfilePopup: NSPopUpButton?
    private weak var aiBaseURLField: NSTextField?
    private weak var aiModelComboBox: NSComboBox?
    private weak var aiAPIKeyField: NSSecureTextField?
    private weak var aiRPMField: NSTextField?
    private weak var aiCooldownField: NSTextField?
    private weak var aiMaxToolsField: NSTextField?
    private weak var aiFetchModelsBtn: NSButton?
    private weak var aiTestConnBtn: NSButton?
    private weak var aiStatusLabel: NSTextField?
    private var aiAsyncTask: Task<Void, Never>?
    private var aiStatusMessage: String = L("提示：开启上方「AI 联网总开关」并填入 Base URL / API Key 后，可点击「拉取模型」自动获取模型列表，或点击「测试连接 & 工具」验证 Agent 工具调用。", "Tip: Enable the AI Network Switch above and enter Base URL / API Key, then click Fetch Models or Test Connection & Tools.")
    private var aiStatusColor: NSColor = .secondaryLabelColor
    private var lastRenderedCategory: Category?

    // 壁纸交互预览与实时数值标签弱引用
    private weak var wallpaperCropPreview: PrismWallpaperView?
    private weak var wallpaperFocusXSlider: NSSlider?
    private weak var wallpaperFocusYSlider: NSSlider?
    private weak var wallpaperZoomValueLabel: NSTextField?
    private weak var wallpaperFocusXValueLabel: NSTextField?
    private weak var wallpaperFocusYValueLabel: NSTextField?
    private weak var wallpaperOpacityValueLabel: NSTextField?
    private weak var glassOpacityValueLabel: NSTextField?
    private weak var listIconSizeValueLabel: NSTextField?
    private weak var gridIconSizeValueLabel: NSTextField?
    private weak var archiveAutoScrollSpeedValueLabel: NSTextField?
    private weak var archiveAutoIntervalValueLabel: NSTextField?
    private weak var archiveAutoPulseStepValueLabel: NSTextField?

    // 顶部「已自动保存」轻提示徽章
    private weak var savedBadgeLabel: NSTextField?
    private var savedBadgeHideWorkItem: DispatchWorkItem?

    // 快速场景预设卡片句柄（整卡可点击切换高亮，右键可进入单卡自定义或单独恢复出厂设置）
    private var quickPresetTiles: [QuickPresetTileView] = []
    private var activePresetEditor: WorkflowPresetEditorSheetController?

    private var visibleCategories: [Category] = Category.allCases
    private var selectedCategory: Category = .generalStartup
    private var activeSearchQuery: String = ""
    private var searchResults: [SettingsSearchResult] = []
    private var selectedSearchResultIndex: Int = -1
    private var focusedSearchEntry: SettingsSearchEntry?
    private weak var focusedRowContainer: NSView?
    private var isUpdatingSidebarSelectionProgrammatically: Bool = false
    private var renderGeneration: UInt64 = 0
    private var hasLoadedPluginsCache: Bool = false
    private var isSearchMode: Bool { !activeSearchQuery.isEmpty }

    private let searchField = NSSearchField()
    private let sidebarTable = NSTableView()
    private let detailScroll = NSScrollView()
    private let detailStack = NSStackView()
    private var tagPickerSheet: TagColorPickerSheet?
    private var recordingAction: PrismActionID?
    private var isRecordingGlobalClipboardHotkey = false
    private var shortcutKeyMonitor: Any?
    private var windowKeyMonitor: Any?

    public init(
        theme: ThemeConfig,
        keybindings: KeybindingConfig,
        initialCategoryIndex: Int = 0,
        onThemeChanged: @escaping (ThemeConfig) -> Void
    ) {
        self.theme = theme
        self.lastSyncedTheme = theme
        self.keybindings = keybindings
        self.onThemeChanged = onThemeChanged
        self.selectedCategory = Category(rawValue: initialCategoryIndex) ?? .generalStartup

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("Prism 偏好设置", "Prism Preferences")
        win.minSize = NSSize(width: 740, height: 520)
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self
        buildShell()
        installWindowKeyMonitor()

        if let idx = visibleCategories.firstIndex(of: selectedCategory) {
            sidebarTable.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        }
        renderSelectedCategory()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCustomTagsChanged),
            name: CustomTagStore.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalThemeConfigChanged),
            name: ThemeConfig.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLocalizationChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
    }

    @objc private func handleLocalizationChanged() {
        window?.title = L("Prism 偏好设置", "Prism Preferences")
        searchField.placeholderString = L("搜索设置（支持中/英文）… (⌘F)", "Search settings (ZH/EN)… (⌘F)")
        sidebarTable.reloadData()
        if !isSearchMode, let idx = visibleCategories.firstIndex(of: selectedCategory) {
            sidebarTable.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        }
        if isSearchMode {
            refreshActiveSearchResultsPreservingFocus()
        } else {
            renderSelectedCategory()
        }
    }

    private var isEmittingSelfThemeChange: Bool = false

    @objc private func handleExternalThemeConfigChanged() {
        guard !isEmittingSelfThemeChange else { return }
        let loaded = ThemeConfig.load()
        theme = loaded
        lastSyncedTheme = loaded
        if isSearchMode {
            refreshActiveSearchResultsPreservingFocus()
        } else {
            renderSelectedCategory()
        }
    }

    deinit {
        if let monitor = windowKeyMonitor {
            NSEvent.removeMonitor(monitor)
            windowKeyMonitor = nil
        }
        if let monitor = shortcutKeyMonitor {
            NSEvent.removeMonitor(monitor)
            shortcutKeyMonitor = nil
        }
        Task { @MainActor in
            GlobalHotkeyManager.shared.setSuspended(false)
        }
        NotificationCenter.default.removeObserver(self)
    }

    public override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        if windowKeyMonitor == nil {
            installWindowKeyMonitor()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var visionDownloadEpoch: Int = 0

    public func windowWillClose(_ notification: Notification) {
        stopShortcutRecording()
        aiAsyncTask?.cancel()
        aiAsyncTask = nil
        visionDownloadEpoch += 1
        visionDownloadCancelToken?.cancel()
        visionDownloadTask?.cancel()
        visionDownloadTask = nil
        visionDownloadCancelToken = nil
        visionIsDownloading = false
        if let monitor = windowKeyMonitor {
            NSEvent.removeMonitor(monitor)
            windowKeyMonitor = nil
        }
    }

    private func installWindowKeyMonitor() {
        windowKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let win = self.window, event.window === win else { return event }
            if self.recordingAction != nil || self.isRecordingGlobalClipboardHotkey { return event }

            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            // ⌘F 快捷聚焦设置搜索框
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
                win.makeFirstResponder(self.searchField)
                self.searchField.selectText(nil)
                return nil
            }
            // Esc 在搜索非空且非输入法组字态时一键清空搜索（避免打断中文拼音候选窗）
            if event.keyCode == 53, !self.activeSearchQuery.isEmpty {
                if let editor = self.searchField.currentEditor() as? NSTextView, editor.hasMarkedText() {
                    return event
                }
                self.clearSearchQuery()
                return nil
            }
            // 搜索模式下在搜索框或侧边栏使用 ↑/↓ 快速切换匹配项
            if mods.isEmpty, self.isSearchMode, !self.searchResults.isEmpty {
                let firstResp = win.firstResponder
                let isInSearchOrSidebar = (firstResp === self.sidebarTable)
                    || (firstResp === self.searchField)
                    || (firstResp === self.searchField.currentEditor())
                if isInSearchOrSidebar {
                    if event.keyCode == 125 { // Down
                        self.stepSearchResult(delta: 1)
                        return nil
                    } else if event.keyCode == 126 { // Up
                        self.stepSearchResult(delta: -1)
                        return nil
                    }
                }
            }
            return event
        }
    }

    private func stopShortcutRecording() {
        recordingAction = nil
        isRecordingGlobalClipboardHotkey = false
        GlobalHotkeyManager.shared.setSuspended(false)
        if let monitor = shortcutKeyMonitor {
            NSEvent.removeMonitor(monitor)
            shortcutKeyMonitor = nil
        }
    }

    @objc private func handleCustomTagsChanged() {
        if isSearchMode {
            refreshActiveSearchResultsPreservingFocus()
        } else if selectedCategory == .colorTags {
            renderSelectedCategory()
        }
    }

    // MARK: - Shell Layout
    private func buildShell() {
        guard let content = window?.contentView else { return }

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(split)

        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: content.topAnchor),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])

        // Left Sidebar with native vibrancy
        let leftPane = NSVisualEffectView()
        leftPane.material = .sidebar
        leftPane.blendingMode = .behindWindow
        leftPane.state = .followsWindowActiveState
        leftPane.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = L("搜索设置（支持中/英文）… (⌘F)", "Search settings (ZH/EN)… (⌘F)")
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.translatesAutoresizingMaskIntoConstraints = false
        leftPane.addSubview(searchField)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("cat"))
        col.width = 230
        sidebarTable.addTableColumn(col)
        sidebarTable.headerView = nil
        sidebarTable.style = .sourceList
        sidebarTable.rowHeight = 34
        sidebarTable.intercellSpacing = NSSize(width: 0, height: 2)
        sidebarTable.dataSource = self
        sidebarTable.delegate = self

        let sideScroll = NSScrollView()
        sideScroll.documentView = sidebarTable
        sideScroll.hasVerticalScroller = true
        sideScroll.drawsBackground = false
        sideScroll.translatesAutoresizingMaskIntoConstraints = false
        leftPane.addSubview(sideScroll)

        NSLayoutConstraint.activate([
            leftPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 230),
            leftPane.widthAnchor.constraint(lessThanOrEqualToConstant: 290),
            searchField.topAnchor.constraint(equalTo: leftPane.topAnchor, constant: 14),
            searchField.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor, constant: -12),
            sideScroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            sideScroll.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor),
            sideScroll.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
            sideScroll.bottomAnchor.constraint(equalTo: leftPane.bottomAnchor)
        ])

        // Right Detail Scroll Area
        detailStack.orientation = .vertical
        detailStack.alignment = .leading
        detailStack.spacing = 14
        detailStack.edgeInsets = NSEdgeInsets(top: 20, left: 26, bottom: 28, right: 26)
        detailStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(detailStack)
        NSLayoutConstraint.activate([
            detailStack.topAnchor.constraint(equalTo: docView.topAnchor),
            detailStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
            detailStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            detailStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor)
        ])

        detailScroll.documentView = docView
        detailScroll.hasVerticalScroller = true
        detailScroll.drawsBackground = true
        detailScroll.backgroundColor = .windowBackgroundColor

        split.addArrangedSubview(leftPane)
        split.addArrangedSubview(detailScroll)
        NSLayoutConstraint.activate([
            docView.widthAnchor.constraint(equalTo: detailScroll.widthAnchor)
        ])
        split.setPosition(230, ofDividerAt: 0)
    }

    private func updateTheme(_ mutate: (inout ThemeConfig) -> Void) {
        isEmittingSelfThemeChange = true
        theme = ThemeConfig.update(postNotification: true, mutate)
        lastSyncedTheme = theme
        onThemeChanged(theme)
        isEmittingSelfThemeChange = false
        flashSavedFeedback()
    }

    private func emitChange() {
        isEmittingSelfThemeChange = true
        let snapshot = theme
        let baseline = lastSyncedTheme
        theme = ThemeConfig.update(postNotification: true) { current in
            // 仅当设置面板未修改某运行态字段时才保留磁盘最新值；若设置面板确实修改了该字段则立即生效落盘
            let liveLastTabs = current.lastSessionTabPaths
            let livePinned = current.pinnedSidebarSections
            let livePinnedPaths = current.pinnedSidebarPaths
            let liveNavHistory = current.navigationHistoryPaths
            let livePerDirSort = current.perDirectorySort
            let liveDirWallpapers = current.directoryWallpaperRules
            let liveDeepPreview = current.deepPreviewFolderPaths
            let liveVisionFolders = current.visionIndexedFolders
            let liveGitStyle = current.gitVisualStyle
            let liveGitTerm = current.gitTerminologyMode
            let liveGitHover = current.gitShowHoverExplanations
            let liveColStageH = current.columnPreviewStageHeight
            let liveInlineScope = current.inlineSearchScope
            let liveIntroDone = current.hasCompletedIntroTour
            let liveEnableTips = current.enableFeatureDiscoveryTips
            let liveSeenTips = current.seenDiscoveryTipIDs
            current = snapshot
            if snapshot.lastSessionTabPaths == baseline.lastSessionTabPaths { current.lastSessionTabPaths = liveLastTabs }
            if snapshot.pinnedSidebarSections == baseline.pinnedSidebarSections { current.pinnedSidebarSections = livePinned }
            if snapshot.pinnedSidebarPaths == baseline.pinnedSidebarPaths { current.pinnedSidebarPaths = livePinnedPaths }
            if snapshot.navigationHistoryPaths == baseline.navigationHistoryPaths { current.navigationHistoryPaths = liveNavHistory }
            if snapshot.perDirectorySort == baseline.perDirectorySort { current.perDirectorySort = livePerDirSort }
            if snapshot.directoryWallpaperRules == baseline.directoryWallpaperRules { current.directoryWallpaperRules = liveDirWallpapers }
            if snapshot.deepPreviewFolderPaths == baseline.deepPreviewFolderPaths { current.deepPreviewFolderPaths = liveDeepPreview }
            if snapshot.visionIndexedFolders == baseline.visionIndexedFolders { current.visionIndexedFolders = liveVisionFolders }
            if snapshot.gitVisualStyle == baseline.gitVisualStyle { current.gitVisualStyle = liveGitStyle }
            if snapshot.gitTerminologyMode == baseline.gitTerminologyMode { current.gitTerminologyMode = liveGitTerm }
            if snapshot.gitShowHoverExplanations == baseline.gitShowHoverExplanations { current.gitShowHoverExplanations = liveGitHover }
            if snapshot.columnPreviewStageHeight == baseline.columnPreviewStageHeight { current.columnPreviewStageHeight = liveColStageH }
            if snapshot.inlineSearchScope == baseline.inlineSearchScope { current.inlineSearchScope = liveInlineScope }
            if snapshot.hasCompletedIntroTour == baseline.hasCompletedIntroTour { current.hasCompletedIntroTour = liveIntroDone }
            if snapshot.enableFeatureDiscoveryTips == baseline.enableFeatureDiscoveryTips { current.enableFeatureDiscoveryTips = liveEnableTips }
            if snapshot.seenDiscoveryTipIDs == baseline.seenDiscoveryTipIDs { current.seenDiscoveryTipIDs = liveSeenTips }
        }
        lastSyncedTheme = theme
        onThemeChanged(theme)
        isEmittingSelfThemeChange = false
        updateQuickPresetCardHighlights()
        flashSavedFeedback()
    }

    private func flashSavedFeedback() {
        guard let badge = savedBadgeLabel else { return }
        savedBadgeHideWorkItem?.cancel()
        badge.isHidden = false
        badge.alphaValue = 1.0
        let work = DispatchWorkItem { [weak badge] in
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.35
                badge?.animator().alphaValue = 0.0
            } completionHandler: {
                Task { @MainActor in
                    badge?.isHidden = true
                }
            }
        }
        savedBadgeHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    // MARK: - Search & Category Table
    private func buildDynamicSearchEntries() -> [SettingsSearchEntry] {
        var extras: [SettingsSearchEntry] = []

        // 1. 快捷键动作（按动作中英文名与当前按键动态索引）
        for action in PrismActionID.allCases {
            let sc = keybindings.shortcut(for: action).displayString
            extras.append(SettingsSearchEntry(
                id: "dynamic.shortcut.\(action.rawValue)",
                categoryIndex: Category.gitAdvanced.rawValue,
                categoryTitleZH: "快捷键与高级",
                categoryTitleEN: "Shortcuts & Advanced",
                sectionTitleZH: "自定义快捷键",
                sectionTitleEN: "Keyboard Shortcuts",
                titleZH: action.title,
                titleEN: "Shortcut: \(action.rawValue)",
                subtitleZH: "当前按键：\(sc)",
                subtitleEN: "Current binding: \(sc)",
                matchAnchorTitle: action.title,
                keywords: [action.rawValue, sc, "快捷键", "hotkey", "shortcut", "keybinding"]
            ))
        }

        // 2. 已安装插件（实际渲染在 AddonSubTab.overview 总览与安装子页签）
        if !hasLoadedPluginsCache {
            _ = PluginManager.shared.reloadPlugins()
            hasLoadedPluginsCache = true
        }
        for plugin in PluginManager.shared.plugins(of: nil, includeDisabled: true) {
            extras.append(SettingsSearchEntry(
                id: "dynamic.plugin.\(plugin.id)",
                categoryIndex: Category.addons.rawValue,
                addonSubTabIndex: AddonSubTab.overview.rawValue,
                categoryTitleZH: "Addon 插件中心",
                categoryTitleEN: "Addon Center",
                sectionTitleZH: "已安装插件",
                sectionTitleEN: "Installed Plugins",
                titleZH: plugin.localizedName(for: "zh-Hans"),
                titleEN: plugin.localizedName(for: "en"),
                subtitleZH: plugin.localizedDescription(for: "zh-Hans"),
                subtitleEN: plugin.localizedDescription(for: "en"),
                matchAnchorTitle: plugin.localizedName,
                keywords: [plugin.id, plugin.name, plugin.localizedName, plugin.description, plugin.localizedDescription, "addon", "plugin", "插件"]
            ))
        }

        // 3. 自定义彩色标签
        for tag in CustomTagStore.shared.allTags() {
            extras.append(SettingsSearchEntry(
                id: "dynamic.tag.\(tag.id)",
                categoryIndex: Category.colorTags.rawValue,
                categoryTitleZH: "标签与色彩",
                categoryTitleEN: "Tags & Colors",
                sectionTitleZH: "自定义彩色标签",
                sectionTitleEN: "Custom Color Tags",
                titleZH: tag.name,
                titleEN: "Tag: \(tag.name)",
                subtitleZH: "标签颜色 \(tag.hex)",
                subtitleEN: "Tag color \(tag.hex)",
                matchAnchorTitle: tag.name,
                keywords: ["tag", "color", "标签", "颜色", tag.hex]
            ))
        }

        // 4. 剪贴板自定义看板
        for board in theme.clipboardCustomBoards {
            extras.append(SettingsSearchEntry(
                id: "dynamic.clipboardBoard.\(board)",
                categoryIndex: Category.clipboard.rawValue,
                categoryTitleZH: "剪贴板历史",
                categoryTitleEN: "Clipboard History",
                sectionTitleZH: "自定义分组看板",
                sectionTitleEN: "Custom Boards",
                titleZH: board,
                titleEN: "Board: \(board)",
                subtitleZH: "剪贴板自定义分组看板",
                subtitleEN: "Clipboard custom board",
                matchAnchorTitle: board,
                keywords: ["board", "clipboard", "看板", "分组", "剪贴板"]
            ))
        }

        return extras
    }

    public func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === searchField else { return }
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        activeSearchQuery = q
        if q.isEmpty {
            searchResults = []
            selectedSearchResultIndex = -1
            focusedSearchEntry = nil
            visibleCategories = Category.allCases
            isUpdatingSidebarSelectionProgrammatically = true
            sidebarTable.reloadData()
            if let idx = visibleCategories.firstIndex(of: selectedCategory) {
                sidebarTable.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            }
            isUpdatingSidebarSelectionProgrammatically = false
            renderSelectedCategory()
            return
        }

        searchResults = SettingsSearchEngine.search(query: q, dynamicEntries: buildDynamicSearchEntries())
        isUpdatingSidebarSelectionProgrammatically = true
        sidebarTable.reloadData()
        isUpdatingSidebarSelectionProgrammatically = false

        if !searchResults.isEmpty {
            jumpToSearchResult(at: 0, updateTableSelection: true)
        } else {
            selectedSearchResultIndex = -1
            focusedSearchEntry = nil
            renderEmptySearchState()
        }
    }

    private func refreshActiveSearchResultsPreservingFocus() {
        guard isSearchMode else { return }
        let prevID = focusedSearchEntry?.id
        searchResults = SettingsSearchEngine.search(query: activeSearchQuery, dynamicEntries: buildDynamicSearchEntries())
        isUpdatingSidebarSelectionProgrammatically = true
        sidebarTable.reloadData()
        isUpdatingSidebarSelectionProgrammatically = false
        if let prevID, let newIdx = searchResults.firstIndex(where: { $0.entry.id == prevID }) {
            jumpToSearchResult(at: newIdx, updateTableSelection: true)
        } else if !searchResults.isEmpty {
            jumpToSearchResult(at: 0, updateTableSelection: true)
        } else {
            selectedSearchResultIndex = -1
            focusedSearchEntry = nil
            renderEmptySearchState()
        }
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === searchField else { return false }
        if commandSelector == #selector(NSResponder.moveDown(_:)), isSearchMode, !searchResults.isEmpty {
            stepSearchResult(delta: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)), isSearchMode, !searchResults.isEmpty {
            stepSearchResult(delta: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)), isSearchMode, !searchResults.isEmpty {
            let idx = (selectedSearchResultIndex >= 0 && selectedSearchResultIndex < searchResults.count) ? selectedSearchResultIndex : 0
            jumpToSearchResult(at: idx, updateTableSelection: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)), isSearchMode {
            clearSearchQuery()
            return true
        }
        return false
    }

    private func jumpToSearchResult(at index: Int, updateTableSelection: Bool) {
        guard index >= 0 && index < searchResults.count else { return }
        selectedSearchResultIndex = index
        let entry = searchResults[index].entry
        focusedSearchEntry = entry
        if let cat = Category(rawValue: entry.categoryIndex) {
            selectedCategory = cat
        }
        if let subIdx = entry.addonSubTabIndex, let sub = AddonSubTab(rawValue: subIdx) {
            selectedAddonSubTab = sub
        }
        if updateTableSelection {
            isUpdatingSidebarSelectionProgrammatically = true
            sidebarTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            sidebarTable.scrollRowToVisible(index)
            isUpdatingSidebarSelectionProgrammatically = false
        }
        renderSelectedCategory()
    }

    private func stepSearchResult(delta: Int) {
        guard !searchResults.isEmpty else { return }
        let current = selectedSearchResultIndex >= 0 ? selectedSearchResultIndex : 0
        let next = (current + delta + searchResults.count) % searchResults.count
        jumpToSearchResult(at: next, updateTableSelection: true)
    }

    @objc private func stepSearchResultPrev() {
        stepSearchResult(delta: -1)
    }

    @objc private func stepSearchResultNext() {
        stepSearchResult(delta: 1)
    }

    @objc private func clearSearchQuery() {
        searchField.stringValue = ""
        activeSearchQuery = ""
        searchResults = []
        selectedSearchResultIndex = -1
        focusedSearchEntry = nil
        visibleCategories = Category.allCases
        isUpdatingSidebarSelectionProgrammatically = true
        sidebarTable.reloadData()
        if let idx = visibleCategories.firstIndex(of: selectedCategory) {
            sidebarTable.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            sidebarTable.scrollRowToVisible(idx)
        }
        isUpdatingSidebarSelectionProgrammatically = false
        renderSelectedCategory()
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        isSearchMode ? searchResults.count : visibleCategories.count
    }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        isSearchMode ? 48 : 34
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if isSearchMode {
            guard row >= 0 && row < searchResults.count else { return nil }
            let res = searchResults[row]
            let entry = res.entry
            let cat = Category(rawValue: entry.categoryIndex) ?? .generalStartup
            let cell = NSTableCellView()

            let badge = makeCategoryBadge(symbol: cat.symbol, color: cat.badgeColor, size: 22, iconPointSize: 11)
            let titleLbl = NSTextField(labelWithString: entry.localizedTitle)
            titleLbl.font = .systemFont(ofSize: 12.5, weight: .medium)
            titleLbl.textColor = .labelColor
            titleLbl.lineBreakMode = .byTruncatingTail
            titleLbl.translatesAutoresizingMaskIntoConstraints = false

            let subText: String
            if LocalizationManager.shared.isEnglish {
                subText = "\(entry.categoryTitleEN) › \(entry.sectionTitleEN)"
            } else {
                subText = res.matchedEnglish
                    ? "\(entry.titleEN) · \(entry.categoryTitleZH)"
                    : "\(entry.categoryTitleZH) › \(entry.sectionTitleZH)"
            }
            let subLbl = NSTextField(labelWithString: subText)
            subLbl.font = .systemFont(ofSize: 10.5)
            subLbl.textColor = .secondaryLabelColor
            subLbl.lineBreakMode = .byTruncatingTail
            subLbl.translatesAutoresizingMaskIntoConstraints = false

            cell.toolTip = "\(entry.localizedTitle)\n\(entry.localizedCategoryTitle) › \(entry.localizedSectionTitle)"
            cell.addSubview(badge)
            cell.addSubview(titleLbl)
            cell.addSubview(subLbl)
            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                titleLbl.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 8),
                titleLbl.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                titleLbl.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),
                subLbl.leadingAnchor.constraint(equalTo: titleLbl.leadingAnchor),
                subLbl.trailingAnchor.constraint(equalTo: titleLbl.trailingAnchor),
                subLbl.topAnchor.constraint(equalTo: titleLbl.bottomAnchor, constant: 2)
            ])
            return cell
        }

        guard row >= 0 && row < visibleCategories.count else { return nil }
        let cat = visibleCategories[row]
        let cell = NSTableCellView()

        let badge = makeCategoryBadge(symbol: cat.symbol, color: cat.badgeColor, size: 22, iconPointSize: 11.5)
        let tf = NSTextField(labelWithString: cat.title)
        tf.font = .systemFont(ofSize: 13, weight: .medium)
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(badge)
        cell.addSubview(tf)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            tf.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 9),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingSidebarSelectionProgrammatically else { return }
        let row = sidebarTable.selectedRow
        if isSearchMode {
            guard row >= 0 && row < searchResults.count else { return }
            jumpToSearchResult(at: row, updateTableSelection: false)
        } else {
            guard row >= 0 && row < visibleCategories.count else { return }
            focusedSearchEntry = nil
            selectedCategory = visibleCategories[row]
            renderSelectedCategory()
        }
    }

    private func makeCategoryBadge(symbol: String, color: NSColor, size: CGFloat, iconPointSize: CGFloat) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = color.cgColor
        box.layer?.cornerRadius = round(size * 0.27)
        box.translatesAutoresizingMaskIntoConstraints = false

        let iv = NSImageView()
        let cfg = NSImage.SymbolConfiguration(pointSize: iconPointSize, weight: .semibold)
        iv.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        iv.contentTintColor = .white
        iv.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(iv)

        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: size),
            box.heightAnchor.constraint(equalToConstant: size),
            iv.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            iv.centerYAnchor.constraint(equalTo: box.centerYAnchor)
        ])
        return box
    }

    // MARK: - Render Pipeline
    private func clearDetailStack() {
        stopShortcutRecording()
        focusedRowContainer = nil
        for v in detailStack.arrangedSubviews {
            detailStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
    }

    private func renderEmptySearchState() {
        clearDetailStack()
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .centerX
        box.spacing = 10
        box.edgeInsets = NSEdgeInsets(top: 90, left: 20, bottom: 40, right: 20)

        let iv = NSImageView()
        let cfg = NSImage.SymbolConfiguration(pointSize: 34, weight: .light)
        iv.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        iv.contentTintColor = .tertiaryLabelColor

        let title = NSTextField(labelWithString: L("未找到与「\(searchField.stringValue)」匹配的设置项", "No settings matching \"\(searchField.stringValue)\""))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .secondaryLabelColor

        let hint = NSTextField(labelWithString: L("支持中英文与多词组合搜索，试试「本地」「壁纸」「脚本」「bin」「OCR」「Kill Switch」或「Auto-Paste」", "Supports bilingual & multi-word search. Try \"Wallpaper\", \"Script\", \"OCR\", \"Kill Switch\", or \"Auto-Paste\"."))
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .tertiaryLabelColor

        let btn = NSButton(title: L("清除搜索", "Clear Search"), target: self, action: #selector(clearSearchQuery))
        btn.bezelStyle = .rounded

        box.addArrangedSubview(iv)
        box.addArrangedSubview(title)
        box.addArrangedSubview(hint)
        box.addArrangedSubview(btn)
        addFullWidth(box)
    }

    private func renderSelectedCategory() {
        renderGeneration &+= 1
        let gen = renderGeneration
        let isSameCategory = (lastRenderedCategory == selectedCategory)
        let savedScrollOrigin = detailScroll.contentView.bounds.origin
        lastRenderedCategory = selectedCategory
        clearDetailStack()

        if isSearchMode {
            addSearchBanner()
        }
        addPageHeader(for: selectedCategory)

        switch selectedCategory {
        case .generalStartup: renderGeneralStartup()
        case .appearanceLayout: renderAppearanceLayout()
        case .wallpaperManager: renderWallpaperManager()
        case .sidebar: renderSidebar()
        case .browsingPreview: renderBrowsingPreview()
        case .performanceCache: renderPerformanceCache()
        case .searchIndex: renderSearchIndex()
        case .colorTags: renderColorTags()
        case .clipboard: renderClipboard()
        case .gitAdvanced: renderGitAdvanced()
        case .contextMenu: renderContextMenu()
        case .addons: renderAddons()
        case .about: renderAbout()
        }

        // 若存在精准搜索目标行，布局完成后自动滚动定位；同页刷新时保留当前滚动位置；切换分类时滚回顶部
        if let target = focusedRowContainer {
            DispatchQueue.main.async { [weak self, weak target] in
                guard let self, self.renderGeneration == gen, let target, let docView = self.detailScroll.documentView, target.isDescendant(of: docView) else { return }
                docView.layoutSubtreeIfNeeded()
                let rectInDoc = target.convert(target.bounds, to: docView)
                let visibleH = self.detailScroll.contentView.bounds.height
                let maxScrollY = max(0, docView.bounds.height - visibleH)
                let desiredY = max(0, min(maxScrollY, rectInDoc.midY - visibleH * 0.38))
                self.detailScroll.contentView.scroll(to: NSPoint(x: 0, y: desiredY))
                self.detailScroll.reflectScrolledClipView(self.detailScroll.contentView)
            }
        } else if isSameCategory && savedScrollOrigin.y > 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.renderGeneration == gen, let docView = self.detailScroll.documentView else { return }
                docView.layoutSubtreeIfNeeded()
                let visibleH = self.detailScroll.contentView.bounds.height
                let maxScrollY = max(0, docView.bounds.height - visibleH)
                let clampedY = max(0, min(maxScrollY, savedScrollOrigin.y))
                self.detailScroll.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
                self.detailScroll.reflectScrolledClipView(self.detailScroll.contentView)
            }
        } else {
            detailScroll.contentView.scroll(to: .zero)
            detailScroll.reflectScrolledClipView(detailScroll.contentView)
        }
    }

    private func addSearchBanner() {
        let banner = SettingsSearchBannerView()
        banner.translatesAutoresizingMaskIntoConstraints = false

        let summaryText: String
        if let focused = focusedSearchEntry, selectedSearchResultIndex >= 0 {
            summaryText = L("找到 \(searchResults.count) 项匹配（\(selectedSearchResultIndex + 1)/\(searchResults.count)）· \(focused.categoryTitleZH) › \(focused.titleZH)", "Found \(searchResults.count) match(es) (\(selectedSearchResultIndex + 1)/\(searchResults.count)) · \(focused.categoryTitleEN) › \(focused.titleEN)")
        } else {
            summaryText = L("搜索「\(searchField.stringValue)」：共找到 \(searchResults.count) 项匹配", "Search \"\(searchField.stringValue)\": \(searchResults.count) match(es)")
        }
        let lbl = NSTextField(labelWithString: summaryText)
        lbl.font = .systemFont(ofSize: 12, weight: .medium)
        lbl.textColor = .labelColor
        lbl.lineBreakMode = .byTruncatingTail
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let controlsStack = NSStackView()
        controlsStack.orientation = .horizontal
        controlsStack.alignment = .centerY
        controlsStack.spacing = 6
        controlsStack.translatesAutoresizingMaskIntoConstraints = false

        if searchResults.count > 1 {
            let prevBtn = NSButton(title: L("上一个", "Previous"), target: self, action: #selector(stepSearchResultPrev))
            prevBtn.bezelStyle = .recessed
            prevBtn.controlSize = .small
            let nextBtn = NSButton(title: L("下一个", "Next"), target: self, action: #selector(stepSearchResultNext))
            nextBtn.bezelStyle = .recessed
            nextBtn.controlSize = .small
            controlsStack.addArrangedSubview(prevBtn)
            controlsStack.addArrangedSubview(nextBtn)
        }

        let clearBtn = NSButton(title: L("清除搜索", "Clear Search"), target: self, action: #selector(clearSearchQuery))
        clearBtn.bezelStyle = .recessed
        clearBtn.controlSize = .small
        controlsStack.addArrangedSubview(clearBtn)

        banner.addSubview(lbl)
        banner.addSubview(controlsStack)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 12),
            lbl.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            lbl.trailingAnchor.constraint(lessThanOrEqualTo: controlsStack.leadingAnchor, constant: -10),
            controlsStack.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -10),
            controlsStack.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            banner.heightAnchor.constraint(equalToConstant: 36)
        ])
        addFullWidth(banner)
    }

    private func addPageHeader(for category: Category) {
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false

        let badge = makeCategoryBadge(symbol: category.symbol, color: category.badgeColor, size: 32, iconPointSize: 15.5)

        let titleLbl = NSTextField(labelWithString: category.title)
        titleLbl.font = .systemFont(ofSize: 19, weight: .bold)
        titleLbl.textColor = .labelColor
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        let subLbl = NSTextField(labelWithString: category.subtitle)
        subLbl.font = .systemFont(ofSize: 12)
        subLbl.textColor = .secondaryLabelColor
        subLbl.lineBreakMode = .byTruncatingTail
        subLbl.translatesAutoresizingMaskIntoConstraints = false

        let savedLbl = NSTextField(labelWithString: L("✓ 已自动保存", "✓ Auto-Saved"))
        savedLbl.font = .systemFont(ofSize: 11.5, weight: .medium)
        savedLbl.textColor = .systemGreen
        savedLbl.isHidden = true
        savedLbl.translatesAutoresizingMaskIntoConstraints = false
        savedBadgeLabel = savedLbl

        let resetBtn = NSButton(title: L("恢复出厂设置", "Factory Reset"), target: self, action: #selector(resetFactoryDefaults))
        resetBtn.bezelStyle = .rounded
        resetBtn.controlSize = .small
        resetBtn.toolTip = L("将软件全部设置恢复为初次安装时的出厂默认状态", "Reset all app settings back to factory defaults")
        resetBtn.isHidden = (category == .about || category == .addons)
        resetBtn.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(badge)
        header.addSubview(titleLbl)
        header.addSubview(subLbl)
        header.addSubview(savedLbl)
        header.addSubview(resetBtn)

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            badge.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            titleLbl.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 12),
            titleLbl.topAnchor.constraint(equalTo: header.topAnchor, constant: 1),
            titleLbl.trailingAnchor.constraint(lessThanOrEqualTo: savedLbl.leadingAnchor, constant: -10),

            subLbl.leadingAnchor.constraint(equalTo: titleLbl.leadingAnchor),
            subLbl.topAnchor.constraint(equalTo: titleLbl.bottomAnchor, constant: 2),
            subLbl.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -1),
            subLbl.trailingAnchor.constraint(lessThanOrEqualTo: resetBtn.leadingAnchor, constant: -12),

            resetBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            resetBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            savedLbl.trailingAnchor.constraint(equalTo: resetBtn.leadingAnchor, constant: -10),
            savedLbl.centerYAnchor.constraint(equalTo: header.centerYAnchor)
        ])

        addFullWidth(header)
    }

    // MARK: - 1. 常规与启动
    private func renderGeneralStartup() {
        // 快速上手场景预设卡片（从左到右按开启功能数递增：系统原生 < 壁纸美学 < 极客开发；整卡点击生效，右键可自定义或恢复出厂）
        quickPresetTiles = []
        let presetGrid = NSStackView()
        presetGrid.orientation = .horizontal
        presetGrid.distribution = .fillEqually
        presetGrid.spacing = 10
        let presetSpecs: [(QuickWorkflowPreset, NSColor)] = [
            (.systemNative, .systemIndigo),
            (.aesthetic, .systemPink),
            (.geek, .systemGreen)
        ]
        for (preset, tint) in presetSpecs {
            let tile = makeQuickPresetTile(preset: preset, tint: tint)
            quickPresetTiles.append(tile)
            presetGrid.addArrangedSubview(tile)
        }
        updateQuickPresetCardHighlights()
        let replayIntroBtn = NSButton(title: L("重新观看欢迎导览…", "Replay Welcome Tour…"), target: self, action: #selector(replayIntroTourTapped))
        replayIntroBtn.bezelStyle = .rounded
        addCard(title: L("快速上手 · 场景预设", "Quick Start · Workflow Presets"), subtitle: L("点击整张卡片即可覆盖套用并高亮当前方案（从左到右功能由简入繁）；右键任意卡片可自定义其全部参数或单独恢复出厂设置。", "Click any tile to apply and highlight (ordered fewest to most features); right-click a tile to customize its settings or reset it to factory defaults."), rows: [
            presetGrid,
            makeSwitchRow(
                title: L("开启新手教程与功能提示气泡", "Enable Onboarding & Feature Tips"),
                subtitle: L("关闭后不再自动弹出新手欢迎导览与局部功能提示气泡；已看过的功能在版本更新且内容未变时也不会重复弹出", "Turn off to disable automatic welcome tours and feature tip bubbles; seen tips never reappear across updates when unchanged"),
                isOn: theme.enableFeatureDiscoveryTips,
                action: #selector(toggleFeatureDiscoveryTips(_:))
            ),
            makeActionRow(
                title: L("新手欢迎导览", "Welcome Tour"),
                subtitle: L("随时重新观看 6 步交互式聚光灯引导，快速熟悉快捷键、双指手势与核心布局", "Replay the 6-step interactive spotlight tour anytime to review shortcuts, gestures, and layout"),
                buttons: [replayIntroBtn]
            )
        ])

        // 启动与会话卡片
        let startupPopup = makePopup(
            items: StartupBehavior.allCases.map(\.localizedName),
            selectedTitle: theme.startupBehavior.localizedName,
            action: #selector(startupBehaviorChanged(_:))
        )
        let customDirDesc = theme.customStartupPath ?? L("未指定（选择「始终打开指定目录」时生效）", "Not set (used when \"Always Open Custom Folder\" is selected)")
        let pickStartBtn = NSButton(title: L("选择目录…", "Choose Folder…"), target: self, action: #selector(pickCustomStartupDir))
        pickStartBtn.bezelStyle = .rounded

        let modes: [(String, String)] = [(L("列表视图", "List View"), "list"), (L("网格视图", "Grid View"), "grid"), (L("分栏视图", "Column View"), "column"), (L("画廊视图", "Gallery View"), "gallery")]
        let viewModePopup = makePopup(
            items: modes.map(\.0),
            selectedIndex: modes.firstIndex(where: { $0.1 == theme.defaultViewMode }) ?? 0,
            action: #selector(defaultViewModeChanged(_:))
        )

        addCard(title: L("启动与窗口", "Startup & Window"), rows: [
            makeControlRow(title: L("启动时打开", "Open on Launch"), subtitle: L("决定打开 Prism 时的默认初始目录", "Choose the default initial directory when launching Prism"), control: startupPopup),
            makeActionRow(title: L("指定启动目录", "Custom Startup Directory"), subtitle: customDirDesc, isMonospacedSubtitle: theme.customStartupPath != nil, buttons: [pickStartBtn]),
            makeSwitchRow(title: L("恢复上次关闭前的所有标签页", "Restore Tabs from Last Session"), subtitle: L("重启后自动还原多标签工作区", "Automatically reopen previous tabs on relaunch"), isOn: theme.restoreTabsOnLaunch, action: #selector(toggleRestoreTabs(_:))),
            makeControlRow(title: L("新建窗口默认视图", "Default View Mode for New Windows"), subtitle: L("支持列表、网格、分栏与画廊四种模式", "Supports List, Grid, Column, and Gallery views"), control: viewModePopup)
        ])

        // 系统默认文件浏览器（可逆接管）卡片
        let isDefaultActive = SystemIntegrationService.isDefaultFileBrowserActive()
        let restoreNowBtn = NSButton(title: L("立即恢复系统默认", "Restore System Default Now"), target: self, action: #selector(restoreSystemDefaultViewerNow))
        restoreNowBtn.bezelStyle = .rounded
        restoreNowBtn.controlSize = .small
        restoreNowBtn.isEnabled = isDefaultActive || theme.useAsDefaultFileBrowser
        addCard(title: L("系统默认文件浏览器（可逆接管）", "Default System File Browser (Reversible)"), rows: [
            makeActionRow(
                title: isDefaultActive ? L("当前状态：已接管系统默认文件浏览（运行中）", "Status: Prism is handling default folder opens (Active)") : L("当前状态：系统原生默认（未接管）", "Status: System Native Default (Inactive)"),
                subtitle: L("仅对「在文件管理器中显示」与打开文件夹生效；系统打开/保存文件弹窗保持原生不变", "Applies only to Reveal Folder and folder opens; system Open/Save panels remain native"),
                buttons: [restoreNowBtn]
            ),
            makeSwitchRow(
                title: L("启用 Prism 作为系统默认文件浏览器", "Use Prism as Default File Browser"),
                subtitle: L("浏览器下载「显示所在文件夹」或第三方应用打开目录时自动路由到 Prism 并选中目标文件", "Route browser \"Show in Folder\" and third-party folder opens to Prism"),
                isOn: theme.useAsDefaultFileBrowser,
                action: #selector(toggleUseAsDefaultFileBrowser(_:))
            ),
            makeSwitchRow(
                title: L("退出 Prism (⌘Q) 时自动恢复系统默认", "Restore System Default on Quit (⌘Q)"),
                subtitle: L("推荐开启：仅在 Prism 运行或后台驻留期间生效，退出后零残留自动还原", "Recommended: Active only while Prism runs; reverts cleanly with zero residue on quit"),
                isOn: theme.restoreSystemViewerOnQuit,
                action: #selector(toggleRestoreViewerOnQuit(_:))
            )
        ])

        // 日常浏览习惯、窗口与菜单栏常驻卡片
        let clipboardPresetPopup = makePopup(
            items: GlobalClipboardHotkeyPreset.allCases.map(\.localizedName),
            selectedTitle: theme.globalClipboardHotkeyPreset.localizedName,
            action: #selector(globalClipboardHotkeyPresetChanged(_:))
        )
        clipboardPresetPopup.isEnabled = theme.enableGlobalClipboardHotkey

        let customClipTitle: String
        if isRecordingGlobalClipboardHotkey {
            customClipTitle = L("请按下组合键… (Esc 取消)", "Press shortcut… (Esc to cancel)")
        } else if let custom = theme.customGlobalClipboardHotkey {
            customClipTitle = L("自定义：\(custom.displayString)（点击重录）", "Custom: \(custom.displayString) (Click to re-record)")
        } else {
            customClipTitle = L("点击录制自定义热键…", "Click to Record Custom Hotkey…")
        }
        let customClipBtn = NSButton(title: customClipTitle, target: self, action: #selector(beginGlobalClipboardHotkeyRecording(_:)))
        customClipBtn.bezelStyle = .rounded
        customClipBtn.controlSize = .small
        customClipBtn.isEnabled = theme.enableGlobalClipboardHotkey
        if isRecordingGlobalClipboardHotkey {
            customClipBtn.contentTintColor = .controlAccentColor
        }

        let activeClipShortcut = theme.enableGlobalClipboardHotkey ? theme.resolvedGlobalClipboardShortcut : nil
        let conflictReport = KeybindingConfig.analyzeGlobalClipboardConflicts(for: activeClipShortcut, keybindings: keybindings)
        let osRegStatus = GlobalHotkeyManager.shared.lastClipboardRegistrationStatus
        let osRegFailed = theme.enableGlobalClipboardHotkey && activeClipShortcut != nil && osRegStatus != noErr
        let badgeText: String
        let badgeColor: NSColor
        let conflictSummaryText: String
        if osRegFailed {
            badgeText = L("⚠ 已被系统/其他应用占用", "⚠ Occupied by macOS or another app")
            badgeColor = .systemRed
            conflictSummaryText = L("当前全局快捷键已被 macOS 或其他应用占用，无法注册。请更换其他组合或重新录制。", "This global shortcut is already in use by macOS or another app. Please choose another preset or re-record.")
        } else {
            badgeText = conflictReport.severity == .none ? L("✓ 无冲突", "✓ No Conflict") : (conflictReport.severity == .low ? L("⚠ 轻度提示", "⚠ Minor Notice") : L("⚠ 高风险冲突", "⚠ High-Risk Conflict"))
            badgeColor = {
                switch conflictReport.severity {
                case .none: return .systemGreen
                case .low: return .systemOrange
                case .high: return .systemRed
                }
            }()
            conflictSummaryText = conflictReport.summaryText
        }
        let conflictBadge = NSTextField(labelWithString: badgeText)
        conflictBadge.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        conflictBadge.textColor = badgeColor
        conflictBadge.setContentHuggingPriority(.required, for: .horizontal)

        addCard(title: L("日常操作习惯与系统常驻", "Daily Habits & System Residency"), rows: [
            makeSwitchRow(title: L("启动时自动铺满屏幕（原生 Fill）", "Auto Fill Screen on Launch"), subtitle: L("启动时自动扩展至整个桌面可见区域（保留菜单栏与程序坞，不进入独立全屏空间）", "Expand window to fill visible desktop area on startup without entering fullscreen Space"), isOn: theme.autoFillWindowOnLaunch, action: #selector(toggleAutoFillOnLaunch(_:))),
            makeSwitchRow(title: L("顶部菜单栏常驻快捷图标", "Show Menu Bar Status Icon"), subtitle: L("在系统菜单栏右侧显示 Prism 图标，随时一键唤出窗口、剪贴板历史或新建窗口", "Keep a Prism icon in the macOS menu bar for quick window and clipboard access"), isOn: theme.showMenuBarStatusItem, action: #selector(toggleMenuBarStatusItem(_:))),
            makeSwitchRow(title: L("启用全局剪贴板历史快捷键", "Enable Global Clipboard History Hotkey"), subtitle: L("在任意应用中按下预设或自定义快捷键即可呼出 Prism 剪贴板历史浮窗", "Summon Prism Clipboard History from any app using your global shortcut"), isOn: theme.enableGlobalClipboardHotkey, action: #selector(toggleGlobalClipboardHotkey(_:))),
            makeControlRow(title: L("全局剪贴板快捷键方案", "Global Clipboard Hotkey Preset"), subtitle: L("默认 ⇧⌥V（低冲突）；内置 ⌥V / ⌃Space / ⌃; / ⌃' / ⌃, / ⌃. 等顺手预设，亦可切换为自定义录制", "Default ⇧⌥V (low conflict); includes ⌥V / ⌃Space / ⌃; presets or custom recording"), control: clipboardPresetPopup),
            makeControlRow(title: L("自定义全局剪贴板热键", "Custom Global Clipboard Hotkey"), subtitle: L("点击按钮直接按下任意修饰键组合（如 ⌃;、⌥V、⌃Space）；录制后自动切换为自定义方案", "Click and press any modifier combo (e.g. ⌃;, ⌥V, ⌃Space) to switch to Custom"), control: customClipBtn),
            makeControlRow(title: L("快捷键冲突实时检测", "Live Shortcut Conflict Check"), subtitle: conflictSummaryText, control: conflictBadge),
            makeSwitchRow(title: L("文件夹始终置顶排序", "Keep Folders on Top"), subtitle: L("按名称或其他维度排序时，文件夹保持在文件之前", "Always sort folders ahead of regular files"), isOn: theme.foldersFirst, action: #selector(toggleFoldersFirst(_:))),
            makeSwitchRow(title: L("显示隐藏文件与点文件（⌘⇧.）", "Show Hidden & Dotfiles (⌘⇧.)"), subtitle: L("显示以 . 开头的系统与配置文件（默认过滤系统杂项但保留 .gitignore）", "Display files starting with . (filters system junk by default while keeping .gitignore)"), isOn: theme.showHiddenFiles, action: #selector(toggleShowHidden(_:))),
            makeSwitchRow(title: L("按回车键直接打开文件或进入目录", "Press Return to Open Files & Folders"), subtitle: L("开启后回车直接打开或进入目录（重命名按 F2）；关闭后与系统默认一致，按回车重命名（打开按 ⌘↓ 或双击）", "When on, Return opens items (F2 renames); when off, Return renames (⌘↓ or double-click opens)"), isOn: theme.returnOpensFile, action: #selector(toggleReturnOpens(_:))),
            makeSwitchRow(title: L("文件操作轻柔提示音效", "File Operation Sound Effects"), subtitle: L("移动、复制、移入废纸篓等操作完成后轻声提示（默认开启）", "Play subtle audio feedback after move, copy, and trash operations"), isOn: theme.enableSoundEffects, action: #selector(toggleSoundEffects(_:)))
        ])

        // 个人快捷脚本目录卡片
        let scriptsDisplay = theme.customScriptsDirectoryPath?.isEmpty == false ? theme.customScriptsDirectoryPath! : L("未设置（例如 ~/.local/bin）", "Not set (e.g., ~/.local/bin)")
        let scriptsCount = CustomScriptsService.discoverScripts(in: theme.customScriptsDirectoryPath).count
        let scriptsSub = theme.customScriptsDirectoryPath != nil ? L("\(scriptsDisplay)（已发现 \(scriptsCount) 个可执行脚本）", "\(scriptsDisplay) (\(scriptsCount) executable scripts found)") : scriptsDisplay
        let chooseScriptsBtn = NSButton(title: L("选择目录…", "Choose Folder…"), target: self, action: #selector(chooseCustomScriptsDirectory))
        var scriptBtns: [NSButton] = [chooseScriptsBtn]
        if let suggested = CustomScriptsService.suggestedDefaultDirectory(),
           theme.customScriptsDirectoryPath != suggested.path {
            scriptBtns.append(NSButton(title: L("一键绑定 ~/.local/bin", "Bind ~/.local/bin"), target: self, action: #selector(bindDefaultLocalBinDirectory)))
        }
        if theme.customScriptsDirectoryPath != nil {
            scriptBtns.append(NSButton(title: L("清除", "Clear"), target: self, action: #selector(clearCustomScriptsDirectory)))
        }
        addCard(title: L("个人快捷脚本目录", "Personal Quick Scripts Directory"), subtitle: L("配置后可在顶部导航栏一键对当前目录启动个人 Python / Shell 脚本。", "Run personal Python / Shell scripts on the active folder directly from the toolbar."), rows: [
            makeActionRow(title: L("脚本所在目录", "Scripts Directory"), subtitle: scriptsSub, isMonospacedSubtitle: theme.customScriptsDirectoryPath != nil, buttons: scriptBtns)
        ])

        // 地址栏历史路径记忆卡片
        let histCount = theme.navigationHistoryPaths.count
        let clearHistBtn = NSButton(title: L("清除全部历史", "Clear All History"), target: self, action: #selector(clearNavHistoryFromSettings))
        clearHistBtn.isEnabled = histCount > 0
        addCard(title: L("地址栏历史路径", "Address Bar Navigation History"), rows: [
            makeSwitchRow(title: L("记忆历史前往路径", "Remember Navigation History"), subtitle: L("保留最近 30 条访问记录，点击地址栏时钟按钮快速直达", "Keep last 30 visited paths accessible from the address bar clock button"), isOn: theme.rememberNavigationHistory, action: #selector(toggleRememberNavHistory(_:))),
            makeActionRow(title: L("当前已记录路径", "Recorded Paths"), subtitle: L("已保存 \(histCount) / 30 条记录", "\(histCount) / 30 entries saved"), buttons: [clearHistBtn])
        ])

        // 配置容器与备份卡片
        let containerPath = ThemeConfig.dataContainerDirectoryURL.path
        let openCfgBtn = NSButton(title: L("打开目录", "Open Folder"), target: self, action: #selector(openConfigContainer))
        let exportBtn = NSButton(title: L("导出 JSON…", "Export JSON…"), target: self, action: #selector(exportSettingsJSON))
        let importBtn = NSButton(title: L("导入 JSON…", "Import JSON…"), target: self, action: #selector(importSettingsJSON))
        addCard(title: L("配置容器与迁移备份", "Configuration Container & Backup"), subtitle: L("所有偏好、快捷键与标签独立存储在 Application Support，升级应用零丢失。", "Preferences, shortcuts, and tags are stored in Application Support and survive upgrades."), rows: [
            makeActionRow(title: L("持久化容器目录", "Persistent Container Directory"), subtitle: containerPath, isMonospacedSubtitle: true, buttons: [openCfgBtn]),
            makeActionRow(title: L("导出或导入完整配置", "Export or Import Full Settings"), subtitle: L("打包主题、快捷键与自定义颜色标签为单个 JSON 文件", "Bundle theme, keybindings, and custom color tags into a single JSON file"), buttons: [exportBtn, importBtn])
        ])
    }

    // MARK: - 2. 界面与外观
    private func renderAppearanceLayout() {
        // 主题与语言卡片
        let presetPopup = makePopup(
            items: ThemePreset.allCases.map(\.localizedName),
            selectedTitle: theme.preset.localizedName,
            action: #selector(presetChanged(_:))
        )

        let langs = LocalizationManager.shared.availableLanguages()
        let langPopup = NSPopUpButton()
        var selectedLangIdx = 0
        for (idx, opt) in langs.enumerated() {
            langPopup.addItem(withTitle: opt.displayName)
            langPopup.lastItem?.representedObject = opt.code
            if opt.code == theme.appLanguage { selectedLangIdx = idx }
        }
        if langPopup.numberOfItems > selectedLangIdx { langPopup.selectItem(at: selectedLangIdx) }
        langPopup.target = self
        langPopup.action = #selector(appLanguageChanged(_:))

        let openLangDirBtn = NSButton(title: L("语言包目录…", "Language Packs…"), target: self, action: #selector(openLanguagesDir))
        let exportLangTplBtn = NSButton(title: L("导出模板…", "Export Template…"), target: self, action: #selector(exportLanguageTemplate))

        addCard(title: L("主题与语言", "Theme & Language"), rows: [
            makeControlRow(title: L("视觉主题预设", "Visual Theme Preset"), subtitle: L("支持高对比暗灰、系统原生 (跟随系统) 及多款配色", "Supports high-contrast dark, System Native (Follow System), and glass themes"), control: presetPopup),
            makeControlRow(title: L("界面语言", "Interface Language"), subtitle: L("内置简体中文与英语，支持免编译外置 JSON 语言包", "Built-in Simplified Chinese & English, plus external JSON language packs"), control: langPopup),
            makeActionRow(title: L("外置语言包扩展", "External Language Packs"), subtitle: L("放入 ja.json / de.json 等标准语言文件即可自动识别", "Drop ja.json / de.json language files into the folder for automatic discovery"), buttons: [openLangDirBtn, exportLangTplBtn])
        ])

        // 工具栏与模块化界面栏位
        let tbModes: [(String, String)] = [
            (L("图标和文本（推荐）", "Icon & Text (Recommended)"), "iconAndLabel"),
            (L("仅图标（紧凑）", "Icon Only (Compact)"), "iconOnly"),
            (L("仅文本", "Text Only"), "labelOnly")
        ]
        let tbPopup = NSPopUpButton()
        var selTB = 0
        for (idx, m) in tbModes.enumerated() {
            tbPopup.addItem(withTitle: m.0)
            tbPopup.lastItem?.representedObject = m.1
            if m.1 == theme.toolbarDisplayMode { selTB = idx }
        }
        tbPopup.selectItem(at: selTB)
        tbPopup.target = self
        tbPopup.action = #selector(toolbarDisplayModeChanged(_:))
        let customizeTBBtn = NSButton(title: L("自定义按钮…", "Customize Buttons…"), target: self, action: #selector(openToolbarCustomization))

        addCard(title: L("工具栏与界面栏位", "Toolbar & Interface Bars"), subtitle: L("按住 ⌘ 并拖拽主窗口工具栏图标可随时调整顺序。", "Hold ⌘ and drag toolbar icons in the main window to reorder anytime."), rows: [
            makeControlRow(title: L("顶部工具栏样式", "Toolbar Display Style"), control: tbPopup),
            makeActionRow(title: L("自定义工具栏按钮", "Customize Toolbar Buttons"), subtitle: L("自由增删顶部功能按钮", "Add or remove top toolbar actions freely"), buttons: [customizeTBBtn]),
            makeSwitchRow(title: L("显示左侧边栏与目录树（⌃⌘S）", "Show Left Sidebar & Directory Tree (⌃⌘S)"), isOn: theme.showSidebar, action: #selector(toggleShowSidebar(_:))),
            makeSwitchRow(title: L("显示顶部地址栏与筛选栏", "Show Address & Filter Bar"), isOn: theme.showTopAddressBar, action: #selector(toggleShowTopAddressBar(_:))),
            makeSwitchRow(title: L("显示底部面包屑路径栏（⌥⌘P）", "Show Bottom Breadcrumb Path Bar (⌥⌘P)"), isOn: theme.showBottomPathBar, action: #selector(toggleShowBottomPathBar(_:))),
            makeSwitchRow(title: L("显示底部状态栏与缩放滑块（⌘/）", "Show Bottom Status Bar & Zoom Slider (⌘/)"), isOn: theme.showBottomStatusBar, action: #selector(toggleShowBottomStatusBar(_:)))
        ])

        // 路径隐私脱敏卡片
        let privacyPopup = makePopup(
            items: PathPrivacyMode.allCases.map(\.localizedName),
            selectedTitle: theme.pathPrivacyMode.localizedName,
            action: #selector(pathPrivacyModeChanged(_:))
        )
        let previewLbl = NSTextField(labelWithString: pathPrivacyPreviewText(for: theme.pathPrivacyMode))
        previewLbl.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        previewLbl.textColor = .secondaryLabelColor
        previewLbl.lineBreakMode = .byTruncatingMiddle
        previewLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathPrivacyPreviewLabel = previewLbl

        let previewRow = NSView()
        previewRow.translatesAutoresizingMaskIntoConstraints = false
        let previewKey = NSTextField(labelWithString: L("实时预览", "Live Preview"))
        previewKey.font = .systemFont(ofSize: 11.5, weight: .medium)
        previewKey.textColor = .tertiaryLabelColor
        previewKey.translatesAutoresizingMaskIntoConstraints = false
        previewKey.setContentHuggingPriority(.required, for: .horizontal)
        previewKey.setContentCompressionResistancePriority(.required, for: .horizontal)
        previewLbl.translatesAutoresizingMaskIntoConstraints = false
        previewRow.addSubview(previewKey)
        previewRow.addSubview(previewLbl)
        NSLayoutConstraint.activate([
            previewKey.leadingAnchor.constraint(equalTo: previewRow.leadingAnchor),
            previewKey.centerYAnchor.constraint(equalTo: previewRow.centerYAnchor),
            previewLbl.leadingAnchor.constraint(equalTo: previewKey.trailingAnchor, constant: 10),
            previewLbl.trailingAnchor.constraint(lessThanOrEqualTo: previewRow.trailingAnchor),
            previewLbl.centerYAnchor.constraint(equalTo: previewRow.centerYAnchor),
            previewRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 22)
        ])

        addCard(
            title: L("路径隐私脱敏", "Path Privacy Masking"),
            subtitle: L("截图、录屏或分享窗口时隐藏 macOS 用户名或文件名。仅作用于界面显示，复制、导航、拖拽与终端始终使用真实完整路径。", "Hide your macOS username or filenames when taking screenshots or sharing windows. Display-only: copy, navigation, drag & drop, and terminal always use real paths."),
            rows: [
                makeControlRow(
                    title: L("路径隐私脱敏显示", "Path Privacy Masking"),
                    subtitle: L("支持关闭、~ 缩写主目录、用户名 *** 打码或混合模式", "Choose Off, ~ Home abbreviation, *** username masking, or Hybrid mode"),
                    control: privacyPopup
                ),
                previewRow,
                makeSwitchRow(
                    title: L("一键展示模式（隐藏文件名与敏感路径，⌃⌥⌘P）", "Presentation Mode (Hide Filenames & Sensitive Paths, ⌃⌥⌘P)"),
                    subtitle: L("录屏、演示或公开截图时用软灰胶囊遮罩个人文件名、路径与侧边栏私密目录，零磁盘改动、秒级切换", "Mask personal filenames, paths, and private sidebar folders with soft pills during demos or screenshots — zero disk changes, instant toggle"),
                    isOn: theme.showcasePrivacyMode,
                    action: #selector(toggleShowcasePrivacyModeSetting(_:))
                )
            ]
        )
    }

    // MARK: - 3. 侧边栏
    private func renderSidebar() {
        let favoriteItems: [(String, String, String)] = [
            ("recents", L("最近使用", "Recents"), "clock"),
            ("applications", L("应用程序", "Applications"), "square.grid.2x2"),
            ("desktop", L("桌面", "Desktop"), "menubar.dock.rectangle"),
            ("documents", L("文稿", "Documents"), "doc.text"),
            ("downloads", L("下载", "Downloads"), "arrow.down.circle"),
            ("movies", L("影片", "Movies"), "film"),
            ("music", L("音乐", "Music"), "music.note"),
            ("pictures", L("图片", "Pictures"), "photo"),
            ("home", L("个人主目录", "Home"), "house"),
            ("icloud", L("iCloud 云盘", "iCloud Drive"), "icloud"),
            ("trash", L("废纸篓", "Trash"), "trash")
        ]
        addCard(title: L("常用收藏", "Favorites"), subtitle: L("勾选要在侧边栏顶部显示的快捷入口。", "Choose which quick shortcuts appear at the top of the sidebar."), rows: [
            makeCompactToggleGrid(items: favoriteItems, columns: 2)
        ])

        let locationItems: [(String, String, String)] = [
            ("hardDisks", L("内置硬盘", "Internal Disk"), "internaldrive"),
            ("externalDisks", L("外置磁盘与可移动卷", "External & Removable Drives"), "externaldrive"),
            ("tags", L("颜色标签", "Color Tags"), "tag"),
            ("ratings", L("星级评分", "Star Ratings"), "star"),
            ("directoryTree", L("可展开目录树", "Expandable Directory Tree"), "list.bullet.indent")
        ]
        addCard(title: L("磁盘位置与功能分区", "Disks & Sidebar Sections"), rows: [
            makeCompactToggleGrid(items: locationItems, columns: 2)
        ])

        let treeStylePopup = makePopup(
            items: SidebarTreeStyle.allCases.map(\.localizedName),
            selectedTitle: theme.sidebarTreeStyle.localizedName,
            action: #selector(sidebarTreeStyleChanged(_:))
        )
        addCard(title: L("目录树视觉样式与分界线", "Directory Tree Style & Dividers"), subtitle: L("切换左侧嵌套目录树的引导线与层级颜色区分风格（也可在侧边栏右键菜单快速切换），并可控制面板分界线显示。", "Customize nested folder tree indent guides, color styles, and pane split dividers."), rows: [
            makeControlRow(
                title: L("目录树样式", "Directory Tree Style"),
                subtitle: theme.sidebarTreeStyle.subtitle,
                control: treeStylePopup
            ),
            makeSwitchRow(
                title: L("显示侧边栏与分栏分界线", "Show Sidebar & Pane Dividers"),
                subtitle: L("默认开启；关闭后隐藏分界线（仍可拖动调整宽度），仅靠侧边栏毛玻璃深浅底色区分区域", "Hide visible divider lines while still allowing resize dragging"),
                isOn: theme.showSplitDividers,
                action: #selector(toggleShowSplitDividers(_:))
            ),
            makeSwitchRow(
                title: L("侧边栏允许左右滚动", "Allow Horizontal Sidebar Scrolling"),
                subtitle: L("默认关闭：长名称自动省略，需查看完整目录名时拖动侧边栏分界线加宽即可", "Off by default: long names truncate cleanly; drag divider to widen"),
                isOn: theme.sidebarHorizontalScrollEnabled,
                action: #selector(toggleSidebarHorizontalScroll(_:))
            )
        ])

        // 已固定目录管理
        var pinnedRows: [NSView] = []
        let addPinBtn = NSButton(title: L("+ 添加文件夹…", "+ Add Folder…"), target: self, action: #selector(addPinnedSidebarFolder))
        addPinBtn.bezelStyle = .rounded
        pinnedRows.append(makeActionRow(
            title: L("固定自定义文件夹（已固定 \(theme.pinnedSidebarPaths.count) 个）", "Pinned Custom Folders (\(theme.pinnedSidebarPaths.count) pinned)"),
            subtitle: L("在主窗口选中文件夹按 ⌃⌘T 也可一键固定到侧边栏", "Press ⌃⌘T on any folder in the main window to pin it to the sidebar"),
            buttons: [addPinBtn]
        ))

        if theme.pinnedSidebarPaths.isEmpty {
            let emptyLbl = NSTextField(labelWithString: L("暂无已固定的自定义文件夹。", "No custom pinned folders yet."))
            emptyLbl.font = .systemFont(ofSize: 12)
            emptyLbl.textColor = .tertiaryLabelColor
            pinnedRows.append(emptyLbl)
        } else {
            for path in theme.pinnedSidebarPaths {
                let name = URL(fileURLWithPath: path).lastPathComponent
                let rmBtn = NSButton(title: L("移除", "Remove"), target: self, action: #selector(removePinnedSidebarFolder(_:)))
                rmBtn.bezelStyle = .recessed
                rmBtn.controlSize = .small
                rmBtn.identifier = NSUserInterfaceItemIdentifier(path)
                pinnedRows.append(makeActionRow(
                    title: name.isEmpty ? path : name,
                    subtitle: path,
                    isMonospacedSubtitle: true,
                    buttons: [rmBtn]
                ))
            }
        }
        addCard(title: L("已固定的自定义收藏", "Pinned Custom Folders"), rows: pinnedRows)
    }

    // MARK: - 4. 浏览与预览
    private func renderBrowsingPreview() {
        // 卡片 1：文件名称与安全保护
        addCard(title: L("文件名称与安全保护", "Filenames & Safety Warnings"), rows: [
            makeSwitchRow(title: L("显示所有文件扩展名", "Show All File Extensions"), subtitle: L("开启后列表与网格完整显示 .png、.pdf 等后缀", "Display full extensions like .png and .pdf in List and Grid views"), isOn: theme.showAllFilenameExtensions, action: #selector(toggleShowAllExtensions(_:))),
            makeControlRow(title: L("重命名交互样式", "Rename Interaction Style"), subtitle: L("默认在文件名处原地内联编辑（支持 ⌘A/⌘C/⌘V 与自动选主干），也可切回经典弹窗", "Inline editing on filename by default (supports ⌘A/⌘C/⌘V), or switch to classic sheet"), control: makePopup(items: RenameInteractionStyle.allCases.map(\.localizedName), selectedTitle: theme.renameStyle.localizedName, action: #selector(renameStyleChanged(_:)))),
            makeSwitchRow(title: L("新建文件/文件夹后自动聚焦并重命名", "Auto-Focus & Rename Newly Created Items"), subtitle: L("新建后自动高亮滚动到目标位置并立即进入重命名状态（关闭则仅高亮聚焦）", "Scroll to newly created file/folder and enter rename mode immediately"), isOn: theme.autoRenameAfterCreate, action: #selector(toggleAutoRenameAfterCreate(_:))),
            makeSwitchRow(title: L("更改文件扩展名前显示警告", "Warn Before Changing File Extension"), subtitle: L("防止误改后缀导致文件无法打开", "Prevent accidentally breaking file associations"), isOn: theme.warnBeforeChangingExtension, action: #selector(toggleWarnBeforeChangingExt(_:))),
            makeSwitchRow(title: L("清倒废纸篓前显示确认警告", "Confirm Before Emptying Trash"), subtitle: L("执行清倒前弹出二次确认弹窗", "Show confirmation dialog before permanently emptying Trash"), isOn: theme.warnBeforeEmptyingTrash, action: #selector(toggleWarnBeforeEmptyingTrash(_:)))
        ])

        // 卡片 2：目录浏览、手势与动画
        let swipeModePopup = makePopup(
            items: TrackpadSwipeMode.allCases.map(\.localizedName),
            selectedTitle: theme.trackpadSwipeMode.localizedName,
            action: #selector(trackpadSwipeModeChanged(_:))
        )
        swipeModePopup.isEnabled = theme.enableTrackpadSwipeNavigation
        let swipeHapticPopup = makePopup(
            items: TrackpadSwipeHapticStrength.allCases.map(\.localizedName),
            selectedTitle: theme.trackpadSwipeHapticStrength.localizedName,
            action: #selector(trackpadSwipeHapticStrengthChanged(_:))
        )
        swipeHapticPopup.isEnabled = theme.enableTrackpadSwipeNavigation
        addCard(title: L("目录浏览与手势动画", "Navigation, Gestures & Animations"), rows: [
            makeSwitchRow(title: L("异步计算文件夹总大小", "Calculate Folder Sizes Asynchronously"), subtitle: L("支持按大小排序，自动跳过云端占位文件避免触发下载", "Enables sorting by folder size while skipping dataless cloud placeholders"), isOn: theme.calculateFolderSizes, action: #selector(toggleCalculateFolderSizes(_:))),
            makeSwitchRow(title: L("侧边栏目录树自动跟随当前位置", "Auto-Sync Sidebar Tree to Current Folder"), subtitle: L("切换目录时自动展开并高亮同步左侧目录树", "Automatically expand and highlight the active directory in the sidebar tree"), isOn: theme.syncSidebarTreeWithPane, action: #selector(toggleSyncSidebarTree(_:))),
            makeSwitchRow(title: L("目录树自动折叠同级分支", "Auto-Collapse Sibling Tree Branches"), subtitle: L("切换目录时自动收起其他已展开分支，保持侧栏整洁", "Auto-collapse sibling branches when navigating to keep the sidebar clean"), isOn: theme.sidebarAutoCollapseOtherBranches, action: #selector(toggleSidebarAutoCollapse(_:))),
            makeSwitchRow(title: L("触控板两指左右滑导航", "Trackpad Two-Finger Swipe Navigation"), subtitle: L("启用后可通过下方模式选择历史后退/前进，或无限回退母目录/回到子目录", "Swipe left/right to navigate history or walk up/down parent folders"), isOn: theme.enableTrackpadSwipeNavigation, action: #selector(toggleTrackpadSwipeNav(_:))),
            makeControlRow(title: L("两指左右滑导航模式", "Two-Finger Swipe Mode"), subtitle: L("目录层级模式支持一直右滑返回上一级母目录直到根目录，左滑回到刚退出的子目录", "Hierarchy mode lets you swipe right repeatedly up to root and left back down"), control: swipeModePopup),
            makeControlRow(title: L("两指滑动触控板震动强度", "Swipe Haptic Feedback Strength"), subtitle: L("自由选择关闭、轻震动、中震动或强震动；切换时可即时试震体验手感", "Choose Off, Light, Medium, or Strong Force Touch feedback"), control: swipeHapticPopup),
            makeSwitchRow(title: L("目录切换过渡动画", "Directory Transition Animations"), subtitle: L("开启后进入子目录缩放、前进后退平滑推拉", "Smooth zoom and slide transitions when navigating folders"), isOn: theme.enableSmoothAnimations, action: #selector(toggleSmoothAnimations(_:)))
        ])

        // 卡片 3：网格分组与图标尺寸
        let groupModePopup = makePopup(
            items: GridGroupByMode.allCases.map(\.localizedName),
            selectedTitle: theme.gridGroupMode.localizedName,
            action: #selector(gridGroupModeChanged(_:))
        )
        let previewLimits = [6, 8, 12, 16]
        let previewLimitPopup = makePopup(
            items: previewLimits.map { L("每组前 \($0) 项", "Top \($0) per group") },
            selectedIndex: previewLimits.firstIndex(of: theme.gridGroupPreviewLimit) ?? 1,
            action: #selector(gridGroupPreviewLimitChanged(_:))
        )

        let (listSizeRow, _, listSizeLbl) = makeSliderRow(
            title: L("列表视图图标大小", "List View Icon Size"),
            value: theme.listIconSize,
            min: 16,
            max: 64,
            valueText: "\(Int(round(theme.listIconSize))) px",
            action: #selector(listIconSizeChanged(_:))
        )
        listIconSizeValueLabel = listSizeLbl

        let (gridSizeRow, _, gridSizeLbl) = makeSliderRow(
            title: L("网格视图图标大小", "Grid View Icon Size"),
            value: theme.gridIconSize,
            min: 76,
            max: 200,
            valueText: "\(Int(round(theme.gridIconSize))) px",
            action: #selector(gridIconSizeChanged(_:))
        )
        gridIconSizeValueLabel = gridSizeLbl

        var gridRows: [NSView] = [
            makeSwitchRow(title: L("启用网格分组显示（⌃⌘0）", "Enable Grid Grouping (⌃⌘0)"), subtitle: L("分组状态下仍可自由组合任意排序方式", "Combine grouping freely with any sort column"), isOn: theme.groupByKind, action: #selector(toggleGroupByKind(_:))),
            makeControlRow(title: L("默认分组方式", "Default Grouping Mode"), control: groupModePopup),
            makeSwitchRow(title: L("分组默认精简预览", "Compact Group Preview by Default"), subtitle: L("每组仅展示前 \(theme.gridGroupPreviewLimit) 项，可点击「显示全部」展开", "Show top \(theme.gridGroupPreviewLimit) items per group with a Show All toggle"), isOn: theme.gridGroupCollapsePreview, action: #selector(toggleGridGroupCollapsePreview(_:))),
            makeControlRow(title: L("精简预览上限", "Compact Preview Limit"), control: previewLimitPopup),
            makeSwitchRow(title: L("单独归类「截屏」与「录屏」", "Separate Screenshots & Screen Recordings"), subtitle: L("基于 macOS 截屏元数据自动分出截屏与录屏分组", "Automatically group macOS screenshots and recordings via metadata"), isOn: theme.separateScreenshotsAndRecordings, action: #selector(toggleSeparateScreenshots(_:))),
            makeSwitchRow(title: L("文件夹四宫格图片预览", "Folder 4-Grid Image Preview"), subtitle: L("在网格图标上直接预览文件夹内前 4 张图片（跳过云端占位文件）", "Show a 2×2 collage of up to 4 local images on folder icons"), isOn: theme.showFolderThumbnails, action: #selector(toggleShowFolderThumbnails(_:))),
            listSizeRow,
            gridSizeRow
        ]

        // 网格文件名下方附加信息
        let subtitleOptions: [(String, String)] = [
            (L("大小 / 文件夹项数", "Size / Item Count"), "sizeOrCount"),
            (L("修改日期", "Date Modified"), "modifiedDate"),
            (L("创建日期", "Date Created"), "createdDate"),
            (L("媒体分辨率", "Media Resolution"), "dimensions"),
            (L("星级评分", "Star Ratings"), "rating")
        ]
        let subGrid = NSStackView()
        subGrid.orientation = .vertical
        subGrid.alignment = .leading
        subGrid.spacing = 8
        let subTitle = NSTextField(labelWithString: L("网格图标下方显示的附加信息", "Subtitle Metadata Below Grid Icons"))
        subTitle.font = .systemFont(ofSize: 13, weight: .medium)
        subGrid.addArrangedSubview(subTitle)

        let pillsWrap = NSStackView()
        pillsWrap.orientation = .horizontal
        pillsWrap.spacing = 12
        for opt in subtitleOptions {
            let cb = NSButton(checkboxWithTitle: opt.0, target: self, action: #selector(toggleGridSubtitleField(_:)))
            cb.state = theme.gridSubtitleFields.contains(opt.1) ? .on : .off
            cb.identifier = NSUserInterfaceItemIdentifier(opt.1)
            cb.controlSize = .small
            pillsWrap.addArrangedSubview(cb)
        }
        subGrid.addArrangedSubview(pillsWrap)
        gridRows.append(subGrid)

        addCard(title: L("网格分组与图标外观", "Grid Grouping & Icon Appearance"), rows: gridRows)

        // 卡片 3.5：目录独立排序记忆与系统杂项文件过滤
        let sortColOptions: [(String, String)] = [
            (L("名称", "Name"), "name"), (L("修改日期", "Date Modified"), "date"), (L("创建日期", "Date Created"), "created"), (L("大小", "Size"), "size"), (L("种类", "Kind"), "kind"), (L("星级评分", "Star Ratings"), "rating")
        ]
        let sortColPopup = makePopup(
            items: sortColOptions.map(\.0),
            selectedTitle: sortColOptions.first(where: { $0.1 == theme.defaultSortColumnID })?.0 ?? L("名称", "Name"),
            action: #selector(defaultSortColumnChanged(_:))
        )
        let sortDirPopup = makePopup(
            items: [L("升序 (A→Z / 小→大)", "Ascending (A→Z / Small→Large)"), L("降序 (Z→A / 新→旧)", "Descending (Z→A / New→Old)")],
            selectedTitle: theme.defaultSortAscending ? L("升序 (A→Z / 小→大)", "Ascending (A→Z / Small→Large)") : L("降序 (Z→A / 新→旧)", "Descending (Z→A / New→Old)"),
            action: #selector(defaultSortDirectionChanged(_:))
        )
        let clearPerDirSortBtn = NSButton(title: L("清空已记忆目录 (\(theme.perDirectorySort.count))", "Clear Remembered Folders (\(theme.perDirectorySort.count))"), target: self, action: #selector(clearPerDirectorySortMemory))
        clearPerDirSortBtn.isEnabled = !theme.perDirectorySort.isEmpty

        let junkField = NSTextField(string: theme.ignoredSystemFilenames.joined(separator: ", "))
        junkField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        junkField.placeholderString = ".DS_Store, Thumbs.db, desktop.ini, ._*"
        junkField.translatesAutoresizingMaskIntoConstraints = false
        junkField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        systemJunkField = junkField
        let saveJunkBtn = NSButton(title: L("应用规则", "Apply Rules"), target: self, action: #selector(saveIgnoredSystemFilenames))
        saveJunkBtn.controlSize = .small
        let junkInputRow = NSStackView(views: [junkField, saveJunkBtn])
        junkInputRow.orientation = .horizontal
        junkInputRow.spacing = 6

        addCard(title: L("默认排序记忆与系统杂项过滤", "Default Sort Memory & System Junk Filter"), subtitle: L("每个目录单独记住上次排序方式；过滤系统杂项时默认保留 .gitignore 等开发配置。", "Remembers sort order per folder and hides system junk while keeping .gitignore."), rows: [
            makeControlRow(title: L("新目录默认排序依据", "Default Sort Column for New Folders"), subtitle: L("尚未单独设置过排序的目录将采用此默认列", "Used for folders without a custom saved sort order"), control: sortColPopup),
            makeControlRow(title: L("新目录默认排序方向", "Default Sort Direction"), subtitle: L("升序或降序", "Ascending or Descending"), control: sortDirPopup),
            makeActionRow(title: L("独立目录排序记忆", "Per-Directory Sort Memory"), subtitle: L("已为 \(theme.perDirectorySort.count) 个目录记住独立排序习惯", "Remembered custom sort for \(theme.perDirectorySort.count) folders"), buttons: [clearPerDirSortBtn]),
            makeSwitchRow(title: L("隐藏系统自动生成的杂项文件", "Hide System-Generated Junk Files"), subtitle: L("即便开启「显示隐藏文件」，依然屏蔽 .DS_Store / Thumbs.db / ._* 等噪音文件（保留 .gitignore）", "Filter .DS_Store, Thumbs.db, and ._* noise even when hidden files are shown"), isOn: theme.hideSystemJunkFiles, action: #selector(toggleHideSystemJunk(_:))),
            makeControlRow(title: L("自定义屏蔽文件名列表", "Custom Ignored Filenames"), subtitle: L("逗号分隔，支持精确文件名或 ._* 前缀通配", "Comma-separated exact filenames or ._* prefix wildcards"), control: junkInputRow)
        ])

        // 卡片 4：视频预览与缩略图文件类别
        let videoCompatPopup = makePopup(
            items: VideoPreviewCompatibilityMode.allCases.map(\.localizedName),
            selectedTitle: theme.videoPreviewCompatibilityMode.localizedName,
            action: #selector(videoPreviewCompatibilityModeChanged(_:))
        )
        let archiveThumbCountOptions = [L("1 张（单封面）", "1 Image (Single Cover)"), L("2 张（双拼）", "2 Images (Split)"), L("3 张（三图拼贴）", "3 Images (Collage)"), L("4 张（四宫格）", "4 Images (2×2 Grid)")]
        let selectedThumbCountIdx = max(0, min(archiveThumbCountOptions.count - 1, theme.archiveIconThumbnailCount - 1))
        let archiveThumbCountPopup = makePopup(
            items: archiveThumbCountOptions,
            selectedTitle: archiveThumbCountOptions[selectedThumbCountIdx],
            action: #selector(archiveIconThumbnailCountChanged(_:))
        )
        archiveThumbCountPopup.isEnabled = theme.previewArchives

        let coverResOptions = [L("256 px（轻巧标清）", "256 px (Compact SD)"), L("512 px（标准标清）", "512 px (Standard)"), L("1024 px（高清封面）", "1024 px (HD Cover)")]
        let selectedCoverResTitle: String = {
            if theme.customCoverIconResolution <= 256 { return coverResOptions[0] }
            if theme.customCoverIconResolution >= 1024 { return coverResOptions[2] }
            return coverResOptions[1]
        }()
        let coverResPopup = makePopup(
            items: coverResOptions,
            selectedTitle: selectedCoverResTitle,
            action: #selector(customCoverIconResolutionChanged(_:))
        )

        let deepPreviewCount = theme.deepPreviewFolderPaths.count
        let clearDeepPreviewBtn = NSButton(title: L("清空深度预览目录（\(deepPreviewCount)）", "Clear Deep-Preview Folders (\(deepPreviewCount))"), target: self, action: #selector(clearDeepPreviewFolders(_:)))
        clearDeepPreviewBtn.isEnabled = deepPreviewCount > 0

        addCard(title: L("视频预览与缩略图类别", "Video Preview & Thumbnail Types"), subtitle: L("内置视频播放器基于原生 VideoToolbox 硬件解码，低功耗并完整保留 HDR 色彩。", "Built-in video player uses native VideoToolbox hardware decoding with full HDR."), rows: [
            makeSwitchRow(title: L("FFprobe 深度媒体参数解析", "FFprobe Deep Media Metadata"), subtitle: L("在 ⌘I 详细属性面板中展示编码、码率、色深与音轨信息", "Show codec, bitrate, bit depth, and audio tracks in the ⌘I Inspector"), isOn: theme.enableFFprobeDeepInspector, action: #selector(toggleFFprobeInspector(_:))),
            makeControlRow(title: L("非原生 MP4/MOV 兼容策略", "Non-Native MP4/MOV Compatibility"), subtitle: L("遇到 hev1 编码或非原生封装时的处理方式", "How to handle hev1 or non-native container formats"), control: videoCompatPopup),
            makeSwitchRow(title: L("图片缩略图", "Image Thumbnails"), subtitle: L("PNG / JPG / WEBP / HEIC / GIF 等", "PNG / JPG / WEBP / HEIC / GIF, etc."), isOn: theme.previewImages, action: #selector(togglePreviewImages(_:))),
            makeSwitchRow(title: L("视频封面缩略图", "Video Cover Thumbnails"), subtitle: L("MP4 / MOV / MKV / AVI 等", "MP4 / MOV / MKV / AVI, etc."), isOn: theme.previewVideos, action: #selector(togglePreviewVideos(_:))),
            makeSwitchRow(title: L("PDF 与办公文档缩略图", "PDF & Office Document Thumbnails"), subtitle: L("PDF / DOCX / XLSX / PPTX 等", "PDF / DOCX / XLSX / PPTX, etc."), isOn: theme.previewPDFAndDocs, action: #selector(togglePreviewPDFDocs(_:))),
            makeSwitchRow(title: L("纯文本与代码首屏预览", "Plain Text & Code First-Page Preview"), subtitle: L(".txt / .md / .py / .swift 等（实时渲染，不占磁盘缓存）", ".txt / .md / .py / .swift, etc. (live rendered, zero disk cache)"), isOn: theme.previewTextAndCode, action: #selector(togglePreviewTextCode(_:))),
            makeSwitchRow(title: L("压缩包封面缩略图", "Archive Cover Thumbnails"), subtitle: L("ZIP / CBZ / 7Z / RAR 等（关闭后显示原生压缩包图标）", "ZIP / CBZ / 7Z / RAR, etc. (shows native archive icon when off)"), isOn: theme.previewArchives, action: #selector(togglePreviewArchives(_:))),
            makeControlRow(title: L("压缩包图标缩略图数量", "Archive Cover Image Count"), subtitle: L("开启压缩包封面缩略图时，从压缩包开头取 1 张或多张拼贴显示", "Number of initial images from archive to display as collage"), control: archiveThumbCountPopup),
            makeControlRow(title: L("批量封面图标清晰度（标清）", "Custom Folder Cover Resolution"), subtitle: L("右键「将首图设为自定义封面图标」及属性面板替换图标时的最大边长", "Maximum pixel dimension when applying custom folder cover icons"), control: coverResPopup),
            makeActionRow(title: L("目录深度预览缩略图", "Recursive Folder Deep Preview"), subtitle: L("在文件夹右键菜单中按需开启：根目录无图时逐层递归子目录寻找封面图", "Enabled per folder via context menu to find cover art inside subfolders"), buttons: [clearDeepPreviewBtn])
        ])

        let autoModePopup = makePopup(
            items: ArchiveAutoReadMode.allCases.map(\.localizedName),
            selectedTitle: theme.archiveAutoReadMode.localizedName,
            action: #selector(archiveAutoReadModeChanged(_:))
        )
        let transitionPopup = makePopup(
            items: ArchivePageTransitionMode.allCases.map(\.localizedName),
            selectedTitle: theme.archivePageTransitionMode.localizedName,
            action: #selector(archivePageTransitionModeChanged(_:))
        )
        let (scrollSpeedRow, _, scrollSpeedLbl) = makeSliderRow(
            title: L("持续滚动速度", "Continuous Scroll Speed"),
            subtitle: L("持续平滑滚动模式下的每秒滚动像素速率（px/s）", "Pixels per second in continuous smooth-scroll mode (px/s)"),
            value: theme.archiveAutoScrollSpeed,
            min: 20,
            max: 400,
            valueText: "\(Int(round(theme.archiveAutoScrollSpeed))) px/s",
            action: #selector(archiveAutoScrollSpeedChanged(_:))
        )
        archiveAutoScrollSpeedValueLabel = scrollSpeedLbl

        let (intervalRow, _, intervalLbl) = makeSliderRow(
            title: L("脉冲 / 翻页间隔", "Pulse / Page-Turn Interval"),
            subtitle: L("脉冲步进与定时翻页模式下两次动作之间的等待时长", "Wait duration between steps in pulse or timed page-turn mode"),
            value: theme.archiveAutoIntervalSeconds,
            min: 0.5,
            max: 15.0,
            valueText: String(format: L("%.1f 秒", "%.1f s"), theme.archiveAutoIntervalSeconds),
            action: #selector(archiveAutoIntervalChanged(_:))
        )
        archiveAutoIntervalValueLabel = intervalLbl

        let (pulseStepRow, _, pulseStepLbl) = makeSliderRow(
            title: L("脉冲单次步进幅长", "Pulse Step Height Ratio"),
            subtitle: L("单页放大或长图浏览时，每次脉冲滚动的屏幕高度占比", "Fraction of viewport height scrolled per pulse step"),
            value: theme.archiveAutoPulseStepPercent,
            min: 20,
            max: 100,
            valueText: "\(Int(round(theme.archiveAutoPulseStepPercent)))%",
            action: #selector(archiveAutoPulseStepChanged(_:))
        )
        archiveAutoPulseStepValueLabel = pulseStepLbl

        let savedProgressCount = ArchiveReadingProgressStore.shared.count()
        let clearProgressBtn = NSButton(title: L("立即清空记录（\(savedProgressCount)）", "Clear Saved Progress (\(savedProgressCount))"), target: self, action: #selector(clearArchiveReadingProgress(_:)))
        clearProgressBtn.isEnabled = savedProgressCount > 0

        addCard(title: L("压缩包与漫画阅读器", "Archive & Manga Reader"), subtitle: L("与阅读器内快捷设置弹窗实时同步。单页缩放超出屏幕时，自动模式会先完整滚完当前页再翻页。", "Synced live with the reader quick settings. Zoomed pages scroll fully before turning."), rows: [
            makeControlRow(title: L("自动阅读模式", "Auto-Read Mode"), subtitle: L("支持持续平滑滚动、脉冲步进滑动与定时直接翻页", "Supports smooth scroll, pulse step, and timed page turning"), control: autoModePopup),
            makeControlRow(title: L("翻页过渡动画", "Page Transition Animation"), subtitle: L("切换页面时选择零延迟瞬移或平滑滑动过渡", "Choose instant zero-latency switch or smooth slide transition"), control: transitionPopup),
            scrollSpeedRow,
            intervalRow,
            pulseStepRow,
            makeSwitchRow(title: L("漫画模式默认从右往左翻页 (RTL)", "Default Right-to-Left Manga Reading (RTL)"), subtitle: L("与阅读器顶部左右方向切换实时同步并持久化保存", "Synced and persisted with the reader direction toggle"), isOn: theme.archiveRightToLeft, action: #selector(toggleArchiveRightToLeft(_:))),
            makeSwitchRow(title: L("双击画面放大 / 还原", "Double-Click to Zoom / Fit"), subtitle: L("开启后在漫画阅读器内双击画面可快速在 2.2x 放大与适配窗口间切换", "Double-click inside the reader to toggle between 2.2x zoom and fit-to-window"), isOn: theme.archiveDoubleClickToZoom, action: #selector(toggleArchiveDoubleClickToZoom(_:))),
            makeSwitchRow(title: L("记录压缩包上次阅读进度", "Remember Last Archive Reading Progress"), subtitle: L("默认开启；再次打开时在进度条旁提示「上次看到」（10 秒未点击自动消失），关闭后会立即清空全部记录", "On by default; shows a 10s \"Resume\" hint on reopen, clears all history when disabled"), isOn: theme.archiveRememberLastPage, action: #selector(toggleArchiveRememberLastPage(_:))),
            makeActionRow(title: L("阅读进度隐私管理", "Reading Progress Privacy"), subtitle: L("所有记录仅保存在本机应用容器内，可随时一键清空", "Stored strictly locally inside the app container; clearable anytime"), buttons: [clearProgressBtn])
        ])

        addCard(title: L("内置 PDF 工具", "Built-In PDF Studio"), subtitle: L("支持原生批注、电子签名、离线 OCR 与页面管理；也可随时通过右键「打开方式」或预览栏快捷按钮启动。", "Supports native annotation, signatures, offline OCR, and page editing; also accessible anytime via Open With or the Preview pane."), rows: [
            makeSwitchRow(title: L("双击 PDF 时使用内置 PDF 工具打开", "Open PDF Files in Built-In PDF Studio on Double-Click"), subtitle: L("默认关闭（沿用系统默认应用）；开启后双击本地 .pdf 将直接在 Prism 内置 PDF 工具中打开", "Off by default (uses macOS default app); when enabled, double-clicking a local .pdf opens it in Prism PDF Studio"), isOn: theme.openPDFWithBuiltInStudio, action: #selector(toggleOpenPDFWithBuiltInStudio(_:)))
        ])

        addCard(title: L("内置代码编辑器与可编辑压缩包", "Code Editor & Editable Archives"), subtitle: L("支持零常驻内存语法高亮代码编辑（含远程文件 ⌘S 原子回传）以及 ZIP / 7Z 压缩包原地原子读写编辑。", "Supports zero-resident syntax-highlighting code editing (with ⌘S atomic remote write-back) and atomic in-place ZIP / 7Z archive editing."), rows: [
            makeActionRow(title: L("内置语法高亮代码编辑器", "Built-In Syntax-Highlighting Code Editor"), subtitle: L("右键「用内置代码编辑器打开」可编辑本地与远程代码/文本文件；支持 ⌘S 原子写回、>2MB 纯文本降级与二进制防误开保护", "Open local or remote code/text files via context menu; supports ⌘S atomic write-back, >2MB plain-text fallback, and binary guard"), buttons: []),
            makeActionRow(title: L("可编辑压缩包（ZIP / 7Z）", "Editable Archives (ZIP / 7Z)"), subtitle: L("在压缩包视图中可直接新增、编辑、替换与删除条目；通过临时副本原子替换并在失败时自动回滚，零损毁原压缩包", "Add, edit, replace, or delete entries directly inside archives via atomic temp-copy replacement with automatic rollback on failure"), buttons: [])
        ])
    }

    // MARK: - 5. 性能与加速
    private func renderPerformanceCache() {
        let perfPopup = makePopup(
            items: PerformanceProfile.allCases.map(\.localizedName),
            selectedTitle: theme.performanceProfile.localizedName,
            action: #selector(perfProfileChanged(_:))
        )
        let gpuSub = PerformanceEngine.shared.isMetalAvailable
            ? L("已检测到 \(PerformanceEngine.shared.gpuDeviceName)，显著加速大图解码与缩放", "Detected \(PerformanceEngine.shared.gpuDeviceName) — accelerates image decoding & scaling")
            : L("当前设备未检测到可用的 Metal GPU", "No compatible Metal GPU detected on this device")

        addCard(title: L("硬件与内存调度", "Hardware & Memory Scheduling"), rows: [
            makeControlRow(title: L("性能与省电模式", "Performance & Battery Mode"), subtitle: L("平衡多核并发扫描速度与电池续航", "Balance multi-core scan throughput and battery life"), control: perfPopup),
            makeSwitchRow(title: L("Metal GPU 硬件加速", "Metal GPU Hardware Acceleration"), subtitle: gpuSub, isOn: theme.enableMetalGPU, action: #selector(toggleMetalGPU(_:))),
            makeSwitchRow(title: L("关闭全部窗口后自动释放内存", "Auto-Release Memory When All Windows Close"), subtitle: L("无打开窗口时自动清理内存缓存，常驻控制在 100 MB 以内", "Purge in-memory caches with no open windows to keep idle footprint under 100 MB"), isOn: theme.autoPurgeOnAllWindowsClosed, action: #selector(toggleAutoPurge(_:)))
        ])

        let cacheModePopup = makePopup(
            items: ThumbnailCacheMode.allCases.map(\.localizedName),
            selectedTitle: theme.thumbnailCacheMode.localizedName,
            action: #selector(cacheModeChanged(_:))
        )
        let qualityPopup = makePopup(
            items: ThumbnailQualityPreset.allCases.map(\.localizedName),
            selectedTitle: theme.thumbnailQuality.localizedName,
            action: #selector(thumbnailQualityChanged(_:))
        )
        let preloadPopup = makePopup(
            items: ThumbnailPreloadMode.allCases.map(\.localizedName),
            selectedTitle: theme.thumbnailPreloadMode.localizedName,
            action: #selector(thumbnailPreloadModeChanged(_:))
        )

        addCard(title: L("缩略图引擎与缓存策略", "Thumbnail Engine & Cache Policy"), subtitle: L("同画质档位下任意拖动缩放滑块均直接复用同一份缩略图，零重复生成。", "Zoom slider reuses the same cached thumbnail within a quality tier with zero regeneration."), rows: [
            makeControlRow(title: L("缩略图缓存方案", "Thumbnail Cache Mode"), subtitle: L("混合模式兼顾毫秒直出与二次打开秒显", "Hybrid mode balances instant display and fast reopens"), control: cacheModePopup),
            makeControlRow(title: L("画质与统一分辨率", "Quality & Unified Resolution"), subtitle: L("HEIC 硬件压缩存储，兼顾清晰度与空间占用", "Hardware HEIC compression balances sharpness and disk usage"), control: qualityPopup),
            makeControlRow(title: L("目录缩略图预加载", "Directory Thumbnail Preload"), subtitle: L("打开大目录时的后台预热策略", "Background pre-warming policy for large directories"), control: preloadPopup)
        ])

        // 缓存库磁盘管理卡片
        let activePath = ThumbnailCacheDB.shared.currentDatabasePath
        let diskBytes = ThumbnailCacheDB.shared.cacheDiskSizeBytes()
        let diskSizeStr = ByteCountFormatter.string(fromByteCount: diskBytes, countStyle: .file)

        let sizeBadge = NSTextField(labelWithString: L("占用 \(diskSizeStr)", "Using \(diskSizeStr)"))
        sizeBadge.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        sizeBadge.textColor = .controlAccentColor

        let pickCacheFileBtn = NSButton(title: L("选择缓存库…", "Choose Cache DB…"), target: self, action: #selector(pickCacheFile))
        let moveCacheFileBtn = NSButton(title: L("迁移位置…", "Relocate…"), target: self, action: #selector(moveCacheFileAction))
        let resetCacheBtn = NSButton(title: L("恢复默认", "Reset Default"), target: self, action: #selector(resetCacheDir))
        let openCacheBtn = NSButton(title: L("打开目录", "Open Folder"), target: self, action: #selector(openCacheDir))
        let clearCacheBtn = NSButton(title: L("清空磁盘缓存", "Clear Disk Cache"), target: self, action: #selector(clearDiskCacheNow))
        clearCacheBtn.contentTintColor = .systemRed

        let storageBtnStrip = NSStackView(views: [pickCacheFileBtn, moveCacheFileBtn, resetCacheBtn, openCacheBtn])
        storageBtnStrip.orientation = .horizontal
        storageBtnStrip.spacing = 8

        addCard(title: L("缓存库文件管理", "Cache Database Management"), rows: [
            makeControlRow(title: L("当前缓存库文件", "Current Cache Database"), subtitle: activePath, isMonospacedSubtitle: true, control: sizeBadge),
            storageBtnStrip,
            makeActionRow(title: L("磁盘缓存维护", "Disk Cache Maintenance"), subtitle: L("清理已缓存的缩略图文件；下次浏览目录时会自动重新生成", "Removes cached thumbnails; they regenerate automatically on next visit"), buttons: [clearCacheBtn])
        ])
    }

    // MARK: - 6. 搜索与索引
    private func renderSearchIndex() {
        let scopePopup = makePopup(
            items: DefaultSearchScope.allCases.map(\.localizedName),
            selectedTitle: theme.defaultSearchScope.localizedName,
            action: #selector(defaultSearchScopeChanged(_:))
        )
        let inlineScopePopup = makePopup(
            items: InlineSearchScope.allCases.map(\.localizedName),
            selectedTitle: theme.inlineSearchScope.localizedName,
            action: #selector(inlineSearchScopeChanged(_:))
        )

        addCard(title: L("搜索与自动索引", "Search & Auto-Indexing"), rows: [
            makeControlRow(title: L("执行全局搜索（⌘P）时", "Default Global Search Scope (⌘P)"), subtitle: L("打开命令搜索面板后默认选中的搜索范围（默认：智能综合）", "Default scope when opening the ⌘P command search palette"), control: scopePopup),
            makeControlRow(title: L("窗格工具栏搜索框默认范围", "Pane Toolbar Search Box Scope"), subtitle: L("也可直接在搜索框放大镜图标上点击或右键快速切换并永久保存", "Also switchable anytime by clicking the search field magnifying glass"), control: inlineScopePopup),
            makeSwitchRow(title: L("打开搜索时自动索引当前目录及子目录", "Auto-Index Current Directory on Search"), subtitle: L("默认开启；打开搜索无需手动点击「索引当前目录」，内置 5 分钟冷却与父目录覆盖跳过机制，避免频繁高写入", "On by default; automatically indexes without manual clicks, with a 5-minute cooldown and parent coverage check"), isOn: theme.autoIndexOnSearch, action: #selector(toggleAutoIndexOnSearch(_:)))
        ])

        let visionEnabled = theme.enableVisionSemanticIndex
        let addVisionBtn = NSButton(title: L("+ 添加目录…", "+ Add Folder…"), target: self, action: #selector(addVisionFolder))
        addVisionBtn.isEnabled = visionEnabled
        let clearVisionBtn = NSButton(title: L("清空列表", "Clear List"), target: self, action: #selector(clearVisionFolders))
        clearVisionBtn.isEnabled = visionEnabled && !theme.visionIndexedFolders.isEmpty

        let authFolderRow = makeActionRow(
            title: L("已授权索引目录（\(theme.visionIndexedFolders.count) 个）", "Authorized Index Folders (\(theme.visionIndexedFolders.count))"),
            subtitle: visionEnabled
                ? L("仅对以下手动授权的文件夹进行后台视觉语义分析", "Background visual indexing runs strictly on folders authorized below")
                : L("请先开启上方「启用本地图片视觉语义索引」开关后再管理授权目录", "Turn on Local Visual Semantic Index above to manage authorized folders"),
            buttons: [addVisionBtn, clearVisionBtn]
        )
        authFolderRow.alphaValue = visionEnabled ? 1.0 : 0.55

        var visionRows: [NSView] = [
            makeSwitchRow(
                title: L("启用本地图片视觉语义索引", "Enable Local Visual Semantic Index"),
                subtitle: L("完全离线在空闲时低功耗识别图片主体，绝不上传任何隐私数据", "Offline low-power local image recognition with zero cloud uploads"),
                isOn: visionEnabled,
                action: #selector(toggleVisionIndex(_:))
            ),
            authFolderRow
        ]

        for path in theme.visionIndexedFolders {
            let rmBtn = NSButton(title: L("移除", "Remove"), target: self, action: #selector(removeSingleVisionFolder(_:)))
            rmBtn.bezelStyle = .recessed
            rmBtn.controlSize = .small
            rmBtn.identifier = NSUserInterfaceItemIdentifier(path)
            rmBtn.isEnabled = visionEnabled
            let row = makeActionRow(
                title: URL(fileURLWithPath: path).lastPathComponent,
                subtitle: path,
                isMonospacedSubtitle: true,
                buttons: [rmBtn]
            )
            row.alphaValue = visionEnabled ? 1.0 : 0.55
            visionRows.append(row)
        }

        addCard(title: L("离线视觉语义索引", "Offline Visual Semantic Index"), rows: visionRows)
    }

    // MARK: - 7. 标签与色彩
    private func renderColorTags() {
        let addBtn = NSButton(title: L("+ 新建自定义颜色标签…", "+ New Custom Color Tag…"), target: self, action: #selector(openTagPicker))
        addBtn.bezelStyle = .rounded

        var rows: [NSView] = [
            makeActionRow(
                title: L("自定义颜色标签", "Custom Color Tags"),
                subtitle: L("支持调色盘、Hex 色值与 RGB 0-255 精确配色", "Supports color wheel, Hex codes, and exact RGB 0–255 values"),
                buttons: [addBtn]
            )
        ]

        for tag in CustomTagStore.shared.allTags() {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false

            let dot = NSImageView(image: CustomTagStore.coloredDotImage(color: tag.nsColor, size: 14))
            dot.translatesAutoresizingMaskIntoConstraints = false

            let nameLbl = NSTextField(labelWithString: tag.localizedName)
            nameLbl.font = .systemFont(ofSize: 13, weight: .medium)
            nameLbl.translatesAutoresizingMaskIntoConstraints = false

            let hexLbl = NSTextField(labelWithString: "\(tag.hex)  ·  RGB(\(tag.r), \(tag.g), \(tag.b))")
            hexLbl.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            hexLbl.textColor = .secondaryLabelColor
            hexLbl.translatesAutoresizingMaskIntoConstraints = false

            row.addSubview(dot)
            row.addSubview(nameLbl)
            row.addSubview(hexLbl)

            let trailingView: NSView
            if !tag.isBuiltIn {
                let delBtn = NSButton(title: L("删除", "Delete"), target: self, action: #selector(deleteCustomTag(_:)))
                delBtn.bezelStyle = .recessed
                delBtn.controlSize = .small
                delBtn.identifier = NSUserInterfaceItemIdentifier(tag.name)
                delBtn.translatesAutoresizingMaskIntoConstraints = false
                trailingView = delBtn
            } else {
                let builtInLbl = NSTextField(labelWithString: L("系统内置", "Built-In"))
                builtInLbl.font = .systemFont(ofSize: 11)
                builtInLbl.textColor = .tertiaryLabelColor
                builtInLbl.translatesAutoresizingMaskIntoConstraints = false
                trailingView = builtInLbl
            }
            row.addSubview(trailingView)

            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
                dot.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                dot.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                nameLbl.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 10),
                nameLbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                hexLbl.leadingAnchor.constraint(greaterThanOrEqualTo: nameLbl.trailingAnchor, constant: 12),
                hexLbl.trailingAnchor.constraint(equalTo: trailingView.leadingAnchor, constant: -14),
                hexLbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                trailingView.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                trailingView.centerYAnchor.constraint(equalTo: row.centerYAnchor)
            ])
            rows.append(row)
        }

        addCard(title: L("全部颜色标签", "All Color Tags"), rows: rows)
    }

    // MARK: - 8. 剪贴板历史与加密保险库
    private func syncClipboardSettings() {
        ClipboardHistoryService.shared.applySettings(
            maxEntries: theme.clipboardMaxEntries,
            maxImageMB: theme.clipboardMaxImageMB,
            ignoreSensitiveApps: theme.clipboardIgnoreSensitiveApps,
            preserveRichText: theme.clipboardPreserveRichText,
            autoOCRImages: theme.clipboardAutoOCRImages,
            autoExpireHours: theme.clipboardAutoExpireHours,
            useKeychainKey: theme.clipboardUseKeychainKey
        )
    }

    private func clipboardEntryLimitOptions() -> [Int] {
        var opts = [50, 100, 200, 500, 1000, 2000]
        if !opts.contains(theme.clipboardMaxEntries) {
            opts.append(theme.clipboardMaxEntries)
            opts.sort()
        }
        return opts
    }

    private func clipboardImageMBOptions() -> [Int] {
        var opts = [0, 4, 8, 16, 32, 64]
        if !opts.contains(theme.clipboardMaxImageMB) {
            opts.append(theme.clipboardMaxImageMB)
            opts.sort()
        }
        return opts
    }

    private func clipboardExpireHoursOptions() -> [Int] {
        var opts = [0, 1, 24, 168, 720]
        if !opts.contains(theme.clipboardAutoExpireHours) {
            opts.append(theme.clipboardAutoExpireHours)
            opts.sort()
        }
        return opts
    }

    private func clipboardExpireLabel(for hours: Int) -> String {
        switch hours {
        case 0: return L("永不过期", "Never Expire")
        case 1: return L("1 小时后", "After 1 Hour")
        case 24: return L("24 小时后", "After 24 Hours")
        case 168: return L("7 天后", "After 7 Days")
        case 720: return L("30 天后", "After 30 Days")
        default: return L("自定义（\(hours) 小时）", "Custom (\(hours) hours)")
        }
    }

    private func renderClipboard() {
        // 卡片 1：粘贴体验与智能识别
        let axTrusted = ClipboardHistoryService.isAccessibilityTrusted(prompt: false)
        let grantAxBtn = NSButton(
            title: axTrusted ? L("重新检测权限", "Re-Check Permission") : L("请求辅助功能授权…", "Request Accessibility…"),
            target: self,
            action: #selector(requestClipboardAccessibilityPermission)
        )
        grantAxBtn.bezelStyle = .rounded

        let openAxBtn = NSButton(
            title: L("打开系统设置…", "Open System Settings…"),
            target: self,
            action: #selector(openClipboardAccessibilitySettings)
        )
        openAxBtn.bezelStyle = .rounded

        let axSubtitle = axTrusted
            ? L("已获得辅助功能授权：开启直贴后，选中条目将自动切回原应用并发送 ⌘V（按 ⇧↩ 可剥离格式以纯文本粘贴）", "Accessibility granted: selecting an entry pastes directly via ⌘V (⇧↩ for plain text).")
            : L("尚未授权辅助功能：未授权时选中条目仅复制到剪贴板，授权后即可在任意应用中一键直贴", "Accessibility not granted: entries copy to clipboard only until permission is granted.")

        addCard(
            title: L("粘贴体验与智能识别", "Paste Experience & Smart Recognition"),
            subtitle: L("按需开启选中直贴、富文本保留与离线图片文字识别；均完全本地运行，零云端上传", "Toggle auto-paste, rich text retention, and offline Vision OCR—100% local."),
            rows: [
                makeSwitchRow(
                    title: L("顶部刘海灵动剪贴板（实验性）", "Top Notch Clipboard Overlay (Experimental)"),
                    subtitle: L("在屏幕顶部刘海区域以液态动画展示剪贴板；复制时微光波纹提醒，悬停或点击即可展开粘贴（关闭则恢复光标处浮窗）", "Liquid overlay anchored to the top display notch with copy glow pulse and hover/click expand (falls back to cursor popover when off)"),
                    isOn: theme.clipboardNotchUIEnabled,
                    action: #selector(toggleClipboardNotchUI(_:))
                ),
                makeSwitchRow(
                    title: L("选中条目后直接自动粘贴 (⌘V)", "Auto-Paste Selected Entry (⌘V)"),
                    subtitle: L("开启并授予辅助功能权限后，点击或按回车将直接粘贴到原前景应用；按 ⇧↩ 可纯文本粘贴", "Directly paste into the previous app when Accessibility is granted (⇧↩ for plain text)"),
                    isOn: theme.clipboardAutoPasteEnabled,
                    action: #selector(toggleClipboardAutoPaste(_:))
                ),
                makeActionRow(
                    title: axTrusted ? L("辅助功能权限状态：已授权", "Accessibility Permission: Granted") : L("辅助功能权限状态：未授权", "Accessibility Permission: Not Granted"),
                    subtitle: axSubtitle,
                    buttons: [grantAxBtn, openAxBtn]
                ),
                makeSwitchRow(
                    title: L("保留富文本格式 (RTF / HTML)", "Preserve Rich Text Formatting (RTF / HTML)"),
                    subtitle: L("复制带排版样式的网页或文档文本时加密保留格式（上限 512 KB）；正常粘贴恢复样式，⇧↩ 自动剥离为纯文本", "Encrypt and retain RTF/HTML styles up to 512 KB (⇧↩ pastes plain text)"),
                    isOn: theme.clipboardPreserveRichText,
                    action: #selector(toggleClipboardPreserveRichText(_:))
                ),
                makeSwitchRow(
                    title: L("自动离线 OCR 识别剪贴板图片文字", "Auto Offline Vision OCR for Clipboard Images"),
                    subtitle: L("使用系统原生 Vision 引擎在后台离线识别截图中的中英文文字，支持按图内文字搜索与一键复制", "Run offline macOS Vision OCR on copied screenshots for instant text search"),
                    isOn: theme.clipboardAutoOCRImages,
                    action: #selector(toggleClipboardAutoOCR(_:))
                )
            ]
        )

        // 卡片 2：采集、上限与自动过期策略
        let maxEntriesOptions = clipboardEntryLimitOptions()
        let presetEntries: Set<Int> = [50, 100, 200, 500, 1000, 2000]
        let maxEntriesLabels = maxEntriesOptions.map { presetEntries.contains($0) ? L("\($0) 条", "\($0) items") : L("自定义（\($0) 条）", "Custom (\($0) items)") }
        let currentEntryIdx = maxEntriesOptions.firstIndex(of: theme.clipboardMaxEntries) ?? 0
        let maxEntriesPopup = makePopup(
            items: maxEntriesLabels,
            selectedIndex: currentEntryIdx,
            action: #selector(clipboardMaxEntriesChanged(_:))
        )

        let maxImgOptions = clipboardImageMBOptions()
        let presetImgs: Set<Int> = [0, 4, 8, 16, 32, 64]
        let maxImgLabels = maxImgOptions.map { val -> String in
            if val == 0 { return L("不限制（关闭）", "Unlimited (Off)") }
            return presetImgs.contains(val) ? "\(val) MB" : L("自定义（\(val) MB）", "Custom (\(val) MB)")
        }
        let currentImgIdx = maxImgOptions.firstIndex(of: theme.clipboardMaxImageMB) ?? 0
        let maxImgPopup = makePopup(
            items: maxImgLabels,
            selectedIndex: currentImgIdx,
            action: #selector(clipboardMaxImageMBChanged(_:))
        )

        let expireOptions = clipboardExpireHoursOptions()
        let expireLabels = expireOptions.map { clipboardExpireLabel(for: $0) }
        let currentExpireIdx = expireOptions.firstIndex(of: theme.clipboardAutoExpireHours) ?? 0
        let expirePopup = makePopup(
            items: expireLabels,
            selectedIndex: currentExpireIdx,
            action: #selector(clipboardAutoExpireChanged(_:))
        )

        let activeShortcutDesc = theme.resolvedGlobalClipboardShortcut?.displayString ?? theme.globalClipboardHotkeyPreset.localizedName

        addCard(
            title: L("采集、上限与自动过期", "Capture, Limits & Auto-Expire"),
            subtitle: L("超出上限或到期时自动淘汰未置顶条目；已置顶条目始终永久保留", "Unpinned entries rotate out on limit or expiry; pinned entries are kept permanently"),
            rows: [
                makeSwitchRow(
                    title: L("启用后台剪贴板监听", "Enable Background Clipboard Monitoring"),
                    subtitle: L("开启后自动记录文本、文件路径与截图；关闭后停止记录新条目", "Record copied text, file paths, and images in the background"),
                    isOn: theme.clipboardMonitoringEnabled,
                    action: #selector(toggleClipboardMonitoring(_:))
                ),
                makeSwitchRow(
                    title: L("全局快捷键唤起剪贴板面板（当前：\(activeShortcutDesc)）", "Global Clipboard Panel Shortcut (Current: \(activeShortcutDesc))"),
                    subtitle: L("可在「常规与启动」页切换 10 种预设或录制自定义组合键，避免与终端/编辑器冲突", "Switch presets or record a custom combo in General & Startup"),
                    isOn: theme.enableGlobalClipboardHotkey,
                    action: #selector(toggleGlobalClipboardHotkey(_:))
                ),
                makeSwitchRow(
                    title: L("自动跳过密码管理器与隐身内容", "Skip Password Managers & Concealed Data"),
                    subtitle: L("忽略标记为 Concealed / Transient 的复制数据及 1Password、Bitwarden、KeePassXC、钥匙串等敏感应用", "Ignore Concealed/Transient types and sensitive apps like 1Password, Bitwarden & Keychain"),
                    isOn: theme.clipboardIgnoreSensitiveApps,
                    action: #selector(toggleClipboardIgnoreSensitiveApps(_:))
                ),
                makeControlRow(
                    title: L("历史条目保存上限", "Max History Entries"),
                    subtitle: L("当前保留最多 \(theme.clipboardMaxEntries) 条记录（范围 20–2000）", "Currently keeping up to \(theme.clipboardMaxEntries) entries (range 20–2000)"),
                    control: maxEntriesPopup
                ),
                makeControlRow(
                    title: L("单张图片体积上限", "Max Single Image Size"),
                    subtitle: theme.clipboardMaxImageMB == 0
                        ? L("已关闭上限，将完整记录任意体积的剪贴板图片（注意磁盘占用）", "Unlimited: all copied images are stored regardless of size (watch disk usage)")
                        : L("超过 \(theme.clipboardMaxImageMB) MB 的剪贴板大图将跳过入库，避免保险库体积暴涨", "Images larger than \(theme.clipboardMaxImageMB) MB are skipped to prevent vault bloat"),
                    control: maxImgPopup
                ),
                makeControlRow(
                    title: L("未置顶条目自动过期清理", "Auto-Expire Unpinned Entries"),
                    subtitle: theme.clipboardAutoExpireHours == 0
                        ? L("当前永不过期，仅按容量上限滚动淘汰旧记录", "Never expires; only rotated by max entry count")
                        : L("超过 \(clipboardExpireLabel(for: theme.clipboardAutoExpireHours)) 的未置顶记录将自动删除并增量回收磁盘空间", "Unpinned entries older than \(clipboardExpireLabel(for: theme.clipboardAutoExpireHours)) are purged automatically"),
                    control: expirePopup
                )
            ]
        )

        // 卡片 3：自定义收藏分组板
        let snapshotEntries = ClipboardHistoryService.shared.allEntries()
        let addBoardBtn = NSButton(title: L("+ 新建分组…", "+ New Pinboard…"), target: self, action: #selector(addClipboardBoardFromSettings))
        addBoardBtn.bezelStyle = .rounded

        var boardRows: [NSView] = [
            makeActionRow(
                title: L("管理剪贴板收藏分组板（当前 \(theme.clipboardCustomBoards.count) 个）", "Manage Custom Pinboards (\(theme.clipboardCustomBoards.count) boards)"),
                subtitle: L("分组板会显示在剪贴板浮窗顶部的筛选栏，右键任意条目即可快速归类（例如：工作、代码、配色、常用地址）", "Pinboards appear in the clipboard filter bar for quick categorization (Work, Code, Colors, etc.)"),
                buttons: [addBoardBtn]
            )
        ]
        for board in theme.clipboardCustomBoards {
            let countInBoard = snapshotEntries.filter { $0.boardName == board }.count
            let delBtn = NSButton(title: L("删除", "Delete"), target: self, action: #selector(deleteClipboardBoardFromSettings(_:)))
            delBtn.bezelStyle = .rounded
            delBtn.contentTintColor = .systemRed
            delBtn.identifier = NSUserInterfaceItemIdentifier(board)
            boardRows.append(
                makeActionRow(
                    title: "#\(board)",
                    subtitle: L("包含 \(countInBoard) 条记录（删除分组仅移除标签，不会删除历史条目）", "\(countInBoard) items (deleting a board only removes the label, never entries)"),
                    buttons: [delBtn]
                )
            )
        }
        addCard(
            title: L("自定义收藏分组板", "Custom Pinboards"),
            subtitle: L("像看板一样按项目或场景归类常用剪贴板条目；浮窗内也支持点击「+ 分组」即时创建", "Organize frequent clips by project or topic; also creatable directly inside the clipboard popover"),
            rows: boardRows
        )

        // 卡片 4：加密单文件保险库与密钥托管
        let totalCount = snapshotEntries.count
        let pinnedCount = snapshotEntries.filter(\.pinned).count
        let imageCount = snapshotEntries.filter { $0.kind == .image }.count
        let unpinnedCount = max(0, totalCount - pinnedCount)

        let clearUnpinnedBtn = NSButton(title: L("清空未置顶历史 (\(unpinnedCount))", "Clear Unpinned (\(unpinnedCount))"), target: self, action: #selector(clearUnpinnedClipboardHistory))
        clearUnpinnedBtn.bezelStyle = .rounded
        clearUnpinnedBtn.isEnabled = unpinnedCount > 0

        let vacuumBtn = NSButton(title: L("彻底清空并压缩保险库…", "Wipe & Compact Vault…"), target: self, action: #selector(vacuumClipboardVault(_:)))
        vacuumBtn.bezelStyle = .rounded
        vacuumBtn.contentTintColor = .systemRed

        let statusTitleLabel = NSTextField(labelWithString: L("存储状态：\(totalCount) 条（置顶 \(pinnedCount) · 图片 \(imageCount) · 正在计算磁盘占用…）", "Storage: \(totalCount) entries (Pinned \(pinnedCount) · Images \(imageCount) · Calculating size…)"))
        statusTitleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        statusTitleLabel.lineBreakMode = .byTruncatingTail
        statusTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let fullVaultPath = ClipboardHistoryService.shared.vaultFileURL.path
        let shortVaultPath = (fullVaultPath as NSString).abbreviatingWithTildeInPath
        let statusSubtitleLabel = NSTextField(labelWithString: L("\(shortVaultPath)（权限 0600 · AES-256-GCM 静态加密）", "\(shortVaultPath) (0600 · AES-256-GCM Encrypted at Rest)"))
        statusSubtitleLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        statusSubtitleLabel.textColor = .secondaryLabelColor
        statusSubtitleLabel.lineBreakMode = .byTruncatingMiddle
        statusSubtitleLabel.toolTip = fullVaultPath
        statusSubtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let btnStack = NSStackView(views: [clearUnpinnedBtn, vacuumBtn])
        btnStack.orientation = .horizontal
        btnStack.spacing = 8
        btnStack.translatesAutoresizingMaskIntoConstraints = false

        let statusRow = NSStackView(views: [statusTitleLabel, statusSubtitleLabel, btnStack])
        statusRow.orientation = .vertical
        statusRow.alignment = .leading
        statusRow.spacing = 6
        statusRow.setCustomSpacing(10, after: statusSubtitleLabel)
        statusRow.translatesAutoresizingMaskIntoConstraints = false
        statusRow.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            statusTitleLabel.widthAnchor.constraint(lessThanOrEqualTo: statusRow.widthAnchor),
            statusSubtitleLabel.widthAnchor.constraint(lessThanOrEqualTo: statusRow.widthAnchor)
        ])

        let keychainHosted = ClipboardHistoryService.shared.hasKeychainHostedKey()
        let keychainSwitchRow = makeSwitchRow(
            title: L("同步托管加密主密钥至 macOS 钥匙串", "Back Up Master Key to macOS Keychain"),
            subtitle: keychainHosted
                ? L("已同步至本机登录钥匙串，与本机私密密钥文件形成双保险（仅限本机解锁后访问）", "Synced to local login Keychain alongside your local private keyfile (accessible on this Mac after unlock)")
                : L("开启后将加密主密钥同步备份到本机钥匙串，关闭时仅移除钥匙串副本，不影响现有历史记录", "Mirror your encryption master key to local Keychain; disabling only removes the Keychain copy"),
            isOn: theme.clipboardUseKeychainKey,
            action: #selector(toggleClipboardUseKeychainKey(_:))
        )

        var vaultRows: [NSView] = [statusRow, keychainSwitchRow]

        if let keyErr = ClipboardHistoryService.shared.vaultKeyError {
            let errRow = makeActionRow(
                title: L("加密密钥异常（已进入只读保护模式）", "Encryption Key Error (Read-Only Protection Mode)"),
                subtitle: keyErr,
                buttons: []
            )
            vaultRows.insert(errRow, at: 0)
        }

        if ClipboardHistoryService.shared.hasLegacyPlaintextFiles {
            let migrateBtn = NSButton(title: L("立即迁移并清理旧明文", "Migrate & Clean Legacy Plaintext"), target: self, action: #selector(migrateLegacyClipboardNow(_:)))
            migrateBtn.bezelStyle = .rounded
            migrateBtn.contentTintColor = .systemOrange
            let legacyRow = makeActionRow(
                title: L("检测到旧版明文剪贴板残留文件", "Legacy Plaintext Clipboard Files Detected"),
                subtitle: L("可能是旧版本驻留进程回写了 clipboard_history.json；请先确认旧版已退出，再点击迁移清理", "An older process may have written clipboard_history.json; quit older builds and click Migrate"),
                buttons: [migrateBtn]
            )
            vaultRows.append(legacyRow)
        }

        addCard(
            title: L("加密单文件保险库与密钥托管", "Encrypted Vault & Keychain Hosting"),
            subtitle: L("所有文本、富文本、OCR 与图片均经 AES-256-GCM 加密后写入单个不透明 SQLite 文件，磁盘无明文图片与 JSON，不会被 Spotlight 索引", "All text, rich text, OCR, and images are AES-256-GCM encrypted in a single SQLite vault hidden from Spotlight."),
            rows: vaultRows
        )

        ClipboardHistoryService.shared.vaultStatsAsync { [weak statusTitleLabel] stats in
            guard let statusTitleLabel else { return }
            let sizeStr = ByteCountFormatter.string(fromByteCount: stats.diskBytes, countStyle: .file)
            statusTitleLabel.stringValue = L("存储状态：\(stats.totalCount) 条（置顶 \(stats.pinnedCount) · 图片 \(stats.imageCount) · 占用 \(sizeStr)）", "Storage: \(stats.totalCount) entries (Pinned \(stats.pinnedCount) · Images \(stats.imageCount) · \(sizeStr))")
        }
    }

    @objc private func toggleClipboardNotchUI(_ sender: NSSwitch) {
        theme.clipboardNotchUIEnabled = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleClipboardAutoPaste(_ sender: NSSwitch) {
        theme.clipboardAutoPasteEnabled = (sender.state == .on)
        if theme.clipboardAutoPasteEnabled && !ClipboardHistoryService.isAccessibilityTrusted(prompt: false) {
            _ = ClipboardHistoryService.isAccessibilityTrusted(prompt: true)
        }
        emitChange()
        renderSelectedCategory()
    }

    @objc private func requestClipboardAccessibilityPermission() {
        _ = ClipboardHistoryService.isAccessibilityTrusted(prompt: true)
        renderSelectedCategory()
    }

    @objc private func openClipboardAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleClipboardPreserveRichText(_ sender: NSSwitch) {
        theme.clipboardPreserveRichText = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleClipboardAutoOCR(_ sender: NSSwitch) {
        theme.clipboardAutoOCRImages = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleClipboardMonitoring(_ sender: NSSwitch) {
        theme.clipboardMonitoringEnabled = (sender.state == .on)
        if theme.clipboardMonitoringEnabled {
            ClipboardHistoryService.shared.startMonitoring()
        } else {
            ClipboardHistoryService.shared.stopMonitoring()
        }
        emitChange()
    }

    @objc private func toggleClipboardIgnoreSensitiveApps(_ sender: NSSwitch) {
        theme.clipboardIgnoreSensitiveApps = (sender.state == .on)
        emitChange()
    }

    @objc private func clipboardMaxEntriesChanged(_ sender: NSPopUpButton) {
        let options = clipboardEntryLimitOptions()
        let idx = max(0, min(sender.indexOfSelectedItem, options.count - 1))
        theme.clipboardMaxEntries = options[idx]
        emitChange()
        renderSelectedCategory()
    }

    @objc private func clipboardMaxImageMBChanged(_ sender: NSPopUpButton) {
        let options = clipboardImageMBOptions()
        let idx = max(0, min(sender.indexOfSelectedItem, options.count - 1))
        theme.clipboardMaxImageMB = options[idx]
        emitChange()
        renderSelectedCategory()
    }

    @objc private func clipboardAutoExpireChanged(_ sender: NSPopUpButton) {
        let options = clipboardExpireHoursOptions()
        let idx = max(0, min(sender.indexOfSelectedItem, options.count - 1))
        theme.clipboardAutoExpireHours = options[idx]
        emitChange()
        renderSelectedCategory()
    }

    @objc private func toggleClipboardUseKeychainKey(_ sender: NSSwitch) {
        let wantEnabled = (sender.state == .on)
        let ok = ClipboardHistoryService.shared.setKeychainHostingEnabled(wantEnabled)
        guard ok else {
            theme.clipboardUseKeychainKey = !wantEnabled
            sender.state = theme.clipboardUseKeychainKey ? .on : .off
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = wantEnabled ? L("无法写入 macOS 钥匙串", "Unable to Write to macOS Keychain") : L("无法从 macOS 钥匙串移除密钥副本", "Unable to Remove Key Copy from macOS Keychain")
            alert.informativeText = L("系统钥匙串拒绝了访问或当前处于锁定状态，已自动回滚开关。本地 0600 密钥与历史记录未受影响。", "Keychain access was denied or locked; toggle reverted. Local 0600 key and history are unaffected.")
            alert.addButton(withTitle: L("好的", "OK"))
            alert.runModal()
            renderSelectedCategory()
            return
        }
        theme.clipboardUseKeychainKey = wantEnabled
        emitChange()
        renderSelectedCategory()
    }

    @objc private func addClipboardBoardFromSettings() {
        let alert = NSAlert()
        alert.messageText = L("新建剪贴板收藏分组", "New Clipboard Pinboard")
        alert.informativeText = L("输入分组名称（例如：工作、代码片段、常用地址、配色）：", "Enter a pinboard name (e.g., Work, Snippets, Links, Colors):")
        alert.addButton(withTitle: L("创建", "Create"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.placeholderString = L("分组名称", "Pinboard Name")
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if !theme.clipboardCustomBoards.contains(name) {
            theme.clipboardCustomBoards.append(name)
            emitChange()
            renderSelectedCategory()
        }
    }

    @objc private func deleteClipboardBoardFromSettings(_ sender: NSButton) {
        guard let board = sender.identifier?.rawValue, !board.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = L("删除收藏分组「\(board)」？", "Delete Pinboard \"\(board)\"?")
        alert.informativeText = L("分组内的条目不会被删除，但会取消该分组归属。确定继续吗？", "Items in this board will be kept, but they will be removed from this board. Continue?")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("删除分组", "Delete Board"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        theme.clipboardCustomBoards.removeAll { $0 == board }
        ClipboardHistoryService.shared.deleteBoard(board)
        emitChange()
        renderSelectedCategory()
    }

    @objc private func clearUnpinnedClipboardHistory() {
        let alert = NSAlert()
        alert.messageText = L("清空全部未置顶的剪贴板历史？", "Clear Unpinned Clipboard History?")
        alert.informativeText = L("将永久删除所有未置顶的历史条目，已置顶与分组收藏条目不受影响。此操作不可撤销。", "Permanently deletes all unpinned clipboard items. Pinned items and boards are kept. This cannot be undone.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("清空未置顶历史", "Clear Unpinned"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ClipboardHistoryService.shared.clearUnpinned()
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func migrateLegacyClipboardNow(_ sender: NSButton) {
        sender.isEnabled = false
        sender.title = L("迁移中…", "Migrating…")
        ClipboardHistoryService.shared.migrateLegacyPlaintextAsync { [weak self] _ in
            guard let self else { return }
            self.flashSavedFeedback()
            self.renderSelectedCategory()
        }
    }

    @objc private func vacuumClipboardVault(_ sender: NSButton) {
        let alert = NSAlert()
        alert.messageText = L("彻底清空剪贴板加密保险库？", "Wipe Encrypted Clipboard Vault?")
        alert.informativeText = L("将永久删除全部剪贴板历史（含已置顶条目与图片）并清理压缩存储空间，此操作不可撤销。", "Permanently deletes all clipboard history (including pinned items and images) and compacts vault storage. This cannot be undone.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("彻底清空并压缩", "Wipe & Compact"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        sender.isEnabled = false
        sender.title = L("压缩中…", "Compacting…")
        ClipboardHistoryService.shared.clearAllAndVacuumAsync { [weak self] in
            guard let self else { return }
            self.flashSavedFeedback()
            self.renderSelectedCategory()
        }
    }

    // MARK: - 9. 快捷键与高级
    private func renderGitAdvanced() {
        let stylePopup = makePopup(
            items: GitVisualStyle.allCases.map(\.displayName),
            selectedTitle: theme.gitVisualStyle.displayName,
            action: #selector(gitVisualStyleChanged(_:))
        )
        let termPopup = makePopup(
            items: GitTerminologyMode.allCases.map(\.displayName),
            selectedTitle: theme.gitTerminologyMode.displayName,
            action: #selector(gitTerminologyModeChanged(_:))
        )
        addCard(title: L("Git 可视化图谱与工作台", "Git Visual Graph & Studio"), rows: [
            makeControlRow(title: L("Git 可视化视图风格", "Git Visual Style"), subtitle: L("硬核专业版提供紧凑多车道树状图与全量操作；直白新手版提供大卡片与引导提示", "Pro mode offers compact multi-lane graphs; Beginner mode uses guided cards"), control: stylePopup),
            makeControlRow(title: L("Git 术语与文案模式", "Git Terminology Mode"), subtitle: L("支持工程专业术语、中文通俗术语与「存档 / 读档 / 平行世界」游戏化术语无缝切换", "Switch seamlessly between Standard Engineering, Plain Language, and Gaming terms"), control: termPopup),
            makeSwitchRow(title: L("显示鼠标悬浮通俗解释", "Show Hover Plain-Language Tooltips"), subtitle: L("鼠标悬停在任意 Git 按钮、节点或菜单项上时，弹出大白话说明该操作的作用与风险", "Explain what each Git button, node, or action does and its risks on hover"), isOn: theme.gitShowHoverExplanations, action: #selector(toggleGitShowHoverExplanations(_:))),
            makeSwitchRow(title: L("打开 Git 面板时自动折叠左侧边栏", "Auto-Collapse Sidebar When Opening Git Panel"), subtitle: L("在小屏幕设备上保留更宽敞的变更对比空间", "Gives diff and commit views more horizontal space on smaller displays"), isOn: theme.autoCollapseSidebarOnGitOpen, action: #selector(toggleAutoCollapseSidebarOnGit(_:))),
            makeSwitchRow(title: L("初始化仓库时自动生成标准 .gitignore", "Auto-Generate Standard .gitignore on git init"), subtitle: L("执行 git init 时自动排除 .DS_Store 与常见构建产物", "Automatically ignore .DS_Store and common build artifacts on git init"), isOn: theme.gitAutoCreateGitignore, action: #selector(toggleGitAutoGitignore(_:)))
        ])

        var shortcutRows: [NSView] = []
        for action in PrismActionID.allCases {
            let isRecording = (recordingAction == action)
            let sc = keybindings.shortcut(for: action)
            let btnTitle = isRecording ? L("请按下组合键… (Esc 取消)", "Press shortcut… (Esc to cancel)") : sc.displayString
            let btn = NSButton(title: btnTitle, target: self, action: #selector(beginShortcutRecording(_:)))
            btn.bezelStyle = .rounded
            btn.font = .monospacedSystemFont(ofSize: 12, weight: isRecording ? .semibold : .medium)
            btn.identifier = NSUserInterfaceItemIdentifier(action.rawValue)
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 148).isActive = true
            if isRecording {
                btn.contentTintColor = .controlAccentColor
            }
            shortcutRows.append(makeControlRow(title: action.title, control: btn))
        }

        let resetKeysBtn = NSButton(title: L("恢复全部默认快捷键", "Reset All Default Shortcuts"), target: self, action: #selector(resetAllKeybindings))
        let openKeysBtn = NSButton(title: L("打开 keybindings.json", "Open keybindings.json"), target: self, action: #selector(openKeybindingsFile))
        shortcutRows.append(makeActionRow(title: L("快捷键配置文件", "Keybindings Config File"), subtitle: L("点击上方任意快捷键按钮并直接按下新组合键即可生效", "Click any shortcut button above and press a new key combination"), buttons: [resetKeysBtn, openKeysBtn]))

        addCard(title: L("交互式快捷键录制", "Interactive Shortcut Recorder"), rows: shortcutRows)

        let openPluginsBtn = NSButton(title: L("打开插件目录", "Open Plugins Folder"), target: self, action: #selector(openPluginsDir))
        addCard(title: L("可扩展插件", "Extensible Plugins"), rows: [
            makeActionRow(title: L("本地插件目录", "Local Plugins Directory"), subtitle: PluginManager.pluginsDirectory.path, isMonospacedSubtitle: true, buttons: [openPluginsBtn])
        ])

        let bookmarkCount = ServerBookmarkStore.shared.allBookmarks().count
        let openServerCenterBtn = NSButton(title: L("打开服务器中心 (⌘K)…", "Open Server Center (⌘K)…"), target: self, action: #selector(openConnectServerFromSettings))
        addCard(title: L("网络卷与远程服务器", "Network & Remote Servers"), subtitle: L("针对 SMB/NFS/AFP 挂载卷启用零卡死快路径与防 Error -36 保护，并通过原生 Remote VFS 直连 SFTP、WebDAV、FTP/FTPS 与 S3 兼容云存储。", "Enables zero-stall fast-path and anti-Error -36 protection for SMB/NFS/AFP mounts, plus native Remote VFS for SFTP, WebDAV, FTP/FTPS, and S3-compatible cloud storage."), rows: [
            makeActionRow(title: L("服务器书签与凭据管理", "Server Bookmarks & Credentials"), subtitle: L("已保存 \(bookmarkCount) 个服务器书签（凭据加密存储于 macOS Keychain，支持 AWS S3 / R2 / B2 / MinIO 与 SSH TOFU 主机校验）", "\(bookmarkCount) saved server bookmark(s) (credentials stored in macOS Keychain; supports AWS S3 / R2 / B2 / MinIO & SSH TOFU verification)"), buttons: [openServerCenterBtn])
        ])
    }

    @objc private func openConnectServerFromSettings() {
        onOpenConnectServer?()
    }

    // MARK: - 9. 右键菜单（JSON 驱动的模块化右键菜单编辑器）
    private func renderContextMenu() {
        contextMenuConfig = ContextMenuConfig.load()

        let addSepBtn = NSButton(title: L("+ 插入分隔线", "+ Insert Separator"), target: self, action: #selector(ctxMenuInsertSeparator))
        let exportBtn = NSButton(title: L("导出 JSON…", "Export JSON…"), target: self, action: #selector(ctxMenuExportJSON))
        let importBtn = NSButton(title: L("导入 JSON…", "Import JSON…"), target: self, action: #selector(ctxMenuImportJSON))
        let resetBtn = NSButton(title: L("恢复默认", "Reset Default"), target: self, action: #selector(ctxMenuResetDefaults))
        addCard(title: L("右键菜单扩展管理", "Context Menu Extensions"), subtitle: L("所有右键菜单项的显隐、顺序、所属子菜单分组与分隔线均实时写入 JSON，可随时导出分享给他人。", "Visibility, order, submenu groups, and separators are saved to JSON and shareable as extensions."), rows: [
            makeActionRow(title: L("菜单结构操作", "Menu Structure Actions"), subtitle: L("配置文件：\(ContextMenuConfig.configFileURL.path)", "Config file: \(ContextMenuConfig.configFileURL.path)"), isMonospacedSubtitle: true, buttons: [addSepBtn, exportBtn, importBtn, resetBtn])
        ])

        var entryRows: [NSView] = []
        for (idx, entry) in contextMenuConfig.entries.enumerated() {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false

            let visCheck = NSButton(checkboxWithTitle: "", target: self, action: #selector(ctxMenuToggleVisible(_:)))
            visCheck.state = entry.isVisible ? .on : .off
            visCheck.tag = idx
            visCheck.controlSize = .small

            let nameLabel = NSTextField(labelWithString: ContextMenuConfig.displayName(for: entry))
            nameLabel.font = entry.kind == .separator ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 12.5, weight: .medium)
            nameLabel.textColor = entry.isVisible ? (entry.kind == .separator ? .tertiaryLabelColor : .labelColor) : .tertiaryLabelColor
            nameLabel.lineBreakMode = .byTruncatingTail
            nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let groupPopup = NSPopUpButton(frame: .zero, pullsDown: false)
            groupPopup.controlSize = .small
            for g in ContextMenuGroup.allCases {
                groupPopup.addItem(withTitle: g.displayName)
            }
            if let gIdx = ContextMenuGroup.allCases.firstIndex(of: entry.group) {
                groupPopup.selectItem(at: gIdx)
            }
            groupPopup.tag = idx
            groupPopup.target = self
            groupPopup.action = #selector(ctxMenuChangeGroup(_:))
            groupPopup.widthAnchor.constraint(equalToConstant: 148).isActive = true

            let upBtn = NSButton(title: "↑", target: self, action: #selector(ctxMenuMoveUp(_:)))
            upBtn.tag = idx
            upBtn.controlSize = .small
            upBtn.bezelStyle = .rounded
            upBtn.isEnabled = idx > 0

            let downBtn = NSButton(title: "↓", target: self, action: #selector(ctxMenuMoveDown(_:)))
            downBtn.tag = idx
            downBtn.controlSize = .small
            downBtn.bezelStyle = .rounded
            downBtn.isEnabled = idx < contextMenuConfig.entries.count - 1

            row.addArrangedSubview(visCheck)
            row.addArrangedSubview(nameLabel)
            row.addArrangedSubview(groupPopup)
            row.addArrangedSubview(upBtn)
            row.addArrangedSubview(downBtn)

            if entry.kind == .separator {
                let delBtn = NSButton(title: L("删", "Del"), target: self, action: #selector(ctxMenuDeleteEntry(_:)))
                delBtn.tag = idx
                delBtn.controlSize = .small
                delBtn.bezelStyle = .rounded
                row.addArrangedSubview(delBtn)
            }

            entryRows.append(row)
        }

        addCard(title: L("菜单项顺序、显隐与子菜单分组（共 \(contextMenuConfig.entries.count) 项）", "Menu Item Order, Visibility & Groups (\(contextMenuConfig.entries.count) items)"), rows: entryRows)
    }

    // MARK: - 10. Addon 插件中心（二级子标签独立管理）
    private func renderAddons() {
        let plugins: [PrismPluginManifest]
        if !hasLoadedPluginsCache {
            plugins = PluginManager.shared.reloadPlugins()
            hasLoadedPluginsCache = true
        } else {
            plugins = PluginManager.shared.plugins(of: nil, includeDisabled: true)
        }

        // 顶部二级 Tab 切换栏
        let seg = NSSegmentedControl(
            labels: AddonSubTab.allCases.map(\.title),
            trackingMode: .selectOne,
            target: self,
            action: #selector(addonSubTabChanged(_:))
        )
        seg.segmentStyle = .rounded
        seg.segmentDistribution = .fillEqually
        seg.selectedSegment = selectedAddonSubTab.rawValue
        seg.translatesAutoresizingMaskIntoConstraints = false
        seg.heightAnchor.constraint(equalToConstant: 28).isActive = true
        addFullWidth(seg)

        switch selectedAddonSubTab {
        case .overview:
            renderAddonOverviewSubTab(plugins: plugins)
        case .vision:
            renderAddonVisionSubTab()
        case .aiAssistant:
            renderAddonAISubTab()
        case .builtInAndDev:
            renderAddonBuiltInAndDevSubTab()
        }
    }

    private func renderAddonOverviewSubTab(plugins: [PrismPluginManifest]) {
        addonHealthGeneration &+= 1
        let healthGen = addonHealthGeneration
        // 卡片 1：快速直达各核心 Addon 设置
        let visionStatus = VisionAddonBridge.status()
        let aiInstalled = PluginManager.shared.plugin(id: PrismBuiltInAIAddonInstaller.addonID, includeDisabled: true) != nil
        let visionJumpBtn = NSButton(title: L("管理模型与设置 →", "Manage Models & Settings →"), target: self, action: #selector(jumpToAddonSubTab(_:)))
        visionJumpBtn.tag = AddonSubTab.vision.rawValue
        let visionLaunchBtn = NSButton(title: L("打开视觉分类", "Open Vision Classify"), target: self, action: #selector(openSmartVisualClassifyFromSettings))
        visionLaunchBtn.contentTintColor = .controlAccentColor

        let aiJumpBtn = NSButton(title: L("配置 API 与总闸 →", "Configure API & Kill Switch →"), target: self, action: #selector(jumpToAddonSubTab(_:)))
        aiJumpBtn.tag = AddonSubTab.aiAssistant.rawValue
        let aiLaunchBtn = NSButton(title: L("打开 AI 助手", "Open AI Assistant"), target: self, action: #selector(openAIAssistantFromSettings))

        let visionDesc = visionStatus.isModelReady
            ? L("已就绪 · 当前模型：\(visionStatus.activeModelDisplayName)（已下载 \(visionStatus.downloadedModels.count) 个）", "Ready · Active: \(visionStatus.activeModelDisplayName) (\(visionStatus.downloadedModels.count) downloaded)")
            : L("尚未导入或下载离线 GPU 视觉模型（可在「视觉分类」子标签一键下载或导入）", "No offline GPU vision model installed yet (download or import in the Vision Classify tab)")
        let aiDesc = aiInstalled
            ? (AIAgentConfig.load().hardKillSwitchEnabled ? L("已安装 · 物理总闸已通电", "Installed · Hard Kill Switch ON") : L("已安装 · 物理总闸已切断（0 外部请求）", "Installed · Hard Kill Switch OFF (0 external requests)"))
            : L("尚未安装内置 AI Agent Addon（可在「AI 助手」子标签一键安装）", "Built-in AI Agent Addon not installed (one-click install in AI Assistant tab)")

        addCard(
            title: L("核心扩展快捷管理", "Core Built-In Extensions"),
            subtitle: L("通过上方二级标签页可分别独立配置每一个 Addon，互不干扰。", "Use the sub-tabs above to configure each Addon independently."),
            rows: [
                makeSwitchRow(
                    title: L("在顶部工具栏显示插件九宫格收集器", "Show Addon 9-Dot Launcher in Top Toolbar"),
                    subtitle: L("在主窗口顶部工具栏显示九宫格图标，集中收纳常用固定插件与更多插件（支持展开/收起与编辑排序）", "Show a Google-style 9-dot launcher in the top toolbar to pin favorites and access all enabled Addons."),
                    isOn: theme.showAddonLauncherInToolbar,
                    action: #selector(toggleShowAddonLauncherInToolbar(_:))
                ),
                makeActionRow(title: L("智能视觉分类（离线 GPU · SigLIP）", "Smart Visual Classify (Offline GPU · SigLIP)"), subtitle: visionDesc, buttons: [visionLaunchBtn, visionJumpBtn]),
                makeActionRow(title: L("AI 助手（本地工具链 + 可控 API）", "AI Assistant (Local Tools + Controlled API)"), subtitle: aiDesc, buttons: [aiLaunchBtn, aiJumpBtn])
            ]
        )

        // 卡片 2：已安装的外部 Addon / Mod 列表（零冗余移动安装 + 一键导出分享）
        let installFolderBtn = NSButton(title: L("+ 移动安装文件夹…", "+ Move-Install Folder…"), target: self, action: #selector(installAddonFolderMoved))
        let importArchiveBtn = NSButton(title: L("导入 .prismaddon / .zip…", "Import .prismaddon / .zip…"), target: self, action: #selector(importAddonArchive))
        let openDirBtn = NSButton(title: L("打开插件目录", "Open Plugins Folder"), target: self, action: #selector(openPluginsDir))
        let refreshBtn = NSButton(title: L("刷新", "Refresh"), target: self, action: #selector(refreshInstalledAddons))

        var addonRows: [NSView] = [
            makeActionRow(
                title: L("安装与分享（零冗余空间）", "Install & Share (Zero Duplicate Storage)"),
                subtitle: L("安装本地 Addon 文件夹时会直接「移动」进插件目录（不复制两份浪费磁盘）；随时可一键打包为 .prismaddon 分享给他人", "Local folders are moved directly into Plugins (no duplicate copies); export anytime as .prismaddon."),
                buttons: [installFolderBtn, importArchiveBtn, openDirBtn, refreshBtn]
            )
        ]

        if plugins.isEmpty {
            let emptyLbl = NSTextField(labelWithString: L("尚未安装外部 Addon。可前往「设备与开发」下载 SKILL.md 让 AI 帮你制作扩展，或导入 .prismaddon 文件。", "No external Addons installed yet. Export SKILL.md under Devices & Dev or import a .prismaddon package."))
            emptyLbl.font = .systemFont(ofSize: 12)
            emptyLbl.textColor = .tertiaryLabelColor
            addonRows.append(emptyLbl)
        } else {
            for plugin in plugins {
                let policy = PluginManager.shared.permissionPolicy(for: plugin.id)
                let container = NSStackView()
                container.orientation = .vertical
                container.alignment = .leading
                container.spacing = 6
                container.translatesAutoresizingMaskIntoConstraints = false

                let topRow = NSStackView()
                topRow.orientation = .horizontal
                topRow.alignment = .centerY
                topRow.spacing = 8
                topRow.translatesAutoresizingMaskIntoConstraints = false

                let authorText = (plugin.author?.isEmpty == false) ? " · \(plugin.author!)" : ""
                var capBadges: [String] = []
                if let params = plugin.parameters, !params.isEmpty {
                    capBadges.append(L("参数表单(\(params.count))", "Params (\(params.count))"))
                }
                if plugin.kind == .preview {
                    capBadges.append(L("自定义预览", "Custom Preview"))
                } else if plugin.kind == .column {
                    capBadges.append(L("自定义列", "Custom Column"))
                }
                let capText = capBadges.isEmpty ? "" : " · " + capBadges.joined(separator: " / ")
                let platformTag = L(" · 平台 v\(plugin.effectiveAddonPlatformVersion)", " · API v\(plugin.effectiveAddonPlatformVersion)")
                let subtitleText = "\(plugin.kind.displayName) · v\(plugin.version)\(platformTag)\(authorText)\(capText) · \(plugin.id)"
                let textBlock = makeTitleBlock(
                    title: plugin.localizedName,
                    subtitle: plugin.localizedDescription.isEmpty ? subtitleText : "\(plugin.localizedDescription)（\(subtitleText)）"
                )
                textBlock.toolTip = plugin.hasExplicitPlatformVersion
                    ? L("插件声明平台规范：v\(plugin.effectiveAddonPlatformVersion)", "Declared Addon Platform: v\(plugin.effectiveAddonPlatformVersion)")
                    : L("自动推断平台规范：v\(plugin.effectiveAddonPlatformVersion)", "Inferred Addon Platform: v\(plugin.effectiveAddonPlatformVersion)")
                textBlock.setContentHuggingPriority(.defaultLow, for: .horizontal)
                textBlock.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                let enableSwitch = NSSwitch()
                enableSwitch.controlSize = .small
                enableSwitch.state = plugin.isEnabled ? .on : .off
                enableSwitch.identifier = NSUserInterfaceItemIdentifier(plugin.id)
                enableSwitch.target = self
                enableSwitch.action = #selector(togglePluginEnabled(_:))

                topRow.addArrangedSubview(textBlock)

                if plugin.id == VisionAddonBridge.addonID {
                    let cfgBtn = NSButton(title: L("设置", "Settings"), target: self, action: #selector(jumpToAddonSubTab(_:)))
                    cfgBtn.bezelStyle = .rounded
                    cfgBtn.controlSize = .small
                    cfgBtn.tag = AddonSubTab.vision.rawValue
                    topRow.addArrangedSubview(cfgBtn)
                } else if plugin.id == PrismBuiltInAIAddonInstaller.addonID {
                    let cfgBtn = NSButton(title: L("设置", "Settings"), target: self, action: #selector(jumpToAddonSubTab(_:)))
                    cfgBtn.bezelStyle = .rounded
                    cfgBtn.controlSize = .small
                    cfgBtn.tag = AddonSubTab.aiAssistant.rawValue
                    topRow.addArrangedSubview(cfgBtn)
                }

                let exportBtn = NSButton(title: L("导出…", "Export…"), target: self, action: #selector(exportInstalledAddon(_:)))
                exportBtn.bezelStyle = .rounded
                exportBtn.controlSize = .small
                exportBtn.identifier = NSUserInterfaceItemIdentifier(plugin.id)

                let uninstallBtn = NSButton(title: L("卸载", "Uninstall"), target: self, action: #selector(uninstallInstalledAddon(_:)))
                uninstallBtn.bezelStyle = .recessed
                uninstallBtn.controlSize = .small
                uninstallBtn.identifier = NSUserInterfaceItemIdentifier(plugin.id)

                topRow.addArrangedSubview(enableSwitch)
                topRow.addArrangedSubview(exportBtn)
                topRow.addArrangedSubview(uninstallBtn)

                // 每个插件的独立权限管控条
                let permRow = NSStackView()
                permRow.orientation = .horizontal
                permRow.alignment = .centerY
                permRow.spacing = 8
                permRow.translatesAutoresizingMaskIntoConstraints = false

                let permTitle = NSTextField(labelWithString: L("权限级别：", "Permission:"))
                permTitle.font = .systemFont(ofSize: 11.5, weight: .medium)
                permTitle.textColor = .secondaryLabelColor

                let permPopup = NSPopUpButton(frame: .zero, pullsDown: false)
                permPopup.controlSize = .small
                for lvl in AddonPermissionLevel.allCases {
                    permPopup.addItem(withTitle: lvl.displayName)
                }
                if let selIdx = AddonPermissionLevel.allCases.firstIndex(of: policy.level) {
                    permPopup.selectItem(at: selIdx)
                }
                permPopup.identifier = NSUserInterfaceItemIdentifier(plugin.id)
                permPopup.target = self
                permPopup.action = #selector(pluginPermissionLevelChanged(_:))
                permRow.addArrangedSubview(permTitle)
                permRow.addArrangedSubview(permPopup)

                if policy.level == .scopedDirectories {
                    let scopeBtn = NSButton(title: L("授权目录 (\(policy.allowedDirectories.count))…", "Scoped Folders (\(policy.allowedDirectories.count))…"), target: self, action: #selector(pickPluginAllowedDirectory(_:)))
                    scopeBtn.bezelStyle = .rounded
                    scopeBtn.controlSize = .small
                    scopeBtn.identifier = NSUserInterfaceItemIdentifier(plugin.id)
                    permRow.addArrangedSubview(scopeBtn)
                }

                container.addArrangedSubview(topRow)
                container.addArrangedSubview(permRow)

                // Addon Platform v2.3：插件完整性校验 & 模块化 locales/ 健康度徽章行（后台异步计算，零主线程卡顿）
                let healthRow = NSStackView()
                healthRow.orientation = .horizontal
                healthRow.alignment = .centerY
                healthRow.spacing = 12
                healthRow.translatesAutoresizingMaskIntoConstraints = false

                let integrityLbl = NSTextField(labelWithString: L("正在校验完整性…", "Verifying integrity…"))
                integrityLbl.font = .systemFont(ofSize: 11, weight: .medium)
                integrityLbl.textColor = .secondaryLabelColor
                healthRow.addArrangedSubview(integrityLbl)

                let locLbl = NSTextField(labelWithString: "")
                locLbl.font = .systemFont(ofSize: 11, weight: .medium)
                locLbl.isHidden = true
                healthRow.addArrangedSubview(locLbl)

                healthRow.addArrangedSubview(NSView())
                container.addArrangedSubview(healthRow)

                let pluginSnapshot = plugin
                Task { @MainActor [weak self, weak integrityLbl, weak locLbl] in
                    let (integrityStatus, localeReport) = await Task.detached(priority: .utility) {
                        let status = PluginManager.shared.verifyAddonIntegrity(pluginSnapshot)
                        let report = AddonLocaleInspector.inspect(plugin: pluginSnapshot)
                        return (status, report)
                    }.value
                    guard let self, self.addonHealthGeneration == healthGen,
                          let integrityLbl, let locLbl else { return }
                        switch integrityStatus {
                        case .verifiedSigned:
                            integrityLbl.stringValue = L("✓ 已签名验证", "✓ Signed")
                            integrityLbl.textColor = .systemGreen
                            integrityLbl.toolTip = L("入口二进制已通过 macOS 代码签名验证", "Entry binary passed macOS code signature verification")
                        case .verifiedDigest:
                            integrityLbl.stringValue = L("✓ 完整性已校验", "✓ Integrity Verified")
                            integrityLbl.textColor = .systemGreen
                            integrityLbl.toolTip = L("插件目录 SHA-256 与安装基线一致", "Addon directory SHA-256 matches install baseline")
                        case .modified:
                            integrityLbl.stringValue = L("⚠ 文件已变动", "⚠ Modified on Disk")
                            integrityLbl.textColor = .systemOrange
                            integrityLbl.toolTip = L("插件目录内容与安装时记录的 SHA-256 摘要不一致", "Addon directory differs from recorded install SHA-256 digest")
                        case .unverified:
                            integrityLbl.stringValue = L("未校验基线", "Unverified Baseline")
                            integrityLbl.textColor = .secondaryLabelColor
                            integrityLbl.toolTip = L("未签名且无安装摘要基线（手动放入或旧版本安装）", "Unsigned and no recorded install digest (manually placed or legacy install)")
                        }
                        if localeReport.hasLocalesDirectory {
                            locLbl.isHidden = false
                            if localeReport.isHealthy {
                                locLbl.stringValue = L("🌐 多语言 \(localeReport.availableLocales.count) 种（正常）", "🌐 \(localeReport.availableLocales.count) Locales (OK)")
                                locLbl.textColor = .systemGreen
                                locLbl.toolTip = localeReport.availableLocales.joined(separator: ", ")
                            } else {
                                locLbl.stringValue = L("⚠ 多语言 \(localeReport.availableLocales.count) 种 · \(localeReport.issues.count) 项问题", "⚠ \(localeReport.availableLocales.count) Locales · \(localeReport.issues.count) Issue(s)")
                                locLbl.textColor = .systemOrange
                                let previewIssues = localeReport.issues.prefix(5).map { "[\($0.locale)] \($0.detail)" }.joined(separator: "\n")
                                locLbl.toolTip = previewIssues
                            }
                        }
                }

                // Addon Platform v2：外部 CLI 依赖体检条（仅当 manifest 声明 requires 时显示）
                let reqStatuses = PluginManager.shared.checkRequirements(for: plugin)
                if !reqStatuses.isEmpty {
                    let reqRow = NSStackView()
                    reqRow.orientation = .horizontal
                    reqRow.alignment = .centerY
                    reqRow.spacing = 8
                    reqRow.translatesAutoresizingMaskIntoConstraints = false

                    let missing = reqStatuses.filter { !$0.isAvailable }
                    let statusLbl = NSTextField(labelWithString: "")
                    statusLbl.font = .systemFont(ofSize: 11, weight: .medium)
                    if missing.isEmpty {
                        let names = reqStatuses.map(\.requirement.tool).joined(separator: "、")
                        statusLbl.stringValue = L("✓ 依赖就绪：\(names)", "✓ Dependencies Ready: \(names)")
                        statusLbl.textColor = .systemGreen
                        reqRow.addArrangedSubview(statusLbl)
                    } else {
                        let missingNames = missing.map(\.requirement.tool).joined(separator: "、")
                        statusLbl.stringValue = L("⚠ 缺少依赖：\(missingNames)", "⚠ Missing Dependencies: \(missingNames)")
                        statusLbl.textColor = .systemOrange
                        reqRow.addArrangedSubview(statusLbl)
                        if let brewCmd = PluginManager.brewInstallCommand(for: missing) {
                            let copyBtn = NSButton(title: L("复制安装命令", "Copy Install Command"), target: self, action: #selector(copyAddonBrewCommand(_:)))
                            copyBtn.bezelStyle = .rounded
                            copyBtn.controlSize = .mini
                            copyBtn.toolTip = brewCmd
                            copyBtn.identifier = NSUserInterfaceItemIdentifier(brewCmd)
                            reqRow.addArrangedSubview(copyBtn)
                        }
                    }
                    container.addArrangedSubview(reqRow)
                }

                topRow.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
                addonRows.append(container)
            }
        }

        addCard(
            title: L("已安装的外部 Addon / Mod（共 \(plugins.count) 个）", "Installed External Addons / Mods (\(plugins.count))"),
            subtitle: L("插件目录：\(PluginManager.pluginsDirectory.path)", "Plugins folder: \(PluginManager.pluginsDirectory.path)"),
            rows: addonRows
        )
    }

    private func renderAddonVisionSubTab() {
        let st = VisionAddonBridge.status()
        let cfg = VisionAddonBridge.loadConfig()
        let diskStr = ByteCountFormatter.string(fromByteCount: st.diskUsageBytes, countStyle: .file)
        let protoDesc = st.hasPrototypes ? L("已建立永久视觉记忆", "Permanent visual memory active") : L("尚未建立（首次整理完成后可一键记牢）", "Not yet built (save after your first organization run)")

        // 卡片 1：状态概览与快捷操作
        let openPanelBtn = NSButton(title: L("打开视觉分类面板", "Open Vision Classify Panel"), target: self, action: #selector(openSmartVisualClassifyFromSettings))
        openPanelBtn.contentTintColor = .controlAccentColor
        let importLocalBtn = NSButton(title: L("从本地目录导入…", "Import from Folder…"), target: self, action: #selector(visionImportLocalEngineAction))
        let openDirBtn = NSButton(title: L("打开插件目录", "Open Plugins Folder"), target: self, action: #selector(visionOpenDirectoryAction))
        let uninstallBtn = NSButton(title: L("零残留卸载", "Clean Uninstall"), target: self, action: #selector(visionUninstallAction))
        uninstallBtn.isEnabled = st.isInstalled

        let stateTitle = st.isModelReady
            ? L("离线 GPU 引擎已就绪 · 当前模型：\(st.activeModelDisplayName)", "Offline GPU Engine Ready · Active: \(st.activeModelDisplayName)")
            : (st.isInstalled ? L("插件已安装，但尚未检测到本地模型权重", "Plugin installed, but no local model weights found") : L("尚未安装离线 GPU 视觉分类插件", "Offline GPU Vision Classify plugin not installed"))
        let stateSub = L("占用磁盘：\(diskStr) · 记忆库：\(protoDesc)", "Disk usage: \(diskStr) · Memory: \(protoDesc)")

        addCard(
            title: L("离线 GPU 视觉分类引擎（SigLIP / SigLIP 2）", "Offline GPU Vision Classification Engine (SigLIP / SigLIP 2)"),
            subtitle: VisionAddonBridge.hardwareSummaryDescription(),
            rows: [
                makeActionRow(title: stateTitle, subtitle: stateSub, buttons: [openPanelBtn, importLocalBtn]),
                makeActionRow(title: L("独立目录隔离部署", "Isolated Standalone Deployment"), subtitle: st.addonDirectoryPath, isMonospacedSubtitle: true, buttons: [openDirBtn, uninstallBtn])
            ]
        )

        // 卡片 2：推荐模型与已下载模型切换
        var modelRows: [NSView] = []
        var listedIDs: Set<String> = []
        for preset in VisionModelOption.presets {
            listedIDs.insert(preset.id)
            let isDownloaded = st.downloadedModels.contains(preset.id)
            let isActive = (st.activeModelID == preset.id) && isDownloaded
            let isRecommended = (st.recommendedModelID == preset.id)

            var tags: [String] = [preset.tierBadge]
            if isRecommended { tags.append(L("本机推荐", "Recommended")) }
            if isActive { tags.append(L("当前使用中", "Active")) }
            else if isDownloaded { tags.append(L("已下载", "Downloaded")) }
            else { tags.append(L("未下载", "Not Downloaded")) }

            let title = "\(preset.displayName)  [\(tags.joined(separator: " · "))]"
            let sub = "\(preset.estimatedSizeText) — \(preset.summary)"

            var btns: [NSButton] = []
            if isActive {
                let curBtn = NSButton(title: L("当前生效", "Active"), target: nil, action: nil)
                curBtn.isEnabled = false
                btns.append(curBtn)
            } else if isDownloaded {
                let useBtn = NSButton(title: L("设为当前模型", "Set Active"), target: self, action: #selector(visionSwitchModelAction(_:)))
                useBtn.identifier = NSUserInterfaceItemIdentifier(preset.id)
                useBtn.contentTintColor = .controlAccentColor
                useBtn.isEnabled = !visionIsDownloading
                btns.append(useBtn)
            } else {
                let dlBtn = NSButton(title: L("一键下载", "Download"), target: self, action: #selector(visionDownloadPresetModelAction(_:)))
                dlBtn.identifier = NSUserInterfaceItemIdentifier(preset.id)
                dlBtn.isEnabled = !visionIsDownloading
                btns.append(dlBtn)
            }

            if isDownloaded {
                let delBtn = NSButton(title: L("删除", "Delete"), target: self, action: #selector(visionDeleteModelAction(_:)))
                delBtn.identifier = NSUserInterfaceItemIdentifier(preset.id)
                delBtn.isEnabled = !visionIsDownloading
                btns.append(delBtn)
            }

            modelRows.append(makeActionRow(title: title, subtitle: sub, buttons: btns))
        }

        // 额外列出用户手动下载的非预设自定义模型
        for customID in st.downloadedModels where !listedIDs.contains(customID) {
            let isActive = (st.activeModelID == customID)
            var btns: [NSButton] = []
            if isActive {
                let curBtn = NSButton(title: L("当前生效", "Active"), target: nil, action: nil)
                curBtn.isEnabled = false
                btns.append(curBtn)
            } else {
                let useBtn = NSButton(title: L("设为当前模型", "Set Active"), target: self, action: #selector(visionSwitchModelAction(_:)))
                useBtn.identifier = NSUserInterfaceItemIdentifier(customID)
                useBtn.isEnabled = !visionIsDownloading
                btns.append(useBtn)
            }
            let delBtn = NSButton(title: L("删除", "Delete"), target: self, action: #selector(visionDeleteModelAction(_:)))
            delBtn.identifier = NSUserInterfaceItemIdentifier(customID)
            delBtn.isEnabled = !visionIsDownloading
            btns.append(delBtn)

            modelRows.append(makeActionRow(
                title: L("\(customID)  [自定义模型\(isActive ? " · 当前使用中" : " · 已下载")]", "\(customID)  [Custom\(isActive ? " · Active" : " · Downloaded")]"),
                subtitle: L("已保存在独立插件 models 目录中，离线可用", "Saved inside the isolated plugin models folder for offline use"),
                buttons: btns
            ))
        }

        addCard(
            title: L("模型管理与一键切换（每个模型拥有独立永久记忆库）", "Model Management & Switching (Isolated Memory per Model)"),
            subtitle: L("切换不同模型不会互相覆盖 prototypes 记忆文件；随时可按需下载或删除闲置权重释放空间。", "Switching models preserves separate prototype memories; delete unused weights anytime."),
            rows: modelRows
        )

        // 卡片 3：在线下载加速与自定义 HuggingFace 模型
        let useMirror = !cfg.hfMirrorEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let customField = NSTextField(string: "")
        customField.placeholderString = L("例如 google/siglip2-large-patch16-384", "e.g. google/siglip2-large-patch16-384")
        customField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        customField.widthAnchor.constraint(equalToConstant: 245).isActive = true
        visionCustomModelField = customField

        let customDownloadBtn = NSButton(title: L("下载并切换", "Download & Switch"), target: self, action: #selector(visionDownloadCustomModelAction))
        customDownloadBtn.bezelStyle = .rounded
        customDownloadBtn.controlSize = .small
        customDownloadBtn.isEnabled = !visionIsDownloading

        let cancelBtn = NSButton(title: L("取消下载", "Cancel Download"), target: self, action: #selector(visionCancelDownloadAction))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.controlSize = .small
        cancelBtn.isEnabled = visionIsDownloading
        visionCancelBtn = cancelBtn

        let customRow = NSStackView(views: [customField, customDownloadBtn, cancelBtn])
        customRow.orientation = .horizontal
        customRow.spacing = 6

        let statusLbl = NSTextField(wrappingLabelWithString: visionStatusMessage)
        statusLbl.font = .systemFont(ofSize: 11.5)
        statusLbl.textColor = visionStatusColor
        visionStatusLabel = statusLbl

        addCard(
            title: L("在线下载选项与自定义模型", "Download Options & Custom Model"),
            rows: [
                makeSwitchRow(
                    title: L("下载时使用国内加速镜像（hf-mirror.com）", "Use HuggingFace Mirror (hf-mirror.com)"),
                    subtitle: L("网络直连较慢或超时可开启此项，仅影响下载模型权重", "Enable if direct HuggingFace downloads are slow or timing out"),
                    isOn: useMirror,
                    action: #selector(visionToggleHFMirror(_:))
                ),
                makeControlRow(
                    title: L("自定义 HuggingFace 模型 ID", "Custom HuggingFace Model ID"),
                    subtitle: L("支持任意兼容 SigLIP / SigLIP 2 的 HuggingFace 仓库路径", "Any SigLIP / SigLIP 2 compatible HuggingFace repository ID"),
                    control: customRow
                ),
                statusLbl
            ]
        )
    }

    private func renderAddonAISubTab() {
        aiConfig = AIAgentConfig.load()

        let aiAddonInstalled = PluginManager.shared.plugin(id: PrismBuiltInAIAddonInstaller.addonID, includeDisabled: true) != nil
        let openAIBtn = NSButton(title: L("打开 AI 助手 (⇧⌘A)", "Open AI Assistant (⇧⌘A)"), target: self, action: #selector(openAIAssistantFromSettings))
        openAIBtn.bezelStyle = .rounded
        openAIBtn.contentTintColor = .controlAccentColor
        let testAIBtn = NSButton(title: L("测试连接 & 工具", "Test Connection & Tools"), target: self, action: #selector(aiTestConnectionAndToolsAction))
        testAIBtn.bezelStyle = .rounded
        testAIBtn.isEnabled = aiConfig.hardKillSwitchEnabled
        if !aiConfig.hardKillSwitchEnabled {
            testAIBtn.toolTip = L("请先开启上方「AI 联网总开关」", "Enable the AI Network Switch above first")
        }
        aiTestConnBtn = testAIBtn
        let installAIBtn = NSButton(title: aiAddonInstalled ? L("重装/更新 Addon", "Reinstall / Update Addon") : L("一键安装 AI Addon", "Install AI Addon"), target: self, action: #selector(installBuiltInAIAddonAction))
        installAIBtn.bezelStyle = .rounded
        let saveAIBtn = NSButton(title: L("保存配置", "Save Config"), target: self, action: #selector(saveAIConfigAction))
        saveAIBtn.bezelStyle = .rounded

        // 多套命名配置方案切换与管理栏
        let profilePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        profilePopup.widthAnchor.constraint(equalToConstant: 196).isActive = true
        profilePopup.target = self
        profilePopup.action = #selector(aiProfileSelected(_:))
        if aiConfig.activeProfileID == nil {
            let curItem = NSMenuItem(title: L("当前未命名配置", "Unsaved Profile"), action: nil, keyEquivalent: "")
            curItem.representedObject = nil
            profilePopup.menu?.addItem(curItem)
        }
        for p in aiConfig.savedProfiles {
            let item = NSMenuItem(title: "\(p.name)（\(p.model)）", action: nil, keyEquivalent: "")
            item.representedObject = p.id.uuidString
            profilePopup.menu?.addItem(item)
        }
        if let activeID = aiConfig.activeProfileID?.uuidString,
           let matchIdx = profilePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == activeID }) {
            profilePopup.selectItem(at: matchIdx)
        } else {
            profilePopup.selectItem(at: 0)
        }
        aiProfilePopup = profilePopup

        let saveAsProfileBtn = NSButton(title: L("另存为…", "Save As…"), target: self, action: #selector(aiSaveAsNewProfileAction))
        saveAsProfileBtn.bezelStyle = .rounded
        saveAsProfileBtn.controlSize = .small
        let renameProfileBtn = NSButton(title: L("重命名", "Rename"), target: self, action: #selector(aiRenameActiveProfileAction))
        renameProfileBtn.bezelStyle = .rounded
        renameProfileBtn.controlSize = .small
        renameProfileBtn.isEnabled = (aiConfig.activeProfileID != nil)
        let deleteProfileBtn = NSButton(title: L("删除", "Delete"), target: self, action: #selector(aiDeleteActiveProfileAction))
        deleteProfileBtn.bezelStyle = .rounded
        deleteProfileBtn.controlSize = .small
        deleteProfileBtn.isEnabled = (aiConfig.activeProfileID != nil)

        let profileRowControls = NSStackView(views: [profilePopup, saveAsProfileBtn, renameProfileBtn, deleteProfileBtn])
        profileRowControls.orientation = .horizontal
        profileRowControls.spacing = 6

        let presetPopup = makePopup(
            items: AIProviderPreset.allCases.map(\.displayName),
            selectedTitle: aiConfig.provider.displayName,
            action: #selector(aiProviderPresetChanged(_:))
        )

        let baseURLField = NSTextField(string: aiConfig.baseURL)
        baseURLField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        baseURLField.widthAnchor.constraint(equalToConstant: 290).isActive = true
        aiBaseURLField = baseURLField

        let modelCombo = NSComboBox()
        modelCombo.isEditable = true
        modelCombo.completes = true
        modelCombo.numberOfVisibleItems = 12
        modelCombo.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        modelCombo.widthAnchor.constraint(equalToConstant: 204).isActive = true
        var comboSeed: [String] = []
        for candidate in [aiConfig.model, aiConfig.provider.defaultModel] + aiConfig.cachedModels {
            let t = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty && !comboSeed.contains(t) { comboSeed.append(t) }
        }
        modelCombo.addItems(withObjectValues: comboSeed)
        modelCombo.stringValue = aiConfig.model
        aiModelComboBox = modelCombo

        let fetchModelsBtn = NSButton(title: L("拉取模型", "Fetch Models"), target: self, action: #selector(aiFetchModelsAction))
        fetchModelsBtn.bezelStyle = .rounded
        fetchModelsBtn.controlSize = .small
        fetchModelsBtn.isEnabled = aiConfig.hardKillSwitchEnabled
        if !aiConfig.hardKillSwitchEnabled {
            fetchModelsBtn.toolTip = L("请先开启上方「AI 联网总开关」", "Enable the AI Network Switch above first")
        }
        aiFetchModelsBtn = fetchModelsBtn

        let modelRowControls = NSStackView(views: [modelCombo, fetchModelsBtn])
        modelRowControls.orientation = .horizontal
        modelRowControls.spacing = 6

        let apiKeyField = NSSecureTextField(string: aiConfig.apiKey)
        apiKeyField.placeholderString = aiConfig.provider.isLocalOnly ? L("本地模型可留空", "Optional for local models") : "sk-..."
        apiKeyField.widthAnchor.constraint(equalToConstant: 290).isActive = true
        aiAPIKeyField = apiKeyField

        let rpmField = NSTextField(string: "\(aiConfig.maxRequestsPerMinute)")
        rpmField.alignment = .right
        rpmField.isEnabled = aiConfig.rateLimitEnabled
        rpmField.widthAnchor.constraint(equalToConstant: 56).isActive = true
        aiRPMField = rpmField

        let cooldownField = NSTextField(string: "\(Int(aiConfig.minToolCallIntervalSeconds))")
        cooldownField.alignment = .right
        cooldownField.isEnabled = aiConfig.rateLimitEnabled
        cooldownField.widthAnchor.constraint(equalToConstant: 56).isActive = true
        aiCooldownField = cooldownField

        let maxToolsField = NSTextField(string: "\(aiConfig.maxToolCallsPerTurn)")
        maxToolsField.alignment = .right
        maxToolsField.widthAnchor.constraint(equalToConstant: 56).isActive = true
        aiMaxToolsField = maxToolsField

        let rateRowControls = NSStackView(views: [
            NSTextField(labelWithString: L("每分钟上限:", "Max RPM:")), rpmField,
            NSTextField(labelWithString: L("最小冷却(秒):", "Min Cooldown (s):")), cooldownField,
            NSTextField(labelWithString: L("单轮工具上限:", "Max Tools/Turn:")), maxToolsField
        ])
        rateRowControls.orientation = .horizontal
        rateRowControls.spacing = 6

        let statusLbl = NSTextField(wrappingLabelWithString: aiStatusMessage)
        statusLbl.font = .systemFont(ofSize: 11.5)
        statusLbl.textColor = aiStatusColor
        aiStatusLabel = statusLbl

        let modePopup = makePopup(
            items: AIAgentMode.allCases.map(\.displayName),
            selectedTitle: aiConfig.mode.displayName,
            action: #selector(aiModeChanged(_:))
        )

        addCard(
            title: L("AI 助手 · 联网总开关、多配置方案与加密存储", "AI Assistant · Network Switch, Profiles & Encrypted Storage"),
            subtitle: L("关闭联网总开关时彻底阻断全部外部 AI 网络请求（0 后台请求、0 隐私外传）；支持保存多套命名配置一键切换，全部 API Key、配置方案与 AI 对话历史均由本机加密保险库本地保存，绝不存明文。", "When off, all external AI network traffic is blocked (0 background requests). API keys, profiles, and chat history are encrypted locally at rest and never stored in plaintext."),
            rows: [
                makeSwitchRow(
                    title: L("AI 联网总开关（默认关闭）", "AI Network Switch (Off by Default)"),
                    subtitle: aiConfig.hardKillSwitchEnabled ? L("已开启联网：允许 AI 助手发起模型请求与工具调用", "Online: AI Assistant may send model & tool requests") : L("已完全离线：100% 禁止所有外部 AI 网络通信", "Offline: 100% of external AI network traffic is blocked"),
                    isOn: aiConfig.hardKillSwitchEnabled,
                    action: #selector(aiToggleHardKillSwitch(_:))
                ),
                makeActionRow(
                    title: L("Prism AI Agent Addon（内置 5 套 Skill + 24 项工具 + 支持原地写新 Addon）", "Prism AI Agent Addon (5 Skills + 24 Tools + In-Place Addon Builder)"),
                    subtitle: aiAddonInstalled ? L("已安装于 Container/Plugins（可在「总览与安装」独立控制其权限等级）", "Installed in Container/Plugins (manage permissions in Overview & Install)") : L("尚未安装，点击右侧一键写入 Container/Plugins", "Not installed; click to install into Container/Plugins"),
                    buttons: [openAIBtn, testAIBtn, installAIBtn, saveAIBtn]
                ),
                makeControlRow(
                    title: L("已保存配置方案 (Profiles)", "Saved Profiles"),
                    subtitle: L("可保存多套不同服务商/模型配置并命名（如 Gemini / GPT / DeepSeek / 本地 Ollama），在 AI 助手顶部也可直接切换", "Save multiple named provider/model presets (Gemini, GPT, DeepSeek, local Ollama) and switch directly from AI Assistant"),
                    control: profileRowControls
                ),
                makeControlRow(
                    title: L("默认运行模式（极简省流 / 全力模式）", "Default Mode (Lite / Full Power)"),
                    subtitle: L("极简省流默认预选 9 项高频核心工具（下方可自由勾选增减），默认不注入 Skill（随时输入 @ 按需点名并自动解锁该 Skill 依赖工具）", "Lite mode pre-selects 9 core tools (customizable below) with on-demand @skill loading"),
                    control: modePopup
                ),
                makeControlRow(title: L("API 服务商预设", "API Provider Preset"), subtitle: L("支持 OpenAI / OpenRouter / Gemini / DeepSeek / Ollama / LM Studio 及自定义兼容端点", "Supports OpenAI, OpenRouter, Gemini, DeepSeek, Ollama, LM Studio & custom endpoints"), control: presetPopup),
                makeControlRow(title: "API Base URL", control: baseURLField),
                makeControlRow(title: L("模型名称 (Model)", "Model Name"), subtitle: L("支持点击右侧「拉取模型」自动获取并从下拉框挑选，也可直接手动输入", "Click Fetch Models to populate the dropdown, or type any model ID directly"), control: modelRowControls),
                makeControlRow(
                    title: L("API Key（本机加密保存）", "API Key (Encrypted Locally)"),
                    subtitle: L("API Key、多配置方案与全部 AI 对话历史均由本机加密保险库保护，绝不存明文、绝不上传云端", "API keys, profiles, and chat logs are encrypted locally at rest—never stored in plaintext or uploaded"),
                    control: apiKeyField
                ),
                makeSwitchRow(
                    title: L("启用防封限频与冷却保护（默认关闭）", "Enable Rate Limit & Cooldown Guard (Off by Default)"),
                    subtitle: L("开启后按下方每分钟上限与最小冷却自动排队；一般商用/自建 API 保持关闭即可。429 自动退避与单轮步数上限始终生效", "Queues requests by RPM and cooldown when enabled; 429 backoff and max-steps always remain active"),
                    isOn: aiConfig.rateLimitEnabled,
                    action: #selector(aiToggleRateLimitEnabled(_:))
                ),
                makeControlRow(
                    title: L("限频与单轮步数参数", "Rate Limit & Step Parameters"),
                    subtitle: L("仅开启上方防封开关时执行每分钟上限与冷却等待；单轮工具上限防止意外死循环", "RPM/cooldown apply when guard is on; max tools/turn prevents runaway loops"),
                    control: rateRowControls
                ),
                makeSwitchRow(
                    title: L("显示开发者 Token 与缓存诊断（默认隐藏）", "Show Developer Token & Cache Diagnostics"),
                    subtitle: L("仅在下方展开当前固定前缀（系统提示词 / 工具 Schema / Skill）的字符与 Token 拆解，绝不干扰日常聊天界面", "Expand static prefix token breakdown below without cluttering everyday chat"),
                    isOn: aiConfig.showDeveloperTokenDiagnostics,
                    action: #selector(aiToggleDeveloperDiagnostics(_:))
                ),
                statusLbl
            ]
        )

        // 极简模式可自定义工具选择卡片（保留 9 项默认勾选，按分类自由增减）
        let selectedLiteSet = Set(aiConfig.liteModeTools)
        let resetLiteBtn = NSButton(title: L("恢复默认 (9 项)", "Reset Default (9)"), target: self, action: #selector(aiResetLiteToolsToDefault))
        resetLiteBtn.bezelStyle = .rounded
        resetLiteBtn.controlSize = .small
        let selectAllLiteBtn = NSButton(title: L("全选 (24 项)", "Select All (24)"), target: self, action: #selector(aiSelectAllLiteTools))
        selectAllLiteBtn.bezelStyle = .rounded
        selectAllLiteBtn.controlSize = .small

        var liteToolRows: [NSView] = [
            makeActionRow(
                title: L("当前已预选 \(selectedLiteSet.count) / \(AIAgentOrchestrator.allToolCatalog.count) 项工具", "Pre-selected \(selectedLiteSet.count) / \(AIAgentOrchestrator.allToolCatalog.count) tools"),
                subtitle: L("即使未勾选某工具，在聊天中输入 @skill 点名（如 @vision_organizer、@addon_builder）时也会在该轮自动临时解锁其所需工具。", "Typing @skill (e.g. @vision_organizer, @addon_builder) temporarily unlocks its required tools for that turn."),
                buttons: [resetLiteBtn, selectAllLiteBtn]
            )
        ]
        var orderedCategories: [String] = []
        for meta in AIAgentOrchestrator.allToolCatalog where !orderedCategories.contains(meta.category) {
            orderedCategories.append(meta.category)
        }
        for cat in orderedCategories {
            let catHeader = NSTextField(labelWithString: cat)
            catHeader.font = .systemFont(ofSize: 12, weight: .semibold)
            catHeader.textColor = .secondaryLabelColor
            liteToolRows.append(catHeader)

            let items = AIAgentOrchestrator.allToolCatalog.filter { $0.category == cat }
            var idx = 0
            while idx < items.count {
                let rowStack = NSStackView()
                rowStack.orientation = .horizontal
                rowStack.distribution = .fillEqually
                rowStack.spacing = 12
                for col in 0..<2 {
                    if idx + col < items.count {
                        let meta = items[idx + col]
                        let cb = NSButton(checkboxWithTitle: "\(meta.label) (\(meta.name))", target: self, action: #selector(aiToggleLiteTool(_:)))
                        cb.identifier = NSUserInterfaceItemIdentifier(meta.name)
                        cb.state = selectedLiteSet.contains(meta.name) ? .on : .off
                        cb.font = .systemFont(ofSize: 12)
                        cb.toolTip = "\(meta.category) · \(meta.label) (\(meta.name))"
                        rowStack.addArrangedSubview(cb)
                    } else {
                        let spacer = NSView()
                        rowStack.addArrangedSubview(spacer)
                    }
                }
                liteToolRows.append(rowStack)
                idx += 2
            }
        }
        addCard(
            title: L("极简模式预选工具（按需勾选，平衡省 Token 与顺手度）", "Lite Mode Pre-Selected Tools"),
            subtitle: L("每多勾选 1 个工具仅增加约 25~45 tokens 固定前缀（且在多轮对话中可命中云端 Prompt Cache 折价）。", "Each extra tool adds ~25–45 static prefix tokens (eligible for prompt cache discounts)."),
            rows: liteToolRows
        )

        if aiConfig.showDeveloperTokenDiagnostics {
            let policy = PluginManager.shared.permissionPolicy(for: PrismBuiltInAIAddonInstaller.addonID)
            // 读取用户真实配置的 enabledSkills 与 liteModeTools，而非硬编码内置 Skill
            let configuredSkills = aiConfig.enabledSkills
            let sampleDir = FileManager.default.homeDirectoryForCurrentUser
            var curCfg = aiConfig
            let curBreakdown = AIAgentOrchestrator.estimateContextBreakdown(
                config: curCfg,
                enabledSkillIDs: configuredSkills,
                policy: policy,
                currentDirectory: sampleDir
            )
            let otherMode: AIAgentMode = (aiConfig.mode == .lite) ? .full : .lite
            curCfg.mode = otherMode
            let otherBreakdown = AIAgentOrchestrator.estimateContextBreakdown(
                config: curCfg,
                enabledSkillIDs: configuredSkills,
                policy: policy,
                currentDirectory: sampleDir
            )
            let curTotalChars = curBreakdown.systemPromptChars + curBreakdown.skillsChars + curBreakdown.toolsSchemaChars
            let otherTotalChars = otherBreakdown.systemPromptChars + otherBreakdown.skillsChars + otherBreakdown.toolsSchemaChars
            let savedTokens = max(0, max(curBreakdown.staticPrefixTokens, otherBreakdown.staticPrefixTokens) - min(curBreakdown.staticPrefixTokens, otherBreakdown.staticPrefixTokens))
            let historyPolicyText = curBreakdown.historyTokenCap.map { L("上限 \($0) tok", "Cap \($0) tok") } ?? L("不自动截断（手动压缩）", "No Auto-Truncate (Manual Compact)")
            let diagSummary = L(
                """
                当前模式：\(aiConfig.mode.displayName)
                • 系统提示词：\(curBreakdown.systemPromptChars) 字符（≈ \(curBreakdown.systemPromptTokens) tok）
                • 工具定义 Schema（\(curBreakdown.toolCount) 个工具，永久精简）：\(curBreakdown.toolsSchemaChars) 字符（≈ \(curBreakdown.toolsSchemaTokens) tok）
                • 默认注入 Skill（\(curBreakdown.activeSkillIDs.count) 套）：\(curBreakdown.skillsChars) 字符（≈ \(curBreakdown.skillsTokens) tok）
                • 固定前缀合计：\(curTotalChars) 字符（≈ \(curBreakdown.staticPrefixTokens) tok）· 历史策略：\(historyPolicyText) · 工具返回上限 \(curBreakdown.toolOutputCharCap) 字符

                对比「\(otherMode.displayName)」：\(otherBreakdown.toolCount) 工具 / \(otherBreakdown.activeSkillIDs.count) Skill · 合计 \(otherTotalChars) 字符（≈ \(otherBreakdown.staticPrefixTokens) tok），差额 ≈ \(savedTokens) tok/轮。

                Prompt Cache 缓存命中机制：
                • 请求体已启用确定性键排序 (.sortedKeys) 且固定前缀顺序锁定（System + Tools + Skills）；@skill 按需注入前置到当轮 user 消息，不破坏 System 缓存前缀。
                • 兼容解析 OpenAI / DeepSeek / Anthropic / Gemini（含 camelCase）缓存计数与折价估算；命中时自动显示「⚡ 缓存命中 XX%」。
                """,
                """
                Current Mode: \(aiConfig.mode.displayName)
                • System Prompt: \(curBreakdown.systemPromptChars) chars (≈ \(curBreakdown.systemPromptTokens) tok)
                • Tool Schema (\(curBreakdown.toolCount) tools, compact): \(curBreakdown.toolsSchemaChars) chars (≈ \(curBreakdown.toolsSchemaTokens) tok)
                • Default Injected Skills (\(curBreakdown.activeSkillIDs.count)): \(curBreakdown.skillsChars) chars (≈ \(curBreakdown.skillsTokens) tok)
                • Static Prefix Total: \(curTotalChars) chars (≈ \(curBreakdown.staticPrefixTokens) tok) · History: \(historyPolicyText) · Tool Output Cap: \(curBreakdown.toolOutputCharCap) chars

                Compared to \(otherMode.displayName): \(otherBreakdown.toolCount) tools / \(otherBreakdown.activeSkillIDs.count) skills · \(otherTotalChars) chars (≈ \(otherBreakdown.staticPrefixTokens) tok), delta ≈ \(savedTokens) tok/turn.

                Prompt Cache Mechanics:
                • Deterministic key sorting (.sortedKeys) with locked static prefix order (System + Tools + Skills); @skill snippets prepend to the current user turn without invalidating the system cache prefix.
                • Parses OpenAI / DeepSeek / Anthropic / Gemini (including camelCase) cache hit counters & cost discounts; shows "⚡ Cache Hit XX%" when matched.
                """
            )
            let diagLbl = NSTextField(wrappingLabelWithString: diagSummary)
            diagLbl.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            diagLbl.textColor = .secondaryLabelColor
            diagLbl.isSelectable = true

            addCard(
                title: L("开发者上下文与 Token 占用诊断（只读）", "Developer Context & Token Diagnostics (Read-Only)"),
                subtitle: L("实时根据当前权限等级（\(policy.level.displayName)）、已勾选极简工具与已启用 Skill 计算，不含任何敏感凭据。", "Computed live from permission level (\(policy.level.displayName)), selected Lite tools & active Skills. Contains no credentials."),
                rows: [diagLbl]
            )
        }
    }

    private func renderAddonBuiltInAndDevSubTab() {
        // 卡片 1：冷启动内置扩展模块（iOS / Android 移动设备管理）
        let openIOSBtn = NSButton(title: L("打开 iOS 照片/共享", "Open iOS Photos / Sharing"), target: self, action: #selector(openIOSDeviceManagerFromSettings))
        let openAndroidBtn = NSButton(title: L("打开 Android ADB/MTP", "Open Android ADB / MTP"), target: self, action: #selector(openAndroidDeviceManagerFromSettings))
        let iosRunningText = IOSDeviceService.shared.isRunning ? L("设备窗口运行中", "Window Running") : L("未启动（0 MB 内存 · 0% CPU）", "Not Running (0 MB RAM · 0% CPU)")
        let androidTools = AndroidDeviceService.checkTools()
        let androidSummary = L("ADB: \(androidTools.adbPath != nil ? "就绪" : "未安装") · MTP: \(androidTools.hasMTP ? "就绪" : "未安装")（平时 0 驻留）", "ADB: \(androidTools.adbPath != nil ? "Ready" : "Not Installed") · MTP: \(androidTools.hasMTP ? "Ready" : "Not Installed") (0 idle footprint)")

        addCard(
            title: L("内置冷启动扩展模块（按需加载）", "Built-In On-Demand Modules (Zero Idle Footprint)"),
            subtitle: L("未打开设备管理窗口时不启动任何后台守护进程、不轮询 USB、不占运行内存；关闭窗口立即销毁监听会话。", "No background daemons, USB polling, or memory usage until opened; sessions tear down immediately on close."),
            rows: [
                makeActionRow(
                    title: L("iOS 原画质照片 / Live Photo 导出与 App 文件共享", "iOS Original Photos / Live Photo Export & App Sharing"),
                    subtitle: L("基于系统原生设备传输通道，支持自定义年月日时间命名模板与静图+MOV 配对导出 · 状态：\(iosRunningText)", "Native macOS device transfer with custom date templates & Still+MOV pairing · Status: \(iosRunningText)"),
                    buttons: [openIOSBtn]
                ),
                makeActionRow(
                    title: L("Android 移动设备传输（ADB + MTP 双模式）", "Android Device Transfer (ADB + MTP)"),
                    subtitle: androidSummary,
                    buttons: [openAndroidBtn]
                )
            ]
        )

        // 卡片 2：AI Agent 扩展开发 Skill（可下载 / 导出文件夹 / 复制）
        let saveSkillBtn = NSButton(title: L("下载 SKILL.md…", "Download SKILL.md…"), target: self, action: #selector(downloadAddonSkillMarkdown))
        saveSkillBtn.bezelStyle = .rounded
        saveSkillBtn.contentTintColor = .controlAccentColor
        let exportSkillFolderBtn = NSButton(title: L("导出 Skill 文件夹…", "Export Skill Folder…"), target: self, action: #selector(exportAddonSkillFolder))
        let copySkillBtn = NSButton(title: L("复制全文", "Copy Full Text"), target: self, action: #selector(copyAddonSkillToClipboard))

        addCard(
            title: L("AI Agent 扩展开发 Skill（\(PrismAddonSkillGenerator.skillFolderName)）", "AI Agent Addon Developer Skill (\(PrismAddonSkillGenerator.skillFolderName))"),
            subtitle: L("把下载的 SKILL.md 或完整 Skill 文件夹直接交给任何外部 AI 编程助手，即可按标准协议为你生成即装即用的 Prism Addon / Mod。", "Give SKILL.md or the Skill folder to any external AI coding assistants to build ready-to-install Prism Addons."),
            rows: [
                makeActionRow(
                    title: "Prism Addon Developer Skill",
                    subtitle: L("内含 manifest.json 完整 Schema、JSON-stdio 协议、移动入库目录结构与 .prismaddon 打包规范", "Includes manifest.json schema, JSON-stdio & openPanel bridge, i18n rules & .prismaddon packaging"),
                    buttons: [saveSkillBtn, exportSkillFolderBtn, copySkillBtn]
                )
            ]
        )
    }

    // MARK: - 11. 关于 Prism
    private func renderAbout() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ThemeConfig.appVersion
        let build = info?["CFBundleVersion"] as? String ?? "1"
        let bundleID = Bundle.main.bundleIdentifier ?? "com.nickel9740.prism"

        // 顶部品牌与版本卡片
        let hero = NSView()
        hero.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let nameLbl = NSTextField(labelWithString: "Prism")
        nameLbl.font = .systemFont(ofSize: 22, weight: .bold)
        nameLbl.textColor = .labelColor
        nameLbl.translatesAutoresizingMaskIntoConstraints = false

        let verPill = NSTextField(labelWithString: " v\(version) (Build \(build)) ")
        verPill.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        verPill.textColor = .controlAccentColor
        verPill.wantsLayer = true
        verPill.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.13).cgColor
        verPill.layer?.cornerRadius = 5
        verPill.translatesAutoresizingMaskIntoConstraints = false

        let taglineLbl = NSTextField(labelWithString: L("原生 Swift 6 / AppKit 高性能 macOS 文件管理器 · Metal GPU 硬件加速", "Native Swift 6 / AppKit High-Performance macOS File Manager · Metal GPU Accelerated"))
        taglineLbl.font = .systemFont(ofSize: 12.5)
        taglineLbl.textColor = .secondaryLabelColor
        taglineLbl.lineBreakMode = .byTruncatingTail
        taglineLbl.translatesAutoresizingMaskIntoConstraints = false

        let devLineLbl = NSTextField(labelWithString: L("开发者：NickeL9740（nickel9740@gmail.com）", "Developer: NickeL9740 (nickel9740@gmail.com)"))
        devLineLbl.font = .systemFont(ofSize: 12, weight: .medium)
        devLineLbl.textColor = .labelColor
        devLineLbl.translatesAutoresizingMaskIntoConstraints = false

        hero.addSubview(iconView)
        hero.addSubview(nameLbl)
        hero.addSubview(verPill)
        hero.addSubview(taglineLbl)
        hero.addSubview(devLineLbl)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: hero.leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: hero.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 64),
            iconView.heightAnchor.constraint(equalToConstant: 64),

            nameLbl.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 16),
            nameLbl.topAnchor.constraint(equalTo: hero.topAnchor, constant: 2),

            verPill.leadingAnchor.constraint(equalTo: nameLbl.trailingAnchor, constant: 8),
            verPill.centerYAnchor.constraint(equalTo: nameLbl.centerYAnchor),

            taglineLbl.leadingAnchor.constraint(equalTo: nameLbl.leadingAnchor),
            taglineLbl.topAnchor.constraint(equalTo: nameLbl.bottomAnchor, constant: 4),
            taglineLbl.trailingAnchor.constraint(lessThanOrEqualTo: hero.trailingAnchor),

            devLineLbl.leadingAnchor.constraint(equalTo: nameLbl.leadingAnchor),
            devLineLbl.topAnchor.constraint(equalTo: taglineLbl.bottomAnchor, constant: 4),
            devLineLbl.bottomAnchor.constraint(equalTo: hero.bottomAnchor, constant: -2),
            devLineLbl.trailingAnchor.constraint(lessThanOrEqualTo: hero.trailingAnchor),
            hero.heightAnchor.constraint(greaterThanOrEqualToConstant: 70)
        ])
        addCard(title: L("应用概览", "App Overview"), rows: [hero])

        // 开发者与联系信息卡片
        let copyEmailBtn = NSButton(title: L("复制邮箱", "Copy Email"), target: self, action: #selector(copyDeveloperEmail))
        let sendEmailBtn = NSButton(title: L("发送邮件", "Send Email"), target: self, action: #selector(emailDeveloper))
        let checkUpdateBtn = NSButton(title: L("检查更新…", "Check for Updates…"), target: self, action: #selector(openReleasesPage))
        let openRepoBtn = NSButton(title: L("GitHub 仓库", "GitHub Repository"), target: self, action: #selector(openGitHubRepoPage))
        let sponsorBtn = NSButton(title: L("爱发电赞助", "Sponsor on Afdian"), target: self, action: #selector(openAfdianSponsorPage))
        let devValue = NSTextField(labelWithString: "NickeL9740")
        devValue.font = .systemFont(ofSize: 13, weight: .semibold)
        devValue.textColor = .labelColor
        let bundleValue = NSTextField(labelWithString: bundleID)
        bundleValue.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        bundleValue.textColor = .secondaryLabelColor
        let copyRightValue = NSTextField(labelWithString: "Copyright © 2026 NickeL9740")
        copyRightValue.font = .systemFont(ofSize: 12)
        copyRightValue.textColor = .secondaryLabelColor
        let licenseValue = NSTextField(labelWithString: "GPL-3.0-only")
        licenseValue.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        licenseValue.textColor = .secondaryLabelColor

        addCard(title: L("开发者与开源支持", "Developer & Open-Source Support"), rows: [
            makeControlRow(title: L("开发者", "Developer"), subtitle: L("独立设计与持续维护", "Independent Design & Maintenance"), control: devValue),
            makeActionRow(title: L("版本更新与源码", "Updates & Source"), subtitle: "github.com/NickeL9740/PrismFileExplorer", isMonospacedSubtitle: true, buttons: [checkUpdateBtn, openRepoBtn]),
            makeActionRow(title: L("赞助支持", "Sponsor Prism"), subtitle: L("通过爱发电赞助（支持微信/支付宝），优先用于 Apple Developer 公证年费（$99/年）与长期维护", "Support via Afdian (WeChat Pay / Alipay) — funds go first toward Apple Developer Notarization ($99/yr) & maintenance"), buttons: [sponsorBtn]),
            makeActionRow(title: L("商业授权与联系邮箱", "Commercial Licensing & Contact"), subtitle: "nickel9740@gmail.com", isMonospacedSubtitle: true, buttons: [copyEmailBtn, sendEmailBtn]),
            makeControlRow(title: "Bundle Identifier", control: bundleValue),
            makeControlRow(title: L("许可协议", "License"), subtitle: L("GNU 通用公共许可证 v3.0（商业授权请联系 nickel9740@gmail.com）", "GNU General Public License v3.0 (Commercial licensing: nickel9740@gmail.com)"), control: licenseValue),
            makeControlRow(title: L("版权声明", "Copyright"), control: copyRightValue)
        ])

        // 技术栈与运行环境卡片
        let gpuDesc = PerformanceEngine.shared.isMetalAvailable
            ? PerformanceEngine.shared.gpuDeviceName
            : L("未检测到可用 Metal GPU（使用 CPU 路径）", "No Metal GPU detected (CPU fallback)")
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let copyDiagBtn = NSButton(title: L("复制诊断信息", "Copy Diagnostics"), target: self, action: #selector(copyDiagnosticsInfo))
        let openCfgBtn = NSButton(title: L("打开配置目录", "Open Config Folder"), target: self, action: #selector(openConfigContainer))

        let stackValue = NSTextField(labelWithString: "Swift 6 · AppKit · Metal · SQLite WAL")
        stackValue.font = .systemFont(ofSize: 12, weight: .medium)
        stackValue.textColor = .secondaryLabelColor

        addCard(title: L("技术架构与运行环境", "Architecture & Runtime"), rows: [
            makeControlRow(title: L("核心引擎", "Core Engine"), subtitle: L("零 WebView 原生架构，严格内存预算控制", "Zero-WebView native AppKit core with strict memory budget"), control: stackValue),
            makeControlRow(title: L("图形加速设备", "Graphics Accelerator"), subtitle: gpuDesc, control: NSTextField(labelWithString: PerformanceEngine.shared.isMetalAvailable ? L("Metal 已就绪", "Metal Ready") : "CPU")),
            makeActionRow(title: L("系统版本与本地配置", "macOS Version & Local Config"), subtitle: "macOS \(osVersion)", buttons: [copyDiagBtn, openCfgBtn])
        ])
    }

    // MARK: - Modern Card & Row Builders
    private func addFullWidth(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        detailStack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: detailStack.widthAnchor, constant: -(detailStack.edgeInsets.left + detailStack.edgeInsets.right)).isActive = true
    }

    private func addCard(title: String, subtitle: String? = nil, rows: [NSView]) {
        let wrapper = NSStackView()
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = 6
        wrapper.translatesAutoresizingMaskIntoConstraints = false

        let headerLbl = NSTextField(labelWithString: title)
        headerLbl.font = .systemFont(ofSize: 12.5, weight: .semibold)
        headerLbl.textColor = .secondaryLabelColor
        wrapper.addArrangedSubview(headerLbl)

        let card = SettingsCardView()
        card.translatesAutoresizingMaskIntoConstraints = false

        let innerStack = NSStackView()
        innerStack.orientation = .vertical
        innerStack.alignment = .leading
        innerStack.spacing = 0
        innerStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(innerStack)

        NSLayoutConstraint.activate([
            innerStack.topAnchor.constraint(equalTo: card.topAnchor),
            innerStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            innerStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            innerStack.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        ])

        let currentCatMatches = isSearchMode
            ? searchResults.map(\.entry).filter { $0.categoryIndex == selectedCategory.rawValue }
            : []

        for (index, rowView) in rows.enumerated() {
            let isExactFocus = focusedSearchEntry.map { rowMatchesEntry(rowView, entry: $0) } ?? false
            let isSecondaryMatch = !isExactFocus && isSearchMode && (
                rowMatchesSearch(rowView)
                || currentCatMatches.contains(where: { rowMatchesEntry(rowView, entry: $0) })
            )

            let rowContainer: NSView
            if isExactFocus {
                rowContainer = SettingsSearchHighlightRowView(isFocused: true)
                if focusedRowContainer == nil {
                    focusedRowContainer = rowContainer
                }
            } else if isSecondaryMatch {
                rowContainer = SettingsSearchHighlightRowView(isFocused: false)
            } else {
                rowContainer = NSView()
            }
            rowContainer.translatesAutoresizingMaskIntoConstraints = false
            rowView.translatesAutoresizingMaskIntoConstraints = false

            rowContainer.addSubview(rowView)
            NSLayoutConstraint.activate([
                rowView.topAnchor.constraint(equalTo: rowContainer.topAnchor, constant: 10),
                rowView.bottomAnchor.constraint(equalTo: rowContainer.bottomAnchor, constant: -10),
                rowView.leadingAnchor.constraint(equalTo: rowContainer.leadingAnchor, constant: 14),
                rowView.trailingAnchor.constraint(equalTo: rowContainer.trailingAnchor, constant: -14)
            ])

            innerStack.addArrangedSubview(rowContainer)
            rowContainer.widthAnchor.constraint(equalTo: innerStack.widthAnchor).isActive = true

            if index < rows.count - 1 {
                let dividerHolder = NSView()
                dividerHolder.translatesAutoresizingMaskIntoConstraints = false
                let line = NSBox()
                line.boxType = .separator
                line.translatesAutoresizingMaskIntoConstraints = false
                dividerHolder.addSubview(line)
                NSLayoutConstraint.activate([
                    dividerHolder.heightAnchor.constraint(equalToConstant: 1),
                    line.leadingAnchor.constraint(equalTo: dividerHolder.leadingAnchor, constant: 14),
                    line.trailingAnchor.constraint(equalTo: dividerHolder.trailingAnchor, constant: -14),
                    line.centerYAnchor.constraint(equalTo: dividerHolder.centerYAnchor)
                ])
                innerStack.addArrangedSubview(dividerHolder)
                dividerHolder.widthAnchor.constraint(equalTo: innerStack.widthAnchor).isActive = true
            }
        }

        wrapper.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: wrapper.widthAnchor).isActive = true

        // 若精确条目未命中某单行（例如整张复合卡片），回退按卡片分组标题定位滚动
        if focusedRowContainer == nil, let focused = focusedSearchEntry {
            let normCard = title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            let normSec = focused.sectionTitleZH.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            if !normSec.isEmpty && (normCard.contains(normSec) || normSec.contains(normCard)) {
                focusedRowContainer = wrapper
            }
        }

        if let subtitle, !subtitle.isEmpty {
            let foot = NSTextField(wrappingLabelWithString: subtitle)
            foot.font = .systemFont(ofSize: 11.5)
            foot.textColor = .tertiaryLabelColor
            wrapper.addArrangedSubview(foot)
        }

        addFullWidth(wrapper)
    }

    private func collectRowTexts(_ view: NSView, into out: inout [String]) {
        if let tf = view as? NSTextField, !tf.stringValue.isEmpty {
            out.append(tf.stringValue)
        }
        if let btn = view as? NSButton, !btn.title.isEmpty {
            out.append(btn.title)
        }
        for sub in view.subviews {
            collectRowTexts(sub, into: &out)
        }
    }

    private func rowMatchesEntry(_ view: NSView, entry: SettingsSearchEntry) -> Bool {
        let candidates = entry.localizedMatchAnchorCandidates
            .map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return false }
        var texts: [String] = []
        collectRowTexts(view, into: &texts)
        let normTexts = texts.map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current) }
        for norm in normTexts {
            for cand in candidates where norm.contains(cand) {
                return true
            }
        }
        let enTokens = SettingsSearchEngine.tokenize(entry.titleEN).filter { $0.count >= 4 }
        if enTokens.count >= 2 {
            let combined = normTexts.joined(separator: " ")
            let hits = enTokens.filter { combined.contains($0) }.count
            if hits >= min(2, enTokens.count) { return true }
        }
        return false
    }

    private func rowMatchesSearch(_ view: NSView) -> Bool {
        let tokens = SettingsSearchEngine.tokenize(activeSearchQuery)
        guard !tokens.isEmpty else { return false }
        var texts: [String] = []
        collectRowTexts(view, into: &texts)
        let combined = texts.joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        return tokens.allSatisfy { combined.contains($0) }
    }

    private func makeTitleBlock(title: String, subtitle: String?, isMonospacedSubtitle: Bool = false) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false

        let tLbl = NSTextField(labelWithString: title)
        tLbl.font = .systemFont(ofSize: 13, weight: .medium)
        tLbl.textColor = .labelColor
        tLbl.lineBreakMode = .byTruncatingTail
        tLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(tLbl)

        if let subtitle, !subtitle.isEmpty {
            let sLbl = NSTextField(wrappingLabelWithString: subtitle)
            sLbl.font = isMonospacedSubtitle ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 11.5)
            sLbl.textColor = .secondaryLabelColor
            if isMonospacedSubtitle {
                sLbl.usesSingleLineMode = true
                sLbl.lineBreakMode = .byTruncatingMiddle
                sLbl.toolTip = subtitle
            }
            sLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(sLbl)
        }
        return stack
    }

    private func makeSwitchRow(
        title: String,
        subtitle: String? = nil,
        isOn: Bool,
        action: Selector,
        identifier: String? = nil
    ) -> NSView {
        let sw = NSSwitch()
        sw.controlSize = .small
        sw.state = isOn ? .on : .off
        sw.target = self
        sw.action = action
        if let identifier { sw.identifier = NSUserInterfaceItemIdentifier(identifier) }
        return makeControlRow(title: title, subtitle: subtitle, control: sw)
    }

    private func makeControlRow(
        title: String,
        subtitle: String? = nil,
        isMonospacedSubtitle: Bool = false,
        control: NSView
    ) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let textBlock = makeTitleBlock(title: title, subtitle: subtitle, isMonospacedSubtitle: isMonospacedSubtitle)
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addSubview(textBlock)
        row.addSubview(control)

        NSLayoutConstraint.activate([
            textBlock.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            textBlock.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            textBlock.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
            textBlock.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            textBlock.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -16),

            control.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: subtitle == nil ? 24 : 34)
        ])
        return row
    }

    private func makeActionRow(
        title: String,
        subtitle: String? = nil,
        isMonospacedSubtitle: Bool = false,
        buttons: [NSButton]
    ) -> NSView {
        let strip = NSStackView(views: buttons)
        strip.orientation = .horizontal
        strip.spacing = 8
        for b in buttons {
            if b.bezelStyle == .push { b.bezelStyle = .rounded }
            b.controlSize = .small
        }
        return makeControlRow(title: title, subtitle: subtitle, isMonospacedSubtitle: isMonospacedSubtitle, control: strip)
    }

    private func makeSliderRow(
        title: String,
        subtitle: String? = nil,
        value: Double,
        min: Double,
        max: Double,
        valueText: String,
        action: Selector
    ) -> (NSView, NSSlider, NSTextField) {
        let slider = NSSlider(value: value, minValue: min, maxValue: max, target: self, action: action)
        slider.isContinuous = true
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.widthAnchor.constraint(equalToConstant: 180).isActive = true

        let valueLbl = NSTextField(labelWithString: valueText)
        valueLbl.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        valueLbl.textColor = .secondaryLabelColor
        valueLbl.alignment = .right
        valueLbl.translatesAutoresizingMaskIntoConstraints = false
        valueLbl.widthAnchor.constraint(equalToConstant: 52).isActive = true

        let rightStack = NSStackView(views: [slider, valueLbl])
        rightStack.orientation = .horizontal
        rightStack.spacing = 8

        let row = makeControlRow(title: title, subtitle: subtitle, control: rightStack)
        return (row, slider, valueLbl)
    }

    private func makePopup(items: [String], selectedTitle: String? = nil, selectedIndex: Int? = nil, action: Selector) -> NSPopUpButton {
        let popup = NSPopUpButton()
        for item in items { popup.addItem(withTitle: item) }
        if let selectedTitle {
            popup.selectItem(withTitle: selectedTitle)
        } else if let selectedIndex, selectedIndex >= 0, selectedIndex < items.count {
            popup.selectItem(at: selectedIndex)
        }
        popup.target = self
        popup.action = action
        popup.widthAnchor.constraint(lessThanOrEqualToConstant: 290).isActive = true
        return popup
    }

    private func makeQuickPresetTile(preset: QuickWorkflowPreset, tint: NSColor) -> QuickPresetTileView {
        let badge = makeCategoryBadge(symbol: preset.symbolName, color: tint, size: 24, iconPointSize: 12)
        let tile = QuickPresetTileView(preset: preset, tint: tint, badgeView: badge)
        tile.onSelect = { [weak self] selected in
            self?.applyQuickWorkflowPreset(selected)
        }
        tile.onCustomize = { [weak self] target in
            self?.presentWorkflowPresetEditor(for: target)
        }
        tile.onResetToFactory = { [weak self] target in
            self?.resetSingleWorkflowPresetToFactory(target)
        }
        return tile
    }

    private func updateQuickPresetCardHighlights() {
        let active = theme.activeQuickWorkflowPreset
        for tile in quickPresetTiles {
            let isActive = (active == tile.preset)
            let isCustomized = theme.isWorkflowPresetCustomized(tile.preset)
            tile.updateState(isActive: isActive, isCustomized: isCustomized)
        }
    }

    private func makeCompactToggleGrid(items: [(String, String, String)], columns: Int) -> NSView {
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 10
        grid.translatesAutoresizingMaskIntoConstraints = false

        var idx = 0
        while idx < items.count {
            let row = NSStackView()
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 16
            row.translatesAutoresizingMaskIntoConstraints = false

            for c in 0..<columns {
                let itemIdx = idx + c
                if itemIdx < items.count {
                    let (key, title, symbol) = items[itemIdx]
                    let cell = NSView()
                    cell.translatesAutoresizingMaskIntoConstraints = false

                    let iv = NSImageView()
                    iv.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
                    iv.contentTintColor = .secondaryLabelColor
                    iv.translatesAutoresizingMaskIntoConstraints = false

                    let lbl = NSTextField(labelWithString: title)
                    lbl.font = .systemFont(ofSize: 13)
                    lbl.lineBreakMode = .byTruncatingTail
                    lbl.translatesAutoresizingMaskIntoConstraints = false

                    let sw = NSSwitch()
                    sw.controlSize = .mini
                    sw.state = theme.sidebarVisibleItems.contains(key) ? .on : .off
                    sw.identifier = NSUserInterfaceItemIdentifier(key)
                    sw.target = self
                    sw.action = #selector(toggleSidebarItem(_:))
                    sw.translatesAutoresizingMaskIntoConstraints = false

                    cell.addSubview(iv)
                    cell.addSubview(lbl)
                    cell.addSubview(sw)
                    NSLayoutConstraint.activate([
                        cell.heightAnchor.constraint(equalToConstant: 24),
                        iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                        iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                        iv.widthAnchor.constraint(equalToConstant: 16),
                        iv.heightAnchor.constraint(equalToConstant: 16),
                        lbl.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
                        lbl.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                        lbl.trailingAnchor.constraint(lessThanOrEqualTo: sw.leadingAnchor, constant: -8),
                        sw.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                        sw.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                    ])
                    row.addArrangedSubview(cell)
                } else {
                    row.addArrangedSubview(NSView())
                }
            }
            grid.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
            idx += columns
        }
        return grid
    }

    // MARK: - Quick Presets & Per-Category Reset
    @objc private func toggleFeatureDiscoveryTips(_ sender: NSSwitch) {
        theme.enableFeatureDiscoveryTips = (sender.state == .on)
        emitChange()
    }

    @objc private func replayIntroTourTapped() {
        onReplayIntroTour?()
    }

    public func focusSearchQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchField.stringValue = trimmed
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: searchField))
    }

    private func applyQuickWorkflowPreset(_ workflow: QuickWorkflowPreset) {
        theme.applyQuickWorkflowPreset(workflow)
        PrismSoundService.shared.isEnabled = theme.enableSoundEffects
        emitChange()
        renderSelectedCategory()
    }

    private func presentWorkflowPresetEditor(for preset: QuickWorkflowPreset) {
        let currentProfile = theme.effectiveProfile(for: preset)
        let editor = WorkflowPresetEditorSheetController(
            preset: preset,
            initialProfile: currentProfile,
            onSaveAndApply: { [weak self] updatedProfile in
                guard let self else { return }
                self.theme.saveCustomWorkflowPreset(updatedProfile, for: preset)
                self.theme.applyQuickWorkflowPreset(preset)
                PrismSoundService.shared.isEnabled = self.theme.enableSoundEffects
                self.emitChange()
                self.renderSelectedCategory()
                self.activePresetEditor = nil
            },
            onCancel: { [weak self] in
                self?.activePresetEditor = nil
            }
        )
        activePresetEditor = editor
        editor.present(on: window)
    }

    private func resetSingleWorkflowPresetToFactory(_ preset: QuickWorkflowPreset) {
        let wasActive = (theme.activeQuickWorkflowPreset == preset)
        theme.resetWorkflowPresetToFactory(preset)
        if wasActive {
            theme.applyQuickWorkflowPreset(preset)
            PrismSoundService.shared.isEnabled = theme.enableSoundEffects
        }
        emitChange()
        renderSelectedCategory()
    }

    @objc private func resetFactoryDefaults() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("恢复 Prism 出厂设置？", "Reset Prism to Factory Defaults?")
        alert.informativeText = L(
            "这将把软件的所有设置（含外观、壁纸、自定义场景预设、快捷键与右键菜单）恢复为初次安装时的默认状态。您的本地文件与自定义颜色标签不会被删除。",
            "This resets all app settings (including appearance, wallpapers, custom preset tiles, shortcuts, and context menu) to factory defaults. Your local files and custom color tags will not be deleted."
        )
        let confirmBtn = alert.addButton(withTitle: L("恢复出厂设置", "Factory Reset"))
        confirmBtn.hasDestructiveAction = true
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let allBoards = Set(theme.clipboardCustomBoards).union(ClipboardHistoryService.shared.usedBoardNames())
        for board in allBoards {
            ClipboardHistoryService.shared.deleteBoard(board)
        }
        theme = ThemeConfig()
        SystemIntegrationService.restoreSystemDefaultFileViewer()
        PrismSoundService.shared.isEnabled = theme.enableSoundEffects
        syncClipboardSettings()
        if theme.clipboardMonitoringEnabled {
            ClipboardHistoryService.shared.startMonitoring()
        } else {
            ClipboardHistoryService.shared.stopMonitoring()
        }
        keybindings.resetToDefaults()
        keybindings.save()
        contextMenuConfig = ContextMenuConfig()
        contextMenuConfig.save()
        ArchiveReadingProgressStore.shared.clearAll()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
        NotificationCenter.default.post(name: GitStudioWindowController.visualConfigChangedNotification, object: nil)
        emitChange()
        renderSelectedCategory()
    }

    // MARK: - 扩展控制项回调
    @objc private func toggleAutoFillOnLaunch(_ sender: NSSwitch) {
        theme.autoFillWindowOnLaunch = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleMenuBarStatusItem(_ sender: NSSwitch) {
        theme.showMenuBarStatusItem = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleGlobalClipboardHotkey(_ sender: NSSwitch) {
        theme.enableGlobalClipboardHotkey = (sender.state == .on)
        emitChange()
        renderSelectedCategory()
    }

    @objc private func globalClipboardHotkeyPresetChanged(_ sender: NSPopUpButton) {
        stopShortcutRecording()
        let presets = GlobalClipboardHotkeyPreset.allCases
        let idx = sender.indexOfSelectedItem
        if idx >= 0 && idx < presets.count {
            let preset = presets[idx]
            theme.globalClipboardHotkeyPreset = preset
            emitChange()
            renderSelectedCategory()
        }
    }

    @objc private func beginGlobalClipboardHotkeyRecording(_ sender: NSButton) {
        if isRecordingGlobalClipboardHotkey {
            stopShortcutRecording()
            renderSelectedCategory()
            return
        }
        stopShortcutRecording()
        isRecordingGlobalClipboardHotkey = true
        GlobalHotkeyManager.shared.setSuspended(true)
        sender.title = L("请按下组合键… (Esc 取消)", "Press shortcut… (Esc to cancel)")
        sender.contentTintColor = .controlAccentColor

        shortcutKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isRecordingGlobalClipboardHotkey, event.window === self.window else { return event }
            if event.keyCode == 53 { // Escape
                self.stopShortcutRecording()
                self.renderSelectedCategory()
                return nil
            }
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let rawKey: String?
            if let canonical = KeyShortcut.canonicalKeyName(forKeyCode: event.keyCode) {
                rawKey = canonical
            } else if let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty {
                rawKey = String(chars.prefix(1))
            } else {
                rawKey = nil
            }
            guard !mods.isEmpty, let keyChar = rawKey else {
                NSSound.beep()
                return nil
            }
            let newShortcut = KeyShortcut(
                key: keyChar,
                command: mods.contains(.command),
                shift: mods.contains(.shift),
                option: mods.contains(.option),
                control: mods.contains(.control)
            )
            guard newShortcut.carbonKeyCode != nil else {
                NSSound.beep()
                return nil
            }
            self.theme.customGlobalClipboardHotkey = newShortcut
            self.theme.globalClipboardHotkeyPreset = .custom
            self.stopShortcutRecording()
            self.emitChange()
            self.flashSavedFeedback()
            self.renderSelectedCategory()
            return nil
        }
    }

    @objc private func defaultSortColumnChanged(_ sender: NSPopUpButton) {
        let cols = ["name", "date", "created", "size", "kind", "rating"]
        let idx = sender.indexOfSelectedItem
        if idx >= 0 && idx < cols.count {
            theme.defaultSortColumnID = cols[idx]
            emitChange()
        }
    }

    @objc private func defaultSortDirectionChanged(_ sender: NSPopUpButton) {
        theme.defaultSortAscending = (sender.indexOfSelectedItem == 0)
        emitChange()
    }

    @objc private func clearPerDirectorySortMemory() {
        theme.perDirectorySort.removeAll()
        emitChange()
        renderSelectedCategory()
    }

    @objc private func toggleHideSystemJunk(_ sender: NSSwitch) {
        theme.hideSystemJunkFiles = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleShowAddonLauncherInToolbar(_ sender: NSSwitch) {
        theme.showAddonLauncherInToolbar = (sender.state == .on)
        emitChange()
    }

    @objc private func saveIgnoredSystemFilenames() {
        let raw = systemJunkField?.stringValue ?? ""
        let parsed = raw
            .components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        theme.ignoredSystemFilenames = parsed.isEmpty ? ThemeConfig.defaultIgnoredSystemFilenames : parsed
        emitChange()
        renderSelectedCategory()
    }

    // MARK: - 右键菜单可视化编辑器回调
    @objc private func ctxMenuToggleVisible(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0 && idx < contextMenuConfig.entries.count else { return }
        contextMenuConfig.entries[idx].isVisible = (sender.state == .on)
        contextMenuConfig.save()
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func ctxMenuChangeGroup(_ sender: NSPopUpButton) {
        let idx = sender.tag
        let gIdx = sender.indexOfSelectedItem
        guard idx >= 0 && idx < contextMenuConfig.entries.count,
              gIdx >= 0 && gIdx < ContextMenuGroup.allCases.count else { return }
        contextMenuConfig.entries[idx].group = ContextMenuGroup.allCases[gIdx]
        contextMenuConfig.save()
        flashSavedFeedback()
    }

    @objc private func ctxMenuMoveUp(_ sender: NSButton) {
        let idx = sender.tag
        guard idx > 0 && idx < contextMenuConfig.entries.count else { return }
        contextMenuConfig.entries.swapAt(idx, idx - 1)
        contextMenuConfig.save()
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func ctxMenuMoveDown(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0 && idx + 1 < contextMenuConfig.entries.count else { return }
        contextMenuConfig.entries.swapAt(idx, idx + 1)
        contextMenuConfig.save()
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func ctxMenuInsertSeparator() {
        contextMenuConfig.entries.insert(.separator(), at: 0)
        contextMenuConfig.save()
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func ctxMenuDeleteEntry(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0 && idx < contextMenuConfig.entries.count else { return }
        contextMenuConfig.entries.remove(at: idx)
        contextMenuConfig.save()
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func ctxMenuResetDefaults() {
        contextMenuConfig = ContextMenuConfig()
        contextMenuConfig.save()
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func ctxMenuExportJSON() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "prism-context-menu.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try contextMenuConfig.exportJSON(to: url)
            flashSavedFeedback()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func ctxMenuImportJSON() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            contextMenuConfig = try ContextMenuConfig.importJSON(from: url)
            contextMenuConfig.save()
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    // MARK: - Control Actions
    @objc private func startupBehaviorChanged(_ sender: NSPopUpButton) {
        let cases = StartupBehavior.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let b = cases[idx]
        theme.startupBehavior = b
        emitChange()
    }

    @objc private func pickCustomStartupDir() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            theme.customStartupPath = url.path
            theme.startupBehavior = .customDirectory
            emitChange()
            renderSelectedCategory()
        }
    }

    @objc private func toggleRestoreTabs(_ sender: NSSwitch) {
        theme.restoreTabsOnLaunch = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleUseAsDefaultFileBrowser(_ sender: NSSwitch) {
        let enabled = (sender.state == .on)
        theme.useAsDefaultFileBrowser = enabled
        _ = SystemIntegrationService.setAsDefaultFileBrowser(enabled)
        emitChange()
        renderSelectedCategory()
    }

    @objc private func toggleRestoreViewerOnQuit(_ sender: NSSwitch) {
        theme.restoreSystemViewerOnQuit = (sender.state == .on)
        emitChange()
    }

    @objc private func restoreSystemDefaultViewerNow() {
        theme.useAsDefaultFileBrowser = false
        SystemIntegrationService.restoreSystemDefaultFileViewer()
        emitChange()
        renderSelectedCategory()
    }

    @objc private func defaultViewModeChanged(_ sender: NSPopUpButton) {
        let keys = ["list", "grid", "column", "gallery"]
        let idx = sender.indexOfSelectedItem
        if idx >= 0 && idx < keys.count {
            theme.defaultViewMode = keys[idx]
            emitChange()
        }
    }

    @objc private func toggleFoldersFirst(_ sender: NSSwitch) { theme.foldersFirst = (sender.state == .on); emitChange() }
    @objc private func toggleShowHidden(_ sender: NSSwitch) { theme.showHiddenFiles = (sender.state == .on); emitChange() }
    @objc private func toggleReturnOpens(_ sender: NSSwitch) { theme.returnOpensFile = (sender.state == .on); emitChange() }
    @objc private func toggleSoundEffects(_ sender: NSSwitch) {
        theme.enableSoundEffects = (sender.state == .on)
        PrismSoundService.shared.isEnabled = theme.enableSoundEffects
        emitChange()
        if theme.enableSoundEffects { PrismSoundService.shared.play(.transferComplete) }
    }

    @objc private func chooseCustomScriptsDirectory() {
        let panel = NSOpenPanel()
        panel.title = L("选择个人快捷脚本目录", "Choose Personal Scripts Directory")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if let existing = theme.customScriptsDirectoryPath, !existing.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (existing as NSString).expandingTildeInPath, isDirectory: true)
        } else if let suggested = CustomScriptsService.suggestedDefaultDirectory() {
            panel.directoryURL = suggested
        }
        if panel.runModal() == .OK, let url = panel.url {
            theme.customScriptsDirectoryPath = url.path
            emitChange()
            renderSelectedCategory()
        }
    }

    @objc private func bindDefaultLocalBinDirectory() {
        if let suggested = CustomScriptsService.suggestedDefaultDirectory() {
            theme.customScriptsDirectoryPath = suggested.path
            emitChange()
            renderSelectedCategory()
        }
    }

    @objc private func clearCustomScriptsDirectory() {
        theme.customScriptsDirectoryPath = nil
        emitChange()
        renderSelectedCategory()
    }

    @objc private func toggleRememberNavHistory(_ sender: NSSwitch) {
        theme.rememberNavigationHistory = (sender.state == .on)
        emitChange()
        renderSelectedCategory()
    }

    @objc private func clearNavHistoryFromSettings() {
        theme.clearNavigationHistory()
        emitChange()
        renderSelectedCategory()
    }

    @objc private func gridGroupModeChanged(_ sender: NSPopUpButton) {
        let cases = GridGroupByMode.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let mode = cases[idx]
        theme.gridGroupMode = mode
        emitChange()
    }

    @objc private func toggleGridGroupCollapsePreview(_ sender: NSSwitch) {
        theme.gridGroupCollapsePreview = (sender.state == .on)
        emitChange()
    }

    @objc private func gridGroupPreviewLimitChanged(_ sender: NSPopUpButton) {
        let limits = [6, 8, 12, 16]
        let idx = sender.indexOfSelectedItem
        if idx >= 0 && idx < limits.count {
            theme.gridGroupPreviewLimit = limits[idx]
            emitChange()
            renderSelectedCategory()
        }
    }

    private func pathPrivacyPreviewText(for mode: PathPrivacyMode) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let maskedPath = PathPrivacyFormatter.displayPath(home + "/Desktop/Project", mode: mode)
        let maskedOwner = PathPrivacyFormatter.displayUsername(NSUserName(), mode: mode)
        return L("\(maskedPath)   ·   属主 \(maskedOwner):staff", "\(maskedPath)   ·   owner \(maskedOwner):staff")
    }

    @objc private func pathPrivacyModeChanged(_ sender: NSPopUpButton) {
        let cases = PathPrivacyMode.allCases
        let idx = sender.indexOfSelectedItem
        guard idx >= 0 && idx < cases.count else { return }
        theme.pathPrivacyMode = cases[idx]
        pathPrivacyPreviewLabel?.stringValue = pathPrivacyPreviewText(for: theme.pathPrivacyMode)
        emitChange()
    }

    @objc private func toggleShowcasePrivacyModeSetting(_ sender: NSSwitch) {
        theme.showcasePrivacyMode = (sender.state == .on)
        emitChange()
    }

    @objc private func presetChanged(_ sender: NSPopUpButton) {
        let cases = ThemePreset.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let p = cases[idx]
        theme.preset = p
        emitChange()
    }

    @objc private func toggleWallpaperEnabled(_ sender: NSSwitch) {
        theme.wallpaperEnabled = (sender.state == .on)
        emitChange()
        renderSelectedCategory()
    }

    @objc private func pickWallpaper() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK, let url = panel.url {
            theme.wallpaperEnabled = true
            theme.wallpaperPath = url.path
            wallpaperCropPreview?.image = NSImage(contentsOfFile: url.path)
            emitChange()
            renderSelectedCategory()
        }
    }

    @objc private func clearWallpaper() {
        theme.wallpaperPath = nil
        wallpaperCropPreview?.image = nil
        emitChange()
        renderSelectedCategory()
    }

    @objc private func resetWallpaperFraming() {
        theme.wallpaperFillMode = .aspectFill
        theme.wallpaperZoom = 1.0
        theme.wallpaperFocusX = 0.5
        theme.wallpaperFocusY = 0.5
        emitChange()
        renderSelectedCategory()
    }

    @objc private func wallpaperFillModeChanged(_ sender: NSPopUpButton) {
        let cases = WallpaperFillMode.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let mode = cases[idx]
        theme.wallpaperFillMode = mode
        wallpaperCropPreview?.fillMode = mode
        emitChange()
    }

    @objc private func wallpaperAnchorPreset(_ sender: NSButton) {
        switch sender.tag {
        case 1: theme.wallpaperFocusX = 0.5; theme.wallpaperFocusY = 0.0
        case 2: theme.wallpaperFocusX = 0.5; theme.wallpaperFocusY = 1.0
        case 3: theme.wallpaperFocusX = 0.0; theme.wallpaperFocusY = 0.5
        case 4: theme.wallpaperFocusX = 1.0; theme.wallpaperFocusY = 0.5
        default: theme.wallpaperFocusX = 0.5; theme.wallpaperFocusY = 0.5
        }
        wallpaperCropPreview?.focusX = CGFloat(theme.wallpaperFocusX)
        wallpaperCropPreview?.focusY = CGFloat(theme.wallpaperFocusY)
        wallpaperFocusXSlider?.doubleValue = theme.wallpaperFocusX
        wallpaperFocusYSlider?.doubleValue = theme.wallpaperFocusY
        wallpaperFocusXValueLabel?.stringValue = "\(Int(round(theme.wallpaperFocusX * 100)))%"
        wallpaperFocusYValueLabel?.stringValue = "\(Int(round(theme.wallpaperFocusY * 100)))%"
        emitChange()
    }

    @objc private func wallpaperZoomChanged(_ sender: NSSlider) {
        theme.wallpaperZoom = sender.doubleValue
        wallpaperCropPreview?.zoom = CGFloat(sender.doubleValue)
        wallpaperZoomValueLabel?.stringValue = String(format: "%.2f×", sender.doubleValue)
        emitChange()
    }

    @objc private func wallpaperFocusXChanged(_ sender: NSSlider) {
        theme.wallpaperFocusX = sender.doubleValue
        wallpaperCropPreview?.focusX = CGFloat(sender.doubleValue)
        wallpaperFocusXValueLabel?.stringValue = "\(Int(round(sender.doubleValue * 100)))%"
        emitChange()
    }

    @objc private func wallpaperFocusYChanged(_ sender: NSSlider) {
        theme.wallpaperFocusY = sender.doubleValue
        wallpaperCropPreview?.focusY = CGFloat(sender.doubleValue)
        wallpaperFocusYValueLabel?.stringValue = "\(Int(round(sender.doubleValue * 100)))%"
        emitChange()
    }

    @objc private func wallOpacityChanged(_ sender: NSSlider) {
        theme.wallpaperOpacity = sender.doubleValue
        wallpaperOpacityValueLabel?.stringValue = "\(Int(round(sender.doubleValue * 100)))%"
        emitChange()
    }

    @objc private func glassOpacityChanged(_ sender: NSSlider) {
        theme.glassOpacity = sender.doubleValue
        glassOpacityValueLabel?.stringValue = "\(Int(round(sender.doubleValue * 100)))%"
        emitChange()
    }

    @objc private func toggleBlockBehindWindowWithWallpaper(_ sender: NSSwitch) {
        theme.blockBehindWindowWithWallpaper = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleShowSidebar(_ sender: NSSwitch) { theme.showSidebar = (sender.state == .on); emitChange() }
    @objc private func toggleShowTopAddressBar(_ sender: NSSwitch) { theme.showTopAddressBar = (sender.state == .on); emitChange() }
    @objc private func toggleShowBottomPathBar(_ sender: NSSwitch) { theme.showBottomPathBar = (sender.state == .on); emitChange() }
    @objc private func toggleShowBottomStatusBar(_ sender: NSSwitch) { theme.showBottomStatusBar = (sender.state == .on); emitChange() }

    @objc private func toggleSidebarItem(_ sender: NSSwitch) {
        guard let key = sender.identifier?.rawValue else { return }
        if sender.state == .on {
            if !theme.sidebarVisibleItems.contains(key) { theme.sidebarVisibleItems.append(key) }
        } else {
            theme.sidebarVisibleItems.removeAll { $0 == key }
        }
        emitChange()
    }

    @objc private func addPinnedSidebarFolder() {
        let panel = NSOpenPanel()
        panel.title = L("选择要固定到侧边栏的文件夹", "Choose Folder to Pin to Sidebar")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            let std = url.standardizedFileURL.path
            if !theme.pinnedSidebarPaths.contains(std) {
                theme.pinnedSidebarPaths.append(std)
                emitChange()
                renderSelectedCategory()
            }
        }
    }

    @objc private func removePinnedSidebarFolder(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        theme.pinnedSidebarPaths.removeAll { $0 == path }
        emitChange()
        renderSelectedCategory()
    }

    @objc private func toggleShowAllExtensions(_ sender: NSSwitch) { theme.showAllFilenameExtensions = (sender.state == .on); emitChange() }
    @objc private func toggleWarnBeforeChangingExt(_ sender: NSSwitch) { theme.warnBeforeChangingExtension = (sender.state == .on); emitChange() }
    @objc private func renameStyleChanged(_ sender: NSPopUpButton) {
        let cases = RenameInteractionStyle.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let style = cases[idx]
        theme.renameStyle = style
        emitChange()
    }
    @objc private func toggleAutoRenameAfterCreate(_ sender: NSSwitch) { theme.autoRenameAfterCreate = (sender.state == .on); emitChange() }
    @objc private func toggleWarnBeforeEmptyingTrash(_ sender: NSSwitch) { theme.warnBeforeEmptyingTrash = (sender.state == .on); emitChange() }

    @objc private func defaultSearchScopeChanged(_ sender: NSPopUpButton) {
        let cases = DefaultSearchScope.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let scope = cases[idx]
        theme.defaultSearchScope = scope
        emitChange()
    }
    @objc private func inlineSearchScopeChanged(_ sender: NSPopUpButton) {
        let cases = InlineSearchScope.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let scope = cases[idx]
        theme.inlineSearchScope = scope
        emitChange()
    }
    @objc private func toggleAutoIndexOnSearch(_ sender: NSSwitch) {
        theme.autoIndexOnSearch = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleCalculateFolderSizes(_ sender: NSSwitch) { theme.calculateFolderSizes = (sender.state == .on); emitChange() }
    @objc private func toggleSyncSidebarTree(_ sender: NSSwitch) { theme.syncSidebarTreeWithPane = (sender.state == .on); emitChange() }
    @objc private func toggleSidebarAutoCollapse(_ sender: NSSwitch) { theme.sidebarAutoCollapseOtherBranches = (sender.state == .on); emitChange() }
    @objc private func sidebarTreeStyleChanged(_ sender: NSPopUpButton) {
        let cases = SidebarTreeStyle.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let style = cases[idx]
        theme.sidebarTreeStyle = style
        emitChange()
        renderSelectedCategory()
    }
    @objc private func toggleShowSplitDividers(_ sender: NSSwitch) {
        theme.showSplitDividers = (sender.state == .on)
        emitChange()
    }
    @objc private func toggleSidebarHorizontalScroll(_ sender: NSSwitch) {
        theme.sidebarHorizontalScrollEnabled = (sender.state == .on)
        emitChange()
    }
    @objc private func toggleGroupByKind(_ sender: NSSwitch) { theme.groupByKind = (sender.state == .on); emitChange() }
    @objc private func toggleSeparateScreenshots(_ sender: NSSwitch) { theme.separateScreenshotsAndRecordings = (sender.state == .on); emitChange() }
    @objc private func toggleShowFolderThumbnails(_ sender: NSSwitch) { theme.showFolderThumbnails = (sender.state == .on); emitChange() }

    @objc private func toggleGridSubtitleField(_ sender: NSButton) {
        guard let fieldID = sender.identifier?.rawValue else { return }
        if sender.state == .on {
            if !theme.gridSubtitleFields.contains(fieldID) {
                theme.gridSubtitleFields.append(fieldID)
            }
        } else {
            theme.gridSubtitleFields.removeAll { $0 == fieldID }
        }
        emitChange()
    }

    @objc private func toggleSmoothAnimations(_ sender: NSSwitch) { theme.enableSmoothAnimations = (sender.state == .on); emitChange() }
    @objc private func toggleTrackpadSwipeNav(_ sender: NSSwitch) {
        theme.enableTrackpadSwipeNavigation = (sender.state == .on)
        emitChange()
        renderSelectedCategory()
    }
    @objc private func trackpadSwipeModeChanged(_ sender: NSPopUpButton) {
        let cases = TrackpadSwipeMode.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let mode = cases[idx]
        theme.trackpadSwipeMode = mode
        emitChange()
    }
    @objc private func trackpadSwipeHapticStrengthChanged(_ sender: NSPopUpButton) {
        let cases = TrackpadSwipeHapticStrength.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let strength = cases[idx]
        theme.trackpadSwipeHapticStrength = strength
        emitChange()
        // 切换档位时即时演示“两声上弦刻度 → 重压锁止壁”，方便直接感受差异
        switch strength {
        case .off:
            break
        case .light:
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
        case .medium:
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.085) {
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.180) {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.245) {
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            }
        case .strong:
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.080) {
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.155) {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.255) {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.320) {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
        }
    }
    @objc private func toggleFFprobeInspector(_ sender: NSSwitch) { theme.enableFFprobeDeepInspector = (sender.state == .on); emitChange() }

    @objc private func videoPreviewCompatibilityModeChanged(_ sender: NSPopUpButton) {
        let cases = VideoPreviewCompatibilityMode.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let mode = cases[idx]
        theme.videoPreviewCompatibilityMode = mode
        emitChange()
    }

    @objc private func listIconSizeChanged(_ sender: NSSlider) {
        theme.listIconSize = sender.doubleValue
        listIconSizeValueLabel?.stringValue = "\(Int(round(sender.doubleValue))) px"
        emitChange()
    }

    @objc private func gridIconSizeChanged(_ sender: NSSlider) {
        theme.gridIconSize = sender.doubleValue
        gridIconSizeValueLabel?.stringValue = "\(Int(round(sender.doubleValue))) px"
        emitChange()
    }

    @objc private func archiveAutoReadModeChanged(_ sender: NSPopUpButton) {
        let cases = ArchiveAutoReadMode.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let mode = cases[idx]
        theme.archiveAutoReadMode = mode
        emitChange()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
    }

    @objc private func archivePageTransitionModeChanged(_ sender: NSPopUpButton) {
        let cases = ArchivePageTransitionMode.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let mode = cases[idx]
        theme.archivePageTransitionMode = mode
        emitChange()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
    }

    @objc private func archiveAutoScrollSpeedChanged(_ sender: NSSlider) {
        theme.archiveAutoScrollSpeed = max(20.0, min(400.0, sender.doubleValue))
        archiveAutoScrollSpeedValueLabel?.stringValue = "\(Int(round(theme.archiveAutoScrollSpeed))) px/s"
        emitChange()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
    }

    @objc private func archiveAutoIntervalChanged(_ sender: NSSlider) {
        let snapped = (sender.doubleValue * 2.0).rounded() / 2.0
        theme.archiveAutoIntervalSeconds = max(0.5, min(15.0, snapped))
        archiveAutoIntervalValueLabel?.stringValue = String(format: L("%.1f 秒", "%.1f s"), theme.archiveAutoIntervalSeconds)
        emitChange()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
    }

    @objc private func archiveAutoPulseStepChanged(_ sender: NSSlider) {
        theme.archiveAutoPulseStepPercent = max(20.0, min(100.0, sender.doubleValue))
        archiveAutoPulseStepValueLabel?.stringValue = "\(Int(round(theme.archiveAutoPulseStepPercent)))%"
        emitChange()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
    }

    @objc private func archiveIconThumbnailCountChanged(_ sender: NSPopUpButton) {
        let count = max(1, min(4, sender.indexOfSelectedItem + 1))
        theme.archiveIconThumbnailCount = count
        emitChange()
    }

    @objc private func customCoverIconResolutionChanged(_ sender: NSPopUpButton) {
        let resValues = [256, 512, 1024]
        let idx = max(0, min(resValues.count - 1, sender.indexOfSelectedItem))
        theme.customCoverIconResolution = resValues[idx]
        emitChange()
    }

    @objc private func clearDeepPreviewFolders(_ sender: Any?) {
        theme.deepPreviewFolderPaths = []
        emitChange()
        renderSelectedCategory()
    }

    @objc private func toggleArchiveRightToLeft(_ sender: NSSwitch) {
        theme.archiveRightToLeft = (sender.state == .on)
        emitChange()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
    }

    @objc private func toggleArchiveDoubleClickToZoom(_ sender: NSSwitch) {
        theme.archiveDoubleClickToZoom = (sender.state == .on)
        emitChange()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
    }

    @objc private func toggleArchiveRememberLastPage(_ sender: NSSwitch) {
        let enabled = (sender.state == .on)
        theme.archiveRememberLastPage = enabled
        emitChange()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
        renderSelectedCategory()
    }

    @objc private func toggleOpenPDFWithBuiltInStudio(_ sender: NSSwitch) {
        theme.openPDFWithBuiltInStudio = (sender.state == .on)
        emitChange()
    }

    @objc private func clearArchiveReadingProgress(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = L("清空全部压缩包阅读进度？", "Clear All Archive Reading Progress?")
        alert.informativeText = L("将清除已记录的漫画与压缩包上次阅读页码，此操作不可撤销。", "Clears saved last-read page positions for all archives and comics. This cannot be undone.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("清空进度", "Clear Progress"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ArchiveReadingProgressStore.shared.clearAll()
        NotificationCenter.default.post(name: ThemeConfig.archiveReaderConfigDidChangeNotification, object: nil)
        renderSelectedCategory()
    }

    @objc private func perfProfileChanged(_ sender: NSPopUpButton) {
        let cases = PerformanceProfile.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let p = cases[idx]
        theme.performanceProfile = p
        emitChange()
    }

    @objc private func toggleMetalGPU(_ sender: NSSwitch) { theme.enableMetalGPU = (sender.state == .on); emitChange() }
    @objc private func toggleAutoPurge(_ sender: NSSwitch) { theme.autoPurgeOnAllWindowsClosed = (sender.state == .on); emitChange() }

    @objc private func togglePreviewImages(_ sender: NSSwitch) { theme.previewImages = (sender.state == .on); emitChange() }
    @objc private func togglePreviewVideos(_ sender: NSSwitch) { theme.previewVideos = (sender.state == .on); emitChange() }
    @objc private func togglePreviewPDFDocs(_ sender: NSSwitch) { theme.previewPDFAndDocs = (sender.state == .on); emitChange() }
    @objc private func togglePreviewTextCode(_ sender: NSSwitch) { theme.previewTextAndCode = (sender.state == .on); emitChange() }
    @objc private func togglePreviewArchives(_ sender: NSSwitch) { theme.previewArchives = (sender.state == .on); emitChange() }

    @objc private func cacheModeChanged(_ sender: NSPopUpButton) {
        let cases = ThumbnailCacheMode.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let mode = cases[idx]
        theme.thumbnailCacheMode = mode
        emitChange()
        renderSelectedCategory()
    }

    @objc private func thumbnailQualityChanged(_ sender: NSPopUpButton) {
        let cases = ThumbnailQualityPreset.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let q = cases[idx]
        theme.thumbnailQuality = q
        emitChange()
    }

    @objc private func thumbnailPreloadModeChanged(_ sender: NSPopUpButton) {
        let cases = ThumbnailPreloadMode.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let pm = cases[idx]
        theme.thumbnailPreloadMode = pm
        emitChange()
    }

    @objc private func pickCacheFile() {
        let panel = NSSavePanel()
        panel.title = L("选择或新建缩略图缓存库文件 (.sqlite)", "Choose or Create Thumbnail Cache Database (.sqlite)")
        panel.nameFieldStringValue = "PrismCache.sqlite"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            theme.thumbnailCacheMode = .customSQLiteFile
            theme.customThumbnailCacheFile = url.path
            theme.customThumbnailCacheDir = url.deletingLastPathComponent().path
            ThumbnailCacheDB.shared.switchCacheFile(to: url)
            emitChange()
            renderSelectedCategory()
        }
    }

    @objc private func moveCacheFileAction() {
        let panel = NSSavePanel()
        panel.title = L("迁移当前缓存库文件到新位置", "Relocate Current Cache Database")
        panel.nameFieldStringValue = URL(fileURLWithPath: ThumbnailCacheDB.shared.currentDatabasePath).lastPathComponent
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let destURL = panel.url {
            do {
                try ThumbnailCacheDB.shared.moveCacheFile(to: destURL)
                theme.thumbnailCacheMode = .customSQLiteFile
                theme.customThumbnailCacheFile = destURL.path
                theme.customThumbnailCacheDir = destURL.deletingLastPathComponent().path
                emitChange()
                renderSelectedCategory()
            } catch {
                let alert = NSAlert()
                alert.messageText = L("迁移缓存文件失败", "Failed to Relocate Cache Database")
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    @objc private func resetCacheDir() {
        theme.customThumbnailCacheDir = nil
        theme.customThumbnailCacheFile = nil
        ThumbnailCacheDB.shared.switchCacheDirectory(to: nil)
        emitChange()
        renderSelectedCategory()
    }

    @objc private func clearDiskCacheNow() {
        let alert = NSAlert()
        alert.messageText = L("清空全部缩略图磁盘缓存？", "Clear All Thumbnail Disk Cache?")
        alert.informativeText = L("将删除已缓存的缩略图数据库文件以释放空间，不影响任何原始文件；下次浏览目录时会自动重新生成。", "Deletes cached thumbnail files to free space without touching original files. Thumbnails will regenerate automatically.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("清空缓存", "Clear Cache"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ThumbnailCacheDB.shared.clearDiskCache()
        renderSelectedCategory()
    }

    @objc private func openCacheDir() {
        let dirURL = URL(fileURLWithPath: ThumbnailCacheDB.shared.currentDatabasePath).deletingLastPathComponent()
        NSWorkspace.shared.open(dirURL)
    }

    @objc private func openConfigContainer() {
        NSWorkspace.shared.open(ThemeConfig.dataContainerDirectoryURL)
    }

    @objc private func exportSettingsJSON() {
        let panel = NSSavePanel()
        panel.title = L("导出 Prism 设置偏好 (JSON)", "Export Prism Preferences (JSON)")
        panel.nameFieldStringValue = "Prism-Settings.json"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try PrismSettingsBundle.exportCurrent(theme: theme, keybindings: keybindings, to: url)
            } catch {
                let alert = NSAlert()
                alert.messageText = L("导出设置失败", "Failed to Export Preferences")
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    @objc private func importSettingsJSON() {
        let panel = NSOpenPanel()
        panel.title = L("导入 Prism 设置偏好 (JSON)", "Import Prism Preferences (JSON)")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let imported = try PrismSettingsBundle.importBundle(from: url)
                self.theme = imported.theme
                self.lastSyncedTheme = imported.theme
                self.keybindings = imported.keybindings
                emitChange()
                renderSelectedCategory()
            } catch {
                let alert = NSAlert()
                alert.messageText = L("导入设置失败", "Failed to Import Preferences")
                alert.informativeText = L("请确认选择的是有效的 Prism 设置 JSON 文件。\n\(error.localizedDescription)", "Please verify the selected file is a valid Prism preferences JSON.\n\(error.localizedDescription)")
                alert.runModal()
            }
        }
    }

    @objc private func toggleVisionIndex(_ sender: NSSwitch) {
        theme.enableVisionSemanticIndex = (sender.state == .on)
        emitChange()
    }

    @objc private func addVisionFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            if !theme.visionIndexedFolders.contains(url.path) {
                theme.visionIndexedFolders.append(url.path)
                emitChange()
                renderSelectedCategory()
            }
        }
    }

    @objc private func removeSingleVisionFolder(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        theme.visionIndexedFolders.removeAll { $0 == path }
        emitChange()
        renderSelectedCategory()
    }

    @objc private func clearVisionFolders() {
        let alert = NSAlert()
        alert.messageText = L("清空全部已授权视觉索引目录？", "Clear All Authorized Visual Index Folders?")
        alert.informativeText = L("将从索引列表中移除全部 \(theme.visionIndexedFolders.count) 个文件夹（不会删除您的任何原始图片）。确定继续吗？", "Removes all \(theme.visionIndexedFolders.count) folders from the visual index list (your original images are untouched). Continue?")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("清空列表", "Clear List"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        theme.visionIndexedFolders.removeAll()
        emitChange()
        renderSelectedCategory()
    }

    @objc private func openTagPicker() {
        let sheet = TagColorPickerSheet()
        sheet.onTagCreated = { [weak self] _ in
            self?.renderSelectedCategory()
        }
        self.tagPickerSheet = sheet
        sheet.window?.center()
        sheet.showWindow(nil)
    }

    @objc private func deleteCustomTag(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        CustomTagStore.shared.removeCustomTag(name: name)
        renderSelectedCategory()
    }

    @objc private func toggleAutoCollapseSidebarOnGit(_ sender: NSSwitch) {
        theme.autoCollapseSidebarOnGitOpen = (sender.state == .on)
        emitChange()
    }

    @objc private func toggleGitAutoGitignore(_ sender: NSSwitch) {
        theme.gitAutoCreateGitignore = (sender.state == .on)
        emitChange()
    }

    @objc private func gitVisualStyleChanged(_ sender: NSPopUpButton) {
        let cases = GitVisualStyle.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let style = cases[idx]
        theme.gitVisualStyle = style
        emitChange()
        NotificationCenter.default.post(name: GitStudioWindowController.visualConfigChangedNotification, object: nil)
    }

    @objc private func gitTerminologyModeChanged(_ sender: NSPopUpButton) {
        let cases = GitTerminologyMode.allCases; let idx = sender.indexOfSelectedItem; guard idx >= 0 && idx < cases.count else { return }; let mode = cases[idx]
        theme.gitTerminologyMode = mode
        emitChange()
        NotificationCenter.default.post(name: GitStudioWindowController.visualConfigChangedNotification, object: nil)
    }

    @objc private func toggleGitShowHoverExplanations(_ sender: NSSwitch) {
        theme.gitShowHoverExplanations = (sender.state == .on)
        emitChange()
        NotificationCenter.default.post(name: GitStudioWindowController.visualConfigChangedNotification, object: nil)
    }

    @objc private func beginShortcutRecording(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let action = PrismActionID(rawValue: raw) else { return }
        if recordingAction == action {
            stopShortcutRecording()
            renderSelectedCategory()
            return
        }
        stopShortcutRecording()
        recordingAction = action
        sender.title = L("请按下组合键… (Esc 取消)", "Press shortcut… (Esc to cancel)")
        sender.contentTintColor = .controlAccentColor

        shortcutKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let targetAction = self.recordingAction else { return event }
            if event.keyCode == 53 { // Escape
                self.stopShortcutRecording()
                self.renderSelectedCategory()
                return nil
            }
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard !mods.isEmpty, let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty else {
                NSSound.beep()
                return nil
            }
            let keyChar = String(chars.prefix(1))
            let newShortcut = KeyShortcut(
                key: keyChar,
                command: mods.contains(.command),
                shift: mods.contains(.shift),
                option: mods.contains(.option),
                control: mods.contains(.control)
            )
            self.keybindings.setShortcut(newShortcut, for: targetAction)
            self.keybindings.save()
            self.stopShortcutRecording()
            self.flashSavedFeedback()
            self.renderSelectedCategory()
            return nil
        }
    }

    @objc private func resetAllKeybindings() {
        let alert = NSAlert()
        alert.messageText = L("恢复全部快捷键为默认设置？", "Reset All Shortcuts to Defaults?")
        alert.informativeText = L("将覆盖您自定义的所有快捷键配置，此操作不可撤销。", "Overwrites all custom keyboard shortcuts with Prism defaults. This cannot be undone.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("恢复默认快捷键", "Reset Shortcuts"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        stopShortcutRecording()
        keybindings.resetToDefaults()
        keybindings.save()
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func openKeybindingsFile() {
        keybindings.save()
        NSWorkspace.shared.open(KeybindingConfig.fileURL)
    }

    @objc private func openPluginsDir() {
        NSWorkspace.shared.open(PluginManager.pluginsDirectory)
    }

    @objc private func appLanguageChanged(_ sender: NSPopUpButton) {
        guard let code = sender.selectedItem?.representedObject as? String else { return }
        theme.appLanguage = code
        LocalizationManager.shared.setLanguage(code)
        emitChange()
    }

    @objc private func openLanguagesDir() {
        NSWorkspace.shared.open(LocalizationManager.shared.languagesDirectory)
    }

    @objc private func exportLanguageTemplate() {
        let sources = LocalizationManager.shared.exportableTemplateSources()
        let panel = NSSavePanel()
        panel.title = L("导出完整语言包模板", "Export Full Language Pack Template")
        panel.allowedContentTypes = [.json]

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 38))
        let lbl = NSTextField(labelWithString: L("导出源语言：", "Source Language:"))
        lbl.font = .systemFont(ofSize: 12, weight: .medium)
        lbl.translatesAutoresizingMaskIntoConstraints = false

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.translatesAutoresizingMaskIntoConstraints = false
        var defaultIdx = 0
        for (i, src) in sources.enumerated() {
            popup.addItem(withTitle: src.displayName)
            popup.lastItem?.representedObject = src.code
            if src.code == "en" { defaultIdx = i }
        }
        if popup.numberOfItems > 0 {
            popup.selectItem(at: defaultIdx)
        }
        let initialCode = (popup.selectedItem?.representedObject as? String) ?? "en"
        panel.nameFieldStringValue = "\(initialCode)_template.json"
        popup.target = self
        popup.action = #selector(exportLanguageSourceChanged(_:))

        accessory.addSubview(lbl)
        accessory.addSubview(popup)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: accessory.leadingAnchor, constant: 12),
            lbl.centerYAnchor.constraint(equalTo: accessory.centerYAnchor),
            popup.leadingAnchor.constraint(equalTo: lbl.trailingAnchor, constant: 8),
            popup.trailingAnchor.constraint(equalTo: accessory.trailingAnchor, constant: -12),
            popup.centerYAnchor.constraint(equalTo: accessory.centerYAnchor)
        ])
        panel.accessoryView = accessory
        exportLanguageSavePanel = panel
        exportLanguageSourcePopup = popup

        if panel.runModal() == .OK, let url = panel.url {
            let selectedCode = (popup.selectedItem?.representedObject as? String) ?? "en"
            do {
                try LocalizationManager.shared.exportLanguageTemplate(sourceCode: selectedCode, to: url)
                flashSavedFeedback()
            } catch {
                NSAlert(error: error).runModal()
            }
        }
        exportLanguageSavePanel = nil
        exportLanguageSourcePopup = nil
    }

    @objc private func exportLanguageSourceChanged(_ sender: NSPopUpButton) {
        guard let code = sender.selectedItem?.representedObject as? String else { return }
        exportLanguageSavePanel?.nameFieldStringValue = "\(code)_template.json"
    }

    @objc private func toolbarDisplayModeChanged(_ sender: NSPopUpButton) {
        guard let mode = sender.selectedItem?.representedObject as? String else { return }
        theme.toolbarDisplayMode = mode
        emitChange()
    }

    @objc private func openToolbarCustomization() {
        for w in NSApp.windows where w.toolbar != nil {
            w.makeKeyAndOrderFront(nil)
            w.runToolbarCustomizationPalette(nil)
            break
        }
    }

    @objc private func copyDeveloperEmail() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("nickel9740@gmail.com", forType: .string)
        flashSavedFeedback()
    }

    @objc private func emailDeveloper() {
        if let url = URL(string: "mailto:nickel9740@gmail.com?subject=Prism%20Feedback") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openReleasesPage() {
        if let url = URL(string: "https://github.com/NickeL9740/PrismFileExplorer")?.appendingPathComponent("releases") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openGitHubRepoPage() {
        if let url = URL(string: "https://github.com/NickeL9740/PrismFileExplorer") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAfdianSponsorPage() {
        if let url = URL(string: "https://afdian.com/a/NickeL9740") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Addon 插件中心与 AI Skill 回调
    @objc private func downloadAddonSkillMarkdown() {
        let panel = NSSavePanel()
        panel.title = L("保存 Prism Addon AI Agent Skill 文件", "Save Prism Addon Developer SKILL.md")
        panel.nameFieldStringValue = "SKILL.md"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try PrismAddonSkillGenerator.exportSkillFile(to: url)
            flashSavedFeedback()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func exportAddonSkillFolder() {
        let panel = NSOpenPanel()
        panel.title = L("选择导出 prism-addon-developer Skill 文件夹的目标位置", "Choose Destination for prism-addon-developer Skill Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let dirURL = panel.url else { return }
        do {
            let created = try PrismAddonSkillGenerator.exportSkillDirectory(inside: dirURL)
            flashSavedFeedback()
            let alert = NSAlert()
            alert.messageText = L("已导出 AI Agent Skill 文件夹", "Exported AI Agent Skill Folder")
            alert.informativeText = L("路径：\(created.path)\n可直接放入外部 AI 编程助手的 Skills 目录使用。", "Path: \(created.path)\nReady to place into the Skills directory of your external AI coding assistants.")
            alert.addButton(withTitle: L("好", "OK"))
            alert.runModal()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func copyAddonSkillToClipboard() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(PrismAddonSkillGenerator.generateSkillMarkdown(), forType: .string)
        flashSavedFeedback()
    }

    @objc private func openIOSDeviceManagerFromSettings() {
        onOpenDeviceManager?(0)
    }

    @objc private func openAndroidDeviceManagerFromSettings() {
        onOpenDeviceManager?(2)
    }

    @objc private func installAddonFolderMoved() {
        let panel = NSOpenPanel()
        panel.title = L("选择要安装的 Addon 文件夹（将先安全暂存校验并展示确认弹窗）", "Choose Addon Folder to Install (Staged, Verified, and Confirmed)")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        AppDelegate.presentAddonInstallPrompt(for: folderURL, anchorWindow: self.window) { [weak self] _ in
            guard let self else { return }
            self.flashSavedFeedback()
            self.renderSelectedCategory()
        }
    }

    @objc private func importAddonArchive() {
        let panel = NSOpenPanel()
        panel.title = L("选择 .prismaddon 或 .zip 扩展包", "Choose .prismaddon or .zip Package")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let archiveURL = panel.url else { return }
        AppDelegate.presentAddonInstallPrompt(for: archiveURL, anchorWindow: self.window) { [weak self] _ in
            guard let self else { return }
            self.flashSavedFeedback()
            self.renderSelectedCategory()
        }
    }

    @objc private func refreshInstalledAddons() {
        Task { [weak self] in
            _ = await Task.detached(priority: .userInitiated) {
                PluginManager.shared.reloadPlugins()
            }.value
            self?.renderSelectedCategory()
        }
    }

    @objc private func togglePluginEnabled(_ sender: NSSwitch) {
        guard let id = sender.identifier?.rawValue else { return }
        PluginManager.shared.setPluginEnabled(id, enabled: sender.state == .on)
        flashSavedFeedback()
    }

    @objc private func copyAddonBrewCommand(_ sender: NSButton) {
        guard let cmd = sender.identifier?.rawValue, !cmd.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        let originalTitle = sender.title
        sender.title = L("已复制 ✓", "Copied ✓")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak sender] in
            sender?.title = originalTitle
        }
    }

    @objc private func exportInstalledAddon(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let plugin = PluginManager.shared.plugins(includeDisabled: true).first(where: { $0.id == id }) else { return }
        let panel = NSSavePanel()
        panel.title = L("导出 Addon 分享包", "Export Addon Package")
        panel.nameFieldStringValue = PluginManager.suggestedExportFilename(for: plugin)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        Task { [weak self] in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try PluginManager.shared.exportAddon(plugin, to: destURL)
                }.value
                self?.flashSavedFeedback()
            } catch {
                _ = NSAlert(error: error).runModal()
            }
        }
    }

    @objc private func uninstallInstalledAddon(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let plugin = PluginManager.shared.plugins(includeDisabled: true).first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = L("卸载 Addon「\(plugin.localizedName)」？", "Uninstall Addon \"\(plugin.localizedName)\"?")
        alert.informativeText = L("插件目录将被安全移至废纸篓，随时可还原。", "The plugin folder will be safely moved to Trash and can be restored anytime.")
        alert.addButton(withTitle: L("移至废纸篓", "Move to Trash"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { [weak self] in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try PluginManager.shared.uninstallAddon(plugin)
                }.value
                guard let self else { return }
                self.flashSavedFeedback()
                self.renderSelectedCategory()
            } catch {
                _ = NSAlert(error: error).runModal()
            }
        }
    }

    @objc private func aiToggleHardKillSwitch(_ sender: NSSwitch) {
        do {
            var cfg = try AIAgentConfig.loadStrict()
            cfg.hardKillSwitchEnabled = (sender.state == .on)
            try cfg.saveStrict()
            aiConfig = cfg
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            sender.state = aiConfig.hardKillSwitchEnabled ? .on : .off
            updateAIStatus(L("✗ 保存总闸状态失败：\(error.localizedDescription)", "✗ Failed to save kill switch state: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiProviderPresetChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard AIProviderPreset.allCases.indices.contains(idx) else { return }
        let preset = AIProviderPreset.allCases[idx]
        do {
            var cfg = try AIAgentConfig.loadStrict()
            cfg.provider = preset
            cfg.baseURL = preset.defaultBaseURL
            cfg.model = preset.defaultModel
            try cfg.saveStrict()
            aiConfig = cfg
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            updateAIStatus(L("✗ 切换服务商预设失败：\(error.localizedDescription)", "✗ Failed to switch provider preset: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiModeChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard AIAgentMode.allCases.indices.contains(idx) else { return }
        do {
            var cfg = try AIAgentConfig.loadStrict()
            cfg.mode = AIAgentMode.allCases[idx]
            try cfg.saveStrict()
            aiConfig = cfg
            for wc in AIAssistantWindowController.openWindows {
                wc.refreshStateUI()
            }
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            updateAIStatus(L("✗ 切换运行模式失败：\(error.localizedDescription)", "✗ Failed to switch run mode: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiToggleDeveloperDiagnostics(_ sender: NSSwitch) {
        do {
            var cfg = try AIAgentConfig.loadStrict()
            cfg.showDeveloperTokenDiagnostics = (sender.state == .on)
            try cfg.saveStrict()
            aiConfig = cfg
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            sender.state = aiConfig.showDeveloperTokenDiagnostics ? .on : .off
            updateAIStatus(L("✗ 保存诊断开关失败：\(error.localizedDescription)", "✗ Failed to save diagnostics toggle: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiToggleLiteTool(_ sender: NSButton) {
        guard let toolName = sender.identifier?.rawValue, !toolName.isEmpty else { return }
        do {
            var cfg = try AIAgentConfig.loadStrict()
            var current = cfg.liteModeTools
            if sender.state == .on {
                if !current.contains(toolName) {
                    current.append(toolName)
                }
            } else {
                if current.count <= 1 {
                    sender.state = .on
                    return
                }
                current.removeAll { $0 == toolName }
            }
            cfg.liteModeTools = current
            try cfg.saveStrict()
            aiConfig = cfg
            for wc in AIAssistantWindowController.openWindows {
                wc.refreshStateUI()
            }
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            updateAIStatus(L("✗ 保存极简工具清单失败：\(error.localizedDescription)", "✗ Failed to save Lite tool selection: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiResetLiteToolsToDefault() {
        do {
            var cfg = try AIAgentConfig.loadStrict()
            cfg.liteModeTools = AIAgentOrchestrator.defaultLiteModeTools
            try cfg.saveStrict()
            aiConfig = cfg
            for wc in AIAssistantWindowController.openWindows {
                wc.refreshStateUI()
            }
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            updateAIStatus(L("✗ 重置极简工具失败：\(error.localizedDescription)", "✗ Failed to reset Lite tools: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiSelectAllLiteTools() {
        do {
            var cfg = try AIAgentConfig.loadStrict()
            cfg.liteModeTools = AIAgentOrchestrator.allToolCatalog.map(\.name)
            try cfg.saveStrict()
            aiConfig = cfg
            for wc in AIAssistantWindowController.openWindows {
                wc.refreshStateUI()
            }
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            updateAIStatus(L("✗ 全选极简工具失败：\(error.localizedDescription)", "✗ Failed to select all Lite tools: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    private func readCurrentAIConfigFromFieldsStrict() throws -> AIAgentConfig {
        var cfg = try AIAgentConfig.loadStrict()
        if let base = aiBaseURLField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
            cfg.baseURL = base
        }
        if let model = aiModelComboBox?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            cfg.model = model
        }
        if let key = aiAPIKeyField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) {
            cfg.apiKey = key
        }
        if let rpm = Int(aiRPMField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") {
            cfg.maxRequestsPerMinute = max(0, min(120, rpm))
        }
        if let cd = Double(aiCooldownField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") {
            cfg.minToolCallIntervalSeconds = max(0, min(600, cd))
        }
        if let maxT = Int(aiMaxToolsField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") {
            cfg.maxToolCallsPerTurn = max(1, min(20, maxT))
        }
        return cfg
    }

    private func updateAIStatus(_ text: String, color: NSColor) {
        aiStatusMessage = text
        aiStatusColor = color
        aiStatusLabel?.stringValue = text
        aiStatusLabel?.textColor = color
    }

    @objc private func saveAIConfigAction() {
        do {
            var cfg = try readCurrentAIConfigFromFieldsStrict()
            cfg.syncActiveProfileFromCurrent()
            try cfg.saveStrict()
            aiConfig = cfg
            let profileNote = cfg.activeProfile.map { L("方案「\($0.name)」· ", "Profile \"\($0.name)\" · ") } ?? ""
            updateAIStatus(L("✓ 已加密保存 AI 配置（\(profileNote)\(cfg.model) · \(cfg.rateLimitSummary)）", "✓ Encrypted & saved AI config (\(profileNote)\(cfg.model) · \(cfg.rateLimitSummary))"), color: .systemGreen)
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            updateAIStatus(L("✗ 保存失败：\(error.localizedDescription)", "✗ Save failed: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiToggleRateLimitEnabled(_ sender: NSSwitch) {
        do {
            var cfg = try readCurrentAIConfigFromFieldsStrict()
            cfg.rateLimitEnabled = (sender.state == .on)
            cfg.syncActiveProfileFromCurrent()
            try cfg.saveStrict()
            aiConfig = cfg
            updateAIStatus(
                cfg.rateLimitEnabled
                    ? L("✓ 已开启防封限频保护（\(cfg.rateLimitSummary)）", "✓ Enabled rate-limit guard (\(cfg.rateLimitSummary))")
                    : L("✓ 已关闭防封限频保护（常规 API 全速运行，仍保留 429 自动退避与单轮步数上限）", "✓ Disabled rate-limit guard (full speed; 429 backoff & max-step limits remain active)"),
                color: .systemGreen
            )
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            sender.state = aiConfig.rateLimitEnabled ? .on : .off
            updateAIStatus(L("✗ 保存限频开关失败：\(error.localizedDescription)", "✗ Failed to save rate-limit toggle: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiProfileSelected(_ sender: NSPopUpButton) {
        guard let idStr = sender.selectedItem?.representedObject as? String,
              let id = UUID(uuidString: idStr) else { return }
        do {
            var cfg = try AIAgentConfig.loadStrict()
            guard cfg.applyProfile(id: id) else { return }
            try cfg.saveStrict()
            aiConfig = cfg
            if let p = cfg.activeProfile {
                updateAIStatus(L("✓ 已切换至配置方案「\(p.name)」（\(p.model) · \(cfg.rateLimitSummary)）", "✓ Switched to profile \"\(p.name)\" (\(p.model) · \(cfg.rateLimitSummary))"), color: .systemGreen)
            }
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            updateAIStatus(L("✗ 切换配置方案失败：\(error.localizedDescription)", "✗ Failed to switch profile: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiSaveAsNewProfileAction() {
        let draftCfg: AIAgentConfig
        do {
            draftCfg = try readCurrentAIConfigFromFieldsStrict()
        } catch {
            updateAIStatus(L("✗ 读取现有加密配置失败：\(error.localizedDescription)", "✗ Failed to read encrypted config: \(error.localizedDescription)"), color: .systemRed)
            return
        }
        let alert = NSAlert()
        alert.messageText = L("另存为命名配置方案", "Save As Named Profile")
        alert.informativeText = L("为当前服务商、Base URL、模型、API Key 与限频参数命名（如 Gemini 极速 / GPT-4o / 本地 Ollama），保存后可随时一键切换。", "Name the current provider, Base URL, model, API Key & limits (e.g., Gemini Flash / GPT-4o / Local Ollama).")
        alert.alertStyle = .informational
        alert.addButton(withTitle: L("保存方案", "Save Profile"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = "\(draftCfg.provider.displayName.components(separatedBy: " (").first ?? draftCfg.provider.displayName) · \(draftCfg.model)"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var cfg = draftCfg
        let created = cfg.saveAsNewProfile(name: name)
        do {
            try cfg.saveStrict()
            aiConfig = cfg
            updateAIStatus(L("✓ 已加密保存新配置方案「\(created.name)」（共 \(cfg.savedProfiles.count) 套方案）", "✓ Saved encrypted profile \"\(created.name)\" (\(cfg.savedProfiles.count) total)"), color: .systemGreen)
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            updateAIStatus(L("✗ 保存配置方案失败：\(error.localizedDescription)", "✗ Failed to save profile: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiRenameActiveProfileAction() {
        guard let active = aiConfig.activeProfile else { return }
        let alert = NSAlert()
        alert.messageText = L("重命名配置方案", "Rename Profile")
        alert.informativeText = L("请输入新的方案名称：", "Enter a new profile name:")
        alert.addButton(withTitle: L("确定", "OK"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.stringValue = active.name
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        do {
            var cfg = try readCurrentAIConfigFromFieldsStrict()
            if cfg.renameProfile(id: active.id, newName: newName) {
                try cfg.saveStrict()
                aiConfig = cfg
                updateAIStatus(L("✓ 已将配置方案重命名为「\(newName)」", "✓ Renamed profile to \"\(newName)\""), color: .systemGreen)
                flashSavedFeedback()
                renderSelectedCategory()
            }
        } catch {
            updateAIStatus(L("✗ 重命名配置方案失败：\(error.localizedDescription)", "✗ Failed to rename profile: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiDeleteActiveProfileAction() {
        guard let active = aiConfig.activeProfile else { return }
        let alert = NSAlert()
        alert.messageText = L("删除配置方案「\(active.name)」？", "Delete profile \"\(active.name)\"?")
        alert.informativeText = L("仅从已保存方案列表中移除该预设，当前输入框中的配置不会被清空。", "Removes this preset from the saved list without clearing your current form fields.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("删除", "Delete"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            var cfg = try readCurrentAIConfigFromFieldsStrict()
            if cfg.deleteProfile(id: active.id) {
                try cfg.saveStrict()
                aiConfig = cfg
                updateAIStatus(L("✓ 已删除配置方案「\(active.name)」", "✓ Deleted profile \"\(active.name)\""), color: .systemOrange)
                flashSavedFeedback()
                renderSelectedCategory()
            }
        } catch {
            updateAIStatus(L("✗ 删除配置方案失败：\(error.localizedDescription)", "✗ Failed to delete profile: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func aiFetchModelsAction() {
        do {
            let cfg = try readCurrentAIConfigFromFieldsStrict()
            try cfg.saveStrict()
            aiConfig = cfg
        } catch {
            updateAIStatus(L("✗ 保存当前配置失败（已中止拉取）：\(error.localizedDescription)", "✗ Failed to save config (fetch aborted): \(error.localizedDescription)"), color: .systemRed)
            return
        }
        guard aiConfig.hardKillSwitchEnabled else {
            updateAIStatus(L("已拦截：AI 联网总开关处于关闭状态，请先开启上方「AI 联网总开关」后再拉取模型。", "Blocked: AI Network Switch is OFF. Turn it on above before fetching models."), color: .systemOrange)
            return
        }
        let cfg = aiConfig
        aiFetchModelsBtn?.isEnabled = false
        aiTestConnBtn?.isEnabled = false
        updateAIStatus(L("正在从 \(cfg.baseURL) 拉取可用模型列表…", "Fetching available models from \(cfg.baseURL)…"), color: .secondaryLabelColor)

        aiAsyncTask?.cancel()
        aiAsyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let fetched = try await AIAgentOrchestrator.shared.fetchAvailableModelsWithMetadata(config: cfg)
                let models = fetched.models
                guard !Task.isCancelled else { return }
                var updated = try AIAgentConfig.loadStrict()
                updated.cachedModels = models
                for (k, v) in fetched.contextLimits {
                    updated.cachedModelContextLimits[k] = v
                }
                if !models.contains(updated.model), let first = models.first {
                    updated.model = first
                }
                try updated.saveStrict()
                self.aiConfig = updated

                if let combo = self.aiModelComboBox {
                    combo.removeAllItems()
                    combo.addItems(withObjectValues: models)
                    combo.stringValue = updated.model
                }
                let limitNote = fetched.contextLimits.isEmpty ? "" : L("（含 \(fetched.contextLimits.count) 项上下文窗口元数据）", " (\(fetched.contextLimits.count) context-window entries)")
                self.updateAIStatus(L("✓ 拉取成功：共获取 \(models.count) 个可用模型\(limitNote)，可在上方「模型名称」下拉框直接选择。", "✓ Fetched \(models.count) available models\(limitNote). Select one in the Model Name picker above."), color: .systemGreen)
                self.flashSavedFeedback()
            } catch is CancellationError {
                // ignore
            } catch {
                self.updateAIStatus(L("✗ 拉取模型失败：\(error.localizedDescription)", "✗ Failed to fetch models: \(error.localizedDescription)"), color: .systemRed)
            }
            self.aiFetchModelsBtn?.isEnabled = true
            self.aiTestConnBtn?.isEnabled = true
        }
    }

    @objc private func aiTestConnectionAndToolsAction() {
        do {
            let cfg = try readCurrentAIConfigFromFieldsStrict()
            try cfg.saveStrict()
            aiConfig = cfg
        } catch {
            updateAIStatus(L("✗ 保存当前配置失败（已中止测试）：\(error.localizedDescription)", "✗ Failed to save config (test aborted): \(error.localizedDescription)"), color: .systemRed)
            return
        }
        guard aiConfig.hardKillSwitchEnabled else {
            updateAIStatus(L("已拦截：AI 联网总开关处于关闭状态，请先开启上方「AI 联网总开关」后再测试连接与工具调用。", "Blocked: AI Network Switch is OFF. Turn it on above before testing connection."), color: .systemOrange)
            return
        }
        let cfg = aiConfig
        let probeDir = FileManager.default.homeDirectoryForCurrentUser
        aiFetchModelsBtn?.isEnabled = false
        aiTestConnBtn?.isEnabled = false
        updateAIStatus(L("正在测试 API 连通性与本地 Addon 工具调用（inspect_directory）…", "Testing API connectivity & local Addon tool call (inspect_directory)…"), color: .secondaryLabelColor)

        aiAsyncTask?.cancel()
        aiAsyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await AIAgentOrchestrator.shared.testConnectionAndTools(
                    config: cfg,
                    currentDirectory: probeDir
                ) { [weak self] stepText in
                    Task { @MainActor in
                        self?.updateAIStatus(L("自检中：\(stepText)", "Testing: \(stepText)"), color: .secondaryLabelColor)
                    }
                }
                guard !Task.isCancelled else { return }
                switch result.status {
                case .passed:
                    self.updateAIStatus("✓ \(result.summary)", color: .systemGreen)
                case .partialNoToolCall:
                    self.updateAIStatus("⚠ \(result.summary)", color: .systemOrange)
                case .failed:
                    self.updateAIStatus("✗ \(result.summary)", color: .systemRed)
                }
            } catch is CancellationError {
                // ignore
            } catch {
                self.updateAIStatus(L("✗ 测试失败：\(error.localizedDescription)", "✗ Test failed: \(error.localizedDescription)"), color: .systemRed)
            }
            self.aiFetchModelsBtn?.isEnabled = true
            self.aiTestConnBtn?.isEnabled = true
        }
    }

    @objc private func installBuiltInAIAddonAction() {
        do {
            let manifest = try PrismBuiltInAIAddonInstaller.installOrUpdate()
            flashSavedFeedback()
            renderSelectedCategory()
            let alert = NSAlert()
            alert.messageText = L("已安装 AI Agent Addon：\(manifest.name)", "Installed AI Agent Addon: \(manifest.name)")
            alert.informativeText = L("已写入 Container/Plugins/\(manifest.id)，内置 4 套 Agent Skills 与本地工具脚本，并支持独立权限管控。", "Installed to Container/Plugins/\(manifest.id) with 4 built-in Agent Skills, local tools, and per-folder permission controls.")
            alert.addButton(withTitle: L("好", "OK"))
            alert.runModal()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func addonSubTabChanged(_ sender: NSSegmentedControl) {
        if let tab = AddonSubTab(rawValue: sender.selectedSegment) {
            selectedAddonSubTab = tab
            renderSelectedCategory()
        }
    }

    @objc private func jumpToAddonSubTab(_ sender: NSButton) {
        if let tab = AddonSubTab(rawValue: sender.tag) {
            selectedAddonSubTab = tab
            renderSelectedCategory()
        }
    }

    @objc private func openSmartVisualClassifyFromSettings() {
        onOpenSmartVisualClassify?()
    }

    private func updateVisionStatus(_ text: String, color: NSColor) {
        visionStatusMessage = text
        visionStatusColor = color
        visionStatusLabel?.stringValue = text
        visionStatusLabel?.textColor = color
    }

    @objc private func visionImportLocalEngineAction() {
        let panel = NSOpenPanel()
        panel.title = L("选择已有的离线视觉分类引擎目录（需包含 models/ 与 .venv/）", "Choose Offline Vision Engine Folder (with models/ & .venv/)")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        updateVisionStatus(L("正在后台导入离线视觉引擎（包含模型与虚拟环境）…", "Importing offline vision engine (models & virtualenv) in background…"), color: .secondaryLabelColor)
        Task.detached(priority: .userInitiated) {
            let result: Result<VisionAddonStatus, Error>
            do {
                let st = try VisionAddonBridge.importFromLocalEngine(sourceDirectory: url)
                _ = PluginManager.shared.reloadPlugins()
                result = .success(st)
            } catch {
                result = .failure(error)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                switch result {
                case .success(let st):
                    self.updateVisionStatus(L("✓ 导入成功：当前激活模型 \(st.activeModelDisplayName)", "✓ Imported successfully: active model \(st.activeModelDisplayName)"), color: .systemGreen)
                    self.flashSavedFeedback()
                    self.renderSelectedCategory()
                case .failure(let error):
                    self.updateVisionStatus(L("✗ 导入失败：\(error.localizedDescription)", "✗ Import failed: \(error.localizedDescription)"), color: .systemRed)
                    NSAlert(error: error).runModal()
                }
            }
        }
    }

    @objc private func visionOpenDirectoryAction() {
        let dir = VisionAddonBridge.addonDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func visionUninstallAction() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("零残留卸载离线 GPU 视觉分类插件？", "Cleanly Uninstall Offline GPU Vision Addon?")
        alert.informativeText = L("将直接删除独立插件目录（包括内部虚拟环境、模型权重与记忆库），不会触碰你的原始截图或照片。", "Removes the standalone addon folder (virtualenv, model weights & memory DB). Your photos and screenshots are untouched.")
        alert.addButton(withTitle: L("彻底卸载", "Uninstall"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        updateVisionStatus(L("正在后台清理插件目录…", "Removing addon directory in background…"), color: .secondaryLabelColor)
        Task.detached(priority: .userInitiated) {
            let result: Result<Void, Error>
            do {
                try VisionAddonBridge.uninstallAddon()
                _ = PluginManager.shared.reloadPlugins()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                switch result {
                case .success:
                    self.updateVisionStatus(L("已零残留卸载离线 GPU 视觉分类插件。", "Offline GPU Vision addon uninstalled cleanly."), color: .secondaryLabelColor)
                    self.flashSavedFeedback()
                    self.renderSelectedCategory()
                case .failure(let error):
                    NSAlert(error: error).runModal()
                }
            }
        }
    }

    @objc private func visionSwitchModelAction(_ sender: NSButton) {
        guard let modelID = sender.identifier?.rawValue else { return }
        do {
            try VisionAddonBridge.setActiveModel(modelID)
            let name = VisionModelOption.preset(for: modelID)?.displayName ?? modelID
            updateVisionStatus(L("✓ 已切换当前视觉模型为：\(name)", "✓ Switched active vision model to: \(name)"), color: .systemGreen)
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            updateVisionStatus(L("✗ 切换模型失败：\(error.localizedDescription)", "✗ Failed to switch model: \(error.localizedDescription)"), color: .systemRed)
        }
    }

    @objc private func visionDownloadPresetModelAction(_ sender: NSButton) {
        guard let modelID = sender.identifier?.rawValue else { return }
        startVisionModelDownload(modelID: modelID)
    }

    @objc private func visionDownloadCustomModelAction() {
        let raw = visionCustomModelField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty, raw.contains("/") else {
            updateVisionStatus(L("请输入有效的 HuggingFace 模型 ID（例如 google/siglip2-so400m-patch14-384）。", "Enter a valid HuggingFace model ID (e.g., google/siglip2-so400m-patch14-384)."), color: .systemOrange)
            return
        }
        startVisionModelDownload(modelID: raw)
    }

    private func startVisionModelDownload(modelID: String) {
        guard !visionIsDownloading else { return }
        let mirror = VisionAddonBridge.loadConfig().hfMirrorEndpoint
        let token = ToolLocator.ProcessCancelToken()
        visionDownloadCancelToken = token
        visionIsDownloading = true
        updateVisionStatus(L("正在联网拉取模型 \(modelID)（可随时点击取消）…", "Downloading model \(modelID) (cancelable anytime)…"), color: .secondaryLabelColor)
        renderSelectedCategory()

        let reportProgress: @Sendable (String) -> Void = { [weak self] line in
            Task { @MainActor in
                self?.updateVisionStatus(line, color: .secondaryLabelColor)
            }
        }
        visionDownloadTask?.cancel()
        visionDownloadEpoch += 1
        let dlEpoch = visionDownloadEpoch
        visionDownloadTask = Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                VisionAddonBridge.downloadModel(
                    modelID: modelID,
                    mirrorEndpoint: mirror,
                    cancelToken: token,
                    onProgress: reportProgress
                )
            }.value
            guard let self, self.visionDownloadEpoch == dlEpoch else { return }
            self.visionIsDownloading = false
            self.visionDownloadCancelToken = nil
            self.visionDownloadTask = nil
            _ = PluginManager.shared.reloadPlugins()
            if res.ok {
                self.updateVisionStatus("✓ \(res.message)", color: .systemGreen)
                self.flashSavedFeedback()
            } else {
                self.updateVisionStatus("✗ \(res.message)", color: .systemRed)
            }
            self.renderSelectedCategory()
        }
    }

    @objc private func visionCancelDownloadAction() {
        visionDownloadCancelToken?.cancel()
        visionDownloadTask?.cancel()
        visionIsDownloading = false
        updateVisionStatus(L("已取消模型下载。", "Model download canceled."), color: .systemOrange)
        renderSelectedCategory()
    }

    @objc private func visionDeleteModelAction(_ sender: NSButton) {
        guard let modelID = sender.identifier?.rawValue else { return }
        let displayName = VisionModelOption.preset(for: modelID)?.displayName ?? modelID
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("删除模型「\(displayName)」？", "Delete model \"\(displayName)\"?")
        alert.informativeText = L("将移除该模型的本地权重与对应视觉记忆文件以释放磁盘空间，后续随时可重新下载。", "Removes local weights and vision memory for this model to free disk space. You can re-download it anytime.")
        alert.addButton(withTitle: L("删除", "Delete"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try VisionAddonBridge.deleteDownloadedModel(modelID)
            updateVisionStatus(L("已删除模型：\(displayName)", "Deleted model: \(displayName)"), color: .secondaryLabelColor)
            flashSavedFeedback()
            renderSelectedCategory()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func visionToggleHFMirror(_ sender: NSSwitch) {
        var cfg = VisionAddonBridge.loadConfig()
        cfg.hfMirrorEndpoint = (sender.state == .on) ? "https://hf-mirror.com" : ""
        try? VisionAddonBridge.saveConfig(cfg)
        flashSavedFeedback()
    }

    @objc private func openAIAssistantFromSettings() {
        onOpenAIAssistant?()
    }

    @objc private func pluginPermissionLevelChanged(_ sender: NSPopUpButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let idx = sender.indexOfSelectedItem
        guard AddonPermissionLevel.allCases.indices.contains(idx) else { return }
        let newLevel = AddonPermissionLevel.allCases[idx]
        var policy = PluginManager.shared.permissionPolicy(for: id)
        policy.level = newLevel
        policy.allowCreateAddons = (newLevel == .unrestricted)
        policy.allowNetwork = (newLevel != .readOnly)
        PluginManager.shared.setPermissionPolicy(policy, for: id)
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func pickPluginAllowedDirectory(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let panel = NSOpenPanel()
        panel.title = L("添加该 Addon 允许访问的目录", "Add Allowed Folder for This Addon")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        var policy = PluginManager.shared.permissionPolicy(for: id)
        for u in panel.urls {
            let p = u.standardizedFileURL.path
            if !policy.allowedDirectories.contains(p) {
                policy.allowedDirectories.append(p)
            }
        }
        PluginManager.shared.setPermissionPolicy(policy, for: id)
        flashSavedFeedback()
        renderSelectedCategory()
    }

    @objc private func copyDiagnosticsInfo() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ThemeConfig.appVersion
        let build = info?["CFBundleVersion"] as? String ?? "1"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let gpu = PerformanceEngine.shared.isMetalAvailable ? PerformanceEngine.shared.gpuDeviceName : "CPU"
        let text = "Prism v\(version) (Build \(build)) | Developer: NickeL9740 (nickel9740@gmail.com) | macOS \(os) | GPU: \(gpu)"
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        flashSavedFeedback()
    }

    // MARK: - 独立「壁纸与背景」标签页（全局壁纸取景 + 分目录动态壁纸 + 幻灯片轮播 + 规则管理）
    private func renderWallpaperManager() {
        // 卡片 1：全局壁纸、取景与玻璃质感
        let pickWall = NSButton(title: L("选择壁纸…", "Choose Wallpaper…"), target: self, action: #selector(pickWallpaper))
        let clearWall = NSButton(title: L("清除", "Clear"), target: self, action: #selector(clearWallpaper))
        clearWall.isEnabled = (theme.wallpaperPath != nil)
        let resetWallFraming = NSButton(title: L("重置居中", "Reset Center"), target: self, action: #selector(resetWallpaperFraming))

        let wallSubtitle: String
        if let p = theme.wallpaperPath, !p.isEmpty {
            wallSubtitle = URL(fileURLWithPath: p).lastPathComponent
        } else {
            wallSubtitle = L("未设置自定义壁纸（窗口默认保持微透质感）", "No custom wallpaper set (window uses subtle frosted glass)")
        }

        let previewBlock = NSStackView()
        previewBlock.orientation = .vertical
        previewBlock.alignment = .leading
        previewBlock.spacing = 8

        let previewFrame = PrismWallpaperView(frame: NSRect(x: 0, y: 0, width: 340, height: 168))
        previewFrame.translatesAutoresizingMaskIntoConstraints = false
        previewFrame.widthAnchor.constraint(equalToConstant: 340).isActive = true
        previewFrame.heightAnchor.constraint(equalToConstant: 168).isActive = true
        previewFrame.wantsLayer = true
        previewFrame.layer?.cornerRadius = 8
        previewFrame.layer?.borderWidth = 1
        previewFrame.layer?.borderColor = NSColor.separatorColor.cgColor
        previewFrame.layer?.masksToBounds = true
        previewFrame.isInteractiveCropEnabled = true
        previewFrame.fillMode = theme.wallpaperFillMode
        previewFrame.zoom = CGFloat(theme.wallpaperZoom)
        previewFrame.focusX = CGFloat(theme.wallpaperFocusX)
        previewFrame.focusY = CGFloat(theme.wallpaperFocusY)
        if let p = theme.wallpaperPath, FileManager.default.fileExists(atPath: p) {
            previewFrame.image = NSImage(contentsOfFile: p)
        }
        previewFrame.onFocusChanged = { [weak self] fx, fy in
            guard let self else { return }
            self.theme.wallpaperFocusX = fx
            self.theme.wallpaperFocusY = fy
            self.wallpaperFocusXSlider?.doubleValue = fx
            self.wallpaperFocusYSlider?.doubleValue = fy
            self.wallpaperFocusXValueLabel?.stringValue = "\(Int(round(fx * 100)))%"
            self.wallpaperFocusYValueLabel?.stringValue = "\(Int(round(fy * 100)))%"
            self.emitChange()
        }
        wallpaperCropPreview = previewFrame

        let anchorStack = NSStackView()
        anchorStack.orientation = .horizontal
        anchorStack.spacing = 6
        let anchors: [(String, Int)] = [
            (L("居中", "Center"), 0),
            (L("顶部人物", "Top Focus"), 1),
            (L("底部", "Bottom"), 2),
            (L("左侧", "Left"), 3),
            (L("右侧", "Right"), 4)
        ]
        for (t, tagVal) in anchors {
            let b = NSButton(title: t, target: self, action: #selector(wallpaperAnchorPreset(_:)))
            b.tag = tagVal
            b.bezelStyle = .recessed
            b.controlSize = .small
            anchorStack.addArrangedSubview(b)
        }
        let previewHint = NSTextField(labelWithString: L("在预览框内按住鼠标左键拖动可自由调整视觉焦点，窗口缩放时始终优先保留该区域。", "Drag inside the preview to set the focal point kept prioritized when resizing."))
        previewHint.font = .systemFont(ofSize: 11)
        previewHint.textColor = .secondaryLabelColor
        previewHint.lineBreakMode = .byTruncatingTail

        previewBlock.addArrangedSubview(previewFrame)
        previewBlock.addArrangedSubview(anchorStack)
        previewBlock.addArrangedSubview(previewHint)

        let fillPopup = makePopup(
            items: WallpaperFillMode.allCases.map(\.localizedName),
            selectedTitle: theme.wallpaperFillMode.localizedName,
            action: #selector(wallpaperFillModeChanged(_:))
        )

        let (zoomRow, _, zoomLbl) = makeSliderRow(
            title: L("壁纸放大倍率", "Wallpaper Zoom"),
            subtitle: L("放大局部构图以突出主体", "Zoom in to emphasize the main subject"),
            value: theme.wallpaperZoom,
            min: 1.0,
            max: 2.5,
            valueText: String(format: "%.2f×", theme.wallpaperZoom),
            action: #selector(wallpaperZoomChanged(_:))
        )
        wallpaperZoomValueLabel = zoomLbl

        let (fxRow, fxSlider, fxLbl) = makeSliderRow(
            title: L("水平取景偏移", "Horizontal Focal Offset"),
            value: theme.wallpaperFocusX,
            min: 0.0,
            max: 1.0,
            valueText: "\(Int(round(theme.wallpaperFocusX * 100)))%",
            action: #selector(wallpaperFocusXChanged(_:))
        )
        wallpaperFocusXSlider = fxSlider
        wallpaperFocusXValueLabel = fxLbl

        let (fyRow, fySlider, fyLbl) = makeSliderRow(
            title: L("垂直取景偏移", "Vertical Focal Offset"),
            value: theme.wallpaperFocusY,
            min: 0.0,
            max: 1.0,
            valueText: "\(Int(round(theme.wallpaperFocusY * 100)))%",
            action: #selector(wallpaperFocusYChanged(_:))
        )
        wallpaperFocusYSlider = fySlider
        wallpaperFocusYValueLabel = fyLbl

        let (wallOpRow, _, wallOpLbl) = makeSliderRow(
            title: L("壁纸显示透明度", "Wallpaper Opacity"),
            value: theme.wallpaperOpacity,
            min: 0.05,
            max: 0.85,
            valueText: "\(Int(round(theme.wallpaperOpacity * 100)))%",
            action: #selector(wallOpacityChanged(_:))
        )
        wallpaperOpacityValueLabel = wallOpLbl

        let (glassOpRow, _, glassOpLbl) = makeSliderRow(
            title: L("毛玻璃层不透明度", "Frosted Glass Opacity"),
            subtitle: L("调高可增强文件文字可读性", "Increase for stronger file text contrast"),
            value: theme.glassOpacity,
            min: 0.25,
            max: 1.0,
            valueText: "\(Int(round(theme.glassOpacity * 100)))%",
            action: #selector(glassOpacityChanged(_:))
        )
        glassOpacityValueLabel = glassOpLbl

        addCard(
            title: L("全局壁纸、取景与玻璃质感", "Global Wallpaper, Framing & Glass"),
            rows: [
                makeSwitchRow(
                    title: L("启用窗口壁纸", "Enable Window Wallpaper"),
                    subtitle: L("壁纸总开关：关闭后立即隐藏全局与分目录壁纸，但保留已选壁纸路径和规则，随时可重新开启", "Master switch: hides global and per-folder wallpapers while keeping saved paths and rules"),
                    isOn: theme.wallpaperEnabled,
                    action: #selector(toggleWallpaperEnabled(_:))
                ),
                makeActionRow(title: L("背景壁纸", "Background Wallpaper"), subtitle: wallSubtitle, buttons: [pickWall, clearWall, resetWallFraming]),
                previewBlock,
                makeControlRow(title: L("壁纸适配模式", "Wallpaper Fill Mode"), control: fillPopup),
                zoomRow,
                fxRow,
                fyRow,
                wallOpRow,
                glassOpRow,
                makeSwitchRow(
                    title: L("使用壁纸时隔绝窗口背面穿透", "Block Behind-Window Bleed with Wallpaper"),
                    subtitle: L("默认开启：防止背后桌面或其他窗口与自定义壁纸糊在一起；无壁纸时自动保持微透", "Recommended: prevents desktop/windows from bleeding through custom wallpaper"),
                    isOn: theme.blockBehindWindowWithWallpaper,
                    action: #selector(toggleBlockBehindWindowWithWallpaper(_:))
                )
            ]
        )

        // 卡片 2：分目录动态壁纸与存储策略
        let storagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for mode in WallpaperStorageMode.allCases {
            storagePopup.addItem(withTitle: mode.displayName)
        }
        if let idx = WallpaperStorageMode.allCases.firstIndex(of: theme.wallpaperStorageMode) {
            storagePopup.selectItem(at: idx)
        }
        storagePopup.target = self
        storagePopup.action = #selector(wpStorageModeChanged(_:))

        let cacheStats = DirectoryWallpaperService.shared.cacheDiskUsage()
        let cacheSizeStr = ByteCountFormatter.string(fromByteCount: cacheStats.bytes, countStyle: .file)
        let clearAllCacheBtn = NSButton(title: L("一键清理壁纸缓存", "Clear Cache"), target: self, action: #selector(wpClearAllCache))
        clearAllCacheBtn.bezelStyle = .rounded
        let pruneOrphanBtn = NSButton(title: L("清理孤立缓存", "Prune Orphans"), target: self, action: #selector(wpPruneOrphanCache))
        pruneOrphanBtn.bezelStyle = .rounded
        let revealCacheBtn = NSButton(title: L("打开缓存目录", "Open Cache Folder"), target: self, action: #selector(wpOpenCacheFolder))
        revealCacheBtn.bezelStyle = .rounded

        addCard(
            title: L("分目录动态壁纸与存储策略", "Per-Folder Dynamic Wallpapers & Storage"),
            subtitle: L(
                "开启后每个目录可拥有不同背景，并严格遵循「本目录规则 > 最近母目录向下继承 > 默认取首张图片 > 全局壁纸/幻灯片」优先级。",
                "Give each folder its own backdrop. Precedence: Folder Rule > Nearest Parent Inheritance > Auto First Image > Global Wallpaper / Slideshow."
            ),
            rows: [
                makeSwitchRow(
                    title: L("启用分目录动态壁纸与母目录向下继承", "Enable Per-Folder Wallpapers & Parent Inheritance"),
                    subtitle: L(
                        "手动设置过母目录壁纸后，旗下未单独设置的所有子目录自动沿用该壁纸；下级子目录若另行设置则从该层起接管",
                        "Subfolders without their own rule inherit the nearest parent's wallpaper; a subfolder rule overrides from that level down."
                    ),
                    isOn: theme.enablePerDirectoryWallpapers,
                    action: #selector(wpTogglePerDirectory(_:))
                ),
                makeSwitchRow(
                    title: L("未手动设置规则的目录默认取首张图片作为背景", "Auto-Use First Local Image When Unset"),
                    subtitle: L(
                        "进入任何未配置规则（且无母目录继承）的目录时，自动将找到的第一张本地照片设为背景图",
                        "Automatically use the first local photo found in any folder without a rule or inherited parent wallpaper."
                    ),
                    isOn: theme.autoUseFirstImageWhenUnset,
                    action: #selector(wpToggleAutoFirstPhoto(_:))
                ),
                makeControlRow(
                    title: L("壁纸存储方式", "Wallpaper Storage Mode"),
                    subtitle: L(
                        "「实时引用」省磁盘空间；「缓存至软件容器」会把指定壁纸去重拷贝到软件数据目录，原图删除或拔出移动硬盘后依然正常显示",
                        "\"Live Reference\" saves disk space; \"Cache in App Container\" deduplicates copies locally so wallpapers survive deleted files or ejected drives."
                    ),
                    control: storagePopup
                ),
                makeActionRow(
                    title: L("壁纸容器缓存管理", "Wallpaper Container Cache"),
                    subtitle: L(
                        "当前容器已占用：\(cacheSizeStr)（共 \(cacheStats.fileCount) 张缓存图）",
                        "Container usage: \(cacheSizeStr) (\(cacheStats.fileCount) cached images)"
                    ),
                    buttons: [clearAllCacheBtn, pruneOrphanBtn, revealCacheBtn]
                )
            ]
        )

        // 卡片 3：全局幻灯片壁纸
        let chooseSlideDirBtn = NSButton(title: L("选择图库文件夹…", "Choose Folder…"), target: self, action: #selector(wpChooseGlobalSlideshowFolder))
        chooseSlideDirBtn.bezelStyle = .rounded
        let nextSlideBtn = NSButton(title: L("立即下一张", "Next Now"), target: self, action: #selector(wpTriggerNextSlideshow))
        nextSlideBtn.bezelStyle = .rounded

        let intervalOptions: [(String, Double)] = [
            (L("5 秒", "5 sec"), 5),
            (L("15 秒", "15 sec"), 15),
            (L("30 秒", "30 sec"), 30),
            (L("1 分钟", "1 min"), 60),
            (L("3 分钟", "3 min"), 180),
            (L("5 分钟", "5 min"), 300),
            (L("15 分钟", "15 min"), 900)
        ]
        let intervalPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for opt in intervalOptions {
            intervalPopup.addItem(withTitle: opt.0)
            intervalPopup.lastItem?.tag = Int(opt.1)
        }
        let safeInterval = theme.globalSlideshowIntervalSeconds.isFinite
            ? min(86400.0, max(2.0, theme.globalSlideshowIntervalSeconds))
            : 15.0
        let curSec = Int(safeInterval)
        if let matchIdx = intervalOptions.firstIndex(where: { Int($0.1) == curSec }) {
            intervalPopup.selectItem(at: matchIdx)
        } else {
            intervalPopup.selectItem(at: 1)
        }
        intervalPopup.target = self
        intervalPopup.action = #selector(wpGlobalIntervalChanged(_:))

        let slideFolderDisplay = theme.globalSlideshowFolderPath.flatMap { $0.isEmpty ? nil : $0 } ?? L("尚未选择幻灯片图库目录", "No slideshow folder selected")

        addCard(
            title: L("全局幻灯片壁纸（默认轮播）", "Global Wallpaper Slideshow"),
            subtitle: L(
                "当当前目录未匹配到目录规则与自动首图时，自动从指定图库目录平滑轮播壁纸（右键目录也可为单个或多个目录开启独立幻灯片）。",
                "Smoothly cycles wallpapers from a folder when no per-folder rule or auto first image applies (right-click folders for per-folder slideshows)."
            ),
            rows: [
                makeSwitchRow(
                    title: L("启用全局幻灯片壁纸", "Enable Global Wallpaper Slideshow"),
                    subtitle: L(
                        "自动平滑淡入淡出切换壁纸；窗口隐藏时自动暂停定时器以节省功耗",
                        "Crossfades wallpapers automatically and pauses the timer when the window is hidden."
                    ),
                    isOn: theme.globalWallpaperSlideshowEnabled,
                    action: #selector(wpToggleGlobalSlideshow(_:))
                ),
                makeActionRow(
                    title: L("全局幻灯片图库目录", "Slideshow Source Folder"),
                    subtitle: slideFolderDisplay,
                    isMonospacedSubtitle: true,
                    buttons: [chooseSlideDirBtn, nextSlideBtn]
                ),
                makeControlRow(
                    title: L("轮播切换间隔", "Slideshow Interval"),
                    subtitle: L(
                        "同样作为右键新建目录幻灯片规则时的默认轮播间隔",
                        "Also used as the default interval for new per-folder slideshow rules."
                    ),
                    control: intervalPopup
                ),
                makeSwitchRow(
                    title: L("随机顺序播放", "Shuffle Order"),
                    subtitle: L(
                        "关闭后按文件名自然顺序依次轮播",
                        "When off, plays images in natural filename order."
                    ),
                    isOn: theme.globalSlideshowShuffle,
                    action: #selector(wpToggleGlobalSlideshowShuffle(_:))
                ),
                makeSwitchRow(
                    title: L("包含子目录中的图片", "Include Subfolder Images"),
                    subtitle: L(
                        "递归扫描所选图库下最多 4 层子目录内的照片（自动跳过 iCloud 未下载文件）",
                        "Recursively scans up to 4 subfolder levels (automatically skips undownloaded iCloud files)."
                    ),
                    isOn: theme.globalSlideshowIncludeSubfolders,
                    action: #selector(wpToggleGlobalSlideshowSubfolders(_:))
                )
            ]
        )

        // 卡片 4：已配置的目录壁纸规则管理
        let addDirsBtn = NSButton(title: L("+ 批量添加目录规则…", "+ Batch Add Rules…"), target: self, action: #selector(wpAddDirectoryRules))
        addDirsBtn.bezelStyle = .rounded
        addDirsBtn.contentTintColor = .controlAccentColor
        let pruneInvalidBtn = NSButton(title: L("清理失效规则", "Prune Invalid"), target: self, action: #selector(wpPruneInvalidRules))
        pruneInvalidBtn.bezelStyle = .rounded
        let clearAllRulesBtn = NSButton(title: L("一键清空全部规则", "Clear All Rules"), target: self, action: #selector(wpClearAllRules))
        clearAllRulesBtn.bezelStyle = .rounded

        var ruleRows: [NSView] = [
            makeActionRow(
                title: L("已配置目录规则（共 \(theme.directoryWallpaperRules.count) 条）", "Configured Folder Rules (\(theme.directoryWallpaperRules.count))"),
                subtitle: L(
                    "支持在文件视图中多选多个文件夹后右键「个性化 → 壁纸与动态背景」批量设置，所有规则均随 JSON 配置导出/导入共享",
                    "Multi-select folders in any view and right-click Personalize → Wallpaper & Dynamic Backdrop to batch configure; included in JSON backups."
                ),
                buttons: [addDirsBtn, pruneInvalidBtn, clearAllRulesBtn]
            )
        ]

        if theme.directoryWallpaperRules.isEmpty {
            let emptyLabel = NSTextField(labelWithString: L(
                "暂无手动配置的目录壁纸规则。你可以点击上方「+ 批量添加目录规则…」，或在任意图片/目录右键「个性化 → 壁纸与动态背景」一键设定。",
                "No custom folder wallpaper rules yet. Click \"+ Batch Add Rules…\" above, or right-click any image or folder → Personalize → Wallpaper & Dynamic Backdrop."
            ))
            emptyLabel.font = .systemFont(ofSize: 12)
            emptyLabel.textColor = .secondaryLabelColor
            emptyLabel.lineBreakMode = .byWordWrapping
            emptyLabel.maximumNumberOfLines = 3
            ruleRows.append(emptyLabel)
        } else {
            for (idx, rule) in theme.directoryWallpaperRules.enumerated() {
                let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
                modePopup.controlSize = .small
                for m in DirectoryWallpaperMode.allCases {
                    modePopup.addItem(withTitle: m.displayName)
                }
                if let mIdx = DirectoryWallpaperMode.allCases.firstIndex(of: rule.mode) {
                    modePopup.selectItem(at: mIdx)
                }
                modePopup.tag = idx
                modePopup.target = self
                modePopup.action = #selector(wpRuleModeChanged(_:))

                let inheritBtn = NSButton(
                    title: rule.inheritToSubdirectories ? L("继承子目录: 开", "Subfolders: On") : L("仅本目录", "Folder Only"),
                    target: self,
                    action: #selector(wpToggleRuleInherit(_:))
                )
                inheritBtn.bezelStyle = .rounded
                inheritBtn.controlSize = .small
                inheritBtn.tag = idx

                let delBtn = NSButton(title: L("移除", "Remove"), target: self, action: #selector(wpRemoveRule(_:)))
                delBtn.bezelStyle = .rounded
                delBtn.controlSize = .small
                delBtn.tag = idx

                let controlsStack = NSStackView(views: [modePopup, inheritBtn, delBtn])
                controlsStack.orientation = .horizontal
                controlsStack.spacing = 6

                let folderName = URL(fileURLWithPath: rule.directoryPath).lastPathComponent
                let titleText = "\(folderName)  —  \(rule.sourceSummary)"
                ruleRows.append(makeControlRow(
                    title: titleText,
                    subtitle: rule.directoryPath,
                    isMonospacedSubtitle: true,
                    control: controlsStack
                ))
            }
        }

        addCard(
            title: L("目录独立壁纸与向下继承规则表", "Per-Folder Wallpaper & Inheritance Rules"),
            subtitle: L(
                "下方规则支持即时切换模式、开关向下继承或单独移除；所有修改立即实时生效。",
                "Switch modes, toggle subfolder inheritance, or remove individual rules below; changes apply immediately."
            ),
            rows: ruleRows
        )
    }

    @objc private func wpTogglePerDirectory(_ sender: NSSwitch) {
        theme.enablePerDirectoryWallpapers = (sender.state == .on)
        emitChange()
    }

    @objc private func wpToggleAutoFirstPhoto(_ sender: NSSwitch) {
        theme.autoUseFirstImageWhenUnset = (sender.state == .on)
        emitChange()
    }

    @objc private func wpStorageModeChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard DirectoryWallpaperMode.allCases.count > 0,
              WallpaperStorageMode.allCases.indices.contains(idx) else { return }
        let newMode = WallpaperStorageMode.allCases[idx]
        theme.wallpaperStorageMode = newMode
        if newMode == .managedContainer {
            // 切换到容器托管模式时，自动为已有固定图片规则补全去重容器缓存
            for i in theme.directoryWallpaperRules.indices {
                if theme.directoryWallpaperRules[i].mode == .fixedImage,
                   let imgPath = theme.directoryWallpaperRules[i].imagePath,
                   !imgPath.isEmpty,
                   theme.directoryWallpaperRules[i].cachedContainerFilename == nil {
                    theme.directoryWallpaperRules[i].cachedContainerFilename =
                        DirectoryWallpaperService.shared.cacheImageToContainer(from: URL(fileURLWithPath: imgPath))
                }
            }
        }
        emitChange()
        renderSelectedCategory()
    }

    @objc private func wpClearAllCache() {
        let removed = DirectoryWallpaperService.shared.clearAllCachedWallpapers()
        updateTheme { cfg in
            for i in cfg.directoryWallpaperRules.indices {
                cfg.directoryWallpaperRules[i].cachedContainerFilename = nil
            }
        }
        renderSelectedCategory()
        let alert = NSAlert()
        alert.messageText = L("壁纸缓存已清理", "Wallpaper Cache Cleared")
        alert.informativeText = L("已从软件容器移除 \(removed) 张缓存壁纸图片。", "Removed \(removed) cached wallpaper images from the app container.")
        alert.runModal()
    }

    @objc private func wpPruneOrphanCache() {
        let referenced = Set(theme.directoryWallpaperRules.compactMap(\.cachedContainerFilename))
        let removed = DirectoryWallpaperService.shared.pruneOrphanedCachedWallpapers(referencedFilenames: referenced)
        renderSelectedCategory()
        let alert = NSAlert()
        alert.messageText = L("孤立缓存清理完成", "Orphaned Cache Pruned")
        alert.informativeText = L("已清理 \(removed) 张未被任何规则引用的孤立缓存壁纸。", "Removed \(removed) unreferenced cached wallpaper images.")
        alert.runModal()
    }

    @objc private func wpOpenCacheFolder() {
        let url = DirectoryWallpaperService.cacheDirectoryURL
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func wpToggleGlobalSlideshow(_ sender: NSSwitch) {
        theme.globalWallpaperSlideshowEnabled = (sender.state == .on)
        emitChange()
    }

    @objc private func wpChooseGlobalSlideshowFolder() {
        let panel = NSOpenPanel()
        panel.title = L("选择全局幻灯片壁纸图库目录", "Choose Global Slideshow Wallpaper Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        theme.globalSlideshowFolderPath = url.standardizedFileURL.path
        theme.globalWallpaperSlideshowEnabled = true
        if theme.wallpaperOpacity < 0.08 { theme.wallpaperOpacity = 0.32 }
        emitChange()
        renderSelectedCategory()
    }

    @objc private func wpTriggerNextSlideshow() {
        NotificationCenter.default.post(name: Notification.Name("com.nickel9740.prism.wallpaperSlideshowNext"), object: nil)
    }

    @objc private func wpGlobalIntervalChanged(_ sender: NSPopUpButton) {
        let sec = Double(sender.selectedItem?.tag ?? 15)
        theme.globalSlideshowIntervalSeconds = max(2.0, sec)
        emitChange()
    }

    @objc private func wpToggleGlobalSlideshowShuffle(_ sender: NSSwitch) {
        theme.globalSlideshowShuffle = (sender.state == .on)
        emitChange()
    }

    @objc private func wpToggleGlobalSlideshowSubfolders(_ sender: NSSwitch) {
        theme.globalSlideshowIncludeSubfolders = (sender.state == .on)
        emitChange()
    }

    @objc private func wpAddDirectoryRules() {
        let panel = NSOpenPanel()
        panel.title = L("选择一个或多个要配置独立壁纸的目录", "Choose One or More Folders for Custom Wallpapers")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        theme.enablePerDirectoryWallpapers = true
        for dirURL in panel.urls {
            let rule = DirectoryWallpaperRule(
                directoryPath: dirURL.standardizedFileURL.path,
                mode: .autoFirstPhoto,
                inheritToSubdirectories: true,
                slideshowIntervalSeconds: theme.globalSlideshowIntervalSeconds,
                slideshowShuffle: theme.globalSlideshowShuffle
            )
            theme.upsertDirectoryWallpaperRule(rule, persist: false)
        }
        emitChange()
        renderSelectedCategory()
    }

    @objc private func wpPruneInvalidRules() {
        let removed = DirectoryWallpaperService.shared.pruneInvalidRules(in: &theme)
        emitChange()
        renderSelectedCategory()
        let alert = NSAlert()
        alert.messageText = L("失效规则清理完成", "Invalid Rules Pruned")
        alert.informativeText = L("已移除 \(removed) 条原目录或原图已不存在的失效壁纸规则。", "Removed \(removed) wallpaper rules whose folder or image no longer exists.")
        alert.runModal()
    }

    @objc private func wpClearAllRules() {
        guard !theme.directoryWallpaperRules.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("确定要一键清空全部 \(theme.directoryWallpaperRules.count) 条目录壁纸规则吗？", "Clear all \(theme.directoryWallpaperRules.count) folder wallpaper rules?")
        alert.informativeText = L("清空后所有目录将恢复默认行为（未设置时自动取首张图片或全局壁纸）。", "All folders will revert to default behavior (auto first image or global wallpaper).")
        alert.addButton(withTitle: L("全部清空", "Clear All"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        theme.clearAllDirectoryWallpaperRules(persist: false)
        emitChange()
        renderSelectedCategory()
    }

    @objc private func wpRuleModeChanged(_ sender: NSPopUpButton) {
        let idx = sender.tag
        let modeIdx = sender.indexOfSelectedItem
        guard theme.directoryWallpaperRules.indices.contains(idx),
              DirectoryWallpaperMode.allCases.indices.contains(modeIdx) else { return }
        let newMode = DirectoryWallpaperMode.allCases[modeIdx]
        var rule = theme.directoryWallpaperRules[idx]
        if newMode == .fixedImage && (rule.imagePath == nil || rule.imagePath?.isEmpty == true) {
            let panel = NSOpenPanel()
            let folderDisplayName = URL(fileURLWithPath: rule.directoryPath).lastPathComponent
            panel.title = L("为「\(folderDisplayName)」选择固定壁纸图片", "Choose Fixed Wallpaper for \"\(folderDisplayName)\"")
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [.image]
            guard panel.runModal() == .OK, let imgURL = panel.url else {
                renderSelectedCategory()
                return
            }
            rule.imagePath = imgURL.standardizedFileURL.path
            rule.cachedContainerFilename = nil
        }
        rule.mode = newMode
        theme.upsertDirectoryWallpaperRule(rule, persist: false)
        emitChange()
        renderSelectedCategory()
    }

    @objc private func wpToggleRuleInherit(_ sender: NSButton) {
        let idx = sender.tag
        guard theme.directoryWallpaperRules.indices.contains(idx) else { return }
        theme.directoryWallpaperRules[idx].inheritToSubdirectories.toggle()
        emitChange()
        renderSelectedCategory()
    }

    @objc private func wpRemoveRule(_ sender: NSButton) {
        let idx = sender.tag
        guard theme.directoryWallpaperRules.indices.contains(idx) else { return }
        theme.directoryWallpaperRules.remove(at: idx)
        emitChange()
        renderSelectedCategory()
    }
}

/// 自适应深浅外观的搜索结果提示横幅容器
private final class SettingsSearchBannerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        updateAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.11).cgColor
            self.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor
        }
    }
}

/// 自适应深浅外观的搜索命中行高亮容器（支持精准聚焦指示条与次级匹配柔和底纹）
private final class SettingsSearchHighlightRowView: NSView {
    private let isFocused: Bool
    private let accentBar = NSView()

    init(isFocused: Bool) {
        self.isFocused = isFocused
        super.init(frame: .zero)
        wantsLayer = true
        if isFocused {
            layer?.borderWidth = 1
            accentBar.wantsLayer = true
            accentBar.translatesAutoresizingMaskIntoConstraints = false
            addSubview(accentBar)
            NSLayoutConstraint.activate([
                accentBar.leadingAnchor.constraint(equalTo: leadingAnchor),
                accentBar.topAnchor.constraint(equalTo: topAnchor),
                accentBar.bottomAnchor.constraint(equalTo: bottomAnchor),
                accentBar.widthAnchor.constraint(equalToConstant: 3)
            ])
        }
        updateAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if self.isFocused {
                self.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
                self.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.40).cgColor
                self.accentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            } else {
                self.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.07).cgColor
                self.layer?.borderColor = NSColor.clear.cgColor
            }
        }
    }
}

/// 自适应深浅外观的圆角设置卡片容器
private final class SettingsCardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        updateAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
            self.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.42).cgColor
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 整卡可点击的场景预设 Tile：左键直接覆盖应用并高亮，右键弹出「自定义此预设」与「恢复出厂设置」菜单
@MainActor
private final class QuickPresetTileView: NSView {
    let preset: QuickWorkflowPreset
    let tint: NSColor
    var onSelect: ((QuickWorkflowPreset) -> Void)?
    var onCustomize: ((QuickWorkflowPreset) -> Void)?
    var onResetToFactory: ((QuickWorkflowPreset) -> Void)?

    private var isActiveState = false
    private var isCustomizedState = false
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?
    private let statusPill = NSTextField(labelWithString: "")
    private let statusPillBg = NSView()

    init(preset: QuickWorkflowPreset, tint: NSColor, badgeView: NSView) {
        self.preset = preset
        self.tint = tint
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = L("左键点击套用「\(preset.localizedTitle)」；右键可自定义全部参数或恢复此预设出厂设置", "Click to apply \"\(preset.localizedTitle)\"; right-click to customize or reset to factory defaults")

        let titleLbl = NSTextField(labelWithString: preset.localizedTitle)
        titleLbl.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLbl.textColor = .labelColor
        titleLbl.lineBreakMode = .byTruncatingTail
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        statusPillBg.wantsLayer = true
        statusPillBg.layer?.cornerRadius = 8
        statusPillBg.isHidden = true
        statusPillBg.translatesAutoresizingMaskIntoConstraints = false

        statusPill.font = .systemFont(ofSize: 10.5, weight: .semibold)
        statusPill.textColor = .white
        statusPill.translatesAutoresizingMaskIntoConstraints = false
        statusPillBg.addSubview(statusPill)

        let subtitleLbl = NSTextField(wrappingLabelWithString: preset.localizedSubtitle)
        subtitleLbl.font = .systemFont(ofSize: 11.5)
        subtitleLbl.textColor = .secondaryLabelColor
        subtitleLbl.translatesAutoresizingMaskIntoConstraints = false

        let hintLbl = NSTextField(labelWithString: L("点击启用 · 右键自定义", "Click to apply · Right-click to customize"))
        hintLbl.font = .systemFont(ofSize: 10)
        hintLbl.textColor = .tertiaryLabelColor
        hintLbl.lineBreakMode = .byTruncatingTail
        hintLbl.translatesAutoresizingMaskIntoConstraints = false

        addSubview(badgeView)
        addSubview(titleLbl)
        addSubview(statusPillBg)
        addSubview(subtitleLbl)
        addSubview(hintLbl)

        NSLayoutConstraint.activate([
            badgeView.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            badgeView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),

            titleLbl.leadingAnchor.constraint(equalTo: badgeView.trailingAnchor, constant: 8),
            titleLbl.centerYAnchor.constraint(equalTo: badgeView.centerYAnchor),
            titleLbl.trailingAnchor.constraint(lessThanOrEqualTo: statusPillBg.leadingAnchor, constant: -6),

            statusPillBg.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            statusPillBg.centerYAnchor.constraint(equalTo: badgeView.centerYAnchor),
            statusPill.leadingAnchor.constraint(equalTo: statusPillBg.leadingAnchor, constant: 7),
            statusPill.trailingAnchor.constraint(equalTo: statusPillBg.trailingAnchor, constant: -7),
            statusPill.topAnchor.constraint(equalTo: statusPillBg.topAnchor, constant: 2),
            statusPill.bottomAnchor.constraint(equalTo: statusPillBg.bottomAnchor, constant: -2),

            subtitleLbl.topAnchor.constraint(equalTo: badgeView.bottomAnchor, constant: 8),
            subtitleLbl.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            subtitleLbl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            hintLbl.topAnchor.constraint(greaterThanOrEqualTo: subtitleLbl.bottomAnchor, constant: 8),
            hintLbl.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            hintLbl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            hintLbl.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func updateState(isActive: Bool, isCustomized: Bool) {
        isActiveState = isActive
        isCustomizedState = isCustomized
        refreshAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bgAlpha: CGFloat = isActiveState ? 0.22 : (isHovered ? 0.14 : 0.08)
            let borderAlpha: CGFloat = isActiveState ? 0.92 : (isHovered ? 0.48 : 0.24)
            layer?.backgroundColor = tint.withAlphaComponent(bgAlpha).cgColor
            layer?.borderWidth = isActiveState ? 2.0 : 1.0
            layer?.borderColor = tint.withAlphaComponent(borderAlpha).cgColor
        }

        if isActiveState {
            statusPillBg.isHidden = false
            statusPillBg.layer?.backgroundColor = tint.cgColor
            statusPill.textColor = .white
            statusPill.stringValue = isCustomizedState ? L("自定义 ✓", "Custom ✓") : L("已启用 ✓", "Active ✓")
        } else if isCustomizedState {
            statusPillBg.isHidden = false
            statusPillBg.layer?.backgroundColor = tint.withAlphaComponent(0.22).cgColor
            statusPill.textColor = tint
            statusPill.stringValue = L("已自定义", "Customized")
        } else {
            statusPillBg.isHidden = true
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return frame.contains(point) ? self : nil
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        // 显式拦截 mouseDown，防止位于 NSScrollView 内的整卡点击被上层滚动容器吞掉
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt) else { return }
        onSelect?(preset)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let customizeItem = NSMenuItem(
            title: L("自定义「\(preset.localizedTitle)」预设…", "Customize \"\(preset.localizedTitle)\" Preset…"),
            action: #selector(handleCustomizeMenu),
            keyEquivalent: ""
        )
        customizeItem.target = self
        menu.addItem(customizeItem)

        menu.addItem(.separator())

        let resetItem = NSMenuItem(
            title: L("恢复「\(preset.localizedTitle)」出厂设置", "Reset \"\(preset.localizedTitle)\" to Factory Defaults"),
            action: #selector(handleResetMenu),
            keyEquivalent: ""
        )
        resetItem.target = self
        menu.addItem(resetItem)
        return menu
    }

    @objc private func handleCustomizeMenu() {
        onCustomize?(preset)
    }

    @objc private func handleResetMenu() {
        onResetToFactory?(preset)
    }
}

/// 场景预设单卡自定义弹窗（允许编辑该 Tile 控制的全部参数，并支持一键恢复该 Tile 出厂设置）
@MainActor
private final class WorkflowPresetEditorSheetController: NSObject, NSWindowDelegate {
    private let preset: QuickWorkflowPreset
    private var profile: WorkflowPresetProfile
    private let onSaveAndApply: (WorkflowPresetProfile) -> Void
    private let onCancel: () -> Void
    private weak var parentWindow: NSWindow?
    private var panel: NSPanel?
    private var isClosingProgrammatically = false

    private let themePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let viewModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let gridSizeSlider = NSSlider(value: 104, minValue: 64, maxValue: 220, target: nil, action: nil)
    private let gridSizeLabel = NSTextField(labelWithString: "104 px")
    private let wallpaperOpacitySlider = NSSlider(value: 0.34, minValue: 0.05, maxValue: 1.0, target: nil, action: nil)
    private let wallpaperOpacityLabel = NSTextField(labelWithString: "34%")
    private let glassOpacitySlider = NSSlider(value: 0.72, minValue: 0.20, maxValue: 1.0, target: nil, action: nil)
    private let glassOpacityLabel = NSTextField(labelWithString: "72%")

    private var switchBindings: [(NSSwitch, WritableKeyPath<WorkflowPresetProfile, Bool>)] = []
    private let viewModes: [(String, String)] = [
        ("list", L("列表视图", "List View")),
        ("grid", L("网格视图", "Grid View")),
        ("column", L("分栏视图", "Column View")),
        ("gallery", L("画廊视图", "Gallery View"))
    ]

    init(
        preset: QuickWorkflowPreset,
        initialProfile: WorkflowPresetProfile,
        onSaveAndApply: @escaping (WorkflowPresetProfile) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.preset = preset
        self.profile = initialProfile
        self.onSaveAndApply = onSaveAndApply
        self.onCancel = onCancel
        super.init()
    }

    func present(on parent: NSWindow?) {
        parentWindow = parent
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = L("自定义「\(preset.localizedTitle)」预设", "Customize \"\(preset.localizedTitle)\" Preset")
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        self.panel = panel

        let root = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
        root.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = root

        let headerTitle = NSTextField(labelWithString: L("自定义「\(preset.localizedTitle)」场景预设", "Customize \"\(preset.localizedTitle)\" Workflow Preset"))
        headerTitle.font = .systemFont(ofSize: 16, weight: .bold)
        headerTitle.translatesAutoresizingMaskIntoConstraints = false

        let headerSub = NSTextField(wrappingLabelWithString: L("修改下方参数并保存后，点击「\(preset.localizedTitle)」卡片将始终按您的自定义方案套用；随时可点击左下角恢复该卡片的出厂默认配置。", "Saved changes become the new behavior whenever you click the \"\(preset.localizedTitle)\" tile. You can reset this tile to factory defaults anytime."))
        headerSub.font = .systemFont(ofSize: 11.5)
        headerSub.textColor = .secondaryLabelColor
        headerSub.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = docView

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(stack)

        // 外观主题与视图下拉框
        for tp in ThemePreset.allCases {
            themePopup.addItem(withTitle: tp.localizedName)
        }
        themePopup.target = self
        themePopup.action = #selector(themePopupChanged)

        for (_, title) in viewModes {
            viewModePopup.addItem(withTitle: title)
        }
        viewModePopup.target = self
        viewModePopup.action = #selector(viewModePopupChanged)

        gridSizeSlider.target = self
        gridSizeSlider.action = #selector(gridSizeChanged)
        wallpaperOpacitySlider.target = self
        wallpaperOpacitySlider.action = #selector(wallpaperOpacityChanged)
        glassOpacitySlider.target = self
        glassOpacitySlider.action = #selector(glassOpacityChanged)

        addSectionHeader(L("外观与壁纸", "Appearance & Wallpaper"), to: stack)
        addControlRow(L("外观主题预设", "Theme Preset"), control: themePopup, to: stack)
        addSwitchRow(L("开启壁纸显示（总开关）", "Enable Wallpaper (Master Switch)"), keyPath: \.wallpaperEnabled, to: stack)
        addSwitchRow(L("分目录动态壁纸与向下继承", "Per-Directory Dynamic Wallpapers"), keyPath: \.enablePerDirectoryWallpapers, to: stack)
        addSwitchRow(L("壁纸遮罩防背后窗口穿透", "Opaque Wallpaper Backing"), keyPath: \.blockBehindWindowWithWallpaper, to: stack)
        addSliderRow(L("壁纸不透明度", "Wallpaper Opacity"), slider: wallpaperOpacitySlider, valueLabel: wallpaperOpacityLabel, to: stack)
        addSliderRow(L("毛玻璃不透明度", "Glass Opacity"), slider: glassOpacitySlider, valueLabel: glassOpacityLabel, to: stack)

        addSectionHeader(L("视图与浏览", "View & Browsing"), to: stack)
        addControlRow(L("默认视图模式", "Default View Mode"), control: viewModePopup, to: stack)
        addSliderRow(L("网格图标大小", "Grid Icon Size"), slider: gridSizeSlider, valueLabel: gridSizeLabel, to: stack)
        addSwitchRow(L("文件夹始终置顶", "Keep Folders on Top"), keyPath: \.foldersFirst, to: stack)
        addSwitchRow(L("按种类分组显示", "Group Items by Kind"), keyPath: \.groupByKind, to: stack)
        addSwitchRow(L("网格分组精简预览", "Compact Grid Group Preview"), keyPath: \.gridGroupCollapsePreview, to: stack)
        addSwitchRow(L("显示文件夹封面缩略图", "Show Folder Cover Thumbnails"), keyPath: \.showFolderThumbnails, to: stack)
        addSwitchRow(L("显示右侧预览栏", "Show Right Preview Pane"), keyPath: \.showPreviewPane, to: stack)
        addSwitchRow(L("显示左侧边栏", "Show Left Sidebar"), keyPath: \.showSidebar, to: stack)
        addSwitchRow(L("显示底部路径栏", "Show Bottom Path Bar"), keyPath: \.showBottomPathBar, to: stack)
        addSwitchRow(L("显示底部状态栏", "Show Bottom Status Bar"), keyPath: \.showBottomStatusBar, to: stack)

        addSectionHeader(L("开发与高级功能", "Developer & Power Features"), to: stack)
        addSwitchRow(L("显示隐藏文件", "Show Hidden Files"), keyPath: \.showHiddenFiles, to: stack)
        addSwitchRow(L("显示所有文件扩展名", "Show All Filename Extensions"), keyPath: \.showAllFilenameExtensions, to: stack)
        addSwitchRow(L("回车键直接打开文件", "Press Return to Open Files"), keyPath: \.returnOpensFile, to: stack)
        addSwitchRow(L("计算文件夹大小", "Calculate Folder Sizes"), keyPath: \.calculateFolderSizes, to: stack)
        addSwitchRow(L("FFprobe 媒体深度解析", "FFprobe Deep Media Inspector"), keyPath: \.enableFFprobeDeepInspector, to: stack)
        addSwitchRow(L("Git 初始化自动生成 .gitignore", "Auto-Create .gitignore on Git Init"), keyPath: \.gitAutoCreateGitignore, to: stack)
        addSwitchRow(L("打开 Git 视图自动收起侧边栏", "Auto-Collapse Sidebar on Git Open"), keyPath: \.autoCollapseSidebarOnGitOpen, to: stack)

        addSectionHeader(L("交互与反馈", "Interaction & Feedback"), to: stack)
        addSwitchRow(L("启用流畅动画过渡", "Enable Smooth Animations"), keyPath: \.enableSmoothAnimations, to: stack)
        addSwitchRow(L("触控板双指轻扫前进/后退", "Trackpad Swipe Navigation"), keyPath: \.enableTrackpadSwipeNavigation, to: stack)
        addSwitchRow(L("启用文件操作轻柔音效", "Enable Sound Effects"), keyPath: \.enableSoundEffects, to: stack)

        let resetTileBtn = NSButton(title: L("恢复此预设出厂设置", "Reset Tile to Factory"), target: self, action: #selector(resetTileDefaultsClicked))
        resetTileBtn.bezelStyle = .rounded
        resetTileBtn.translatesAutoresizingMaskIntoConstraints = false

        let cancelBtn = NSButton(title: L("取消", "Cancel"), target: self, action: #selector(cancelClicked))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false

        let saveBtn = NSButton(title: L("保存并应用", "Save & Apply"), target: self, action: #selector(saveClicked))
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"
        saveBtn.bezelColor = .controlAccentColor
        saveBtn.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerTitle)
        root.addSubview(headerSub)
        root.addSubview(scroll)
        root.addSubview(resetTileBtn)
        root.addSubview(cancelBtn)
        root.addSubview(saveBtn)

        NSLayoutConstraint.activate([
            headerTitle.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            headerTitle.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            headerTitle.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            headerSub.topAnchor.constraint(equalTo: headerTitle.bottomAnchor, constant: 4),
            headerSub.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            headerSub.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            scroll.topAnchor.constraint(equalTo: headerSub.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            scroll.bottomAnchor.constraint(equalTo: saveBtn.topAnchor, constant: -14),

            docView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: docView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),

            resetTileBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            resetTileBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),

            saveBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            saveBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),

            cancelBtn.trailingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: -8),
            cancelBtn.centerYAnchor.constraint(equalTo: saveBtn.centerYAnchor)
        ])

        syncControlsFromProfile()

        if let parent {
            parent.beginSheet(panel) { _ in }
        } else {
            panel.center()
            NSApp.runModal(for: panel)
        }
    }

    private func addSectionHeader(_ title: String, to stack: NSStackView) {
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 12, weight: .bold)
        lbl.textColor = .secondaryLabelColor
        stack.addArrangedSubview(lbl)
    }

    private func addControlRow(_ title: String, control: NSView, to stack: NSStackView) {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 12.5)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(lbl)
        row.addSubview(control)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 26),
            lbl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            lbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            control.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            control.widthAnchor.constraint(greaterThanOrEqualToConstant: 210)
        ])
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
    }

    private func addSliderRow(_ title: String, slider: NSSlider, valueLabel: NSTextField, to stack: NSStackView) {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 12.5)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        slider.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(lbl)
        row.addSubview(slider)
        row.addSubview(valueLabel)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 26),
            lbl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            lbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            valueLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            valueLabel.widthAnchor.constraint(equalToConstant: 48),
            slider.trailingAnchor.constraint(equalTo: valueLabel.leadingAnchor, constant: -8),
            slider.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            slider.widthAnchor.constraint(equalToConstant: 160)
        ])
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
    }

    private func addSwitchRow(_ title: String, keyPath: WritableKeyPath<WorkflowPresetProfile, Bool>, to stack: NSStackView) {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 12.5)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        let sw = NSSwitch()
        sw.controlSize = .small
        sw.target = self
        sw.action = #selector(switchChanged(_:))
        sw.tag = switchBindings.count
        sw.translatesAutoresizingMaskIntoConstraints = false
        switchBindings.append((sw, keyPath))
        row.addSubview(lbl)
        row.addSubview(sw)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 24),
            lbl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            lbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            sw.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            sw.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
    }

    private func syncControlsFromProfile() {
        if let idx = ThemePreset.allCases.firstIndex(of: profile.preset) {
            themePopup.selectItem(at: idx)
        }
        if let vIdx = viewModes.firstIndex(where: { $0.0 == profile.defaultViewMode }) {
            viewModePopup.selectItem(at: vIdx)
        }
        gridSizeSlider.doubleValue = profile.gridIconSize
        gridSizeLabel.stringValue = "\(Int(profile.gridIconSize.rounded())) px"
        wallpaperOpacitySlider.doubleValue = profile.wallpaperOpacity
        wallpaperOpacityLabel.stringValue = "\(Int((profile.wallpaperOpacity * 100).rounded()))%"
        glassOpacitySlider.doubleValue = profile.glassOpacity
        glassOpacityLabel.stringValue = "\(Int((profile.glassOpacity * 100).rounded()))%"
        for (sw, kp) in switchBindings {
            sw.state = profile[keyPath: kp] ? .on : .off
        }
    }

    @objc private func themePopupChanged() {
        let idx = themePopup.indexOfSelectedItem
        if idx >= 0 && idx < ThemePreset.allCases.count {
            profile.preset = ThemePreset.allCases[idx]
        }
    }

    @objc private func viewModePopupChanged() {
        let idx = viewModePopup.indexOfSelectedItem
        if idx >= 0 && idx < viewModes.count {
            profile.defaultViewMode = viewModes[idx].0
        }
    }

    @objc private func gridSizeChanged() {
        profile.gridIconSize = gridSizeSlider.doubleValue.rounded()
        gridSizeLabel.stringValue = "\(Int(profile.gridIconSize)) px"
    }

    @objc private func wallpaperOpacityChanged() {
        profile.wallpaperOpacity = (wallpaperOpacitySlider.doubleValue * 100).rounded() / 100
        wallpaperOpacityLabel.stringValue = "\(Int((profile.wallpaperOpacity * 100).rounded()))%"
    }

    @objc private func glassOpacityChanged() {
        profile.glassOpacity = (glassOpacitySlider.doubleValue * 100).rounded() / 100
        glassOpacityLabel.stringValue = "\(Int((profile.glassOpacity * 100).rounded()))%"
    }

    @objc private func switchChanged(_ sender: NSSwitch) {
        guard sender.tag >= 0 && sender.tag < switchBindings.count else { return }
        let kp = switchBindings[sender.tag].1
        profile[keyPath: kp] = (sender.state == .on)
    }

    @objc private func resetTileDefaultsClicked() {
        profile = preset.factoryProfile
        syncControlsFromProfile()
    }

    @objc private func cancelClicked() {
        closeSheet()
        onCancel()
    }

    @objc private func saveClicked() {
        let finalProfile = profile
        closeSheet()
        onSaveAndApply(finalProfile)
    }

    private func closeSheet() {
        guard let panel else { return }
        isClosingProgrammatically = true
        if let parentWindow {
            parentWindow.endSheet(panel)
        } else {
            NSApp.stopModal()
            panel.close()
        }
        self.panel = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard !isClosingProgrammatically else { return }
        if parentWindow == nil {
            NSApp.stopModal()
        }
        self.panel = nil
        onCancel()
    }
}
