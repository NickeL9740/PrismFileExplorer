import Foundation
import AppKit
import PrismCore

/// Prism 原生轻量 Agent 工作台窗口（纯 AppKit 零 WebView，支持多开窗口、工作区热切换与绑定、可折叠思考链、历史会话持久化/置顶/批量删除、仅临时模式、高 Token 效率上下文压缩与自定义 Skill 安装）
@MainActor
public final class AIAssistantWindowController: NSWindowController, NSWindowDelegate, NSTextViewDelegate {

    // MARK: - Multi-Window Registry

    public static private(set) var openWindows: [AIAssistantWindowController] = []

    /// 最近一次主窗口报告的活跃目录（当用户勾选「跟随主窗口」时用于即时兜底同步）
    public static private(set) var lastKnownMainDirectory: URL?

    @discardableResult
    public static func showOrOpen(
        currentDirectory: URL,
        onOpenAddonSettings: (() -> Void)? = nil,
        onMutatedDirectory: (() -> Void)? = nil,
        onRevealDirectory: ((URL) -> Void)? = nil,
        onRequestMainWindowDirectory: (() -> URL?)? = nil
    ) -> AIAssistantWindowController {
        lastKnownMainDirectory = currentDirectory
        if let existing = openWindows.first {
            existing.onOpenAddonSettings = onOpenAddonSettings ?? existing.onOpenAddonSettings
            existing.onMutatedDirectory = onMutatedDirectory ?? existing.onMutatedDirectory
            existing.onRevealDirectory = onRevealDirectory ?? existing.onRevealDirectory
            existing.onRequestMainWindowDirectory = onRequestMainWindowDirectory ?? existing.onRequestMainWindowDirectory
            existing.syncDirectoryFromMainWindowIfFollowing(currentDirectory)
            existing.refreshStateUI()
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return existing
        }
        return openNewWindow(
            currentDirectory: currentDirectory,
            session: nil,
            onOpenAddonSettings: onOpenAddonSettings,
            onMutatedDirectory: onMutatedDirectory,
            onRevealDirectory: onRevealDirectory,
            onRequestMainWindowDirectory: onRequestMainWindowDirectory
        )
    }

    @discardableResult
    public static func openNewWindow(
        currentDirectory: URL,
        session: AIHarnessSession? = nil,
        onOpenAddonSettings: (() -> Void)? = nil,
        onMutatedDirectory: (() -> Void)? = nil,
        onRevealDirectory: ((URL) -> Void)? = nil,
        onRequestMainWindowDirectory: (() -> URL?)? = nil
    ) -> AIAssistantWindowController {
        lastKnownMainDirectory = currentDirectory
        let wc = AIAssistantWindowController(currentDirectory: currentDirectory, initialSession: session)
        wc.onOpenAddonSettings = onOpenAddonSettings
        wc.onMutatedDirectory = onMutatedDirectory
        wc.onRevealDirectory = onRevealDirectory
        wc.onRequestMainWindowDirectory = onRequestMainWindowDirectory
        openWindows.append(wc)

        if openWindows.count == 1 {
            wc.window?.center()
        } else if let prevFrame = openWindows[openWindows.count - 2].window?.frame {
            var nextOrigin = NSPoint(x: prevFrame.origin.x + 28, y: prevFrame.origin.y - 28)
            if let visible = NSScreen.main?.visibleFrame {
                if nextOrigin.x + prevFrame.width > visible.maxX { nextOrigin.x = visible.minX + 40 }
                if nextOrigin.y < visible.minY { nextOrigin.y = visible.maxY - prevFrame.height - 40 }
            }
            wc.window?.setFrameOrigin(nextOrigin)
        }
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        return wc
    }

    public static func notifyMainDirectoryChanged(_ url: URL) {
        lastKnownMainDirectory = url
        for wc in openWindows {
            wc.syncDirectoryFromMainWindowIfFollowing(url)
        }
    }

    public static func closeAllWindows() {
        let snapshot = openWindows
        for wc in snapshot {
            wc.close()
        }
    }

    // MARK: - Callbacks & State

    public var onOpenAddonSettings: (() -> Void)?
    public var onMutatedDirectory: (() -> Void)?
    public var onRevealDirectory: ((URL) -> Void)?
    public var onRequestMainWindowDirectory: (() -> URL?)?

    private var activeSession: AIHarnessSession
    private var followMainWindowDirectory: Bool = false
    /// 是否由“新建空白对话”自动开启的一次性跟随（发出首条消息后自动关闭；用户手动切换复选框后交由用户接管）
    private var autoFollowPendingFirstMessage: Bool = false
    private var isWindowPinned: Bool = false
    private var isSidebarVisible: Bool = true
    // 除只读模式外默认开启写前确认，绝不在 .unrestricted / .scopedDirectories 下静默关闭审批
    private var requireWriteConfirmation: Bool = (PluginManager.shared.permissionPolicy(for: PrismBuiltInAIAddonInstaller.addonID).level != .readOnly)
    private var isBatchDeleteMode: Bool = false
    private var batchSelectedSessionIDs: Set<UUID> = []

    private var lastJunkPaths: [String] = []
    private var inFlightProposedActionIDs: Set<UUID> = []
    private var activeTask: Task<Void, Never>?
    private var activeTaskID: UUID?
    private var pendingWriteContinuation: CheckedContinuation<AIWriteApprovalDecision, Never>?
    private var skillsPopover: NSPopover?
    private var menuInsertedSkillIDs: Set<String> = []

    // MARK: - Top Bar UI
    private let sidebarToggleBtn = NSButton(title: "", target: nil, action: nil)
    private let killSwitchToggle = NSSwitch()
    private let killSwitchLabel = NSTextField(labelWithString: "")
    private let permissionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let confirmWriteCheckbox = NSButton(checkboxWithTitle: L("写前确认", "Confirm Writes"), target: nil, action: nil)
    private let modeSegmented = NSSegmentedControl(labels: [L("极简", "Minimal"), L("全力", "Full")], trackingMode: .selectOne, target: nil, action: nil)
    private let ephemeralBtn = NSButton(title: L("仅临时", "Temporary"), target: nil, action: nil)
    private let skillsBtn = NSButton(title: L("技能", "Skills"), target: nil, action: nil)
    private let pinWindowBtn = NSButton(title: "", target: nil, action: nil)
    private let newWindowBtn = NSButton(title: L("新窗口", "New Window"), target: nil, action: nil)
    private let settingsBtn = NSButton(title: L("配置", "Settings"), target: nil, action: nil)

