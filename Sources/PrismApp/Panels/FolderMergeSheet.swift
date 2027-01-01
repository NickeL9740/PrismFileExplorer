import Foundation
import AppKit
import PrismCore

@MainActor
public final class FolderMergeSheet: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private final class AtomicCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private let sourceURL: URL
    private let destinationURL: URL
    private let moveSource: Bool
    private let onCompleted: () -> Void
    private let onOpenCompareStudio: (() -> Void)?
    private let onCancel: (() -> Void)?

    private var currentPlan: MergePlan
    private var planGeneration: Int = 0
    private var activeCancelFlag: AtomicCancelFlag?
    private var isExecutingMerge: Bool = false
    private var didCompleteMerge: Bool = false
    private var didHandOffToCompareStudio: Bool = false

    private let headerLabel = NSTextField(labelWithString: "")
    private let policyLabel = NSTextField(labelWithString: "")
    private let policyPopup = NSPopUpButton()
    private let keepConflictsCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let summaryLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let compareStudioButton = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: "", target: nil, action: nil)
    private let runButton = NSButton(title: "", target: nil, action: nil)

    public init(
        source: URL,
        destination: URL,
        moveSource: Bool = false,
        onOpenCompareStudio: (() -> Void)? = nil,
        onCancel: (() -> Void)? = nil,
        onCompleted: @escaping () -> Void
    ) {
        self.sourceURL = source
        self.destinationURL = destination
        self.moveSource = moveSource
        self.onOpenCompareStudio = onOpenCompareStudio
        self.onCancel = onCancel
        self.onCompleted = onCompleted
        self.currentPlan = MergePlan(sourceRoot: source, destinationRoot: destination, policy: .keepNewer, entries: [])

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 506),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 660, height: 420)
        super.init(window: win)
        win.delegate = self
        setupUI()
        applyLocalization()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )
        schedulePlanCalculation(policy: .keepNewer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private var shouldTrashConflictingSources: Bool {
        keepConflictsCheckbox.state != .on
    }

    private func setupUI() {
        guard let root = window?.contentView else { return }

        headerLabel.font = .systemFont(ofSize: 12)
        headerLabel.frame = NSRect(x: 16, y: 448, width: 728, height: 42)
        headerLabel.autoresizingMask = [.width, .minYMargin]
        root.addSubview(headerLabel)

        policyLabel.frame = NSRect(x: 16, y: 412, width: 108, height: 22)
        policyLabel.autoresizingMask = [.minYMargin]
        root.addSubview(policyLabel)

        policyPopup.frame = NSRect(x: 126, y: 409, width: 280, height: 26)
        policyPopup.addItems(withTitles: MergeConflictPolicy.allCases.map(\.localizedName))
        policyPopup.target = self
        policyPopup.action = #selector(policyChanged)
        policyPopup.autoresizingMask = [.minYMargin]
        root.addSubview(policyPopup)

        keepConflictsCheckbox.frame = NSRect(x: 418, y: 412, width: 326, height: 20)
        keepConflictsCheckbox.state = .off
        keepConflictsCheckbox.target = self
        keepConflictsCheckbox.action = #selector(keepConflictsCheckboxChanged)
        keepConflictsCheckbox.autoresizingMask = [.width, .minYMargin]
        keepConflictsCheckbox.isHidden = !moveSource
        root.addSubview(keepConflictsCheckbox)

        summaryLabel.frame = NSRect(x: 16, y: 374, width: 728, height: 28)
        summaryLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.maximumNumberOfLines = 2
        summaryLabel.lineBreakMode = .byWordWrapping
        summaryLabel.autoresizingMask = [.width, .minYMargin]
        root.addSubview(summaryLabel)

        let cols: [(String, CGFloat)] = [
            ("rel", 350),
            ("action", 170),
            ("hash", 110),
            ("size", 80)
        ]
        for (id, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.width = w
            tableView.addTableColumn(c)
        }
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 22

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 58, width: 728, height: 308))
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autoresizingMask = [.width, .height]
        root.addSubview(scroll)

        compareStudioButton.bezelStyle = .rounded
        compareStudioButton.target = self
        compareStudioButton.action = #selector(openCompareStudioAction)
        compareStudioButton.frame = NSRect(x: 16, y: 14, width: 196, height: 30)
        compareStudioButton.autoresizingMask = [.maxXMargin, .maxYMargin]
        compareStudioButton.isHidden = (onOpenCompareStudio == nil)
        root.addSubview(compareStudioButton)

        cancelButton.target = self
        cancelButton.action = #selector(closeSheet)
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.frame = NSRect(x: 528, y: 14, width: 90, height: 30)
        cancelButton.autoresizingMask = [.minXMargin, .maxYMargin]
        root.addSubview(cancelButton)

        runButton.target = self
        runButton.action = #selector(executeMerge)
        runButton.bezelStyle = .rounded
        runButton.keyEquivalent = "\r"
        runButton.frame = NSRect(x: 626, y: 14, width: 118, height: 30)
        runButton.autoresizingMask = [.minXMargin, .maxYMargin]
        root.addSubview(runButton)
    }

    @objc private func handleLanguageChanged() {
        applyLocalization()
    }

    private func applyLocalization() {
        window?.title = L("智能目录合并 (SHA-256 校验) — \(sourceURL.lastPathComponent)", "Smart Folder Merge (SHA-256) — \(sourceURL.lastPathComponent)")
        let modeHint = moveSource
            ? L("移动合并（同卷直接移入，冲突副本移入废纸篓，一致冗余清理，完成后移除空源目录）", "Move Merge (same-volume move; conflict copies moved to Trash; identical duplicates cleaned; removes empty source folder)")
            : L("复制合并（保留源目录）", "Copy Merge (keeps source folder)")
        headerLabel.stringValue = L("源目录：\(sourceURL.path)\n目标目录：\(destinationURL.path)  ·  \(modeHint)", "Source: \(sourceURL.path)\nDestination: \(destinationURL.path)  ·  \(modeHint)")
        policyLabel.stringValue = L("冲突合并规则：", "Conflict Policy:")

        let selectedIdx = max(0, policyPopup.indexOfSelectedItem)
        policyPopup.removeAllItems()
        policyPopup.addItems(withTitles: MergeConflictPolicy.allCases.map(\.localizedName))
        if selectedIdx < MergeConflictPolicy.allCases.count {
            policyPopup.selectItem(at: selectedIdx)
        }

        keepConflictsCheckbox.title = L("保留源端冲突文件在原处（不移入废纸篓）", "Keep conflicting source files in place (don't Trash)")
        compareStudioButton.title = L("展开左右对比视图…", "Open Side-by-Side Compare…")
        cancelButton.title = L("取消", "Cancel")
        runButton.title = moveSource ? L("立即移动合并", "Move & Merge") : L("开始复制合并", "Copy & Merge")

        let colTitles: [String: String] = [
            "rel": L("相对路径", "Relative Path"),
            "action": L("执行动作", "Action"),
            "hash": L("SHA-256 比对", "SHA-256 Check"),
            "size": L("源大小", "Source Size")
        ]
        for col in tableView.tableColumns {
            if let t = colTitles[col.identifier.rawValue] {
                col.title = t
            }
        }
        refreshSummary()
        tableView.reloadData()
    }

    @objc private func policyChanged() {
        let idx = policyPopup.indexOfSelectedItem
        let all = MergeConflictPolicy.allCases
        guard idx >= 0 && idx < all.count else { return }
        let policy = all[idx]
        schedulePlanCalculation(policy: policy)
    }

    @objc private func keepConflictsCheckboxChanged() {
        refreshSummary()
        tableView.reloadData()
    }

    @objc private func openCompareStudioAction() {
        guard !isExecutingMerge else { return }
        didHandOffToCompareStudio = true
        let open = onOpenCompareStudio
        window?.close()
        open?()
    }

    private func schedulePlanCalculation(policy: MergeConflictPolicy) {
        planGeneration += 1
        let expectedGen = planGeneration
        runButton.isEnabled = false
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.stringValue = L("正在计算合并方案并执行 SHA-256 比对…", "Computing merge plan and verifying SHA-256 hashes…")
        let src = sourceURL
        let dst = destinationURL
        Task { @MainActor [weak self] in
            let plan = await Task.detached(priority: .userInitiated) {
                FolderMergeEngine.planMerge(source: src, destination: dst, policy: policy)
            }.value
            guard let self, self.planGeneration == expectedGen else { return }
            self.currentPlan = plan
            self.runButton.isEnabled = !plan.entries.isEmpty
            self.refreshSummary()
            self.tableView.reloadData()
        }
    }

    private func refreshSummary() {
        let ignoredSuffix = currentPlan.ignoredSystemFilesCount > 0
            ? L(" · 已忽略 \(currentPlan.ignoredSystemFilesCount) 个系统元数据文件", " · Ignored \(currentPlan.ignoredSystemFilesCount) system file(s)")
            : ""
        if currentPlan.overwriteCount == 0 && currentPlan.keepBothCount == 0 && currentPlan.policySkipCount == 0 && currentPlan.identicalSkipCount == 0 && currentPlan.copyNewCount > 0 {
            summaryLabel.textColor = .systemGreen
            summaryLabel.stringValue = (moveSource
                ? L("✓ 无文件名冲突，将直接移入 \(currentPlan.copyNewCount) 个新文件（不进废纸篓，完成后移除空源目录）", "✓ No conflicts — \(currentPlan.copyNewCount) new file(s) will move directly (zero Trash clutter; empty source removed)")
                : L("✓ 无文件名冲突，将直接复制 \(currentPlan.copyNewCount) 个新文件", "✓ No conflicts — \(currentPlan.copyNewCount) new file(s) will be copied directly")) + ignoredSuffix
        } else if moveSource {
            summaryLabel.textColor = .secondaryLabelColor
            let trashCount = currentPlan.overwriteCount + (shouldTrashConflictingSources ? currentPlan.policySkipCount : 0)
            let keepSrcCount = shouldTrashConflictingSources ? 0 : currentPlan.policySkipCount
            let cleanTail = keepSrcCount == 0
                ? L("完成后自动清理空源目录", "empty source auto-removed")
                : L("\(keepSrcCount) 项保留在源目录", "\(keepSrcCount) kept in source")
            summaryLabel.stringValue = L(
                "直接移入 \(currentPlan.copyNewCount) ｜ 覆盖 \(currentPlan.overwriteCount) ｜ 保留两者 \(currentPlan.keepBothCount) ｜ 永久删除同内容冗余 \(currentPlan.identicalSkipCount) ｜ 移入废纸篓 \(trashCount) ｜ \(cleanTail)\(ignoredSuffix)",
                "Move \(currentPlan.copyNewCount) | Overwrite \(currentPlan.overwriteCount) | Keep Both \(currentPlan.keepBothCount) | Permanently Remove Identical \(currentPlan.identicalSkipCount) | To Trash \(trashCount) | \(cleanTail)\(ignoredSuffix)"
            )
        } else {
            summaryLabel.textColor = .secondaryLabelColor
            summaryLabel.stringValue = L(
                "总计 \(currentPlan.entries.count) 项 ｜ 新增 \(currentPlan.copyNewCount) ｜ 覆盖 \(currentPlan.overwriteCount) ｜ 保留两者 \(currentPlan.keepBothCount) ｜ 哈希一致 \(currentPlan.identicalSkipCount) ｜ 规则跳过 \(currentPlan.policySkipCount)\(ignoredSuffix)",
                "Total \(currentPlan.entries.count) | New \(currentPlan.copyNewCount) | Overwrite \(currentPlan.overwriteCount) | Keep Both \(currentPlan.keepBothCount) | Identical \(currentPlan.identicalSkipCount) | Skip \(currentPlan.policySkipCount)\(ignoredSuffix)"
            )
        }
    }

    @objc private func executeMerge() {
        runButton.isEnabled = false
        policyPopup.isEnabled = false
        keepConflictsCheckbox.isEnabled = false
        compareStudioButton.isEnabled = false
        isExecutingMerge = true
        let cancelFlag = AtomicCancelFlag()
        activeCancelFlag = cancelFlag
        let plan = currentPlan
        let move = moveSource
        let trashConflicts = shouldTrashConflictingSources
        let taskID = "merge-\(UUID().uuidString.prefix(8))"
        let count = plan.entries.count
        StatusBarTaskItem.post(StatusBarTaskItem(
            id: taskID,
            kind: L("合并", "Merge"),
            title: L("目录合并（\(count) 项）", "Folder Merge (\(count) items)"),
            detail: move ? L("移动模式", "Move Mode") : L("复制模式", "Copy Mode"),
            completed: 0,
            total: max(1, count),
            fraction: 0.0,
            tone: .accent
        ))
        Task { @MainActor [weak self] in
            let report = await Task.detached(priority: .userInitiated) {
                FolderMergeEngine.execute(
                    plan: plan,
                    moveSource: move,
                    trashConflictingSourcesOnSkip: trashConflicts,
                    progress: { done, total in
                        let safeTotal = max(1, total)
                        if done == safeTotal || done % 5 == 0 {
                            let frac = min(1.0, Double(done) / Double(safeTotal))
                            Task { @MainActor in
                                StatusBarTaskItem.post(StatusBarTaskItem(
                                    id: taskID,
                                    kind: L("合并", "Merge"),
                                    title: L("目录合并（\(done)/\(safeTotal)）", "Folder Merge (\(done)/\(safeTotal))"),
                                    detail: move ? L("移动模式", "Move Mode") : L("复制模式", "Copy Mode"),
                                    completed: done,
                                    total: safeTotal,
                                    fraction: frac,
                                    tone: .accent
                                ))
                            }
                        }
                    },
                    isCancelled: { cancelFlag.isCancelled }
                )
            }.value
            let wasCancelled = cancelFlag.isCancelled
            StatusBarTaskItem.post(StatusBarTaskItem(
                id: taskID,
                kind: L("合并", "Merge"),
                title: wasCancelled
                    ? L("目录合并已取消", "Folder Merge Cancelled")
                    : (report.errors.isEmpty ? L("目录合并完成", "Folder Merge Complete") : L("目录合并完成（含错误）", "Folder Merge Completed with Errors")),
                detail: L("移入 \(report.copiedCount) · 覆盖 \(report.overwrittenCount) · 废纸篓 \(report.trashedRedundantCount)", "Moved \(report.copiedCount) · Overwritten \(report.overwrittenCount) · Trashed \(report.trashedRedundantCount)"),
                completed: count,
                total: max(1, count),
                fraction: 1.0,
                isFinished: true,
                tone: wasCancelled ? .warning : (report.errors.isEmpty ? .success : .warning)
            ))
            guard let self else { return }
            self.isExecutingMerge = false
            self.activeCancelFlag = nil
            self.didCompleteMerge = !wasCancelled
            self.onCompleted()
            if wasCancelled {
                self.window?.close()
                return
            }
            let alert = NSAlert()
            alert.messageText = report.errors.isEmpty ? L("目录合并完成", "Folder Merge Complete") : L("目录合并完成（含部分错误）", "Folder Merge Completed with Partial Errors")
            let rootNote = report.removedSourceRoot ? L("\n已自动清理空源目录。", "\nEmpty source folder was automatically removed.") : ""
            alert.informativeText = L(
                "移入/新增：\(report.copiedCount) ｜ 覆盖：\(report.overwrittenCount) ｜ 重命名保留：\(report.renamedCount) ｜ 跳过/去重：\(report.skippedCount) ｜ 冲突多余进废纸篓：\(report.trashedRedundantCount)\(rootNote)",
                "Moved/New: \(report.copiedCount) | Overwritten: \(report.overwrittenCount) | Kept Both: \(report.renamedCount) | Skipped/Deduped: \(report.skippedCount) | Redundant to Trash: \(report.trashedRedundantCount)\(rootNote)"
            ) + (report.errors.isEmpty ? "" : L("\n\n错误：\n\(report.errors.prefix(5).joined(separator: "\n"))", "\n\nErrors:\n\(report.errors.prefix(5).joined(separator: "\n"))"))
            if let w = self.window {
                alert.beginSheetModal(for: w) { [weak self] _ in
                    self?.window?.close()
                }
            } else {
                alert.runModal()
                self.window?.close()
            }
        }
    }

    @objc private func closeSheet() {
        if isExecutingMerge {
            activeCancelFlag?.cancel()
            summaryLabel.stringValue = L("正在安全中止合并，剩余源目录将保持原样…", "Cancelling merge safely; remaining source files will be preserved…")
            return
        }
        window?.close()
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isExecutingMerge {
            activeCancelFlag?.cancel()
            summaryLabel.stringValue = L("正在安全中止合并，剩余源目录将保持原样…", "Cancelling merge safely; remaining source files will be preserved…")
            return false
        }
        return true
    }

    public func windowWillClose(_ notification: Notification) {
        if isExecutingMerge {
            activeCancelFlag?.cancel()
        }
        if !didCompleteMerge && !didHandOffToCompareStudio {
            onCancel?()
        }
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        currentPlan.entries.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < currentPlan.entries.count else { return nil }
        let entry = currentPlan.entries[row]
        let tf = NSTextField(labelWithString: "")
        tf.font = .systemFont(ofSize: 12)
        tf.lineBreakMode = .byTruncatingMiddle
        switch tableColumn?.identifier.rawValue {
        case "rel": tf.stringValue = entry.relativePath
        case "action": tf.stringValue = entry.action.localizedName(moveSource: moveSource, trashConflicts: shouldTrashConflictingSources)
        case "hash": tf.stringValue = entry.hashMatched ? L("完全一致 ✓", "Identical ✓") : (entry.destinationSize == nil ? L("新文件", "New File") : L("内容不同", "Content Differs"))
        case "size": tf.stringValue = ByteCountFormatter.string(fromByteCount: entry.sourceSize, countStyle: .file)
        default: break
        }
        return tf
    }
}
