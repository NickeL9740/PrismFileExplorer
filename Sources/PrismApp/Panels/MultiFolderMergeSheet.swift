import Foundation
import AppKit
import PrismCore

/// 多选同级目录智能合并面板（支持目标目录选择/新建、SHA-256 内容去重、冲突策略与源目录安全回收）
@MainActor
public final class MultiFolderMergeSheet: NSWindowController, NSWindowDelegate {
    private final class AtomicCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
        func cancel() {
            lock.lock(); cancelled = true; lock.unlock()
        }
    }

    private let sourceFolders: [URL]
    private let parentDirectory: URL
    private let onComplete: (FolderMergeEngine.MultiFolderMergeReport) -> Void

    private let targetModePopup = NSPopUpButton()
    private let specificFolderPopup = NSPopUpButton()
    private let customNameField = NSTextField()
    private let duplicateModePopup = NSPopUpButton()
    private let conflictPolicyPopup = NSPopUpButton()
    private let trashSourcesCheck = NSButton(checkboxWithTitle: L("合并完成后自动清理已清空的源目录", "Remove emptied source folders after merge"), target: nil, action: nil)
    private let progressBar = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let mergeButton = NSButton(title: L("开始合并", "Start Merge"), target: nil, action: nil)
    private let cancelButton = NSButton(title: L("取消", "Cancel"), target: nil, action: nil)

    public init(
        sourceFolders: [URL],
        parentDirectory: URL,
        onComplete: @escaping (FolderMergeEngine.MultiFolderMergeReport) -> Void
    ) {
        self.sourceFolders = sourceFolders
        self.parentDirectory = parentDirectory
        self.onComplete = onComplete

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 390),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = L("智能合并 \(sourceFolders.count) 个目录", "Smart Merge \(sourceFolders.count) Folders")
        super.init(window: panel)
        panel.delegate = self
        setupUI()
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
        window?.title = L("智能合并 \(sourceFolders.count) 个目录", "Smart Merge \(sourceFolders.count) Folders")
        mergeButton.title = L("开始合并", "Start Merge")
        cancelButton.title = L("取消", "Cancel")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        guard let root = window?.contentView else { return }

        let header = NSTextField(labelWithString: L("已选中 \(sourceFolders.count) 个同级目录：", "Selected \(sourceFolders.count) sibling folders:"))
        header.font = .systemFont(ofSize: 13, weight: .semibold)
        header.frame = NSRect(x: 20, y: 348, width: 480, height: 20)
        root.addSubview(header)

        let listText = sourceFolders.prefix(6).map { "• \($0.lastPathComponent)" }.joined(separator: "   ")
            + (sourceFolders.count > 6 ? L("   …等共 \(sourceFolders.count) 项", "   … \(sourceFolders.count) total") : "")
        let listLabel = NSTextField(wrappingLabelWithString: listText)
        listLabel.font = .systemFont(ofSize: 11.5)
        listLabel.textColor = .secondaryLabelColor
        listLabel.frame = NSRect(x: 20, y: 306, width: 480, height: 38)
        root.addSubview(listLabel)

        // 1. 目标目录策略
        let targetLbl = NSTextField(labelWithString: L("合并目标目录：", "Destination Folder:"))
        targetLbl.font = .systemFont(ofSize: 12, weight: .medium)
        targetLbl.frame = NSRect(x: 20, y: 270, width: 110, height: 20)
        root.addSubview(targetLbl)

        targetModePopup.frame = NSRect(x: 136, y: 266, width: 364, height: 26)
        targetModePopup.addItems(withTitles: [
            L("合并到最早创建的目录（保留最旧目录）", "Merge into oldest created folder"),
            L("合并到最新修改的目录（保留最新目录）", "Merge into most recently modified folder"),
            L("指定其中一个选中目录作为目标", "Pick one of the selected folders as destination"),
            L("新建自定义名称的汇总目录", "Create a new custom-named summary folder")
        ])
        targetModePopup.target = self
        targetModePopup.action = #selector(targetModeChanged)
        root.addSubview(targetModePopup)

        specificFolderPopup.frame = NSRect(x: 136, y: 232, width: 364, height: 26)
        for folder in sourceFolders {
            specificFolderPopup.addItem(withTitle: folder.lastPathComponent)
        }
        specificFolderPopup.isHidden = true
        root.addSubview(specificFolderPopup)

        customNameField.frame = NSRect(x: 136, y: 232, width: 364, height: 24)
        customNameField.placeholderString = L("输入新汇总目录名称，例如：合并汇总", "Enter new folder name, e.g. Merged")
        customNameField.stringValue = L("\(sourceFolders.first?.lastPathComponent ?? "合并")_汇总", "\(sourceFolders.first?.lastPathComponent ?? "Merged")_Combined")
        customNameField.isHidden = true
        root.addSubview(customNameField)

        // 2. 去重检测方式
        let dupLbl = NSTextField(labelWithString: L("重复文件检测：", "Duplicate Detection:"))
        dupLbl.font = .systemFont(ofSize: 12, weight: .medium)
        dupLbl.frame = NSRect(x: 20, y: 194, width: 110, height: 20)
        root.addSubview(dupLbl)

        duplicateModePopup.frame = NSRect(x: 136, y: 190, width: 364, height: 26)
        for m in FolderMergeEngine.MultiFolderDuplicateMode.allCases {
            duplicateModePopup.addItem(withTitle: m.localizedName)
        }
        root.addSubview(duplicateModePopup)

        // 3. 同名冲突策略
        let policyLbl = NSTextField(labelWithString: L("同名冲突策略：", "Name Conflict Policy:"))
        policyLbl.font = .systemFont(ofSize: 12, weight: .medium)
        policyLbl.frame = NSRect(x: 20, y: 154, width: 110, height: 20)
        root.addSubview(policyLbl)

        conflictPolicyPopup.frame = NSRect(x: 136, y: 150, width: 364, height: 26)
        for p in MergeConflictPolicy.allCases {
            conflictPolicyPopup.addItem(withTitle: p.localizedName)
        }
        root.addSubview(conflictPolicyPopup)

        // 4. 回收空源目录开关
        trashSourcesCheck.state = .on
        trashSourcesCheck.font = .systemFont(ofSize: 12)
        trashSourcesCheck.frame = NSRect(x: 20, y: 114, width: 480, height: 22)
        root.addSubview(trashSourcesCheck)

        // 5. 进度与状态
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.frame = NSRect(x: 20, y: 80, width: 480, height: 14)
        progressBar.isHidden = true
        root.addSubview(progressBar)

        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.frame = NSRect(x: 20, y: 54, width: 480, height: 18)
        statusLabel.stringValue = L("提示：同卷合并采用极速原子移动，内容相同的重复文件将自动跳过。", "Tip: Same-volume merges use instant atomic moves; byte-identical duplicates are skipped automatically.")
        root.addSubview(statusLabel)

        // 6. 操作按钮
        cancelButton.frame = NSRect(x: 316, y: 14, width: 84, height: 30)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        root.addSubview(cancelButton)

        mergeButton.frame = NSRect(x: 410, y: 14, width: 90, height: 30)
        mergeButton.bezelStyle = .rounded
        mergeButton.keyEquivalent = "\r"
        mergeButton.target = self
        mergeButton.action = #selector(mergeClicked)
        root.addSubview(mergeButton)
    }

    @objc private func targetModeChanged() {
        let idx = targetModePopup.indexOfSelectedItem
        specificFolderPopup.isHidden = (idx != 2)
        customNameField.isHidden = (idx != 3)
    }

    private func resolveTargetDirectory() -> URL {
        let idx = targetModePopup.indexOfSelectedItem
        guard let fallbackFolder = sourceFolders.first else {
            return parentDirectory
        }
        switch idx {
        case 0: // 最旧目录
            return sourceFolders.min { a, b in
                let da = (try? a.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantFuture
                let db = (try? b.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantFuture
                return da < db
            } ?? fallbackFolder
        case 1: // 最新目录
            return sourceFolders.max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            } ?? fallbackFolder
        case 2: // 指定目录
            let pick = specificFolderPopup.indexOfSelectedItem
            return (pick >= 0 && pick < sourceFolders.count) ? sourceFolders[pick] : fallbackFolder
        default: // 新建自定义目录
            let raw = customNameField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "..", with: "_")
            let name = (raw.isEmpty || raw == "." || raw == "..") ? L("合并汇总", "Merged") : raw
            return FolderMergeEngine.uniqueDestinationURL(for: parentDirectory.appendingPathComponent(name, isDirectory: true))
        }
    }

    @objc private func cancelClicked() {
        if let flag = activeCancelFlag {
            flag.cancel()
            statusLabel.stringValue = L("正在安全中止合并，等待当前文件完成…", "Cancelling merge safely after current file…")
            return
        }
        closeSheet()
    }

    private var activeCancelFlag: AtomicCancelFlag?
    private var isExecutingMerge = false

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isExecutingMerge {
            activeCancelFlag?.cancel()
            statusLabel.stringValue = L("正在安全中止合并，等待当前文件完成…", "Cancelling merge safely after current file…")
            return false
        }
        return true
    }

    @objc private func mergeClicked() {
        guard !sourceFolders.isEmpty, !isExecutingMerge else { return }
        let targetDir = resolveTargetDirectory()
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = L("确认将 \(sourceFolders.count) 个目录合并到「\(targetDir.lastPathComponent)」？", "Merge \(sourceFolders.count) folders into \"\(targetDir.lastPathComponent)\"?")
        confirm.informativeText = L("文件将直接移入目标目录，冲突副本将移入废纸篓；哈希完全相同的冗余副本会被永久删除（不可撤销）。", "Files will be moved into the target folder and conflicting copies go to Trash; byte-identical redundant copies will be permanently removed (irreversible).")
        confirm.addButton(withTitle: L("确认合并", "Merge"))
        confirm.addButton(withTitle: L("取消", "Cancel"))
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        let dupModes = FolderMergeEngine.MultiFolderDuplicateMode.allCases
        let dupMode = dupModes[max(0, min(dupModes.count - 1, duplicateModePopup.indexOfSelectedItem))]
        let policies = MergeConflictPolicy.allCases
        let policy = policies[max(0, min(policies.count - 1, conflictPolicyPopup.indexOfSelectedItem))]
        let trashSources = (trashSourcesCheck.state == .on)
        let sources = self.sourceFolders

        let taskID = "multi-merge-\(UUID().uuidString.prefix(8))"
        let targetName = targetDir.lastPathComponent
        let cancelFlag = AtomicCancelFlag()
        activeCancelFlag = cancelFlag
        isExecutingMerge = true
        mergeButton.isEnabled = false
        cancelButton.isEnabled = true
        progressBar.isHidden = false
        progressBar.doubleValue = 0
        statusLabel.stringValue = L("正在扫描并合并到「\(targetName)」…", "Scanning and merging into \"\(targetName)\"…")
        StatusBarTaskItem.post(StatusBarTaskItem(
            id: taskID,
            kind: L("合并", "Merge"),
            title: L("多目录合并 → \(targetName)", "Multi-Folder Merge → \(targetName)"),
            detail: L("共 \(sources.count) 个源目录", "\(sources.count) source folders"),
            fraction: -1.0,
            tone: .accent
        ))

        Task.detached(priority: .userInitiated) { [weak self] in
            let report = FolderMergeEngine.executeMultiFolderMerge(
                sourceFolders: sources,
                targetDirectory: targetDir,
                duplicateMode: dupMode,
                conflictPolicy: policy,
                moveFiles: true,
                trashMergedSources: trashSources,
                progress: { done, total in
                    let step = max(1, total / 40)
                    guard done == total || done % step == 0 else { return }
                    Task { @MainActor [weak self] in
                        self?.progressBar.doubleValue = Double(done) / Double(max(1, total))
                        self?.statusLabel.stringValue = L("正在处理 \(done) / \(total)…", "Processing \(done) / \(total)…")
                        StatusBarTaskItem.post(StatusBarTaskItem(
                            id: taskID,
                            kind: L("合并", "Merge"),
                            title: L("多目录合并 → \(targetName)", "Multi-Folder Merge → \(targetName)"),
                            detail: "\(done) / \(total)",
                            completed: done,
                            total: total,
                            tone: .accent
                        ))
                    }
                },
                isCancelled: { cancelFlag.isCancelled }
            )
            let wasCancelled = cancelFlag.isCancelled
            await MainActor.run { [weak self] in
                StatusBarTaskItem.post(StatusBarTaskItem(
                    id: taskID,
                    kind: L("合并", "Merge"),
                    title: wasCancelled ? L("多目录合并已取消 → \(targetName)", "Multi-Folder Merge Cancelled → \(targetName)") : L("多目录合并完成 → \(targetName)", "Multi-Folder Merge Complete → \(targetName)"),
                    detail: L("处理 \(report.movedOrCopiedCount) 项 · 去重 \(report.deduplicatedCount) 项 · 跳过 \(report.skippedCount) 项", "Processed \(report.movedOrCopiedCount) · Deduped \(report.deduplicatedCount) · Skipped \(report.skippedCount)"),
                    fraction: 1.0,
                    isFinished: true,
                    tone: (wasCancelled || !report.errors.isEmpty) ? .warning : .success
                ))
                guard let self else { return }
                self.isExecutingMerge = false
                self.activeCancelFlag = nil
                self.mergeButton.isEnabled = true
                if !report.errors.isEmpty {
                    let errAlert = NSAlert()
                    errAlert.alertStyle = .warning
                    errAlert.messageText = L("多目录合并完成，但有 \(report.errors.count) 项错误或警告", "Multi-folder merge finished with \(report.errors.count) warning(s)/error(s)")
                    errAlert.informativeText = report.errors.prefix(8).joined(separator: "\n")
                    errAlert.runModal()
                }
                self.closeSheet()
                self.onComplete(report)
            }
        }
    }

    private func closeSheet() {
        if let w = window, let parent = w.sheetParent {
            parent.endSheet(w)
        } else {
            window?.close()
        }
    }
}
