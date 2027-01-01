import Foundation
import AppKit
import PrismCore

/// 支持文件拖入高亮的悬浮暂存架容器视图
@MainActor
private final class DropShelfContainerView: NSView {
    var onDropURLs: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func extractFileURLs(from info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    private func setDropHighlight(_ highlighted: Bool) {
        layer?.borderWidth = highlighted ? 2.0 : 0.0
        layer?.borderColor = highlighted ? NSColor.controlAccentColor.cgColor : nil
        layer?.cornerRadius = highlighted ? 8.0 : 0.0
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractFileURLs(from: sender)
        guard !urls.isEmpty else { return [] }
        setDropHighlight(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractFileURLs(from: sender).isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropHighlight(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        setDropHighlight(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDropHighlight(false)
        let urls = extractFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        onDropURLs?(urls)
        return true
    }
}

/// 悬浮文件暂存架 (Drop Shelf)：支持直接拖入/拖出文件，跨目录凑齐文件后一键复制或移动到当前目录
@MainActor
public final class DropShelfPanel: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private var stagedURLs: [URL] = []
    private let tableView = NSTableView()
    private let copyBtn = NSButton(title: L("全部复制到当前目录", "Copy All Here"), target: nil, action: nil)
    private let moveBtn = NSButton(title: L("移动至此", "Move All Here"), target: nil, action: nil)
    private let clearBtn = NSButton(title: L("清空", "Clear"), target: nil, action: nil)
    public var destinationProvider: (() -> URL)?
    public var onTransferred: (() -> Void)?

    public init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 340),
            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = L("Prism 悬浮暂存架 (Drop Shelf)", "Prism Drop Shelf")
        panel.isFloatingPanel = true
        panel.level = .floating
        let container = DropShelfContainerView(frame: NSRect(x: 0, y: 0, width: 320, height: 340))
        panel.contentView = container
        super.init(window: panel)
        container.onDropURLs = { [weak self] urls in
            self?.addURLs(urls)
        }
        setupUI()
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
        window?.title = L("Prism 悬浮暂存架 (Drop Shelf)", "Prism Drop Shelf")
        copyBtn.title = L("全部复制到当前目录", "Copy All Here")
        moveBtn.title = L("移动至此", "Move All Here")
        clearBtn.title = L("清空", "Clear")
    }

    private func setupUI() {
        guard let root = window?.contentView else { return }

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        col.width = 290
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 24
        tableView.dataSource = self
        tableView.delegate = self
        tableView.registerForDraggedTypes([.fileURL])
        tableView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        tableView.setDraggingSourceOperationMask([.copy], forLocal: false)

        let scroll = NSScrollView(frame: NSRect(x: 10, y: 48, width: 300, height: 280))
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        root.addSubview(scroll)

        copyBtn.target = self
        copyBtn.action = #selector(copyAllHere)
        copyBtn.frame = NSRect(x: 10, y: 12, width: 132, height: 26)
        root.addSubview(copyBtn)

        moveBtn.target = self
        moveBtn.action = #selector(moveAllHere)
        moveBtn.frame = NSRect(x: 148, y: 12, width: 82, height: 26)
        root.addSubview(moveBtn)

        clearBtn.target = self
        clearBtn.action = #selector(clearAll)
        clearBtn.frame = NSRect(x: 236, y: 12, width: 74, height: 26)
        root.addSubview(clearBtn)
    }

    public func addURLs(_ urls: [URL]) {
        for u in urls where !stagedURLs.contains(u) {
            stagedURLs.append(u)
        }
        tableView.reloadData()
        window?.makeKeyAndOrderFront(nil)
    }

    @objc private func copyAllHere() { transfer(move: false) }
    @objc private func moveAllHere() { transfer(move: true) }

    private func transfer(move: Bool) {
        guard let dest = destinationProvider?(), !stagedURLs.isEmpty else { return }
        let items = stagedURLs
        Task { @MainActor [weak self] in
            var succeededURLs: [URL] = []
            var firstError: Error?
            for item in items {
                let res: Result<Int, Error>
                do {
                    let result = try await FileOperationQueue.shared.transferAsync(urls: [item], to: dest, move: move)
                    res = .success(result.count)
                } catch {
                    res = .failure(error)
                }
                switch res {
                case .success(let count):
                    if count > 0 { succeededURLs.append(item) }
                case .failure(let err):
                    if firstError == nil { firstError = err }
                }
            }
            if move && !succeededURLs.isEmpty {
                let doneSet = Set(succeededURLs.map { $0.standardizedFileURL })
                self?.stagedURLs.removeAll { doneSet.contains($0.standardizedFileURL) }
            }
            self?.tableView.reloadData()
            self?.onTransferred?()
            if let firstError {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = move ? L("部分项目移动失败", "Some items failed to move") : L("部分项目复制失败", "Some items failed to copy")
                alert.informativeText = firstError.localizedDescription
                alert.runModal()
            }
        }
    }

    @objc private func clearAll() {
        stagedURLs.removeAll()
        tableView.reloadData()
    }

    public func numberOfRows(in tableView: NSTableView) -> Int { stagedURLs.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let tf = NSTextField(labelWithString: stagedURLs[row].lastPathComponent)
        tf.font = .systemFont(ofSize: 12)
        tf.lineBreakMode = .byTruncatingMiddle
        return tf
    }

    public func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        let urls = (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.isEmpty ? [] : .copy
    }

    public func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let urls = (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        addURLs(urls)
        return true
    }

    public func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard row >= 0 && row < stagedURLs.count else { return nil }
        return stagedURLs[row] as NSURL
    }
}
