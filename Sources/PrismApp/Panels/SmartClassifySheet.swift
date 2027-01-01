import AppKit
import ImageIO
import Quartz
import PrismCore

/// 全局后台保活管理器：即便关闭了所有 Prism 主窗口，正在后台运行或已完成待查看的视觉分类面板依然存活，
/// 完成后推送系统通知并保留状态栏绿色胶囊，点击即可秒级弹回完整结果列表。
@MainActor
public final class SmartClassifyBackgroundManager {
    public static let shared = SmartClassifyBackgroundManager()
    private var sheetsByTaskID: [String: SmartClassifySheet] = [:]
    private init() {}

    public func register(taskID: String, sheet: SmartClassifySheet) {
        sheetsByTaskID[taskID] = sheet
    }

    public func unregister(taskID: String) {
        sheetsByTaskID.removeValue(forKey: taskID)
    }

    public func unregister(sheet: SmartClassifySheet) {
        sheetsByTaskID = sheetsByTaskID.filter { $0.value !== sheet }
    }

    public func sheet(forTaskID taskID: String) -> SmartClassifySheet? {
        sheetsByTaskID[taskID]
    }

    public func existingSheet(forDirectory dir: URL) -> SmartClassifySheet? {
        let canonical = dir.resolvingSymlinksInPath().standardizedFileURL.path
        return sheetsByTaskID.values.first { $0.targetDirectoryCanonicalPath == canonical }
    }
}

