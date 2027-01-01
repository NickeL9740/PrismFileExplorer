import Foundation
import AppKit
import PrismCore

/// 智能垃圾清理与定时/手动清理标记中心（所有清理操作均安全移入废纸篓）
@MainActor
public final class JunkCleanerSheet: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let currentDirectory: URL
    private let onCleaned: () -> Void

    private let modeControl = NSSegmentedControl(labels: [L("智能垃圾扫描", "Smart Junk Scan"), L("已标记 / 定时清理清单", "Marked / Scheduled Cleanup"), L("应用卸载", "App Uninstaller")], trackingMode: .selectOne, target: nil, action: nil)
    private let scanScopePopup = NSPopUpButton()
    private let rescanBtn = NSButton(title: L("重新扫描", "Rescan"), target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: L("准备扫描…", "Ready to scan…"))
    private let tableView = NSTableView()
    private var tableScrollView: NSScrollView?
    private let actionBtn = NSButton(title: L("将选中项移入废纸篓", "Move Selected to Trash"), target: nil, action: nil)
    private var selectAllHighBtn: NSButton?
    private var revealBtn: NSButton?
    private var closeBtn: NSButton?
    private var uninstallerVC: AppUninstallerViewController?
    private var pendingPreselectedAppURL: URL?

    private var junkItems: [JunkCandidate] = []
    private var markedItems: [ScheduledCleanupItem] = []
    private var scanGeneration: Int = 0
    private var activeScanTask: Task<Void, Never>?
    private static let dueDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    public init(currentDirectory: URL, initialTab: Int = 0, preselectedAppURL: URL? = nil, onCleaned: @escaping () -> Void) {
        self.currentDirectory = currentDirectory
        self.onCleaned = onCleaned
        self.pendingPreselectedAppURL = preselectedAppURL

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 760, height: 480)
        win.title = L("Prism 清理与应用卸载中心", "Prism Cleaner & App Uninstaller")
        super.init(window: win)
        win.delegate = self
        let clampedTab = max(0, min(2, initialTab))
        setupUI(initialTab: clampedTab)
        applyTabVisibility(clampedTab)
        if clampedTab == 0 {
            runJunkScan()
        } else if clampedTab == 1 {
            reloadMarkedItems()
        } else if let appURL = preselectedAppURL {
            uninstallerVC?.selectApp(at: appURL)
        }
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
        window?.title = L("Prism 清理与应用卸载中心", "Prism Cleaner & App Uninstaller")
        modeControl.setLabel(L("智能垃圾扫描", "Smart Junk Scan"), forSegment: 0)
        modeControl.setLabel(L("已标记 / 定时清理清单", "Marked / Scheduled Cleanup"), forSegment: 1)
        modeControl.setLabel(L("应用卸载", "App Uninstaller"), forSegment: 2)
        uninstallerVC?.applyLocalizedStrings()
        let prevScope = scanScopePopup.indexOfSelectedItem
        scanScopePopup.removeAllItems()
        scanScopePopup.addItems(withTitles: [
            L("扫描当前目录 (\(currentDirectory.lastPathComponent))", "Scan Current Folder (\(currentDirectory.lastPathComponent))"),
            L("扫描系统常见安全垃圾区 (DerivedData / 下载旧包 / 旧日志)", "Scan Common Safe Junk Areas (DerivedData / Old Installers / Logs)")
        ])
        if prevScope >= 0 && prevScope < scanScopePopup.numberOfItems {
            scanScopePopup.selectItem(at: prevScope)
        }
        rescanBtn.title = L("重新扫描", "Rescan")
        actionBtn.title = L("将选中项移入废纸篓", "Move Selected to Trash")
        selectAllHighBtn?.title = L("选中全部高把握项 / 已到期项", "Select High-Confidence / Due Items")
        revealBtn?.title = L("在系统位置显示", "Reveal in System Location")
        closeBtn?.title = L("关闭", "Close")
        for col in tableView.tableColumns {
            switch col.identifier.rawValue {
            case "name": col.title = L("文件 / 路径", "File / Path")
            case "cat": col.title = L("分类 / 计划时间", "Category / Scheduled")
            case "size": col.title = L("大小 / 状态", "Size / Status")
            case "reason": col.title = L("识别理由 / 备注", "Reason / Notes")
            default: break
            }
        }
        if modeControl.selectedSegment == 0 {
            let totalBytes = junkItems.reduce(Int64(0)) { $0 + $1.sizeBytes }
            let szStr = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            statusLabel.stringValue = L("共发现 \(junkItems.count) 项潜在可清理文件，预计可释放 \(szStr)（均走废纸篓，安全可还原）", "Found \(junkItems.count) cleanable items (\(szStr) reclaimable; moved safely to Trash)")
        } else if modeControl.selectedSegment == 1 {
            let dueCount = markedItems.filter { $0.isDue() && $0.existsOnDisk }.count
            statusLabel.stringValue = L("共标记 \(markedItems.count) 项待清理文件，其中 \(dueCount) 项已到达计划清理日期", "\(markedItems.count) marked items (\(dueCount) due for cleanup)")
        }
        tableView.reloadData()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupUI(initialTab: Int) {
        guard let root = window?.contentView else { return }
        let w = root.bounds.width
        let h = root.bounds.height

        modeControl.selectedSegment = initialTab
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.frame = NSRect(x: 16, y: h - 42, width: 420, height: 26)
        modeControl.autoresizingMask = [.minYMargin]
        root.addSubview(modeControl)

        scanScopePopup.addItems(withTitles: [L("扫描当前目录 (\(currentDirectory.lastPathComponent))", "Scan Current Folder (\(currentDirectory.lastPathComponent))"), L("扫描系统常见安全垃圾区 (DerivedData / 下载旧包 / 旧日志)", "Scan Common Safe Junk Areas (DerivedData / Old Installers / Logs)")])
        scanScopePopup.frame = NSRect(x: 446, y: h - 42, width: w - 556, height: 26)
        scanScopePopup.target = self
        scanScopePopup.action = #selector(runJunkScan)
        scanScopePopup.autoresizingMask = [.width, .minYMargin]
        root.addSubview(scanScopePopup)

        rescanBtn.frame = NSRect(x: w - 104, y: h - 42, width: 88, height: 26)
        rescanBtn.target = self
        rescanBtn.action = #selector(runJunkScan)
        rescanBtn.autoresizingMask = [.minXMargin, .minYMargin]
        root.addSubview(rescanBtn)

        statusLabel.frame = NSRect(x: 16, y: h - 70, width: w - 32, height: 20)
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.autoresizingMask = [.width, .minYMargin]
        root.addSubview(statusLabel)

        let cols: [(String, String, CGFloat)] = [
            ("name", L("文件 / 路径", "File / Path"), 360),
            ("cat", L("分类 / 计划时间", "Category / Scheduled"), 180),
            ("size", L("大小 / 状态", "Size / Status"), 96),
            ("reason", L("识别理由 / 备注", "Reason / Notes"), 180)
        ]
        for (id, title, cw) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = cw
            tableView.addTableColumn(c)
        }
        tableView.allowsMultipleSelection = true
        tableView.rowHeight = 24
        tableView.dataSource = self
        tableView.delegate = self

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 54, width: w - 32, height: h - 130))
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autoresizingMask = [.width, .height]
        self.tableScrollView = scroll
        root.addSubview(scroll)

        let selectAllHighBtn = NSButton(title: L("选中全部高把握项 / 已到期项", "Select High-Confidence / Due Items"), target: self, action: #selector(selectRecommended))
        selectAllHighBtn.frame = NSRect(x: 16, y: 14, width: 210, height: 28)
        self.selectAllHighBtn = selectAllHighBtn
        root.addSubview(selectAllHighBtn)

        let revealBtn = NSButton(title: L("在系统位置显示", "Reveal in System Location"), target: self, action: #selector(revealSelected))
        revealBtn.frame = NSRect(x: 234, y: 14, width: 120, height: 28)
        self.revealBtn = revealBtn
        root.addSubview(revealBtn)

        actionBtn.target = self
        actionBtn.action = #selector(trashSelected)
        actionBtn.bezelStyle = .rounded
        actionBtn.frame = NSRect(x: w - 288, y: 14, width: 176, height: 28)
        actionBtn.autoresizingMask = [.minXMargin, .maxYMargin]
        root.addSubview(actionBtn)

        let closeBtn = NSButton(title: L("关闭", "Close"), target: self, action: #selector(closeWin))
        closeBtn.keyEquivalent = "\u{1b}"
        closeBtn.frame = NSRect(x: w - 104, y: 14, width: 88, height: 28)
        closeBtn.autoresizingMask = [.minXMargin, .maxYMargin]
        self.closeBtn = closeBtn
        root.addSubview(closeBtn)
    }

    private func ensureUninstallerViewMounted() {
        guard uninstallerVC == nil, let root = window?.contentView else { return }
        let vc = AppUninstallerViewController(preselectedAppURL: pendingPreselectedAppURL) { [weak self] in
            self?.onCleaned()
        }
        pendingPreselectedAppURL = nil
        vc.view.frame = NSRect(x: 8, y: 46, width: root.bounds.width - 16, height: root.bounds.height - 96)
        vc.view.autoresizingMask = [.width, .height]
        root.addSubview(vc.view)
        self.uninstallerVC = vc
    }

    private func applyTabVisibility(_ tab: Int) {
        let isJunk = (tab == 0)
        let isUninstaller = (tab == 2)
        scanScopePopup.isHidden = !isJunk
        rescanBtn.isHidden = !isJunk
        statusLabel.isHidden = isUninstaller
        tableScrollView?.isHidden = isUninstaller
        selectAllHighBtn?.isHidden = isUninstaller
        revealBtn?.isHidden = isUninstaller
        actionBtn.isHidden = isUninstaller
        if isUninstaller {
            ensureUninstallerViewMounted()
        }
        uninstallerVC?.view.isHidden = !isUninstaller
    }

    @objc private func modeChanged() {
        let tab = modeControl.selectedSegment
        applyTabVisibility(tab)
        if tab == 0 {
            runJunkScan()
        } else if tab == 1 {
            reloadMarkedItems()
        }
    }

    public func windowWillClose(_ notification: Notification) {
        scanGeneration += 1
        activeScanTask?.cancel()
        activeScanTask = nil
        uninstallerVC?.cancelActiveTasks()
    }

    @objc private func runJunkScan() {
        guard modeControl.selectedSegment == 0 else {
            reloadMarkedItems()
            return
        }
        scanGeneration += 1
        let gen = scanGeneration
        activeScanTask?.cancel()
        let scanSystem = scanScopePopup.indexOfSelectedItem == 1
        let dir = currentDirectory
        statusLabel.stringValue = scanSystem ? L("正在安全扫描系统常见垃圾区…", "Scanning common safe junk areas…") : L("正在扫描 \(dir.path) 中的安全垃圾项…", "Scanning safe junk items in \(dir.path)…")

        activeScanTask = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                let items = scanSystem
                    ? JunkCleanerService.shared.scanSystemCommonJunk()
                    : JunkCleanerService.shared.scanDirectory(dir)
                let totalBytes = items.reduce(Int64(0)) { $0 + $1.sizeBytes }
                let str = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                return (items, str)
            }
            let (found, szStr) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled, self.scanGeneration == gen, self.modeControl.selectedSegment == 0 else { return }
            self.junkItems = found
            self.statusLabel.stringValue = L("共发现 \(found.count) 项潜在可清理文件，预计可释放 \(szStr)（均走废纸篓，安全可还原）", "Found \(found.count) cleanable items (\(szStr) reclaimable; moved safely to Trash)")
            self.tableView.reloadData()
        }
    }

    private func reloadMarkedItems() {
        markedItems = JunkCleanerService.shared.allMarkedItems()
        let dueCount = markedItems.filter { $0.isDue() && $0.existsOnDisk }.count
        statusLabel.stringValue = L("共标记 \(markedItems.count) 项待清理文件，其中 \(dueCount) 项已到达计划清理日期", "\(markedItems.count) marked items (\(dueCount) due for cleanup)")
        tableView.reloadData()
    }

    @objc private func selectRecommended() {
        var idx = IndexSet()
        if modeControl.selectedSegment == 0 {
            for (i, item) in junkItems.enumerated() where item.confidence == .high {
                idx.insert(i)
            }
        } else {
            for (i, item) in markedItems.enumerated() where item.isDue() || item.dueDate == nil {
                idx.insert(i)
            }
        }
        tableView.selectRowIndexes(idx, byExtendingSelection: false)
    }

    @objc private func revealSelected() {
        let urls = selectedURLs()
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc private func trashSelected() {
        let urls = selectedURLs()
        guard !urls.isEmpty else { return }
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = L("确认将选中的 \(urls.count) 项移入废纸篓？", "Move \(urls.count) selected item(s) to Trash?")
        confirm.informativeText = urls.prefix(5).map(\.lastPathComponent).joined(separator: "\n") + (urls.count > 5 ? L("\n…等共 \(urls.count) 项", "\n…and \(urls.count - 5) more") : "")
        confirm.addButton(withTitle: L("移入废纸篓", "Move to Trash"))
        confirm.addButton(withTitle: L("取消", "Cancel"))
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        let res = JunkCleanerService.shared.moveToTrash(urls: urls)
        let freedStr = ByteCountFormatter.string(fromByteCount: res.freedBytes, countStyle: .file)
        let alert = NSAlert()
        alert.messageText = L("安全清理完成", "Cleanup Complete")
        alert.informativeText = L("已安全移入废纸篓：\(res.trashedCount) 项（约 \(freedStr)）", "Moved \(res.trashedCount) item(s) to Trash (\(freedStr) freed)") + (res.errors.isEmpty ? "" : L("\n\n部分错误：\n\(res.errors.prefix(4).joined(separator: "\n"))", "\n\nPartial Errors:\n\(res.errors.prefix(4).joined(separator: "\n"))"))
        if let w = window {
            alert.beginSheetModal(for: w) { [weak self] _ in
                self?.onCleaned()
                self?.modeChanged()
            }
        } else {
            alert.runModal()
            onCleaned()
            modeChanged()
        }
    }

    private func selectedURLs() -> [URL] {
        if modeControl.selectedSegment == 0 {
            return tableView.selectedRowIndexes.compactMap { $0 < junkItems.count ? junkItems[$0].url : nil }
        } else {
            return tableView.selectedRowIndexes.compactMap { $0 < markedItems.count ? markedItems[$0].url : nil }
        }
    }

    @objc private func closeWin() { window?.close() }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        modeControl.selectedSegment == 0 ? junkItems.count : markedItems.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let tf = NSTextField(labelWithString: "")
        tf.font = .systemFont(ofSize: 12)
        tf.lineBreakMode = .byTruncatingMiddle

        if modeControl.selectedSegment == 0 {
            guard row < junkItems.count else { return tf }
            let item = junkItems[row]
            switch tableColumn?.identifier.rawValue {
            case "name": tf.stringValue = item.url.path
            case "cat": tf.stringValue = item.category.localizedName
            case "size": tf.stringValue = item.formattedSize
            case "reason":
                tf.stringValue = "[\(item.confidence.localizedName)] \(item.reason)"
                tf.textColor = item.confidence == .high ? .systemGreen : .systemOrange
            default: break
            }
        } else {
            guard row < markedItems.count else { return tf }
            let item = markedItems[row]
            switch tableColumn?.identifier.rawValue {
            case "name": tf.stringValue = item.path
            case "cat":
                if let d = item.dueDate {
                    tf.stringValue = L("定时：\(Self.dueDateFormatter.string(from: d))", "Due: \(Self.dueDateFormatter.string(from: d))")
                } else {
                    tf.stringValue = L("手动待删标记", "Marked for Cleanup")
                }
            case "size":
                if !item.existsOnDisk {
                    tf.stringValue = L("已不存在", "Missing")
                    tf.textColor = .tertiaryLabelColor
                } else if item.isDue() {
                    tf.stringValue = L("⚠️ 已到期", "⚠️ Overdue")
                    tf.textColor = .systemRed
                } else {
                    tf.stringValue = L("等待中", "Pending")
                    tf.textColor = .systemOrange
                }
            case "reason": tf.stringValue = item.note
            default: break
            }
        }
        return tf
    }
}
