import Foundation
import AppKit
import PrismCore

/// 专业 Git 可视化面板：内置真实可交互多轨 DAG 提交图谱、硬核专业版 / 直白新手版即时切换、三套术语风格与悬浮解释、一键展开全屏 Git Studio、1 秒静默自动刷新
@MainActor
public final class GitPanelController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static let commandLogTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var currentDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    private var snapshot: GitRepoSnapshot?
    private var graphRows: [GitGraphRow] = []
    private var activeTab: Int = 0 // 0: DAG 图谱, 1: 改动与 Diff, 2: 命令日志
    private var reloadGeneration: Int = 0
    private var isPanelVisible: Bool = false
    private var isRefreshingSnapshot: Bool = false
    private var autoRefreshTimer: Timer?
    private var lastSnapshotFingerprint: String = ""
    private var selectedDiffFilePath: String?
    private var selectedCommitHash: String?
    private var lastRenderedDiffText: String = ""

    private var visualStyle: GitVisualStyle = ThemeConfig.load().gitVisualStyle
    private var terminologyMode: GitTerminologyMode = ThemeConfig.load().gitTerminologyMode
    private var showHoverExplanations: Bool = ThemeConfig.load().gitShowHoverExplanations
    private var studioWC: GitStudioWindowController?
    private var studioCloseObserver: NSObjectProtocol?

    private let headerLabel = NSTextField(labelWithString: L("Git 可视化面板", "Git Visual Panel"))
    private let openStudioBtn = NSButton(title: L("⤢ 工作台", "⤢ Studio"), target: nil, action: nil)
    private let statusSummaryLabel = NSTextField(labelWithString: L("正在检测仓库状态…", "Checking repository status…"))
    private let branchPopup = NSPopUpButton()
    private let refreshBtn = NSButton(title: L("刷新", "Refresh"), target: nil, action: nil)
    private let pullBtn = NSButton(title: "Pull", target: nil, action: nil)
    private let pushBtn = NSButton(title: "Push", target: nil, action: nil)
    private let initRepoBtn = NSButton(title: L("初始化 Git 仓库 (git init)", "Initialize Git Repository (git init)"), target: nil, action: nil)

    private let styleSegment = NSSegmentedControl(labels: [L("硬核专业", "Pro"), L("直白新手", "Beginner")], trackingMode: .selectOne, target: nil, action: nil)
    private let termPopup = NSPopUpButton()

    private let detailSegment = NSSegmentedControl(labels: [L("提交图谱", "Commit Graph"), L("工作区改动", "Changes"), L("命令日志", "Command Log")], trackingMode: .selectOne, target: nil, action: nil)
    private let changesTable = NSTableView()
    private let changesScroll = NSScrollView()
    private let graphScroll = NSScrollView()
    private let graphCanvas = GitGraphCanvasView()
    private let diffScroll = NSScrollView()
    private let diffTextView = NSTextView()
    private let commitField = NSTextField()
    private let commitBtn = NSButton(title: L("一键提交 (Commit)", "Commit"), target: nil, action: nil)

    public var onGitMutated: (() -> Void)?

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 350, height: 660))
        root.wantsLayer = true

        headerLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        headerLabel.lineBreakMode = .byTruncatingTail
        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(headerLabel)

        openStudioBtn.bezelStyle = .rounded
        openStudioBtn.controlSize = .small
        openStudioBtn.font = .systemFont(ofSize: 11, weight: .medium)
        openStudioBtn.target = self
        openStudioBtn.action = #selector(openFullStudioWindow)
        openStudioBtn.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(openStudioBtn)

        statusSummaryLabel.font = .systemFont(ofSize: 11)
        statusSummaryLabel.textColor = .secondaryLabelColor
        statusSummaryLabel.lineBreakMode = .byTruncatingTail
        statusSummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusSummaryLabel)

        let bar = NSStackView(views: [branchPopup, refreshBtn, pullBtn, pushBtn])
        bar.orientation = .horizontal
        bar.spacing = 4
        bar.translatesAutoresizingMaskIntoConstraints = false
        branchPopup.controlSize = .small
        refreshBtn.controlSize = .small
        pullBtn.controlSize = .small
        pushBtn.controlSize = .small
        branchPopup.target = self; branchPopup.action = #selector(branchChanged)
        refreshBtn.target = self; refreshBtn.action = #selector(manualReloadGit)
        pullBtn.target = self; pullBtn.action = #selector(runPull)
        pushBtn.target = self; pushBtn.action = #selector(runPush)
        root.addSubview(bar)

        styleSegment.controlSize = .small
        styleSegment.target = self
        styleSegment.action = #selector(styleSegmentChanged)

        termPopup.controlSize = .small
        termPopup.removeAllItems()
        for m in GitTerminologyMode.allCases {
            termPopup.addItem(withTitle: m.shortLabel)
        }
        termPopup.target = self
        termPopup.action = #selector(termPopupChanged)

        let modeBar = NSStackView(views: [styleSegment, termPopup])
        modeBar.orientation = .horizontal
        modeBar.spacing = 6
        modeBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(modeBar)

        initRepoBtn.bezelStyle = .rounded
        initRepoBtn.target = self
        initRepoBtn.action = #selector(runInitRepo)
        initRepoBtn.isHidden = true
        initRepoBtn.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(initRepoBtn)

        detailSegment.selectedSegment = 0
        detailSegment.segmentStyle = .rounded
        detailSegment.controlSize = .small
        detailSegment.target = self
        detailSegment.action = #selector(detailSegmentChanged)
        detailSegment.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(detailSegment)

        // 交互式 DAG 图谱画布
        graphCanvas.isCompactWidth = true
        graphCanvas.onSelectCommit = { [weak self] commit in
            self?.handleSelectGraphCommit(commit)
        }
        graphCanvas.onNodeAction = { [weak self] action in
            self?.handleGraphNodeAction(action)
        }
        graphCanvas.onDragDropCommits = { [weak self] src, dst in
            self?.handleGraphDragDrop(source: src, target: dst)
        }

        graphScroll.translatesAutoresizingMaskIntoConstraints = false
        graphScroll.documentView = graphCanvas
        graphScroll.hasVerticalScroller = true
        graphScroll.hasHorizontalScroller = false
        graphScroll.borderType = .bezelBorder
        graphScroll.contentView.postsFrameChangedNotifications = true
        root.addSubview(graphScroll)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("change"))
        col.title = L("工作区改动文件", "Changed Files")
        col.width = 300
        col.resizingMask = .autoresizingMask
        changesTable.addTableColumn(col)
        changesTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        changesTable.dataSource = self
        changesTable.delegate = self
        changesTable.rowHeight = 22

        changesScroll.translatesAutoresizingMaskIntoConstraints = false
        changesScroll.documentView = changesTable
        changesScroll.hasVerticalScroller = true
        changesScroll.borderType = .bezelBorder
        changesScroll.isHidden = true
        root.addSubview(changesScroll)

        diffTextView.frame = NSRect(x: 0, y: 0, width: 320, height: 220)
        diffTextView.minSize = NSSize(width: 0, height: 110)
        diffTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        diffTextView.isVerticallyResizable = true
        diffTextView.isHorizontallyResizable = false
        diffTextView.autoresizingMask = [.width]
        diffTextView.textContainer?.containerSize = NSSize(width: 300, height: CGFloat.greatestFiniteMagnitude)
        diffTextView.textContainer?.widthTracksTextView = true
        diffTextView.textContainer?.lineFragmentPadding = 6
        diffTextView.textContainerInset = NSSize(width: 8, height: 8)
        diffTextView.isEditable = false
        diffTextView.isSelectable = true
        diffTextView.drawsBackground = true
        diffTextView.backgroundColor = .textBackgroundColor
        diffTextView.textColor = .labelColor
        diffTextView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)

        diffScroll.translatesAutoresizingMaskIntoConstraints = false
        diffScroll.documentView = diffTextView
        diffScroll.hasVerticalScroller = true
        diffScroll.hasHorizontalScroller = false
        diffScroll.autohidesScrollers = true
        diffScroll.borderType = .bezelBorder
        diffScroll.contentView.postsFrameChangedNotifications = true
        root.addSubview(diffScroll)

        commitField.translatesAutoresizingMaskIntoConstraints = false
        commitField.placeholderString = L("输入提交说明（例如：feat: 更新配置）…", "Enter commit message (e.g. feat: update config)…")
        root.addSubview(commitField)

        commitBtn.translatesAutoresizingMaskIntoConstraints = false
        commitBtn.bezelStyle = .rounded
        commitBtn.target = self
        commitBtn.action = #selector(runCommit)
        root.addSubview(commitBtn)

        let minWidth = root.widthAnchor.constraint(greaterThanOrEqualToConstant: 290)
        minWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            minWidth,

            headerLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            headerLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            headerLabel.trailingAnchor.constraint(lessThanOrEqualTo: openStudioBtn.leadingAnchor, constant: -6),

            openStudioBtn.centerYAnchor.constraint(equalTo: headerLabel.centerYAnchor),
            openStudioBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            statusSummaryLabel.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 3),
            statusSummaryLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            statusSummaryLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            bar.topAnchor.constraint(equalTo: statusSummaryLabel.bottomAnchor, constant: 6),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            modeBar.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 6),
            modeBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            modeBar.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -10),

            initRepoBtn.topAnchor.constraint(equalTo: modeBar.bottomAnchor, constant: 6),
            initRepoBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            initRepoBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            detailSegment.topAnchor.constraint(equalTo: initRepoBtn.bottomAnchor, constant: 6),
            detailSegment.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            detailSegment.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            graphScroll.topAnchor.constraint(equalTo: detailSegment.bottomAnchor, constant: 6),
            graphScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            graphScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            graphScroll.heightAnchor.constraint(equalToConstant: 230),

            changesScroll.topAnchor.constraint(equalTo: detailSegment.bottomAnchor, constant: 6),
            changesScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            changesScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            changesScroll.heightAnchor.constraint(equalToConstant: 230),

            diffScroll.topAnchor.constraint(equalTo: graphScroll.bottomAnchor, constant: 6),
            diffScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            diffScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            diffScroll.bottomAnchor.constraint(equalTo: commitField.topAnchor, constant: -8),

            commitField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            commitField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            commitField.bottomAnchor.constraint(equalTo: commitBtn.topAnchor, constant: -6),

            commitBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            commitBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            commitBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCommandLogUpdated),
            name: GitCommandLogger.didUpdateNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDiffScrollFrameChanged),
            name: NSView.frameDidChangeNotification,
            object: diffScroll.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGraphScrollFrameChanged),
            name: NSView.frameDidChangeNotification,
            object: graphScroll.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalVisualConfigChanged),
            name: GitStudioWindowController.visualConfigChangedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )

        self.view = root
        applyVisualPreferences(broadcast: false)
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        syncDiffTextViewWidth()
        graphCanvas.syncWidthToScrollView()
    }

    public override func viewDidDisappear() {
        super.viewDidDisappear()
        stopAutoRefresh()
    }

    deinit {
        autoRefreshTimer?.invalidate()
        autoRefreshTimer = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleExternalVisualConfigChanged() {
        let cfg = ThemeConfig.load()
        visualStyle = cfg.gitVisualStyle
        terminologyMode = cfg.gitTerminologyMode
        showHoverExplanations = cfg.gitShowHoverExplanations
        applyVisualPreferences(broadcast: false)
    }

    @objc private func handleLanguageChanged() {
        openStudioBtn.title = L("展开完整工作台 ↗", "Open Full Studio ↗")
        refreshBtn.title = L("刷新", "Refresh")
        initRepoBtn.title = L("初始化 Git 仓库", "Initialize Git Repo")
        styleSegment.setLabel(L("节点图谱", "Graph"), forSegment: 0)
        styleSegment.setLabel(L("简洁列表", "Simple"), forSegment: 1)
        applyVisualPreferences(broadcast: false)
        reloadGit(force: true)
    }

    private func applyVisualPreferences(broadcast: Bool) {
        styleSegment.selectedSegment = (visualStyle == .proGraph) ? 0 : 1
        if let idx = GitTerminologyMode.allCases.firstIndex(of: terminologyMode) {
            termPopup.selectItem(at: idx)
        }

        let pullDesc = GitGlossary.describe(.pull, mode: terminologyMode)
        let pushDesc = GitGlossary.describe(.push, mode: terminologyMode)
        let commitDesc = GitGlossary.describe(.commit, mode: terminologyMode)

        pullBtn.title = pullDesc.title
        pushBtn.title = pushDesc.title
        commitBtn.title = commitDesc.title
        openStudioBtn.toolTip = showHoverExplanations
            ? L("打开宽屏独立 Git 可视化工作台（左侧分支/标签/暂存箱 + 中央全量多轨图谱 + 底部文件差异检视）", "Open full-screen Git Studio (branches, tags, stashes, multi-lane graph & diff)")
            : nil
        pullBtn.toolTip = showHoverExplanations ? pullDesc.explanation : nil
        pushBtn.toolTip = showHoverExplanations ? pushDesc.explanation : nil
        commitBtn.toolTip = showHoverExplanations ? commitDesc.explanation : nil
        refreshBtn.toolTip = showHoverExplanations ? L("立即刷新（面板打开时每 1 秒静默自动刷新）", "Refresh now (auto-refreshes silently every 1s while open)") : nil

        detailSegment.setLabel(terminologyMode == .saveLoadMetaphor ? L("存档图谱", "Save Graph") : L("提交图谱", "Commit Graph"), forSegment: 0)
        detailSegment.setLabel(terminologyMode == .saveLoadMetaphor ? L("待存改动", "Pending Changes") : L("工作区改动", "Changes"), forSegment: 1)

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
            NotificationCenter.default.post(name: GitStudioWindowController.visualConfigChangedNotification, object: nil)
        }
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

    @objc public func openFullStudioWindow() {
        let root = snapshot?.repoRoot ?? currentDirectory
        if let existing = studioWC {
            existing.updateRepoRoot(root)
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let wc = GitStudioWindowController(repoRoot: root)
        wc.onGitMutated = { [weak self] in
            self?.reloadGit(force: true)
            self?.onGitMutated?()
        }
        if let prev = studioCloseObserver {
            NotificationCenter.default.removeObserver(prev)
            studioCloseObserver = nil
        }
        if let win = wc.window {
            studioCloseObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self, weak wc] _ in
                Task { @MainActor [weak self, weak wc] in
                    guard let self else { return }
                    if let token = self.studioCloseObserver {
                        NotificationCenter.default.removeObserver(token)
                        self.studioCloseObserver = nil
                    }
                    guard let wc, self.studioWC === wc else { return }
                    self.studioWC = nil
                }
            }
        }
        studioWC = wc
        wc.window?.center()
        wc.showWindow(nil)
    }

    /// 控制 Git 面板可见性：打开时启动 1 秒静默自动刷新，收起或关窗时立即停止释放定时开销
    public func setPanelVisible(_ visible: Bool) {
        isPanelVisible = visible
        if visible {
            startAutoRefresh()
            reloadGit(force: true)
            syncDiffTextViewWidth()
            graphCanvas.syncWidthToScrollView()
        } else {
            stopAutoRefresh()
        }
    }

    private func startAutoRefresh() {
        guard autoRefreshTimer == nil else { return }
        autoRefreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isPanelVisible,
                      NSApp.isActive,
                      let win = self.view.window,
                      win.isVisible,
                      !win.isMiniaturized else { return }
                self.reloadGit(force: false)
            }
        }
    }

    private func stopAutoRefresh() {
        autoRefreshTimer?.invalidate()
        autoRefreshTimer = nil
    }

    @objc private func handleDiffScrollFrameChanged() {
        syncDiffTextViewWidth()
    }

    @objc private func handleGraphScrollFrameChanged() {
        graphCanvas.syncWidthToScrollView()
    }

    private func syncDiffTextViewWidth() {
        let clipWidth = max(180, diffScroll.contentSize.width)
        let insetH = diffTextView.textContainerInset.width * 2
        let targetContainerW = max(140, clipWidth - insetH)
        if abs(diffTextView.frame.width - clipWidth) > 0.5 {
            var frame = diffTextView.frame
            frame.size.width = clipWidth
            diffTextView.frame = frame
        }
        if let tc = diffTextView.textContainer, abs(tc.containerSize.width - targetContainerW) > 0.5 {
            tc.containerSize = NSSize(width: targetContainerW, height: CGFloat.greatestFiniteMagnitude)
            diffTextView.layoutManager?.ensureLayout(for: tc)
        }
    }

    public func updateDirectory(_ url: URL) {
        let changed = currentDirectory.standardizedFileURL != url.standardizedFileURL
        currentDirectory = url
        if changed {
            lastSnapshotFingerprint = ""
            selectedDiffFilePath = nil
            selectedCommitHash = nil
            lastRenderedDiffText = ""
        }
        reloadGit(force: changed)
    }

    @objc private func detailSegmentChanged() {
        activeTab = detailSegment.selectedSegment
        graphScroll.isHidden = (activeTab != 0)
        changesScroll.isHidden = (activeTab != 1)

        if activeTab == 2 {
            renderCommandLog()
        } else if activeTab == 1 {
            if let selectedPath = selectedDiffFilePath,
               let snap = snapshot,
               snap.changedFiles.contains(where: { $0.relativePath == selectedPath }) {
                loadDiff(repoRoot: snap.repoRoot, relativePath: selectedPath, forceRender: true)
            } else {
                renderDefaultDiffOrCommits()
            }
        } else {
            graphCanvas.syncWidthToScrollView()
            if let hash = selectedCommitHash, let row = graphRows.first(where: { $0.commit.fullHash == hash }) {
                handleSelectGraphCommit(row.commit)
            } else {
                renderDefaultDiffOrCommits()
            }
        }
    }

    @objc private func handleCommandLogUpdated() {
        if activeTab == 2 {
            renderCommandLog()
        }
    }

    private func handleSelectGraphCommit(_ commit: GitGraphCommit) {
        selectedCommitHash = commit.fullHash
        guard let root = snapshot?.repoRoot else { return }
        let hash = commit.fullHash
        Task { @MainActor [weak self] in
            let diffStr = await Task.detached(priority: .userInitiated) {
                GitService.commitFileDiff(repoRoot: root, fullHash: hash, relativePath: nil)
            }.value
            guard let self, self.selectedCommitHash == hash, self.activeTab == 0 else { return }
            self.setDiffAttributedText(Self.colorizeDiff(diffStr, filePath: "\(commit.shortHash) · \(commit.message)"))
        }
    }

    private func handleGraphNodeAction(_ action: GitNodeAction) {
        guard let root = snapshot?.repoRoot else { return }
        switch action {
        case .copyHash(let c):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(c.fullHash, forType: .string)
            statusSummaryLabel.stringValue = L("已复制完整 Commit ID：\(c.shortHash)", "Copied full Commit ID: \(c.shortHash)")
        case .checkout(let c):
            let target = c.primaryBranchName ?? c.fullHash
            executeQuickGit(label: GitGlossary.describe(.checkout, mode: terminologyMode).title) {
                GitService.checkout(repoRoot: root, branch: target)
            }
        case .createBranch(let c):
            let alert = NSAlert()
            alert.messageText = GitGlossary.describe(.createBranch, mode: terminologyMode).title
            alert.informativeText = GitGlossary.describe(.createBranch, mode: terminologyMode).explanation
            let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            tf.placeholderString = L("输入新分支名称…", "Enter new branch name…")
            alert.accessoryView = tf
            alert.addButton(withTitle: L("创建并切换", "Create & Checkout"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let name = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            executeQuickGit(label: L("新建分支 \(name)", "Create Branch \(name)")) {
                GitService.createBranch(repoRoot: root, name: name, startPoint: c.fullHash, checkout: true)
            }
        case .mergeIntoCurrent(let c):
            let target = c.primaryBranchName ?? c.fullHash
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("确认将「\(target)」合并到当前分支？", "Merge \"\(target)\" into current branch?")
            alert.addButton(withTitle: L("合并", "Merge"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            executeQuickGit(label: L("合并 \(target)", "Merge \(target)")) { GitService.merge(repoRoot: root, sourceRef: target) }
        case .rebaseOnto(let c):
            let target = c.primaryBranchName ?? c.fullHash
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("确认将当前分支变基到「\(target)」？", "Rebase current branch onto \"\(target)\"?")
            alert.informativeText = L("变基会重写当前分支的提交历史。", "Rebase rewrites commit history on the current branch.")
            alert.addButton(withTitle: L("变基", "Rebase"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            executeQuickGit(label: L("变基到 \(target)", "Rebase onto \(target)")) { GitService.rebase(repoRoot: root, ontoRef: target) }
        case .cherryPick(let c):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("确认摘取提交 \(c.shortHash) 到当前分支？", "Cherry-pick commit \(c.shortHash) onto current branch?")
            alert.addButton(withTitle: L("摘取", "Cherry-pick"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            executeQuickGit(label: L("摘取 \(c.shortHash)", "Cherry-pick \(c.shortHash)")) { GitService.cherryPick(repoRoot: root, commitHash: c.fullHash) }
        case .revert(let c):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("确认生成反转提交以撤销 \(c.shortHash)？", "Revert commit \(c.shortHash)?")
            alert.addButton(withTitle: L("撤销", "Revert"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            executeQuickGit(label: L("撤销 \(c.shortHash)", "Revert \(c.shortHash)")) { GitService.revertCommit(repoRoot: root, commitHash: c.fullHash) }
        case .resetSoft(let c):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("确认软回退当前分支到 \(c.shortHash)？", "Soft reset current branch to \(c.shortHash)?")
            alert.informativeText = L("保留工作区改动，仅移动分支指针。", "Keeps working tree changes and moves only the branch pointer.")
            alert.addButton(withTitle: L("软回退", "Soft Reset"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            executeQuickGit(label: L("软回退到 \(c.shortHash)", "Soft Reset to \(c.shortHash)")) { GitService.reset(repoRoot: root, commitHash: c.fullHash, hard: false) }
        case .resetHard(let c):
            let desc = GitGlossary.describe(.resetHard, mode: terminologyMode)
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "⚠️ \(desc.title) → \(c.shortHash)？"
            alert.informativeText = desc.explanation
            alert.addButton(withTitle: L("确认强制回退", "Confirm Hard Reset"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            executeQuickGit(label: desc.title) { GitService.reset(repoRoot: root, commitHash: c.fullHash, hard: true) }
        case .createTag(let c):
            let alert = NSAlert()
            alert.messageText = GitGlossary.describe(.createTag, mode: terminologyMode).title
            let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
            tf.placeholderString = L("例如：v1.0.0", "e.g., v1.0.0")
            alert.accessoryView = tf
            alert.addButton(withTitle: L("创建标签", "Create Tag"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let tag = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { return }
            executeQuickGit(label: L("打标签 \(tag)", "Tag \(tag)")) { GitService.createTag(repoRoot: root, name: tag, commitHash: c.fullHash) }
        }
    }

    private func handleGraphDragDrop(source: GitGraphCommit, target: GitGraphCommit) {
        let mode = terminologyMode
        let mergeDesc = GitGlossary.describe(.merge, mode: mode)
        let pickDesc = GitGlossary.describe(.cherryPick, mode: mode)
        let rebaseDesc = GitGlossary.describe(.rebase, mode: mode)

        let alert = NSAlert()
        alert.messageText = L("拖拽节点交互：\(source.shortHash) → \(target.shortHash)", "Drag Commit Action: \(source.shortHash) → \(target.shortHash)")
        alert.informativeText = L("请选择对节点「\(source.message)」执行的操作：", "Choose an action for commit \"\(source.message)\":")
        alert.addButton(withTitle: mergeDesc.title)
        alert.addButton(withTitle: pickDesc.title)
        alert.addButton(withTitle: rebaseDesc.title)
        alert.addButton(withTitle: L("取消", "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: handleGraphNodeAction(.mergeIntoCurrent(source))
        case .alertSecondButtonReturn: handleGraphNodeAction(.cherryPick(source))
        case .alertThirdButtonReturn: handleGraphNodeAction(.rebaseOnto(target))
        default: break
        }
    }

    private func executeQuickGit(label: String, work: @escaping @Sendable () -> CommandResult) {
        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated, operation: work).value
            guard let self else { return }
            if !res.succeeded {
                let alert = NSAlert()
                alert.messageText = L("\(label)失败", "\(label) Failed")
                alert.informativeText = res.stderr.isEmpty ? res.stdout : res.stderr
                alert.runModal()
            }
            self.reloadGit(force: true)
            self.onGitMutated?()
        }
    }

    private func setDiffAttributedText(_ attr: NSAttributedString, preserveScroll: Bool = false) {
        let savedOrigin = preserveScroll ? diffScroll.contentView.bounds.origin : .zero
        diffTextView.textStorage?.setAttributedString(attr)
        syncDiffTextViewWidth()
        if preserveScroll {
            diffScroll.contentView.scroll(to: savedOrigin)
            diffScroll.reflectScrolledClipView(diffScroll.contentView)
        } else {
            diffTextView.scrollToBeginningOfDocument(nil)
        }
    }

    private func renderCommandLog() {
        let entries = GitCommandLogger.shared.recentEntries()
        if entries.isEmpty {
            let empty = Self.makeInfoMessage(
                badge: L("命令日志", "Command Log"),
                badgeColor: .secondaryLabelColor,
                body: L("暂无 Git 命令执行记录。\n\n执行 init / commit / checkout / merge / pull / push 后，完整命令与输出将实时记录在此。", "No Git commands recorded yet.\n\nCommands and output from init / commit / checkout / merge / pull / push will appear here.")
            )
            setDiffAttributedText(empty)
            return
        }
        let fmt = Self.commandLogTimeFormatter
        let out = NSMutableAttributedString()
        let timePara = NSMutableParagraphStyle()
        timePara.lineSpacing = 2.5
        timePara.lineBreakMode = .byWordWrapping
        timePara.paragraphSpacingBefore = 6

        let bodyPara = NSMutableParagraphStyle()
        bodyPara.lineSpacing = 2
        bodyPara.lineBreakMode = .byCharWrapping
        bodyPara.headIndent = 10
        bodyPara.firstLineHeadIndent = 10
        bodyPara.paragraphSpacing = 6

        for (idx, entry) in entries.enumerated() {
            if idx > 0 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 4)]))
            }
            let statusIcon = entry.succeeded ? "● " : "✕ "
            let statusColor: NSColor = entry.succeeded ? .systemGreen : .systemRed
            out.append(NSAttributedString(string: statusIcon, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                .foregroundColor: statusColor,
                .paragraphStyle: timePara
            ]))
            out.append(NSAttributedString(string: "[\(fmt.string(from: entry.timestamp))] ", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
                .foregroundColor: NSColor.tertiaryLabelColor,
                .paragraphStyle: timePara
            ]))
            out.append(NSAttributedString(string: entry.command + "\n", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: timePara
            ]))
            let trimmedOut = entry.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedOut.isEmpty {
                out.append(NSAttributedString(string: trimmedOut + "\n", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: bodyPara
                ]))
            }
        }
        setDiffAttributedText(out)
    }

    private func renderDefaultDiffOrCommits(preserveScroll: Bool = false) {
        if let snap = snapshot {
            let attr = Self.formatSnapshotHistory(snap)
            setDiffAttributedText(attr, preserveScroll: preserveScroll)
        } else {
            let attr = Self.makeInfoMessage(
                badge: L("未初始化 Git 仓库", "Not a Git Repository"),
                badgeColor: .systemOrange,
                body: L("当前目录：\n\(currentDirectory.path)\n\n点击上方「初始化 Git 仓库 (git init)」可立即创建仓库，并按设置自动生成标准 .gitignore。", "Current folder:\n\(currentDirectory.path)\n\nClick \"Initialize Git Repository (git init)\" above to create one.")
            )
            setDiffAttributedText(attr, preserveScroll: preserveScroll)
        }
    }

    @objc private func manualReloadGit() {
        reloadGit(force: true)
    }

    @objc public func reloadGit() {
        reloadGit(force: true)
    }

    public func reloadGit(force: Bool) {
        if !force && isRefreshingSnapshot { return }
        let dir = currentDirectory
        isRefreshingSnapshot = true
        reloadGeneration += 1
        let gen = reloadGeneration
        if force && snapshot == nil {
            statusSummaryLabel.stringValue = L("目录：\(dir.path)", "Folder: \(dir.path)")
        }
        Task { @MainActor [weak self] in
            let (snap, rows) = await Task.detached(priority: force ? .userInitiated : .utility) {
                let s = GitService.snapshot(for: dir)
                let g = s.map { GitService.graphRows(repoRoot: $0.repoRoot, limit: 80, allBranches: true) } ?? []
                return (s, g)
            }.value
            guard let self else { return }
            self.isRefreshingSnapshot = false
            guard self.reloadGeneration == gen else { return }

            let fp = Self.fingerprint(for: snap, dir: dir) + "|G:\(rows.count):\(rows.first?.commit.shortHash ?? "")"
            let changed = force || fp != self.lastSnapshotFingerprint
            self.snapshot = snap

            if changed {
                self.lastSnapshotFingerprint = fp
                self.graphRows = rows
                self.graphCanvas.rows = rows
                self.graphCanvas.syncWidthToScrollView()

                if let snap {
                    let stagedCount = snap.changedFiles.filter(\.staged).count
                    let unstagedCount = snap.changedFiles.count - stagedCount
                    self.headerLabel.stringValue = "Git — \(snap.repoRoot.lastPathComponent)"
                    self.statusSummaryLabel.stringValue = L("⎇ \(snap.currentBranch) · 已暂存 \(stagedCount) · 未暂存 \(unstagedCount) · \(rows.count) 节点", "⎇ \(snap.currentBranch) · Staged \(stagedCount) · Unstaged \(unstagedCount) · \(rows.count) commits")
                    let existingTitles = self.branchPopup.itemTitles
                    if existingTitles != snap.branches {
                        self.branchPopup.removeAllItems()
                        self.branchPopup.addItems(withTitles: snap.branches)
                    }
                    self.branchPopup.selectItem(withTitle: snap.currentBranch)
                    self.branchPopup.isEnabled = true
                    self.pullBtn.isEnabled = true
                    self.pushBtn.isEnabled = true
                    self.openStudioBtn.isEnabled = true
                    self.initRepoBtn.isHidden = true
                    self.commitBtn.isEnabled = !snap.changedFiles.isEmpty
                } else {
                    self.headerLabel.stringValue = L("Git 可视化面板（未初始化）", "Git Panel (Not Initialized)")
                    self.statusSummaryLabel.stringValue = L("路径：\(dir.path)", "Path: \(dir.path)")
                    self.branchPopup.removeAllItems()
                    self.branchPopup.addItem(withTitle: L("无仓库", "No Repo"))
                    self.branchPopup.isEnabled = false
                    self.pullBtn.isEnabled = false
                    self.pushBtn.isEnabled = false
                    self.openStudioBtn.isEnabled = false
                    self.initRepoBtn.isHidden = false
                    self.commitBtn.isEnabled = false
                }

                let prevSelectedPath = self.selectedDiffFilePath
                self.changesTable.reloadData()
                if let prevPath = prevSelectedPath,
                   let snap,
                   let idx = snap.changedFiles.firstIndex(where: { $0.relativePath == prevPath }) {
                    self.changesTable.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
                } else {
                    self.selectedDiffFilePath = nil
                }

                if self.activeTab == 2 {
                    self.renderCommandLog()
                } else if self.activeTab == 1, let selPath = self.selectedDiffFilePath, let snap {
                    self.loadDiff(repoRoot: snap.repoRoot, relativePath: selPath, forceRender: force)
                } else if self.activeTab == 0, let hash = self.selectedCommitHash, let row = rows.first(where: { $0.commit.fullHash == hash }) {
                    self.handleSelectGraphCommit(row.commit)
                } else {
                    self.renderDefaultDiffOrCommits(preserveScroll: !force)
                }
            } else if self.activeTab == 1, let selPath = self.selectedDiffFilePath, let snap {
                self.loadDiff(repoRoot: snap.repoRoot, relativePath: selPath, forceRender: false)
            }
        }
    }

    private var diffLoadGeneration: Int = 0

    private func loadDiff(repoRoot: URL, relativePath: String, forceRender: Bool) {
        diffLoadGeneration += 1
        let gen = diffLoadGeneration
        Task { @MainActor [weak self] in
            let rawDiff = await Task.detached(priority: .utility) {
                GitService.diff(repoRoot: repoRoot, relativePath: relativePath)
            }.value
            guard let self, self.diffLoadGeneration == gen, self.activeTab == 1, self.selectedDiffFilePath == relativePath else { return }
            if !forceRender && rawDiff == self.lastRenderedDiffText { return }
            self.lastRenderedDiffText = rawDiff
            let attr = Self.colorizeDiff(rawDiff, filePath: relativePath)
            self.setDiffAttributedText(attr, preserveScroll: !forceRender)
        }
    }

    private static func fingerprint(for snap: GitRepoSnapshot?, dir: URL) -> String {
        guard let snap else { return "NONE|\(dir.path)" }
        let filesKey = snap.changedFiles.map { "\($0.relativePath):\($0.badge.displayLabel):\($0.staged ? 1 : 0)" }.joined(separator: ";")
        let commitsKey = snap.recentCommits.prefix(5).map { "\($0.hash)|\($0.message)|\($0.relativeDate)" }.joined(separator: ";")
        return "\(snap.repoRoot.path)|\(snap.currentBranch)|\(snap.branches.joined(separator: ","))|\(filesKey)|\(commitsKey)"
    }

    @objc private func runInitRepo() {
        let dir = currentDirectory
        let createIgnore = ThemeConfig.load().gitAutoCreateGitignore
        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitService.initRepo(at: dir, createGitignore: createIgnore)
            }.value
            guard let self else { return }
            if !res.succeeded {
                let alert = NSAlert()
                alert.messageText = L("初始化仓库失败", "Failed to Initialize Repository")
                alert.informativeText = res.stderr
                alert.runModal()
            }
            self.reloadGit(force: true)
            self.onGitMutated?()
        }
    }

    @objc private func branchChanged() {
        guard let root = snapshot?.repoRoot, let branch = branchPopup.selectedItem?.title else { return }
        executeQuickGit(label: L("切换分支 \(branch)", "Checkout \(branch)")) {
            GitService.checkout(repoRoot: root, branch: branch)
        }
    }

    @objc private func runPull() {
        guard let root = snapshot?.repoRoot else { return }
        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitService.pull(repoRoot: root)
            }.value
            let msg = res.succeeded ? (res.stdout.isEmpty ? L("Pull 完成 ✓", "Pull Complete ✓") : res.stdout) : res.stderr
            self?.setDiffAttributedText(Self.makeInfoMessage(
                badge: res.succeeded ? L("拉取成功", "Pull Succeeded") : L("拉取失败", "Pull Failed"),
                badgeColor: res.succeeded ? .systemGreen : .systemRed,
                body: msg
            ))
            self?.reloadGit(force: true)
            self?.onGitMutated?()
        }
    }

    @objc private func runPush() {
        guard let root = snapshot?.repoRoot else { return }
        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitService.push(repoRoot: root)
            }.value
            let msg = res.succeeded ? L("推送成功 ✓\n\(res.stdout)\(res.stderr)", "Push Succeeded ✓\n\(res.stdout)\(res.stderr)") : res.stderr
            self?.setDiffAttributedText(Self.makeInfoMessage(
                badge: res.succeeded ? L("推送成功", "Push Succeeded") : L("推送失败", "Push Failed"),
                badgeColor: res.succeeded ? .systemGreen : .systemRed,
                body: msg
            ))
            self?.reloadGit(force: true)
        }
    }

    @objc private func runCommit() {
        guard let root = snapshot?.repoRoot else { return }
        let msg = commitField.stringValue
        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitService.commit(repoRoot: root, relativePaths: [], message: msg)
            }.value
            if res.succeeded {
                self?.commitField.stringValue = ""
                self?.selectedDiffFilePath = nil
                self?.lastRenderedDiffText = ""
                self?.reloadGit(force: true)
                self?.onGitMutated?()
            } else {
                let alert = NSAlert()
                alert.messageText = L("提交失败", "Commit Failed")
                alert.informativeText = res.stderr
                alert.runModal()
            }
        }
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        snapshot?.changedFiles.count ?? 0
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let item = snapshot?.changedFiles[row] else { return nil }
        let cellID = NSUserInterfaceItemIdentifier("git_change_cell")
        let cell: NSTableCellView
        let tf: NSTextField
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView,
           let existingTF = reused.textField {
            cell = reused
            tf = existingTF
        } else {
            cell = NSTableCellView()
            cell.identifier = cellID
            let field = NSTextField(labelWithString: "")
            field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            field.lineBreakMode = .byTruncatingHead
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            tf = field
        }
        tf.stringValue = "[\(item.badge.displayLabel)] \(item.relativePath)"
        switch item.badge {
        case .modified: tf.textColor = .systemOrange
        case .added, .untracked: tf.textColor = .systemGreen
        case .deleted, .conflict: tf.textColor = .systemRed
        default: tf.textColor = .labelColor
        }
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        let row = changesTable.selectedRow
        guard let snap = snapshot, row >= 0 && row < snap.changedFiles.count else {
            selectedDiffFilePath = nil
            if activeTab != 2 {
                renderDefaultDiffOrCommits()
            }
            return
        }
        activeTab = 1
        detailSegment.selectedSegment = 1
        let file = snap.changedFiles[row]
        selectedDiffFilePath = file.relativePath
        lastRenderedDiffText = ""
        loadDiff(repoRoot: snap.repoRoot, relativePath: file.relativePath, forceRender: true)
    }

    // MARK: - Rich Visual Formatters

    private static func makeInfoMessage(badge: String, badgeColor: NSColor, body: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let titlePara = NSMutableParagraphStyle()
        titlePara.paragraphSpacing = 8
        out.append(NSAttributedString(string: " ● \(badge) ", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: badgeColor,
            .backgroundColor: badgeColor.withAlphaComponent(0.14),
            .paragraphStyle: titlePara
        ]))
        out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: titlePara]))

        let bodyPara = NSMutableParagraphStyle()
        bodyPara.lineSpacing = 3
        bodyPara.lineBreakMode = .byWordWrapping
        out.append(NSAttributedString(string: body, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: bodyPara
        ]))
        return out
    }

    public static func formatSnapshotHistory(_ snap: GitRepoSnapshot) -> NSAttributedString {
        let out = NSMutableAttributedString()

        let bannerPara = NSMutableParagraphStyle()
        bannerPara.paragraphSpacing = 8
        bannerPara.lineBreakMode = .byWordWrapping
        if snap.changedFiles.isEmpty {
            out.append(NSAttributedString(string: L(" ✓ 工作区干净 ", " ✓ Working Tree Clean "), attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.systemGreen,
                .backgroundColor: NSColor.systemGreen.withAlphaComponent(0.14),
                .paragraphStyle: bannerPara
            ]))
            out.append(NSAttributedString(string: L("  分支 \(snap.currentBranch)\n", "  Branch \(snap.currentBranch)\n"), attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: bannerPara
            ]))
        } else {
            out.append(NSAttributedString(string: L(" ● 待提交改动 \(snap.changedFiles.count) 项 ", " ● \(snap.changedFiles.count) Pending Change(s) "), attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.systemOrange,
                .backgroundColor: NSColor.systemOrange.withAlphaComponent(0.15),
                .paragraphStyle: bannerPara
            ]))
            out.append(NSAttributedString(string: L("  点击上方图谱节点或切到「工作区改动」查看 Diff\n", "  Select a commit above or switch to Changes to view Diff\n"), attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: bannerPara
            ]))
        }

        let tipPara = NSMutableParagraphStyle()
        tipPara.lineSpacing = 3
        tipPara.paragraphSpacing = 6
        out.append(NSAttributedString(
            string: L("💡 交互提示：左键点击图谱节点查看改动；右键可切换分支、新建分支、合并、撤销或回退；按住任意节点拖到另一节点可快捷合并/变基/摘取；点击右上角「⤢ 工作台」可展开全屏视图。\n", "💡 Tip: Click a commit to inspect diffs; right-click to branch, merge, revert, or reset; drag a commit onto another to merge/rebase/cherry-pick; click \"⤢ Studio\" for full-screen view.\n"),
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: tipPara
            ]
        ))

        return out
    }

    public static func colorizeDiff(_ diff: String, filePath: String? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let monoFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let boldMonoFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)

        if let filePath, !filePath.isEmpty {
            let headerPara = NSMutableParagraphStyle()
            headerPara.paragraphSpacing = 6
            headerPara.lineBreakMode = .byCharWrapping
            result.append(NSAttributedString(string: L(" 变更：\(filePath) \n", " Diff: \(filePath) \n"), attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.controlAccentColor,
                .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.12),
                .paragraphStyle: headerPara
            ]))
        }

        let trimmed = diff.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 3
            result.append(NSAttributedString(string: L("（当前无文本行差异，可能为新增未跟踪文件、二进制文件或权限变更）", "(No textual diff available — may be untracked, binary, or permission-only)"), attributes: [
                .font: NSFont.systemFont(ofSize: 11.5),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: para
            ]))
            return result
        }

        let codePara = NSMutableParagraphStyle()
        codePara.lineSpacing = 2.5
        codePara.lineBreakMode = .byCharWrapping

        for line in diff.components(separatedBy: .newlines) {
            var attrs: [NSAttributedString.Key: Any] = [
                .font: monoFont,
                .paragraphStyle: codePara
            ]
            if line.hasPrefix("+") && !line.hasPrefix("+++") {
                attrs[.foregroundColor] = NSColor.systemGreen
                attrs[.backgroundColor] = NSColor.systemGreen.withAlphaComponent(0.13)
            } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                attrs[.foregroundColor] = NSColor.systemRed
                attrs[.backgroundColor] = NSColor.systemRed.withAlphaComponent(0.13)
            } else if line.hasPrefix("@@") {
                attrs[.font] = boldMonoFont
                attrs[.foregroundColor] = NSColor.systemCyan
                attrs[.backgroundColor] = NSColor.systemCyan.withAlphaComponent(0.14)
            } else if line.hasPrefix("diff --git") || line.hasPrefix("index ") || line.hasPrefix("---") || line.hasPrefix("+++") {
                attrs[.font] = boldMonoFont
                attrs[.foregroundColor] = NSColor.secondaryLabelColor
            } else {
                attrs[.foregroundColor] = NSColor.labelColor
            }
            result.append(NSAttributedString(string: line + "\n", attributes: attrs))
        }
        return result
    }
}