    // 浅色模式采用浅灰背景（避免 .underPageBackgroundColor 在浅色模式下呈现过深的默认背景色）
    private static let adaptiveSidebarSurface = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark ? .underPageBackgroundColor : NSColor(srgbRed: 0.96, green: 0.965, blue: 0.975, alpha: 1.0)
    }
    private static let adaptiveWorkspaceBarSurface = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark ? .underPageBackgroundColor : NSColor(srgbRed: 0.945, green: 0.95, blue: 0.965, alpha: 1.0)
    }

    // MARK: - Workspace Bar UI
    private let workspaceBar = PrismAIDynamicSurfaceView(fill: AIAssistantWindowController.adaptiveWorkspaceBarSurface)
    private let workspacePathLabel = NSTextField(labelWithString: "")
    private let profilePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let changeWorkspaceBtn = NSButton(title: L("切换工作区…", "Switch Workspace…"), target: nil, action: nil)
    private let followMainCheckbox = NSButton(checkboxWithTitle: L("跟随主窗口", "Follow Main Window"), target: nil, action: nil)
    private let revealWorkspaceBtn = NSButton(title: L("定位", "Locate"), target: nil, action: nil)
    private let ephemeralBadgeLabel = NSTextField(labelWithString: L("仅临时 · 不落盘", "Temporary · Not Saved"))

    // MARK: - Left Session Sidebar UI
    private let bodySplit = NSSplitView()
    private let sidebarContainer = PrismAIDynamicSurfaceView(fill: AIAssistantWindowController.adaptiveSidebarSurface)
    private let newSessionBtn = NSButton(title: L("+ 新对话", "+ New Chat"), target: nil, action: nil)
    private let batchManageBtn = NSButton(title: L("管理", "Manage"), target: nil, action: nil)
    private let batchBar = NSView()
    private var batchBarHeightConstraint: NSLayoutConstraint?
    private let batchSelectAllBtn = NSButton(title: L("全选", "Select All"), target: nil, action: nil)
    private let batchDeleteSelectedBtn = NSButton(title: L("删所选", "Delete Selected"), target: nil, action: nil)
    private let batchClearUnpinnedBtn = NSButton(title: L("清未置顶", "Clear Unpinned"), target: nil, action: nil)
    private let sessionScrollView = NSScrollView()
    private let sessionStack = NSStackView()

    // MARK: - Right Chat Workspace UI
    private let chatContainer = PrismAIDynamicSurfaceView(fill: .windowBackgroundColor)
    private let messageScrollView = NSScrollView()
    private let messageStack = NSStackView()
    private let quickChipStack = NSStackView()

    // Inline write approval bar
    private let approvalBanner = PrismAIDynamicSurfaceView(fill: NSColor.systemOrange.withAlphaComponent(0.14), border: NSColor.systemOrange.withAlphaComponent(0.45), borderWidth: 1, cornerRadius: 8)
    private var approvalHeightConstraint: NSLayoutConstraint?
    private let approvalTitleLabel = NSTextField(labelWithString: "")
    private let approvalDetailScroll = NSScrollView()
    private let approvalDetailTextView = NSTextView()
    private let approvalAllowOnceBtn = NSButton(title: L("仅放行本次", "Allow Once"), target: nil, action: nil)
    private let approvalAllowAutoBtn = NSButton(title: L("本目录自动放行", "Always Allow Here"), target: nil, action: nil)
    private let approvalDenyBtn = NSButton(title: L("拒绝", "Deny"), target: nil, action: nil)

    // Bottom status & composer
    private let statusLabel = NSTextField(labelWithString: "")
    private let tokenMeterLabel = NSTextField(labelWithString: "")
    private let compactBtn = NSButton(title: L("压缩上下文", "Compact Context"), target: nil, action: nil)
    private let clearContextBtn = NSButton(title: L("清空对话", "Clear Chat"), target: nil, action: nil)
    private let cleanJunkBtn = NSButton(title: L("清理垃圾", "Clean Junk"), target: nil, action: nil)

    private let inputScroll = NSScrollView()
    private let inputView = PrismAIChatInputTextView()
    private let sendBtn = NSButton(title: L("发送", "Send"), target: nil, action: nil)
    private let stopBtn = NSButton(title: L("停止", "Stop"), target: nil, action: nil)

    // MARK: - Init

    public init(currentDirectory: URL, initialSession: AIHarnessSession? = nil) {
        let cfg = AIAgentConfig.load()
        if let provided = initialSession {
            self.activeSession = provided
        } else if let latest = AIHarnessSessionStore.shared.loadSessions().first {
            self.activeSession = latest
        } else {
            self.activeSession = AIHarnessSession(
                title: L("新对话", "New Chat"),
                workspacePath: currentDirectory.standardizedFileURL.path,
                enabledSkillIDs: cfg.enabledSkills
            )
        }
        if self.activeSession.messages.isEmpty {
            self.followMainWindowDirectory = true
            self.autoFollowPendingFirstMessage = true
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 820, height: 480)
        win.title = L("Prism Agent 工作台", "Prism Agent Workbench")
        super.init(window: win)
        win.delegate = self

        setupUI()
        refreshStateUI()
        reloadSessionSidebar()
        renderActiveSessionMessages()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalSessionsChanged),
            name: AIHarnessSessionStore.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalConfigChanged),
            name: AIAgentConfig.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalSkillsChanged),
            name: AICustomSkillStore.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Public Sync Helpers

    public func updateCurrentDirectory(_ url: URL) {
        syncDirectoryFromMainWindowIfFollowing(url)
    }

    public func syncDirectoryFromMainWindowIfFollowing(_ url: URL) {
        guard followMainWindowDirectory else { return }
        setActiveWorkspace(url, persist: true)
    }

    private func setActiveWorkspace(_ url: URL, persist: Bool) {
        let stdPath = url.standardizedFileURL.path
        guard activeSession.workspacePath != stdPath else {
            refreshWorkspaceUI()
            return
        }
        activeSession.workspacePath = stdPath
        activeSession.updatedAt = Date()
        if persist && !activeSession.isEphemeral && !activeSession.messages.isEmpty {
            AIHarnessSessionStore.shared.saveSession(activeSession)
        }
        refreshWorkspaceUI()
        reloadSessionSidebar()
    }

    // MARK: - UI Setup

    private func setupUI() {
        guard let root = window?.contentView else { return }

        // 1. Top Toolbar Strip
        window?.backgroundColor = .windowBackgroundColor
        root.wantsLayer = true

        let topBar = PrismAIDynamicSurfaceView(fill: .windowBackgroundColor)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        sidebarToggleBtn.translatesAutoresizingMaskIntoConstraints = false
        sidebarToggleBtn.bezelStyle = .rounded
        sidebarToggleBtn.controlSize = .small
        sidebarToggleBtn.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: L("切换会话侧边栏", "Toggle Session Sidebar"))
        sidebarToggleBtn.toolTip = L("显示或隐藏左侧历史会话栏", "Show or hide the chat history sidebar")
        sidebarToggleBtn.target = self
        sidebarToggleBtn.action = #selector(toggleSessionSidebar)
        topBar.addSubview(sidebarToggleBtn)

        killSwitchToggle.translatesAutoresizingMaskIntoConstraints = false
        killSwitchToggle.controlSize = .mini
        killSwitchToggle.target = self
        killSwitchToggle.action = #selector(toggleKillSwitch)
        topBar.addSubview(killSwitchToggle)

        killSwitchLabel.translatesAutoresizingMaskIntoConstraints = false
        killSwitchLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        topBar.addSubview(killSwitchLabel)

        permissionPopup.translatesAutoresizingMaskIntoConstraints = false
        permissionPopup.controlSize = .small
        permissionPopup.font = .systemFont(ofSize: 11)
        permissionPopup.addItems(withTitles: [L("只读", "Read-Only"), L("仅当前目录", "Workspace Only"), L("标准用户", "Standard User"), L("完全开放", "Full Access")])
        let permTips = [
            L("只读：仅允许列目录、读文件与搜索，禁止任何修改、删除或执行命令", "Read-Only: list folders, read files, and search only; no edits, deletions, or commands"),
            L("仅当前目录：允许读写与清理当前工作区（含全部子目录），禁止越出该目录", "Workspace Only: read, write, and clean inside the current workspace (including subfolders); blocked outside"),
            L("标准用户：允许访问个人主目录（~）下各文件夹的常规读写与移入废纸篓，仍受系统目录保护", "Standard User: normal read/write and Move to Trash within your home folder (~), with system directories protected"),
            L("完全开放：允许跨目录读写与执行本地命令/创建插件（高危，请谨慎使用）", "Full Access: cross-directory read/write, local commands, and addon creation (high risk; use with care)")
        ]
        for (idx, tip) in permTips.enumerated() {
            permissionPopup.item(at: idx)?.toolTip = tip
        }
        permissionPopup.toolTip = L("权限边界：只读 / 仅当前目录（含子目录）/ 标准用户（主目录 ~ 范围）/ 完全开放", "Permission Scope: Read-Only / Workspace Only (with subfolders) / Standard User (~ Home) / Full Access")
        permissionPopup.target = self
        permissionPopup.action = #selector(permissionLevelChanged)
        topBar.addSubview(permissionPopup)

        confirmWriteCheckbox.translatesAutoresizingMaskIntoConstraints = false
        confirmWriteCheckbox.controlSize = .small
        confirmWriteCheckbox.font = .systemFont(ofSize: 11)
        confirmWriteCheckbox.toolTip = L("开启后，文件移动、写入、废纸篓或命令执行前会在对话内请求放行", "When enabled, moving, writing, trashing files, or running commands requires inline approval")
        confirmWriteCheckbox.target = self
        confirmWriteCheckbox.action = #selector(confirmWriteToggled)
        topBar.addSubview(confirmWriteCheckbox)

        modeSegmented.translatesAutoresizingMaskIntoConstraints = false
        modeSegmented.controlSize = .small
        modeSegmented.segmentStyle = .rounded
        modeSegmented.font = .systemFont(ofSize: 11, weight: .medium)
        modeSegmented.toolTip = L("极简模式：仅 7 个核心工具 + 零默认 Skill（输入 @ 按需点名）+ 压缩输出，最大程度省 Token；全力模式：完整工具集与已启用 Skill", "Minimal: 7 core tools + zero default skills (type @ on demand) + compact output to save tokens; Full: all tools & enabled skills")
        modeSegmented.target = self
        modeSegmented.action = #selector(agentModeChanged(_:))
        topBar.addSubview(modeSegmented)

        ephemeralBtn.translatesAutoresizingMaskIntoConstraints = false
        ephemeralBtn.bezelStyle = .rounded
        ephemeralBtn.setButtonType(.pushOnPushOff)
        ephemeralBtn.controlSize = .small
        ephemeralBtn.font = .systemFont(ofSize: 11, weight: .medium)
        ephemeralBtn.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: L("仅临时会话", "Temporary Session"))
        ephemeralBtn.imagePosition = .imageLeading
        ephemeralBtn.toolTip = L("开启仅临时会话：对话不会写入历史记录，关闭即清空", "Temporary session: messages are never saved to history and cleared on close")
        ephemeralBtn.target = self
        ephemeralBtn.action = #selector(toggleEphemeralMode)
        topBar.addSubview(ephemeralBtn)

        skillsBtn.translatesAutoresizingMaskIntoConstraints = false
        skillsBtn.bezelStyle = .rounded
        skillsBtn.controlSize = .small
        skillsBtn.font = .systemFont(ofSize: 11, weight: .medium)
        skillsBtn.image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: L("技能管理", "Manage Skills"))
        skillsBtn.imagePosition = .imageLeading
        skillsBtn.toolTip = L("管理并安装本地 Skill，按需勾选以节省 Token", "Manage and install local Skills; enable only what you need to save tokens")
        skillsBtn.target = self
        skillsBtn.action = #selector(showSkillsPopover(_:))
        topBar.addSubview(skillsBtn)

        pinWindowBtn.translatesAutoresizingMaskIntoConstraints = false
        pinWindowBtn.bezelStyle = .rounded
        pinWindowBtn.setButtonType(.pushOnPushOff)
        pinWindowBtn.controlSize = .small
        pinWindowBtn.image = NSImage(systemSymbolName: "pin", accessibilityDescription: L("窗口置顶", "Pin Window"))
        pinWindowBtn.toolTip = L("置顶当前 Agent 工作台窗口", "Keep this Agent Workbench window floating on top")
        pinWindowBtn.target = self
        pinWindowBtn.action = #selector(toggleWindowPin)
        topBar.addSubview(pinWindowBtn)

        newWindowBtn.translatesAutoresizingMaskIntoConstraints = false
        newWindowBtn.bezelStyle = .rounded
        newWindowBtn.controlSize = .small
        newWindowBtn.font = .systemFont(ofSize: 11, weight: .medium)
        newWindowBtn.image = NSImage(systemSymbolName: "plus.rectangle.on.rectangle", accessibilityDescription: L("多开窗口", "New Window"))
        newWindowBtn.imagePosition = .imageLeading
        newWindowBtn.toolTip = L("再开一个独立的 Agent 工作台窗口（可绑定不同工作区并行任务）", "Open another independent Agent Workbench window (bind different workspaces in parallel)")
        newWindowBtn.target = self
        newWindowBtn.action = #selector(openAdditionalWindow)
        topBar.addSubview(newWindowBtn)

        settingsBtn.translatesAutoresizingMaskIntoConstraints = false
        settingsBtn.bezelStyle = .rounded
        settingsBtn.controlSize = .small
        settingsBtn.font = .systemFont(ofSize: 11)
        settingsBtn.target = self
        settingsBtn.action = #selector(openSettings)
        topBar.addSubview(settingsBtn)

        let topDiv = makeDivider()
        root.addSubview(topDiv)

        // 2. Workspace Strip (Live Adjustable & Bound)
        workspaceBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(workspaceBar)

        let wsIcon = NSImageView()
        wsIcon.translatesAutoresizingMaskIntoConstraints = false
        wsIcon.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: L("工作区", "Workspace"))
        wsIcon.contentTintColor = .controlAccentColor
        workspaceBar.addSubview(wsIcon)

        workspacePathLabel.translatesAutoresizingMaskIntoConstraints = false
        workspacePathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        workspacePathLabel.textColor = .labelColor
        workspacePathLabel.lineBreakMode = .byTruncatingMiddle
        workspacePathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        workspaceBar.addSubview(workspacePathLabel)

        ephemeralBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        ephemeralBadgeLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        ephemeralBadgeLabel.textColor = .systemOrange
        ephemeralBadgeLabel.isHidden = true

        profilePopup.translatesAutoresizingMaskIntoConstraints = false
        profilePopup.controlSize = .small
        profilePopup.font = .systemFont(ofSize: 10.5)
        profilePopup.toolTip = L("快速切换已保存的 AI API 配置方案（可在「配置」中新增或管理）", "Switch saved AI API profiles quickly (add or manage in Settings)")
        profilePopup.target = self
        profilePopup.action = #selector(quickSwitchProfile(_:))
        profilePopup.isHidden = true
        profilePopup.widthAnchor.constraint(lessThanOrEqualToConstant: 148).isActive = true

        changeWorkspaceBtn.translatesAutoresizingMaskIntoConstraints = false
        changeWorkspaceBtn.bezelStyle = .rounded
        changeWorkspaceBtn.controlSize = .small
        changeWorkspaceBtn.font = .systemFont(ofSize: 11)
        changeWorkspaceBtn.target = self
        changeWorkspaceBtn.action = #selector(chooseWorkspaceFolder)

        followMainCheckbox.translatesAutoresizingMaskIntoConstraints = false
        followMainCheckbox.controlSize = .small
        followMainCheckbox.font = .systemFont(ofSize: 11)
        followMainCheckbox.state = .off
        followMainCheckbox.toolTip = L("开启后，立即同步并在 Prism 主窗口切换目录/分栏/窗口时自动跟随工作区", "When enabled, automatically syncs workspace as you navigate in the main Prism window")
        followMainCheckbox.target = self
        followMainCheckbox.action = #selector(toggleFollowMainDirectory)

        revealWorkspaceBtn.translatesAutoresizingMaskIntoConstraints = false
        revealWorkspaceBtn.bezelStyle = .rounded
        revealWorkspaceBtn.controlSize = .small
        revealWorkspaceBtn.font = .systemFont(ofSize: 11)
        revealWorkspaceBtn.toolTip = L("在 Prism 主窗口中跳转到当前绑定的工作区目录", "Reveal the bound workspace folder in the main Prism window")
        revealWorkspaceBtn.target = self
        revealWorkspaceBtn.action = #selector(revealBoundWorkspace)

        let wsTrailingStack = NSStackView(views: [
            ephemeralBadgeLabel,
            profilePopup,
            changeWorkspaceBtn,
            followMainCheckbox,
            revealWorkspaceBtn
        ])
        wsTrailingStack.translatesAutoresizingMaskIntoConstraints = false
        wsTrailingStack.orientation = .horizontal
        wsTrailingStack.alignment = .centerY
        wsTrailingStack.spacing = 6
        wsTrailingStack.detachesHiddenViews = true
        workspaceBar.addSubview(wsTrailingStack)

        let wsDiv = makeDivider()
        root.addSubview(wsDiv)

        // 3. Body SplitView (Left Session Sidebar + Right Chat Area)
        bodySplit.translatesAutoresizingMaskIntoConstraints = false
        bodySplit.isVertical = true
        bodySplit.dividerStyle = .thin
        root.addSubview(bodySplit)

        setupSidebarPane()
        setupChatPane()

        bodySplit.addArrangedSubview(sidebarContainer)
        bodySplit.addArrangedSubview(chatContainer)
        bodySplit.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        bodySplit.setHoldingPriority(.defaultLow, forSubviewAt: 1)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 40),

            sidebarToggleBtn.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 10),
            sidebarToggleBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            killSwitchToggle.leadingAnchor.constraint(equalTo: sidebarToggleBtn.trailingAnchor, constant: 10),
            killSwitchToggle.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            killSwitchLabel.leadingAnchor.constraint(equalTo: killSwitchToggle.trailingAnchor, constant: 6),
            killSwitchLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            permissionPopup.leadingAnchor.constraint(equalTo: killSwitchLabel.trailingAnchor, constant: 10),
            permissionPopup.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            permissionPopup.widthAnchor.constraint(equalToConstant: 96),

            confirmWriteCheckbox.leadingAnchor.constraint(equalTo: permissionPopup.trailingAnchor, constant: 8),
            confirmWriteCheckbox.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            modeSegmented.leadingAnchor.constraint(equalTo: confirmWriteCheckbox.trailingAnchor, constant: 8),
            modeSegmented.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            modeSegmented.trailingAnchor.constraint(lessThanOrEqualTo: ephemeralBtn.leadingAnchor, constant: -8),

            settingsBtn.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -10),
            settingsBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            newWindowBtn.trailingAnchor.constraint(equalTo: settingsBtn.leadingAnchor, constant: -6),
            newWindowBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            pinWindowBtn.trailingAnchor.constraint(equalTo: newWindowBtn.leadingAnchor, constant: -6),
            pinWindowBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            skillsBtn.trailingAnchor.constraint(equalTo: pinWindowBtn.leadingAnchor, constant: -6),
            skillsBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            ephemeralBtn.trailingAnchor.constraint(equalTo: skillsBtn.leadingAnchor, constant: -6),
            ephemeralBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            topDiv.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            topDiv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDiv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topDiv.heightAnchor.constraint(equalToConstant: 1),

            workspaceBar.topAnchor.constraint(equalTo: topDiv.bottomAnchor),
            workspaceBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            workspaceBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            workspaceBar.heightAnchor.constraint(equalToConstant: 32),

            wsIcon.leadingAnchor.constraint(equalTo: workspaceBar.leadingAnchor, constant: 12),
            wsIcon.centerYAnchor.constraint(equalTo: workspaceBar.centerYAnchor),
            wsIcon.widthAnchor.constraint(equalToConstant: 14),
            wsIcon.heightAnchor.constraint(equalToConstant: 14),

            workspacePathLabel.leadingAnchor.constraint(equalTo: wsIcon.trailingAnchor, constant: 6),
            workspacePathLabel.centerYAnchor.constraint(equalTo: workspaceBar.centerYAnchor),
            workspacePathLabel.trailingAnchor.constraint(lessThanOrEqualTo: wsTrailingStack.leadingAnchor, constant: -8),

            wsTrailingStack.trailingAnchor.constraint(equalTo: workspaceBar.trailingAnchor, constant: -10),
            wsTrailingStack.centerYAnchor.constraint(equalTo: workspaceBar.centerYAnchor),

            wsDiv.topAnchor.constraint(equalTo: workspaceBar.bottomAnchor),
            wsDiv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            wsDiv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            wsDiv.heightAnchor.constraint(equalToConstant: 1),

            bodySplit.topAnchor.constraint(equalTo: wsDiv.bottomAnchor),
            bodySplit.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bodySplit.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bodySplit.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        bodySplit.adjustSubviews()
        bodySplit.setPosition(224, ofDividerAt: 0)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isSidebarVisible else { return }
            self.bodySplit.setPosition(224, ofDividerAt: 0)
        }
    }

    private func setupSidebarPane() {
        sidebarContainer.translatesAutoresizingMaskIntoConstraints = false

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainer.addSubview(header)

        newSessionBtn.translatesAutoresizingMaskIntoConstraints = false
        newSessionBtn.bezelStyle = .rounded
        newSessionBtn.controlSize = .small
        newSessionBtn.font = .systemFont(ofSize: 11.5, weight: .semibold)
        newSessionBtn.target = self
        newSessionBtn.action = #selector(createNewSession)
        header.addSubview(newSessionBtn)

        batchManageBtn.translatesAutoresizingMaskIntoConstraints = false
        batchManageBtn.bezelStyle = .rounded
        batchManageBtn.controlSize = .small
        batchManageBtn.font = .systemFont(ofSize: 11)
        batchManageBtn.toolTip = L("开启批量删除历史会话模式", "Toggle batch-delete mode for chat history")
        batchManageBtn.target = self
        batchManageBtn.action = #selector(toggleBatchDeleteMode)
        header.addSubview(batchManageBtn)

        // Batch bar (collapsed when not in batch mode)
        batchBar.translatesAutoresizingMaskIntoConstraints = false
        batchBar.isHidden = true
        sidebarContainer.addSubview(batchBar)

        batchSelectAllBtn.translatesAutoresizingMaskIntoConstraints = false
        batchSelectAllBtn.bezelStyle = .rounded
        batchSelectAllBtn.controlSize = .mini
        batchSelectAllBtn.font = .systemFont(ofSize: 10.5)
        batchSelectAllBtn.target = self
        batchSelectAllBtn.action = #selector(batchToggleSelectAll)
        batchBar.addSubview(batchSelectAllBtn)

        batchDeleteSelectedBtn.translatesAutoresizingMaskIntoConstraints = false
        batchDeleteSelectedBtn.bezelStyle = .rounded
        batchDeleteSelectedBtn.controlSize = .mini
        batchDeleteSelectedBtn.font = .systemFont(ofSize: 10.5, weight: .semibold)
        batchDeleteSelectedBtn.contentTintColor = .systemRed
        batchDeleteSelectedBtn.target = self
        batchDeleteSelectedBtn.action = #selector(batchDeleteSelectedSessions)
        batchBar.addSubview(batchDeleteSelectedBtn)

        batchClearUnpinnedBtn.translatesAutoresizingMaskIntoConstraints = false
        batchClearUnpinnedBtn.bezelStyle = .rounded
        batchClearUnpinnedBtn.controlSize = .mini
        batchClearUnpinnedBtn.font = .systemFont(ofSize: 10.5)
        batchClearUnpinnedBtn.target = self
        batchClearUnpinnedBtn.action = #selector(batchClearAllUnpinned)
        batchBar.addSubview(batchClearUnpinnedBtn)

        let bh = batchBar.heightAnchor.constraint(equalToConstant: 0)
        batchBarHeightConstraint = bh

        sessionScrollView.translatesAutoresizingMaskIntoConstraints = false
        sessionScrollView.hasVerticalScroller = true
        sessionScrollView.drawsBackground = false
        sessionScrollView.borderType = .noBorder
        sidebarContainer.addSubview(sessionScrollView)

        let flippedClip = PrismFlippedClipView()
        flippedClip.drawsBackground = false
        sessionScrollView.contentView = flippedClip

        let docView = PrismFlippedContainerView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        sessionScrollView.documentView = docView

        sessionStack.translatesAutoresizingMaskIntoConstraints = false
        sessionStack.orientation = .vertical
        sessionStack.alignment = .leading
        sessionStack.spacing = 4
        sessionStack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 10, right: 8)
        docView.addSubview(sessionStack)

        NSLayoutConstraint.activate([
            sidebarContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),

            header.topAnchor.constraint(equalTo: sidebarContainer.topAnchor),
            header.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 36),

            newSessionBtn.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 8),
            newSessionBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            batchManageBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -8),
            batchManageBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            batchBar.topAnchor.constraint(equalTo: header.bottomAnchor),
            batchBar.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor),
            batchBar.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
            bh,

            batchSelectAllBtn.leadingAnchor.constraint(equalTo: batchBar.leadingAnchor, constant: 8),
            batchSelectAllBtn.centerYAnchor.constraint(equalTo: batchBar.centerYAnchor),

            batchDeleteSelectedBtn.leadingAnchor.constraint(equalTo: batchSelectAllBtn.trailingAnchor, constant: 4),
            batchDeleteSelectedBtn.centerYAnchor.constraint(equalTo: batchBar.centerYAnchor),

            batchClearUnpinnedBtn.trailingAnchor.constraint(equalTo: batchBar.trailingAnchor, constant: -8),
            batchClearUnpinnedBtn.centerYAnchor.constraint(equalTo: batchBar.centerYAnchor),

            sessionScrollView.topAnchor.constraint(equalTo: batchBar.bottomAnchor),
            sessionScrollView.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor),
            sessionScrollView.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
            sessionScrollView.bottomAnchor.constraint(equalTo: sidebarContainer.bottomAnchor),

            docView.widthAnchor.constraint(equalTo: sessionScrollView.contentView.widthAnchor),
            sessionStack.topAnchor.constraint(equalTo: docView.topAnchor),
            sessionStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            sessionStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            sessionStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor)
        ])
    }

    private func setupChatPane() {
        messageScrollView.translatesAutoresizingMaskIntoConstraints = false
        messageScrollView.hasVerticalScroller = true
        messageScrollView.drawsBackground = true
        messageScrollView.backgroundColor = .textBackgroundColor
        messageScrollView.borderType = .noBorder
        chatContainer.addSubview(messageScrollView)

        let flippedClip = PrismFlippedClipView()
        flippedClip.drawsBackground = true
        flippedClip.backgroundColor = .textBackgroundColor
        messageScrollView.contentView = flippedClip

        let docView = PrismFlippedContainerView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        messageScrollView.documentView = docView

        messageStack.translatesAutoresizingMaskIntoConstraints = false
        messageStack.orientation = .vertical
        messageStack.alignment = .leading
        messageStack.spacing = 10
        messageStack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 16, right: 16)
        docView.addSubview(messageStack)

        // Quick Action Chips Row
        quickChipStack.translatesAutoresizingMaskIntoConstraints = false
        quickChipStack.orientation = .horizontal
        quickChipStack.spacing = 6
        chatContainer.addSubview(quickChipStack)

        let chips: [(String, String)] = [
            (L("分析工作区", "Analyze Workspace"), L("请先查看当前工作区目录的文件构成、主要类型和最大文件，给出简洁概览。", "Inspect the current workspace structure, main file types, and largest files, then give a concise overview.")),
            (L("查找重复文件", "Find Duplicates"), L("请扫描当前工作区中的重复文件，汇总重复分组和可释放空间。", "Scan the current workspace for duplicate files and summarize duplicate groups and reclaimable space.")),
            (L("扫描垃圾", "Scan Junk"), L("请扫描当前工作区里可安全清理的临时文件和缓存，先列出清单不要直接删除。", "Scan the current workspace for safe-to-clean temporary files and caches; list them first without deleting.")),
            (L("按类型整理", "Organize by Type"), L("请先列出当前工作区文件，按文件类型规划清晰的整理方案并执行归类。", "List the current workspace files, propose a clean organization plan by file type, and categorize them."))
        ]
        for (title, prompt) in chips {
            let b = NSButton(title: title, target: self, action: #selector(quickChipClicked(_:)))
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.identifier = NSUserInterfaceItemIdentifier(prompt)
            quickChipStack.addArrangedSubview(b)
        }

        // Inline Write Approval Banner
        approvalBanner.translatesAutoresizingMaskIntoConstraints = false
        approvalBanner.isHidden = true
        chatContainer.addSubview(approvalBanner)

        approvalTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        approvalTitleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        approvalTitleLabel.textColor = .systemOrange
        approvalBanner.addSubview(approvalTitleLabel)

        approvalDetailScroll.translatesAutoresizingMaskIntoConstraints = false
        approvalDetailScroll.borderType = .noBorder
        approvalDetailScroll.hasVerticalScroller = true
        approvalDetailScroll.hasHorizontalScroller = false
        approvalDetailScroll.autohidesScrollers = true
        approvalDetailScroll.drawsBackground = false

        approvalDetailTextView.frame = NSRect(x: 0, y: 0, width: 320, height: 48)
        approvalDetailTextView.minSize = NSSize(width: 0, height: 24)
        approvalDetailTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        approvalDetailTextView.isVerticallyResizable = true
        approvalDetailTextView.isHorizontallyResizable = false
        approvalDetailTextView.autoresizingMask = [.width]
        approvalDetailTextView.textContainer?.containerSize = NSSize(width: 320, height: CGFloat.greatestFiniteMagnitude)
        approvalDetailTextView.textContainer?.widthTracksTextView = true
        approvalDetailTextView.textContainerInset = NSSize(width: 2, height: 2)
        approvalDetailTextView.isEditable = false
        approvalDetailTextView.isSelectable = true
        approvalDetailTextView.drawsBackground = false
        approvalDetailTextView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        approvalDetailTextView.textColor = .labelColor
        approvalDetailScroll.documentView = approvalDetailTextView
        approvalBanner.addSubview(approvalDetailScroll)

        approvalAllowOnceBtn.translatesAutoresizingMaskIntoConstraints = false
        approvalAllowOnceBtn.bezelStyle = .rounded
        approvalAllowOnceBtn.controlSize = .small
        approvalAllowOnceBtn.keyEquivalent = ""
        approvalAllowOnceBtn.target = self
        approvalAllowOnceBtn.action = #selector(approveWriteOnce)
        approvalBanner.addSubview(approvalAllowOnceBtn)

        approvalAllowAutoBtn.translatesAutoresizingMaskIntoConstraints = false
        approvalAllowAutoBtn.bezelStyle = .rounded
        approvalAllowAutoBtn.controlSize = .small
        approvalAllowAutoBtn.target = self
        approvalAllowAutoBtn.action = #selector(approveWriteWorkspaceAuto)
        approvalBanner.addSubview(approvalAllowAutoBtn)

        approvalDenyBtn.translatesAutoresizingMaskIntoConstraints = false
        approvalDenyBtn.bezelStyle = .rounded
        approvalDenyBtn.controlSize = .small
        approvalDenyBtn.target = self
        approvalDenyBtn.action = #selector(denyWriteAction)
        approvalBanner.addSubview(approvalDenyBtn)

        let ah = approvalBanner.heightAnchor.constraint(equalToConstant: 0)
        approvalHeightConstraint = ah

        // Status & Token Bar
        let statusBar = NSView()
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        chatContainer.addSubview(statusBar)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusBar.addSubview(statusLabel)

        tokenMeterLabel.translatesAutoresizingMaskIntoConstraints = false
        tokenMeterLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        tokenMeterLabel.textColor = .secondaryLabelColor
        statusBar.addSubview(tokenMeterLabel)

        compactBtn.translatesAutoresizingMaskIntoConstraints = false
        compactBtn.bezelStyle = .rounded
        compactBtn.controlSize = .mini
        compactBtn.font = .systemFont(ofSize: 10.5)
        compactBtn.toolTip = L("将较早轮次浓缩为摘要，显著节省后续请求的 Token 消耗", "Summarize earlier turns to significantly reduce token usage on subsequent requests")
        compactBtn.target = self
        compactBtn.action = #selector(compactCurrentContext)
        statusBar.addSubview(compactBtn)

        clearContextBtn.translatesAutoresizingMaskIntoConstraints = false
        clearContextBtn.bezelStyle = .rounded
        clearContextBtn.controlSize = .mini
        clearContextBtn.font = .systemFont(ofSize: 10.5)
        clearContextBtn.toolTip = L("清空当前窗口全部对话并彻底重置上下文，从空白开始", "Clear all messages in this window and reset context from scratch")
        clearContextBtn.target = self
        clearContextBtn.action = #selector(clearConversationContext)
        statusBar.addSubview(clearContextBtn)

        cleanJunkBtn.translatesAutoresizingMaskIntoConstraints = false
        cleanJunkBtn.bezelStyle = .rounded
        cleanJunkBtn.controlSize = .mini
        cleanJunkBtn.font = .systemFont(ofSize: 10.5, weight: .semibold)
        cleanJunkBtn.isHidden = true
        cleanJunkBtn.target = self
        cleanJunkBtn.action = #selector(moveScannedJunkToTrash)
        statusBar.addSubview(cleanJunkBtn)

        // Input Composer
        let composer = NSView()
        composer.translatesAutoresizingMaskIntoConstraints = false
        chatContainer.addSubview(composer)

        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        inputScroll.borderType = .bezelBorder
        inputScroll.hasVerticalScroller = true
        inputScroll.hasHorizontalScroller = false
        inputScroll.autohidesScrollers = true
        inputScroll.drawsBackground = true
        inputScroll.backgroundColor = .textBackgroundColor

        inputView.frame = NSRect(x: 0, y: 0, width: 320, height: 64)
        inputView.minSize = NSSize(width: 0, height: 48)
        inputView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        inputView.isVerticallyResizable = true
        inputView.isHorizontallyResizable = false
        inputView.autoresizingMask = [.width]
        inputView.textContainer?.containerSize = NSSize(width: 320, height: CGFloat.greatestFiniteMagnitude)
        inputView.textContainer?.widthTracksTextView = true
        inputView.isEditable = true
        inputView.isSelectable = true
        inputView.isRichText = false
        inputView.allowsUndo = true
        inputView.drawsBackground = true
        inputView.backgroundColor = .textBackgroundColor
        inputView.textColor = .labelColor
        inputView.insertionPointColor = .labelColor
        inputView.font = .systemFont(ofSize: 13)
        inputView.typingAttributes = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.labelColor
        ]
        inputView.textContainerInset = NSSize(width: 6, height: 6)
        inputView.delegate = self
        inputView.onSubmit = { [weak self] in self?.sendMessage() }
        inputView.onCancel = { [weak self] in self?.stopCurrentTask() }
        inputView.onAtSymbolTyped = { [weak self] in self?.showAtSkillMentionMenu() }
        inputScroll.documentView = inputView
        composer.addSubview(inputScroll)

        sendBtn.translatesAutoresizingMaskIntoConstraints = false
        sendBtn.bezelStyle = .rounded
        sendBtn.font = .systemFont(ofSize: 12.5, weight: .semibold)
        sendBtn.target = self
        sendBtn.action = #selector(sendMessage)
        composer.addSubview(sendBtn)

        stopBtn.translatesAutoresizingMaskIntoConstraints = false
        stopBtn.bezelStyle = .rounded
        stopBtn.font = .systemFont(ofSize: 11.5)
        stopBtn.isEnabled = false
        stopBtn.target = self
        stopBtn.action = #selector(stopCurrentTask)
        composer.addSubview(stopBtn)

        NSLayoutConstraint.activate([
            chatContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 440),

            messageScrollView.topAnchor.constraint(equalTo: chatContainer.topAnchor),
            messageScrollView.leadingAnchor.constraint(equalTo: chatContainer.leadingAnchor),
            messageScrollView.trailingAnchor.constraint(equalTo: chatContainer.trailingAnchor),
            messageScrollView.bottomAnchor.constraint(equalTo: quickChipStack.topAnchor, constant: -6),

            docView.widthAnchor.constraint(equalTo: messageScrollView.contentView.widthAnchor),
            messageStack.topAnchor.constraint(equalTo: docView.topAnchor),
            messageStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            messageStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            messageStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),

            quickChipStack.leadingAnchor.constraint(equalTo: chatContainer.leadingAnchor, constant: 12),
            quickChipStack.trailingAnchor.constraint(lessThanOrEqualTo: chatContainer.trailingAnchor, constant: -12),
            quickChipStack.bottomAnchor.constraint(equalTo: approvalBanner.topAnchor, constant: -6),

            approvalBanner.leadingAnchor.constraint(equalTo: chatContainer.leadingAnchor, constant: 12),
            approvalBanner.trailingAnchor.constraint(equalTo: chatContainer.trailingAnchor, constant: -12),
            approvalBanner.bottomAnchor.constraint(equalTo: statusBar.topAnchor, constant: -4),
            ah,

            approvalTitleLabel.topAnchor.constraint(equalTo: approvalBanner.topAnchor, constant: 8),
            approvalTitleLabel.leadingAnchor.constraint(equalTo: approvalBanner.leadingAnchor, constant: 10),
            approvalTitleLabel.trailingAnchor.constraint(equalTo: approvalBanner.trailingAnchor, constant: -10),

            approvalDetailScroll.topAnchor.constraint(equalTo: approvalTitleLabel.bottomAnchor, constant: 4),
            approvalDetailScroll.leadingAnchor.constraint(equalTo: approvalBanner.leadingAnchor, constant: 10),
            approvalDetailScroll.trailingAnchor.constraint(equalTo: approvalBanner.trailingAnchor, constant: -10),
            approvalDetailScroll.bottomAnchor.constraint(equalTo: approvalDenyBtn.topAnchor, constant: -8),

            approvalDenyBtn.trailingAnchor.constraint(equalTo: approvalBanner.trailingAnchor, constant: -10),
            approvalDenyBtn.bottomAnchor.constraint(equalTo: approvalBanner.bottomAnchor, constant: -8),

            approvalAllowAutoBtn.trailingAnchor.constraint(equalTo: approvalDenyBtn.leadingAnchor, constant: -8),
            approvalAllowAutoBtn.bottomAnchor.constraint(equalTo: approvalBanner.bottomAnchor, constant: -8),

            approvalAllowOnceBtn.trailingAnchor.constraint(equalTo: approvalAllowAutoBtn.leadingAnchor, constant: -8),
            approvalAllowOnceBtn.bottomAnchor.constraint(equalTo: approvalBanner.bottomAnchor, constant: -8),

            statusBar.leadingAnchor.constraint(equalTo: chatContainer.leadingAnchor, constant: 12),
            statusBar.trailingAnchor.constraint(equalTo: chatContainer.trailingAnchor, constant: -12),
            statusBar.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -4),
            statusBar.heightAnchor.constraint(equalToConstant: 24),

            statusLabel.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: tokenMeterLabel.leadingAnchor, constant: -8),

            cleanJunkBtn.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor),
            cleanJunkBtn.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),

            clearContextBtn.trailingAnchor.constraint(equalTo: cleanJunkBtn.leadingAnchor, constant: -6),
            clearContextBtn.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),

            compactBtn.trailingAnchor.constraint(equalTo: clearContextBtn.leadingAnchor, constant: -6),
            compactBtn.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),

            tokenMeterLabel.trailingAnchor.constraint(equalTo: compactBtn.leadingAnchor, constant: -8),
            tokenMeterLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),

            composer.leadingAnchor.constraint(equalTo: chatContainer.leadingAnchor, constant: 12),
            composer.trailingAnchor.constraint(equalTo: chatContainer.trailingAnchor, constant: -12),
            composer.bottomAnchor.constraint(equalTo: chatContainer.bottomAnchor, constant: -10),
            composer.heightAnchor.constraint(equalToConstant: 72),

            inputScroll.topAnchor.constraint(equalTo: composer.topAnchor),
            inputScroll.leadingAnchor.constraint(equalTo: composer.leadingAnchor),
            inputScroll.bottomAnchor.constraint(equalTo: composer.bottomAnchor),
            inputScroll.trailingAnchor.constraint(equalTo: sendBtn.leadingAnchor, constant: -8),

            sendBtn.topAnchor.constraint(equalTo: composer.topAnchor),
            sendBtn.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
            sendBtn.widthAnchor.constraint(equalToConstant: 68),
            sendBtn.heightAnchor.constraint(equalToConstant: 34),

            stopBtn.topAnchor.constraint(equalTo: sendBtn.bottomAnchor, constant: 4),
            stopBtn.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
            stopBtn.widthAnchor.constraint(equalToConstant: 68),
            stopBtn.heightAnchor.constraint(equalToConstant: 32)
        ])
    }

    private func makeDivider() -> NSView {
        let v = PrismAIDynamicSurfaceView(fill: NSColor.separatorColor.withAlphaComponent(0.6))
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    // MARK: - State Refresh

    public func refreshStateUI() {
        let cfg = AIAgentConfig.load()
        killSwitchToggle.state = cfg.hardKillSwitchEnabled ? .on : .off
        if cfg.hardKillSwitchEnabled {
            killSwitchLabel.stringValue = L("已通电", "Powered On")
            killSwitchLabel.textColor = .systemGreen
        } else {
            killSwitchLabel.stringValue = L("物理断电", "Powered Off")
            killSwitchLabel.textColor = .systemRed
        }

        let policy = PluginManager.shared.permissionPolicy(for: PrismBuiltInAIAddonInstaller.addonID)
        switch policy.level {
        case .readOnly: permissionPopup.selectItem(at: 0)
        case .scopedDirectories: permissionPopup.selectItem(at: 1)
        case .standardUser: permissionPopup.selectItem(at: 2)
        case .unrestricted: permissionPopup.selectItem(at: 3)
        }
        confirmWriteCheckbox.state = requireWriteConfirmation ? .on : .off
        confirmWriteCheckbox.isEnabled = policy.canWriteFiles
        modeSegmented.selectedSegment = (cfg.mode == .lite) ? 0 : 1

        ephemeralBtn.state = activeSession.isEphemeral ? .on : .off
        ephemeralBtn.contentTintColor = activeSession.isEphemeral ? .systemOrange : nil
        ephemeralBadgeLabel.isHidden = !activeSession.isEphemeral

        pinWindowBtn.state = isWindowPinned ? .on : .off
        pinWindowBtn.image = NSImage(
            systemSymbolName: isWindowPinned ? "pin.fill" : "pin",
            accessibilityDescription: L("窗口置顶", "Pin Window")
        )
        pinWindowBtn.contentTintColor = isWindowPinned ? .controlAccentColor : nil

        let enabledSkillCount = activeSession.enabledSkillIDs.count
        skillsBtn.title = cfg.mode == .lite ? L("技能 (@按需)", "Skills (@On-Demand)") : L("技能 (\(enabledSkillCount))", "Skills (\(enabledSkillCount))")

        // 多配置方案快捷切换下拉框
        profilePopup.removeAllItems()
        if cfg.savedProfiles.isEmpty {
            profilePopup.isHidden = true
        } else {
            profilePopup.isHidden = false
            if cfg.activeProfileID == nil {
                let curItem = NSMenuItem(title: L("当前: \(cfg.model)", "Current: \(cfg.model)"), action: nil, keyEquivalent: "")
                curItem.representedObject = nil
                profilePopup.menu?.addItem(curItem)
            }
            for p in cfg.savedProfiles {
                let item = NSMenuItem(title: p.name, action: nil, keyEquivalent: "")
                item.representedObject = p.id.uuidString
                profilePopup.menu?.addItem(item)
            }
            if let activeID = cfg.activeProfileID?.uuidString,
               let matchIdx = profilePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == activeID }) {
                profilePopup.selectItem(at: matchIdx)
            } else {
                profilePopup.selectItem(at: 0)
            }
        }

        refreshWorkspaceUI()
        refreshTokenMeter()

        let running = activeTask != nil
        sendBtn.isEnabled = !running
        stopBtn.isEnabled = running
        if !running {
            let profilePrefix = cfg.activeProfile.map { "\($0.name) · " } ?? ""
            statusLabel.stringValue = "[\(cfg.mode.shortLabel)] \(profilePrefix)\(cfg.model) · \(cfg.rateLimitSummary)"
        }
    }

    @objc private func quickSwitchProfile(_ sender: NSPopUpButton) {
        guard let idStr = sender.selectedItem?.representedObject as? String,
              let id = UUID(uuidString: idStr) else { return }
        do {
            var cfg = try AIAgentConfig.loadStrict()
            guard cfg.applyProfile(id: id) else { return }
            try cfg.saveStrict()
            refreshStateUI()
            if let name = cfg.activeProfile?.name {
                statusLabel.stringValue = L("✓ 已切换配置方案：\(name)（\(cfg.model)）", "✓ Switched profile: \(name) (\(cfg.model))")
            }
        } catch {
            refreshStateUI()
            statusLabel.stringValue = L("✗ 切换配置方案失败：\(error.localizedDescription)", "✗ Failed to switch profile: \(error.localizedDescription)")
        }
    }

    private func refreshWorkspaceUI() {
        workspacePathLabel.stringValue = activeSession.workspacePath
        workspacePathLabel.toolTip = activeSession.workspacePath
        followMainCheckbox.state = followMainWindowDirectory ? .on : .off
        let pinTag = isWindowPinned ? L(" [置顶]", " [Pinned]") : ""
        let tmpTag = activeSession.isEphemeral ? L(" [临时]", " [Temp]") : ""
        window?.title = "Prism Agent — \(activeSession.workspaceDisplayName)\(tmpTag)\(pinTag)"
    }

    private func refreshTokenMeter() {
        let cfg = AIAgentConfig.load()
        let policy = PluginManager.shared.permissionPolicy(for: PrismBuiltInAIAddonInstaller.addonID)
        let contextChars = activeSession.apiHistoryPairs.reduce(0) { $0 + $1.content.count }
        let estHistoryTokens = activeSession.apiHistoryPairs.reduce(0) { $0 + AIContextCompactor.estimateTokens($1.content) + 6 }
        let staticPrefixTokens = AIAgentOrchestrator.estimateContextBreakdown(
            config: cfg,
            enabledSkillIDs: activeSession.enabledSkillIDs,
            policy: policy,
            currentDirectory: activeSession.workspaceURL
        ).staticPrefixTokens
        let currentContextTokens = activeSession.messages.isEmpty ? 0 : (staticPrefixTokens + estHistoryTokens)
        let contextLimit = AITokenUsage.knownContextWindowTokens(for: cfg.model, cachedLimits: cfg.cachedModelContextLimits)

        var parts: [String] = []
        if currentContextTokens > 0 {
            if let limit = contextLimit {
                let usedStr = AITokenUsage.formatCompactTokenCount(currentContextTokens)
                let limitStr = AITokenUsage.formatCompactTokenCount(limit)
                let pctStr = AITokenUsage.formatContextPercent(used: currentContextTokens, limit: limit)
                parts.append(L("上下文 \(usedStr) / \(limitStr) (\(pctStr))", "Context \(usedStr) / \(limitStr) (\(pctStr))"))
            } else {
                parts.append(L("上下文 ≈\(AITokenUsage.formatCompactTokenCount(currentContextTokens)) tok", "Context ≈\(AITokenUsage.formatCompactTokenCount(currentContextTokens)) tok"))
            }
        } else {
            if let limit = contextLimit {
                parts.append(L("上下文 0 / \(AITokenUsage.formatCompactTokenCount(limit)) (0%)", "Context 0 / \(AITokenUsage.formatCompactTokenCount(limit)) (0%)"))
            } else {
                parts.append(L("空白上下文", "Empty Context"))
            }
        }

        if let limit = contextLimit, limit > 0, currentContextTokens > 0 {
            let ratio = Double(currentContextTokens) / Double(limit)
            if ratio >= 0.90 {
                tokenMeterLabel.textColor = .systemRed
            } else if ratio >= 0.75 {
                tokenMeterLabel.textColor = .systemOrange
            } else {
                tokenMeterLabel.textColor = .secondaryLabelColor
            }
        } else {
            tokenMeterLabel.textColor = .secondaryLabelColor
        }

        if activeSession.totalTokens > 0 {
            var cum = L("累计 \(activeSession.totalTokens) tok", "Total \(activeSession.totalTokens) tok")
            if let cost = activeSession.estimatedCostUSD, cost > 0 {
                cum += " · \(AITokenUsage.formatUSD(cost))"
            }
            parts.append(cum)
        }

        var tooltipLines: [String] = []
        if let limit = contextLimit {
            let remaining = max(0, limit - currentContextTokens)
            let pctStr = AITokenUsage.formatContextPercent(used: currentContextTokens, limit: limit)
            tooltipLines.append(L("当前上下文占用：≈\(currentContextTokens) / \(limit) tok（\(pctStr)，剩余约 \(AITokenUsage.formatCompactTokenCount(remaining))）", "Context usage: ≈\(currentContextTokens) / \(limit) tok (\(pctStr), ~\(AITokenUsage.formatCompactTokenCount(remaining)) left)"))
        } else {
            tooltipLines.append(L("当前上下文占用：≈\(currentContextTokens) tok（模型上下文上限未知）", "Context usage: ≈\(currentContextTokens) tok (model context limit unknown)"))
        }
        if currentContextTokens > 0 {
            tooltipLines.append(L("构成：固定前缀 ≈\(staticPrefixTokens) tok + 对话历史 ≈\(estHistoryTokens) tok（不自动截断，可随时手动压缩）", "Breakdown: static prefix ≈\(staticPrefixTokens) tok + history ≈\(estHistoryTokens) tok (no auto-truncation; compact manually anytime)"))
        }

        // 同时区分本轮与会话累计缓存命中率，并在悬停提示中展示精确 token 明细，避免单看累计被历史稀释或误判
        let assistantTurns = activeSession.messages.filter { $0.role == "assistant" }.count
        if activeSession.lastPromptTokens > 0 && activeSession.promptTokens > 0 && (activeSession.cachedPromptTokens > 0 || assistantTurns >= 2) {
            let lastPct = min(100, max(0, Int(round(Double(activeSession.lastCachedPromptTokens) * 100.0 / Double(activeSession.lastPromptTokens)))))
            let cumPct = min(100, max(0, Int(round(Double(activeSession.cachedPromptTokens) * 100.0 / Double(activeSession.promptTokens)))))
            parts.append(L("⚡ 缓存 本轮 \(lastPct)% · 累计 \(cumPct)%", "⚡ Cache Turn \(lastPct)% · Total \(cumPct)%"))
            tooltipLines.append(L("本轮 Prompt Cache 命中：\(activeSession.lastCachedPromptTokens) / \(activeSession.lastPromptTokens) tok（\(lastPct)%）", "Turn Prompt Cache hit: \(activeSession.lastCachedPromptTokens) / \(activeSession.lastPromptTokens) tok (\(lastPct)%)"))
            tooltipLines.append(L("会话累计命中：\(activeSession.cachedPromptTokens) / \(activeSession.promptTokens) tok（\(cumPct)%）", "Session Prompt Cache hit: \(activeSession.cachedPromptTokens) / \(activeSession.promptTokens) tok (\(cumPct)%)"))
        } else if activeSession.promptTokens > 0 && activeSession.cachedPromptTokens > 0 {
            let pct = min(100, max(0, Int(round(Double(activeSession.cachedPromptTokens) * 100.0 / Double(activeSession.promptTokens)))))
            parts.append(L("⚡ 缓存 累计 \(pct)%", "⚡ Cache Total \(pct)%"))
            tooltipLines.append(L("会话累计 Prompt Cache 命中：\(activeSession.cachedPromptTokens) / \(activeSession.promptTokens) tok（\(pct)%）", "Session Prompt Cache hit: \(activeSession.cachedPromptTokens) / \(activeSession.promptTokens) tok (\(pct)%)"))
        }
        tokenMeterLabel.toolTip = tooltipLines.joined(separator: "\n")
        tokenMeterLabel.stringValue = parts.joined(separator: " | ")
        compactBtn.isEnabled = activeSession.messages.count > 4 || contextChars > 2400
    }

    // MARK: - Session Sidebar Rendering & Actions

    @objc private func handleExternalSessionsChanged() {
        reloadSessionSidebar()
    }

    @objc private func handleExternalSkillsChanged() {
        refreshStateUI()
    }

    @objc private func handleExternalConfigChanged() {
        refreshStateUI()
    }

    @objc private func handleLanguageChanged() {
        confirmWriteCheckbox.title = L("写前确认", "Confirm Writes")
        modeSegmented.setLabel(L("极简", "Minimal"), forSegment: 0)
        modeSegmented.setLabel(L("全力", "Full"), forSegment: 1)
        ephemeralBtn.title = L("仅临时", "Temporary")
        newWindowBtn.title = L("新窗口", "New Window")
        settingsBtn.title = L("配置", "Settings")
        changeWorkspaceBtn.title = L("切换工作区…", "Switch Workspace…")
        followMainCheckbox.title = L("跟随主窗口", "Follow Main Window")
        revealWorkspaceBtn.title = L("定位", "Locate")
        ephemeralBadgeLabel.stringValue = L("仅临时 · 不落盘", "Temporary · Not Saved")
        newSessionBtn.title = L("+ 新对话", "+ New Chat")
        batchManageBtn.title = isBatchDeleteMode ? L("完成", "Done") : L("管理", "Manage")
        batchClearUnpinnedBtn.title = L("清未置顶", "Clear Unpinned")
        approvalAllowOnceBtn.title = L("仅放行本次", "Allow Once")
        approvalAllowAutoBtn.title = L("本目录自动放行", "Always Allow Here")
        approvalDenyBtn.title = L("拒绝", "Deny")
        compactBtn.title = L("压缩上下文", "Compact Context")
        clearContextBtn.title = L("清空对话", "Clear Chat")
        sendBtn.title = L("发送", "Send")
        stopBtn.title = L("停止", "Stop")
        let selectedPerm = permissionPopup.indexOfSelectedItem
        permissionPopup.removeAllItems()
        permissionPopup.addItems(withTitles: [L("只读", "Read-Only"), L("仅当前目录", "Workspace Only"), L("标准用户", "Standard User"), L("完全开放", "Full Access")])
        if selectedPerm >= 0 && selectedPerm < permissionPopup.numberOfItems {
            permissionPopup.selectItem(at: selectedPerm)
        }
        refreshStateUI()
        reloadSessionSidebar()
        renderActiveSessionMessages()
    }

    private func reloadSessionSidebar() {
        for v in sessionStack.arrangedSubviews {
            sessionStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let sessions = AIHarnessSessionStore.shared.loadSessions()
        batchSelectAllBtn.title = (!sessions.isEmpty && batchSelectedSessionIDs.count == sessions.count) ? L("取消全选", "Deselect All") : L("全选", "Select All")
        batchDeleteSelectedBtn.title = batchSelectedSessionIDs.isEmpty ? L("删所选", "Delete Selected") : L("删所选(\(batchSelectedSessionIDs.count))", "Delete (\(batchSelectedSessionIDs.count))")
        batchDeleteSelectedBtn.isEnabled = !batchSelectedSessionIDs.isEmpty

        if sessions.isEmpty {
            let emptyLbl = NSTextField(wrappingLabelWithString: L("暂无已保存的历史会话。\n发送消息后将自动保存并绑定当前工作区。", "No saved sessions yet.\nSend a message to auto-save and bind it to this workspace."))
            emptyLbl.font = .systemFont(ofSize: 11)
            emptyLbl.textColor = .tertiaryLabelColor
            emptyLbl.translatesAutoresizingMaskIntoConstraints = false
            sessionStack.addArrangedSubview(emptyLbl)
            emptyLbl.widthAnchor.constraint(equalTo: sessionStack.widthAnchor, constant: -16).isActive = true
            return
        }

        for session in sessions {
            let row = AISessionRowView(
                session: session,
                isActive: session.id == activeSession.id && !activeSession.isEphemeral,
                isBatchMode: isBatchDeleteMode,
                isBatchSelected: batchSelectedSessionIDs.contains(session.id)
            )
            row.translatesAutoresizingMaskIntoConstraints = false
            row.onSelect = { [weak self] in
                self?.switchToSession(session)
            }
            row.onToggleBatchCheck = { [weak self] checked in
                guard let self else { return }
                if checked {
                    self.batchSelectedSessionIDs.insert(session.id)
                } else {
                    self.batchSelectedSessionIDs.remove(session.id)
                }
                self.reloadSessionSidebar()
            }
            row.onTogglePin = { [weak self] in
                AIHarnessSessionStore.shared.togglePin(id: session.id)
                if self?.activeSession.id == session.id {
                    self?.activeSession.isPinned.toggle()
                }
            }
            row.onRename = { [weak self] in
                self?.promptRenameSession(session)
            }
            row.onOpenInNewWindow = { [weak self] in
                guard let self else { return }
                Self.openNewWindow(
                    currentDirectory: session.workspaceURL,
                    session: session,
                    onOpenAddonSettings: self.onOpenAddonSettings,
                    onMutatedDirectory: self.onMutatedDirectory,
                    onRevealDirectory: self.onRevealDirectory,
                    onRequestMainWindowDirectory: self.onRequestMainWindowDirectory
                )
            }
            row.onDelete = { [weak self] in
                if self?.activeSession.id == session.id, self?.activeTask != nil {
                    self?.stopCurrentTask()
                }
                AIHarnessSessionStore.shared.deleteSessions(ids: [session.id])
                if self?.activeSession.id == session.id {
                    self?.startBlankSession(ephemeral: false)
                }
            }
            sessionStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: sessionStack.widthAnchor, constant: -16).isActive = true
        }
    }

    private func switchToSession(_ session: AIHarnessSession) {
        if activeTask != nil {
            stopCurrentTask()
        }
        activeSession = session
        followMainWindowDirectory = false
        autoFollowPendingFirstMessage = false
        lastJunkPaths = []
        cleanJunkBtn.isHidden = true
        refreshStateUI()
        reloadSessionSidebar()
        renderActiveSessionMessages()
    }

    private func startBlankSession(ephemeral: Bool) {
        let cfg = AIAgentConfig.load()
        let liveWorkspace = Self.lastKnownMainDirectory
            ?? onRequestMainWindowDirectory?()
            ?? activeSession.workspaceURL
        let keepSkills = activeSession.enabledSkillIDs.isEmpty ? cfg.enabledSkills : activeSession.enabledSkillIDs
        activeSession = AIHarnessSession(
            title: ephemeral ? L("临时对话", "Temporary Chat") : L("新对话", "New Chat"),
            workspacePath: liveWorkspace.standardizedFileURL.path,
            isPinned: false,
            isEphemeral: ephemeral,
            enabledSkillIDs: keepSkills
        )
        followMainWindowDirectory = true
        autoFollowPendingFirstMessage = true
        lastJunkPaths = []
        cleanJunkBtn.isHidden = true
        refreshStateUI()
        reloadSessionSidebar()
        renderActiveSessionMessages()
    }

    private func promptRenameSession(_ session: AIHarnessSession) {
        let alert = NSAlert()
        alert.messageText = L("重命名历史会话", "Rename Session")
        alert.informativeText = L("绑定工作区：\(session.workspacePath)", "Bound workspace: \(session.workspacePath)")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = session.title
        alert.accessoryView = field
        alert.addButton(withTitle: L("保存", "Save"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newTitle = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty else { return }
        AIHarnessSessionStore.shared.renameSession(id: session.id, newTitle: newTitle)
        if activeSession.id == session.id {
            activeSession.title = newTitle
        }
    }

    // MARK: - Conversation Message Rendering (Collapsible Thinking + Tool Trace Cards)

    private func renderActiveSessionMessages() {
        for v in messageStack.arrangedSubviews {
            messageStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        if activeSession.messages.isEmpty {
            let welcome = makeWelcomeBanner()
            messageStack.addArrangedSubview(welcome)
            welcome.widthAnchor.constraint(equalTo: messageStack.widthAnchor, constant: -32).isActive = true
            quickChipStack.isHidden = false
            return
        }

        quickChipStack.isHidden = true
        for msg in activeSession.messages {
            let card = AIMessageCardView(message: msg)
            card.translatesAutoresizingMaskIntoConstraints = false
            card.onDeleteMessage = { [weak self] msgID in
                self?.deleteSingleMessage(id: msgID)
            }
            card.onExecuteProposedAction = { [weak self] msgID, actID in
                self?.executeProposedAction(messageID: msgID, actionID: actID)
            }
            card.onDismissProposedAction = { [weak self] msgID, actID in
                self?.dismissProposedAction(messageID: msgID, actionID: actID)
            }
            messageStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: messageStack.widthAnchor, constant: -32).isActive = true
        }

        DispatchQueue.main.async { [weak self] in
            self?.scrollMessagesToBottom()
        }
    }

    private func makeWelcomeBanner() -> NSView {
        let box = PrismAIDynamicSurfaceView(
            fill: .controlBackgroundColor,
            border: NSColor.separatorColor.withAlphaComponent(0.55),
            borderWidth: 0.8,
            cornerRadius: 10
        )
        box.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: L("Prism 轻量 Agent 工作台已就绪", "Prism Lightweight Agent Workbench Ready"))
        title.translatesAutoresizingMaskIntoConstraints = false
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        box.addSubview(title)

        let body = NSTextField(wrappingLabelWithString: L("""
        • 当前绑定工作区：\(activeSession.workspacePath)（顶部随时可切换或开启跟随主窗口）
        • 支持 24 项本地文件、视觉与终端工具、可折叠思考链、多开独立窗口与 @skill 按需注入
        • 点击「清空对话」会立即重置本窗口上下文，从零开始；开启「仅临时」则绝不写入本地历史
        """, """
        • Bound workspace: \(activeSession.workspacePath) (switch anytime or enable Follow Main Window above)
        • Includes 24 local file, vision & terminal tools, collapsible reasoning traces, multi-window support & @skill on-demand mentions
        • Click "Clear Chat" to reset this window's context from scratch; enable "Temporary" so messages are never saved to disk
        """))
        body.translatesAutoresizingMaskIntoConstraints = false
        body.font = .systemFont(ofSize: 12)
        body.textColor = .secondaryLabelColor
        box.addSubview(body)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: box.topAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            title.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),

            body.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            body.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            body.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            body.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14)
        ])
        return box
    }

    private func scrollMessagesToBottom() {
        guard let doc = messageScrollView.documentView else { return }
        doc.layoutSubtreeIfNeeded()
        let maxY = max(0, doc.bounds.height - messageScrollView.contentView.bounds.height)
        messageScrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
        messageScrollView.reflectScrolledClipView(messageScrollView.contentView)
    }

    private func deleteSingleMessage(id: UUID) {
        guard activeTask == nil else {
            statusLabel.stringValue = L("请先停止当前生成后再删除消息", "Stop the current generation before deleting messages")
            return
        }
        let lastAssistantID = activeSession.messages.last(where: { $0.role == "assistant" })?.id
        activeSession.messages.removeAll { $0.id == id }
        activeSession.updatedAt = Date()
        if activeSession.messages.isEmpty {
            activeSession.promptTokens = 0
            activeSession.completionTokens = 0
            activeSession.totalTokens = 0
            activeSession.cachedPromptTokens = 0
            activeSession.lastPromptTokens = 0
            activeSession.lastCachedPromptTokens = 0
            activeSession.estimatedCostUSD = nil
        } else if id == lastAssistantID || !activeSession.messages.contains(where: { $0.role == "assistant" }) {
            activeSession.lastPromptTokens = 0
            activeSession.lastCachedPromptTokens = 0
        }
        if !activeSession.isEphemeral {
            AIHarnessSessionStore.shared.saveSession(activeSession)
        }
        refreshTokenMeter()
        renderActiveSessionMessages()
    }

    // MARK: - Toolbar & Workspace Actions

    @objc private func toggleSessionSidebar() {
        isSidebarVisible.toggle()
        sidebarContainer.isHidden = !isSidebarVisible
        bodySplit.adjustSubviews()
        if isSidebarVisible {
            bodySplit.setPosition(224, ofDividerAt: 0)
        }
    }

    @objc private func toggleKillSwitch() {
        do {
            var cfg = try AIAgentConfig.loadStrict()
            cfg.hardKillSwitchEnabled = (killSwitchToggle.state == .on)
            try cfg.saveStrict()
            if !cfg.hardKillSwitchEnabled {
                stopCurrentTask()
            }
            refreshStateUI()
        } catch {
            refreshStateUI()
            statusLabel.stringValue = L("✗ 保存物理总闸状态失败：\(error.localizedDescription)", "✗ Failed to save power switch state: \(error.localizedDescription)")
        }
    }

    @objc private func permissionLevelChanged() {
        let levels: [AddonPermissionLevel] = [.readOnly, .scopedDirectories, .standardUser, .unrestricted]
        let idx = permissionPopup.indexOfSelectedItem
        guard levels.indices.contains(idx) else { return }
        let newLevel = levels[idx]
        var policy = PluginManager.shared.permissionPolicy(for: PrismBuiltInAIAddonInstaller.addonID)
        policy.level = newLevel
        policy.allowCreateAddons = (newLevel == .unrestricted)
        // 切换至任何可写权限级别默认保持写前确认开启
        requireWriteConfirmation = (newLevel != .readOnly)
        if newLevel == .scopedDirectories {
            let wsPath = activeSession.workspacePath
            if !policy.allowedDirectories.contains(wsPath) {
                policy.allowedDirectories.append(wsPath)
            }
        }
        PluginManager.shared.setPermissionPolicy(policy, for: PrismBuiltInAIAddonInstaller.addonID)
        refreshStateUI()
    }

    @objc private func confirmWriteToggled() {
        requireWriteConfirmation = (confirmWriteCheckbox.state == .on)
        refreshStateUI()
    }

    @objc private func toggleEphemeralMode() {
        let nowEphemeral = (ephemeralBtn.state == .on)
        if nowEphemeral {
            if !activeSession.isEphemeral {
                if activeTask != nil { stopCurrentTask() }
                startBlankSession(ephemeral: true)
            }
        } else {
            activeSession.isEphemeral = false
            if activeSession.title == L("临时对话", "Temporary Chat") { activeSession.title = L("新对话", "New Chat") }
            if !activeSession.messages.isEmpty {
                activeSession.autoTitleIfNeeded()
                AIHarnessSessionStore.shared.saveSession(activeSession)
            }
            refreshStateUI()
            reloadSessionSidebar()
        }
    }

    @objc private func toggleWindowPin() {
        isWindowPinned = (pinWindowBtn.state == .on)
        window?.level = isWindowPinned ? .floating : .normal
        refreshStateUI()
    }

    @objc private func openAdditionalWindow() {
        let cfg = AIAgentConfig.load()
        let fresh = AIHarnessSession(
            title: L("新对话", "New Chat"),
            workspacePath: activeSession.workspacePath,
            isEphemeral: activeSession.isEphemeral,
            enabledSkillIDs: activeSession.enabledSkillIDs.isEmpty ? cfg.enabledSkills : activeSession.enabledSkillIDs
        )
        Self.openNewWindow(
            currentDirectory: activeSession.workspaceURL,
            session: fresh,
            onOpenAddonSettings: onOpenAddonSettings,
            onMutatedDirectory: onMutatedDirectory,
            onRevealDirectory: onRevealDirectory,
            onRequestMainWindowDirectory: onRequestMainWindowDirectory
        )
    }

    @objc private func openSettings() {
        onOpenAddonSettings?()
    }

    @objc private func chooseWorkspaceFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = activeSession.workspaceURL
        panel.prompt = L("绑定为工作区", "Bind as Workspace")
        if panel.runModal() == .OK, let picked = panel.url {
            followMainWindowDirectory = false
            autoFollowPendingFirstMessage = false
            setActiveWorkspace(picked, persist: true)
        }
    }

    @objc private func toggleFollowMainDirectory() {
        followMainWindowDirectory = (followMainCheckbox.state == .on)
        autoFollowPendingFirstMessage = false
        // 多主窗场景优先同步最近一次激活主窗口的目录，避免拉取到旧来源窗口的过期路径
        if followMainWindowDirectory,
           let liveDir = Self.lastKnownMainDirectory ?? onRequestMainWindowDirectory?() {
            setActiveWorkspace(liveDir, persist: true)
        }
    }

    @objc private func revealBoundWorkspace() {
        onRevealDirectory?(activeSession.workspaceURL)
    }

    @objc private func createNewSession() {
        if activeTask != nil { stopCurrentTask() }
        startBlankSession(ephemeral: activeSession.isEphemeral)
    }

    @objc private func toggleBatchDeleteMode() {
        isBatchDeleteMode.toggle()
        if !isBatchDeleteMode {
            batchSelectedSessionIDs.removeAll()
        }
        batchManageBtn.title = isBatchDeleteMode ? L("完成", "Done") : L("管理", "Manage")
        batchBar.isHidden = !isBatchDeleteMode
        batchBarHeightConstraint?.constant = isBatchDeleteMode ? 28 : 0
        reloadSessionSidebar()
    }

    @objc private func batchToggleSelectAll() {
        let allIDs = Set(AIHarnessSessionStore.shared.loadSessions().map(\.id))
        if batchSelectedSessionIDs.count == allIDs.count {
            batchSelectedSessionIDs.removeAll()
        } else {
            batchSelectedSessionIDs = allIDs
        }
        reloadSessionSidebar()
    }

    @objc private func batchDeleteSelectedSessions() {
        guard !batchSelectedSessionIDs.isEmpty else { return }
        let toDelete = batchSelectedSessionIDs
        let removed = AIHarnessSessionStore.shared.deleteSessions(ids: toDelete)
        batchSelectedSessionIDs.removeAll()
        if toDelete.contains(activeSession.id) {
            stopCurrentTask()
            startBlankSession(ephemeral: false)
        }
        statusLabel.stringValue = L("已批量删除 \(removed) 个历史会话", "Deleted \(removed) sessions")
        reloadSessionSidebar()
    }

    @objc private func batchClearAllUnpinned() {
        let removed = AIHarnessSessionStore.shared.deleteAllUnpinned()
        batchSelectedSessionIDs.removeAll()
        if !activeSession.isPinned && !activeSession.isEphemeral {
            stopCurrentTask()
            startBlankSession(ephemeral: false)
        }
        statusLabel.stringValue = L("已清空 \(removed) 个未置顶会话（置顶会话已保留）", "Cleared \(removed) unpinned sessions (pinned sessions kept)")
        reloadSessionSidebar()
    }

    @objc private func showSkillsPopover(_ sender: NSButton) {
        if let pop = skillsPopover, pop.isShown {
            pop.close()
            return
        }
        let vc = AISkillsPopoverViewController(
            enabledSkillIDs: Set(activeSession.enabledSkillIDs),
            onToggleSkill: { [weak self] skillID, enabled in
                guard let self else { return }
                var set = Set(self.activeSession.enabledSkillIDs)
                if enabled { set.insert(skillID) } else { set.remove(skillID) }
                self.activeSession.enabledSkillIDs = Array(set).sorted()
                do {
                    var cfg = try AIAgentConfig.loadStrict()
                    cfg.enabledSkills = self.activeSession.enabledSkillIDs
                    try cfg.saveStrict()
                } catch {
                    self.statusLabel.stringValue = L("✗ 保存 Skill 开关失败：\(error.localizedDescription)", "✗ Failed to save Skill toggle: \(error.localizedDescription)")
                    self.refreshStateUI()
                    return
                }
                if !self.activeSession.isEphemeral && !self.activeSession.messages.isEmpty {
                    AIHarnessSessionStore.shared.saveSession(self.activeSession)
                }
                self.refreshStateUI()
            },
            onInstallSkill: { [weak self] installed in
                guard let self else { return }
                if !self.activeSession.enabledSkillIDs.contains(installed.id) {
                    self.activeSession.enabledSkillIDs.append(installed.id)
                }
                do {
                    var cfg = try AIAgentConfig.loadStrict()
                    if !cfg.enabledSkills.contains(installed.id) {
                        cfg.enabledSkills.append(installed.id)
                        try cfg.saveStrict()
                    }
                } catch {
                    self.statusLabel.stringValue = L("✗ 保存新装 Skill 失败：\(error.localizedDescription)", "✗ Failed to save newly installed Skill: \(error.localizedDescription)")
                    self.refreshStateUI()
                    return
                }
                if !self.activeSession.isEphemeral && !self.activeSession.messages.isEmpty {
                    AIHarnessSessionStore.shared.saveSession(self.activeSession)
                }
                self.refreshStateUI()
                self.statusLabel.stringValue = L("已安装并启用 Skill「\(installed.name)」", "Installed and enabled Skill \"\(installed.name)\"")
            },
            onOpenSkillsFolder: { [weak self] dirURL in
                self?.onRevealDirectory?(dirURL)
            }
        )
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.contentSize = NSSize(width: 340, height: 340)
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
        skillsPopover = pop
    }

    @objc private func compactCurrentContext() {
        guard activeTask == nil else {
            statusLabel.stringValue = L("请先停止当前生成后再压缩上下文", "Stop the current generation before compacting context")
            return
        }
        let beforeTokens = activeSession.apiHistoryPairs.reduce(0) { $0 + AIContextCompactor.estimateTokens($1.content) }
        let compacted = AIContextCompactor.compactSessionMessages(activeSession.messages)
        guard compacted.count < activeSession.messages.count else {
            statusLabel.stringValue = L("当前对话已足够精简，无需压缩", "Current conversation is already concise; no compaction needed")
            return
        }
        activeSession.messages = compacted
        activeSession.updatedAt = Date()
        let afterTokens = activeSession.apiHistoryPairs.reduce(0) { $0 + AIContextCompactor.estimateTokens($1.content) }
        if !activeSession.isEphemeral {
            AIHarnessSessionStore.shared.saveSession(activeSession)
        }
        renderActiveSessionMessages()
        refreshTokenMeter()
        let saved = max(0, beforeTokens - afterTokens)
        statusLabel.stringValue = L("上下文已压缩，节省约 \(saved) tokens", "Context compacted, saving ~\(saved) tokens")
    }

    @objc private func clearConversationContext() {
        if activeTask != nil { stopCurrentTask() }
        resolvePendingWrite(with: .deny)
        activeSession.messages.removeAll()
        activeSession.promptTokens = 0
        activeSession.completionTokens = 0
        activeSession.totalTokens = 0
        activeSession.cachedPromptTokens = 0
        activeSession.lastPromptTokens = 0
        activeSession.lastCachedPromptTokens = 0
        activeSession.estimatedCostUSD = nil
        activeSession.updatedAt = Date()
        if !activeSession.isEphemeral {
            AIHarnessSessionStore.shared.saveSession(activeSession)
        }
        lastJunkPaths = []
        cleanJunkBtn.isHidden = true
        renderActiveSessionMessages()
        refreshTokenMeter()
        statusLabel.stringValue = L("已清空当前对话与上下文，下一轮将从空白开始", "Cleared chat and context; next turn starts fresh")
    }

    @objc private func quickChipClicked(_ sender: NSButton) {
        guard let prompt = sender.identifier?.rawValue else { return }
        inputView.string = prompt
        sendMessage()
    }

    // MARK: - Inline Write Approval Flow

    private func requestInlineWriteApproval(toolName: String, summary: String) async -> AIWriteApprovalDecision {
        await withCheckedContinuation { continuation in
            // 防止重入覆写导致旧 continuation 永久挂死
            if let old = pendingWriteContinuation {
                pendingWriteContinuation = nil
                old.resume(returning: .deny)
            }
            pendingWriteContinuation = continuation
            let isHighRisk = AIAgentOrchestrator.highRiskToolNames.contains(toolName)
            approvalTitleLabel.stringValue = isHighRisk ? L("高危操作二次确认：\(toolName)", "High-Risk Confirmation: \(toolName)") : L("写入确认：\(toolName)", "Write Confirmation: \(toolName)")
            approvalDetailTextView.string = summary
            approvalDetailTextView.scrollToBeginningOfDocument(nil)
            approvalAllowAutoBtn.isHidden = isHighRisk
            // 安全策略：绝不将回车绑定为批准写入快捷键，避免误按确认
            approvalAllowOnceBtn.keyEquivalent = ""
            approvalBanner.isHidden = false
            let lineCount = max(2, min(10, summary.components(separatedBy: "\n").count + (summary.count / 72)))
            approvalHeightConstraint?.constant = min(240, max(108, CGFloat(78 + lineCount * 15)))
            window?.contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func resolvePendingWrite(with decision: AIWriteApprovalDecision) {
        guard let cont = pendingWriteContinuation else { return }
        pendingWriteContinuation = nil
        approvalBanner.isHidden = true
        approvalHeightConstraint?.constant = 0
        window?.contentView?.layoutSubtreeIfNeeded()
        cont.resume(returning: decision)
    }

    @objc private func approveWriteOnce() { resolvePendingWrite(with: .allowOnce) }
    @objc private func approveWriteWorkspaceAuto() { resolvePendingWrite(with: .allowWorkspaceAuto) }
    @objc private func denyWriteAction() { resolvePendingWrite(with: .deny) }

    // MARK: - Send / Stop Turn

    @objc private func sendMessage() {
        let prompt = inputView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, activeTask == nil else { return }

        let cfg = AIAgentConfig.load()
        guard cfg.hardKillSwitchEnabled else {
            activeSession.messages.append(AIHarnessMessage(
                role: "system",
                content: AIAgentError.killSwitchEngaged.localizedDescription
            ))
            renderActiveSessionMessages()
            return
        }

        inputView.string = ""
        let targetSessionID = activeSession.id
        let historySnapshot = activeSession.apiHistoryPairs
        let workspaceURL = activeSession.workspaceURL
        let enabledSkills = activeSession.enabledSkillIDs
        let allSkills = AICustomSkillStore.shared.allAvailableSkills()
        let mention = AICustomSkillStore.extractOneShotSkillMentions(from: prompt, availableSkills: allSkills)
        let allowedMenuSkills = menuInsertedSkillIDs
        menuInsertedSkillIDs.removeAll()
        // 安全策略：仅当用户通过 `@` 菜单显式点选插入 Skill 时才允许单轮临时解锁，防止粘贴文本注入解锁高危工具
        let verifiedMentionIDs = mention.skillIDs.filter { id in
            let lower = id.lowercased()
            let shortLower = (id.hasPrefix("custom:") ? String(id.dropFirst("custom:".count)) : id).lowercased()
            return allowedMenuSkills.contains(lower) || allowedMenuSkills.contains(shortLower)
        }
        let effectivePrompt = verifiedMentionIDs.isEmpty ? prompt : (mention.cleanedPrompt.isEmpty ? prompt : mention.cleanedPrompt)
        let oneShotOnlyIDs = verifiedMentionIDs.filter { !enabledSkills.contains($0) }
        let oneShotSkillsText = oneShotOnlyIDs.isEmpty
            ? ""
            : AICustomSkillStore.shared.buildActiveSkillsPrompt(enabledIDs: oneShotOnlyIDs)
        let initialAPIContent = AIAgentOrchestrator.buildUserMessageAPIContent(
            userPrompt: effectivePrompt,
            currentDirectory: workspaceURL,
            oneShotSkillsText: oneShotSkillsText
        )

        let hadPriorUserMessage = activeSession.messages.contains { $0.role == "user" }
        let userMsg = AIHarnessMessage(role: "user", content: prompt, apiContent: initialAPIContent)
        let userMsgID = userMsg.id
        activeSession.messages.append(userMsg)
        if !hadPriorUserMessage && autoFollowPendingFirstMessage {
            followMainWindowDirectory = false
            autoFollowPendingFirstMessage = false
            followMainCheckbox.state = .off
        }
        activeSession.autoTitleIfNeeded()
        activeSession.updatedAt = Date()
        if !activeSession.isEphemeral {
            AIHarnessSessionStore.shared.saveSession(activeSession)
        }
        renderActiveSessionMessages()
        reloadSessionSidebar()

        final class AIStatusTextBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String
            init(_ initial: String) { self.value = initial }
            func get() -> String { lock.lock(); defer { lock.unlock() }; return value }
            func set(_ v: String) { lock.lock(); defer { lock.unlock() }; value = v }
        }
        sendBtn.isEnabled = false
        stopBtn.isEnabled = true
        let turnStartTime = Date()
        let statusBox = AIStatusTextBox(L("正在连接 \(cfg.model)…", "Connecting to \(cfg.model)…"))
        let formatElapsed: @Sendable (Int) -> String = { sec in
            let s = max(0, sec)
            if s < 60 { return "\(s)s" }
            let m = s / 60
            return String(format: "%dm %02ds", m, s % 60)
        }
        statusLabel.stringValue = L("\(statusBox.get()) · 已连接 0s（可随时点「停止」取消）", "\(statusBox.get()) · Connected 0s (click \"Stop\" anytime)")

        let requireConfirm = (confirmWriteCheckbox.state == .on)
        let currentTaskID = UUID()
        activeTaskID = currentTaskID

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let ticker = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled, let self, self.activeTaskID == currentTaskID else { break }
                    let elapsed = Int(Date().timeIntervalSince(turnStartTime))
                    self.statusLabel.stringValue = L("\(statusBox.get()) · 已连接 \(formatElapsed(elapsed))（可随时点「停止」取消）", "\(statusBox.get()) · Connected \(formatElapsed(elapsed)) (click \"Stop\" anytime)")
                }
            }
            defer { ticker.cancel() }
            do {
                let result = try await AIAgentOrchestrator.shared.runChatTurn(
                    userPrompt: effectivePrompt,
                    history: historySnapshot,
                    currentDirectory: workspaceURL,
                    config: cfg,
                    requireWriteConfirmation: requireConfirm,
                    enabledSkillIDs: enabledSkills,
                    oneShotSkillIDs: mention.skillIDs,
                    onConfirmWrite: { [weak self] toolName, summary in
                        guard let self, await self.activeTaskID == currentTaskID else { return .deny }
                        return await self.requestInlineWriteApproval(toolName: toolName, summary: summary)
                    },
                    onStatusUpdate: { [weak self] msg in
                        statusBox.set(msg)
                        Task { @MainActor [weak self] in
                            guard let self, self.activeTaskID == currentTaskID else { return }
                            let elapsed = Int(Date().timeIntervalSince(turnStartTime))
                            self.statusLabel.stringValue = L("\(msg) · 已连接 \(formatElapsed(elapsed))（可随时点「停止」取消）", "\(msg) · Connected \(formatElapsed(elapsed)) (click \"Stop\" anytime)")
                        }
                    }
                )
                ticker.cancel()

                guard self.activeTaskID == currentTaskID, self.activeSession.id == targetSessionID else {
                    if self.activeTaskID == currentTaskID {
                        self.activeTask = nil
                        self.activeTaskID = nil
                        self.refreshStateUI()
                    }
                    return
                }
                let traces = result.toolCalls.map {
                    AIToolTraceItem(toolName: $0.toolName, summary: $0.summary, ok: $0.ok)
                }
                if !result.sentUserContent.isEmpty,
                   let uIdx = self.activeSession.messages.firstIndex(where: { $0.id == userMsgID }) {
                    self.activeSession.messages[uIdx].apiContent = result.sentUserContent
                }
                let assistantMsg = AIHarnessMessage(
                    role: "assistant",
                    content: result.replyText,
                    reasoning: result.reasoningText,
                    toolSteps: traces,
                    proposedActions: result.proposedActions,
                    modelName: cfg.model,
                    tokenMeta: result.usage.formattedSummary.isEmpty ? nil : result.usage.formattedSummary
                )
                self.activeSession.messages.append(assistantMsg)
                self.activeSession.promptTokens += result.usage.promptTokens
                self.activeSession.completionTokens += result.usage.completionTokens
                self.activeSession.totalTokens += result.usage.totalTokens
                self.activeSession.cachedPromptTokens += result.usage.cachedPromptTokens
                self.activeSession.lastPromptTokens = result.usage.promptTokens
                self.activeSession.lastCachedPromptTokens = result.usage.cachedPromptTokens
                if let c = result.usage.estimatedCostUSD {
                    self.activeSession.estimatedCostUSD = (self.activeSession.estimatedCostUSD ?? 0) + c
                }
                self.activeSession.updatedAt = Date()

                let scannedJunk = result.toolCalls.flatMap(\.junkPaths)
                if !scannedJunk.isEmpty {
                    self.lastJunkPaths = scannedJunk
                    self.cleanJunkBtn.title = L("清理垃圾(\(scannedJunk.count))", "Clean Junk (\(scannedJunk.count))")
                    self.cleanJunkBtn.isHidden = false
                }
                if result.mutatedFiles {
                    self.onMutatedDirectory?()
                }
                if !self.activeSession.isEphemeral {
                    AIHarnessSessionStore.shared.saveSession(self.activeSession)
                }
                self.activeTask = nil
                self.activeTaskID = nil
                self.renderActiveSessionMessages()
                self.reloadSessionSidebar()
                self.refreshStateUI()
            } catch is CancellationError {
                guard self.activeTaskID == currentTaskID else { return }
                self.activeTask = nil
                self.activeTaskID = nil
                self.resolvePendingWrite(with: .deny)
                self.statusLabel.stringValue = L("已停止本次生成", "Generation stopped")
                self.refreshStateUI()
            } catch {
                guard self.activeTaskID == currentTaskID else { return }
                self.activeTask = nil
                self.activeTaskID = nil
                self.resolvePendingWrite(with: .deny)
                self.activeSession.messages.append(AIHarnessMessage(
                    role: "system",
                    content: L("请求失败：\(error.localizedDescription)", "Request failed: \(error.localizedDescription)")
                ))
                self.renderActiveSessionMessages()
                self.statusLabel.stringValue = L("发生错误", "Error")
                self.refreshStateUI()
            }
        }
    }

    @objc private func agentModeChanged(_ sender: NSSegmentedControl) {
        let nextMode: AIAgentMode = (sender.selectedSegment == 0) ? .lite : .full
        do {
            var cfg = try AIAgentConfig.loadStrict()
            guard cfg.mode != nextMode else { return }
            cfg.mode = nextMode
            try cfg.saveStrict()
            for wc in AIAssistantWindowController.openWindows {
                wc.refreshStateUI()
            }
            statusLabel.stringValue = nextMode == .lite
                ? L("已切换至「极简省流」：仅 7 个核心工具 + 零默认 Skill（输入 @ 按需点名）", "Switched to Minimal mode: 7 core tools + zero default skills (type @ on demand)")
                : L("已切换至「全力模式」：完整工具集 + 已启用的 Skill", "Switched to Full mode: all tools + enabled skills")
        } catch {
            refreshStateUI()
            statusLabel.stringValue = L("✗ 切换运行模式失败：\(error.localizedDescription)", "✗ Failed to switch run mode: \(error.localizedDescription)")
        }
    }

    private func showAtSkillMentionMenu() {
        let skills = AICustomSkillStore.shared.allAvailableSkills()
        guard !skills.isEmpty else { return }
        let menu = NSMenu(title: L("按需插入 Skill", "Insert Skill On-Demand"))
        let header = NSMenuItem(title: L("单轮点名 Skill（仅对本条消息生效）", "Single-turn Skill mention (applies to this message only)"), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        for skill in skills {
            // 去掉 custom: 前缀，与 extractOneShotSkillMentions 保持一致
            let shortID = skill.id.hasPrefix("custom:") ? String(skill.id.dropFirst("custom:".count)) : skill.id
            let estTok = AIContextCompactor.estimateTokens(skill.content)
            let item = NSMenuItem(
                title: "@\(shortID) — \(skill.name) (≈\(estTok) tok)",
                action: #selector(insertSkillMentionFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = shortID
            menu.addItem(item)
        }

        let sel = inputView.selectedRange()
        var popPoint = NSPoint(x: 12, y: inputView.bounds.height - 8)
        if let lm = inputView.layoutManager, let tc = inputView.textContainer {
            let glyphIdx = lm.glyphIndexForCharacter(at: max(0, sel.location - 1))
            let rect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIdx, length: 1), in: tc)
            popPoint = NSPoint(
                x: rect.minX + inputView.textContainerOrigin.x,
                y: rect.maxY + inputView.textContainerOrigin.y + 4
            )
        }
        menu.popUp(positioning: nil, at: popPoint, in: inputView)
    }

    @objc private func insertSkillMentionFromMenu(_ sender: NSMenuItem) {
        guard let shortID = sender.representedObject as? String else { return }
        menuInsertedSkillIDs.insert(shortID.lowercased())
        menuInsertedSkillIDs.insert("custom:\(shortID.lowercased())")
        let sel = inputView.selectedRange()
        let nsText = inputView.string as NSString
        // 如果光标前刚刚输入了 "@" 或全角 "＠"，则直接补全为 "@<shortID> "，避免出现 "@@"
        if sel.location > 0 {
            let prevRange = NSRange(location: sel.location - 1, length: 1)
            let prevChar = nsText.substring(with: prevRange)
            if prevChar == "@" {
                inputView.insertText("\(shortID) ", replacementRange: sel)
                return
            } else if prevChar == "＠" {
                let replaceRange = NSRange(location: sel.location - 1, length: sel.length + 1)
                inputView.insertText("@\(shortID) ", replacementRange: replaceRange)
                return
            }
        }
        inputView.insertText("@\(shortID) ", replacementRange: sel)
    }

    private func executeProposedAction(messageID: UUID, actionID: UUID) {
        // 防双击重入并发重复执行
        guard !inFlightProposedActionIDs.contains(actionID) else { return }
        guard let mIdx = activeSession.messages.firstIndex(where: { $0.id == messageID }),
              let aIdx = activeSession.messages[mIdx].proposedActions.firstIndex(where: { $0.id == actionID }) else { return }
        let action = activeSession.messages[mIdx].proposedActions[aIdx]
        guard !action.isExecuted && !action.isDismissed else { return }

        let workspacePath = activeSession.workspacePath
        let basePolicy = PluginManager.shared.permissionPolicy(for: PrismBuiltInAIAddonInstaller.addonID)
        guard basePolicy.canWriteFiles else {
            statusLabel.stringValue = L("当前权限等级（\(basePolicy.level.displayName)）禁止写入，请先切换权限后再执行", "Current permission level (\(basePolicy.level.displayName)) disallows writing; switch permission level first")
            return
        }
        // 合并当前绑定工作区至 .scopedDirectories，消除合法清理 100% 被拦截缺陷
        let policy = AIAgentOrchestrator.effectivePolicy(base: basePolicy, workspacePath: workspacePath)
        let targetSessionID = activeSession.id
        let isEphemeralSession = activeSession.isEphemeral
        let paths = action.paths

        inFlightProposedActionIDs.insert(actionID)
        statusLabel.stringValue = L("正在安全移入废纸篓（\(paths.count) 项）…", "Moving \(paths.count) items safely to Trash…")

        Task.detached(priority: .userInitiated) {
            var trashed = 0
            var skippedCloud = 0
            var skippedPolicy = 0
            var failedCount = 0
            let fm = FileManager.default
            for rawPath in paths {
                let stdPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path
                guard policy.isPathAllowed(stdPath),
                      !AIAgentOrchestrator.isProtectedTrashTarget(stdPath, workspacePath: workspacePath) else {
                    skippedPolicy += 1
                    continue
                }
                if CloudGuard.isDatalessOrSymlinkTargetDataless(URL(fileURLWithPath: stdPath)) {
                    skippedCloud += 1
                    continue
                }
                guard fm.fileExists(atPath: stdPath) else { continue }
                do {
                    let srcURL = URL(fileURLWithPath: stdPath)
                    var resulting: NSURL?
                    try fm.trashItem(at: srcURL, resultingItemURL: &resulting)
                    if let trashedURL = resulting as URL? {
                        FileLifecycleCoordinator.shared.emit(.moved(from: srcURL, to: trashedURL))
                    }
                    trashed += 1
                } catch {
                    failedCount += 1
                }
            }
            let finalTrashed = trashed
            let finalSkippedCloud = skippedCloud
            let finalSkippedPolicy = skippedPolicy
            let finalFailedCount = failedCount
            // 局部失败或策略/云端拦截时不亮绿色成功
            let succeeded = (finalFailedCount == 0 && finalSkippedPolicy == 0 && finalSkippedCloud == 0)
            await MainActor.run { [weak self] in
                self?.inFlightProposedActionIDs.remove(actionID)
                // 即使用户中途切走会话或关闭窗口，也必须将执行状态持久化到目标会话
                if let self, self.activeSession.id == targetSessionID {
                    if let cmIdx = self.activeSession.messages.firstIndex(where: { $0.id == messageID }),
                       let caIdx = self.activeSession.messages[cmIdx].proposedActions.firstIndex(where: { $0.id == actionID }) {
                        self.activeSession.messages[cmIdx].proposedActions[caIdx].isExecuted = succeeded
                        self.activeSession.updatedAt = Date()
                        if !isEphemeralSession {
                            AIHarnessSessionStore.shared.saveSession(self.activeSession)
                        }
                    }
                } else if !isEphemeralSession {
                    var sessions = AIHarnessSessionStore.shared.loadSessions()
                    if let sIdx = sessions.firstIndex(where: { $0.id == targetSessionID }),
                       let cmIdx = sessions[sIdx].messages.firstIndex(where: { $0.id == messageID }),
                       let caIdx = sessions[sIdx].messages[cmIdx].proposedActions.firstIndex(where: { $0.id == actionID }) {
                        sessions[sIdx].messages[cmIdx].proposedActions[caIdx].isExecuted = succeeded
                        sessions[sIdx].updatedAt = Date()
                        AIHarnessSessionStore.shared.saveSession(sessions[sIdx])
                    }
                }
                guard let self else { return }
                if finalTrashed > 0 {
                    self.onMutatedDirectory?()
                }
                var notes: [String] = [L("已安全移入废纸篓 \(finalTrashed) 项", "Moved \(finalTrashed) items safely to Trash")]
                if finalSkippedCloud > 0 { notes.append(L("跳过云端未下载 \(finalSkippedCloud) 项", "skipped \(finalSkippedCloud) cloud-only items")) }
                if finalSkippedPolicy > 0 { notes.append(L("权限/根目录保护拦截 \(finalSkippedPolicy) 项", "blocked \(finalSkippedPolicy) by permission/root guard")) }
                if finalFailedCount > 0 { notes.append(L("失败 \(finalFailedCount) 项", "\(finalFailedCount) failed")) }
                self.statusLabel.stringValue = notes.joined(separator: " · ")
                if self.activeSession.id == targetSessionID {
                    self.renderActiveSessionMessages()
                }
            }
        }
    }

    private func dismissProposedAction(messageID: UUID, actionID: UUID) {
        guard !inFlightProposedActionIDs.contains(actionID) else { return }
        guard let mIdx = activeSession.messages.firstIndex(where: { $0.id == messageID }),
              let aIdx = activeSession.messages[mIdx].proposedActions.firstIndex(where: { $0.id == actionID }) else { return }
        activeSession.messages[mIdx].proposedActions[aIdx].isDismissed = true
        activeSession.updatedAt = Date()
        if !activeSession.isEphemeral {
            AIHarnessSessionStore.shared.saveSession(activeSession)
        }
        renderActiveSessionMessages()
    }

    @objc private func stopCurrentTask() {
        activeTaskID = nil
        resolvePendingWrite(with: .deny)
        activeTask?.cancel()
        activeTask = nil
        refreshStateUI()
    }

    @objc private func moveScannedJunkToTrash() {
        guard !lastJunkPaths.isEmpty else { return }
        // 旧按钮统一走权限策略 + 根目录保护 + CloudGuard.isDataless 校验
        let workspacePath = activeSession.workspacePath
        let basePolicy = PluginManager.shared.permissionPolicy(for: PrismBuiltInAIAddonInstaller.addonID)
        guard basePolicy.canWriteFiles else {
            statusLabel.stringValue = L("当前权限等级（\(basePolicy.level.displayName)）禁止写入，请先切换权限后再清理", "Current permission level (\(basePolicy.level.displayName)) disallows writing; switch permission level first")
            return
        }
        let policy = AIAgentOrchestrator.effectivePolicy(base: basePolicy, workspacePath: workspacePath)
        let fm = FileManager.default
        var urls: [URL] = []
        var skippedPolicy = 0
        var skippedCloud = 0
        for raw in lastJunkPaths {
            let stdPath = URL(fileURLWithPath: raw).standardizedFileURL.path
            guard policy.isPathAllowed(stdPath),
                  !AIAgentOrchestrator.isProtectedTrashTarget(stdPath, workspacePath: workspacePath) else {
                skippedPolicy += 1
                continue
            }
            let u = URL(fileURLWithPath: stdPath)
            if CloudGuard.isDatalessOrSymlinkTargetDataless(u) {
                skippedCloud += 1
                continue
            }
            if fm.fileExists(atPath: stdPath) {
                urls.append(u)
            }
        }
        guard !urls.isEmpty else {
            cleanJunkBtn.isHidden = true
            var notes: [String] = [L("无可安全清理的项目", "No safe-to-clean items")]
            if skippedCloud > 0 { notes.append(L("跳过云端未下载 \(skippedCloud) 项", "skipped \(skippedCloud) cloud-only items")) }
            if skippedPolicy > 0 { notes.append(L("权限/根目录保护拦截 \(skippedPolicy) 项", "blocked \(skippedPolicy) by permission/root guard")) }
            statusLabel.stringValue = notes.joined(separator: " · ")
            return
        }
        let alert = NSAlert()
        alert.messageText = L("将 \(urls.count) 项扫描到的垃圾安全移入废纸篓？", "Move \(urls.count) scanned junk items safely to Trash?")
        alert.informativeText = L("所有项目均移入系统废纸篓，随时可恢复。", "All items are moved to system Trash and can be restored anytime.")
        alert.addButton(withTitle: L("移入废纸篓", "Move to Trash"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var moved = 0
        var failed = 0
        for u in urls {
            do {
                var resulting: NSURL?
                try fm.trashItem(at: u, resultingItemURL: &resulting)
                if let trashedURL = resulting as URL? {
                    FileLifecycleCoordinator.shared.emit(.moved(from: u, to: trashedURL))
                }
                moved += 1
            } catch {
                failed += 1
            }
        }
        lastJunkPaths = []
        cleanJunkBtn.isHidden = true
        var notes: [String] = [L("已将 \(moved) 项垃圾安全移入废纸篓", "Moved \(moved) junk items safely to Trash")]
        if skippedCloud > 0 { notes.append(L("跳过云端未下载 \(skippedCloud) 项", "skipped \(skippedCloud) cloud-only items")) }
        if skippedPolicy > 0 { notes.append(L("权限拦截 \(skippedPolicy) 项", "\(skippedPolicy) blocked by policy")) }
        if failed > 0 { notes.append(L("失败 \(failed) 项", "\(failed) failed")) }
        statusLabel.stringValue = notes.joined(separator: " · ")
        if moved > 0 {
            onMutatedDirectory?()
        }
    }

    // MARK: - NSWindowDelegate Cleanup

    public func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        resolvePendingWrite(with: .deny)
        activeTask?.cancel()
        activeTask = nil
        skillsPopover?.close()
        skillsPopover = nil
        onOpenAddonSettings = nil
        onMutatedDirectory = nil
        onRevealDirectory = nil
        onRequestMainWindowDirectory = nil
        Self.openWindows.removeAll { $0 === self }
    }
}