/// 本地离线图片/截图智能视觉分类面板（macOS Sequoia 单视图流水线设计）
/// - 统一单视图：每一步（① AI 分析元素 → ② 规则… → ③ 识别预览 → ④ 确认移动）均可单独点选，同时保留「一键运行全部」
/// - 零文字堆砌：所有说明均收进 hover tooltip 与「?」浮窗
/// - AI 透明化：明确显示当前启用的 AI 提供商与模型，并把抽样拼图隐藏在「AI 分析元素」内部，用完即删；规则按目录自动保存到软件数据区
/// - 规则全透明：通过「规则…」查看、编辑、增删、导入/导出 JSON（可选备份）与恢复预设
/// - 移动后保留结果表（标记「已移动」），后台运行关闭窗口自动缩进底部进度条并在完成后常驻绿色胶囊与系统通知，支持空格大图预览与 4 列排序
@MainActor
public final class SmartClassifySheet: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate, NSSearchFieldDelegate, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private var targetDirectory: URL
    private let onComplete: () -> Void

    public var statusBarAnchorRectProvider: ((String) -> NSRect?)?
    public var onTuckedToStatusBar: ((String) -> Void)?
    public var onClosedCompletely: (() -> Void)?

    public private(set) var isRunningTask: Bool = false
    public private(set) var isTuckedInStatusBar: Bool = false
    public private(set) var activeStatusTaskID: String?
    public private(set) var lastCompletedStatusTaskID: String?
    public var targetDirectoryCanonicalPath: String {
        targetDirectory.resolvingSymlinksInPath().standardizedFileURL.path
    }
    private var savedWindowFrame: NSRect = .zero

    private var ruleSet: SmartClassifyRuleSet = .genericDefault
    private var planItems: [SmartClassifyPlanItem] = []
    private var displayedIndices: [Int] = []
    private var manuallyEditedPaths: Set<String> = []
    private var movedPaths: Set<String> = []
    private var movedDestinationBySource: [String: String] = [:]
    private var customCategories: [String] = []
    private var lastSelectedBatchCategory: String?
    private var sortedRefSummary = SortedReferenceSummary(categoryCount: 0, imageCount: 0, categories: [], fingerprint: "")
    private var checkpointSummary: SmartClassifyCheckpointSummary?
    private var lastAIAnalysisNote: String?
    private var activeTask: Task<Void, Never>?
    private var activeCancelToken: ToolLocator.ProcessCancelToken?
    // 每次任务分配独立 CancelFlagBox，永不调用 reset() 反取消仍在退出的旧任务
    private var activeCancelFlag = CancelFlagBox()
    private var runEpoch: Int = 0
    private var cachedCategoryOptions: [String] = []
    private var categoryOptionsVersion: Int = 0
    private var isAdvancedExpanded = false
    private var hasUserToggledAutoAIPlan = false
    private var modelManagerSheet: VisionModelManagerSheet?
    private var ruleManagerSheet: VisionRuleManagerSheet?
    private var previewLightbox: SmartClassifyImagePreviewWindow?
    private let keyMonitorBox = KeyMonitorBox()

    private let thumbCache = NSCache<NSString, NSImage>()

    // 顶部目录栏
    private let folderLabel = NSTextField(labelWithString: "")
    private let countBadgeLabel = NSTextField(labelWithString: "")
    private let changeDirButton = NSButton(title: L("更换…", "Change…"), target: nil, action: nil)

    // 引擎与 AI 状态条（紧凑单行）
    private let engineBadgeLabel = NSTextField(labelWithString: "")
    private let manageModelsButton = NSButton(title: L("模型…", "Models…"), target: nil, action: nil)
    private let autoAIPlanCheckbox = NSButton(checkboxWithTitle: L("AI 辅助定类", "AI Auto-Rules"), target: nil, action: nil)
    private let aiModelBadgeLabel = NSTextField(labelWithString: "")
    private let helpButton = NSButton(title: "?", target: nil, action: nil)

    // 断点续跑提示条（保存在软件数据区，用完即删）
    private let checkpointBanner = NSBox()
    private let checkpointLabel = NSTextField(labelWithString: "")
    private let resumeCheckpointBtn = NSButton(title: L("继续", "Resume"), target: nil, action: nil)
    private let discardCheckpointBtn = NSButton(title: L("丢弃", "Discard"), target: nil, action: nil)

    // 统一单视图流水线工具条
    private let aiAnalyzeButton = NSButton(title: L("① AI 分析元素", "① AI Analyze"), target: nil, action: nil)
    private let rulesButton = NSButton(title: L("② 规则…", "② Rules…"), target: nil, action: nil)
    private let previewButton = NSButton(title: L("③ 识别预览", "③ Preview"), target: nil, action: nil)
    private let executeButton = NSButton(title: L("④ 确认移动", "④ Move Files"), target: nil, action: nil)
    private let runAllButton = NSButton(title: L("一键运行全部", "Run All"), target: nil, action: nil)
    private let undoButton = NSButton(title: L("还原", "Undo Move"), target: nil, action: nil)
    private let cancelRunButton = NSButton(title: L("停止", "Stop"), target: nil, action: nil)
    private let advancedToggleButton = NSButton(title: L("高级 ▸", "Advanced ▸"), target: nil, action: nil)

    // 可折叠高级选项（默认收起）
    private let advancedCard = NSBox()
    private let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let ocrPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let perfPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let autoReferenceCheckbox = NSButton(checkboxWithTitle: L("参考已有子目录样板", "Use Existing Subfolders as Style Refs"), target: nil, action: nil)
    private let learnButton = NSButton(title: L("参考学习…", "Learn Refs…"), target: nil, action: nil)
    private let importLocalButton = NSButton(title: L("接入本地引擎…", "Link Local Engine…"), target: nil, action: nil)
    private let uninstallAddonButton = NSButton(title: L("卸载插件", "Uninstall Engine"), target: nil, action: nil)

    // 进度与精简状态
    private let progressBar = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: L("就绪", "Ready"))
    private let summaryLabel = NSTextField(labelWithString: "")

    // 复核工具条
    private let reviewBar = NSStackView()
    private let reviewFilterPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let reviewSearchField = NSSearchField()
    private let batchCategoryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let batchApplyButton = NSButton(title: L("批量改所选", "Batch Assign"), target: nil, action: nil)
    private let quickLookButton = NSButton(title: L("大图", "Full View"), target: nil, action: nil)

    private let tableScrollView = NSScrollView()
    private let tableView = SmartClassifyTableView()

    private final class SmartClassifyStringBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String
        init(_ initial: String) { self.value = initial }
        func get() -> String { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ newValue: String) { lock.lock(); defer { lock.unlock() }; value = newValue }
    }

    private final class CancelFlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func reset() { lock.lock(); cancelled = false; lock.unlock() }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        func isCancelled() -> Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    private final class ProgressRateTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var currentPhase: String = ""
        private var phaseStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        private var phaseStartDone: Int = 0
        private var lastDone: Int = 0

        func format(done: Int, total: Int, desc: String) -> (statusLine: String, shortRate: String) {
            if total <= 0 {
                return (desc, desc)
            }
            let now = CFAbsoluteTimeGetCurrent()
            let phase: String
            if desc.hasPrefix(L("参考学习", "Reference Learning")) {
                phase = L("参考学习", "Reference Learning")
            } else if desc.hasPrefix(L("GPU 视觉扫描", "GPU Vision Scan")) {
                phase = L("GPU 视觉扫描", "GPU Vision Scan")
            } else if desc.hasPrefix(L("文字复核", "OCR Review")) {
                phase = L("文字复核", "OCR Review")
            } else if desc.hasPrefix(L("断点续跑", "Resume Checkpoint")) {
                phase = L("断点续跑", "Resume Checkpoint")
            } else {
                phase = L("原生视觉识别", "Native Vision")
            }

            lock.lock()
            if phase != currentPhase || done < lastDone {
                currentPhase = phase
                phaseStart = now
                phaseStartDone = max(0, done - 1)
            }
            lastDone = done
            let delta = max(0, done - phaseStartDone)
            let elapsed = max(0.05, now - phaseStart)
            lock.unlock()

            guard delta > 0 && phase != L("断点续跑", "Resume Checkpoint") else {
                return ("[\(done)/\(total)] \(desc)", "\(done)/\(total)")
            }
            let rate = Double(delta) / elapsed
            let rateText = String(format: L("%.1f 张/秒", "%.1f imgs/s"), rate)
            let etaText: String
            if total > done && rate > 0.05 {
                let rem = Int(ceil(Double(total - done) / rate))
                etaText = rem >= 60 ? L(" · 剩余 \(rem / 60)m\(rem % 60)s", " · \(rem / 60)m\(rem % 60)s left") : L(" · 剩余 \(rem)s", " · \(rem)s left")
            } else {
                etaText = ""
            }
            return ("[\(done)/\(total)] \(desc) · \(rateText)\(etaText)", "\(done)/\(total) · \(rateText)")
        }
    }

    public init(targetDirectory: URL, onComplete: @escaping () -> Void) {
        self.targetDirectory = targetDirectory
        self.onComplete = onComplete
        self.thumbCache.countLimit = 400

        self.ruleSet = Self.loadPersistedRuleSet(for: targetDirectory)

        let win = SmartClassifyWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 660),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("智能视觉分类", "Smart Vision Classify")
        win.minSize = NSSize(width: 820, height: 500)
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self
        win.previewOwner = self
        win.onInterceptMiniaturize = { [weak self] in
            guard let self, self.isRunningTask else { return false }
            self.tuckIntoStatusBar()
            return true
        }

        buildUI()
        installKeyMonitor()
        reconcileGhostRulesIfNeeded()
        refreshStateUI()
        localizationObserver = NotificationCenter.default.addObserver(
            forName: LocalizationManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyLocalizedStrings() }
        }
    }

    private var localizationObserver: NSObjectProtocol?

    deinit {
        if let obs = localizationObserver { NotificationCenter.default.removeObserver(obs) }
    }

    private func applyLocalizedStrings() {
        window?.title = L("智能视觉分类", "Smart Vision Classify")
        refreshStateUI()
        tableView.reloadData()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func installKeyMonitor() {
        removeKeyMonitor()
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let win = self.window, win.isKeyWindow else { return event }
            guard event.keyCode == 49 else { return event }
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            guard mods.isEmpty else { return event }
            if let fr = win.firstResponder,
               fr is NSText || fr is NSTextView || fr is NSSearchField || fr is NSPopUpButton || fr is NSButton {
                return event
            }
            guard !self.displayedIndices.isEmpty else { return event }
            self.toggleQuickLookPreview()
            return nil
        }
        keyMonitorBox.set(monitor)
    }

    private func removeKeyMonitor() {
        keyMonitorBox.remove()
    }

    // MARK: - Window Lifecycle & Background Status Bar Tuck/Restore

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isRunningTask {
            tuckIntoStatusBar()
            return false
        }
        return true
    }

    private static func loadPersistedRuleSet(for dir: URL) -> SmartClassifyRuleSet {
        if let dirRules = VisionAddonBridge.loadDirectoryRuleSet(for: dir) {
            return dirRules
        }
        if let saved = VisionAddonBridge.loadCustomCategoryHints() {
            return VisionAddonBridge.buildRuleSet(
                fromCustomCategoryText: saved.rawText,
                mergeWithDefault: saved.mergeWithDefault
            )
        }
        return .genericDefault
    }

    public func windowWillClose(_ notification: Notification) {
        removeKeyMonitor()
        previewLightbox?.close()
        previewLightbox = nil
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        }
        cancelCurrentWork()
        SmartClassifyBackgroundManager.shared.unregister(sheet: self)
        if let tid = lastCompletedStatusTaskID {
            StatusBarTaskItem.dismiss(id: tid)
            lastCompletedStatusTaskID = nil
        }
        modelManagerSheet?.close()
        modelManagerSheet = nil
        ruleManagerSheet?.close()
        ruleManagerSheet = nil
        onClosedCompletely?()
    }

    public func tuckIntoStatusBar() {
        guard let win = self.window, !isTuckedInStatusBar else { return }
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        }
        savedWindowFrame = win.frame
        let taskID = activeStatusTaskID ?? ""
        let anchorRect: NSRect
        if let provided = statusBarAnchorRectProvider?(taskID) {
            anchorRect = NSRect(x: provided.midX - 80, y: provided.midY - 12, width: max(160, provided.width), height: 24)
        } else {
            let screenFrame = (win.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            anchorRect = NSRect(x: screenFrame.midX - 90, y: screenFrame.minY + 12, width: 180, height: 24)
        }

        isTuckedInStatusBar = true
        let originalFrame = savedWindowFrame
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            win.animator().setFrame(anchorRect, display: true)
            win.animator().alphaValue = 0.08
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let win = self.window else { return }
                win.orderOut(nil)
                win.alphaValue = 1.0
                win.setFrame(originalFrame, display: false)
                if let tid = self.activeStatusTaskID {
                    self.onTuckedToStatusBar?(tid)
                }
            }
        })
    }

    public func restoreFromStatusBar(fromAnchorRect anchor: NSRect?) {
        guard let win = self.window else { return }
        if let tid = lastCompletedStatusTaskID {
            StatusBarTaskItem.dismiss(id: tid)
            SmartClassifyBackgroundManager.shared.unregister(taskID: tid)
            lastCompletedStatusTaskID = nil
        }
        NSApp.activate(ignoringOtherApps: true)
        if !isTuckedInStatusBar {
            win.makeKeyAndOrderFront(nil)
            return
        }
        isTuckedInStatusBar = false
        let targetFrame = savedWindowFrame.width >= 600 ? savedWindowFrame : win.frame
        let startRect: NSRect
        if let anchor {
            startRect = NSRect(x: anchor.midX - 90, y: anchor.midY - 12, width: max(180, anchor.width), height: 24)
        } else {
            let screenFrame = (win.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            startRect = NSRect(x: screenFrame.midX - 90, y: screenFrame.minY + 12, width: 180, height: 24)
        }
        win.setFrame(startRect, display: false)
        win.alphaValue = 0.12
        win.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            win.animator().setFrame(targetFrame, display: true)
            win.animator().alphaValue = 1.0
        }, completionHandler: nil)
    }

    public func cancelFromStatusBar() {
        guard isRunningTask || activeStatusTaskID != nil else { return }
        let tid = activeStatusTaskID
        cancelCurrentWork()
        isRunningTask = false
        isTuckedInStatusBar = false
        progressBar.stopAnimation(nil)
        progressBar.isIndeterminate = false
        if let tid {
            SmartClassifyBackgroundManager.shared.unregister(taskID: tid)
            StatusBarTaskItem.post(StatusBarTaskItem(
                id: tid, kind: L("视觉分类", "Vision Classify"), title: L("智能视觉分类", "Smart Vision Classify"), detail: L("已停止（进度已保存）", "Stopped (progress saved)"),
                fraction: 1.0, isFinished: true, tone: .warning
            ))
        }
        activeStatusTaskID = nil
        summaryLabel.stringValue = ""
        statusLabel.textColor = .systemOrange
        statusLabel.stringValue = L("已停止（进度已保存在软件数据区，可随时继续）", "Stopped (progress saved in app data; resume anytime)")
        setBusy(false)
        refreshStateUI()
    }

    // MARK: - Build Clean Sequoia Single-View UI

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14)
        ])

        // 1. 顶部目录栏（路径 + 简洁数量徽标 + 更换）
        let dirRow = NSStackView()
        dirRow.orientation = .horizontal
        dirRow.alignment = .centerY
        dirRow.spacing = 8
        dirRow.translatesAutoresizingMaskIntoConstraints = false

        let dirIcon = NSImageView()
        dirIcon.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
        dirIcon.contentTintColor = .controlAccentColor
        dirIcon.setContentHuggingPriority(.required, for: .horizontal)

        folderLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        folderLabel.lineBreakMode = .byTruncatingMiddle
        folderLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        countBadgeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        countBadgeLabel.textColor = .secondaryLabelColor
        countBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)

        changeDirButton.bezelStyle = .rounded
        changeDirButton.controlSize = .small
        changeDirButton.target = self
        changeDirButton.action = #selector(pickTargetDirectory)
        changeDirButton.toolTip = L("切换需要整理的图片目录", "Switch the image folder to organize")

        dirRow.addArrangedSubview(dirIcon)
        dirRow.addArrangedSubview(folderLabel)
        dirRow.addArrangedSubview(countBadgeLabel)
        dirRow.addArrangedSubview(changeDirButton)
        root.addArrangedSubview(dirRow)
        dirRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 2. 引擎 & AI 配置状态条（单行极简卡片）
        let infoCard = NSBox()
        infoCard.boxType = .custom
        infoCard.cornerRadius = 8
        infoCard.borderWidth = 1
        infoCard.borderColor = .separatorColor.withAlphaComponent(0.75)
        infoCard.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55)
        infoCard.contentViewMargins = NSSize(width: 12, height: 7)
        infoCard.translatesAutoresizingMaskIntoConstraints = false

        let infoRow = NSStackView()
        infoRow.orientation = .horizontal
        infoRow.alignment = .centerY
        infoRow.spacing = 10
        infoRow.translatesAutoresizingMaskIntoConstraints = false

        let engIcon = NSImageView()
        engIcon.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil)
        engIcon.contentTintColor = .secondaryLabelColor

        engineBadgeLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        engineBadgeLabel.textColor = .labelColor
        engineBadgeLabel.lineBreakMode = .byTruncatingTail

        manageModelsButton.bezelStyle = .recessed
        manageModelsButton.controlSize = .small
        manageModelsButton.target = self
        manageModelsButton.action = #selector(openModelManager)
        manageModelsButton.toolTip = L("切换、下载或删除本地离线视觉模型", "Switch, download, or delete local offline vision models")

        let vSep = NSBox()
        vSep.boxType = .separator
        vSep.heightAnchor.constraint(equalToConstant: 16).isActive = true

        autoAIPlanCheckbox.font = .systemFont(ofSize: 11.5, weight: .medium)
        autoAIPlanCheckbox.controlSize = .small
        autoAIPlanCheckbox.target = self
        autoAIPlanCheckbox.action = #selector(aiCheckboxChanged)
        autoAIPlanCheckbox.toolTip = L("开启后，「一键运行全部」会先抽样发给当前配置的 AI 分析画面元素并检测已有分类冲突（临时拼图发完即删），再离线分类移动", "When enabled, \"Run All\" samples images to your configured AI to analyze elements & check category conflicts (temp collage deleted immediately), then runs offline classification & move")

        aiModelBadgeLabel.font = .systemFont(ofSize: 11, weight: .medium)
        aiModelBadgeLabel.textColor = .secondaryLabelColor
        aiModelBadgeLabel.lineBreakMode = .byTruncatingTail
        aiModelBadgeLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        helpButton.bezelStyle = .circular
        helpButton.controlSize = .small
        helpButton.target = self
        helpButton.action = #selector(showHelpPopover(_:))
        helpButton.toolTip = L("查看流程与 AI 辅助说明", "View workflow and AI-assist guide")

        infoRow.addArrangedSubview(engIcon)
        infoRow.addArrangedSubview(engineBadgeLabel)
        infoRow.addArrangedSubview(manageModelsButton)
        infoRow.addArrangedSubview(vSep)
        infoRow.addArrangedSubview(autoAIPlanCheckbox)
        infoRow.addArrangedSubview(aiModelBadgeLabel)
        infoRow.addArrangedSubview(NSView())
        infoRow.addArrangedSubview(helpButton)

        infoCard.contentView?.addSubview(infoRow)
        if let cv = infoCard.contentView {
            NSLayoutConstraint.activate([
                infoRow.topAnchor.constraint(equalTo: cv.topAnchor),
                infoRow.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                infoRow.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                infoRow.trailingAnchor.constraint(equalTo: cv.trailingAnchor)
            ])
        }
        root.addArrangedSubview(infoCard)
        infoCard.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 2.5 断点续跑提示条
        checkpointBanner.boxType = .custom
        checkpointBanner.cornerRadius = 7
        checkpointBanner.borderWidth = 1
        checkpointBanner.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.4)
        checkpointBanner.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.09)
        checkpointBanner.contentViewMargins = NSSize(width: 10, height: 5)
        checkpointBanner.translatesAutoresizingMaskIntoConstraints = false
        checkpointBanner.isHidden = true

        let cpRow = NSStackView()
        cpRow.orientation = .horizontal
        cpRow.alignment = .centerY
        cpRow.spacing = 8
        cpRow.translatesAutoresizingMaskIntoConstraints = false

        checkpointLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        checkpointLabel.lineBreakMode = .byTruncatingTail
        checkpointLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        resumeCheckpointBtn.bezelStyle = .rounded
        resumeCheckpointBtn.controlSize = .small
        resumeCheckpointBtn.bezelColor = .controlAccentColor
        resumeCheckpointBtn.target = self
        resumeCheckpointBtn.action = #selector(resumeFromCheckpoint)

        discardCheckpointBtn.bezelStyle = .recessed
        discardCheckpointBtn.controlSize = .small
        discardCheckpointBtn.target = self
        discardCheckpointBtn.action = #selector(discardCheckpoint)

        cpRow.addArrangedSubview(checkpointLabel)
        cpRow.addArrangedSubview(resumeCheckpointBtn)
        cpRow.addArrangedSubview(discardCheckpointBtn)
        checkpointBanner.contentView?.addSubview(cpRow)
        if let cv = checkpointBanner.contentView {
            NSLayoutConstraint.activate([
                cpRow.topAnchor.constraint(equalTo: cv.topAnchor),
                cpRow.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                cpRow.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                cpRow.trailingAnchor.constraint(equalTo: cv.trailingAnchor)
            ])
        }
        root.addArrangedSubview(checkpointBanner)
        checkpointBanner.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 3. 统一单视图流水线工具条（分步可点 + 一键运行全部）
        let pipeCard = NSBox()
        pipeCard.boxType = .custom
        pipeCard.cornerRadius = 9
        pipeCard.borderWidth = 1
        pipeCard.borderColor = .separatorColor.withAlphaComponent(0.85)
        pipeCard.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.45)
        pipeCard.contentViewMargins = NSSize(width: 10, height: 8)
        pipeCard.translatesAutoresizingMaskIntoConstraints = false

        let pipeRow = NSStackView()
        pipeRow.orientation = .horizontal
        pipeRow.alignment = .centerY
        pipeRow.spacing = 6
        pipeRow.translatesAutoresizingMaskIntoConstraints = false

        aiAnalyzeButton.bezelStyle = .rounded
        aiAnalyzeButton.controlSize = .regular
        aiAnalyzeButton.target = self
        aiAnalyzeButton.action = #selector(runAIAutoPlanCategories)
        aiAnalyzeButton.toolTip = L("内部自动抽样生成临时拼图（用完即删），请当前 AI 分析画面元素并自动保存本目录规则", "Automatically samples a temporary collage (deleted right after), asks AI to analyze visual elements, and saves rules for this folder")

        let arr1 = NSTextField(labelWithString: "›")
        arr1.textColor = .tertiaryLabelColor

        rulesButton.bezelStyle = .rounded
        rulesButton.controlSize = .regular
        rulesButton.target = self
        rulesButton.action = #selector(openRuleManager)
        rulesButton.toolTip = L("查看、微调或增删当前目录的分类规则（已自动保存在软件数据区，导出 JSON 仅作备份或分享）", "View, edit, or add/remove rules for this folder (auto-saved in app data; export JSON for backup or sharing)")

        let arr2 = NSTextField(labelWithString: "›")
        arr2.textColor = .tertiaryLabelColor

        previewButton.bezelStyle = .rounded
        previewButton.controlSize = .regular
        previewButton.target = self
        previewButton.action = #selector(runDryRunPreview)
        previewButton.toolTip = L("离线扫描根目录图片并生成预览列表（不移动任何文件）", "Scan root-folder images offline and generate a preview list without moving any files")

        let arr3 = NSTextField(labelWithString: "›")
        arr3.textColor = .tertiaryLabelColor

        executeButton.bezelStyle = .rounded
        executeButton.controlSize = .regular
        executeButton.target = self
        executeButton.action = #selector(executeSafeMove)
        executeButton.isEnabled = false
        executeButton.toolTip = L("按表格里的目标分类安全移动文件，移动后保留结果记录并支持一键还原", "Move files safely according to the target categories in the table, keeping an undo log for one-click restore")

        let pSep = NSBox()
        pSep.boxType = .separator
        pSep.heightAnchor.constraint(equalToConstant: 18).isActive = true

        runAllButton.bezelStyle = .rounded
        runAllButton.controlSize = .regular
        runAllButton.bezelColor = .controlAccentColor
        runAllButton.keyEquivalent = "\r"
        runAllButton.target = self
        runAllButton.action = #selector(runOneClickAutoClassify)
        runAllButton.toolTip = L("按顺序自动完成：定规则/AI 分析元素 → 离线识别 → 安全移动（结果保留在下方表格，支持还原）", "Run end-to-end automatically: AI Rules → Offline Classify → Safe Move (results stay in the table with Undo support)")

        undoButton.bezelStyle = .rounded
        undoButton.controlSize = .regular
        undoButton.target = self
        undoButton.action = #selector(undoLastMove)
        undoButton.toolTip = L("按 move_log.json 一键无损还原上次移动", "Restore the last move losslessly using move_log.json")

        cancelRunButton.bezelStyle = .rounded
        cancelRunButton.controlSize = .small
        cancelRunButton.target = self
        cancelRunButton.action = #selector(cancelButtonClicked)
        cancelRunButton.isEnabled = false

        advancedToggleButton.bezelStyle = .recessed
        advancedToggleButton.controlSize = .small
        advancedToggleButton.target = self
        advancedToggleButton.action = #selector(toggleAdvancedDrawer)
        advancedToggleButton.toolTip = L("展开/收起识别策略、文字精度与插件维护选项", "Show or hide classification strategy, OCR precision, and engine options")

        pipeRow.addArrangedSubview(aiAnalyzeButton)
        pipeRow.addArrangedSubview(arr1)
        pipeRow.addArrangedSubview(rulesButton)
        pipeRow.addArrangedSubview(arr2)
        pipeRow.addArrangedSubview(previewButton)
        pipeRow.addArrangedSubview(arr3)
        pipeRow.addArrangedSubview(executeButton)
        pipeRow.addArrangedSubview(pSep)
        pipeRow.addArrangedSubview(runAllButton)
        pipeRow.addArrangedSubview(undoButton)
        pipeRow.addArrangedSubview(NSView())
        pipeRow.addArrangedSubview(cancelRunButton)
        pipeRow.addArrangedSubview(advancedToggleButton)

        pipeCard.contentView?.addSubview(pipeRow)
        if let cv = pipeCard.contentView {
            NSLayoutConstraint.activate([
                pipeRow.topAnchor.constraint(equalTo: cv.topAnchor),
                pipeRow.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                pipeRow.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                pipeRow.trailingAnchor.constraint(equalTo: cv.trailingAnchor)
            ])
        }
        root.addArrangedSubview(pipeCard)
        pipeCard.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 4. 可折叠高级选项（默认收起，紧凑双行确保 820px 宽不截断）
        advancedCard.boxType = .custom
        advancedCard.cornerRadius = 8
        advancedCard.borderWidth = 1
        advancedCard.borderColor = .separatorColor.withAlphaComponent(0.7)
        advancedCard.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.35)
        advancedCard.contentViewMargins = NSSize(width: 10, height: 6)
        advancedCard.translatesAutoresizingMaskIntoConstraints = false
        advancedCard.isHidden = true

        let advCol = NSStackView()
        advCol.orientation = .vertical
        advCol.alignment = .leading
        advCol.spacing = 6
        advCol.translatesAutoresizingMaskIntoConstraints = false

        let advRow1 = NSStackView()
        advRow1.orientation = .horizontal
        advRow1.alignment = .centerY
        advRow1.spacing = 8
        advRow1.translatesAutoresizingMaskIntoConstraints = false

        let modeLbl = NSTextField(labelWithString: L("策略", "Strategy"))
        modeLbl.font = .systemFont(ofSize: 11.5)
        modeLbl.textColor = .secondaryLabelColor
        modePopup.controlSize = .small
        modePopup.addItems(withTitles: SmartClassifyMode.allCases.map(\.rawValue))

        let ocrLbl = NSTextField(labelWithString: L("文字精度", "OCR Precision"))
        ocrLbl.font = .systemFont(ofSize: 11.5)
        ocrLbl.textColor = .secondaryLabelColor
        ocrPopup.controlSize = .small
        ocrPopup.addItems(withTitles: SmartOCRAccuracy.allCases.map(\.rawValue))

        let perfLbl = NSTextField(labelWithString: L("性能档位", "Performance"))
        perfLbl.font = .systemFont(ofSize: 11.5)
        perfLbl.textColor = .secondaryLabelColor
        perfPopup.controlSize = .small
        perfPopup.addItems(withTitles: VisionPerformanceProfile.allCases.map(\.displayTitle))
        let savedPerf = VisionPerformanceProfile.loadPersisted()
        if let idx = VisionPerformanceProfile.allCases.firstIndex(of: savedPerf) {
            perfPopup.selectItem(at: idx)
        }
        perfPopup.target = self
        perfPopup.action = #selector(perfProfileChanged)
        perfPopup.toolTip = savedPerf.detailSummary

        advRow1.addArrangedSubview(modeLbl)
        advRow1.addArrangedSubview(modePopup)
        advRow1.addArrangedSubview(ocrLbl)
        advRow1.addArrangedSubview(ocrPopup)
        advRow1.addArrangedSubview(perfLbl)
        advRow1.addArrangedSubview(perfPopup)
        advRow1.addArrangedSubview(NSView())

        let advRow2 = NSStackView()
        advRow2.orientation = .horizontal
        advRow2.alignment = .centerY
        advRow2.spacing = 8
        advRow2.translatesAutoresizingMaskIntoConstraints = false

        autoReferenceCheckbox.font = .systemFont(ofSize: 11.5)
        autoReferenceCheckbox.controlSize = .small
        autoReferenceCheckbox.state = .on
        autoReferenceCheckbox.toolTip = L("仅处理根目录新图，并把已分类子目录当作画风样板（已启用增量向量缓存，新增图才编码）", "Process only loose root images and treat sorted subfolders as visual style references (incremental vector cache enabled)")

        learnButton.bezelStyle = .rounded
        learnButton.controlSize = .small
        learnButton.target = self
        learnButton.action = #selector(learnPrototypesFromFolder)
        learnButton.toolTip = L("支持「覆盖式学习（黄金样板）」与「增量融合学习（保留已移走老图记忆）」，可后台运行并同步目录名规则", "Supports Overwrite Learning (golden refs) and Incremental Merge Learning (preserves memory of archived images) in the background")

        importLocalButton.bezelStyle = .rounded
        importLocalButton.controlSize = .small
        importLocalButton.target = self
        importLocalButton.action = #selector(importLocalVisionAddon)
        importLocalButton.toolTip = L("从本机已有引擎目录秒级软链导入", "Symlink an existing local vision engine directory instantly")

        uninstallAddonButton.bezelStyle = .rounded
        uninstallAddonButton.controlSize = .small
        uninstallAddonButton.target = self
        uninstallAddonButton.action = #selector(uninstallVisionAddon)
        uninstallAddonButton.toolTip = L("零残留卸载离线 GPU 视觉插件", "Uninstall the offline GPU vision engine cleanly")

        advRow2.addArrangedSubview(autoReferenceCheckbox)
        advRow2.addArrangedSubview(NSView())
        advRow2.addArrangedSubview(learnButton)
        advRow2.addArrangedSubview(importLocalButton)
        advRow2.addArrangedSubview(uninstallAddonButton)

        advCol.addArrangedSubview(advRow1)
        advCol.addArrangedSubview(advRow2)
        advRow1.widthAnchor.constraint(equalTo: advCol.widthAnchor).isActive = true
        advRow2.widthAnchor.constraint(equalTo: advCol.widthAnchor).isActive = true

        advancedCard.contentView?.addSubview(advCol)
        if let cv = advancedCard.contentView {
            NSLayoutConstraint.activate([
                advCol.topAnchor.constraint(equalTo: cv.topAnchor),
                advCol.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                advCol.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                advCol.trailingAnchor.constraint(equalTo: cv.trailingAnchor)
            ])
        }
        root.addArrangedSubview(advancedCard)
        advancedCard.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 5. 进度条 + 精简状态行
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 100
        progressBar.doubleValue = 0
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(progressBar)
        progressBar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let statusRow = NSStackView()
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 10
        statusRow.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        summaryLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        summaryLabel.textColor = .labelColor
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentHuggingPriority(.required, for: .horizontal)

        statusRow.addArrangedSubview(statusLabel)
        statusRow.addArrangedSubview(summaryLabel)
        root.addArrangedSubview(statusRow)
        statusRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 5.5 复核工具条（有结果时自动显示）
        reviewBar.orientation = .horizontal
        reviewBar.alignment = .centerY
        reviewBar.spacing = 8
        reviewBar.translatesAutoresizingMaskIntoConstraints = false
        reviewBar.isHidden = true

        reviewFilterPopup.controlSize = .small
        reviewFilterPopup.addItems(withTitles: [L("全部", "All"), L("待确认", "Needs Review"), L("已微调", "Edited"), L("已移动", "Moved")])
        reviewFilterPopup.target = self
        reviewFilterPopup.action = #selector(reviewFilterChanged)

        reviewSearchField.controlSize = .small
        reviewSearchField.placeholderString = L("搜索文件名 / 分类…", "Search filename / category…")
        reviewSearchField.delegate = self
        reviewSearchField.widthAnchor.constraint(equalToConstant: 180).isActive = true

        batchCategoryPopup.controlSize = .small
        batchCategoryPopup.target = self
        batchCategoryPopup.action = #selector(batchCategoryPopupChanged(_:))
        batchCategoryPopup.toolTip = L("选择批量改分类的目标目录（选择「＋ 新建分类…」会立即弹出输入框并自动保存到本目录规则）", "Choose target category for batch assign (\"+ New Category…\" creates and saves a new rule immediately)")
        batchCategoryPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true

        batchApplyButton.bezelStyle = .rounded
        batchApplyButton.controlSize = .small
        batchApplyButton.target = self
        batchApplyButton.action = #selector(applyBatchCategoryToSelection)
        batchApplyButton.isEnabled = false

        quickLookButton.bezelStyle = .rounded
        quickLookButton.controlSize = .small
        quickLookButton.target = self
        quickLookButton.action = #selector(toggleQuickLookPreview)
        quickLookButton.toolTip = L("空格键 (Space) 或双击行预览大图", "Press Space or double-click a row to preview full image")

        reviewBar.addArrangedSubview(reviewFilterPopup)
        reviewBar.addArrangedSubview(reviewSearchField)
        reviewBar.addArrangedSubview(NSView())
        reviewBar.addArrangedSubview(batchCategoryPopup)
        reviewBar.addArrangedSubview(batchApplyButton)
        reviewBar.addArrangedSubview(quickLookButton)
        root.addArrangedSubview(reviewBar)
        reviewBar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 6. 极简表头的结果表格
        tableScrollView.hasVerticalScroller = true
        tableScrollView.hasHorizontalScroller = false
        tableScrollView.autohidesScrollers = true
        tableScrollView.automaticallyAdjustsContentInsets = true
        tableScrollView.borderType = .bezelBorder
        tableScrollView.translatesAutoresizingMaskIntoConstraints = false

        let cols: [(String, String, CGFloat, Bool)] = [
            ("thumb", L("预览", "Preview"), 54, false),
            ("filename", L("文件名", "Filename"), 210, true),
            ("category", L("目标分类", "Target Category"), 260, true),
            ("route", L("识别方式", "Method"), 112, true),
            ("reason", L("依据", "Reason"), 254, true)
        ]
        for (id, title, w, sortable) in cols {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = w
            col.minWidth = (id == "thumb") ? 50 : 80
            col.resizingMask = (id == "thumb") ? [] : [.userResizingMask, .autoresizingMask]
            if sortable {
                col.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            }
            if id == "category" {
                col.headerToolTip = L("点击表头排序；点击行内下拉框可直接修改分类", "Click headers to sort; use the inline dropdown to change category")
            }
            tableView.addTableColumn(col)
        }
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = true
        tableView.rowHeight = 44
        tableView.intercellSpacing = NSSize(width: 6, height: 2)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.doubleAction = #selector(tableDoubleClicked)
        tableView.target = self
        tableView.onSpaceKey = { [weak self] in
            self?.toggleQuickLookPreview()
        }

        let ctxMenu = NSMenu()
        ctxMenu.addItem(NSMenuItem(title: L("预览大图 (Space)", "Full Preview (Space)"), action: #selector(contextPreviewQuickLook), keyEquivalent: ""))
        ctxMenu.addItem(NSMenuItem(title: L("在目录中显示", "Reveal in Folder"), action: #selector(contextRevealInSystem), keyEquivalent: ""))
        ctxMenu.addItem(.separator())
        ctxMenu.addItem(NSMenuItem(title: L("标记为「待人工复核」", "Mark as \"Needs Review\""), action: #selector(contextMarkForReview), keyEquivalent: ""))
        tableView.menu = ctxMenu

        tableScrollView.documentView = tableView
        root.addArrangedSubview(tableScrollView)
        tableScrollView.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        tableScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
    }

    // MARK: - Helpers & State Refresh

    private func isAIConfiguredAndReady() -> Bool {
        let cfg = AIAgentConfig.load()
        guard cfg.hardKillSwitchEnabled else { return false }
        if cfg.provider.isLocalOnly { return true }
        return !cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func aiProviderShortLabel() -> String {
        let cfg = AIAgentConfig.load()
        guard cfg.hardKillSwitchEnabled else { return L("未开启", "Off") }
        if !cfg.provider.isLocalOnly && cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L("未填 Key", "No API Key")
        }
        let providerShort: String
        switch cfg.provider {
        case .gemini: providerShort = "Gemini"
        case .openai: providerShort = "OpenAI"
        case .deepseek: providerShort = "DeepSeek"
        case .ollamaLocal: providerShort = "Ollama"
        case .lmStudioLocal: providerShort = "LM Studio"
        case .custom: providerShort = L("自定义 API", "Custom API")
        }
        return "\(providerShort) · \(cfg.model)"
    }

    private func refreshStateUI() {
        let looseCount = SmartImageFeatureExtractor.collectImageURLs(in: targetDirectory).count
        sortedRefSummary = VisionAddonBridge.inspectSortedReferenceSubfolders(in: targetDirectory)
        folderLabel.stringValue = targetDirectory.path
        folderLabel.toolTip = targetDirectory.path

        if sortedRefSummary.hasReferences {
            countBadgeLabel.stringValue = L("待整理 \(looseCount) · 样本 \(sortedRefSummary.categoryCount) 类/\(sortedRefSummary.imageCount) 张", "\(looseCount) loose · \(sortedRefSummary.categoryCount) ref cats / \(sortedRefSummary.imageCount) imgs")
        } else {
            countBadgeLabel.stringValue = L("待整理 \(looseCount) 张", "\(looseCount) loose images")
        }

        rulesButton.title = L("② 规则 (\(ruleSet.categories.count))", "② Rules (\(ruleSet.categories.count))")
        rulesButton.toolTip = L("当前规则：\(ruleSet.name)（已按目录自动保存在 Prism 数据区；点击可查看、微调或备份 JSON）", "Active rules: \(ruleSet.name) (auto-saved per folder in Prism data; click to edit or export JSON)")

        let st = VisionAddonBridge.status()
        if st.isModelReady {
            let memNote = st.hasPrototypes ? L(" · 已有记忆", " · Memory Ready") : ""
            engineBadgeLabel.stringValue = "\(st.activeModelDisplayName)\(memNote)"
            engineBadgeLabel.toolTip = L("离线 GPU 视觉引擎已就绪（\(st.activeModelID)），已下载 \(st.downloadedModels.count) 个模型", "Offline GPU engine ready (\(st.activeModelID)), \(st.downloadedModels.count) models downloaded")
            manageModelsButton.title = L("模型…", "Models…")
            learnButton.isHidden = false
            uninstallAddonButton.isHidden = false
            if modePopup.indexOfSelectedItem < 0 {
                modePopup.selectItem(withTitle: SmartClassifyMode.hybrid.rawValue)
            }
        } else {
            engineBadgeLabel.stringValue = L("macOS 原生视觉", "macOS Native Vision")
            engineBadgeLabel.toolTip = L("免下载立即可用；点击右侧「模型…」可下载离线 GPU 视觉模型提升精度", "Ready out of the box; click \"Models…\" on the right to download offline GPU vision models for higher accuracy")
            manageModelsButton.title = L("下载 GPU 模型…", "Download GPU Models…")
            learnButton.isHidden = true
            uninstallAddonButton.isHidden = true
            modePopup.selectItem(withTitle: SmartClassifyMode.coreOnly.rawValue)
        }

        let aiReady = isAIConfiguredAndReady()
        aiModelBadgeLabel.stringValue = aiProviderShortLabel()
        aiModelBadgeLabel.textColor = aiReady ? .systemGreen : .secondaryLabelColor
        if aiReady {
            autoAIPlanCheckbox.isEnabled = !isRunningTask
            if !hasUserToggledAutoAIPlan {
                autoAIPlanCheckbox.state = .on
            }
        } else {
            autoAIPlanCheckbox.isEnabled = false
            autoAIPlanCheckbox.state = .off
        }
        aiAnalyzeButton.isEnabled = !isRunningTask

        let activeModel = st.isModelReady ? st.activeModelID : nil
        checkpointSummary = VisionAddonBridge.inspectCheckpoint(in: targetDirectory, activeModelID: activeModel)
        if let cp = checkpointSummary, !isRunningTask {
            let alreadyLoadedAll = !planItems.isEmpty && cp.completedPlanCount == planItems.count
            if alreadyLoadedAll {
                checkpointBanner.isHidden = true
            } else {
                checkpointBanner.isHidden = false
                if cp.completedPlanCount >= cp.totalCurrentImages && cp.totalCurrentImages > 0 {
                    checkpointLabel.stringValue = L("可恢复上次 \(cp.completedPlanCount) 张识别结果", "Resume \(cp.completedPlanCount) prior classification results")
                } else {
                    checkpointLabel.stringValue = L("可续跑：GPU \(cp.gpuCompletedCount)/\(cp.totalCurrentImages) · OCR \(cp.ocrCompletedCount)", "Resumable: GPU \(cp.gpuCompletedCount)/\(cp.totalCurrentImages) · OCR \(cp.ocrCompletedCount)")
                }
            }
        } else {
            checkpointBanner.isHidden = true
        }

        let hasUndoLog = FileManager.default.fileExists(atPath: targetDirectory.appendingPathComponent("move_log.json").path)
        undoButton.isEnabled = hasUndoLog && !isRunningTask
        let hasUnmovedItems = planItems.contains { !movedPaths.contains($0.sourcePath) }
        executeButton.isEnabled = hasUnmovedItems && !isRunningTask
        autoReferenceCheckbox.isEnabled = !isRunningTask && sortedRefSummary.hasReferences && st.isModelReady
        invalidateCategoryOptionsCache()
        refreshReviewToolbar()
    }

    private func setBusy(_ busy: Bool) {
        isRunningTask = busy
        changeDirButton.isEnabled = !busy
        manageModelsButton.isEnabled = !busy
        rulesButton.isEnabled = !busy
        aiAnalyzeButton.isEnabled = !busy
        previewButton.isEnabled = !busy
        let hasUnmoved = planItems.contains { !movedPaths.contains($0.sourcePath) }
        executeButton.isEnabled = !busy && hasUnmoved
        runAllButton.isEnabled = !busy
        let hasLog = FileManager.default.fileExists(atPath: targetDirectory.appendingPathComponent("move_log.json").path)
        undoButton.isEnabled = !busy && hasLog
        learnButton.isEnabled = !busy
        importLocalButton.isEnabled = !busy
        uninstallAddonButton.isEnabled = !busy
        resumeCheckpointBtn.isEnabled = !busy
        discardCheckpointBtn.isEnabled = !busy
        autoAIPlanCheckbox.isEnabled = !busy && isAIConfiguredAndReady()
        autoReferenceCheckbox.isEnabled = !busy && sortedRefSummary.hasReferences && VisionAddonBridge.status().isModelReady
        cancelRunButton.isEnabled = busy
        modePopup.isEnabled = !busy
        ocrPopup.isEnabled = !busy
        perfPopup.isEnabled = !busy
        if busy { checkpointBanner.isHidden = true }
        let catColIdx = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("category"))
        if catColIdx >= 0 {
            tableView.enumerateAvailableRowViews { rowView, _ in
                if catColIdx < rowView.numberOfColumns,
                   let cell = rowView.view(atColumn: catColIdx) as? NSTableCellView,
                   let popup = cell.subviews.first(where: { $0 is NSPopUpButton }) as? NSPopUpButton {
                    popup.isEnabled = !busy
                }
            }
        }
        updateBatchButtonTitle()
    }

    private static func formatAIElapsed(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        let m = s / 60
        let rem = s % 60
        if m < 60 { return String(format: "%dm %02ds", m, rem) }
        let h = m / 60
        return String(format: "%dh %02dm %02ds", h, m % 60, rem)
    }

    private func cancelCurrentWork() {
        runEpoch &+= 1
        activeCancelFlag.cancel()
        activeCancelToken?.cancel()
        activeTask?.cancel()
        activeTask = nil
    }

    // MARK: - Help Popover (All explanations moved out of inline UI)

    @objc private func showHelpPopover(_ sender: NSButton) {
        let vc = NSViewController()
        let tv = NSTextField(wrappingLabelWithString: L("""
        推荐操作流程
        ① AI 分析元素（可选）：后台抽样生成临时拼图（发完即删），请当前 AI 分析画面元素并自动保存到本目录规则中，下次打开无需重复分析。
        ② 规则…：查看、微调、增删本目录的分类规则（均自动保存在软件数据区，导出 JSON 仅作可选备份或分享）。
        ③ 识别预览：离线扫描根目录未分类图片，支持空格看大图、点表头排序与多选批量改分类；中断或切后台均有断点可秒级恢复。
        ④ 确认移动：安全移动文件并保留结果列表（标记「已移动」），随时可点「还原」。

        一键运行全部与后台保活
        按顺序自动执行上述步骤；关闭面板甚至关闭 Prism 主窗口时，任务仍会在后台继续，完成后弹出系统通知并在底部状态栏常驻绿色「已完成」胶囊。

        规则与画风记忆存放位置
        本目录规则保存在 Prism 数据区的 VisionRules/，本地 GPU 画风向量记忆保存在 Plugins/ 引擎目录中，均持久保留。
        """, """
        Recommended Workflow
        1. AI Element Analysis (Optional): Samples images in the background into temporary contact sheets (deleted right after sending) so the active AI analyzes visual cues and saves rules for this folder automatically.
        2. Rules…: Inspect, fine-tune, add, or remove classification rules for this folder (saved automatically in Prism's data folder; JSON export is optional for backup or sharing).
        3. Preview Recognition: Scans unclassified images in the root folder offline with Spacebar preview, sortable headers, multi-select batch recategorization, and instant checkpoint resume.
        4. Confirm Move: Moves files safely while keeping the result list (marked "Moved"), with one-click Restore anytime.

        Run All & Background Persistence
        Executes the steps above in sequence; even if you close this panel or the main Prism window, the job keeps running in the background and shows a notification plus a green "Completed" pill in the status bar.

        Storage Locations
        Folder rules are stored in Prism's VisionRules/ data directory, and local GPU style memory is kept persistently inside the Plugins/ engine directory.
        """))
        tv.font = .systemFont(ofSize: 12)
        tv.textColor = .labelColor
        tv.preferredMaxLayoutWidth = 340
        tv.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 372, height: 225))
        container.addSubview(tv)
        NSLayoutConstraint.activate([
            tv.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            tv.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
            tv.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            tv.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16)
        ])
        vc.view = container

        let popover = NSPopover()
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    // MARK: - Actions

    @objc private func aiCheckboxChanged() {
        hasUserToggledAutoAIPlan = true
    }

    private func selectedPerformanceProfile() -> VisionPerformanceProfile {
        let idx = max(0, min(perfPopup.indexOfSelectedItem, VisionPerformanceProfile.allCases.count - 1))
        return VisionPerformanceProfile.allCases[idx]
    }

    @objc private func perfProfileChanged() {
        let profile = selectedPerformanceProfile()
        VisionPerformanceProfile.savePersisted(profile)
        perfPopup.toolTip = profile.detailSummary
    }

    @objc private func toggleAdvancedDrawer() {
        isAdvancedExpanded.toggle()
        advancedCard.isHidden = !isAdvancedExpanded
        advancedToggleButton.title = isAdvancedExpanded ? L("高级 ▾", "Advanced ▾") : L("高级 ▸", "Advanced ▸")
    }

    @objc private func openRuleManager() {
        if let parent = self.window, parent.attachedSheet != nil {
            parent.attachedSheet?.makeKeyAndOrderFront(nil)
            return
        }
        let sheet = VisionRuleManagerSheet(currentRuleSet: ruleSet, targetDirectory: targetDirectory) { [weak self] updatedRuleSet, summaryNote, didRestoreDefaults in
            guard let self else { return }
            self.ruleSet = updatedRuleSet
            if didRestoreDefaults {
                VisionAddonBridge.deleteDirectoryRuleSet(for: self.targetDirectory)
            } else {
                try? VisionAddonBridge.saveDirectoryRuleSet(updatedRuleSet, for: self.targetDirectory)
            }
            self.statusLabel.textColor = .systemGreen
            self.statusLabel.stringValue = didRestoreDefaults ? L("已恢复默认规则（已清理本目录自定义规则）", "Restored default rules (cleared custom rules for this folder)") : L("\(summaryNote)（已自动保存）", "\(summaryNote) (auto-saved)")
            self.refreshStateUI()
        }
        self.ruleManagerSheet = sheet
        if let parent = self.window, let child = sheet.window {
            parent.beginSheet(child) { [weak self] _ in
                self?.ruleManagerSheet = nil
                self?.refreshStateUI()
            }
        } else {
            sheet.showWindow(nil)
        }
    }

    @objc private func runAIAutoPlanCategories() {
        guard isAIConfiguredAndReady() else {
            statusLabel.textColor = .systemOrange
            statusLabel.stringValue = L("请先在顶部工具栏「AI 助手」开启开关并配置 API Key 或本地模型", "Enable \"AI Assistant\" in the toolbar and configure an API Key or local model first")
            return
        }
        cancelCurrentWork()
        let flag = CancelFlagBox()
        activeCancelFlag = flag
        let epoch = runEpoch
        let dir = targetDirectory
        let cfg = AIAgentConfig.load()
        let existingCats = sortedRefSummary.categories
        summaryLabel.stringValue = ""
        setBusy(true)
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        statusLabel.textColor = .secondaryLabelColor
        let aiStartTime = Date()
        let aiMsgBox = SmartClassifyStringBox(L("正在连接 \(cfg.model) 分析画面元素…", "Connecting to \(cfg.model) to analyze visual elements…"))
        statusLabel.stringValue = L("\(aiMsgBox.get()) · 已连接 0s（可随时点「停止」取消）", "\(aiMsgBox.get()) · Connected 0s (click \"Stop\" anytime)")

        let updateStatus: @Sendable (String) -> Void = { [weak self] msg in
            aiMsgBox.set(msg)
            Task { @MainActor [weak self] in
                guard let self, self.runEpoch == epoch, !flag.isCancelled() else { return }
                let elapsed = Int(Date().timeIntervalSince(aiStartTime))
                self.statusLabel.stringValue = L("\(msg) · 已连接 \(Self.formatAIElapsed(elapsed))（可随时点「停止」取消）", "\(msg) · Connected \(Self.formatAIElapsed(elapsed)) (click \"Stop\" anytime)")
            }
        }
        activeTask = Task { [weak self] in
            let ticker = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled, let self, self.runEpoch == epoch, !flag.isCancelled() else { break }
                    let elapsed = Int(Date().timeIntervalSince(aiStartTime))
                    self.statusLabel.stringValue = L("\(aiMsgBox.get()) · 已连接 \(Self.formatAIElapsed(elapsed))（可随时点「停止」取消）", "\(aiMsgBox.get()) · Connected \(Self.formatAIElapsed(elapsed)) (click \"Stop\" anytime)")
                }
            }
            defer { ticker.cancel() }
            do {
                let res = try await AIAgentOrchestrator.shared.autoPlanVisionCategoriesDetailed(
                    for: dir,
                    config: cfg,
                    existingCategories: existingCats,
                    sampleCount: 24,
                    onStatusUpdate: updateStatus
                )
                ticker.cancel()
                await MainActor.run { [weak self] in
                    guard let self, self.runEpoch == epoch, !flag.isCancelled() else { return }
                    let merged = SmartClassifyRuleSet.merged(base: self.ruleSet, aiGenerated: res.ruleSet)
                    self.ruleSet = merged
                    try? VisionAddonBridge.saveDirectoryRuleSet(merged, for: dir)
                    self.lastAIAnalysisNote = res.summary
                    self.progressBar.stopAnimation(nil)
                    self.progressBar.isIndeterminate = false
                    self.progressBar.doubleValue = 100
                    self.setBusy(false)
                    self.statusLabel.textColor = .systemGreen
                    let elapsedText = Self.formatAIElapsed(Int(Date().timeIntervalSince(aiStartTime)))
                    self.statusLabel.stringValue = res.summary.isEmpty
                        ? L("已生成并自动保存 \(merged.categories.count) 个分类（耗时 \(elapsedText)，可点「② 规则」核对或直接「③ 识别预览」）", "Generated and saved \(merged.categories.count) categories (\(elapsedText); review in \"② Rules\" or run \"③ Preview\")")
                        : L("\(res.summary)（已自动保存 · 耗时 \(elapsedText)）", "\(res.summary) (auto-saved · \(elapsedText))")
                    self.refreshStateUI()
                    self.presentAIAnalysisResultAlert(res)
                }
            } catch {
                ticker.cancel()
                await MainActor.run { [weak self] in
                    guard let self, self.runEpoch == epoch, !flag.isCancelled() else { return }
                    self.progressBar.stopAnimation(nil)
                    self.progressBar.isIndeterminate = false
                    self.setBusy(false)
                    self.statusLabel.textColor = .systemOrange
                    self.statusLabel.stringValue = L("AI 元素分析失败：\(error.localizedDescription)", "AI visual analysis failed: \(error.localizedDescription)")
                    self.refreshStateUI()
                }
            }
        }
    }

    private func presentAIAnalysisResultAlert(_ res: AIAgentOrchestrator.SmartClassifyAIPlanResult) {
        let alert = NSAlert()
        alert.messageText = L("AI 元素分析完成（\(res.ruleSet.categories.count) 类）", "AI Visual Analysis Complete (\(res.ruleSet.categories.count) categories)")
        var lines: [String] = []
        if !res.summary.isEmpty {
            lines.append(res.summary)
        }
        if !res.detectedElements.isEmpty {
            lines.append(L("识别到元素：\(res.detectedElements.joined(separator: "、"))", "Detected elements: \(res.detectedElements.joined(separator: ", "))"))
        }
        if !res.conflicts.isEmpty {
            lines.append(L("\n与已有分类的重叠/复用：\n", "\nOverlap / reuse with existing categories:\n") + res.conflicts.map { "• \($0)" }.joined(separator: "\n"))
        }
        let movable = res.folderSuggestions.filter(\.requiresDiskMove)
        if !res.folderSuggestions.isEmpty {
            let formatted = res.folderSuggestions.map { s -> String in
                let badge: String
                switch s.normalizedAction {
                case "merge": badge = L("合并目录", "Merge Folder")
                case "reparent": badge = L("归位大类", "Move Under Category")
                default: badge = L("转正为规则", "Promote to Rule")
                }
                let arrow = s.sourcePath.isEmpty || s.sourcePath == s.targetPath ? s.targetPath : "\(s.sourcePath) → \(s.targetPath)"
                let reasonSuffix = s.reason.isEmpty ? "" : "（\(s.reason)）"
                return "• [\(badge)] \(arrow)\(reasonSuffix)"
            }
            lines.append(L("\n目录整理建议（针对随手建/重复文件夹）：\n", "\nFolder cleanup suggestions (ad-hoc / duplicate folders):\n") + formatted.joined(separator: "\n"))
        }
        lines.append(L("\n已自动保存到本目录规则（下次打开自动沿用）；如需查看、微调或手动合并分类，可点击「② 规则…」。", "\nAuto-saved for this folder (reused automatically next time); click \"② Rules…\" to edit or merge categories."))
        alert.informativeText = lines.joined(separator: "\n")

        if !movable.isEmpty {
            alert.addButton(withTitle: L("应用目录整理建议 (\(movable.count) 项)", "Apply Folder Suggestions (\(movable.count))"))
            alert.addButton(withTitle: L("仅保留规则", "Keep Rules Only"))
        } else {
            alert.addButton(withTitle: L("好的", "OK"))
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, !movable.isEmpty, resp == .alertFirstButtonReturn else { return }
            do {
                let result = try VisionAddonBridge.executeFolderConsolidation(
                    suggestions: res.folderSuggestions,
                    in: self.targetDirectory,
                    ruleSet: self.ruleSet
                )
                self.ruleSet = result.updatedRuleSet
                try? VisionAddonBridge.saveDirectoryRuleSet(result.updatedRuleSet, for: self.targetDirectory)
                _ = VisionAddonBridge.reconcileRemovedDiskFolders(in: self.targetDirectory, ruleSet: self.ruleSet)
                self.invalidateCategoryOptionsCache()
                self.refreshStateUI()
                self.statusLabel.textColor = .systemGreen
                self.statusLabel.stringValue = L("已整理 \(result.appliedCount) 个目录（安全移动 \(result.movedFiles) 个文件），规则与画风记忆已同步", "Organized \(result.appliedCount) folders (moved \(result.movedFiles) files safely); rules & style memory synced")
            } catch {
                self.statusLabel.textColor = .systemOrange
                self.statusLabel.stringValue = L("目录整理失败：\(error.localizedDescription)", "Folder organization failed: \(error.localizedDescription)")
            }
        }

        if let parent = self.window {
            alert.beginSheetModal(for: parent, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    @objc private func openModelManager() {
        if let parent = self.window, parent.attachedSheet != nil {
            parent.attachedSheet?.makeKeyAndOrderFront(nil)
            return
        }
        let sheet = VisionModelManagerSheet { [weak self] message in
            guard let self else { return }
            self.refreshStateUI()
            if let message, !message.isEmpty {
                self.statusLabel.textColor = .secondaryLabelColor
                self.statusLabel.stringValue = message
            }
        }
        self.modelManagerSheet = sheet
        if let parent = self.window, let child = sheet.window {
            parent.beginSheet(child) { [weak self] _ in
                self?.modelManagerSheet = nil
                self?.refreshStateUI()
            }
        } else {
            sheet.showWindow(nil)
        }
    }

    @objc private func cancelButtonClicked() {
        cancelFromStatusBar()
    }

    @objc private func resumeFromCheckpoint() {
        let autoMove = checkpointSummary?.autoExecuteMove ?? false
        // 若断点已完成当前目录的全部图片识别且非自动移动，直接 0ms 秒级恢复结果表，绝不从头重跑
        if !autoMove, let cp = VisionAddonBridge.loadCheckpoint(in: targetDirectory), !cp.completedPlanItems.isEmpty {
            let currentURLs = SmartImageFeatureExtractor.collectImageURLs(in: targetDirectory)
            var byCanonical: [String: SmartClassifyPlanItem] = [:]
            byCanonical.reserveCapacity(cp.completedPlanItems.count)
            for item in cp.completedPlanItems {
                let canonical = URL(fileURLWithPath: item.sourcePath).resolvingSymlinksInPath().standardizedFileURL.path
                byCanonical[canonical] = item
            }
            let restored: [SmartClassifyPlanItem] = currentURLs.compactMap {
                byCanonical[$0.resolvingSymlinksInPath().standardizedFileURL.path]
            }
            if !restored.isEmpty && restored.count == currentURLs.count {
                if let savedRules = cp.savedRuleSet {
                    self.ruleSet = savedRules
                }
                self.planItems = restored
                self.movedPaths.removeAll()
                self.movedDestinationBySource.removeAll()
                self.manuallyEditedPaths.removeAll()
                self.rebuildDisplayedIndices()
                self.progressBar.isIndeterminate = false
                self.progressBar.doubleValue = 100
                let cats = Set(restored.map(\.categoryPath)).count
                let reviewCount = restored.filter { $0.categoryPath == self.ruleSet.reviewCategory || $0.route == .review }.count
                self.summaryLabel.stringValue = L("共 \(restored.count) 张 · \(cats) 类 · 待复核 \(reviewCount) · 断点秒级恢复", "\(restored.count) images · \(cats) cats · \(reviewCount) review · restored from checkpoint")
                self.statusLabel.textColor = .systemGreen
                self.statusLabel.stringValue = L("已秒级恢复上次 \(restored.count) 张识别结果，确认无误后点击「④ 确认移动」", "Restored \(restored.count) results from checkpoint; click \"④ Move Files\" when ready")
                self.refreshStateUI()
                return
            }
        }
        runClassificationPipeline(autoExecuteMove: autoMove, useCheckpoint: true, allowAutoAIPlan: false)
    }

    @objc private func discardCheckpoint() {
        VisionAddonBridge.deleteCheckpoint(in: targetDirectory)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = L("已清理断点记录", "Checkpoint cleared")
        refreshStateUI()
    }

    @objc private func pickTargetDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = targetDirectory
        if panel.runModal() == .OK, let url = panel.url {
            targetDirectory = url
            ruleSet = Self.loadPersistedRuleSet(for: url)
            planItems = []
            displayedIndices = []
            manuallyEditedPaths.removeAll()
            movedPaths.removeAll()
            movedDestinationBySource.removeAll()
            tableView.reloadData()
            summaryLabel.stringValue = ""
            statusLabel.stringValue = L("就绪", "Ready")
            reconcileGhostRulesIfNeeded()
            refreshStateUI()
        }
    }

    @objc private func importLocalVisionAddon() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = L("请选择已包含 models/ 和 .venv/ 的视觉引擎目录", "Select a vision engine directory containing models/ and .venv/")
        if panel.runModal() == .OK, let url = panel.url {
            do {
                _ = try VisionAddonBridge.importFromLocalEngine(sourceDirectory: url)
                statusLabel.textColor = .systemGreen
                statusLabel.stringValue = L("已接入本地离线 GPU 模型引擎", "Linked local offline GPU vision engine")
                refreshStateUI()
            } catch {
                statusLabel.textColor = .systemRed
                statusLabel.stringValue = L("接入失败：\(error.localizedDescription)", "Failed to link engine: \(error.localizedDescription)")
            }
        }
    }

    @objc private func uninstallVisionAddon() {
        let alert = NSAlert()
        alert.messageText = L("卸载离线 GPU 视觉插件？", "Uninstall Offline GPU Vision Engine?")
        alert.informativeText = L("仅删除 Prism 插件目录，不影响原始图片和内置 macOS 原生视觉。", "Deletes only the Prism engine folder; your images and built-in macOS Native Vision are untouched.")
        alert.addButton(withTitle: L("卸载", "Uninstall"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            do {
                try VisionAddonBridge.uninstallAddon()
                statusLabel.textColor = .secondaryLabelColor
                statusLabel.stringValue = L("已卸载 GPU 插件，切回内置原生视觉", "Uninstalled GPU engine; switched back to Native Vision")
                refreshStateUI()
            } catch {
                statusLabel.textColor = .systemRed
                statusLabel.stringValue = L("卸载失败：\(error.localizedDescription)", "Uninstall failed: \(error.localizedDescription)")
            }
        }
    }

    @objc private func learnPrototypesFromFolder() {
        let alert = NSAlert()
        alert.messageText = L("参考学习模式（支持后台运行）", "Reference Learning Mode (Runs in Background)")
        alert.informativeText = L("学完后视觉记忆仅占百 KB（prototypes.npz），你可以随时把样本图移走归档。请选择本次学习方式：", "Learned visual memory takes only a few hundred KB (prototypes.npz), so you can archive sample images afterward. Choose a learning mode:")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 410, height: 56)

        let modePopup = NSPopUpButton(frame: NSRect(x: 0, y: 30, width: 410, height: 24), pullsDown: false)
        modePopup.addItems(withTitles: VisionLearnMode.allCases.map(\.displayTitle))
        modePopup.selectItem(at: 0)

        let syncRulesCheck = NSButton(checkboxWithTitle: L("同时按一级/二级目录名同步本目录分类规则（作为后续元素分段基准）", "Also sync folder rules from Level 1/2 subfolder names"), target: nil, action: nil)
        syncRulesCheck.state = .on
        stack.addArrangedSubview(modePopup)
        stack.addArrangedSubview(syncRulesCheck)
        alert.accessoryView = stack
        alert.addButton(withTitle: L("直接学习当前目录", "Learn Current Folder"))
        alert.addButton(withTitle: L("选择其他样本目录…", "Choose Another Sample Folder…"))
        alert.addButton(withTitle: L("取消", "Cancel"))

        let handleChoice: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self else { return }
            let mode = VisionLearnMode.allCases[max(0, min(modePopup.indexOfSelectedItem, VisionLearnMode.allCases.count - 1))]
            let syncRules = (syncRulesCheck.state == .on)
            if resp == .alertFirstButtonReturn {
                self.runLearnPrototypes(from: self.targetDirectory, mode: mode, syncDirectoryRules: syncRules)
            } else if resp == .alertSecondButtonReturn {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.directoryURL = self.targetDirectory
                panel.message = L("选择已按一级/二级目录分好类的样本根目录", "Choose a sample root folder organized into Level 1/2 subfolders")
                let handleDir: (NSApplication.ModalResponse) -> Void = { [weak self] pResp in
                    guard let self, pResp == .OK, let sortedRoot = panel.url else { return }
                    self.runLearnPrototypes(from: sortedRoot, mode: mode, syncDirectoryRules: syncRules)
                }
                if let win = self.window {
                    panel.beginSheetModal(for: win, completionHandler: handleDir)
                } else {
                    handleDir(panel.runModal())
                }
            }
        }

        if let win = self.window {
            alert.beginSheetModal(for: win, completionHandler: handleChoice)
        } else {
            handleChoice(alert.runModal())
        }
    }

    private func runLearnPrototypes(from sortedRoot: URL, mode: VisionLearnMode = .overwrite, syncDirectoryRules: Bool = true) {
        cancelCurrentWork()
        let flag = CancelFlagBox()
        activeCancelFlag = flag
        if let oldCompletedID = lastCompletedStatusTaskID {
            StatusBarTaskItem.dismiss(id: oldCompletedID)
            SmartClassifyBackgroundManager.shared.unregister(taskID: oldCompletedID)
            lastCompletedStatusTaskID = nil
        }
        let epoch = runEpoch
        let taskID = "smart-classify-learn-\(UUID().uuidString.prefix(8))"
        activeStatusTaskID = taskID
        SmartClassifyBackgroundManager.shared.register(taskID: taskID, sheet: self)
        let modeTitle = mode == .incremental ? L("增量融合学习", "Incremental Merge Learning") : L("覆盖式参考学习", "Overwrite Reference Learning")

        summaryLabel.stringValue = ""
        setBusy(true)
        progressBar.isIndeterminate = false
        progressBar.doubleValue = 0
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = L("正在后台执行\(modeTitle)…", "Running \(modeTitle) in background…")
        StatusBarTaskItem.post(StatusBarTaskItem(
            id: taskID, kind: L("参考学习", "Reference Learning"), title: modeTitle, detail: L("\(sortedRoot.lastPathComponent) · 后台运行中", "\(sortedRoot.lastPathComponent) · Running in background"),
            fraction: 0, isFinished: false, canCancel: true, canOpenWindow: true
        ))

        let token = ToolLocator.ProcessCancelToken()
        activeCancelToken = token
        let tracker = ProgressRateTracker()
        let reportLearnProgress: @Sendable (Int, Int, String) -> Void = { [weak self] done, total, desc in
            let formatted = tracker.format(done: done, total: total, desc: desc)
            Task { @MainActor [weak self] in
                guard let self, self.runEpoch == epoch, self.activeStatusTaskID == taskID, !flag.isCancelled() else { return }
                if total > 0 {
                    let frac = Double(done) / Double(total)
                    self.progressBar.doubleValue = frac * 100.0
                    StatusBarTaskItem.post(StatusBarTaskItem(
                        id: taskID, kind: L("参考学习", "Reference Learning"), title: modeTitle, detail: formatted.shortRate,
                        completed: done, total: total, fraction: frac,
                        isFinished: false, canCancel: true, canOpenWindow: true
                    ))
                }
                self.statusLabel.stringValue = formatted.statusLine
            }
        }

        let targetDir = self.targetDirectory
        let baseRules = self.ruleSet
        let perfProfile = selectedPerformanceProfile()
        activeTask = Task.detached(priority: .userInitiated) {
            let res = VisionAddonBridge.learnPrototypes(
                fromSortedRoot: sortedRoot,
                mode: mode,
                performanceProfile: perfProfile,
                cancelToken: token,
                onProgress: reportLearnProgress
            )
            let learnedFolders = VisionAddonBridge.listAllSubfoldersInventory(in: sortedRoot)
                .filter { $0.imageCount > 0 }
                .map(\.relativePath)
            let syncedRules: SmartClassifyRuleSet? = (res.ok && syncDirectoryRules && !learnedFolders.isEmpty && !flag.isCancelled() && !token.isCancelled)
                ? VisionAddonBridge.syncRuleSet(fromSortedFolderNames: learnedFolders, base: baseRules, overwrite: mode == .overwrite)
                : nil
            if let syncedRules, !flag.isCancelled(), !token.isCancelled {
                try? VisionAddonBridge.saveDirectoryRuleSet(syncedRules, for: targetDir)
            }
            await MainActor.run { [weak self] in
                guard let self, self.runEpoch == epoch, self.activeStatusTaskID == taskID, !flag.isCancelled() else { return }
                let wasHiddenOrInactive = self.isTuckedInStatusBar || !(self.window?.isVisible ?? false) || !NSApp.isActive
                if let syncedRules {
                    self.ruleSet = syncedRules
                    self.invalidateCategoryOptionsCache()
                }
                self.activeStatusTaskID = nil
                self.progressBar.doubleValue = res.ok ? 100 : 0
                self.statusLabel.textColor = res.ok ? .systemGreen : .systemOrange
                let syncSuffix = (syncedRules != nil) ? L("（已同步 \(syncedRules!.categories.count) 条目录规则）", " (synced \(syncedRules!.categories.count) folder rules)") : ""
                self.statusLabel.stringValue = res.message + syncSuffix
                self.setBusy(false)
                StatusBarTaskItem.post(StatusBarTaskItem(
                    id: taskID, kind: L("参考学习", "Reference Learning"), title: modeTitle,
                    detail: res.ok ? L("已完成（\(res.classes) 类 / \(res.totalPrototypes) 原型）", "Done (\(res.classes) classes / \(res.totalPrototypes) prototypes)") : L("学习失败", "Learning Failed"),
                    completed: res.totalImages, total: res.totalImages,
                    fraction: 1.0, isFinished: true, canOpenWindow: true,
                    keepUntilDismissed: wasHiddenOrInactive,
                    tone: res.ok ? .success : .warning
                ))
                if wasHiddenOrInactive {
                    self.lastCompletedStatusTaskID = taskID
                    self.deliverCompletionNotification(
                        title: res.ok ? L("\(modeTitle)完成", "\(modeTitle) Complete") : L("\(modeTitle)失败", "\(modeTitle) Failed"),
                        body: res.message + syncSuffix
                    )
                } else {
                    SmartClassifyBackgroundManager.shared.unregister(taskID: taskID)
                }
                self.refreshStateUI()
            }
        }
    }

    @objc private func runDryRunPreview() {
        runClassificationPipeline(autoExecuteMove: false, useCheckpoint: true, allowAutoAIPlan: false)
    }

    @objc private func runOneClickAutoClassify() {
        let shouldAIPlan = autoAIPlanCheckbox.isEnabled && autoAIPlanCheckbox.state == .on
        runClassificationPipeline(autoExecuteMove: true, useCheckpoint: true, allowAutoAIPlan: shouldAIPlan)
    }

    private func runClassificationPipeline(autoExecuteMove: Bool, useCheckpoint: Bool, allowAutoAIPlan: Bool) {
        cancelCurrentWork()
        let flag = CancelFlagBox()
        activeCancelFlag = flag
        manuallyEditedPaths.removeAll()
        movedPaths.removeAll()
        movedDestinationBySource.removeAll()

        let dir = targetDirectory
        let initialRules = ruleSet
        let existingCats = sortedRefSummary.categories
        let mode = SmartClassifyMode(rawValue: modePopup.selectedItem?.title ?? "") ?? .coreOnly
        let accuracy = SmartOCRAccuracy(rawValue: ocrPopup.selectedItem?.title ?? "") ?? .accurate
        let perfProfile = selectedPerformanceProfile()
        let useAutoReference = autoReferenceCheckbox.isEnabled && autoReferenceCheckbox.state == .on
        let epoch = runEpoch
        let token = ToolLocator.ProcessCancelToken()
        activeCancelToken = token
        if let oldCompletedID = lastCompletedStatusTaskID {
            StatusBarTaskItem.dismiss(id: oldCompletedID)
            SmartClassifyBackgroundManager.shared.unregister(taskID: oldCompletedID)
            lastCompletedStatusTaskID = nil
        }
        let taskID = "smart-classify-\(UUID().uuidString.prefix(8))"
        activeStatusTaskID = taskID
        SmartClassifyBackgroundManager.shared.register(taskID: taskID, sheet: self)
        let taskTitle = autoExecuteMove ? L("一键运行全部", "Run All") : L("视觉分类预览", "Vision Classify Preview")
        let rateTracker = ProgressRateTracker()
        let aiConfig = AIAgentConfig.load()

        summaryLabel.stringValue = ""
        setBusy(true)
        progressBar.isIndeterminate = false
        progressBar.doubleValue = 0
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = autoExecuteMove ? L("正在执行流水线…", "Running pipeline…") : L("正在离线扫描图片…", "Scanning images offline…")

        StatusBarTaskItem.post(StatusBarTaskItem(
            id: taskID, kind: L("视觉分类", "Vision Classify"), title: taskTitle, detail: L("\(dir.lastPathComponent) · 单击打开窗口", "\(dir.lastPathComponent) · Click to open window"),
            fraction: 0, isFinished: false, canCancel: true, canOpenWindow: true
        ))

        final class FallbackBox: @unchecked Sendable {
            private let lock = NSLock()
            private var text: String?
            func set(_ v: String) { lock.lock(); text = v; lock.unlock() }
            func get() -> String? { lock.lock(); defer { lock.unlock() }; return text }
        }
        let fallbackBox = FallbackBox()

        let reportProgress: @Sendable (Int, Int, String) -> Void = { [weak self] done, total, desc in
            let formatted = rateTracker.format(done: done, total: total, desc: desc)
            Task { @MainActor [weak self] in
                guard let self, self.runEpoch == epoch, self.activeStatusTaskID == taskID, !flag.isCancelled() else { return }
                if total > 0 {
                    let frac = Double(done) / Double(total)
                    self.progressBar.doubleValue = frac * 100.0
                    StatusBarTaskItem.post(StatusBarTaskItem(
                        id: taskID, kind: L("视觉分类", "Vision Classify"), title: taskTitle, detail: formatted.shortRate,
                        completed: done, total: total,
                        fraction: frac,
                        isFinished: false, canCancel: true, canOpenWindow: true
                    ))
                } else {
                    StatusBarTaskItem.post(StatusBarTaskItem(
                        id: taskID, kind: L("视觉分类", "Vision Classify"), title: taskTitle, detail: formatted.shortRate,
                        fraction: self.progressBar.doubleValue / 100.0,
                        isFinished: false, canCancel: true, canOpenWindow: true
                    ))
                }
                self.statusLabel.stringValue = formatted.statusLine
            }
        }

        let startTime = Date()
        activeTask = Task.detached(priority: .userInitiated) {
            var activeRules = initialRules
            var refNote: String? = nil

            // 步骤 1：若开启「AI 辅助定类」，自动分析元素并与已有分类比对冲突（内部临时拼图用完即删；显示实时连接计时，支持随时停止）
            if allowAutoAIPlan {
                let aiStepStart = Date()
                let stepMsgBox = SmartClassifyStringBox(L("正在连接 \(aiConfig.model) 分析画面元素…", "Connecting to \(aiConfig.model) to analyze visual elements…"))
                let aiTicker = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        let elapsed = Int(Date().timeIntervalSince(aiStepStart))
                        if let self, self.runEpoch == epoch, self.activeStatusTaskID == taskID, !flag.isCancelled() {
                            let t = Self.formatAIElapsed(elapsed)
                            self.statusLabel.stringValue = L("\(stepMsgBox.get()) · 已连接 \(t)（可随时点「停止」取消）", "\(stepMsgBox.get()) · Connected \(t) (click \"Stop\" anytime)")
                            StatusBarTaskItem.post(StatusBarTaskItem(
                                id: taskID, kind: L("视觉分类", "Vision Classify"), title: taskTitle, detail: L("AI 连接中 \(t)", "AI Connecting \(t)"),
                                fraction: 0.05, isFinished: false, canCancel: true, canOpenWindow: true
                            ))
                        } else {
                            break
                        }
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                }
                defer { aiTicker.cancel() }
                do {
                    let aiRes = try await AIAgentOrchestrator.shared.autoPlanVisionCategoriesDetailed(
                        for: dir,
                        config: aiConfig,
                        existingCategories: existingCats,
                        sampleCount: 24,
                        onStatusUpdate: { msg in
                            stepMsgBox.set(msg)
                            Task { @MainActor [weak self] in
                                guard let self, self.runEpoch == epoch, self.activeStatusTaskID == taskID, !flag.isCancelled() else { return }
                                let t = Self.formatAIElapsed(Int(Date().timeIntervalSince(aiStepStart)))
                                self.statusLabel.stringValue = L("\(msg) · 已连接 \(t)（可随时点「停止」取消）", "\(msg) · Connected \(t) (click \"Stop\" anytime)")
                                StatusBarTaskItem.post(StatusBarTaskItem(
                                    id: taskID, kind: L("视觉分类", "Vision Classify"), title: taskTitle, detail: L("AI 连接中 \(t)", "AI Connecting \(t)"),
                                    fraction: 0.05, isFinished: false, canCancel: true, canOpenWindow: true
                                ))
                            }
                        }
                    )
                    aiTicker.cancel()
                    if flag.isCancelled() || token.isCancelled { return }
                    let mergedRules = SmartClassifyRuleSet.merged(base: initialRules, aiGenerated: aiRes.ruleSet)
                    try? VisionAddonBridge.saveDirectoryRuleSet(mergedRules, for: dir)
                    activeRules = mergedRules
                    refNote = aiRes.conflicts.isEmpty
                        ? L("AI 规划 \(aiRes.ruleSet.categories.count) 类（合并后 \(mergedRules.categories.count) 类）", "AI planned \(aiRes.ruleSet.categories.count) cats (\(mergedRules.categories.count) after merge)")
                        : L("AI 规划 \(aiRes.ruleSet.categories.count) 类（复用 \(aiRes.conflicts.count) 处 · 共 \(mergedRules.categories.count) 类）", "AI planned \(aiRes.ruleSet.categories.count) cats (reused \(aiRes.conflicts.count) · \(mergedRules.categories.count) total)")
                    await MainActor.run { [weak self] in
                        guard let self, self.runEpoch == epoch, !flag.isCancelled() else { return }
                        self.ruleSet = mergedRules
                        self.lastAIAnalysisNote = aiRes.summary
                    }
                } catch {
                    aiTicker.cancel()
                    if flag.isCancelled() || token.isCancelled { return }
                    refNote = L("AI 跳过（使用本地规则）", "AI skipped (using local rules)")
                }
            }

            // 步骤 2：若有已分类子目录，增量更新画风记忆（复用单图缓存）
            if useAutoReference && mode != .coreOnly {
                let check = VisionAddonBridge.needsReferenceRefresh(for: dir)
                if check.summary.hasReferences {
                    if check.needsRefresh {
                        let learnRes = VisionAddonBridge.learnPrototypes(
                            fromSortedRoot: dir,
                            performanceProfile: perfProfile,
                            cancelToken: token,
                            onProgress: reportProgress
                        )
                        if flag.isCancelled() || token.isCancelled { return }
                        if learnRes.ok {
                            let cacheBadge = Self.extractLearnCacheBadge(from: learnRes.message) ?? L("记忆已增量更新", "Memory updated incrementally")
                            refNote = (refNote.map { "\($0) · " } ?? "") + cacheBadge
                        }
                    } else {
                        refNote = (refNote.map { "\($0) · " } ?? "") + L("复用已有记忆", "Reused existing memory")
                    }
                }
            }

            if flag.isCancelled() || token.isCancelled { return }

            // 步骤 3：离线识别
            let items = VisionAddonBridge.classifyDirectory(
                targetDirectory: dir,
                ruleSet: activeRules,
                mode: mode,
                ocrAccuracy: accuracy,
                performanceProfile: perfProfile,
                useCheckpoint: useCheckpoint,
                autoExecuteMoveHint: autoExecuteMove,
                cancelToken: token,
                isCancelled: { flag.isCancelled() },
                onProgress: reportProgress,
                onFallback: { reason in
                    fallbackBox.set(reason)
                }
            )
            if flag.isCancelled() || token.isCancelled { return }

            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let avgRate = Double(items.count) / elapsed
            let fallbackReason = fallbackBox.get()
            let finalRefNote = refNote

            // 步骤 4：一键运行全部时直接安全移动，并在表格中保留移动结果（标记「已移动」）
            if autoExecuteMove && !items.isEmpty {
                do {
                    let execRes = try SmartClassifyExecutor.execute(
                        plan: items, baseDirectory: dir, ruleSet: activeRules, dryRun: false, elapsedSeconds: elapsed
                    )
                    VisionAddonBridge.deleteCheckpoint(in: dir)
                    let dstMap = Self.loadMoveDestinationMap(from: execRes.moveLogPath)
                    let movedSet = Set(dstMap.keys)
                    await MainActor.run { [weak self] in
                        guard let self, self.runEpoch == epoch, self.activeStatusTaskID == taskID, !flag.isCancelled() else { return }
                        let wasHiddenOrInactive = self.isTuckedInStatusBar || !(self.window?.isVisible ?? false) || !NSApp.isActive
                        let detailText = String(format: L("已完成 · 已移动 %d 张 · %.1f 张/秒", "Done · Moved %d imgs · %.1f imgs/s"), execRes.movedCount, avgRate)
                        StatusBarTaskItem.post(StatusBarTaskItem(
                            id: taskID, kind: L("视觉分类", "Vision Classify"), title: taskTitle,
                            detail: detailText,
                            completed: execRes.movedCount, total: execRes.movedCount,
                            fraction: 1.0, isFinished: true, canOpenWindow: true,
                            keepUntilDismissed: wasHiddenOrInactive
                        ))
                        self.activeStatusTaskID = nil
                        self.planItems = items
                        self.movedPaths = movedSet
                        self.movedDestinationBySource = dstMap
                        self.manuallyEditedPaths.removeAll()
                        self.rebuildDisplayedIndices()
                        self.progressBar.doubleValue = 100
                        self.setBusy(false)
                        if wasHiddenOrInactive {
                            self.lastCompletedStatusTaskID = taskID
                            self.deliverCompletionNotification(
                                title: L("视觉分类已完成", "Vision Classification Complete"),
                                body: L("\(dir.lastPathComponent)：已整理移动 \(execRes.movedCount) 张图片（\(execRes.categoryCounts.count) 类），点击 Prism 状态栏绿色胶囊可查看结果", "\(dir.lastPathComponent): moved \(execRes.movedCount) images (\(execRes.categoryCounts.count) cats). Click the green pill in the status bar to review")
                            )
                        } else {
                            SmartClassifyBackgroundManager.shared.unregister(taskID: taskID)
                        }
                        self.refreshStateUI()
                        let refSuffix = finalRefNote.map { " · \($0)" } ?? ""
                        self.summaryLabel.stringValue = String(
                            format: L("已移动 %d 张 · %d 类 · 待复核 %d · %.1f 张/秒%@", "Moved %d · %d cats · %d review · %.1f imgs/s%@"),
                            execRes.movedCount, execRes.categoryCounts.count, execRes.reviewCount, avgRate, refSuffix
                        )
                        self.statusLabel.textColor = .systemGreen
                        self.statusLabel.stringValue = L("全部完成（移动结果已保留在下方列表，随时可点「还原」）", "All done (results kept below; click \"Undo Move\" anytime)")
                        self.onComplete()
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, self.runEpoch == epoch, self.activeStatusTaskID == taskID, !flag.isCancelled() else { return }
                        let wasHiddenOrInactive = self.isTuckedInStatusBar || !(self.window?.isVisible ?? false) || !NSApp.isActive
                        StatusBarTaskItem.post(StatusBarTaskItem(
                            id: taskID, kind: L("视觉分类", "Vision Classify"), title: taskTitle, detail: L("移动失败", "Move Failed"),
                            fraction: 1.0, isFinished: true, canOpenWindow: true,
                            keepUntilDismissed: wasHiddenOrInactive, tone: .warning
                        ))
                        self.activeStatusTaskID = nil
                        self.setBusy(false)
                        if wasHiddenOrInactive {
                            self.lastCompletedStatusTaskID = taskID
                            self.deliverCompletionNotification(
                                title: L("视觉分类移动失败", "Vision Classify Move Failed"),
                                body: "\(dir.lastPathComponent)：\(error.localizedDescription)"
                            )
                        } else {
                            SmartClassifyBackgroundManager.shared.unregister(taskID: taskID)
                        }
                        self.statusLabel.textColor = .systemRed
                        self.statusLabel.stringValue = L("移动失败：\(error.localizedDescription)", "Move failed: \(error.localizedDescription)")
                    }
                }
                return
            }

            let execPreview = try? SmartClassifyExecutor.execute(
                plan: items, baseDirectory: dir, ruleSet: activeRules, dryRun: true, elapsedSeconds: elapsed
            )

            await MainActor.run { [weak self] in
                guard let self, self.runEpoch == epoch, self.activeStatusTaskID == taskID, !flag.isCancelled() else { return }
                let wasHiddenOrInactive = self.isTuckedInStatusBar || !(self.window?.isVisible ?? false) || !NSApp.isActive
                let detailText = String(format: L("已完成 (%d 张 · %.1f 张/秒)", "Done (%d imgs · %.1f imgs/s)"), items.count, avgRate)
                StatusBarTaskItem.post(StatusBarTaskItem(
                    id: taskID, kind: L("视觉分类", "Vision Classify"), title: taskTitle,
                    detail: detailText,
                    completed: items.count, total: items.count,
                    fraction: 1.0, isFinished: true, canOpenWindow: true,
                    keepUntilDismissed: wasHiddenOrInactive
                ))
                self.activeStatusTaskID = nil
                self.planItems = items
                self.movedPaths.removeAll()
                self.movedDestinationBySource.removeAll()
                self.rebuildDisplayedIndices()
                self.progressBar.doubleValue = 100
                self.setBusy(false)
                let reviewCount = execPreview?.reviewCount ?? 0
                let cats = execPreview?.categoryCounts.count ?? 0
                if wasHiddenOrInactive {
                    self.lastCompletedStatusTaskID = taskID
                    self.deliverCompletionNotification(
                        title: L("视觉分类识别完成", "Vision Scan Complete"),
                        body: L("\(dir.lastPathComponent)：共识别 \(items.count) 张（\(cats) 类，待复核 \(reviewCount)），点击底部绿色胶囊或重新打开面板查看", "\(dir.lastPathComponent): classified \(items.count) images (\(cats) cats, \(reviewCount) review). Click the green pill or reopen to inspect")
                    )
                } else {
                    SmartClassifyBackgroundManager.shared.unregister(taskID: taskID)
                }
                self.refreshStateUI()
                let refSuffix = finalRefNote.map { " · \($0)" } ?? ""
                self.summaryLabel.stringValue = String(
                    format: L("共 %d 张 · %d 类 · 待复核 %d · %.1f 张/秒%@", "%d imgs · %d cats · %d review · %.1f imgs/s%@"),
                    items.count, cats, reviewCount, avgRate, refSuffix
                )
                if let fb = fallbackReason, !fb.isEmpty {
                    self.statusLabel.textColor = .systemOrange
                    self.statusLabel.stringValue = L("GPU 插件已降级为原生视觉（\(fb)）", "GPU engine fell back to Native Vision (\(fb))")
                } else {
                    self.statusLabel.textColor = .secondaryLabelColor
                    self.statusLabel.stringValue = items.isEmpty
                        ? L("当前目录根目录没有待整理的散图", "No loose images found in the root folder")
                        : L("预览就绪：确认无误后点击「④ 确认移动」", "Preview ready: click \"④ Move Files\" when confirmed")
                }
            }
        }
    }

    /// 后台完成提醒：播放提示音、Dock 弹跳并发送 macOS 系统横幅通知（无阻塞）
    private func deliverCompletionNotification(title: String, body: String) {
        NSSound(named: NSSound.Name("Glass"))?.play()
        NSApp.requestUserAttention(.informationalRequest)
        let script = "on run argv\n display notification (item 1 of argv) with title \"Prism\" subtitle (item 2 of argv)\nend run"
        Task.detached(priority: .utility) {
            _ = ToolLocator.run(
                executable: "/usr/bin/osascript",
                arguments: ["-e", script, "--", body, title],
                timeoutSeconds: 5.0
            )
        }
    }

    @objc private func executeSafeMove() {
        let pendingItems = planItems.filter { !movedPaths.contains($0.sourcePath) }
        guard !pendingItems.isEmpty else { return }
        let dir = targetDirectory
        let rules = ruleSet
        let editedCount = manuallyEditedPaths.count

        cancelCurrentWork()
        let flag = CancelFlagBox()
        activeCancelFlag = flag
        let epoch = runEpoch
        setBusy(true)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = L("正在安全移动文件…", "Moving files safely…")

        activeTask = Task.detached(priority: .userInitiated) {
            do {
                let res = try SmartClassifyExecutor.execute(plan: pendingItems, baseDirectory: dir, ruleSet: rules, dryRun: false)
                VisionAddonBridge.deleteCheckpoint(in: dir)
                let dstMap = Self.loadMoveDestinationMap(from: res.moveLogPath)
                let newlyMoved = Set(dstMap.keys)
                await MainActor.run { [weak self] in
                    guard let self, self.runEpoch == epoch, !flag.isCancelled() else { return }
                    self.movedPaths.formUnion(newlyMoved)
                    for (k, v) in dstMap { self.movedDestinationBySource[k] = v }
                    self.manuallyEditedPaths.removeAll()
                    self.rebuildDisplayedIndices()
                    self.setBusy(false)
                    self.refreshStateUI()
                    self.summaryLabel.stringValue = L("已移动 \(res.movedCount) 张 · 待复核 \(res.reviewCount)", "Moved \(res.movedCount) images · \(res.reviewCount) need review")
                    self.statusLabel.textColor = .systemGreen
                    self.statusLabel.stringValue = L("移动完成（结果保留在下方列表，随时可点「还原」）", "Move complete (results kept below; click \"Undo Move\" anytime)")
                    self.onComplete()

                    if editedCount > 0 && VisionAddonBridge.status().isModelReady {
                        let alert = NSAlert()
                        alert.messageText = L("让模型记住你纠正的 \(editedCount) 张图？", "Teach the model from your \(editedCount) manual corrections?")
                        alert.informativeText = L("使用增量缓存更新，仅编码变动图片。", "Uses incremental cache to encode only modified images.")
                        alert.addButton(withTitle: L("记住", "Remember"))
                        alert.addButton(withTitle: L("跳过", "Skip"))
                        if alert.runModal() == .alertFirstButtonReturn {
                            self.runLearnPrototypes(from: dir)
                        }
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.setBusy(false)
                    self?.statusLabel.textColor = .systemRed
                    self?.statusLabel.stringValue = L("移动失败：\(error.localizedDescription)", "Move failed: \(error.localizedDescription)")
                }
            }
        }
    }

    @objc private func undoLastMove() {
        let logURL = targetDirectory.appendingPathComponent("move_log.json")
        guard FileManager.default.fileExists(atPath: logURL.path) else { return }
        do {
            let res = try SmartClassifyExecutor.undo(logURL: logURL)
            movedPaths.removeAll()
            movedDestinationBySource.removeAll()
            rebuildDisplayedIndices()
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.stringValue = L("已还原 \(res.restored) 张 · 跳过 \(res.skipped) · 清理空目录 \(res.removedEmptyDirs)", "Restored \(res.restored) · Skipped \(res.skipped) · Removed \(res.removedEmptyDirs) empty folders")
            refreshStateUI()
            onComplete()
        } catch {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = L("还原失败：\(error.localizedDescription)", "Undo failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Review Filter, Column Sorting, Batch Reclassify & Quick Look

    private func refreshReviewToolbar() {
        let hasItems = !planItems.isEmpty
        reviewBar.isHidden = !hasItems
        guard hasItems else { return }

        let reviewCount = planItems.filter { $0.route == .review || $0.categoryPath == ruleSet.reviewCategory }.count
        let editedCount = manuallyEditedPaths.count
        let movedCount = movedPaths.count
        let selIdx = reviewFilterPopup.indexOfSelectedItem
        reviewFilterPopup.removeAllItems()
        reviewFilterPopup.addItems(withTitles: [
            L("全部 (\(planItems.count))", "All (\(planItems.count))"),
            L("待确认 (\(reviewCount))", "Review (\(reviewCount))"),
            L("已微调 (\(editedCount))", "Edited (\(editedCount))"),
            L("已移动 (\(movedCount))", "Moved (\(movedCount))")
        ])
        reviewFilterPopup.selectItem(at: max(0, min(selIdx, 3)))

        let prevBatchTitle = batchCategoryPopup.selectedItem?.title
        let options = availableCategoryOptions()
        batchCategoryPopup.removeAllItems()
        batchCategoryPopup.addItems(withTitles: options)
        batchCategoryPopup.menu?.addItem(.separator())
        batchCategoryPopup.addItem(withTitle: L("＋ 新建分类…", "+ New Category…"))
        if let prev = prevBatchTitle, prev != L("＋ 新建分类…", "+ New Category…"), batchCategoryPopup.item(withTitle: prev) != nil {
            batchCategoryPopup.selectItem(withTitle: prev)
            lastSelectedBatchCategory = prev
        } else if let saved = lastSelectedBatchCategory, batchCategoryPopup.item(withTitle: saved) != nil {
            batchCategoryPopup.selectItem(withTitle: saved)
        } else if !options.isEmpty {
            batchCategoryPopup.selectItem(at: 0)
            lastSelectedBatchCategory = options.first
        }
        updateBatchButtonTitle()
    }

    private func updateBatchButtonTitle() {
        let count = tableView.selectedRowIndexes.count
        batchApplyButton.title = count > 0 ? L("批量改 (\(count))", "Batch (\(count))") : L("批量改所选", "Batch Assign")
        let hasUnmoved = tableView.selectedRowIndexes.contains { row in
            row >= 0 && row < displayedIndices.count && !movedPaths.contains(planItems[displayedIndices[row]].sourcePath)
        }
        batchApplyButton.isEnabled = count > 0 && hasUnmoved && !isRunningTask
    }

    private func rebuildDisplayedIndices() {
        let filterIdx = reviewFilterPopup.indexOfSelectedItem
        let q = reviewSearchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var indices: [Int] = []
        indices.reserveCapacity(planItems.count)
        for idx in planItems.indices {
            let item = planItems[idx]
            let isMoved = movedPaths.contains(item.sourcePath)
            if filterIdx == 1 {
                guard item.route == .review || item.categoryPath == ruleSet.reviewCategory else { continue }
            } else if filterIdx == 2 {
                guard manuallyEditedPaths.contains(item.sourcePath) else { continue }
            } else if filterIdx == 3 {
                guard isMoved else { continue }
            }
            if !q.isEmpty {
                let stateTag = isMoved ? L("已移动", "Moved") : friendlyRouteLabel(item.route)
                let hay = "\(item.filename) \(item.categoryPath) \(stateTag) \(item.reason)".lowercased()
                guard hay.contains(q) else { continue }
            }
            indices.append(idx)
        }

        if let sd = tableView.sortDescriptors.first, let key = sd.key {
            let asc = sd.ascending
            indices.sort { aIdx, bIdx in
                let a = planItems[aIdx]
                let b = planItems[bIdx]
                let cmp: ComparisonResult
                switch key {
                case "filename":
                    cmp = a.filename.localizedStandardCompare(b.filename)
                case "category":
                    cmp = a.categoryPath.localizedStandardCompare(b.categoryPath)
                case "route":
                    let ra = movedPaths.contains(a.sourcePath) ? L("已移动", "Moved") : (manuallyEditedPaths.contains(a.sourcePath) ? L("已微调", "Edited") : friendlyRouteLabel(a.route))
                    let rb = movedPaths.contains(b.sourcePath) ? L("已移动", "Moved") : (manuallyEditedPaths.contains(b.sourcePath) ? L("已微调", "Edited") : friendlyRouteLabel(b.route))
                    cmp = ra.localizedStandardCompare(rb)
                case "reason":
                    cmp = a.reason.localizedStandardCompare(b.reason)
                default:
                    cmp = a.filename.localizedStandardCompare(b.filename)
                }
                return cmp == .orderedSame ? (aIdx < bIdx) : (asc ? (cmp == .orderedAscending) : (cmp == .orderedDescending))
            }
        }

        displayedIndices = indices
        invalidateCategoryOptionsCache()
        tableView.reloadData()
        refreshReviewToolbar()
    }

    @objc private func reviewFilterChanged() { rebuildDisplayedIndices() }

    public func controlTextDidChange(_ obj: Notification) {
        if (obj.object as AnyObject?) === reviewSearchField { rebuildDisplayedIndices() }
    }

    public func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        rebuildDisplayedIndices()
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        updateBatchButtonTitle()
        if let lb = previewLightbox, lb.window?.isVisible == true {
            syncPreviewLightboxToSelectedRow()
        }
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().reloadData()
        }
    }

    nonisolated private static func extractLearnCacheBadge(from message: String) -> String? {
        guard let start = message.range(of: L("复用缓存", "Cache Hit")) else { return nil }
        let tail = message[start.lowerBound...]
        let clipped = tail.split(whereSeparator: { $0 == "）" || $0 == ")" || $0 == "\n" }).first ?? tail
        let trimmed = clipped.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated private static func loadMoveDestinationMap(from logPath: String?) -> [String: String] {
        guard let logPath, let data = try? Data(contentsOf: URL(fileURLWithPath: logPath)),
              let log = try? JSONDecoder().decode(SmartClassifyMoveLog.self, from: data) else {
            return [:]
        }
        var map: [String: String] = [:]
        map.reserveCapacity(log.moves.count)
        for rec in log.moves {
            map[rec.src] = rec.dst
        }
        return map
    }

    private func resolvedCurrentURL(for item: SmartClassifyPlanItem) -> URL {
        let fm = FileManager.default
        if let actualDst = movedDestinationBySource[item.sourcePath], fm.fileExists(atPath: actualDst) {
            return URL(fileURLWithPath: actualDst)
        }
        if movedPaths.contains(item.sourcePath) {
            let safeDir = SmartClassifyExecutor.sanitizedCategoryURL(baseDirectory: targetDirectory, categoryPath: item.categoryPath)
            let candidate = safeDir.appendingPathComponent(item.filename)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return URL(fileURLWithPath: item.sourcePath)
    }

    private func currentPreviewDisplayRow() -> Int? {
        let sel = tableView.selectedRow
        if sel >= 0 && sel < displayedIndices.count { return sel }
        let clicked = tableView.clickedRow
        if clicked >= 0 && clicked < displayedIndices.count { return clicked }
        return displayedIndices.isEmpty ? nil : 0
    }

    private func syncPreviewLightboxToSelectedRow() {
        guard let row = currentPreviewDisplayRow(), let lb = previewLightbox else { return }
        let item = planItems[displayedIndices[row]]
        let url = resolvedCurrentURL(for: item)
        let isMoved = movedPaths.contains(item.sourcePath)
        let routeText = isMoved ? L("已移动", "Moved") : (manuallyEditedPaths.contains(item.sourcePath) ? L("已微调", "Edited") : friendlyRouteLabel(item.route))
        lb.update(
            url: url,
            index: row,
            total: displayedIndices.count,
            filename: item.filename,
            category: item.categoryPath,
            routeText: routeText,
            reason: item.reason
        )
    }

    @objc private func tableDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < displayedIndices.count else { return }
        if !tableView.selectedRowIndexes.contains(row) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        openPreviewLightbox()
    }

    @objc private func toggleQuickLookPreview() {
        if let lb = previewLightbox, lb.window?.isVisible == true {
            lb.close()
            return
        }
        openPreviewLightbox()
    }

    private func openPreviewLightbox() {
        guard !displayedIndices.isEmpty else { return }
        if tableView.selectedRowIndexes.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        if previewLightbox == nil {
            let lb = SmartClassifyImagePreviewWindow(
                onStep: { [weak self] delta in
                    guard let self, !self.displayedIndices.isEmpty else { return }
                    let cur = self.currentPreviewDisplayRow() ?? 0
                    let next = max(0, min(self.displayedIndices.count - 1, cur + delta))
                    guard next != cur else { return }
                    self.tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
                    self.tableView.scrollRowToVisible(next)
                },
                onOpenSystemQuickLook: { [weak self] in
                    self?.openSystemQuickLookPanel()
                },
                onRevealInSystem: { url in
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            )
            previewLightbox = lb
        }
        syncPreviewLightboxToSelectedRow()
        previewLightbox?.showWindow(nil)
        previewLightbox?.window?.makeKeyAndOrderFront(nil)
    }

    private func openSystemQuickLookPanel() {
        guard !displayedIndices.isEmpty else { return }
        if tableView.selectedRowIndexes.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        window?.makeFirstResponder(tableView)
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.updateController()
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    private func selectedPreviewURLs() -> [URL] {
        let rows = tableView.selectedRowIndexes
        if !rows.isEmpty {
            return rows.compactMap { row -> URL? in
                guard row >= 0, row < displayedIndices.count else { return nil }
                return resolvedCurrentURL(for: planItems[displayedIndices[row]])
            }
        }
        let clicked = tableView.clickedRow
        if clicked >= 0, clicked < displayedIndices.count {
            return [resolvedCurrentURL(for: planItems[displayedIndices[clicked]])]
        }
        return []
    }

    public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { selectedPreviewURLs().count }

    public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let urls = selectedPreviewURLs()
        guard index >= 0, index < urls.count else { return nil }
        return SmartClassifyPreviewItem(url: urls[index])
    }

    public func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        if event.keyCode == 125 || event.keyCode == 126 {
            tableView.keyDown(with: event)
            panel.reloadData()
            return true
        }
        return false
    }

    @objc private func contextPreviewQuickLook() {
        let row = tableView.clickedRow
        if row >= 0, row < displayedIndices.count, !tableView.selectedRowIndexes.contains(row) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        openPreviewLightbox()
    }

    @objc private func contextRevealInSystem() {
        let urls = selectedPreviewURLs()
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc private func contextMarkForReview() {
        let rows = tableView.selectedRowIndexes.isEmpty && tableView.clickedRow >= 0
            ? IndexSet(integer: tableView.clickedRow)
            : tableView.selectedRowIndexes
        applyManualCategory(ruleSet.reviewCategory, toDisplayRows: rows)
    }

    private func reconcileGhostRulesIfNeeded() {
        let res = VisionAddonBridge.reconcileRemovedDiskFolders(in: targetDirectory, ruleSet: ruleSet)
        guard !res.removedCategories.isEmpty else { return }
        ruleSet = res.updatedRuleSet
        try? VisionAddonBridge.saveDirectoryRuleSet(ruleSet, for: targetDirectory)
        invalidateCategoryOptionsCache()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = L("检测到你已合并/移除旧目录（\(res.removedCategories.joined(separator: "、"))），已自动清理残留规则", "Detected merged/removed folders (\(res.removedCategories.joined(separator: ", "))); cleaned up stale rules")
    }

    private func registerNewCategoryAndPersist(_ raw: String) {
        if !customCategories.contains(raw) {
            customCategories.append(raw)
        }
        if !ruleSet.categories.contains(where: { $0.categoryPath == raw }) {
            var cats = ruleSet.categories
            cats.append(SmartClassifyCategoryRule(categoryPath: raw, ocrRules: [], visionLabels: [:], visionPrompts: [raw]))
            ruleSet = SmartClassifyRuleSet(
                name: ruleSet.name,
                version: ruleSet.version,
                reviewCategory: ruleSet.reviewCategory,
                temporalWindowSeconds: ruleSet.temporalWindowSeconds,
                categories: cats
            )
            try? VisionAddonBridge.saveDirectoryRuleSet(ruleSet, for: targetDirectory)
        }
        invalidateCategoryOptionsCache()
    }

    @objc private func batchCategoryPopupChanged(_ sender: NSPopUpButton) {
        guard let title = sender.selectedItem?.title else { return }
        if title == L("＋ 新建分类…", "+ New Category…") {
            promptNewCustomCategorySheet { [weak self] created in
                guard let self else { return }
                if let created {
                    self.lastSelectedBatchCategory = created
                    self.rebuildDisplayedIndices()
                    self.batchCategoryPopup.selectItem(withTitle: created)
                    self.refreshStateUI()
                    let rows = self.tableView.selectedRowIndexes
                    if !rows.isEmpty {
                        self.applyManualCategory(created, toDisplayRows: rows)
                    }
                } else if let fallback = self.lastSelectedBatchCategory, self.batchCategoryPopup.item(withTitle: fallback) != nil {
                    self.batchCategoryPopup.selectItem(withTitle: fallback)
                } else if self.batchCategoryPopup.numberOfItems > 0 {
                    self.batchCategoryPopup.selectItem(at: 0)
                }
            }
            return
        }
        lastSelectedBatchCategory = title
    }

    @objc private func applyBatchCategoryToSelection() {
        let rows = tableView.selectedRowIndexes
        guard !rows.isEmpty, let title = batchCategoryPopup.selectedItem?.title else { return }
        if title == L("＋ 新建分类…", "+ New Category…") {
            batchCategoryPopupChanged(batchCategoryPopup)
            return
        }
        lastSelectedBatchCategory = title
        applyManualCategory(title, toDisplayRows: rows)
    }

    // MARK: - Inline Category Dropdown & Async Thumbnails

    private func invalidateCategoryOptionsCache() {
        var ordered: [String] = []
        var seen = Set<String>()
        func add(_ s: String) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { return }
            seen.insert(trimmed)
            ordered.append(trimmed)
        }
        for cat in sortedRefSummary.categories { add(cat) }
        for c in ruleSet.categories { add(c.categoryPath) }
        add(ruleSet.reviewCategory)
        for item in planItems { add(item.categoryPath) }
        for custom in customCategories { add(custom) }
        if ordered != cachedCategoryOptions || categoryOptionsVersion == 0 {
            cachedCategoryOptions = ordered
            categoryOptionsVersion &+= 1
        }
    }

    private func availableCategoryOptions() -> [String] {
        if categoryOptionsVersion == 0 {
            invalidateCategoryOptionsCache()
        }
        return cachedCategoryOptions
    }

    private func promptNewCustomCategorySheet(completion: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = L("新建分类", "New Category")
        alert.informativeText = L("输入目标子文件夹路径（支持多级，如「01_游戏截图/新游戏」，会自动保存到本目录规则）：", "Enter target subfolder path (nested paths supported, e.g., \"01_Games/NewGame\"; auto-saved to folder rules):")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        input.placeholderString = L("例如：01_游戏截图/新游戏", "e.g., 01_Games/NewGame")
        alert.accessoryView = input
        alert.addButton(withTitle: L("确定", "OK"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .alertFirstButtonReturn else {
                completion(nil)
                return
            }
            let raw = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                completion(nil)
                return
            }
            self.registerNewCategoryAndPersist(raw)
            completion(raw)
        }
        if let parent = self.window {
            alert.beginSheetModal(for: parent, completionHandler: finish)
            DispatchQueue.main.async { input.window?.makeFirstResponder(input) }
        } else {
            finish(alert.runModal())
        }
    }

    @objc private func categoryPopupChanged(_ sender: NSPopUpButton) {
        let displayRow = sender.tag
        guard displayRow >= 0, displayRow < displayedIndices.count else { return }
        let planIdx = displayedIndices[displayRow]
        let originalCat = planItems[planIdx].categoryPath
        guard let title = sender.selectedItem?.title else { return }
        if title == L("＋ 新建分类…", "+ New Category…") {
            promptNewCustomCategorySheet { [weak self] created in
                guard let self else { return }
                if let created {
                    self.applyManualCategory(created, toDisplayRows: IndexSet(integer: displayRow))
                } else {
                    sender.selectItem(withTitle: originalCat)
                }
            }
            return
        }
        applyManualCategory(title, toDisplayRows: IndexSet(integer: displayRow))
    }

    private func applyManualCategory(_ newCategory: String, toDisplayRows rows: IndexSet) {
        var changed = 0
        for displayRow in rows {
            guard displayRow >= 0, displayRow < displayedIndices.count else { continue }
            let planIdx = displayedIndices[displayRow]
            let old = planItems[planIdx]
            guard !movedPaths.contains(old.sourcePath), old.categoryPath != newCategory else { continue }
            planItems[planIdx] = SmartClassifyPlanItem(
                filename: old.filename,
                sourcePath: old.sourcePath,
                categoryPath: newCategory,
                route: old.route,
                score: old.score,
                confidence: 1.0,
                reason: L("已手动调整分类", "Manually adjusted category"),
                width: old.width,
                height: old.height,
                ocrCharCount: old.ocrCharCount
            )
            manuallyEditedPaths.insert(old.sourcePath)
            changed += 1
        }
        guard changed > 0 else { return }
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = L("已微调 \(manuallyEditedPaths.count) 张图片", "Edited \(manuallyEditedPaths.count) images")
        rebuildDisplayedIndices()
    }

    private func friendlyRouteLabel(_ route: SmartClassifyRoute) -> String {
        switch route {
        case .bGPUFast: return L("GPU 画风秒分", "GPU Style Fast")
        case .bProtoRescue: return L("GPU 记忆救回", "GPU Memory Rescue")
        case .bZeroShot: return L("GPU 零样本", "GPU Zero-Shot")
        case .hybridAgree: return L("画面+文字一致", "Vision + Text Match")
        case .aOCR: return L("文字特征", "Text Features")
        case .aVision: return L("原生画面", "Native Vision")
        case .aTemporal: return L("连续截图", "Burst Sequence")
        case .review: return L("待确认", "Needs Review")
        }
    }

    private func loadThumbnailAsync(for url: URL, cacheKey: String, into imageView: SmartClassifyThumbImageView) {
        imageView.loadTask?.cancel()
        imageView.loadTask = nil
        imageView.expectedCacheKey = cacheKey
        let key = cacheKey as NSString
        if let cached = thumbCache.object(forKey: key) {
            imageView.image = cached
            return
        }
        imageView.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        imageView.loadTask = Task.detached(priority: .utility) { [weak self] in
            if Task.isCancelled { return }
            let resolved = url.resolvingSymlinksInPath()
            var renderedCG: CGImage?
            if !CloudGuard.isDatalessOrSymlinkTargetDataless(resolved), let src = CGImageSourceCreateWithURL(resolved as CFURL, nil) {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 80
                ]
                renderedCG = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            }
            guard !Task.isCancelled, let cg = renderedCG else { return }
            await MainActor.run { [weak self] in
                let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                self?.thumbCache.setObject(img, forKey: key)
                if imageView.expectedCacheKey == cacheKey {
                    imageView.image = img
                    imageView.loadTask = nil
                }
            }
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int { displayedIndices.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < displayedIndices.count, let colID = tableColumn?.identifier.rawValue else { return nil }
        let item = planItems[displayedIndices[row]]
        let isMoved = movedPaths.contains(item.sourcePath)
        let colWidth = tableColumn?.width ?? 120

        if colID == "thumb" {
            let cellID = NSUserInterfaceItemIdentifier("SmartClassifyThumbCell")
            let cell: NSTableCellView
            let iv: SmartClassifyThumbImageView
            if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView,
               let existingIV = reused.imageView as? SmartClassifyThumbImageView {
                cell = reused
                iv = existingIV
            } else {
                cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: colWidth, height: 44))
                cell.identifier = cellID
                cell.autoresizingMask = [.width, .height]
                iv = SmartClassifyThumbImageView()
                iv.imageScaling = .scaleProportionallyUpOrDown
                iv.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(iv)
                cell.imageView = iv
                NSLayoutConstraint.activate([
                    iv.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 36),
                    iv.heightAnchor.constraint(equalToConstant: 36)
                ])
            }
            let currentURL = resolvedCurrentURL(for: item)
            loadThumbnailAsync(for: currentURL, cacheKey: currentURL.path, into: iv)
            return cell
        }

        if colID == "category" {
            if isMoved {
                let cellID = NSUserInterfaceItemIdentifier("SmartClassifyCatStaticCell")
                let cell: NSTableCellView
                let lbl: NSTextField
                if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView,
                   let existingLbl = reused.textField {
                    cell = reused
                    lbl = existingLbl
                } else {
                    cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: colWidth, height: 44))
                    cell.identifier = cellID
                    cell.autoresizingMask = [.width, .height]
                    lbl = NSTextField(labelWithString: "")
                    lbl.font = .systemFont(ofSize: 12)
                    lbl.textColor = .labelColor
                    lbl.lineBreakMode = .byTruncatingMiddle
                    lbl.translatesAutoresizingMaskIntoConstraints = false
                    cell.addSubview(lbl)
                    cell.textField = lbl
                    NSLayoutConstraint.activate([
                        lbl.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                        lbl.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                        lbl.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                    ])
                }
                lbl.stringValue = item.categoryPath
                lbl.toolTip = L("已移入：\(item.categoryPath)", "Moved to: \(item.categoryPath)")
                return cell
            }
            let cellID = NSUserInterfaceItemIdentifier("SmartClassifyCatPopupCell")
            let cell: NSTableCellView
            let popup: SmartClassifyCategoryPopup
            if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView,
               let existingPopup = reused.subviews.first(where: { $0 is SmartClassifyCategoryPopup }) as? SmartClassifyCategoryPopup {
                cell = reused
                popup = existingPopup
            } else {
                cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: colWidth, height: 44))
                cell.identifier = cellID
                cell.autoresizingMask = [.width, .height]
                popup = SmartClassifyCategoryPopup(frame: .zero, pullsDown: false)
                popup.controlSize = .small
                popup.bezelStyle = .rounded
                popup.target = self
                popup.action = #selector(categoryPopupChanged(_:))
                popup.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(popup)
                NSLayoutConstraint.activate([
                    popup.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    popup.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                    popup.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
            let options = availableCategoryOptions()
            if popup.populatedVersion != categoryOptionsVersion {
                popup.removeAllItems()
                popup.addItems(withTitles: options)
                popup.menu?.addItem(.separator())
                popup.addItem(withTitle: L("＋ 新建分类…", "+ New Category…"))
                popup.populatedVersion = categoryOptionsVersion
            }
            popup.selectItem(withTitle: item.categoryPath)
            popup.tag = row
            popup.isEnabled = !isRunningTask
            return cell
        }

        let cellID = NSUserInterfaceItemIdentifier("SmartClassifyCell_\(colID)")
        let cell: NSTableCellView
        let lbl: NSTextField
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView,
           let existingLbl = reused.textField {
            cell = reused
            lbl = existingLbl
        } else {
            cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: colWidth, height: 44))
            cell.identifier = cellID
            cell.autoresizingMask = [.width, .height]
            lbl = NSTextField(labelWithString: "")
            lbl.lineBreakMode = (colID == "reason") ? .byTruncatingTail : .byTruncatingMiddle
            lbl.font = (colID == "route") ? .systemFont(ofSize: 11.5, weight: .medium) : .systemFont(ofSize: 12)
            lbl.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(lbl)
            cell.textField = lbl
            NSLayoutConstraint.activate([
                lbl.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                lbl.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                lbl.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        switch colID {
        case "filename":
            lbl.stringValue = item.filename
            lbl.textColor = .labelColor
            lbl.toolTip = item.filename
        case "route":
            if isMoved {
                lbl.stringValue = L("已移动", "Moved")
                lbl.textColor = .systemGreen
            } else if manuallyEditedPaths.contains(item.sourcePath) {
                lbl.stringValue = L("已微调", "Edited")
                lbl.textColor = .controlAccentColor
            } else {
                lbl.stringValue = friendlyRouteLabel(item.route)
                if item.route == .bGPUFast || item.route == .hybridAgree {
                    lbl.textColor = .systemGreen
                } else if item.route == .review {
                    lbl.textColor = .systemOrange
                } else {
                    lbl.textColor = .secondaryLabelColor
                }
            }
        case "reason":
            lbl.stringValue = item.reason
            lbl.textColor = .secondaryLabelColor
            lbl.toolTip = item.reason
        default:
            lbl.stringValue = ""
        }
        return cell
    }
}

