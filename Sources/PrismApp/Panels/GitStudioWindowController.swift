import Foundation
import AppKit
import PrismCore

/// 全屏宽屏 Git 可视化工作台（独立窗口，左树栏 + 中央多轨 DAG 图谱 + 底部文件变更与红绿 Diff / Blame 检视器）
/// 支持硬核专业版 / 直白新手版即时切换、三套术语风格、悬浮直白解释开关、鼠标拖拽合并/变基/摘取，
/// 以及完整 Git Pro 工具链（公开快照发布、异名 Refspec 推送、远端管理、孤儿分支、压缩合并、Amend、Hunk 暂存、冲突助手、Reflog 时光机、Blame、Submodule、Worktree、Clone）
@MainActor
public final class GitStudioWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    public static let visualConfigChangedNotification = Notification.Name("com.nickel9740.prism.gitVisualConfigChanged")

    private var repoRoot: URL
    private var snapshot: GitRepoSnapshot?
    private var allGraphRows: [GitGraphRow] = []
    private var filteredGraphRows: [GitGraphRow] = []
    private var tags: [String] = []
    private var remoteBranches: [String] = []
    private var stashes: [GitStashEntry] = []
    private var remotes: [GitService.GitRemoteInfo] = []
    private var reflogEntries: [GitService.GitReflogEntry] = []
    private var submodules: [GitService.GitSubmoduleInfo] = []
    private var worktrees: [GitService.GitWorktreeInfo] = []
    private var inProgressOp: String?
    private var conflictFiles: [String] = []

    private var visualStyle: GitVisualStyle
    private var terminologyMode: GitTerminologyMode
    private var showHoverExplanations: Bool
    private var showAllBranches: Bool = true
    private var searchQuery: String = ""

    private enum SidebarSection {
        case workingChanges
        case graphHistory
        case reflogHistory
        case commandLog
        case addRemote
        case remote(GitService.GitRemoteInfo)
        case localBranch(String)
        case remoteBranch(String)
        case tag(String)
        case stash(GitStashEntry)
        case submodule(GitService.GitSubmoduleInfo)
        case worktree(GitService.GitWorktreeInfo)
    }

    private struct SidebarRowItem {
        let title: String
        let icon: String?
        let isHeader: Bool
        let section: SidebarSection?
        let badgeText: String?
    }

    private enum DetailViewMode {
        case commitHistory
        case workingTree
        case reflog
        case commandLog
    }

    private var sidebarItems: [SidebarRowItem] = []
    private var detailMode: DetailViewMode = .commitHistory
    private var showingBlame: Bool = false
    private var currentInspectedFilePath: String?
    private var currentRawWorkingDiff: String = ""
    private var selectedCommit: GitGraphCommit?
    private var selectedCommitFiles: [GitCommitFileChange] = []

    // Top bar controls
    private let repoTitleLabel = NSTextField(labelWithString: "")
    private let pullBtn = NSButton(title: "", target: nil, action: nil)
    private let pushBtn = NSButton(title: "", target: nil, action: nil)
    private let fetchBtn = NSButton(title: "", target: nil, action: nil)
    private let branchBtn = NSButton(title: "", target: nil, action: nil)
    private let stashBtn = NSButton(title: "", target: nil, action: nil)
    private let publishSnapshotBtn = NSButton(title: L("发布快照", "Publish Snapshot"), target: nil, action: nil)
    private let moreToolsBtn = NSButton(title: L("更多工具 ▾", "More Tools ▾"), target: nil, action: nil)
    private let refreshBtn = NSButton(title: L("刷新", "Refresh"), target: nil, action: nil)

    private let styleSegment = NSSegmentedControl(labels: [L("硬核专业", "Pro Terms"), L("直白新手", "Plain Terms")], trackingMode: .selectOne, target: nil, action: nil)
    private let termPopup = NSPopUpButton()
    private let explainToggle = NSButton(checkboxWithTitle: L("悬浮解释", "Hover Hints"), target: nil, action: nil)

    // Filter & beginner hint bar
    private let scopeSegment = NSSegmentedControl(labels: [L("全部分支", "All Branches"), L("仅当前分支", "Current Branch")], trackingMode: .selectOne, target: nil, action: nil)
    private let searchField = NSSearchField()
    private let beginnerBanner = NSTextField(labelWithString: "")

    // In-progress operation / conflict banner
    private let conflictBanner = NSView()
    private let conflictBannerLabel = NSTextField(labelWithString: "")
    private let continueOpBtn = NSButton(title: L("继续 (Continue)", "Continue"), target: nil, action: nil)
    private let abortOpBtn = NSButton(title: L("中止 (Abort)", "Abort"), target: nil, action: nil)
    private var conflictBannerHeightConstraint: NSLayoutConstraint?

    // Sidebar & main views
    private let sidebarTable = NSTableView()
    private let graphScroll = NSScrollView()
    private let graphCanvas = GitGraphCanvasView()
    private let filesTable = NSTableView()
    private let diffTitleLabel = NSTextField(labelWithString: L("差异预览", "Diff Preview"))
    private let blameToggleBtn = NSButton(title: L("逐行 Blame", "Line Blame"), target: nil, action: nil)
    private let stageFirstHunkBtn = NSButton(title: L("暂存首块 Hunk", "Stage First Hunk"), target: nil, action: nil)
    private let diffScroll = NSScrollView()
    private let diffTextView = NSTextView()

    // Quick commit bar (bottom)
    private let stageAllBtn = NSButton(title: L("全暂存", "Stage All"), target: nil, action: nil)
    private let unstageAllBtn = NSButton(title: L("全取消", "Unstage All"), target: nil, action: nil)
    private let commitField = NSTextField()
    private let amendCheck = NSButton(checkboxWithTitle: L("修补上次", "Amend Last"), target: nil, action: nil)
    private let commitBtn = NSButton(title: "", target: nil, action: nil)
    private let statusFootLabel = NSTextField(labelWithString: L("就绪", "Ready"))

    public var onGitMutated: (() -> Void)?

    public init(repoRoot: URL) {
        self.repoRoot = repoRoot
        let cfg = ThemeConfig.load()
        self.visualStyle = cfg.gitVisualStyle
        self.terminologyMode = cfg.gitTerminologyMode
        self.showHoverExplanations = cfg.gitShowHoverExplanations

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1240, height: 790),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("Prism Git 可视化工作台 — \(repoRoot.lastPathComponent)", "Prism Git Studio — \(repoRoot.lastPathComponent)")
        win.minSize = NSSize(width: 980, height: 600)
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self

        setupUI()
        applyVisualPreferences(broadcast: false)
        reloadAll()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalVisualConfigChanged),
            name: Self.visualConfigChangedNotification,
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

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleLanguageChanged() {
        window?.title = L("Prism Git 可视化工作台 — \(repoRoot.lastPathComponent)", "Prism Git Studio — \(repoRoot.lastPathComponent)")
        publishSnapshotBtn.title = L("发布快照", "Publish Snapshot")
        moreToolsBtn.title = L("更多工具 ▾", "More Tools ▾")
        refreshBtn.title = L("刷新", "Refresh")
        styleSegment.setLabel(L("硬核专业", "Pro Terms"), forSegment: 0)
        styleSegment.setLabel(L("直白新手", "Plain Terms"), forSegment: 1)
        explainToggle.title = L("悬浮解释", "Hover Hints")
        scopeSegment.setLabel(L("全部分支", "All Branches"), forSegment: 0)
        scopeSegment.setLabel(L("仅当前分支", "Current Branch"), forSegment: 1)
        continueOpBtn.title = L("继续 (Continue)", "Continue")
        abortOpBtn.title = L("中止 (Abort)", "Abort")
        diffTitleLabel.stringValue = L("差异预览", "Diff Preview")
        blameToggleBtn.title = L("逐行 Blame", "Line Blame")
        stageFirstHunkBtn.title = L("暂存首块 Hunk", "Stage First Hunk")
        stageAllBtn.title = L("全暂存", "Stage All")
        unstageAllBtn.title = L("全取消", "Unstage All")
        amendCheck.title = L("修补上次", "Amend Last")
        applyVisualPreferences(broadcast: false)
        reloadAll()
    }

    public func updateRepoRoot(_ newRoot: URL) {
        repoRoot = newRoot
        window?.title = L("Prism Git 可视化工作台 — \(newRoot.lastPathComponent)", "Prism Git Studio — \(newRoot.lastPathComponent)")
        selectedCommit = nil
        selectedCommitFiles = []
        currentInspectedFilePath = nil
        showingBlame = false
        reloadAll()
    }

    @objc private func handleExternalVisualConfigChanged() {
        let cfg = ThemeConfig.load()
        visualStyle = cfg.gitVisualStyle
        terminologyMode = cfg.gitTerminologyMode
        showHoverExplanations = cfg.gitShowHoverExplanations
        applyVisualPreferences(broadcast: false)
    }

    private func setupUI() {
        guard let root = window?.contentView else { return }

        // 1. 顶部工具栏
        let topBar = NSView()
        topBar.wantsLayer = true
        topBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topBar)

        repoTitleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        repoTitleLabel.lineBreakMode = .byTruncatingTail
        repoTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(repoTitleLabel)

        for (btn, sym, sel) in [
            (pullBtn, "arrow.down.circle", #selector(actionPull)),
            (pushBtn, "arrow.up.circle", #selector(actionPush)),
            (fetchBtn, "arrow.clockwise.icloud", #selector(actionFetch)),
            (branchBtn, "arrow.triangle.branch", #selector(actionNewBranch)),
            (stashBtn, "tray.and.arrow.down", #selector(actionStashPush)),
            (publishSnapshotBtn, "paperplane.circle", #selector(actionPublishSnapshot)),
            (moreToolsBtn, "wrench.and.screwdriver", #selector(actionShowMoreToolsMenu)),
            (refreshBtn, "arrow.clockwise", #selector(actionRefresh))
        ] as [(NSButton, String, Selector)] {
            btn.bezelStyle = .rounded
            btn.controlSize = .regular
            btn.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            btn.imagePosition = .imageLeading
            btn.target = self
            btn.action = sel
        }
        publishSnapshotBtn.contentTintColor = .controlAccentColor

        let leftActions = NSStackView(views: [
            pullBtn, pushBtn, fetchBtn, branchBtn, stashBtn,
            publishSnapshotBtn, moreToolsBtn, refreshBtn
        ])
        leftActions.orientation = .horizontal
        leftActions.spacing = 6
        leftActions.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(leftActions)

        styleSegment.selectedSegment = (visualStyle == .proGraph) ? 0 : 1
        styleSegment.target = self
        styleSegment.action = #selector(styleSegmentChanged)

        termPopup.removeAllItems()
        for m in GitTerminologyMode.allCases {
            termPopup.addItem(withTitle: m.shortLabel)
        }
        termPopup.selectItem(at: GitTerminologyMode.allCases.firstIndex(of: terminologyMode) ?? 1)
        termPopup.target = self
        termPopup.action = #selector(termPopupChanged)

        explainToggle.state = showHoverExplanations ? .on : .off
        explainToggle.font = .systemFont(ofSize: 11.5)
        explainToggle.target = self
        explainToggle.action = #selector(explainToggleChanged)

        let rightControls = NSStackView(views: [styleSegment, termPopup, explainToggle])
        rightControls.orientation = .horizontal
        rightControls.spacing = 8
        rightControls.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(rightControls)

        // 2. 主体 SplitView（左侧栏 + 右侧主区）
        let mainSplit = NSSplitView()
        mainSplit.isVertical = true
        mainSplit.dividerStyle = .thin
        mainSplit.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(mainSplit)

        // 左侧树栏
        let sideCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("side"))
        sideCol.width = 220
        sideCol.resizingMask = .autoresizingMask
        sidebarTable.addTableColumn(sideCol)
        sidebarTable.headerView = nil
        sidebarTable.rowHeight = 24
        sidebarTable.style = .sourceList
        sidebarTable.dataSource = self
        sidebarTable.delegate = self
        sidebarTable.doubleAction = #selector(sidebarDoubleClicked)
        sidebarTable.target = self

        let sideMenu = NSMenu()
        sideMenu.delegate = self
        sidebarTable.menu = sideMenu

        let sideScroll = NSScrollView()
        sideScroll.documentView = sidebarTable
        sideScroll.hasVerticalScroller = true
        sideScroll.borderType = .noBorder
        sideScroll.frame = NSRect(x: 0, y: 0, width: 230, height: 640)
        mainSplit.addArrangedSubview(sideScroll)

        // 右侧垂直 SplitView（上部 DAG 图谱 + 下部文件与 Diff 检视器）
        let rightSplit = NSSplitView()
        rightSplit.isVertical = false
        rightSplit.dividerStyle = .thin
        mainSplit.addArrangedSubview(rightSplit)

        // 上部图谱容器
        let graphPane = NSView()
        graphPane.translatesAutoresizingMaskIntoConstraints = false

        scopeSegment.selectedSegment = 0
        scopeSegment.controlSize = .small
        scopeSegment.target = self
        scopeSegment.action = #selector(scopeSegmentChanged)
        scopeSegment.translatesAutoresizingMaskIntoConstraints = false
        graphPane.addSubview(scopeSegment)

        searchField.placeholderString = L("搜索提交说明、作者、Hash 或分支名…", "Search commit message, author, hash, or branch…")
        searchField.controlSize = .small
        searchField.target = self
        searchField.action = #selector(searchQueryChanged)
        searchField.translatesAutoresizingMaskIntoConstraints = false
        graphPane.addSubview(searchField)

        beginnerBanner.font = .systemFont(ofSize: 11.5, weight: .medium)
        beginnerBanner.textColor = .controlAccentColor
        beginnerBanner.lineBreakMode = .byTruncatingTail
        beginnerBanner.translatesAutoresizingMaskIntoConstraints = false
        graphPane.addSubview(beginnerBanner)

        // 进行中合并/变基/冲突横幅
        conflictBanner.wantsLayer = true
        conflictBanner.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.16).cgColor
        conflictBanner.layer?.cornerRadius = 6
        conflictBanner.layer?.borderWidth = 1
        conflictBanner.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.45).cgColor
        conflictBanner.translatesAutoresizingMaskIntoConstraints = false
        conflictBanner.isHidden = true
        graphPane.addSubview(conflictBanner)

        conflictBannerLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        conflictBannerLabel.textColor = .labelColor
        conflictBannerLabel.lineBreakMode = .byTruncatingTail
        conflictBannerLabel.translatesAutoresizingMaskIntoConstraints = false
        conflictBanner.addSubview(conflictBannerLabel)

        continueOpBtn.bezelStyle = .rounded
        continueOpBtn.controlSize = .small
        continueOpBtn.target = self
        continueOpBtn.action = #selector(actionContinueInProgressOp)
        continueOpBtn.translatesAutoresizingMaskIntoConstraints = false
        conflictBanner.addSubview(continueOpBtn)

        abortOpBtn.bezelStyle = .rounded
        abortOpBtn.controlSize = .small
        abortOpBtn.contentTintColor = .systemRed
        abortOpBtn.target = self
        abortOpBtn.action = #selector(actionAbortInProgressOp)
        abortOpBtn.translatesAutoresizingMaskIntoConstraints = false
        conflictBanner.addSubview(abortOpBtn)

        NSLayoutConstraint.activate([
            conflictBannerLabel.centerYAnchor.constraint(equalTo: conflictBanner.centerYAnchor),
            conflictBannerLabel.leadingAnchor.constraint(equalTo: conflictBanner.leadingAnchor, constant: 10),
            conflictBannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: continueOpBtn.leadingAnchor, constant: -8),

            abortOpBtn.centerYAnchor.constraint(equalTo: conflictBanner.centerYAnchor),
            abortOpBtn.trailingAnchor.constraint(equalTo: conflictBanner.trailingAnchor, constant: -8),

            continueOpBtn.centerYAnchor.constraint(equalTo: conflictBanner.centerYAnchor),
            continueOpBtn.trailingAnchor.constraint(equalTo: abortOpBtn.leadingAnchor, constant: -6)
        ])

        graphCanvas.isCompactWidth = false
        graphCanvas.onSelectCommit = { [weak self] commit in
            self?.selectCommitNode(commit)
        }
        graphCanvas.onNodeAction = { [weak self] action in
            self?.performNodeAction(action)
        }
        graphCanvas.onDragDropCommits = { [weak self] src, dst in
            self?.handleDragDrop(source: src, target: dst)
        }

        graphScroll.documentView = graphCanvas
        graphScroll.hasVerticalScroller = true
        graphScroll.hasHorizontalScroller = false
        graphScroll.borderType = .bezelBorder
        graphScroll.translatesAutoresizingMaskIntoConstraints = false
        graphScroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGraphFrameChanged),
            name: NSView.frameDidChangeNotification,
            object: graphScroll.contentView
        )
        graphPane.addSubview(graphScroll)

        let bannerHeight = conflictBanner.heightAnchor.constraint(equalToConstant: 0)
        conflictBannerHeightConstraint = bannerHeight

        NSLayoutConstraint.activate([
            scopeSegment.topAnchor.constraint(equalTo: graphPane.topAnchor, constant: 8),
            scopeSegment.leadingAnchor.constraint(equalTo: graphPane.leadingAnchor, constant: 10),

            searchField.centerYAnchor.constraint(equalTo: scopeSegment.centerYAnchor),
            searchField.leadingAnchor.constraint(equalTo: scopeSegment.trailingAnchor, constant: 10),
            searchField.widthAnchor.constraint(equalToConstant: 250),

            beginnerBanner.centerYAnchor.constraint(equalTo: scopeSegment.centerYAnchor),
            beginnerBanner.leadingAnchor.constraint(equalTo: searchField.trailingAnchor, constant: 12),
            beginnerBanner.trailingAnchor.constraint(lessThanOrEqualTo: graphPane.trailingAnchor, constant: -10),

            conflictBanner.topAnchor.constraint(equalTo: scopeSegment.bottomAnchor, constant: 6),
            conflictBanner.leadingAnchor.constraint(equalTo: graphPane.leadingAnchor, constant: 8),
            conflictBanner.trailingAnchor.constraint(equalTo: graphPane.trailingAnchor, constant: -8),
            bannerHeight,

            graphScroll.topAnchor.constraint(equalTo: conflictBanner.bottomAnchor, constant: 4),
            graphScroll.leadingAnchor.constraint(equalTo: graphPane.leadingAnchor, constant: 8),
            graphScroll.trailingAnchor.constraint(equalTo: graphPane.trailingAnchor, constant: -8),
            graphScroll.bottomAnchor.constraint(equalTo: graphPane.bottomAnchor, constant: -4)
        ])
        graphPane.frame = NSRect(x: 0, y: 0, width: 990, height: 390)
        rightSplit.addArrangedSubview(graphPane)

        // 下部检视区（左：文件/Reflog 列表，右：Diff / Blame 容器）
        let bottomSplit = NSSplitView()
        bottomSplit.isVertical = true
        bottomSplit.dividerStyle = .thin
        bottomSplit.frame = NSRect(x: 0, y: 0, width: 990, height: 260)

        let fileCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        fileCol.title = L("变更文件（右键可暂存/解决冲突/Blame）", "Changed files (right-click to stage / resolve / Blame)")
        fileCol.width = 290
        fileCol.resizingMask = .autoresizingMask
        filesTable.addTableColumn(fileCol)
        filesTable.rowHeight = 22
        filesTable.dataSource = self
        filesTable.delegate = self

        let fileMenu = NSMenu()
        fileMenu.delegate = self
        filesTable.menu = fileMenu

        let filesScroll = NSScrollView()
        filesScroll.documentView = filesTable
        filesScroll.hasVerticalScroller = true
        filesScroll.borderType = .bezelBorder
        filesScroll.frame = NSRect(x: 0, y: 0, width: 320, height: 250)
        bottomSplit.addArrangedSubview(filesScroll)

        // 右侧 Diff + 头部工具条容器
        let diffContainer = NSView()
        diffContainer.translatesAutoresizingMaskIntoConstraints = false

        let diffHeader = NSView()
        diffHeader.translatesAutoresizingMaskIntoConstraints = false
        diffContainer.addSubview(diffHeader)

        diffTitleLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        diffTitleLabel.textColor = .secondaryLabelColor
        diffTitleLabel.lineBreakMode = .byTruncatingHead
        diffTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        diffHeader.addSubview(diffTitleLabel)

        blameToggleBtn.bezelStyle = .rounded
        blameToggleBtn.controlSize = .small
        blameToggleBtn.setButtonType(.pushOnPushOff)
        blameToggleBtn.target = self
        blameToggleBtn.action = #selector(actionToggleBlame)
        blameToggleBtn.translatesAutoresizingMaskIntoConstraints = false
        diffHeader.addSubview(blameToggleBtn)

        stageFirstHunkBtn.bezelStyle = .rounded
        stageFirstHunkBtn.controlSize = .small
        stageFirstHunkBtn.target = self
        stageFirstHunkBtn.action = #selector(actionStageFirstHunk)
        stageFirstHunkBtn.isHidden = true
        stageFirstHunkBtn.translatesAutoresizingMaskIntoConstraints = false
        diffHeader.addSubview(stageFirstHunkBtn)

        diffTextView.isEditable = false
        diffTextView.isSelectable = true
        diffTextView.isVerticallyResizable = true
        diffTextView.isHorizontallyResizable = false
        diffTextView.autoresizingMask = [.width]
        diffTextView.textContainer?.widthTracksTextView = true
        diffTextView.textContainerInset = NSSize(width: 10, height: 8)
        diffTextView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        diffTextView.drawsBackground = true
        diffTextView.backgroundColor = .textBackgroundColor

        diffScroll.documentView = diffTextView
        diffScroll.hasVerticalScroller = true
        diffScroll.borderType = .bezelBorder
        diffScroll.translatesAutoresizingMaskIntoConstraints = false
        diffContainer.addSubview(diffScroll)

        NSLayoutConstraint.activate([
            diffHeader.topAnchor.constraint(equalTo: diffContainer.topAnchor),
            diffHeader.leadingAnchor.constraint(equalTo: diffContainer.leadingAnchor),
            diffHeader.trailingAnchor.constraint(equalTo: diffContainer.trailingAnchor),
            diffHeader.heightAnchor.constraint(equalToConstant: 26),

            diffTitleLabel.centerYAnchor.constraint(equalTo: diffHeader.centerYAnchor),
            diffTitleLabel.leadingAnchor.constraint(equalTo: diffHeader.leadingAnchor, constant: 8),
            diffTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: stageFirstHunkBtn.leadingAnchor, constant: -8),

            blameToggleBtn.centerYAnchor.constraint(equalTo: diffHeader.centerYAnchor),
            blameToggleBtn.trailingAnchor.constraint(equalTo: diffHeader.trailingAnchor, constant: -6),

            stageFirstHunkBtn.centerYAnchor.constraint(equalTo: diffHeader.centerYAnchor),
            stageFirstHunkBtn.trailingAnchor.constraint(equalTo: blameToggleBtn.leadingAnchor, constant: -6),

            diffScroll.topAnchor.constraint(equalTo: diffHeader.bottomAnchor),
            diffScroll.leadingAnchor.constraint(equalTo: diffContainer.leadingAnchor),
            diffScroll.trailingAnchor.constraint(equalTo: diffContainer.trailingAnchor),
            diffScroll.bottomAnchor.constraint(equalTo: diffContainer.bottomAnchor)
        ])

        bottomSplit.addArrangedSubview(diffContainer)
        rightSplit.addArrangedSubview(bottomSplit)

        // 3. 底部快捷提交栏（含全暂存 / 全取消 / Amend 开关）
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footer)

        stageAllBtn.bezelStyle = .rounded
        stageAllBtn.controlSize = .small
        stageAllBtn.target = self
        stageAllBtn.action = #selector(actionStageAll)
        stageAllBtn.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(stageAllBtn)

        unstageAllBtn.bezelStyle = .rounded
        unstageAllBtn.controlSize = .small
        unstageAllBtn.target = self
        unstageAllBtn.action = #selector(actionUnstageAll)
        unstageAllBtn.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(unstageAllBtn)

        commitField.placeholderString = L("输入本次改动说明（勾选「修补上次」可修改上一条提交）…", "Enter commit message (check \"Amend Last\" to modify previous commit)…")
        commitField.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(commitField)

        amendCheck.font = .systemFont(ofSize: 11.5)
        amendCheck.target = self
        amendCheck.action = #selector(amendCheckChanged)
        amendCheck.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(amendCheck)

        commitBtn.bezelStyle = .rounded
        commitBtn.keyEquivalent = "\r"
        commitBtn.target = self
        commitBtn.action = #selector(actionCommit)
        commitBtn.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(commitBtn)

        statusFootLabel.font = .systemFont(ofSize: 11)
        statusFootLabel.textColor = .secondaryLabelColor
        statusFootLabel.lineBreakMode = .byTruncatingTail
        statusFootLabel.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(statusFootLabel)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 70),

            repoTitleLabel.topAnchor.constraint(equalTo: topBar.topAnchor, constant: 8),
            repoTitleLabel.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 14),
            repoTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: rightControls.leadingAnchor, constant: -12),

            leftActions.topAnchor.constraint(equalTo: repoTitleLabel.bottomAnchor, constant: 6),
            leftActions.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 12),

            rightControls.centerYAnchor.constraint(equalTo: leftActions.centerYAnchor),
            rightControls.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -14),

            mainSplit.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            mainSplit.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            mainSplit.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            mainSplit.bottomAnchor.constraint(equalTo: footer.topAnchor),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 44),

            stageAllBtn.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            stageAllBtn.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 10),

            unstageAllBtn.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            unstageAllBtn.leadingAnchor.constraint(equalTo: stageAllBtn.trailingAnchor, constant: 4),

            commitField.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            commitField.leadingAnchor.constraint(equalTo: unstageAllBtn.trailingAnchor, constant: 8),
            commitField.widthAnchor.constraint(equalToConstant: 380),

            amendCheck.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            amendCheck.leadingAnchor.constraint(equalTo: commitField.trailingAnchor, constant: 8),

            commitBtn.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            commitBtn.leadingAnchor.constraint(equalTo: amendCheck.trailingAnchor, constant: 8),

            statusFootLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            statusFootLabel.leadingAnchor.constraint(equalTo: commitBtn.trailingAnchor, constant: 12),
            statusFootLabel.trailingAnchor.constraint(lessThanOrEqualTo: footer.trailingAnchor, constant: -12)
        ])

        mainSplit.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        mainSplit.setHoldingPriority(.defaultLow, forSubviewAt: 1)
        DispatchQueue.main.async {
            mainSplit.setPosition(230, ofDividerAt: 0)
            rightSplit.setPosition(380, ofDividerAt: 0)
            bottomSplit.setPosition(320, ofDividerAt: 0)
            self.graphCanvas.syncWidthToScrollView()
        }
    }

    @objc private func handleGraphFrameChanged() {
        graphCanvas.syncWidthToScrollView()
    }

    private func applyVisualPreferences(broadcast: Bool) {
        styleSegment.selectedSegment = (visualStyle == .proGraph) ? 0 : 1
        if let idx = GitTerminologyMode.allCases.firstIndex(of: terminologyMode) {
            termPopup.selectItem(at: idx)
        }
        explainToggle.state = showHoverExplanations ? .on : .off

        func configure(_ btn: NSButton, key: GitActionKey) {
            let d = GitGlossary.describe(key, mode: terminologyMode)
            btn.title = d.title
            btn.toolTip = showHoverExplanations ? d.explanation : nil
        }

        configure(pullBtn, key: .pull)
        configure(pushBtn, key: .push)
        configure(fetchBtn, key: .fetch)
        configure(branchBtn, key: .createBranch)
        configure(stashBtn, key: .stash)
        configure(commitBtn, key: .commit)

        publishSnapshotBtn.title = terminologyMode == .saveLoadMetaphor ? L("发公开版", "Publish Public") : L("发布快照", "Publish Snapshot")
        publishSnapshotBtn.toolTip = showHoverExplanations
            ? L("把当前开发分支（如 main）打包成单条干净快照提交到公开分支（如 public），本地开发历史完整保留，可选同步推送到远端。", "Squash the current dev branch (e.g., main) into a single clean snapshot commit on a public branch (e.g., public), preserving local history with optional push.")
            : nil
        moreToolsBtn.toolTip = showHoverExplanations
            ? L("高级 Git 工具箱：异名推送、远端仓库管理、孤儿分支、压缩合并、Clone、Submodule 与 Worktree。", "Advanced Git tools: refspec push, remotes, orphan branches, squash merge, clone, submodules, and worktrees.")
            : nil
        amendCheck.toolTip = showHoverExplanations
            ? L("将当前改动合并到上一条提交中（git commit --amend），不产生新节点。", "Fold current changes into the previous commit (git commit --amend) without creating a new node.")
            : nil

        fetchBtn.isHidden = (visualStyle == .simpleSaveLoad)
        beginnerBanner.isHidden = (visualStyle != .simpleSaveLoad)
        beginnerBanner.stringValue = terminologyMode == .saveLoadMetaphor
            ? L("💡 点「发公开版」可一键单提交发布 · 左侧时光机可救回误删 · 拖拽节点可合并", "💡 Click \"Publish Public\" for 1-commit releases · Use Reflog on the left to recover · Drag nodes to merge")
            : L("💡 点击节点查看改动 · 「发布快照」支持单提交开源 · 拖拽节点可快捷合并", "💡 Click a node to inspect diff · \"Publish Snapshot\" for 1-commit release · Drag nodes to merge")

        graphCanvas.visualStyle = visualStyle
        graphCanvas.terminologyMode = terminologyMode
        graphCanvas.showHoverExplanations = showHoverExplanations

        if broadcast {
            let vStyle = visualStyle
            let tMode = terminologyMode
            let hExp = showHoverExplanations
            _ = ThemeConfig.update(postNotification: false) { cfg in
                cfg.gitVisualStyle = vStyle
                cfg.gitTerminologyMode = tMode
                cfg.gitShowHoverExplanations = hExp
            }
            NotificationCenter.default.post(name: Self.visualConfigChangedNotification, object: nil)
        }
        rebuildSidebarItems()
    }

    @objc private func styleSegmentChanged() {
        visualStyle = (styleSegment.selectedSegment == 0) ? .proGraph : .simpleSaveLoad
        applyVisualPreferences(broadcast: true)
    }

    @objc private func termPopupChanged() {
        let idx = termPopup.indexOfSelectedItem
        guard GitTerminologyMode.allCases.indices.contains(idx) else { return }
        terminologyMode = GitTerminologyMode.allCases[idx]
        applyVisualPreferences(broadcast: true)
    }

    @objc private func explainToggleChanged() {
        showHoverExplanations = (explainToggle.state == .on)
        applyVisualPreferences(broadcast: true)
    }

    @objc private func scopeSegmentChanged() {
        showAllBranches = (scopeSegment.selectedSegment == 0)
        reloadAll()
    }

    @objc private func searchQueryChanged() {
        searchQuery = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        applyGraphFilter()
    }

    @objc private func amendCheckChanged() {
        updateCommitButtonEnabled()
    }

    private func updateCommitButtonEnabled() {
        guard let snap = snapshot else {
            commitBtn.isEnabled = false
            return
        }
        commitBtn.isEnabled = (amendCheck.state == .on) || !snap.changedFiles.isEmpty
    }

    private func applyGraphFilter() {
        if searchQuery.isEmpty {
            filteredGraphRows = allGraphRows
        } else {
            let matchingCommits = allGraphRows.map(\.commit).filter { c in
                c.message.lowercased().contains(searchQuery)
                    || c.author.lowercased().contains(searchQuery)
                    || c.shortHash.lowercased().contains(searchQuery)
                    || c.refs.contains { $0.name.lowercased().contains(searchQuery) }
            }
            filteredGraphRows = GitGraphLayoutEngine.buildLayout(commits: matchingCommits)
        }
        graphCanvas.isFiltered = !searchQuery.isEmpty
        graphCanvas.rows = filteredGraphRows
        graphCanvas.syncWidthToScrollView()
    }

    private func filterGraphBySidebarRef(_ ref: String) {
        searchField.stringValue = ref
        searchQuery = ref.lowercased()
        if !showAllBranches {
            showAllBranches = true
            scopeSegment.selectedSegment = 0
            detailMode = .commitHistory
            reloadAll()
            return
        }
        applyGraphFilter()
        if let first = filteredGraphRows.first?.commit {
            graphCanvas.selectedCommitHash = first.fullHash
            selectCommitNode(first)
        }
    }

    private var reloadGeneration: Int = 0

    public func reloadAll() {
        reloadGeneration += 1
        let expectedGen = reloadGeneration
        let root = repoRoot
        let allB = showAllBranches
        statusFootLabel.stringValue = L("正在同步 Git 图谱…", "Syncing Git graph…")
        Task { @MainActor [weak self] in
            let bundle = await Task.detached(priority: .userInitiated) {
                let snap = GitService.snapshot(for: root)
                let rows = GitService.graphRows(repoRoot: root, limit: 150, allBranches: allB)
                let tags = GitService.listTags(repoRoot: root)
                let remoteBranches = GitService.listRemoteBranches(repoRoot: root)
                let stashes = GitService.listStashes(repoRoot: root)
                let remotes = GitService.listRemotes(repoRoot: root)
                let reflog = GitService.reflog(repoRoot: root, limit: 60)
                let submodules = GitService.listSubmodules(repoRoot: root)
                let worktrees = GitService.listWorktrees(repoRoot: root)
                let op = GitService.inProgressOperation(repoRoot: root)
                let conflicts = GitService.listConflictFiles(repoRoot: root)
                return (snap, rows, tags, remoteBranches, stashes, remotes, reflog, submodules, worktrees, op, conflicts)
            }.value
            guard let self, self.reloadGeneration == expectedGen, self.repoRoot == root else { return }
            self.snapshot = bundle.0
            self.allGraphRows = bundle.1
            self.tags = bundle.2
            self.remoteBranches = bundle.3
            self.stashes = bundle.4
            self.remotes = bundle.5
            self.reflogEntries = bundle.6
            self.submodules = bundle.7
            self.worktrees = bundle.8
            self.inProgressOp = bundle.9
            self.conflictFiles = bundle.10

            // 更新进行中操作 / 冲突横幅
            if let op = bundle.9 {
                let cCount = bundle.10.count
                let cHint = cCount > 0 ? L("（\(cCount) 个冲突文件，请在工作区右键选择采用我方/对方）", " (\(cCount) conflicted files; right-click in Working Tree to pick Ours/Theirs)") : L("（冲突已清空，可点「继续」完成）", " (conflicts resolved; click \"Continue\" to finish)")
                self.conflictBannerLabel.stringValue = L("⚠️ 正在进行 \(op) 操作 \(cHint)", "⚠️ \(op) in progress \(cHint)")
                self.conflictBanner.isHidden = false
                self.conflictBannerHeightConstraint?.constant = 32
            } else if !bundle.10.isEmpty {
                self.conflictBannerLabel.stringValue = L("⚠️ 检测到 \(bundle.10.count) 个未解决冲突文件，请在工作区右键选择解决策略", "⚠️ \(bundle.10.count) unresolved conflict files detected; right-click in Working Tree to resolve")
                self.conflictBanner.isHidden = false
                self.conflictBannerHeightConstraint?.constant = 32
            } else {
                self.conflictBanner.isHidden = true
                self.conflictBannerHeightConstraint?.constant = 0
            }

            if let snap = self.snapshot {
                let branchPrefix = self.terminologyMode == .saveLoadMetaphor ? L("当前世界线", "Current Timeline") : L("当前分支", "Current Branch")
                self.repoTitleLabel.stringValue = L("⎇ \(snap.repoRoot.lastPathComponent)  ·  \(branchPrefix)：\(snap.currentBranch)  ·  待提交 \(snap.changedFiles.count) 项  ·  远端 \(bundle.5.count) 个", "⎇ \(snap.repoRoot.lastPathComponent)  ·  \(branchPrefix): \(snap.currentBranch)  ·  \(snap.changedFiles.count) pending  ·  \(bundle.5.count) remotes")
                self.updateCommitButtonEnabled()
                self.statusFootLabel.stringValue = L("图谱 \(bundle.1.count) 节点 · \(snap.branches.count) 分支 · \(bundle.2.count) 标签 · \(bundle.6.count) 时光机记录", "\(bundle.1.count) commits · \(snap.branches.count) branches · \(bundle.2.count) tags · \(bundle.6.count) reflog entries")
            } else {
                self.repoTitleLabel.stringValue = L("未检测到 Git 仓库：\(root.path)", "No Git repository detected: \(root.path)")
                self.commitBtn.isEnabled = false
                self.statusFootLabel.stringValue = L("该目录尚未初始化 Git", "Git is not initialized in this folder")
            }

            self.rebuildSidebarItems()
            self.applyGraphFilter()

            switch self.detailMode {
            case .workingTree:
                self.filesTable.reloadData()
            case .reflog:
                self.filesTable.reloadData()
            case .commandLog:
                self.renderCommandLog()
            case .commitHistory:
                if let sel = self.selectedCommit,
                   self.filteredGraphRows.contains(where: { $0.commit.fullHash == sel.fullHash }) {
                    self.selectCommitNode(sel)
                } else if let first = self.filteredGraphRows.first?.commit {
                    self.graphCanvas.selectedCommitHash = first.fullHash
                    self.selectCommitNode(first)
                }
            }
        }
    }

    private func rebuildSidebarItems() {
        var list: [SidebarRowItem] = []
        let dirtyCount = snapshot?.changedFiles.count ?? 0
        let workLabel = terminologyMode == .saveLoadMetaphor ? L("工作区（待存档）", "Working Tree (Pending)") : L("工作区与时光机", "Working Tree & Reflog")
        list.append(.init(title: workLabel, icon: nil, isHeader: true, section: nil, badgeText: nil))

        let workBadge: String?
        if !conflictFiles.isEmpty {
            workBadge = "⚠️\(conflictFiles.count)"
        } else if dirtyCount > 0 {
            workBadge = "\(dirtyCount)"
        } else {
            workBadge = nil
        }

        list.append(.init(
            title: terminologyMode == .saveLoadMetaphor ? L("待存档改动", "Pending Changes") : L("文件状态 / 改动", "Status / Changes"),
            icon: "doc.badge.gearshape",
            isHeader: false,
            section: .workingChanges,
            badgeText: workBadge
        ))
        list.append(.init(
            title: terminologyMode == .saveLoadMetaphor ? L("存档时间线图谱", "Commit Timeline Graph") : L("提交图谱历史", "Commit Graph History"),
            icon: "point.3.connected.trianglepath.dotted",
            isHeader: false,
            section: .graphHistory,
            badgeText: "\(allGraphRows.count)"
        ))
        list.append(.init(
            title: terminologyMode == .saveLoadMetaphor ? L("后悔药时光机 (Reflog)", "Time Machine (Reflog)") : L("Reflog 时光机", "Reflog Time Machine"),
            icon: "clock.arrow.circlepath",
            isHeader: false,
            section: .reflogHistory,
            badgeText: reflogEntries.isEmpty ? nil : "\(reflogEntries.count)"
        ))
        list.append(.init(
            title: L("命令执行日志", "Command Log"),
            icon: "terminal",
            isHeader: false,
            section: .commandLog,
            badgeText: nil
        ))

        let branchHeader = terminologyMode == .saveLoadMetaphor ? L("平行世界（本地分支）", "Timelines (Local Branches)") : L("本地分支", "Local Branches")
        list.append(.init(title: branchHeader, icon: nil, isHeader: true, section: nil, badgeText: nil))
        let current = snapshot?.currentBranch ?? ""
        for b in (snapshot?.branches ?? []) {
            list.append(.init(
                title: b,
                icon: b == current ? "checkmark.circle.fill" : "arrow.triangle.branch",
                isHeader: false,
                section: .localBranch(b),
                badgeText: b == current ? L("当前", "HEAD") : nil
            ))
        }

        // 远端仓库管理
        list.append(.init(title: L("远端仓库 (Remotes)", "Remotes"), icon: nil, isHeader: true, section: nil, badgeText: nil))
        for r in remotes {
            let hostBadge = URL(string: r.fetchURL)?.host ?? (r.fetchURL.contains("github.com") ? "github" : "remote")
            list.append(.init(
                title: r.name,
                icon: "network",
                isHeader: false,
                section: .remote(r),
                badgeText: hostBadge
            ))
        }
        list.append(.init(
            title: L("+ 添加远端仓库…", "+ Add Remote…"),
            icon: "plus.circle",
            isHeader: false,
            section: .addRemote,
            badgeText: nil
        ))

        if visualStyle == .proGraph && !remoteBranches.isEmpty {
            list.append(.init(title: L("远端分支", "Remote Branches"), icon: nil, isHeader: true, section: nil, badgeText: nil))
            for rb in remoteBranches.prefix(20) {
                list.append(.init(title: rb, icon: "cloud", isHeader: false, section: .remoteBranch(rb), badgeText: nil))
            }
        }

        if !tags.isEmpty {
            let tagHeader = terminologyMode == .saveLoadMetaphor ? L("里程碑书签（标签）", "Milestones (Tags)") : L("标签 (Tags)", "Tags")
            list.append(.init(title: tagHeader, icon: nil, isHeader: true, section: nil, badgeText: nil))
            for t in tags.prefix(20) {
                list.append(.init(title: t, icon: "tag", isHeader: false, section: .tag(t), badgeText: nil))
            }
        }

        if !stashes.isEmpty {
            let stashHeader = terminologyMode == .saveLoadMetaphor ? L("临时寄存箱", "Temp Stashes") : L("暂存草稿 (Stashes)", "Stashes")
            list.append(.init(title: stashHeader, icon: nil, isHeader: true, section: nil, badgeText: nil))
            for st in stashes {
                list.append(.init(title: st.message, icon: "tray.full", isHeader: false, section: .stash(st), badgeText: st.refName))
            }
        }

        if !submodules.isEmpty {
            list.append(.init(title: L("子模块 (Submodules)", "Submodules"), icon: nil, isHeader: true, section: nil, badgeText: nil))
            for sm in submodules {
                list.append(.init(title: sm.path, icon: "shippingbox", isHeader: false, section: .submodule(sm), badgeText: sm.statusSymbol))
            }
        }

        if worktrees.count > 1 {
            list.append(.init(title: L("多工作树 (Worktrees)", "Worktrees"), icon: nil, isHeader: true, section: nil, badgeText: nil))
            for wt in worktrees {
                let name = (wt.path as NSString).lastPathComponent
                list.append(.init(title: "\(name) (\(wt.branch))", icon: "folder.badge.gearshape", isHeader: false, section: .worktree(wt), badgeText: wt.isMain ? L("主", "Main") : nil))
            }
        }

        sidebarItems = list
        sidebarTable.reloadData()
    }

    private func updateFilesColumnHeader() {
        guard let col = filesTable.tableColumns.first else { return }
        switch detailMode {
        case .workingTree:
            col.title = L("工作区变更（右键暂存/解决冲突/Blame/放弃）", "Working Tree Changes (right-click to stage / resolve / Blame / discard)")
        case .reflog:
            col.title = L("Reflog 时光机（右键可检出或建分支恢复）", "Reflog Time Machine (right-click to checkout or recover branch)")
        case .commitHistory, .commandLog:
            col.title = L("提交变更文件（右键可查看 Blame）", "Changed Files in Commit (right-click for Blame)")
        }
    }

    private func selectCommitNode(_ commit: GitGraphCommit) {
        detailMode = .commitHistory
        updateFilesColumnHeader()
        stageFirstHunkBtn.isHidden = true
        selectedCommit = commit
        let root = repoRoot
        let hash = commit.fullHash
        Task { @MainActor [weak self] in
            let (files, fullDiff) = await Task.detached(priority: .userInitiated) {
                let f = GitService.commitChangedFiles(repoRoot: root, fullHash: hash)
                let d = GitService.commitFileDiff(repoRoot: root, fullHash: hash, relativePath: f.first?.relativePath)
                return (f, d)
            }.value
            guard let self, self.selectedCommit?.fullHash == hash else { return }
            self.selectedCommitFiles = files
            self.filesTable.reloadData()
            if !files.isEmpty {
                self.filesTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            }
            self.currentInspectedFilePath = files.first?.relativePath
            if self.showingBlame, let rel = self.currentInspectedFilePath {
                self.loadBlameView(relativePath: rel)
            } else {
                self.diffTitleLabel.stringValue = L("Commit \(commit.shortHash) · \(files.first?.relativePath ?? "概览")", "Commit \(commit.shortHash) · \(files.first?.relativePath ?? "Overview")")
                self.diffTextView.textStorage?.setAttributedString(
                    GitPanelController.colorizeDiff(fullDiff, filePath: files.first?.relativePath ?? commit.shortHash)
                )
                self.diffTextView.scrollToBeginningOfDocument(nil)
            }
        }
    }

    private func renderCommandLog() {
        diffTitleLabel.stringValue = L("命令执行日志（最近 40 条）", "Command Log (Last 40)")
        stageFirstHunkBtn.isHidden = true
        let entries = GitCommandLogger.shared.recentEntries()
        let lines = entries.map { "[\($0.succeeded ? "OK" : "ERR")] \($0.command)\n\($0.output)" }.joined(separator: "\n\n")
        diffTextView.string = lines.isEmpty ? L("暂无命令执行记录。", "No command history yet.") : lines
    }

    // MARK: - Interactive Actions & Drag-and-Drop

    private func performNodeAction(_ action: GitNodeAction) {
        let root = repoRoot
        switch action {
        case .copyHash(let c):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(c.fullHash, forType: .string)
            statusFootLabel.stringValue = L("已复制完整 Commit ID：\(c.shortHash)", "Copied full Commit ID: \(c.shortHash)")

        case .checkout(let c):
            let target = c.primaryBranchName ?? c.fullHash
            runGitTask(label: GitGlossary.describe(.checkout, mode: terminologyMode).title) {
                GitService.checkout(repoRoot: root, branch: target)
            }

        case .createBranch(let c):
            let desc = GitGlossary.describe(.createBranch, mode: terminologyMode)
            guard let name = promptInput(title: L("\(desc.title)（起点 \(c.shortHash)）", "\(desc.title) (from \(c.shortHash))"), info: desc.explanation, placeholder: L("例如：feature/new-idea", "e.g., feature/new-idea")) else { return }
            runGitTask(label: desc.title) {
                GitService.createBranch(repoRoot: root, name: name, startPoint: c.fullHash, checkout: true)
            }

        case .mergeIntoCurrent(let c):
            let target = c.primaryBranchName ?? c.fullHash
            let desc = GitGlossary.describe(.merge, mode: terminologyMode)
            guard confirmAction(title: L("\(desc.title)：将 \(target) 合并到当前分支？", "\(desc.title): merge \(target) into current branch?"), info: desc.explanation) else { return }
            runGitTask(label: desc.title) {
                GitService.merge(repoRoot: root, sourceRef: target)
            }

        case .rebaseOnto(let c):
            let target = c.primaryBranchName ?? c.fullHash
            let desc = GitGlossary.describe(.rebase, mode: terminologyMode)
            guard confirmAction(title: L("\(desc.title)：将当前分支变基到 \(target)？", "\(desc.title): rebase current branch onto \(target)?"), info: desc.explanation) else { return }
            runGitTask(label: desc.title) {
                GitService.rebase(repoRoot: root, ontoRef: target)
            }

        case .cherryPick(let c):
            let desc = GitGlossary.describe(.cherryPick, mode: terminologyMode)
            guard confirmAction(title: "\(desc.title)：\(c.shortHash)「\(c.message)」？", info: desc.explanation) else { return }
            runGitTask(label: desc.title) {
                GitService.cherryPick(repoRoot: root, commitHash: c.fullHash)
            }

        case .revert(let c):
            let desc = GitGlossary.describe(.revert, mode: terminologyMode)
            guard confirmAction(title: "\(desc.title)：\(c.shortHash)「\(c.message)」？", info: desc.explanation) else { return }
            runGitTask(label: desc.title) {
                GitService.revertCommit(repoRoot: root, commitHash: c.fullHash)
            }

        case .resetSoft(let c):
            let desc = GitGlossary.describe(.resetSoft, mode: terminologyMode)
            guard confirmAction(title: "\(desc.title) → \(c.shortHash)？", info: desc.explanation) else { return }
            runGitTask(label: desc.title) {
                GitService.reset(repoRoot: root, commitHash: c.fullHash, hard: false)
            }

        case .resetHard(let c):
            let desc = GitGlossary.describe(.resetHard, mode: terminologyMode)
            guard confirmAction(title: "⚠️ \(desc.title) → \(c.shortHash)？", info: desc.explanation, destructive: true) else { return }
            runGitTask(label: desc.title) {
                GitService.reset(repoRoot: root, commitHash: c.fullHash, hard: true)
            }

        case .createTag(let c):
            let desc = GitGlossary.describe(.createTag, mode: terminologyMode)
            guard let tag = promptInput(title: L("\(desc.title)（节点 \(c.shortHash)）", "\(desc.title) (commit \(c.shortHash))"), info: desc.explanation, placeholder: L("例如：v1.0.0", "e.g., v1.0.0")) else { return }
            runGitTask(label: desc.title) {
                GitService.createTag(repoRoot: root, name: tag, commitHash: c.fullHash)
            }
        }
    }

    private func handleDragDrop(source: GitGraphCommit, target: GitGraphCommit) {
        let mode = terminologyMode
        let mergeDesc = GitGlossary.describe(.merge, mode: mode)
        let pickDesc = GitGlossary.describe(.cherryPick, mode: mode)
        let rebaseDesc = GitGlossary.describe(.rebase, mode: mode)

        let alert = NSAlert()
        alert.messageText = L("拖拽节点交互：\(source.shortHash) → \(target.shortHash)", "Drag Commit Action: \(source.shortHash) → \(target.shortHash)")
        alert.informativeText = L("你把节点「\(source.message)」拖到了「\(target.message)」。请选择要执行的操作：\n\n• \(mergeDesc.title)：\(mergeDesc.explanation)\n• \(pickDesc.title)：\(pickDesc.explanation)\n• \(rebaseDesc.title)：\(rebaseDesc.explanation)", "You dragged \"\(source.message)\" onto \"\(target.message)\". Choose an action:\n\n• \(mergeDesc.title): \(mergeDesc.explanation)\n• \(pickDesc.title): \(pickDesc.explanation)\n• \(rebaseDesc.title): \(rebaseDesc.explanation)")
        alert.addButton(withTitle: mergeDesc.title)
        alert.addButton(withTitle: pickDesc.title)
        alert.addButton(withTitle: rebaseDesc.title)
        alert.addButton(withTitle: L("取消", "Cancel"))
        let resp = alert.runModal()
        switch resp {
        case .alertFirstButtonReturn:
            performNodeAction(.mergeIntoCurrent(source))
        case .alertSecondButtonReturn:
            performNodeAction(.cherryPick(source))
        case .alertThirdButtonReturn:
            performNodeAction(.rebaseOnto(target))
        default:
            break
        }
    }

    private func runGitTask(label: String, onSuccess: (() -> Void)? = nil, work: @escaping @Sendable () -> CommandResult) {
        statusFootLabel.stringValue = L("正在执行：\(label)…", "Running: \(label)…")
        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated, operation: work).value
            guard let self else { return }
            if !res.succeeded {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L("\(label)失败", "\(label) failed")
                alert.informativeText = res.stderr.isEmpty ? res.stdout : res.stderr
                alert.runModal()
            } else {
                onSuccess?()
                let note = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                self.statusFootLabel.stringValue = note.isEmpty ? L("\(label)完成 ✓", "\(label) done ✓") : L("\(label)完成 ✓ · \(note.prefix(60))", "\(label) done ✓ · \(note.prefix(60))")
            }
            self.reloadAll()
            self.onGitMutated?()
        }
    }

    private func confirmAction(title: String, info: String, destructive: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = destructive ? .critical : .informational
        alert.messageText = title
        alert.informativeText = info
        alert.addButton(withTitle: destructive ? L("确认执行", "Confirm") : L("继续", "Continue"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func promptInput(title: String, info: String, placeholder: String, defaultValue: String = "") -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        tf.placeholderString = placeholder
        tf.stringValue = defaultValue
        alert.accessoryView = tf
        alert.addButton(withTitle: L("确定", "OK"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let val = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return val.isEmpty ? nil : val
    }

    private func makeFormStack(rows: [(String, NSView)], width: CGFloat = 380) -> NSView {
        let rowH: CGFloat = 28
        let totalH = CGFloat(rows.count) * rowH + 8
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: totalH))
        for (idx, (label, view)) in rows.enumerated() {
            let y = totalH - CGFloat(idx + 1) * rowH
            if !label.isEmpty {
                let lbl = NSTextField(labelWithString: label)
                lbl.font = .systemFont(ofSize: 12)
                lbl.alignment = .right
                lbl.frame = NSRect(x: 0, y: y + 4, width: 110, height: 20)
                container.addSubview(lbl)
                view.frame = NSRect(x: 118, y: y + 2, width: width - 122, height: 24)
            } else {
                view.frame = NSRect(x: 118, y: y + 2, width: width - 122, height: 22)
            }
            container.addSubview(view)
        }
        return container
    }

    // MARK: - Top, More Tools & Footer Bar Actions

    @objc private func actionPull() {
        let root = repoRoot
        runGitTask(label: GitGlossary.describe(.pull, mode: terminologyMode).title) { GitService.pull(repoRoot: root) }
    }

    @objc private func actionPush() {
        let root = repoRoot
        runGitTask(label: GitGlossary.describe(.push, mode: terminologyMode).title) { GitService.push(repoRoot: root) }
    }

    @objc private func actionFetch() {
        let root = repoRoot
        runGitTask(label: GitGlossary.describe(.fetch, mode: terminologyMode).title) { GitService.fetch(repoRoot: root) }
    }

    @objc private func actionNewBranch() {
        let desc = GitGlossary.describe(.createBranch, mode: terminologyMode)
        guard let name = promptInput(title: desc.title, info: desc.explanation, placeholder: L("例如：feature/my-work", "e.g., feature/my-work")) else { return }
        let root = repoRoot
        runGitTask(label: desc.title) { GitService.createBranch(repoRoot: root, name: name, checkout: true) }
    }

    @objc private func actionStashPush() {
        let desc = GitGlossary.describe(.stash, mode: terminologyMode)
        let alert = NSAlert()
        alert.messageText = desc.title
        alert.informativeText = desc.explanation
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        tf.placeholderString = L("备注（可留空）", "Note (optional)")
        alert.accessoryView = tf
        alert.addButton(withTitle: L("暂存", "Stash"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let note = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = repoRoot
        runGitTask(label: desc.title) { GitService.stashPush(repoRoot: root, message: note.isEmpty ? nil : note) }
    }

    @objc private func actionRefresh() {
        reloadAll()
    }

    @objc private func actionShowMoreToolsMenu() {
        let menu = NSMenu()
        func add(_ title: String, _ sel: Selector) {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        add(L("🚀 一键发布干净快照到公开分支…", "🚀 Publish Clean Snapshot to Public Branch…"), #selector(actionPublishSnapshot))
        add(L("📤 高级推送（异名映射 public:main / Force-with-Lease / 标签）…", "📤 Advanced Push (Refspec public:main / Force-with-Lease / Tags)…"), #selector(actionAdvancedPush))
        menu.addItem(.separator())
        add(L("⬇️ 拉取并变基 (git pull --rebase)", "⬇️ Pull & Rebase (git pull --rebase)"), #selector(actionPullRebase))
        add(L("🔄 抓取全部远端并清理失效分支 (fetch --prune)", "🔄 Fetch All & Prune (fetch --prune)"), #selector(actionFetchPrune))
        menu.addItem(.separator())
        add(L("🌐 添加远端仓库 (git remote add)…", "🌐 Add Remote (git remote add)…"), #selector(actionAddRemote))
        add(L("🌱 新建无历史孤儿分支 (git checkout --orphan)…", "🌱 New Orphan Branch (git checkout --orphan)…"), #selector(actionCreateOrphanBranch))
        add(L("🗜️ 压缩合并其他分支到当前 (git merge --squash)…", "🗜️ Squash Merge Branch (git merge --squash)…"), #selector(actionSquashMerge))
        add(L("🔀 保留分叉记录合并 (git merge --no-ff)…", "🔀 No-Fast-Forward Merge (git merge --no-ff)…"), #selector(actionNoFFMerge))
        menu.addItem(.separator())
        add(L("📦 克隆远程仓库到本地 (git clone)…", "📦 Clone Remote Repository (git clone)…"), #selector(actionCloneRepo))
        add(L("🧩 初始化并更新所有子模块 (submodule update)…", "🧩 Init & Update Submodules (submodule update)…"), #selector(actionUpdateSubmodules))
        add(L("🌳 新增多工作树目录 (git worktree add)…", "🌳 Add Worktree (git worktree add)…"), #selector(actionAddWorktree))

        let pt = NSPoint(x: 0, y: moreToolsBtn.bounds.height + 4)
        menu.popUp(positioning: nil, at: pt, in: moreToolsBtn)
    }

    @objc private func actionPublishSnapshot() {
        showPublishSnapshotModal(defaultSourceBranch: snapshot?.currentBranch ?? "main")
    }

    private func showPublishSnapshotModal(defaultSourceBranch: String) {
        let alert = NSAlert()
        alert.messageText = L("🚀 一键发布干净快照到公开分支", "🚀 Publish Clean Snapshot to Public Branch")
        alert.informativeText = L("将「源开发分支」的当前完整代码打包成单条干净提交写入「目标公开分支」（首次会自动创建无历史孤儿分支），完成后自动切回原开发分支，完整保留本地开发历史。", "Squash the source dev branch into a single clean commit on the target public branch (creating an orphan branch on first run), then switch back with local dev history intact.")

        let srcField = NSTextField(string: defaultSourceBranch)
        let dstField = NSTextField(string: defaultSourceBranch == "public" ? "release" : "public")
        let msgField = NSTextField(string: "Release snapshot")
        msgField.placeholderString = L("例如：Release v1.0.0", "e.g., Release v1.0.0")
        let remoteField = NSTextField(string: "")
        remoteField.placeholderString = L("留空则仅本地提交（如 origin）", "Leave empty for local-only (e.g., origin)")
        let remoteBranchField = NSTextField(string: "")
        remoteBranchField.placeholderString = L("留空则与公开分支同名（如 main）", "Leave empty to match public branch (e.g., main)")

        alert.accessoryView = makeFormStack(rows: [
            (L("源开发分支：", "Source Dev Branch:"), srcField),
            (L("目标公开分支：", "Target Public Branch:"), dstField),
            (L("发布提交说明：", "Release Commit Message:"), msgField),
            (L("同步推送远端：", "Push to Remote:"), remoteField),
            (L("远端目标分支：", "Remote Target Branch:"), remoteBranchField)
        ], width: 420)
        alert.addButton(withTitle: L("立即发布快照", "Publish Snapshot"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let src = srcField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let dst = dstField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let msg = msgField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let rem = remoteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let remBranch = remoteBranchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = repoRoot
        runGitTask(label: L("发布公开快照 \(src) → \(dst)", "Publish Snapshot \(src) → \(dst)")) {
            GitService.publishCleanSnapshot(
                repoRoot: root,
                sourceBranch: src,
                targetBranch: dst,
                commitMessage: msg,
                remote: rem.isEmpty ? nil : rem,
                remoteBranch: remBranch.isEmpty ? nil : remBranch
            )
        }
    }

    @objc private func actionAdvancedPush() {
        let alert = NSAlert()
        alert.messageText = L("📤 高级推送（Refspec 异名映射）", "📤 Advanced Push (Refspec Mapping)")
        alert.informativeText = L("可将本地任意分支（例如 public）推送到远端的指定分支（例如 main），即执行 git push origin public:main。", "Push any local branch (e.g., public) to a different remote branch (e.g., main) via git push origin public:main.")

        let remoteField = NSTextField(string: remotes.first?.name ?? "origin")
        let localField = NSTextField(string: snapshot?.currentBranch ?? "main")
        let remoteBranchField = NSTextField(string: "")
        remoteBranchField.placeholderString = L("留空同名推送，或填 main 实现异名映射", "Leave empty for same name, or enter main for refspec mapping")
        let upstreamCheck = NSButton(checkboxWithTitle: L("建立上游追踪 (-u)", "Set Upstream Tracking (-u)"), target: nil, action: nil)
        let forceLeaseCheck = NSButton(checkboxWithTitle: L("安全强推 (--force-with-lease)", "Safe Force Push (--force-with-lease)"), target: nil, action: nil)
        let tagsCheck = NSButton(checkboxWithTitle: L("同时推送所有标签 (--tags)", "Push All Tags (--tags)"), target: nil, action: nil)

        alert.accessoryView = makeFormStack(rows: [
            (L("远端名称：", "Remote Name:"), remoteField),
            (L("本地分支：", "Local Branch:"), localField),
            (L("远端目标分支：", "Remote Target Branch:"), remoteBranchField),
            ("", upstreamCheck),
            ("", forceLeaseCheck),
            ("", tagsCheck)
        ], width: 410)
        alert.addButton(withTitle: L("执行推送", "Push"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let r = remoteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let lb = localField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let rb = remoteBranchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = upstreamCheck.state == .on
        let fwl = forceLeaseCheck.state == .on
        let pt = tagsCheck.state == .on
        let root = repoRoot
        runGitTask(label: L("高级推送 \(lb)\(rb.isEmpty ? "" : ":\(rb)")", "Advanced Push \(lb)\(rb.isEmpty ? "" : ":\(rb)")")) {
            GitService.pushRefspec(
                repoRoot: root,
                remote: r,
                localBranch: lb,
                remoteBranch: rb.isEmpty ? nil : rb,
                setUpstream: u,
                forceWithLease: fwl,
                pushTags: pt
            )
        }
    }

    @objc private func actionPullRebase() {
        let root = repoRoot
        runGitTask(label: L("拉取并变基 (pull --rebase)", "Pull & Rebase (pull --rebase)")) { GitService.pull(repoRoot: root, rebase: true) }
    }

    @objc private func actionFetchPrune() {
        let root = repoRoot
        runGitTask(label: L("抓取并清理远端 (fetch --prune)", "Fetch & Prune (fetch --prune)")) { GitService.fetch(repoRoot: root, prune: true) }
    }

    @objc private func actionAddRemote() {
        let alert = NSAlert()
        alert.messageText = L("🌐 添加远端仓库 (git remote add)", "🌐 Add Remote (git remote add)")
        alert.informativeText = L("输入远端简称（常用 origin）与仓库地址（HTTPS 或 SSH）。", "Enter remote name (usually origin) and repository URL (HTTPS or SSH).")
        let nameField = NSTextField(string: remotes.isEmpty ? "origin" : "")
        nameField.placeholderString = L("例如：origin / upstream", "e.g., origin / upstream")
        let urlField = NSTextField(string: "")
        urlField.placeholderString = "https://github.com/owner/repo.git"
        alert.accessoryView = makeFormStack(rows: [
            (L("远端名称：", "Remote Name:"), nameField),
            (L("仓库地址：", "Repository URL:"), urlField)
        ], width: 420)
        alert.addButton(withTitle: L("添加", "Add"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let n = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = repoRoot
        runGitTask(label: L("添加远端 \(n)", "Add Remote \(n)")) { GitService.addRemote(repoRoot: root, name: n, url: u) }
    }

    @objc private func actionCreateOrphanBranch() {
        let alert = NSAlert()
        alert.messageText = L("🌱 新建无历史孤儿分支 (--orphan)", "🌱 New Orphan Branch (--orphan)")
        alert.informativeText = L("创建一个完全不包含过去 commit 历史的新分支（常用于首次开源公开分支或 gh-pages）。", "Create a new branch with zero prior commit history (ideal for public open-source releases or gh-pages).")
        let nameField = NSTextField(string: "public")
        let msgField = NSTextField(string: "")
        msgField.placeholderString = L("可选：填此项将直接完成首次提交", "Optional: fill to create the initial commit immediately")
        alert.accessoryView = makeFormStack(rows: [
            (L("分支名称：", "Branch Name:"), nameField),
            (L("初始提交说明：", "Initial Commit Message:"), msgField)
        ], width: 400)
        alert.addButton(withTitle: L("创建", "Create"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let n = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = msgField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = repoRoot
        runGitTask(label: L("创建孤儿分支 \(n)", "Create Orphan Branch \(n)")) {
            GitService.createOrphanBranch(repoRoot: root, name: n, initialCommitMessage: m.isEmpty ? nil : m)
        }
    }

    @objc private func actionSquashMerge() {
        let candidates = (snapshot?.branches ?? []).filter { $0 != snapshot?.currentBranch }
        let defaultBranch = candidates.first ?? ""
        guard let ref = promptInput(
            title: L("🗜️ 压缩合并 (git merge --squash)", "🗜️ Squash Merge (git merge --squash)"),
            info: L("把指定分支的所有改动压缩进当前暂存区（不带入其零碎历史），合并后输入说明点击提交即可生成单个整洁节点。", "Squash all changes from the target branch into the staging area without its granular history, ready for a single clean commit."),
            placeholder: L("要压缩合并的分支名或 Commit ID", "Branch name or Commit ID to squash-merge"),
            defaultValue: defaultBranch
        ) else { return }
        let root = repoRoot
        runGitTask(label: L("压缩合并 \(ref)", "Squash Merge \(ref)")) { GitService.merge(repoRoot: root, sourceRef: ref, squash: true) }
    }

    @objc private func actionNoFFMerge() {
        let candidates = (snapshot?.branches ?? []).filter { $0 != snapshot?.currentBranch }
        let defaultBranch = candidates.first ?? ""
        guard let ref = promptInput(
            title: L("🔀 保留分叉记录合并 (git merge --no-ff)", "🔀 No-FF Merge (git merge --no-ff)"),
            info: L("即使可快进也强制生成一个合并节点，在 DAG 图谱中清晰保留功能分支的开发轨迹。", "Always create a merge commit even when fast-forward is possible, preserving branch topology in the DAG."),
            placeholder: L("要合并的分支名", "Branch name to merge"),
            defaultValue: defaultBranch
        ) else { return }
        let root = repoRoot
        runGitTask(label: L("合并 \(ref) (--no-ff)", "Merge \(ref) (--no-ff)")) { GitService.merge(repoRoot: root, sourceRef: ref, noFastForward: true) }
    }

    @objc private func actionCloneRepo() {
        let alert = NSAlert()
        alert.messageText = L("📦 克隆远程仓库 (git clone)", "📦 Clone Remote Repository (git clone)")
        alert.informativeText = L("将远程仓库克隆到指定本地目录，完成后可直接在当前工作台打开。", "Clone a remote repository to a local folder and optionally open it immediately in Git Studio.")
        let urlField = NSTextField(string: "")
        urlField.placeholderString = "https://github.com/owner/repo.git"
        let destField = NSTextField(string: repoRoot.deletingLastPathComponent().appendingPathComponent("cloned-repo").path)
        let recCheck = NSButton(checkboxWithTitle: L("同时递归克隆子模块 (--recursive)", "Recursively clone submodules (--recursive)"), target: nil, action: nil)
        alert.accessoryView = makeFormStack(rows: [
            (L("仓库地址：", "Repository URL:"), urlField),
            (L("本地目标路径：", "Local Destination:"), destField),
            ("", recCheck)
        ], width: 440)
        alert.addButton(withTitle: L("开始克隆", "Start Clone"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let u = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let destPath = destField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty, !destPath.isEmpty else { return }
        let destURL = URL(fileURLWithPath: destPath, isDirectory: true)
        let rec = recCheck.state == .on
        statusFootLabel.stringValue = L("正在克隆仓库…", "Cloning repository…")
        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitService.cloneRepository(url: u, destination: destURL, recursive: rec)
            }.value
            guard let self else { return }
            if res.succeeded {
                self.statusFootLabel.stringValue = L("克隆完成 ✓：\(destURL.lastPathComponent)", "Clone complete ✓: \(destURL.lastPathComponent)")
                if self.confirmAction(title: L("克隆成功！是否立即切换到新仓库？", "Clone succeeded! Switch to the new repository now?"), info: destURL.path) {
                    self.updateRepoRoot(destURL)
                }
            } else {
                let err = NSAlert()
                err.alertStyle = .warning
                err.messageText = L("克隆失败", "Clone Failed")
                err.informativeText = res.stderr.isEmpty ? res.stdout : res.stderr
                err.runModal()
            }
        }
    }

    @objc private func actionUpdateSubmodules() {
        let root = repoRoot
        runGitTask(label: L("更新子模块", "Update Submodules")) { GitService.updateSubmodules(repoRoot: root, initRecursive: true) }
    }

    @objc private func actionAddWorktree() {
        let alert = NSAlert()
        alert.messageText = L("🌳 新增多工作树 (git worktree add)", "🌳 Add Worktree (git worktree add)")
        alert.informativeText = L("在独立文件夹中同时检出另一个分支，无需反复切换分支或 stash。", "Check out another branch in a separate folder simultaneously without switching branches or stashing.")
        let pathField = NSTextField(string: repoRoot.deletingLastPathComponent().appendingPathComponent("\(repoRoot.lastPathComponent)-wt").path)
        let branchField = NSTextField(string: "")
        branchField.placeholderString = L("分支名（如 hotfix/urgent）", "Branch name (e.g., hotfix/urgent)")
        let createNewCheck = NSButton(checkboxWithTitle: L("同时新建该分支 (-b)", "Create new branch (-b)"), target: nil, action: nil)
        createNewCheck.state = .on
        alert.accessoryView = makeFormStack(rows: [
            (L("工作树路径：", "Worktree Path:"), pathField),
            (L("分支名称：", "Branch Name:"), branchField),
            ("", createNewCheck)
        ], width: 420)
        alert.addButton(withTitle: L("创建工作树", "Create Worktree"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let p = pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = branchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !b.isEmpty else { return }
        let createNew = createNewCheck.state == .on
        let root = repoRoot
        runGitTask(label: L("创建工作树 \(b)", "Create Worktree \(b)")) {
            GitService.addWorktree(repoRoot: root, path: p, branch: b, createNewBranch: createNew)
        }
    }

    @objc private func actionContinueInProgressOp() {
        let root = repoRoot
        let opName = inProgressOp ?? L("操作", "Operation")
        runGitTask(label: L("继续 \(opName)", "Continue \(opName)")) { GitService.continueInProgressOperation(repoRoot: root) }
    }

    @objc private func actionAbortInProgressOp() {
        let opName = inProgressOp ?? L("操作", "Operation")
        guard confirmAction(title: L("⚠️ 确认中止当前的 \(opName)？", "⚠️ Abort current \(opName)?"), info: L("仓库将回滚到开始 \(opName) 之前的状态。", "The repository will be rolled back to the state before \(opName) started."), destructive: true) else { return }
        let root = repoRoot
        runGitTask(label: L("中止 \(opName)", "Abort \(opName)")) { GitService.abortInProgressOperation(repoRoot: root) }
    }

    @objc private func actionStageAll() {
        let root = repoRoot
        runGitTask(label: L("全部加入暂存区", "Stage All Changes")) { GitService.stageAll(repoRoot: root) }
    }

    @objc private func actionUnstageAll() {
        let root = repoRoot
        runGitTask(label: L("全部移出暂存区", "Unstage All Changes")) { GitService.unstageAll(repoRoot: root) }
    }

    @objc private func actionToggleBlame() {
        showingBlame = (blameToggleBtn.state == .on)
        guard let rel = currentInspectedFilePath else {
            if showingBlame {
                diffTitleLabel.stringValue = L("请先在左侧选择一个文件以查看逐行 Blame", "Select a file on the left to view line-by-line Blame")
            }
            return
        }
        if showingBlame {
            loadBlameView(relativePath: rel)
        } else if detailMode == .workingTree {
            loadWorkingDiff(relativePath: rel)
        } else if let c = selectedCommit {
            loadCommitFileDiff(commit: c, relativePath: rel)
        }
    }

    @objc private func actionStageFirstHunk() {
        guard detailMode == .workingTree,
              let patch = extractFirstHunkPatch(from: currentRawWorkingDiff) else {
            statusFootLabel.stringValue = L("当前文件没有可局部暂存的 Diff Hunk", "No diff hunk available to stage in this file")
            return
        }
        let root = repoRoot
        runGitTask(label: L("暂存首个 Hunk", "Stage First Hunk")) { GitService.stageHunk(repoRoot: root, patchText: patch, reverse: false) }
    }

    private func extractFirstHunkPatch(from rawDiff: String) -> String? {
        let lines = rawDiff.components(separatedBy: "\n")
        var headerLines: [String] = []
        var hunkLines: [String] = []
        var inFirstHunk = false
        for line in lines {
            if line.hasPrefix("@@ ") {
                if inFirstHunk { break }
                inFirstHunk = true
                hunkLines.append(line)
            } else if inFirstHunk {
                if line.hasPrefix("diff --git ") { break }
                hunkLines.append(line)
            } else if line.hasPrefix("diff --git ") || line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("index ") {
                headerLines.append(line)
            }
        }
        guard !headerLines.isEmpty, !hunkLines.isEmpty else { return nil }
        return (headerLines + hunkLines).joined(separator: "\n") + "\n"
    }

    @objc private func actionCommit() {
        let msg = commitField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = repoRoot
        if amendCheck.state == .on {
            let hasDirty = !(snapshot?.changedFiles.isEmpty ?? true)
            runGitTask(label: L("修补上次提交 (Amend)", "Amend Previous Commit"), onSuccess: { [weak self] in
                self?.commitField.stringValue = ""
                self?.amendCheck.state = .off
            }) {
                GitService.amendLastCommit(repoRoot: root, message: msg.isEmpty ? nil : msg, stageAll: hasDirty)
            }
            return
        }
        guard !msg.isEmpty else {
            statusFootLabel.stringValue = L("请先输入提交说明", "Enter a commit message first")
            return
        }
        let hasStaged = snapshot?.changedFiles.contains(where: \.staged) ?? false
        runGitTask(label: GitGlossary.describe(.commit, mode: terminologyMode).title, onSuccess: { [weak self] in
            self?.commitField.stringValue = ""
        }) {
            GitService.commit(repoRoot: root, relativePaths: [], message: msg, stageAll: !hasStaged)
        }
    }

    @objc private func sidebarDoubleClicked() {
        let row = sidebarTable.clickedRow
        guard sidebarItems.indices.contains(row), let sec = sidebarItems[row].section else { return }
        let root = repoRoot
        switch sec {
        case .localBranch(let b):
            runGitTask(label: "\(GitGlossary.describe(.checkout, mode: terminologyMode).title) \(b)") {
                GitService.checkout(repoRoot: root, branch: b)
            }
        case .stash(let st):
            let desc = GitGlossary.describe(.stashPop, mode: terminologyMode)
            guard confirmAction(title: "\(desc.title)：\(st.message)？", info: desc.explanation) else { return }
            runGitTask(label: desc.title) { GitService.stashPop(repoRoot: root, index: st.index) }
        case .addRemote:
            actionAddRemote()
        case .remote(let r):
            promptEditRemoteURL(r)
        case .worktree(let wt):
            updateRepoRoot(URL(fileURLWithPath: wt.path, isDirectory: true))
        default:
            break
        }
    }

    private func promptEditRemoteURL(_ remote: GitService.GitRemoteInfo) {
        guard let newURL = promptInput(
            title: L("修改远端「\(remote.name)」地址", "Edit Remote \"\(remote.name)\" URL"),
            info: L("当前地址：\(remote.fetchURL)", "Current URL: \(remote.fetchURL)"),
            placeholder: "https://github.com/owner/repo.git",
            defaultValue: remote.fetchURL
        ) else { return }
        let root = repoRoot
        let name = remote.name
        runGitTask(label: L("更新远端地址 \(name)", "Update Remote URL \(name)")) { GitService.setRemoteURL(repoRoot: root, name: name, url: newURL) }
    }

    // MARK: - NSTableViewDataSource / Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === sidebarTable { return sidebarItems.count }
        switch detailMode {
        case .workingTree: return snapshot?.changedFiles.count ?? 0
        case .reflog: return reflogEntries.count
        case .commitHistory, .commandLog: return selectedCommitFiles.count
        }
    }

    public func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        tableView === sidebarTable && sidebarItems.indices.contains(row) && sidebarItems[row].isHeader
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === sidebarTable {
            let item = sidebarItems[row]
            let cell = NSTableCellView()
            let tf = NSTextField(labelWithString: item.title)
            tf.lineBreakMode = .byTruncatingTail
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf)
            if item.isHeader {
                tf.font = .systemFont(ofSize: 10.5, weight: .semibold)
                tf.textColor = .tertiaryLabelColor
                NSLayoutConstraint.activate([
                    tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6)
                ])
            } else {
                let iv = NSImageView()
                iv.translatesAutoresizingMaskIntoConstraints = false
                if let icon = item.icon {
                    iv.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
                }
                cell.addSubview(iv)
                tf.font = .systemFont(ofSize: 12)
                var trailingAnchor = cell.trailingAnchor
                if let badge = item.badgeText {
                    let b = NSTextField(labelWithString: badge)
                    b.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
                    b.textColor = badge.hasPrefix("⚠️") ? .systemRed : .secondaryLabelColor
                    b.translatesAutoresizingMaskIntoConstraints = false
                    cell.addSubview(b)
                    NSLayoutConstraint.activate([
                        b.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                        b.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                    ])
                    trailingAnchor = b.leadingAnchor
                }
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 15),
                    iv.heightAnchor.constraint(equalToConstant: 15),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    tf.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6)
                ])
            }
            return cell
        }

        // 底部文件 / Reflog 列表
        let tf = NSTextField(labelWithString: "")
        tf.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        tf.lineBreakMode = .byTruncatingMiddle
        switch detailMode {
        case .workingTree:
            if let f = snapshot?.changedFiles[safe: row] {
                let stageTag = f.staged ? "✓" : "○"
                tf.stringValue = "\(stageTag) [\(f.badge.displayLabel)] \(f.relativePath)"
                switch f.badge {
                case .modified: tf.textColor = .systemOrange
                case .added, .untracked: tf.textColor = .systemGreen
                case .deleted, .conflict: tf.textColor = .systemRed
                default: tf.textColor = .labelColor
                }
            }
        case .reflog:
            if let entry = reflogEntries[safe: row] {
                tf.stringValue = "\(entry.selector)  \(entry.shortHash)  \(entry.action) (\(entry.relativeDate))"
                tf.textColor = .labelColor
            }
        case .commitHistory, .commandLog:
            if let f = selectedCommitFiles[safe: row] {
                tf.stringValue = "[\(f.status)] \(f.relativePath)"
                switch f.status {
                case "A": tf.textColor = .systemGreen
                case "D": tf.textColor = .systemRed
                case "M", "R": tf.textColor = .systemOrange
                default: tf.textColor = .labelColor
                }
            }
        }
        return tf
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView else { return }
        if tv === sidebarTable {
            let row = sidebarTable.selectedRow
            guard sidebarItems.indices.contains(row), let sec = sidebarItems[row].section else { return }
            switch sec {
            case .workingChanges:
                detailMode = .workingTree
                updateFilesColumnHeader()
                filesTable.reloadData()
                if let first = snapshot?.changedFiles.first {
                    filesTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                    currentInspectedFilePath = first.relativePath
                    if showingBlame {
                        loadBlameView(relativePath: first.relativePath)
                    } else {
                        loadWorkingDiff(relativePath: first.relativePath)
                    }
                } else {
                    currentInspectedFilePath = nil
                    stageFirstHunkBtn.isHidden = true
                    diffTitleLabel.stringValue = L("工作区干净", "Working Tree Clean")
                    diffTextView.string = L("当前工作区干净，没有未提交的改动。", "Working tree is clean with no uncommitted changes.")
                }
            case .graphHistory:
                detailMode = .commitHistory
                updateFilesColumnHeader()
                if let sel = selectedCommit ?? filteredGraphRows.first?.commit {
                    selectCommitNode(sel)
                }
            case .reflogHistory:
                detailMode = .reflog
                updateFilesColumnHeader()
                stageFirstHunkBtn.isHidden = true
                filesTable.reloadData()
                if let first = reflogEntries.first {
                    filesTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                    loadReflogDiff(entry: first)
                } else {
                    diffTitleLabel.stringValue = L("Reflog 时光机", "Reflog Time Machine")
                    diffTextView.string = L("暂无 Reflog 历史记录。", "No Reflog entries available.")
                }
            case .commandLog:
                detailMode = .commandLog
                renderCommandLog()
            case .addRemote:
                actionAddRemote()
            case .remote(let r):
                diffTitleLabel.stringValue = L("远端仓库：\(r.name)", "Remote: \(r.name)")
                stageFirstHunkBtn.isHidden = true
                diffTextView.string = L("远端名称：\(r.name)\nFetch URL：\(r.fetchURL)\nPush URL：\(r.pushURL)\n\n提示：双击或右键此项可修改地址或移除远端。", "Remote: \(r.name)\nFetch URL: \(r.fetchURL)\nPush URL: \(r.pushURL)\n\nTip: Double-click or right-click to edit URL or remove.")
            case .localBranch(let b), .remoteBranch(let b):
                filterGraphBySidebarRef(b)
            case .tag(let t):
                filterGraphBySidebarRef(t)
            case .submodule(let sm):
                diffTitleLabel.stringValue = L("子模块：\(sm.path)", "Submodule: \(sm.path)")
                stageFirstHunkBtn.isHidden = true
                diffTextView.string = L("路径：\(sm.path)\n提交：\(sm.commitHash)\n状态：\(sm.statusSymbol)\n描述：\(sm.description)", "Path: \(sm.path)\nCommit: \(sm.commitHash)\nStatus: \(sm.statusSymbol)\nDescription: \(sm.description)")
            case .worktree(let wt):
                diffTitleLabel.stringValue = L("工作树：\(wt.branch)", "Worktree: \(wt.branch)")
                stageFirstHunkBtn.isHidden = true
                diffTextView.string = L("路径：\(wt.path)\n分支：\(wt.branch)\nHEAD：\(wt.headHash)\n类型：\(wt.isMain ? "主工作树" : "附加工作树")\n\n提示：双击可直接在工作台切换到此工作树。", "Path: \(wt.path)\nBranch: \(wt.branch)\nHEAD: \(wt.headHash)\nType: \(wt.isMain ? "Main Worktree" : "Linked Worktree")\n\nTip: Double-click to switch to this worktree in Git Studio.")
            case .stash:
                break
            }
            return
        }

        // 文件表 / Reflog 表选中切换详情
        let row = filesTable.selectedRow
        switch detailMode {
        case .workingTree:
            if let f = snapshot?.changedFiles[safe: row] {
                currentInspectedFilePath = f.relativePath
                if showingBlame {
                    loadBlameView(relativePath: f.relativePath)
                } else {
                    loadWorkingDiff(relativePath: f.relativePath)
                }
            }
        case .reflog:
            if let entry = reflogEntries[safe: row] {
                loadReflogDiff(entry: entry)
            }
        case .commitHistory, .commandLog:
            if let c = selectedCommit, let f = selectedCommitFiles[safe: row] {
                currentInspectedFilePath = f.relativePath
                if showingBlame {
                    loadBlameView(relativePath: f.relativePath)
                } else {
                    loadCommitFileDiff(commit: c, relativePath: f.relativePath)
                }
            }
        }
    }

    private var inspectGeneration: Int = 0

    private func loadWorkingDiff(relativePath: String) {
        inspectGeneration += 1
        let gen = inspectGeneration
        let root = repoRoot
        diffTitleLabel.stringValue = L("工作区差异 · \(relativePath)", "Working Diff · \(relativePath)")
        stageFirstHunkBtn.isHidden = true
        currentRawWorkingDiff = ""
        Task { @MainActor [weak self] in
            let raw = await Task.detached(priority: .userInitiated) {
                GitService.diff(repoRoot: root, relativePath: relativePath)
            }.value
            guard let self, self.inspectGeneration == gen else { return }
            self.currentRawWorkingDiff = raw
            self.currentInspectedFilePath = relativePath
            self.stageFirstHunkBtn.isHidden = (self.extractFirstHunkPatch(from: raw) == nil)
            self.diffTextView.textStorage?.setAttributedString(GitPanelController.colorizeDiff(raw, filePath: relativePath))
            self.diffTextView.scrollToBeginningOfDocument(nil)
        }
    }

    private func loadCommitFileDiff(commit: GitGraphCommit, relativePath: String) {
        inspectGeneration += 1
        let gen = inspectGeneration
        let root = repoRoot
        let hash = commit.fullHash
        diffTitleLabel.stringValue = "Commit \(commit.shortHash) · \(relativePath)"
        stageFirstHunkBtn.isHidden = true
        currentRawWorkingDiff = ""
        Task { @MainActor [weak self] in
            let raw = await Task.detached(priority: .userInitiated) {
                GitService.commitFileDiff(repoRoot: root, fullHash: hash, relativePath: relativePath)
            }.value
            guard let self, self.inspectGeneration == gen else { return }
            self.diffTextView.textStorage?.setAttributedString(GitPanelController.colorizeDiff(raw, filePath: relativePath))
            self.diffTextView.scrollToBeginningOfDocument(nil)
        }
    }

    private func loadReflogDiff(entry: GitService.GitReflogEntry) {
        inspectGeneration += 1
        let gen = inspectGeneration
        let root = repoRoot
        let hash = entry.fullHash
        diffTitleLabel.stringValue = "Reflog \(entry.selector) · \(entry.shortHash) · \(entry.action)"
        stageFirstHunkBtn.isHidden = true
        currentRawWorkingDiff = ""
        Task { @MainActor [weak self] in
            let raw = await Task.detached(priority: .userInitiated) {
                GitService.commitFileDiff(repoRoot: root, fullHash: hash, relativePath: nil)
            }.value
            guard let self, self.inspectGeneration == gen else { return }
            self.diffTextView.textStorage?.setAttributedString(GitPanelController.colorizeDiff(raw, filePath: entry.shortHash))
            self.diffTextView.scrollToBeginningOfDocument(nil)
        }
    }

    private func loadBlameView(relativePath: String) {
        inspectGeneration += 1
        let gen = inspectGeneration
        let root = repoRoot
        diffTitleLabel.stringValue = L("逐行追溯 (Git Blame) · \(relativePath)", "Git Blame · \(relativePath)")
        stageFirstHunkBtn.isHidden = true
        currentRawWorkingDiff = ""
        Task { @MainActor [weak self] in
            let lines = await Task.detached(priority: .userInitiated) {
                GitService.fileBlame(repoRoot: root, relativePath: relativePath, maxLines: 500)
            }.value
            guard let self, self.inspectGeneration == gen else { return }
            if lines.isEmpty {
                self.diffTextView.string = L("（该文件尚未提交或无法获取 Blame 追溯信息）", "(File is uncommitted or Blame data is unavailable)")
                return
            }
            let text = lines.map { l in
                let authorPad = l.author.prefix(12).padding(toLength: 12, withPad: " ", startingAt: 0)
                let linePad = String(format: "%4d", l.lineNumber)
                return "\(l.shortHash)  \(l.dateString)  \(authorPad) │\(linePad)│ \(l.content)"
            }.joined(separator: "\n")
            self.diffTextView.string = text
            self.diffTextView.scrollToBeginningOfDocument(nil)
        }
    }
}

extension GitStudioWindowController: NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === filesTable.menu {
            let row = filesTable.clickedRow
            switch detailMode {
            case .workingTree:
                guard let f = snapshot?.changedFiles[safe: row] else { return }
                let stageTitle = f.staged ? L("移出暂存区 (Unstage)", "Unstage") : GitGlossary.describe(.stageAll, mode: terminologyMode).title
                let sItem = NSMenuItem(title: stageTitle, action: #selector(ctxToggleStageFile(_:)), keyEquivalent: "")
                sItem.target = self; sItem.representedObject = f
                menu.addItem(sItem)

                if f.badge == .conflict || conflictFiles.contains(f.relativePath) {
                    menu.addItem(.separator())
                    let ours = NSMenuItem(title: L("✅ 解决冲突：采用我方版本 (Ours)", "✅ Resolve Conflict: Use Ours"), action: #selector(ctxResolveOurs(_:)), keyEquivalent: "")
                    ours.target = self; ours.representedObject = f.relativePath
                    menu.addItem(ours)
                    let theirs = NSMenuItem(title: L("✅ 解决冲突：采用对方版本 (Theirs)", "✅ Resolve Conflict: Use Theirs"), action: #selector(ctxResolveTheirs(_:)), keyEquivalent: "")
                    theirs.target = self; theirs.representedObject = f.relativePath
                    menu.addItem(theirs)
                }

                menu.addItem(.separator())
                let blameItem = NSMenuItem(title: L("🔍 查看逐行追溯 (Git Blame)", "🔍 View Line Blame (Git Blame)"), action: #selector(ctxInspectFileBlame(_:)), keyEquivalent: "")
                blameItem.target = self; blameItem.representedObject = f.relativePath
                menu.addItem(blameItem)

                let discardDesc = GitGlossary.describe(.discard, mode: terminologyMode)
                let dItem = NSMenuItem(title: "⚠️ \(discardDesc.title)", action: #selector(ctxDiscardFile(_:)), keyEquivalent: "")
                dItem.target = self; dItem.representedObject = f
                if showHoverExplanations { dItem.toolTip = discardDesc.explanation }
                menu.addItem(dItem)

            case .reflog:
                guard let entry = reflogEntries[safe: row] else { return }
                let co = NSMenuItem(title: L("🕰️ 检出此历史快照 (\(entry.shortHash))", "🕰️ Checkout Snapshot (\(entry.shortHash))"), action: #selector(ctxReflogCheckout(_:)), keyEquivalent: "")
                co.target = self; co.representedObject = entry
                menu.addItem(co)
                let br = NSMenuItem(title: L("🌿 从此快照新建分支恢复…", "🌿 Recover as New Branch…"), action: #selector(ctxReflogCreateBranch(_:)), keyEquivalent: "")
                br.target = self; br.representedObject = entry
                menu.addItem(br)
                let rs = NSMenuItem(title: L("↩️ 软回退当前分支到此快照 (reset --soft)", "↩️ Soft Reset Current Branch Here (reset --soft)"), action: #selector(ctxReflogResetSoft(_:)), keyEquivalent: "")
                rs.target = self; rs.representedObject = entry
                menu.addItem(rs)
                menu.addItem(.separator())
                let cp = NSMenuItem(title: L("复制完整 Commit ID", "Copy Full Commit ID"), action: #selector(ctxReflogCopyHash(_:)), keyEquivalent: "")
                cp.target = self; cp.representedObject = entry
                menu.addItem(cp)

            case .commitHistory, .commandLog:
                guard let f = selectedCommitFiles[safe: row] else { return }
                let blameItem = NSMenuItem(title: L("🔍 查看逐行追溯 (Git Blame)", "🔍 View Line Blame (Git Blame)"), action: #selector(ctxInspectFileBlame(_:)), keyEquivalent: "")
                blameItem.target = self; blameItem.representedObject = f.relativePath
                menu.addItem(blameItem)
            }
            return
        }

        if menu === sidebarTable.menu {
            let row = sidebarTable.clickedRow
            guard sidebarItems.indices.contains(row), let sec = sidebarItems[row].section else { return }
            switch sec {
            case .localBranch(let b):
                let co = NSMenuItem(title: GitGlossary.describe(.checkout, mode: terminologyMode).title, action: #selector(ctxSidebarCheckout(_:)), keyEquivalent: "")
                co.target = self; co.representedObject = b
                menu.addItem(co)

                let ren = NSMenuItem(title: L("重命名分支 \(b)…", "Rename Branch \(b)…"), action: #selector(ctxSidebarRenameBranch(_:)), keyEquivalent: "")
                ren.target = self; ren.representedObject = b
                menu.addItem(ren)

                let pub = NSMenuItem(title: L("🚀 以「\(b)」为源发布公开快照…", "🚀 Publish Public Snapshot from \"\(b)\"…"), action: #selector(ctxSidebarPublishFromBranch(_:)), keyEquivalent: "")
                pub.target = self; pub.representedObject = b
                menu.addItem(pub)

                if b != snapshot?.currentBranch {
                    menu.addItem(.separator())
                    let mg = NSMenuItem(title: L("\(GitGlossary.describe(.merge, mode: terminologyMode).title) \(b) 到当前", "\(GitGlossary.describe(.merge, mode: terminologyMode).title) \(b) into HEAD"), action: #selector(ctxSidebarMerge(_:)), keyEquivalent: "")
                    mg.target = self; mg.representedObject = b
                    menu.addItem(mg)

                    let sq = NSMenuItem(title: L("压缩合并 \(b) 到当前 (--squash)", "Squash Merge \(b) into HEAD (--squash)"), action: #selector(ctxSidebarSquashMerge(_:)), keyEquivalent: "")
                    sq.target = self; sq.representedObject = b
                    menu.addItem(sq)

                    menu.addItem(.separator())
                    let del = NSMenuItem(title: L("删除分支 \(b)", "Delete Branch \(b)"), action: #selector(ctxSidebarDeleteBranch(_:)), keyEquivalent: "")
                    del.target = self; del.representedObject = b
                    menu.addItem(del)

                    let fdel = NSMenuItem(title: L("⚠️ 强制删除分支 \(b) (-D)", "⚠️ Force Delete Branch \(b) (-D)"), action: #selector(ctxSidebarForceDeleteBranch(_:)), keyEquivalent: "")
                    fdel.target = self; fdel.representedObject = b
                    menu.addItem(fdel)
                }

            case .remote(let r):
                let edit = NSMenuItem(title: L("修改远端地址…", "Edit Remote URL…"), action: #selector(ctxRemoteEditURL(_:)), keyEquivalent: "")
                edit.target = self; edit.representedObject = r
                menu.addItem(edit)
                let rem = NSMenuItem(title: L("⚠️ 移除远端「\(r.name)」", "⚠️ Remove Remote \"\(r.name)\""), action: #selector(ctxRemoteRemove(_:)), keyEquivalent: "")
                rem.target = self; rem.representedObject = r.name
                menu.addItem(rem)
                menu.addItem(.separator())
                let add = NSMenuItem(title: L("添加新远端仓库…", "Add New Remote…"), action: #selector(actionAddRemote), keyEquivalent: "")
                add.target = self
                menu.addItem(add)

            case .tag(let t):
                let pushTag = NSMenuItem(title: L("推送标签「\(t)」到远端", "Push Tag \"\(t)\" to Remote"), action: #selector(ctxPushTag(_:)), keyEquivalent: "")
                pushTag.target = self; pushTag.representedObject = t
                menu.addItem(pushTag)
                let delTag = NSMenuItem(title: L("删除本地标签「\(t)」", "Delete Local Tag \"\(t)\""), action: #selector(ctxDeleteTag(_:)), keyEquivalent: "")
                delTag.target = self; delTag.representedObject = t
                menu.addItem(delTag)

            case .stash(let st):
                let pop = NSMenuItem(title: GitGlossary.describe(.stashPop, mode: terminologyMode).title, action: #selector(ctxStashPop(_:)), keyEquivalent: "")
                pop.target = self; pop.representedObject = st.index
                menu.addItem(pop)
                let drop = NSMenuItem(title: L("删除此暂存记录", "Drop Stash"), action: #selector(ctxStashDrop(_:)), keyEquivalent: "")
                drop.target = self; drop.representedObject = st.index
                menu.addItem(drop)

            case .submodule:
                let upd = NSMenuItem(title: L("初始化并更新所有子模块", "Init & Update All Submodules"), action: #selector(actionUpdateSubmodules), keyEquivalent: "")
                upd.target = self
                menu.addItem(upd)

            case .worktree(let wt):
                let openWt = NSMenuItem(title: L("在工作台切换到此工作树", "Switch to This Worktree"), action: #selector(ctxSwitchWorktree(_:)), keyEquivalent: "")
                openWt.target = self; openWt.representedObject = wt.path
                menu.addItem(openWt)
                if !wt.isMain {
                    let rmWt = NSMenuItem(title: L("⚠️ 移除此工作树", "⚠️ Remove This Worktree"), action: #selector(ctxRemoveWorktree(_:)), keyEquivalent: "")
                    rmWt.target = self; rmWt.representedObject = wt.path
                    menu.addItem(rmWt)
                }

            default:
                break
            }
        }
    }

    @objc private func ctxToggleStageFile(_ sender: NSMenuItem) {
        guard let f = sender.representedObject as? GitChangedFile else { return }
        let root = repoRoot
        runGitTask(label: f.staged ? L("取消暂存", "Unstage") : L("加入暂存", "Stage")) {
            f.staged ? GitService.unstageFile(repoRoot: root, relativePath: f.relativePath)
                     : GitService.stageFile(repoRoot: root, relativePath: f.relativePath)
        }
    }

    @objc private func ctxResolveOurs(_ sender: NSMenuItem) {
        guard let rel = sender.representedObject as? String else { return }
        let root = repoRoot
        runGitTask(label: L("采用我方解决冲突", "Resolve Using Ours")) {
            GitService.resolveConflict(repoRoot: root, relativePath: rel, strategy: .ours)
        }
    }

    @objc private func ctxResolveTheirs(_ sender: NSMenuItem) {
        guard let rel = sender.representedObject as? String else { return }
        let root = repoRoot
        runGitTask(label: L("采用对方解决冲突", "Resolve Using Theirs")) {
            GitService.resolveConflict(repoRoot: root, relativePath: rel, strategy: .theirs)
        }
    }

    @objc private func ctxInspectFileBlame(_ sender: NSMenuItem) {
        guard let rel = sender.representedObject as? String else { return }
        currentInspectedFilePath = rel
        showingBlame = true
        blameToggleBtn.state = .on
        loadBlameView(relativePath: rel)
    }

    @objc private func ctxDiscardFile(_ sender: NSMenuItem) {
        guard let f = sender.representedObject as? GitChangedFile else { return }
        let desc = GitGlossary.describe(.discard, mode: terminologyMode)
        guard confirmAction(title: L("⚠️ 确认对 \(f.relativePath) 执行「\(desc.title)」？", "⚠️ Confirm \"\(desc.title)\" on \(f.relativePath)?"), info: desc.explanation, destructive: true) else { return }
        let root = repoRoot
        runGitTask(label: desc.title) {
            GitService.discardChanges(repoRoot: root, relativePath: f.relativePath, untracked: f.badge == .untracked)
        }
    }

    @objc private func ctxReflogCheckout(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? GitService.GitReflogEntry else { return }
        let root = repoRoot
        runGitTask(label: L("检出时光机快照 \(entry.shortHash)", "Checkout Reflog Snapshot \(entry.shortHash)")) { GitService.checkout(repoRoot: root, branch: entry.fullHash) }
    }

    @objc private func ctxReflogCreateBranch(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? GitService.GitReflogEntry else { return }
        guard let name = promptInput(
            title: L("从时光机快照 \(entry.shortHash) 恢复为新分支", "Recover New Branch from \(entry.shortHash)"),
            info: L("将以「\(entry.action)」为起点创建并切换到新分支，安全找回丢失提交。", "Create and switch to a new branch from \"\(entry.action)\" to safely recover lost commits."),
            placeholder: L("例如：recover/\(entry.shortHash)", "e.g., recover/\(entry.shortHash)")
        ) else { return }
        let root = repoRoot
        runGitTask(label: L("从时光机恢复分支 \(name)", "Recover Branch \(name)")) {
            GitService.createBranch(repoRoot: root, name: name, startPoint: entry.fullHash, checkout: true)
        }
    }

    @objc private func ctxReflogResetSoft(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? GitService.GitReflogEntry else { return }
        guard confirmAction(title: L("软回退当前分支到 \(entry.shortHash)？", "Soft reset current branch to \(entry.shortHash)?"), info: L("保留当前工作区文件改动，仅将分支指针移回该历史状态。", "Keep working tree changes and move only the branch pointer back to this commit.")) else { return }
        let root = repoRoot
        runGitTask(label: L("软回退到 \(entry.shortHash)", "Soft Reset to \(entry.shortHash)")) { GitService.reset(repoRoot: root, commitHash: entry.fullHash, hard: false) }
    }

    @objc private func ctxReflogCopyHash(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? GitService.GitReflogEntry else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.fullHash, forType: .string)
        statusFootLabel.stringValue = L("已复制 Commit ID：\(entry.shortHash)", "Copied Commit ID: \(entry.shortHash)")
    }

    @objc private func ctxSidebarCheckout(_ sender: NSMenuItem) {
        guard let b = sender.representedObject as? String else { return }
        let root = repoRoot
        runGitTask(label: L("切换分支 \(b)", "Checkout Branch \(b)")) { GitService.checkout(repoRoot: root, branch: b) }
    }

    @objc private func ctxSidebarRenameBranch(_ sender: NSMenuItem) {
        guard let oldName = sender.representedObject as? String else { return }
        guard let newName = promptInput(title: L("重命名分支「\(oldName)」", "Rename Branch \"\(oldName)\""), info: L("输入新的分支名称：", "Enter new branch name:"), placeholder: oldName, defaultValue: oldName) else { return }
        let root = repoRoot
        runGitTask(label: L("重命名分支 \(oldName) → \(newName)", "Rename Branch \(oldName) → \(newName)")) { GitService.renameBranch(repoRoot: root, oldName: oldName, newName: newName) }
    }

    @objc private func ctxSidebarPublishFromBranch(_ sender: NSMenuItem) {
        guard let b = sender.representedObject as? String else { return }
        showPublishSnapshotModal(defaultSourceBranch: b)
    }

    @objc private func ctxSidebarMerge(_ sender: NSMenuItem) {
        guard let b = sender.representedObject as? String else { return }
        let root = repoRoot
        runGitTask(label: L("合并 \(b)", "Merge \(b)")) { GitService.merge(repoRoot: root, sourceRef: b) }
    }

    @objc private func ctxSidebarSquashMerge(_ sender: NSMenuItem) {
        guard let b = sender.representedObject as? String else { return }
        let root = repoRoot
        runGitTask(label: L("压缩合并 \(b)", "Squash Merge \(b)")) { GitService.merge(repoRoot: root, sourceRef: b, squash: true) }
    }

    @objc private func ctxSidebarDeleteBranch(_ sender: NSMenuItem) {
        guard let b = sender.representedObject as? String else { return }
        guard confirmAction(title: L("确定删除本地分支「\(b)」？", "Delete local branch \"\(b)\"?"), info: L("若分支尚未合并，Git 会拒绝删除以保护代码。", "If unmerged, Git will refuse deletion to protect your work."), destructive: true) else { return }
        let root = repoRoot
        runGitTask(label: L("删除分支 \(b)", "Delete Branch \(b)")) { GitService.deleteBranch(repoRoot: root, name: b, force: false) }
    }

    @objc private func ctxSidebarForceDeleteBranch(_ sender: NSMenuItem) {
        guard let b = sender.representedObject as? String else { return }
        guard confirmAction(title: L("⚠️ 强制删除本地分支「\(b)」？", "⚠️ Force delete local branch \"\(b)\"?"), info: L("即使该分支有未合并提交也会强制删除（可事后通过 Reflog 时光机找回）。", "Force deletes even unmerged commits (still recoverable via Reflog Time Machine)."), destructive: true) else { return }
        let root = repoRoot
        runGitTask(label: L("强制删除分支 \(b)", "Force Delete Branch \(b)")) { GitService.deleteBranch(repoRoot: root, name: b, force: true) }
    }

    @objc private func ctxRemoteEditURL(_ sender: NSMenuItem) {
        guard let r = sender.representedObject as? GitService.GitRemoteInfo else { return }
        promptEditRemoteURL(r)
    }

    @objc private func ctxRemoteRemove(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        guard confirmAction(title: L("⚠️ 确认移除远端「\(name)」？", "⚠️ Remove remote \"\(name)\"?"), info: L("仅移除本地远端地址配置，不会删除远端服务器上的仓库。", "Removes only the local remote configuration; the remote repository is untouched."), destructive: true) else { return }
        let root = repoRoot
        runGitTask(label: L("移除远端 \(name)", "Remove Remote \(name)")) { GitService.removeRemote(repoRoot: root, name: name) }
    }

    @objc private func ctxPushTag(_ sender: NSMenuItem) {
        guard let t = sender.representedObject as? String else { return }
        let remoteName = remotes.first?.name ?? "origin"
        let root = repoRoot
        runGitTask(label: L("推送标签 \(t)", "Push Tag \(t)")) { GitService.pushTag(repoRoot: root, remote: remoteName, name: t) }
    }

    @objc private func ctxDeleteTag(_ sender: NSMenuItem) {
        guard let t = sender.representedObject as? String else { return }
        guard confirmAction(title: L("确定删除本地标签「\(t)」？", "Delete local tag \"\(t)\"?"), info: L("仅删除本地标签，不影响历史提交。", "Deletes only the local tag without affecting commits."), destructive: true) else { return }
        let root = repoRoot
        runGitTask(label: L("删除标签 \(t)", "Delete Tag \(t)")) { GitService.deleteTag(repoRoot: root, name: t) }
    }

    @objc private func ctxStashPop(_ sender: NSMenuItem) {
        guard let idx = sender.representedObject as? Int else { return }
        let root = repoRoot
        runGitTask(label: L("恢复暂存", "Apply Stash")) { GitService.stashPop(repoRoot: root, index: idx) }
    }

    @objc private func ctxStashDrop(_ sender: NSMenuItem) {
        guard let idx = sender.representedObject as? Int else { return }
        guard confirmAction(title: L("确定删除暂存项 stash@{\(idx)}？", "Drop stash@{\(idx)}?"), info: L("删除后无法恢复。", "This cannot be undone."), destructive: true) else { return }
        let root = repoRoot
        runGitTask(label: L("删除暂存", "Drop Stash")) { GitService.stashDrop(repoRoot: root, index: idx) }
    }

    @objc private func ctxSwitchWorktree(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? String else { return }
        updateRepoRoot(URL(fileURLWithPath: p, isDirectory: true))
    }

    @objc private func ctxRemoveWorktree(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? String else { return }
        guard confirmAction(title: L("⚠️ 确认移除附加工作树？", "⚠️ Remove linked worktree?"), info: p, destructive: true) else { return }
        let root = repoRoot
        runGitTask(label: L("移除工作树", "Remove Worktree")) { GitService.removeWorktree(repoRoot: root, path: p, force: false) }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