// MARK: - Flipped Containers for Smooth Top-Down Native Stack Scrolling

@MainActor
private final class PrismFlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class PrismFlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Custom Chat Input TextView (Enter Sends, Shift+Enter Newline, Esc Stops)

@MainActor
private final class PrismAIDynamicSurfaceView: NSView {
    var fillColor: NSColor
    var borderColor: NSColor?
    var borderWidth: CGFloat
    var cornerRadius: CGFloat

    init(fill: NSColor, border: NSColor? = nil, borderWidth: CGFloat = 0, cornerRadius: CGFloat = 0) {
        self.fillColor = fill
        self.borderColor = border
        self.borderWidth = borderWidth
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = self.fillColor.cgColor
            layer.borderColor = self.borderColor?.cgColor
            layer.borderWidth = self.borderWidth
            layer.cornerRadius = self.cornerRadius
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private final class PrismAIChatInputTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onAtSymbolTyped: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        backgroundColor = .textBackgroundColor
        textColor = .labelColor
        insertionPointColor = .labelColor
        typingAttributes = [
            .font: font ?? NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.labelColor
        ]
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a":
                selectAll(nil)
                return true
            case "c":
                copy(nil)
                return true
            case "v":
                pasteAsPlainText(nil)
                return true
            case "x":
                cut(nil)
                return true
            case "z":
                undoManager?.undo()
                return true
            default:
                break
            }
        } else if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
            undoManager?.redo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // IME 组合态（中文/日文选词中）直接放行，避免回车/ESC 误提交或清空
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }
        let nonShiftMods = event.modifierFlags.intersection([.command, .option, .control])
        if (event.keyCode == 36 || event.keyCode == 76) && nonShiftMods.isEmpty {
            if event.modifierFlags.contains(.shift) {
                super.keyDown(with: event)
            } else {
                onSubmit?()
            }
            return
        }
        if event.keyCode == 53 && nonShiftMods.isEmpty {
            onCancel?()
            return
        }
        super.keyDown(with: event)
        if !hasMarkedText() && (event.characters == "@" || event.characters == "＠") {
            onAtSymbolTyped?()
        }
    }
}