// MARK: - Supporting Window, TableView & Quick Look Item

@MainActor
private final class SmartClassifyWindow: NSWindow {
    var onInterceptMiniaturize: (() -> Bool)?
    weak var previewOwner: SmartClassifySheet?

    override func performMiniaturize(_ sender: Any?) {
        if onInterceptMiniaturize?() == true { return }
        super.performMiniaturize(sender)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = previewOwner
        panel.delegate = previewOwner
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

@MainActor
private final class SmartClassifyTableView: NSTableView {
    var onSpaceKey: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 {
            onSpaceKey?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class KeyMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: Any?
    func set(_ newToken: Any?) {
        lock.lock()
        let old = token
        token = newToken
        lock.unlock()
        if let old { NSEvent.removeMonitor(old) }
    }
    func remove() {
        lock.lock()
        let old = token
        token = nil
        lock.unlock()
        if let old { NSEvent.removeMonitor(old) }
    }
    deinit { remove() }
}

@MainActor
private final class SmartClassifyCategoryPopup: NSPopUpButton {
    var populatedVersion: Int = -1
}

@MainActor
private final class SmartClassifyThumbImageView: NSImageView {
    var expectedCacheKey: String?
    var loadTask: Task<Void, Never>?
}

private final class SmartClassifyPreviewItem: NSObject, QLPreviewItem {
    let url: URL
    init(url: URL) { self.url = url }
    var previewItemURL: URL! { url }
    var previewItemTitle: String! { url.lastPathComponent }
}

/// 原生内置高清大图预览浮窗（支持方向键翻图、空格/Esc 关闭、显示分类与依据，并可一键唤起系统 Quick Look 或在系统中定位文件）
@MainActor
private final class SmartClassifyImagePreviewWindow: NSWindowController, NSWindowDelegate {
    private let onStep: (Int) -> Void
    private let onOpenSystemQuickLook: () -> Void
    private let onRevealInSystem: (URL) -> Void

    private var currentURL: URL?
    private var loadGeneration: Int = 0
    private var imageLoadTask: Task<Void, Never>?
    private let imageView = NSImageView()
    private let metaLabel = NSTextField(labelWithString: "")
    private let reasonLabel = NSTextField(labelWithString: "")
    private let indexLabel = NSTextField(labelWithString: "")
    private let prevBtn = NSButton(title: L("‹ 上一张", "‹ Prev"), target: nil, action: nil)
    private let nextBtn = NSButton(title: L("下一张 ›", "Next ›"), target: nil, action: nil)
    private let keyMonitorBox = KeyMonitorBox()

    init(
        onStep: @escaping (Int) -> Void,
        onOpenSystemQuickLook: @escaping () -> Void,
        onRevealInSystem: @escaping (URL) -> Void
    ) {
        self.onStep = onStep
        self.onOpenSystemQuickLook = onOpenSystemQuickLook
        self.onRevealInSystem = onRevealInSystem

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 620),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("大图预览", "Full Preview")
        win.minSize = NSSize(width: 520, height: 380)
        win.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1.0)
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self
        buildUI()
        win.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func installKeyMonitor() {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let w = self.window, w.isKeyWindow else { return event }
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            guard mods.isEmpty else { return event }
            switch event.keyCode {
            case 49, 53:
                self.close()
                return nil
            case 123, 126:
                self.onStep(-1)
                return nil
            case 124, 125:
                self.onStep(1)
                return nil
            default:
                return event
            }
        }
        keyMonitorBox.set(monitor)
    }

    override func showWindow(_ sender: Any?) {
        installKeyMonitor()
        super.showWindow(sender)
    }

    override func close() {
        keyMonitorBox.remove()
        imageLoadTask?.cancel()
        imageLoadTask = nil
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        keyMonitorBox.remove()
        imageLoadTask?.cancel()
        imageLoadTask = nil
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10)
        ])

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(imageView)
        imageView.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        imageView.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true

        let infoBar = NSBox()
        infoBar.boxType = .custom
        infoBar.cornerRadius = 8
        infoBar.borderWidth = 1
        infoBar.borderColor = NSColor.white.withAlphaComponent(0.14)
        infoBar.fillColor = NSColor(calibratedWhite: 0.14, alpha: 0.96)
        infoBar.contentViewMargins = NSSize(width: 12, height: 8)
        infoBar.translatesAutoresizingMaskIntoConstraints = false

        let col = NSStackView()
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 4
        col.translatesAutoresizingMaskIntoConstraints = false

        let topInfo = NSStackView()
        topInfo.orientation = .horizontal
        topInfo.alignment = .centerY
        topInfo.spacing = 10

        metaLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        metaLabel.textColor = .white
        metaLabel.lineBreakMode = .byTruncatingMiddle
        metaLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        indexLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        indexLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        indexLabel.setContentHuggingPriority(.required, for: .horizontal)

        topInfo.addArrangedSubview(metaLabel)
        topInfo.addArrangedSubview(indexLabel)

        reasonLabel.font = .systemFont(ofSize: 11)
        reasonLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        reasonLabel.lineBreakMode = .byTruncatingTail

        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.alignment = .centerY
        btnRow.spacing = 8

        prevBtn.bezelStyle = .rounded
        prevBtn.controlSize = .small
        prevBtn.target = self
        prevBtn.action = #selector(stepPrev)

        nextBtn.bezelStyle = .rounded
        nextBtn.controlSize = .small
        nextBtn.target = self
        nextBtn.action = #selector(stepNext)

        let qlBtn = NSButton(title: L("系统预览", "Quick Look"), target: self, action: #selector(openSystemQL))
        qlBtn.bezelStyle = .rounded
        qlBtn.controlSize = .small

        let revealBtn = NSButton(title: L("在目录中显示", "Reveal in Folder"), target: self, action: #selector(revealFile))
        revealBtn.bezelStyle = .rounded
        revealBtn.controlSize = .small

        let closeBtn = NSButton(title: L("关闭 (Space)", "Close (Space)"), target: self, action: #selector(closePreview))
        closeBtn.bezelStyle = .rounded
        closeBtn.controlSize = .small

        btnRow.addArrangedSubview(prevBtn)
        btnRow.addArrangedSubview(nextBtn)
        btnRow.addArrangedSubview(NSView())
        btnRow.addArrangedSubview(qlBtn)
        btnRow.addArrangedSubview(revealBtn)
        btnRow.addArrangedSubview(closeBtn)

        col.addArrangedSubview(topInfo)
        col.addArrangedSubview(reasonLabel)
        col.addArrangedSubview(btnRow)
        topInfo.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        reasonLabel.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        btnRow.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true

        infoBar.contentView?.addSubview(col)
        if let cv = infoBar.contentView {
            NSLayoutConstraint.activate([
                col.topAnchor.constraint(equalTo: cv.topAnchor),
                col.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                col.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                col.trailingAnchor.constraint(equalTo: cv.trailingAnchor)
            ])
        }
        root.addArrangedSubview(infoBar)
        infoBar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    func update(
        url: URL,
        index: Int,
        total: Int,
        filename: String,
        category: String,
        routeText: String,
        reason: String
    ) {
        let sameURL = (currentURL?.path == url.path)
        currentURL = url
        window?.title = L("\(filename) — 大图预览", "\(filename) — Full Preview")
        indexLabel.stringValue = "\(index + 1) / \(total)"
        metaLabel.stringValue = "[\(routeText)] \(filename)  →  \(category)"
        reasonLabel.stringValue = L("依据：\(reason)  ·  路径：\(url.path)", "Reason: \(reason)  ·  Path: \(url.path)")
        prevBtn.isEnabled = (index > 0)
        nextBtn.isEnabled = (index + 1 < total)

        if sameURL && imageView.image != nil {
            return
        }

        imageLoadTask?.cancel()
        loadGeneration &+= 1
        let gen = loadGeneration
        let targetPath = url.path

        if !FileManager.default.fileExists(atPath: targetPath) {
            imageView.image = NSImage(systemSymbolName: "photo.trianglebadge.exclamationmark", accessibilityDescription: nil)
            reasonLabel.stringValue = L("文件未找到：\(targetPath)", "File not found: \(targetPath)")
            return
        }

        imageLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            if Task.isCancelled { return }
            let resolved = url.resolvingSymlinksInPath()
            let isDataless = CloudGuard.isDatalessOrSymlinkTargetDataless(url) || CloudGuard.isDatalessOrSymlinkTargetDataless(resolved)
            let decodedCG: CGImage? = {
                guard !isDataless, let src = CGImageSourceCreateWithURL(resolved as CFURL, nil) else { return nil }
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2048
                ]
                return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            }()
            if Task.isCancelled { return }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                if let cg = decodedCG {
                    self.imageView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                } else if isDataless {
                    self.imageView.image = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: nil)
                    self.reasonLabel.stringValue = L("仅云端占位文件（已跳过读取以防隐式下载）：\(targetPath)", "Cloud-only placeholder (skipped to prevent implicit download): \(targetPath)")
                } else {
                    self.imageView.image = NSImage(systemSymbolName: "photo.trianglebadge.exclamationmark", accessibilityDescription: nil)
                    self.reasonLabel.stringValue = L("图片损坏或无法解码：\(targetPath)", "Image corrupted or unreadable: \(targetPath)")
                }
            }
        }
    }

    @objc private func stepPrev() { onStep(-1) }
    @objc private func stepNext() { onStep(1) }
    @objc private func openSystemQL() { onOpenSystemQuickLook() }
    @objc private func revealFile() {
        guard let url = currentURL else { return }
        onRevealInSystem(url)
    }
    @objc private func closePreview() { close() }
}

