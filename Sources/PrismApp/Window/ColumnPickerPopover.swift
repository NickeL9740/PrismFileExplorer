import Foundation
import AppKit
import PrismCore

@MainActor
public final class ColumnPickerPopover: NSViewController, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let searchField = NSSearchField()
    private let tableView = NSTableView()
    private let scopeLabel = NSTextField(labelWithString: "")
    private let syncGlobalBtn = NSButton(title: L("同步到全局", "Sync to Global"), target: nil, action: nil)
    private let resetGlobalBtn = NSButton(title: L("恢复全局", "Reset to Global"), target: nil, action: nil)

    private var filteredColumns: [ColumnDefinition] = ColumnDefinition.allAvailableColumns
    private var orderedSelectedIDs: [String]
    private var isDirectoryOverride: Bool
    private let onSelectionChanged: ([String]) -> Void
    private let onSyncToGlobal: (([String]) -> Void)?
    private let onResetToGlobal: (() -> [String])?

    public init(
        visibleColumnIDs: [String],
        isDirectoryOverride: Bool = false,
        onSelectionChanged: @escaping ([String]) -> Void,
        onSyncToGlobal: (([String]) -> Void)? = nil,
        onResetToGlobal: (() -> [String])? = nil
    ) {
        self.orderedSelectedIDs = DirectoryColumnStore.sanitizeColumnIDs(visibleColumnIDs)
        self.isDirectoryOverride = isDirectoryOverride
        self.onSelectionChanged = onSelectionChanged
        self.onSyncToGlobal = onSyncToGlobal
        self.onResetToGlobal = onResetToGlobal
        super.init(nibName: nil, bundle: nil)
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
        syncGlobalBtn.title = L("同步到全局", "Sync to Global")
        resetGlobalBtn.title = L("恢复全局", "Reset to Global")
        tableView.reloadData()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 422))

        let title = NSTextField(labelWithString: L("自定义属性列（按当前目录记忆顺序）", "Customize Columns (Saved per Folder)"))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = NSRect(x: 12, y: 392, width: 316, height: 20)
        root.addSubview(title)

        // 顶部范围状态与「同步到全局 / 恢复全局」按钮栏
        scopeLabel.font = .systemFont(ofSize: 11, weight: .medium)
        scopeLabel.frame = NSRect(x: 12, y: 365, width: 152, height: 18)
        root.addSubview(scopeLabel)

        syncGlobalBtn.bezelStyle = .rounded
        syncGlobalBtn.controlSize = .small
        syncGlobalBtn.font = .systemFont(ofSize: 11, weight: .medium)
        syncGlobalBtn.target = self
        syncGlobalBtn.action = #selector(handleSyncToGlobal)
        syncGlobalBtn.toolTip = L("将当前目录的已选属性列与列顺序同步为全局默认", "Save current folder's columns and order as global default")
        syncGlobalBtn.frame = NSRect(x: 242, y: 361, width: 86, height: 24)
        root.addSubview(syncGlobalBtn)

        resetGlobalBtn.bezelStyle = .rounded
        resetGlobalBtn.controlSize = .small
        resetGlobalBtn.font = .systemFont(ofSize: 11, weight: .regular)
        resetGlobalBtn.target = self
        resetGlobalBtn.action = #selector(handleResetToGlobal)
        resetGlobalBtn.toolTip = L("清除当前目录独立列配置，恢复跟随全局默认", "Clear per-folder override and follow global default")
        resetGlobalBtn.frame = NSRect(x: 164, y: 361, width: 74, height: 24)
        root.addSubview(resetGlobalBtn)

        searchField.placeholderString = L("搜索：EXIF、分辨率、Git、SHA256、权限…", "Search: EXIF, Resolution, Git, SHA256, Permissions…")
        searchField.frame = NSRect(x: 12, y: 326, width: 316, height: 26)
        searchField.delegate = self
        root.addSubview(searchField)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col"))
        col.width = 300
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 26

        let scroll = NSScrollView(frame: NSRect(x: 12, y: 12, width: 316, height: 304))
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        root.addSubview(scroll)

        updateScopeControls()
        self.view = root
    }

    private func updateScopeControls() {
        if isDirectoryOverride {
            scopeLabel.stringValue = L("● 当前目录独立配置", "● Folder Override")
            scopeLabel.textColor = .controlAccentColor
            resetGlobalBtn.isHidden = (onResetToGlobal == nil)
        } else {
            scopeLabel.stringValue = L("○ 当前使用全局默认", "○ Global Default")
            scopeLabel.textColor = .secondaryLabelColor
            resetGlobalBtn.isHidden = true
        }
        syncGlobalBtn.isHidden = (onSyncToGlobal == nil)
    }

    @objc private func handleSyncToGlobal() {
        onSyncToGlobal?(orderedSelectedIDs)
        isDirectoryOverride = false
        updateScopeControls()
        syncGlobalBtn.title = L("已同步 ✓", "Synced ✓")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.syncGlobalBtn.title = L("同步到全局", "Sync to Global")
        }
    }

    @objc private func handleResetToGlobal() {
        guard let globalCols = onResetToGlobal?() else { return }
        orderedSelectedIDs = DirectoryColumnStore.sanitizeColumnIDs(globalCols)
        isDirectoryOverride = false
        updateScopeControls()
        tableView.reloadData()
    }

    public func controlTextDidChange(_ obj: Notification) {
        filteredColumns = ColumnDefinition.search(searchField.stringValue)
        tableView.reloadData()
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        filteredColumns.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let colDef = filteredColumns[row]
        let cell = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 26))

        let checkbox = NSButton(checkboxWithTitle: "\(colDef.title)  [\(colDef.category.localizedName)]", target: self, action: #selector(toggleColumn(_:)))
        checkbox.frame = NSRect(x: 6, y: 3, width: 288, height: 20)
        checkbox.state = orderedSelectedIDs.contains(colDef.id) ? .on : .off
        checkbox.isEnabled = (colDef.id != "name")
        checkbox.identifier = NSUserInterfaceItemIdentifier(colDef.id)
        cell.addSubview(checkbox)
        return cell
    }

    @objc private func toggleColumn(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if sender.state == .on {
            if !orderedSelectedIDs.contains(id) {
                orderedSelectedIDs.append(id)
            }
        } else if id != "name" {
            orderedSelectedIDs.removeAll { $0 == id }
        }
        orderedSelectedIDs = DirectoryColumnStore.sanitizeColumnIDs(orderedSelectedIDs)
        isDirectoryOverride = true
        updateScopeControls()
        onSelectionChanged(orderedSelectedIDs)
    }
}