// MARK: - Native Message Card View (with Collapsible Thinking Chain & Tool Trace Disclosure)

@MainActor
private final class AIMessageCardView: NSView {
    private let message: AIHarnessMessage
    var onDeleteMessage: ((UUID) -> Void)?
    var onExecuteProposedAction: ((UUID, UUID) -> Void)?
    var onDismissProposedAction: ((UUID, UUID) -> Void)?

    private var isReasoningExpanded = false
    private var reasoningToggleBtn: NSButton?
    private var reasoningTextField: NSTextField?

    private var isToolsExpanded = false
    private var toolsToggleBtn: NSButton?
    private var toolsTextField: NSTextField?

    init(message: AIHarnessMessage) {
        self.message = message
        super.init(frame: .zero)
        setupCard()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        let isUser = message.role == "user"
        let isSystem = message.role == "system"
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.cornerRadius = 9
            layer.borderWidth = 0.8
            if isUser {
                layer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
                layer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.35).cgColor
            } else if isSystem {
                layer.backgroundColor = NSColor.systemRed.withAlphaComponent(0.11).cgColor
                layer.borderColor = NSColor.systemRed.withAlphaComponent(0.38).cgColor
            } else {
                layer.backgroundColor = NSColor.controlBackgroundColor.cgColor
                layer.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func setupCard() {
        wantsLayer = true
        needsDisplay = true

        let isUser = message.role == "user"
        let isSystem = message.role == "system"

        let vStack = NSStackView()
        vStack.translatesAutoresizingMaskIntoConstraints = false
        vStack.orientation = .vertical
        vStack.alignment = .leading
        vStack.spacing = 6
        vStack.edgeInsets = NSEdgeInsets(top: 9, left: 12, bottom: 10, right: 12)
        addSubview(vStack)

        // Header Row
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6

        let roleTitle = isUser ? L("你", "You") : (isSystem ? L("系统提示", "System") : (message.modelName ?? "Prism Agent"))
        let roleLbl = NSTextField(labelWithString: roleTitle)
        roleLbl.font = .systemFont(ofSize: 11.5, weight: .semibold)
        roleLbl.textColor = isUser ? .controlAccentColor : (isSystem ? .systemRed : .labelColor)
        headerRow.addArrangedSubview(roleLbl)

        if let meta = message.tokenMeta, !meta.isEmpty {
            let metaLbl = NSTextField(labelWithString: "· \(meta)")
            metaLbl.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            metaLbl.textColor = .tertiaryLabelColor
            headerRow.addArrangedSubview(metaLbl)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerRow.addArrangedSubview(spacer)

        let copyBtn = NSButton(title: L("复制", "Copy"), target: self, action: #selector(copyBody))
        copyBtn.bezelStyle = .recessed
        copyBtn.controlSize = .mini
        copyBtn.font = .systemFont(ofSize: 10)
        headerRow.addArrangedSubview(copyBtn)

        let delBtn = NSButton(title: L("删除", "Delete"), target: self, action: #selector(deleteSelf))
        delBtn.bezelStyle = .recessed
        delBtn.controlSize = .mini
        delBtn.font = .systemFont(ofSize: 10)
        delBtn.toolTip = L("从本窗口上下文中移除这条消息", "Remove this message from the current context")
        headerRow.addArrangedSubview(delBtn)

        vStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: vStack.widthAnchor, constant: -24).isActive = true

        // Collapsible Reasoning Chain Block
        if let reasoning = message.reasoning, !reasoning.isEmpty {
            let box = PrismAIDynamicSurfaceView(
                fill: NSColor.labelColor.withAlphaComponent(0.045),
                border: NSColor.separatorColor.withAlphaComponent(0.35),
                borderWidth: 0.6,
                cornerRadius: 6
            )
            box.translatesAutoresizingMaskIntoConstraints = false

            let innerStack = NSStackView()
            innerStack.translatesAutoresizingMaskIntoConstraints = false
            innerStack.orientation = .vertical
            innerStack.alignment = .leading
            innerStack.spacing = 4
            innerStack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
            box.addSubview(innerStack)

            let toggle = NSButton(
                title: L("▶ 思考过程（\(reasoning.count) 字 · 点击展开）", "▶ Reasoning (\(reasoning.count) chars · click to expand)"),
                target: self,
                action: #selector(toggleReasoning)
            )
            toggle.isBordered = false
            toggle.font = .systemFont(ofSize: 11, weight: .medium)
            toggle.contentTintColor = .secondaryLabelColor
            reasoningToggleBtn = toggle
            innerStack.addArrangedSubview(toggle)

            let rText = NSTextField(wrappingLabelWithString: reasoning)
            rText.font = .systemFont(ofSize: 11.5)
            rText.textColor = .secondaryLabelColor
            rText.isSelectable = true
            rText.isHidden = true
            reasoningTextField = rText
            innerStack.addArrangedSubview(rText)

            NSLayoutConstraint.activate([
                innerStack.topAnchor.constraint(equalTo: box.topAnchor),
                innerStack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                innerStack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                innerStack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
                rText.widthAnchor.constraint(equalTo: innerStack.widthAnchor, constant: -16)
            ])

            vStack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: vStack.widthAnchor, constant: -24).isActive = true
        }

        // Collapsible Tool Calls Trace Block
        if !message.toolSteps.isEmpty {
            let box = PrismAIDynamicSurfaceView(
                fill: NSColor.controlAccentColor.withAlphaComponent(0.05),
                border: NSColor.controlAccentColor.withAlphaComponent(0.22),
                borderWidth: 0.6,
                cornerRadius: 6
            )
            box.translatesAutoresizingMaskIntoConstraints = false

            let innerStack = NSStackView()
            innerStack.translatesAutoresizingMaskIntoConstraints = false
            innerStack.orientation = .vertical
            innerStack.alignment = .leading
            innerStack.spacing = 4
            innerStack.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
            box.addSubview(innerStack)

            let okCount = message.toolSteps.filter(\.ok).count
            let toggle = NSButton(
                title: L("▶ 工具调用（\(okCount)/\(message.toolSteps.count) 步成功 · 点击展开）", "▶ Tool Calls (\(okCount)/\(message.toolSteps.count) succeeded · click to expand)"),
                target: self,
                action: #selector(toggleTools)
            )
            toggle.isBordered = false
            toggle.font = .monospacedSystemFont(ofSize: 10.5, weight: .medium)
            toggle.contentTintColor = .secondaryLabelColor
            toolsToggleBtn = toggle
            innerStack.addArrangedSubview(toggle)

            let lines = message.toolSteps.map { step in
                "\(step.ok ? "✓" : "✕") \(step.toolName) — \(step.summary)"
            }.joined(separator: "\n")
            let tText = NSTextField(wrappingLabelWithString: lines)
            tText.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
            tText.textColor = .secondaryLabelColor
            tText.isSelectable = true
            tText.isHidden = true
            toolsTextField = tText
            innerStack.addArrangedSubview(tText)

            NSLayoutConstraint.activate([
                innerStack.topAnchor.constraint(equalTo: box.topAnchor),
                innerStack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                innerStack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                innerStack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
                tText.widthAnchor.constraint(equalTo: innerStack.widthAnchor, constant: -16)
            ])

            vStack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: vStack.widthAnchor, constant: -24).isActive = true
        }

        // Main Reply Text
        let bodyField = NSTextField(wrappingLabelWithString: message.content)
        bodyField.font = .systemFont(ofSize: 12.5)
        bodyField.textColor = .labelColor
        bodyField.isSelectable = true
        vStack.addArrangedSubview(bodyField)
        bodyField.widthAnchor.constraint(equalTo: vStack.widthAnchor, constant: -24).isActive = true

        // Inline Single-Turn Action Proposal Cards
        for action in message.proposedActions {
            let isDone = action.isExecuted || action.isDismissed
            let accentColor: NSColor = action.isExecuted ? .systemGreen : (action.isDismissed ? .separatorColor : .systemOrange)
            let actionBox = PrismAIDynamicSurfaceView(
                fill: accentColor.withAlphaComponent(isDone ? 0.06 : 0.11),
                border: accentColor.withAlphaComponent(isDone ? 0.25 : 0.45),
                borderWidth: 0.9,
                cornerRadius: 8
            )
            actionBox.translatesAutoresizingMaskIntoConstraints = false

            let aStack = NSStackView()
            aStack.translatesAutoresizingMaskIntoConstraints = false
            aStack.orientation = .vertical
            aStack.alignment = .leading
            aStack.spacing = 4
            aStack.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)
            actionBox.addSubview(aStack)

            let titleLbl = NSTextField(labelWithString: action.isExecuted ? "✓ \(action.title)" : "⚡ \(action.title)")
            titleLbl.font = .systemFont(ofSize: 11.5, weight: .semibold)
            titleLbl.textColor = action.isExecuted ? .systemGreen : .labelColor
            aStack.addArrangedSubview(titleLbl)

            if !action.reason.isEmpty {
                let reasonLbl = NSTextField(wrappingLabelWithString: action.reason)
                reasonLbl.font = .systemFont(ofSize: 11)
                reasonLbl.textColor = .secondaryLabelColor
                aStack.addArrangedSubview(reasonLbl)
                reasonLbl.widthAnchor.constraint(equalTo: aStack.widthAnchor, constant: -20).isActive = true
            }

            let previewNames = action.paths.prefix(5).map { URL(fileURLWithPath: $0).lastPathComponent }
            var previewText = previewNames.map { "• \($0)" }.joined(separator: "\n")
            if action.paths.count > 5 {
                previewText += L("\n… 等共 \(action.paths.count) 项", "\n… and \(action.paths.count) items total")
            }
            let listLbl = NSTextField(wrappingLabelWithString: previewText)
            listLbl.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
            listLbl.textColor = .secondaryLabelColor
            listLbl.isSelectable = true
            aStack.addArrangedSubview(listLbl)
            listLbl.widthAnchor.constraint(equalTo: aStack.widthAnchor, constant: -20).isActive = true

            if action.isExecuted {
                let doneLbl = NSTextField(labelWithString: L("已安全移入废纸篓（可在废纸篓中还原）", "Moved safely to Trash (restorable from Trash)"))
                doneLbl.font = .systemFont(ofSize: 10.5, weight: .medium)
                doneLbl.textColor = .systemGreen
                aStack.addArrangedSubview(doneLbl)
            } else if action.isDismissed {
                let skipLbl = NSTextField(labelWithString: L("已跳过此提案", "Proposal skipped"))
                skipLbl.font = .systemFont(ofSize: 10.5)
                skipLbl.textColor = .tertiaryLabelColor
                aStack.addArrangedSubview(skipLbl)
            } else {
                let btnRow = NSStackView()
                btnRow.orientation = .horizontal
                btnRow.spacing = 8

                let execBtn = NSButton(
                    title: L("一键移入废纸篓 (\(action.paths.count) 项)", "Move to Trash (\(action.paths.count) items)"),
                    target: self,
                    action: #selector(executeProposedActionClicked(_:))
                )
                execBtn.bezelStyle = .rounded
                execBtn.controlSize = .small
                execBtn.contentTintColor = .systemOrange
                execBtn.identifier = NSUserInterfaceItemIdentifier(action.id.uuidString)

                let dismissBtn = NSButton(
                    title: L("跳过", "Skip"),
                    target: self,
                    action: #selector(dismissProposedActionClicked(_:))
                )
                dismissBtn.bezelStyle = .rounded
                dismissBtn.controlSize = .small
                dismissBtn.identifier = NSUserInterfaceItemIdentifier(action.id.uuidString)

                btnRow.addArrangedSubview(execBtn)
                btnRow.addArrangedSubview(dismissBtn)
                aStack.addArrangedSubview(btnRow)
            }

            NSLayoutConstraint.activate([
                aStack.topAnchor.constraint(equalTo: actionBox.topAnchor),
                aStack.leadingAnchor.constraint(equalTo: actionBox.leadingAnchor),
                aStack.trailingAnchor.constraint(equalTo: actionBox.trailingAnchor),
                aStack.bottomAnchor.constraint(equalTo: actionBox.bottomAnchor)
            ])

            vStack.addArrangedSubview(actionBox)
            actionBox.widthAnchor.constraint(equalTo: vStack.widthAnchor, constant: -24).isActive = true
        }

        NSLayoutConstraint.activate([
            vStack.topAnchor.constraint(equalTo: topAnchor),
            vStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            vStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            vStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @objc private func toggleReasoning() {
        isReasoningExpanded.toggle()
        reasoningTextField?.isHidden = !isReasoningExpanded
        let len = message.reasoning?.count ?? 0
        reasoningToggleBtn?.title = isReasoningExpanded
            ? L("▼ 思考过程（\(len) 字 · 点击折叠）", "▼ Reasoning (\(len) chars · click to collapse)")
            : L("▶ 思考过程（\(len) 字 · 点击展开）", "▶ Reasoning (\(len) chars · click to expand)")
    }

    @objc private func toggleTools() {
        isToolsExpanded.toggle()
        toolsTextField?.isHidden = !isToolsExpanded
        let okCount = message.toolSteps.filter(\.ok).count
        toolsToggleBtn?.title = isToolsExpanded
            ? L("▼ 工具调用（\(okCount)/\(message.toolSteps.count) 步成功 · 点击折叠）", "▼ Tool Calls (\(okCount)/\(message.toolSteps.count) succeeded · click to collapse)")
            : L("▶ 工具调用（\(okCount)/\(message.toolSteps.count) 步成功 · 点击展开）", "▶ Tool Calls (\(okCount)/\(message.toolSteps.count) succeeded · click to expand)")
    }

    @objc private func copyBody() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.content, forType: .string)
    }

    @objc private func deleteSelf() {
        onDeleteMessage?(message.id)
    }

    @objc private func executeProposedActionClicked(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let actionID = UUID(uuidString: raw) else { return }
        onExecuteProposedAction?(message.id, actionID)
    }

    @objc private func dismissProposedActionClicked(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let actionID = UUID(uuidString: raw) else { return }
        onDismissProposedAction?(message.id, actionID)
    }
}

// MARK: - Sidebar Session Row View

@MainActor
private final class AISessionRowView: NSView {
    private let session: AIHarnessSession
    private let isActive: Bool
    private let isBatchMode: Bool
    private let isBatchSelected: Bool