// MARK: - Transparent Rule Manager Sheet (View / Edit / Add / Delete / Import / Export JSON / Restore Defaults)

@MainActor
private final class VisionRuleManagerSheet: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private var workingRuleSet: SmartClassifyRuleSet
    private let targetDirectory: URL
    private let onApply: (SmartClassifyRuleSet, String, Bool) -> Void
    private var didRestoreDefaults: Bool = false

    private let metaLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let pathField = NSTextField(string: "")
    private let keywordsField = NSTextField(string: "")
    private let promptsField = NSTextField(string: "")
    private let applyRuleBtn = NSButton(title: L("保存当前行", "Save Row"), target: nil, action: nil)
    private var selectedIndex: Int = -1

    init(currentRuleSet: SmartClassifyRuleSet, targetDirectory: URL, onApply: @escaping (SmartClassifyRuleSet, String, Bool) -> Void) {
        self.workingRuleSet = currentRuleSet
        self.targetDirectory = targetDirectory
        self.onApply = onApply
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("分类规则管理", "Classification Rules")
        win.minSize = NSSize(width: 600, height: 400)
        win.isReleasedWhenClosed = false
        super.init(window: win)
        buildUI()
        reloadMeta()
        if !workingRuleSet.categories.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14)
        ])

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
        topRow.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let importBtn = NSButton(title: L("导入 JSON…", "Import JSON…"), target: self, action: #selector(importJSON))
        importBtn.bezelStyle = .rounded
        importBtn.controlSize = .small
        importBtn.toolTip = L("从本地 JSON 文件加载规则", "Load rules from a local JSON file")

        let exportBtn = NSButton(title: L("导出 JSON…", "Export JSON…"), target: self, action: #selector(exportJSON))
        exportBtn.bezelStyle = .rounded
        exportBtn.controlSize = .small
        exportBtn.toolTip = L("将当前全部规则保存为 JSON 文件，方便备份或分享", "Save all current rules to a JSON file for backup or sharing")

        let resetBtn = NSButton(title: L("恢复默认", "Reset Defaults"), target: self, action: #selector(restoreDefaults))
        resetBtn.bezelStyle = .rounded
        resetBtn.controlSize = .small
        resetBtn.toolTip = L("恢复内置通用智能视觉预设规则", "Restore built-in default visual classification rules")

        topRow.addArrangedSubview(metaLabel)
        topRow.addArrangedSubview(importBtn)
        topRow.addArrangedSubview(exportBtn)
        topRow.addArrangedSubview(resetBtn)
        root.addArrangedSubview(topRow)
        topRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let c1 = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("cat"))
        c1.title = L("分类路径", "Category Path")
        c1.width = 230
        let c2 = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("kw"))
        c2.title = L("文字关键词", "Keywords")
        c2.width = 200
        let c3 = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("pr"))
        c3.title = L("英文视觉提示词", "Visual Prompts (EN)")
        c3.width = 220
        tableView.addTableColumn(c1)
        tableView.addTableColumn(c2)
        tableView.addTableColumn(c3)
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.rowHeight = 26
        tableView.dataSource = self
        tableView.delegate = self
        scroll.documentView = tableView

        root.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true

        let editBox = NSBox()
        editBox.boxType = .custom
        editBox.cornerRadius = 8
        editBox.borderWidth = 1
        editBox.borderColor = .separatorColor.withAlphaComponent(0.7)
        editBox.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.45)
        editBox.contentViewMargins = NSSize(width: 10, height: 8)
        editBox.translatesAutoresizingMaskIntoConstraints = false

        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 6
        grid.translatesAutoresizingMaskIntoConstraints = false

        func makeRow(_ label: String, field: NSTextField, placeholder: String) -> NSStackView {
            let r = NSStackView()
            r.orientation = .horizontal
            r.alignment = .centerY
            r.spacing = 8
            let l = NSTextField(labelWithString: label)
            l.font = .systemFont(ofSize: 11.5)
            l.textColor = .secondaryLabelColor
            l.alignment = .right
            l.widthAnchor.constraint(equalToConstant: 78).isActive = true
            field.placeholderString = placeholder
            field.font = .systemFont(ofSize: 12)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            r.addArrangedSubview(l)
            r.addArrangedSubview(field)
            return r
        }

        let r1 = makeRow(L("分类路径", "Category Path"), field: pathField, placeholder: L("例如：01_游戏截图/开放世界", "e.g., 01_Games/OpenWorld"))
        let r2 = makeRow(L("关键词", "Keywords"), field: keywordsField, placeholder: L("逗号分隔，如：截图, 角色, 战斗", "Comma-separated, e.g.: Screenshot, Character, Action"))
        let r3 = makeRow(L("视觉提示", "Visual Prompt"), field: promptsField, placeholder: L("分号分隔英文描述，供离线 GPU 模型识别", "Semicolon-separated English descriptions for offline GPU models"))

        let editBtns = NSStackView()
        editBtns.orientation = .horizontal
        editBtns.alignment = .centerY
        editBtns.spacing = 8

        let addBtn = NSButton(title: L("＋ 新增", "+ Add"), target: self, action: #selector(addRule))
        addBtn.bezelStyle = .rounded
        addBtn.controlSize = .small

        let delBtn = NSButton(title: L("删除", "Delete"), target: self, action: #selector(deleteSelectedRule))
        delBtn.bezelStyle = .rounded
        delBtn.controlSize = .small

        let mergeBtn = NSButton(title: L("合并到…", "Merge Into…"), target: self, action: #selector(mergeSelectedRule))
        mergeBtn.bezelStyle = .rounded
        mergeBtn.controlSize = .small
        mergeBtn.toolTip = L("将当前选中分类的规则（并可选把磁盘文件夹里的图片）一键合并到另一个分类中", "Merge the selected category's rules (and optionally its folder images on disk) into another category")

        applyRuleBtn.bezelStyle = .rounded
        applyRuleBtn.controlSize = .small
        applyRuleBtn.target = self
        applyRuleBtn.action = #selector(saveCurrentRow)

        editBtns.addArrangedSubview(addBtn)
        editBtns.addArrangedSubview(delBtn)
        editBtns.addArrangedSubview(mergeBtn)
        editBtns.addArrangedSubview(NSView())
        editBtns.addArrangedSubview(applyRuleBtn)

        grid.addArrangedSubview(r1)
        grid.addArrangedSubview(r2)
        grid.addArrangedSubview(r3)
        grid.addArrangedSubview(editBtns)
        r1.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        r2.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        r3.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        editBtns.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true

        editBox.contentView?.addSubview(grid)
        if let cv = editBox.contentView {
            NSLayoutConstraint.activate([
                grid.topAnchor.constraint(equalTo: cv.topAnchor),
                grid.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                grid.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                grid.trailingAnchor.constraint(equalTo: cv.trailingAnchor)
            ])
        }
        root.addArrangedSubview(editBox)
        editBox.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false

        let cancelBtn = NSButton(title: L("取消", "Cancel"), target: self, action: #selector(cancelClose))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"

        let saveBtn = NSButton(title: L("应用规则", "Apply Rules"), target: self, action: #selector(applyAndClose))
        saveBtn.bezelStyle = .rounded
        saveBtn.bezelColor = .controlAccentColor
        saveBtn.keyEquivalent = "\r"

        footer.addArrangedSubview(NSView())
        footer.addArrangedSubview(cancelBtn)
        footer.addArrangedSubview(saveBtn)
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    private func reloadMeta() {
        metaLabel.stringValue = L("\(workingRuleSet.name)（\(workingRuleSet.categories.count) 类）", "\(workingRuleSet.name) (\(workingRuleSet.categories.count) categories)")
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        workingRuleSet.categories.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < workingRuleSet.categories.count, let id = tableColumn?.identifier.rawValue else { return nil }
        let cat = workingRuleSet.categories[row]
        let cellID = NSUserInterfaceItemIdentifier("RuleCell_\(id)")
        let cell: NSTableCellView
        let lbl: NSTextField
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView,
           let existingLbl = reused.textField {
            cell = reused
            lbl = existingLbl
        } else {
            cell = NSTableCellView()
            cell.identifier = cellID
            let tf = NSTextField(labelWithString: "")
            tf.font = .systemFont(ofSize: 11.5)
            tf.lineBreakMode = .byTruncatingTail
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf)
            cell.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            lbl = tf
        }
        switch id {
        case "cat": lbl.stringValue = cat.categoryPath
        case "kw": lbl.stringValue = cat.ocrRules.map(\.pattern).joined(separator: ", ")
        case "pr": lbl.stringValue = cat.visionPrompts.joined(separator: "; ")
        default: lbl.stringValue = ""
        }
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        let row = tableView.selectedRow
        selectedIndex = row
        guard row >= 0, row < workingRuleSet.categories.count else {
            pathField.stringValue = ""
            keywordsField.stringValue = ""
            promptsField.stringValue = ""
            return
        }
        let cat = workingRuleSet.categories[row]
        pathField.stringValue = cat.categoryPath
        keywordsField.stringValue = cat.ocrRules.map(\.pattern).joined(separator: ", ")
        promptsField.stringValue = cat.visionPrompts.joined(separator: "; ")
    }

    private static func sanitizeCategoryPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .replacingOccurrences(of: "\0", with: "")
        let parts = trimmed.split(separator: "/").map { seg -> String in
            let s = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty || s == "." || s == ".." { return "" }
            return s
        }.filter { !$0.isEmpty }
        return parts.joined(separator: "/")
    }

    @objc private func saveCurrentRow() {
        let catPath = Self.sanitizeCategoryPath(pathField.stringValue)
        guard !catPath.isEmpty else { return }
        pathField.stringValue = catPath
        let kwList = keywordsField.stringValue
            .components(separatedBy: CharacterSet(charactersIn: ",，"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let ocrRules = kwList.enumerated().map { idx, kw in
            SmartClassifyPatternRule(pattern: kw, weight: 6.0, tag: "kw_\(idx)")
        }
        var prompts = promptsField.stringValue
            .components(separatedBy: CharacterSet(charactersIn: ";；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if prompts.isEmpty {
            prompts = ["screenshot or image of \(catPath)"]
        }
        let existingVision = (selectedIndex >= 0 && selectedIndex < workingRuleSet.categories.count)
            ? workingRuleSet.categories[selectedIndex].visionLabels
            : [:]
        let newRule = SmartClassifyCategoryRule(
            categoryPath: catPath,
            ocrRules: ocrRules,
            visionLabels: existingVision,
            visionPrompts: prompts
        )
        if selectedIndex >= 0 && selectedIndex < workingRuleSet.categories.count {
            workingRuleSet.categories[selectedIndex] = newRule
        } else {
            workingRuleSet.categories.append(newRule)
            selectedIndex = workingRuleSet.categories.count - 1
        }
        didRestoreDefaults = false
        workingRuleSet.name = L("自定义规则", "Custom Rules")
        tableView.reloadData()
        tableView.selectRowIndexes(IndexSet(integer: selectedIndex), byExtendingSelection: false)
        reloadMeta()
    }

    @objc private func addRule() {
        didRestoreDefaults = false
        let newRule = SmartClassifyCategoryRule(
            categoryPath: L("新分类", "New Category"),
            ocrRules: [],
            visionLabels: [:],
            visionPrompts: ["screenshot or image"]
        )
        workingRuleSet.categories.append(newRule)
        workingRuleSet.name = L("自定义规则", "Custom Rules")
        tableView.reloadData()
        let newIdx = workingRuleSet.categories.count - 1
        tableView.selectRowIndexes(IndexSet(integer: newIdx), byExtendingSelection: false)
        tableView.scrollRowToVisible(newIdx)
        reloadMeta()
        window?.makeFirstResponder(pathField)
    }

    @objc private func deleteSelectedRule() {
        let row = tableView.selectedRow
        guard row >= 0, row < workingRuleSet.categories.count else { return }
        didRestoreDefaults = false
        workingRuleSet.categories.remove(at: row)
        workingRuleSet.name = L("自定义规则", "Custom Rules")
        tableView.reloadData()
        let next = min(row, workingRuleSet.categories.count - 1)
        if next >= 0 {
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        }
        reloadMeta()
    }

    @objc private func mergeSelectedRule() {
        let row = tableView.selectedRow
        guard row >= 0, row < workingRuleSet.categories.count else { return }
        let sourcePath = workingRuleSet.categories[row].categoryPath
        let candidates = workingRuleSet.categories.map(\.categoryPath).filter { $0 != sourcePath }
        guard !candidates.isEmpty else { return }

        let alert = NSAlert()
        alert.messageText = L("合并分类「\(sourcePath)」", "Merge Category \"\(sourcePath)\"")
        alert.informativeText = L("选择要并入的目标分类，系统会自动合并两者的关键词与视觉提示词：", "Choose target category to merge into (keywords and visual prompts will be combined):")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 340, height: 54)
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 28, width: 340, height: 24), pullsDown: false)
        popup.addItems(withTitles: candidates)
        let srcDiskURL = targetDirectory.appendingPathComponent(sourcePath)
        var isDir: ObjCBool = false
        let hasDiskFolder = FileManager.default.fileExists(atPath: srcDiskURL.path, isDirectory: &isDir) && isDir.boolValue
        let moveDiskCheck = NSButton(checkboxWithTitle: L("同时将磁盘中源文件夹内的图片合并到目标目录", "Also move images from the source folder on disk into the target folder"), target: nil, action: nil)
        moveDiskCheck.state = hasDiskFolder ? .on : .off
        moveDiskCheck.isEnabled = hasDiskFolder
        stack.addArrangedSubview(popup)
        stack.addArrangedSubview(moveDiskCheck)
        alert.accessoryView = stack
        alert.addButton(withTitle: L("合并", "Merge"))
        alert.addButton(withTitle: L("取消", "Cancel"))

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .alertFirstButtonReturn, let targetPath = popup.selectedItem?.title else { return }
            self.didRestoreDefaults = false
            if moveDiskCheck.state == .on && hasDiskFolder {
                let suggestion = SmartClassifyFolderSuggestion(action: "merge", sourcePath: sourcePath, targetPath: targetPath, reason: L("用户手动合并", "Manual user merge"))
                do {
                    let res = try VisionAddonBridge.executeFolderConsolidation(suggestions: [suggestion], in: self.targetDirectory, ruleSet: self.workingRuleSet)
                    self.workingRuleSet = res.updatedRuleSet
                } catch {
                    let errAlert = NSAlert()
                    errAlert.alertStyle = .warning
                    errAlert.messageText = L("合并磁盘文件夹失败", "Failed to Merge Folders on Disk")
                    errAlert.informativeText = L("已仅保留规则合并，磁盘文件未被删除：\(error.localizedDescription)", "Only category rules were merged; disk files were not deleted: \(error.localizedDescription)")
                    if let w = self.window {
                        errAlert.beginSheetModal(for: w, completionHandler: nil)
                    } else {
                        errAlert.runModal()
                    }
                    self.workingRuleSet = VisionAddonBridge.mergeRuleCategories(in: self.workingRuleSet, from: sourcePath, into: targetPath)
                }
            } else {
                self.workingRuleSet = VisionAddonBridge.mergeRuleCategories(in: self.workingRuleSet, from: sourcePath, into: targetPath)
            }
            self.tableView.reloadData()
            if let idx = self.workingRuleSet.categories.firstIndex(where: { $0.categoryPath == targetPath }) {
                self.tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
                self.tableView.scrollRowToVisible(idx)
            }
            self.reloadMeta()
        }
        if let win = self.window {
            alert.beginSheetModal(for: win, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    @objc private func importJSON() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .OK, let url = panel.url else { return }
            do {
                let data = try Data(contentsOf: url)
                let decoded = try JSONDecoder().decode(SmartClassifyRuleSet.self, from: data)
                self.didRestoreDefaults = false
                self.workingRuleSet = decoded
                self.tableView.reloadData()
                self.reloadMeta()
                if !self.workingRuleSet.categories.isEmpty {
                    self.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = L("导入失败", "Import Failed")
                alert.informativeText = error.localizedDescription
                if let w = self.window {
                    alert.beginSheetModal(for: w, completionHandler: nil)
                } else {
                    alert.runModal()
                }
            }
        }
        if let win = self.window {
            panel.beginSheetModal(for: win, completionHandler: handleSelection)
        } else {
            handleSelection(panel.runModal())
        }
    }

    @objc private func exportJSON() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "prism_vision_rules.json"
        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .OK, let url = panel.url else { return }
            do {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try enc.encode(self.workingRuleSet)
                try data.write(to: url, options: .atomic)
            } catch {
                let alert = NSAlert()
                alert.messageText = L("导出失败", "Export Failed")
                alert.informativeText = error.localizedDescription
                if let w = self.window {
                    alert.beginSheetModal(for: w, completionHandler: nil)
                } else {
                    alert.runModal()
                }
            }
        }
        if let win = self.window {
            panel.beginSheetModal(for: win, completionHandler: handleSelection)
        } else {
            handleSelection(panel.runModal())
        }
    }

    @objc private func restoreDefaults() {
        // 仅标记待恢复，用户点「应用」时才真正清空持久化提示词，点「取消」无副作用
        didRestoreDefaults = true
        workingRuleSet = .genericDefault
        tableView.reloadData()
        reloadMeta()
        if !workingRuleSet.categories.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    override func cancelOperation(_ sender: Any?) { dismissSheet() }

    @objc private func cancelClose() { dismissSheet() }

    @objc private func applyAndClose() {
        if selectedIndex >= 0 && selectedIndex < workingRuleSet.categories.count {
            let curPath = pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !curPath.isEmpty {
                // 无论用户修改的是路径、OCR 关键词还是视觉提示词，关闭应用前均无条件落盘当前编辑行
                saveCurrentRow()
            }
        }
        onApply(workingRuleSet, L("已应用规则「\(workingRuleSet.name)」（\(workingRuleSet.categories.count) 类）", "Applied rules \"\(workingRuleSet.name)\" (\(workingRuleSet.categories.count) categories)"), didRestoreDefaults)
        dismissSheet()
    }

    private func dismissSheet() {
        if let win = self.window, let parent = win.sheetParent {
            parent.endSheet(win)
            win.orderOut(nil)
        } else {
            self.window?.orderOut(nil)
            self.close()
        }
    }
}

// MARK: - Vision Model Manager Sheet (Hardware-Aware Recommendations, One-Click Switch / Download / Delete)

@MainActor
private final class VisionModelManagerSheet: NSWindowController, NSWindowDelegate {
    private let onChanged: (String?) -> Void
    private var downloadTask: Task<Void, Never>?
    private var cancelToken: ToolLocator.ProcessCancelToken?
    private var downloadEpoch: Int = 0

    private let hardwareLabel = NSTextField(labelWithString: "")
    private let listStack = NSStackView()
    private let customModelField = NSTextField(string: "")
    private let mirrorField = NSTextField(string: "")
    private let downloadStatusLabel = NSTextField(labelWithString: L("仅在点击下载时联网，平时 100% 离线运行", "Network is used only during download; runs 100% offline otherwise"))
    private let progressBar = NSProgressIndicator()
    private let customDownloadBtn = NSButton(title: L("下载并切换", "Download & Switch"), target: nil, action: nil)
    private let cancelDownloadBtn = NSButton(title: L("取消", "Cancel"), target: nil, action: nil)
    private let closeBtn = NSButton(title: L("完成", "Done"), target: nil, action: nil)

    init(onChanged: @escaping (String?) -> Void) {
        self.onChanged = onChanged
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = L("视觉模型管理", "Vision Models")
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self
        buildUI()
        reloadModelRows()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])

        let hwBox = NSBox()
        hwBox.boxType = .custom
        hwBox.cornerRadius = 8
        hwBox.borderWidth = 1
        hwBox.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.35)
        hwBox.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.08)
        hwBox.contentViewMargins = NSSize(width: 12, height: 8)
        hwBox.translatesAutoresizingMaskIntoConstraints = false

        hardwareLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        hardwareLabel.stringValue = VisionAddonBridge.hardwareSummaryDescription()
        hardwareLabel.translatesAutoresizingMaskIntoConstraints = false
        hwBox.contentView?.addSubview(hardwareLabel)
        if let cv = hwBox.contentView {
            NSLayoutConstraint.activate([
                hardwareLabel.topAnchor.constraint(equalTo: cv.topAnchor),
                hardwareLabel.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                hardwareLabel.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                hardwareLabel.trailingAnchor.constraint(equalTo: cv.trailingAnchor)
            ])
        }
        root.addArrangedSubview(hwBox)
        hwBox.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 8
        listStack.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(listStack)
        listStack.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let customBox = NSBox()
        customBox.boxType = .custom
        customBox.cornerRadius = 8
        customBox.borderWidth = 1
        customBox.borderColor = .separatorColor
        customBox.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.5)
        customBox.contentViewMargins = NSSize(width: 10, height: 8)
        customBox.translatesAutoresizingMaskIntoConstraints = false

        let customCol = NSStackView()
        customCol.orientation = .vertical
        customCol.alignment = .leading
        customCol.spacing = 6
        customCol.translatesAutoresizingMaskIntoConstraints = false

        let customRow = NSStackView()
        customRow.orientation = .horizontal
        customRow.alignment = .centerY
        customRow.spacing = 8
        let customLbl = NSTextField(labelWithString: L("自定义 ID", "Custom ID"))
        customLbl.font = .systemFont(ofSize: 11.5)
        customModelField.placeholderString = L("例如 google/siglip2-large-patch16-384", "e.g., google/siglip2-large-patch16-384")
        customModelField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        customDownloadBtn.bezelStyle = .rounded
        customDownloadBtn.controlSize = .small
        customDownloadBtn.target = self
        customDownloadBtn.action = #selector(downloadCustomModel)
        customRow.addArrangedSubview(customLbl)
        customRow.addArrangedSubview(customModelField)
        customRow.addArrangedSubview(customDownloadBtn)

        let mirrorRow = NSStackView()
        mirrorRow.orientation = .horizontal
        mirrorRow.alignment = .centerY
        mirrorRow.spacing = 8
        let mirrorLbl = NSTextField(labelWithString: L("下载镜像", "Mirror URL"))
        mirrorLbl.font = .systemFont(ofSize: 11.5)
        mirrorField.placeholderString = L("可选，留空直连官方源", "Optional; leave empty for official source")
        mirrorField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        mirrorField.stringValue = VisionAddonBridge.loadConfig().hfMirrorEndpoint
        mirrorRow.addArrangedSubview(mirrorLbl)
        mirrorRow.addArrangedSubview(mirrorField)

        customCol.addArrangedSubview(customRow)
        customCol.addArrangedSubview(mirrorRow)
        customRow.widthAnchor.constraint(equalTo: customCol.widthAnchor).isActive = true
        mirrorRow.widthAnchor.constraint(equalTo: customCol.widthAnchor).isActive = true

        customBox.contentView?.addSubview(customCol)
        if let cv = customBox.contentView {
            NSLayoutConstraint.activate([
                customCol.topAnchor.constraint(equalTo: cv.topAnchor),
                customCol.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                customCol.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                customCol.trailingAnchor.constraint(equalTo: cv.trailingAnchor)
            ])
        }
        root.addArrangedSubview(customBox)
        customBox.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        progressBar.style = .bar
        progressBar.isIndeterminate = true
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(progressBar)
        progressBar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        downloadStatusLabel.font = .systemFont(ofSize: 11.5)
        downloadStatusLabel.textColor = .secondaryLabelColor
        downloadStatusLabel.lineBreakMode = .byTruncatingMiddle
        root.addArrangedSubview(downloadStatusLabel)

        let footerRow = NSStackView()
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        let importBtn = NSButton(title: L("接入本地目录…", "Link Local Dir…"), target: self, action: #selector(importLocalDir))
        importBtn.bezelStyle = .rounded
        importBtn.controlSize = .small

        cancelDownloadBtn.bezelStyle = .rounded
        cancelDownloadBtn.controlSize = .small
        cancelDownloadBtn.isEnabled = false
        cancelDownloadBtn.target = self
        cancelDownloadBtn.action = #selector(cancelDownload)

        closeBtn.bezelStyle = .rounded
        closeBtn.keyEquivalent = "\r"
        closeBtn.target = self
        closeBtn.action = #selector(closeSheet)

        footerRow.addArrangedSubview(importBtn)
        footerRow.addArrangedSubview(NSView())
        footerRow.addArrangedSubview(cancelDownloadBtn)
        footerRow.addArrangedSubview(closeBtn)
        root.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    private func reloadModelRows() {
        for v in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let st = VisionAddonBridge.status()
        let isDownloading = (downloadTask != nil)

        for preset in VisionModelOption.presets {
            let downloaded = st.downloadedModels.contains(preset.id)
            let isActive = (st.activeModelID == preset.id) && downloaded
            let isRec = (preset.id == st.recommendedModelID)

            let card = NSBox()
            card.boxType = .custom
            card.cornerRadius = 8
            card.borderWidth = isActive ? 1.5 : 1
            card.borderColor = isActive ? .controlAccentColor : .separatorColor
            card.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(isActive ? 0.85 : 0.55)
            card.contentViewMargins = NSSize(width: 12, height: 9)
            card.translatesAutoresizingMaskIntoConstraints = false

            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 10
            row.translatesAutoresizingMaskIntoConstraints = false

            let textCol = NSStackView()
            textCol.orientation = .vertical
            textCol.alignment = .leading
            textCol.spacing = 3
            textCol.setContentHuggingPriority(.defaultLow, for: .horizontal)

            var badges: [String] = []
            if isActive { badges.append(L("使用中", "Active")) }
            if isRec { badges.append(L("推荐", "Recommended")) }
            badges.append(preset.tierBadge)
            if downloaded && !isActive { badges.append(L("已下载", "Downloaded")) }

            let titleLbl = NSTextField(labelWithString: "\(preset.displayName)  [\(badges.joined(separator: " · "))]")
            titleLbl.font = .systemFont(ofSize: 12.5, weight: .semibold)
            titleLbl.textColor = isActive ? .controlAccentColor : .labelColor

            let metaLbl = NSTextField(labelWithString: preset.estimatedSizeText)
            metaLbl.font = .systemFont(ofSize: 11)
            metaLbl.textColor = .secondaryLabelColor
            metaLbl.toolTip = preset.summary

            textCol.addArrangedSubview(titleLbl)
            textCol.addArrangedSubview(metaLbl)

            let btnCol = NSStackView()
            btnCol.orientation = .horizontal
            btnCol.spacing = 6

            if downloaded {
                if !isActive {
                    let useBtn = NSButton(title: L("切换", "Switch"), target: self, action: #selector(switchToPreset(_:)))
                    useBtn.bezelStyle = .rounded
                    useBtn.controlSize = .small
                    useBtn.identifier = NSUserInterfaceItemIdentifier(preset.id)
                    useBtn.isEnabled = !isDownloading
                    btnCol.addArrangedSubview(useBtn)
                }
                let delBtn = NSButton(title: L("删除", "Delete"), target: self, action: #selector(deletePreset(_:)))
                delBtn.bezelStyle = .recessed
                delBtn.controlSize = .small
                delBtn.identifier = NSUserInterfaceItemIdentifier(preset.id)
                delBtn.isEnabled = !isDownloading
                btnCol.addArrangedSubview(delBtn)
            } else {
                let dlBtn = NSButton(title: L("下载", "Download"), target: self, action: #selector(downloadPreset(_:)))
                dlBtn.bezelStyle = .rounded
                dlBtn.controlSize = .small
                dlBtn.identifier = NSUserInterfaceItemIdentifier(preset.id)
                dlBtn.isEnabled = !isDownloading
                btnCol.addArrangedSubview(dlBtn)
            }

            row.addArrangedSubview(textCol)
            row.addArrangedSubview(btnCol)
            card.contentView?.addSubview(row)
            if let cv = card.contentView {
                NSLayoutConstraint.activate([
                    row.topAnchor.constraint(equalTo: cv.topAnchor),
                    row.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
                    row.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                    row.trailingAnchor.constraint(equalTo: cv.trailingAnchor)
                ])
            }
            listStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
    }

    @objc private func switchToPreset(_ sender: NSButton) {
        guard let modelID = sender.identifier?.rawValue else { return }
        do {
            try VisionAddonBridge.setActiveModel(modelID)
            let name = VisionModelOption.preset(for: modelID)?.displayName ?? modelID
            downloadStatusLabel.textColor = .systemGreen
            downloadStatusLabel.stringValue = L("已切换到 \(name)", "Switched to \(name)")
            reloadModelRows()
            onChanged(L("已切换到视觉模型：\(name)", "Switched vision model to: \(name)"))
        } catch {
            downloadStatusLabel.textColor = .systemRed
            downloadStatusLabel.stringValue = L("切换失败：\(error.localizedDescription)", "Switch failed: \(error.localizedDescription)")
        }
    }

    @objc private func deletePreset(_ sender: NSButton) {
        guard let modelID = sender.identifier?.rawValue else { return }
        let name = VisionModelOption.preset(for: modelID)?.displayName ?? modelID
        let alert = NSAlert()
        alert.messageText = L("删除「\(name)」？", "Delete \"\(name)\"?")
        alert.informativeText = L("将释放磁盘空间及该模型专属记忆库。", "Frees disk space and removes this model's visual memory.")
        alert.addButton(withTitle: L("删除", "Delete"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        let performDelete: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .alertFirstButtonReturn else { return }
            do {
                try VisionAddonBridge.deleteDownloadedModel(modelID)
                self.downloadStatusLabel.textColor = .secondaryLabelColor
                self.downloadStatusLabel.stringValue = L("已删除 \(name)", "Deleted \(name)")
                self.reloadModelRows()
                self.onChanged(L("已删除模型：\(name)", "Deleted model: \(name)"))
            } catch {
                self.downloadStatusLabel.textColor = .systemRed
                self.downloadStatusLabel.stringValue = L("删除失败：\(error.localizedDescription)", "Delete failed: \(error.localizedDescription)")
            }
        }
        if let win = self.window {
            alert.beginSheetModal(for: win, completionHandler: performDelete)
        } else {
            performDelete(alert.runModal())
        }
    }

    @objc private func downloadPreset(_ sender: NSButton) {
        guard let modelID = sender.identifier?.rawValue else { return }
        startDownload(modelID: modelID)
    }

    @objc private func downloadCustomModel() {
        let modelID = customModelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else {
            downloadStatusLabel.textColor = .systemOrange
            downloadStatusLabel.stringValue = L("请先输入模型 ID", "Enter a model ID first")
            return
        }
        startDownload(modelID: modelID)
    }

    private func startDownload(modelID: String) {
        let mirror = mirrorField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = ToolLocator.ProcessCancelToken()
        cancelToken = token
        downloadEpoch += 1
        let epoch = downloadEpoch
        progressBar.isHidden = false
        progressBar.startAnimation(nil)
        cancelDownloadBtn.isEnabled = true
        customDownloadBtn.isEnabled = false
        downloadStatusLabel.textColor = .secondaryLabelColor
        downloadStatusLabel.stringValue = L("正在下载 \(modelID)…", "Downloading \(modelID)…")

        downloadTask = Task.detached(priority: .userInitiated) {
            let res = VisionAddonBridge.downloadModel(
                modelID: modelID,
                mirrorEndpoint: mirror,
                cancelToken: token,
                onProgress: { line in
                    Task { @MainActor [weak self] in
                        guard let self, self.downloadEpoch == epoch else { return }
                        self.downloadStatusLabel.stringValue = line
                    }
                }
            )
            await MainActor.run { [weak self] in
                guard let self, self.downloadEpoch == epoch else { return }
                self.downloadTask = nil
                self.cancelToken = nil
                self.progressBar.stopAnimation(nil)
                self.progressBar.isHidden = true
                self.cancelDownloadBtn.isEnabled = false
                self.customDownloadBtn.isEnabled = true
                self.downloadStatusLabel.textColor = res.ok ? .systemGreen : .systemRed
                self.downloadStatusLabel.stringValue = res.message
                self.reloadModelRows()
                if res.ok { self.onChanged(res.message) }
            }
        }
        reloadModelRows()
    }

    @objc private func cancelDownload() {
        downloadEpoch += 1
        cancelToken?.cancel()
        downloadTask?.cancel()
        downloadTask = nil
        cancelToken = nil
        progressBar.stopAnimation(nil)
        progressBar.isHidden = true
        cancelDownloadBtn.isEnabled = false
        customDownloadBtn.isEnabled = true
        downloadStatusLabel.textColor = .systemOrange
        downloadStatusLabel.stringValue = L("已取消下载", "Download canceled")
        reloadModelRows()
    }

    @objc private func importLocalDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = L("请选择已包含 models/ 和 .venv/ 的视觉分类引擎目录", "Select a vision engine directory containing models/ and .venv/")
        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self, resp == .OK, let url = panel.url else { return }
            do {
                _ = try VisionAddonBridge.importFromLocalEngine(sourceDirectory: url)
                self.downloadStatusLabel.textColor = .systemGreen
                self.downloadStatusLabel.stringValue = L("已接入本地模型目录", "Linked local model directory")
                self.reloadModelRows()
                self.onChanged(L("已接入本地视觉模型引擎", "Linked local vision model engine"))
            } catch {
                self.downloadStatusLabel.textColor = .systemRed
                self.downloadStatusLabel.stringValue = L("接入失败：\(error.localizedDescription)", "Failed to link engine: \(error.localizedDescription)")
            }
        }
        if let win = self.window {
            panel.beginSheetModal(for: win, completionHandler: handleSelection)
        } else {
            handleSelection(panel.runModal())
        }
    }

    func windowWillClose(_ notification: Notification) {
        downloadEpoch += 1
        cancelToken?.cancel()
        downloadTask?.cancel()
        downloadTask = nil
        cancelToken = nil
    }

    override func cancelOperation(_ sender: Any?) { closeSheet() }

    @objc private func closeSheet() {
        downloadEpoch += 1
        cancelToken?.cancel()
        downloadTask?.cancel()
        downloadTask = nil
        cancelToken = nil
        if let win = self.window, let parent = win.sheetParent {
            parent.endSheet(win)
            win.orderOut(nil)
        } else {
            self.window?.orderOut(nil)
            self.close()
        }
    }
}
