import Foundation
import AppKit
import PrismCore

@MainActor
public final class BatchRenameSheet: NSWindowController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let urls: [URL]
    private let onApplied: () -> Void
    private var previewItems: [RenamePreviewItem] = []

    private let findField = NSTextField()
    private let replaceField = NSTextField()
    private let regexCheck = NSButton(checkboxWithTitle: L("使用正则表达式", "Use Regular Expression"), target: nil, action: nil)
    private let templateField = NSTextField()
    private let casePopup = NSPopUpButton()
    private let tableView = NSTableView()

    public init(urls: [URL], onApplied: @escaping () -> Void) {
        self.urls = urls
        self.onApplied = onApplied
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("批量重命名（实时预览 + 两阶段安全改名）", "Batch Rename (Live Preview + Two-Phase Safe Rename)")
        super.init(window: win)
        setupUI()
        updatePreview()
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
        window?.title = L("批量重命名（实时预览 + 两阶段安全改名）", "Batch Rename (Live Preview + Two-Phase Safe Rename)")
        regexCheck.title = L("使用正则表达式", "Use Regular Expression")
        findField.placeholderString = L("查找文本 / 正则…", "Find text / regex…")
        replaceField.placeholderString = L("替换为…", "Replace with…")
        tableView.reloadData()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        guard let root = window?.contentView else { return }

        findField.frame = NSRect(x: 16, y: 416, width: 210, height: 24)
        findField.placeholderString = L("查找文本 / 正则…", "Find text / regex…")
        findField.delegate = self
        root.addSubview(findField)

        replaceField.frame = NSRect(x: 234, y: 416, width: 210, height: 24)
        replaceField.placeholderString = L("替换为…", "Replace with…")
        replaceField.delegate = self
        root.addSubview(replaceField)

        regexCheck.frame = NSRect(x: 456, y: 418, width: 140, height: 20)
        regexCheck.target = self; regexCheck.action = #selector(ruleChanged)
        root.addSubview(regexCheck)

        templateField.frame = NSRect(x: 16, y: 382, width: 428, height: 24)
        templateField.placeholderString = L("模板（可选，如 {date}_{name}_{n}.{ext}）", "Template (optional, e.g. {date}_{name}_{n}.{ext})")
        templateField.delegate = self
        root.addSubview(templateField)

        casePopup.frame = NSRect(x: 454, y: 380, width: 210, height: 26)
        casePopup.addItems(withTitles: RenameCaseMode.allCases.map(\.rawValue))
        casePopup.target = self; casePopup.action = #selector(ruleChanged)
        root.addSubview(casePopup)

        for (id, title, w) in [("orig", L("原文件名", "Original Name"), 250.0), ("new", L("新文件名预览", "New Name Preview"), 270.0), ("status", L("状态", "Status"), 120.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = w
            tableView.addTableColumn(c)
        }
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 22

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 54, width: 648, height: 316))
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autoresizingMask = [.width, .height]
        root.addSubview(scroll)

        let cancelBtn = NSButton(title: L("取消", "Cancel"), target: self, action: #selector(closeWin))
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelBtn.frame = NSRect(x: 472, y: 14, width: 90, height: 28)
        root.addSubview(cancelBtn)

        let applyBtn = NSButton(title: L("执行重命名", "Rename"), target: self, action: #selector(applyRename))
        applyBtn.keyEquivalent = "\r"
        applyBtn.frame = NSRect(x: 568, y: 14, width: 96, height: 28)
        root.addSubview(applyBtn)
    }

    public func controlTextDidChange(_ obj: Notification) {
        updatePreview()
    }

    @objc private func ruleChanged() {
        updatePreview()
    }

    private func updatePreview() {
        let modeIdx = casePopup.indexOfSelectedItem
        let caseMode = (modeIdx >= 0 && modeIdx < RenameCaseMode.allCases.count) ? RenameCaseMode.allCases[modeIdx] : .keep
        let rule = BatchRenameRule(
            findPattern: findField.stringValue,
            replaceWith: replaceField.stringValue,
            useRegex: regexCheck.state == .on,
            template: templateField.stringValue,
            caseMode: caseMode
        )
        previewItems = BatchRenameEngine.preview(urls: urls, rule: rule)
        tableView.reloadData()
    }

    @objc private func applyRename() {
        do {
            let conflictCount = previewItems.filter(\.hasConflict).count
            let applied = try BatchRenameEngine.apply(previewItems)
            onApplied()
            if conflictCount > 0 {
                let info = NSAlert()
                info.alertStyle = .informational
                info.messageText = L("批量重命名已完成（部分项已跳过）", "Batch Rename Finished (Some Items Skipped)")
                info.informativeText = L("已成功重命名 \(applied) 项，跳过 \(conflictCount) 项存在冲突或非法字符的条目。", "Renamed \(applied) item(s); skipped \(conflictCount) item(s) due to conflicts or invalid characters.")
                info.runModal()
            }
            window?.close()
        } catch {
            let alert = NSAlert(error: error)
            if let w = window {
                alert.beginSheetModal(for: w)
            } else {
                alert.runModal()
            }
        }
    }

    @objc private func closeWin() { window?.close() }

    public func numberOfRows(in tableView: NSTableView) -> Int { previewItems.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = previewItems[row]
        let tf = NSTextField(labelWithString: "")
        tf.font = .systemFont(ofSize: 12)
        switch tableColumn?.identifier.rawValue {
        case "orig": tf.stringValue = item.originalName
        case "new":
            tf.stringValue = item.proposedName
            tf.textColor = item.hasConflict ? .systemRed : (item.isChanged ? .systemGreen : .secondaryLabelColor)
        case "status":
            tf.stringValue = item.errorMessage ?? (item.isChanged ? L("可重命名 ✓", "Ready ✓") : L("无变化", "Unchanged"))
        default: break
        }
        return tf
    }
}