    var onSelect: (() -> Void)?
    var onToggleBatchCheck: ((Bool) -> Void)?
    var onTogglePin: (() -> Void)?
    var onRename: (() -> Void)?
    var onOpenInNewWindow: (() -> Void)?
    var onDelete: (() -> Void)?

    private let checkBox = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    init(session: AIHarnessSession, isActive: Bool, isBatchMode: Bool, isBatchSelected: Bool) {
        self.session = session
        self.isActive = isActive
        self.isBatchMode = isBatchMode
        self.isBatchSelected = isBatchSelected
        super.init(frame: .zero)
        setupRow()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.cornerRadius = 7
            if self.isActive {
                layer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.20).cgColor
            } else {
                layer.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func setupRow() {
        wantsLayer = true
        needsDisplay = true

        let hStack = NSStackView()
        hStack.translatesAutoresizingMaskIntoConstraints = false
        hStack.orientation = .horizontal
        hStack.alignment = .centerY
        hStack.spacing = 6
        hStack.edgeInsets = NSEdgeInsets(top: 6, left: 7, bottom: 6, right: 7)
        addSubview(hStack)

        if isBatchMode {
            checkBox.controlSize = .small
            checkBox.state = isBatchSelected ? .on : .off
            checkBox.target = self
            checkBox.action = #selector(batchCheckChanged)
            hStack.addArrangedSubview(checkBox)
        }

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let prefix = session.isPinned ? "📌 " : ""
        let titleLbl = NSTextField(labelWithString: "\(prefix)\(session.title)")
        titleLbl.font = .systemFont(ofSize: 11.5, weight: isActive ? .semibold : .medium)
        titleLbl.lineBreakMode = .byTruncatingTail
        textStack.addArrangedSubview(titleLbl)

        let subLbl = NSTextField(labelWithString: L("\(session.workspaceDisplayName) · \(session.messages.count) 条", "\(session.workspaceDisplayName) · \(session.messages.count) msgs"))
        subLbl.font = .systemFont(ofSize: 10)
        subLbl.textColor = .secondaryLabelColor
        subLbl.lineBreakMode = .byTruncatingMiddle
        textStack.addArrangedSubview(subLbl)

        hStack.addArrangedSubview(textStack)

        NSLayoutConstraint.activate([
            hStack.topAnchor.constraint(equalTo: topAnchor),
            hStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            hStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            hStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        let menu = NSMenu()
        menu.addItem(withTitle: session.isPinned ? L("取消置顶", "Unpin") : L("置顶会话", "Pin Session"), action: #selector(menuPin), keyEquivalent: "").target = self
        menu.addItem(withTitle: L("重命名…", "Rename…"), action: #selector(menuRename), keyEquivalent: "").target = self
        menu.addItem(withTitle: L("在新窗口中打开", "Open in New Window"), action: #selector(menuNewWindow), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: L("删除会话", "Delete Session"), action: #selector(menuDelete), keyEquivalent: "").target = self
        self.menu = menu
    }

    override func mouseDown(with event: NSEvent) {
        if isBatchMode {
            checkBox.state = (checkBox.state == .on) ? .off : .on
            batchCheckChanged()
        } else {
            onSelect?()
        }
    }

    @objc private func batchCheckChanged() {
        onToggleBatchCheck?(checkBox.state == .on)
    }

    @objc private func menuPin() { onTogglePin?() }
    @objc private func menuRename() { onRename?() }
    @objc private func menuNewWindow() { onOpenInNewWindow?() }
    @objc private func menuDelete() { onDelete?() }
}

// MARK: - Lightweight Skills Manager Popover (Toggle Built-in + Install/Remove Custom Skills)

@MainActor
private final class AISkillsPopoverViewController: NSViewController {
    private var enabledSkillIDs: Set<String>
    private let onToggleSkill: (String, Bool) -> Void
    private let onInstallSkill: (AICustomSkill) -> Void
    private let onOpenSkillsFolder: (URL) -> Void

    private let listStack = NSStackView()

    init(
        enabledSkillIDs: Set<String>,
        onToggleSkill: @escaping (String, Bool) -> Void,
        onInstallSkill: @escaping (AICustomSkill) -> Void,
        onOpenSkillsFolder: @escaping (URL) -> Void
    ) {
        self.enabledSkillIDs = enabledSkillIDs
        self.onToggleSkill = onToggleSkill
        self.onInstallSkill = onInstallSkill
        self.onOpenSkillsFolder = onOpenSkillsFolder
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 340))
        self.view = root

        let title = NSTextField(labelWithString: L("Agent 技能 (Skills)", "Agent Skills"))
        title.translatesAutoresizingMaskIntoConstraints = false
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        root.addSubview(title)

        let subtitle = NSTextField(labelWithString: L("仅向模型注入已勾选的 Skill，按需启用更省 Token", "Only enabled Skills are injected into prompts to save tokens"))
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        subtitle.font = .systemFont(ofSize: 10.5)
        subtitle.textColor = .secondaryLabelColor
        root.addSubview(subtitle)

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .bezelBorder
        root.addSubview(scroll)

        let clip = PrismFlippedClipView()
        clip.drawsBackground = false
        scroll.contentView = clip

        let doc = PrismFlippedContainerView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc

        listStack.translatesAutoresizingMaskIntoConstraints = false
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 6
        listStack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        doc.addSubview(listStack)

        let installBtn = NSButton(title: L("安装 Skill (.md / 文件夹)…", "Install Skill (.md / Folder)…"), target: self, action: #selector(installSkillClicked))
        installBtn.translatesAutoresizingMaskIntoConstraints = false
        installBtn.bezelStyle = .rounded
        installBtn.controlSize = .small
        root.addSubview(installBtn)

        let openDirBtn = NSButton(title: L("打开技能目录", "Open Skills Folder"), target: self, action: #selector(openFolderClicked))
        openDirBtn.translatesAutoresizingMaskIntoConstraints = false
        openDirBtn.bezelStyle = .rounded
        openDirBtn.controlSize = .small
        root.addSubview(openDirBtn)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),

            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            subtitle.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            subtitle.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            scroll.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: installBtn.topAnchor, constant: -10),

            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            listStack.topAnchor.constraint(equalTo: doc.topAnchor),
            listStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            listStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),

            installBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            installBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),

            openDirBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            openDirBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        reloadSkillsList()
    }

    private func reloadSkillsList() {
        for v in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let skills = AICustomSkillStore.shared.allAvailableSkills()
        for skill in skills {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .top
            row.spacing = 6

            let cb = NSButton(checkboxWithTitle: "", target: self, action: #selector(skillCheckToggled(_:)))
            cb.controlSize = .small
            cb.state = enabledSkillIDs.contains(skill.id) ? .on : .off
            cb.identifier = NSUserInterfaceItemIdentifier(skill.id)
            row.addArrangedSubview(cb)

            let textCol = NSStackView()
            textCol.orientation = .vertical
            textCol.alignment = .leading
            textCol.spacing = 1

            let tag = skill.isBuiltIn ? L("内置", "Built-in") : L("自定义", "Custom")
            let nameLbl = NSTextField(labelWithString: "\(skill.name) [\(tag)]")
            nameLbl.font = .systemFont(ofSize: 11.5, weight: .semibold)
            textCol.addArrangedSubview(nameLbl)

            let descLbl = NSTextField(wrappingLabelWithString: skill.description)
            descLbl.font = .systemFont(ofSize: 10.5)
            descLbl.textColor = .secondaryLabelColor
            textCol.addArrangedSubview(descLbl)

            row.addArrangedSubview(textCol)

            if !skill.isBuiltIn {
                let delBtn = NSButton(title: L("卸载", "Uninstall"), target: self, action: #selector(removeCustomSkillClicked(_:)))
                delBtn.bezelStyle = .recessed
                delBtn.controlSize = .mini
                delBtn.font = .systemFont(ofSize: 10)
                delBtn.contentTintColor = .systemRed
                delBtn.identifier = NSUserInterfaceItemIdentifier(skill.id)
                row.addArrangedSubview(delBtn)
            }

            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor, constant: -16).isActive = true
        }
    }

    @objc private func skillCheckToggled(_ sender: NSButton) {
        guard let skillID = sender.identifier?.rawValue else { return }
        let enabled = (sender.state == .on)
        if enabled { enabledSkillIDs.insert(skillID) } else { enabledSkillIDs.remove(skillID) }
        onToggleSkill(skillID, enabled)
    }

    @objc private func installSkillClicked() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L("安装 Skill", "Install Skill")
        panel.message = L("请选择一个 .md / SKILL.md 文件，或包含 SKILL.md 的技能文件夹", "Choose a .md / SKILL.md file, or a skill folder containing SKILL.md")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let installed = try AICustomSkillStore.shared.installSkill(from: url)
            enabledSkillIDs.insert(installed.id)
            onInstallSkill(installed)
            reloadSkillsList()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func removeCustomSkillClicked(_ sender: NSButton) {
        guard let skillID = sender.identifier?.rawValue else { return }
        AICustomSkillStore.shared.removeCustomSkill(id: skillID)
        enabledSkillIDs.remove(skillID)
        onToggleSkill(skillID, false)
        reloadSkillsList()
    }

    @objc private func openFolderClicked() {
        onOpenSkillsFolder(AICustomSkillStore.shared.skillsDirectoryURL)
    }
}
