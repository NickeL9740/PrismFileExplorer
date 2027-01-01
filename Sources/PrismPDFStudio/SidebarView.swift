import AppKit
import PDFKit

@MainActor
protocol SidebarViewControllerDelegate: AnyObject {
    func sidebarDidSelectPage(index: Int)
    func sidebarDidSelectOutline(_ outline: PDFOutline)
    func sidebarDidSelectAnnotation(_ annotation: PDFAnnotation, on page: PDFPage)
    func sidebarDidDeleteAnnotation(_ annotation: PDFAnnotation, on page: PDFPage)
    func sidebarRequestRotatePage(index: Int, delta: Int)
    func sidebarRequestDuplicatePage(index: Int)
    func sidebarRequestInsertBlankAfter(index: Int)
    func sidebarRequestExtractPage(index: Int)
    func sidebarRequestDeletePage(index: Int)
    func sidebarCurrentPageIndex() -> Int
    func sidebarDocumentURL() -> URL?
}

@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTableViewDataSource, NSTableViewDelegate {
    weak var delegate: SidebarViewControllerDelegate?
    weak var pdfView: PDFView? {
        didSet { thumbnailView.pdfView = pdfView }
    }

    private let tabControl = NSSegmentedControl()
    private let container = NSView()

    // Tab 0: Thumbnails
    private let thumbnailView = PDFThumbnailView()

    // Tab 1: Outline
    private let outlineScroll = NSScrollView()
    private let outlineView = NSOutlineView()
    private let emptyOutlineLabel = NSTextField(labelWithString: "")

    // Tab 2: Annotations
    private let annScroll = NSScrollView()
    private let annTable = NSTableView()
    private let emptyAnnLabel = NSTextField(labelWithString: "")
    private var annotationItems: [(pageIndex: Int, page: PDFPage, annotation: PDFAnnotation)] = []

    // Tab 3: Bookmarks
    private let bmContainer = NSView()
    private let bmScroll = NSScrollView()
    private let bmTable = NSTableView()
    private let emptyBmLabel = NSTextField(labelWithString: "")
    private let bmActionBtn = NSButton(title: "", target: nil, action: nil)
    private var bookmarks: [Int] = []

    private var document: PDFDocument?

    override func loadView() {
        let visual = NSVisualEffectView()
        visual.material = .sidebar
        visual.blendingMode = .behindWindow
        visual.state = .followsWindowActiveState
        self.view = visual
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        applyLocalization()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChange),
            name: .languageDidChange,
            object: nil
        )
    }

    private func setupUI() {
        tabControl.segmentStyle = .rounded
        tabControl.trackingMode = .selectOne
        tabControl.segmentCount = 4
        tabControl.selectedSegment = 0
        tabControl.target = self
        tabControl.action = #selector(tabChanged)
        tabControl.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tabControl)

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sep)

        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container)

        NSLayoutConstraint.activate([
            tabControl.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            tabControl.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            tabControl.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),

            sep.topAnchor.constraint(equalTo: tabControl.bottomAnchor, constant: 10),
            sep.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            container.topAnchor.constraint(equalTo: sep.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        setupThumbnailsTab()
        setupOutlineTab()
        setupAnnotationsTab()
        setupBookmarksTab()
        showTab(0)
    }

    private func pinToContainer(_ sub: NSView) {
        sub.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(sub)
        NSLayoutConstraint.activate([
            sub.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            sub.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            sub.topAnchor.constraint(equalTo: container.topAnchor),
            sub.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    private func setupThumbnailsTab() {
        thumbnailView.thumbnailSize = NSSize(width: 132, height: 174)
        thumbnailView.backgroundColor = .clear
        thumbnailView.allowsDragging = true
        thumbnailView.allowsMultipleSelection = false
        thumbnailView.menu = buildThumbnailContextMenu()
        pinToContainer(thumbnailView)
    }

    private func buildThumbnailContextMenu() -> NSMenu {
        let L = LocalizationManager.shared
        let menu = NSMenu()
        menu.addItem(withTitle: L.t("side.ctx.rotateRight"), action: #selector(ctxRotateRight), keyEquivalent: "").target = self
        menu.addItem(withTitle: L.t("side.ctx.rotateLeft"), action: #selector(ctxRotateLeft), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: L.t("side.ctx.duplicate"), action: #selector(ctxDuplicate), keyEquivalent: "").target = self
        menu.addItem(withTitle: L.t("side.ctx.insertBlankAfter"), action: #selector(ctxInsertBlank), keyEquivalent: "").target = self
        menu.addItem(withTitle: L.t("side.ctx.extract"), action: #selector(ctxExtract), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: L.t("side.ctx.delete"), action: #selector(ctxDelete), keyEquivalent: "").target = self
        return menu
    }

    private func setupOutlineTab() {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("OutlineCol"))
        col.resizingMask = .autoresizingMask
        outlineView.addTableColumn(col)
        outlineView.outlineTableColumn = col
        outlineView.headerView = nil
        outlineView.backgroundColor = .clear
        outlineView.rowHeight = 24
        outlineView.dataSource = self
        outlineView.delegate = self

        outlineScroll.documentView = outlineView
        outlineScroll.hasVerticalScroller = true
        outlineScroll.drawsBackground = false
        outlineScroll.borderType = .noBorder
        pinToContainer(outlineScroll)

        emptyOutlineLabel.alignment = .center
        emptyOutlineLabel.textColor = .tertiaryLabelColor
        emptyOutlineLabel.font = .systemFont(ofSize: 12.5)
        emptyOutlineLabel.maximumNumberOfLines = 3
        emptyOutlineLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyOutlineLabel)
        NSLayoutConstraint.activate([
            emptyOutlineLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            emptyOutlineLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            emptyOutlineLabel.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -24)
        ])
    }

    private func setupAnnotationsTab() {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("AnnCol"))
        col.resizingMask = .autoresizingMask
        annTable.addTableColumn(col)
        annTable.headerView = nil
        annTable.backgroundColor = .clear
        annTable.rowHeight = 46
        annTable.dataSource = self
        annTable.delegate = self

        annScroll.documentView = annTable
        annScroll.hasVerticalScroller = true
        annScroll.drawsBackground = false
        annScroll.borderType = .noBorder
        pinToContainer(annScroll)

        emptyAnnLabel.alignment = .center
        emptyAnnLabel.textColor = .tertiaryLabelColor
        emptyAnnLabel.font = .systemFont(ofSize: 12.5)
        emptyAnnLabel.maximumNumberOfLines = 4
        emptyAnnLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyAnnLabel)
        NSLayoutConstraint.activate([
            emptyAnnLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            emptyAnnLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            emptyAnnLabel.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -24)
        ])
    }

    private func setupBookmarksTab() {
        pinToContainer(bmContainer)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("BmCol"))
        col.resizingMask = .autoresizingMask
        bmTable.addTableColumn(col)
        bmTable.headerView = nil
        bmTable.backgroundColor = .clear
        bmTable.rowHeight = 32
        bmTable.dataSource = self
        bmTable.delegate = self

        bmScroll.documentView = bmTable
        bmScroll.hasVerticalScroller = true
        bmScroll.drawsBackground = false
        bmScroll.borderType = .noBorder
        bmScroll.translatesAutoresizingMaskIntoConstraints = false
        bmContainer.addSubview(bmScroll)

        bmActionBtn.bezelStyle = .rounded
        bmActionBtn.target = self
        bmActionBtn.action = #selector(toggleCurrentBookmark)
        bmActionBtn.translatesAutoresizingMaskIntoConstraints = false
        bmContainer.addSubview(bmActionBtn)

        emptyBmLabel.alignment = .center
        emptyBmLabel.textColor = .tertiaryLabelColor
        emptyBmLabel.font = .systemFont(ofSize: 12.5)
        emptyBmLabel.maximumNumberOfLines = 4
        emptyBmLabel.translatesAutoresizingMaskIntoConstraints = false
        bmContainer.addSubview(emptyBmLabel)

        NSLayoutConstraint.activate([
            bmScroll.topAnchor.constraint(equalTo: bmContainer.topAnchor),
            bmScroll.leadingAnchor.constraint(equalTo: bmContainer.leadingAnchor),
            bmScroll.trailingAnchor.constraint(equalTo: bmContainer.trailingAnchor),
            bmScroll.bottomAnchor.constraint(equalTo: bmActionBtn.topAnchor, constant: -10),

            bmActionBtn.leadingAnchor.constraint(equalTo: bmContainer.leadingAnchor, constant: 12),
            bmActionBtn.trailingAnchor.constraint(equalTo: bmContainer.trailingAnchor, constant: -12),
            bmActionBtn.bottomAnchor.constraint(equalTo: bmContainer.bottomAnchor, constant: -12),

            emptyBmLabel.centerXAnchor.constraint(equalTo: bmContainer.centerXAnchor),
            emptyBmLabel.centerYAnchor.constraint(equalTo: bmContainer.centerYAnchor, constant: -16),
            emptyBmLabel.widthAnchor.constraint(lessThanOrEqualTo: bmContainer.widthAnchor, constant: -24)
        ])
    }

    func setDocument(_ doc: PDFDocument?) {
        self.document = doc
        thumbnailView.pdfView = pdfView
        reloadAll()
    }

    func reloadAll() {
        outlineView.reloadData()
        reloadAnnotations()
        reloadBookmarks()
        updateEmptyStates()
    }

    func reloadAnnotations() {
        annotationItems.removeAll()
        if let doc = document {
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i) else { continue }
                for ann in page.annotations {
                    let typeStr = ann.type ?? ""
                    if typeStr == "Link" || typeStr == "Widget" { continue }
                    annotationItems.append((pageIndex: i, page: page, annotation: ann))
                }
            }
        }
        annTable.reloadData()
        updateEmptyStates()
    }

    func reloadBookmarks() {
        bookmarks = BookmarkStore.shared.bookmarks(for: delegate?.sidebarDocumentURL())
        bmTable.reloadData()
        updateBookmarkButtonTitle()
        updateEmptyStates()
    }

    func updateBookmarkButtonTitle() {
        let L = LocalizationManager.shared
        let cur = delegate?.sidebarCurrentPageIndex() ?? 0
        if bookmarks.contains(cur) {
            bmActionBtn.title = L.t("side.removeBookmark")
        } else {
            bmActionBtn.title = L.t("side.addBookmark")
        }
    }

    @objc private func handleLanguageChange() {
        applyLocalization()
    }

    func applyLocalization() {
        let L = LocalizationManager.shared
        tabControl.setLabel(L.t("side.thumbnails"), forSegment: 0)
        tabControl.setLabel(L.t("side.outline"), forSegment: 1)
        tabControl.setLabel(L.t("side.annotations"), forSegment: 2)
        tabControl.setLabel(L.t("side.bookmarks"), forSegment: 3)

        emptyOutlineLabel.stringValue = L.t("side.noOutline")
        emptyAnnLabel.stringValue = L.t("side.noAnnotations")
        emptyBmLabel.stringValue = L.t("side.noBookmarks")
        thumbnailView.menu = buildThumbnailContextMenu()
        updateBookmarkButtonTitle()
        annTable.reloadData()
        bmTable.reloadData()
    }

    @objc private func tabChanged() {
        showTab(tabControl.selectedSegment)
    }

    private func showTab(_ index: Int) {
        thumbnailView.isHidden = (index != 0)
        outlineScroll.isHidden = (index != 1)
        annScroll.isHidden = (index != 2)
        bmContainer.isHidden = (index != 3)
        updateEmptyStates()
    }

    private func updateEmptyStates() {
        let tab = tabControl.selectedSegment
        let hasOutline = (document?.outlineRoot?.numberOfChildren ?? 0) > 0
        emptyOutlineLabel.isHidden = !(tab == 1 && !hasOutline)
        emptyAnnLabel.isHidden = !(tab == 2 && annotationItems.isEmpty)
        emptyBmLabel.isHidden = !(tab == 3 && bookmarks.isEmpty)
    }

    // MARK: - Thumbnail Context Menu Actions
    private func activeThumbnailPageIndex() -> Int {
        if let selected = thumbnailView.selectedPages?.first, let doc = document {
            let idx = doc.index(for: selected)
            if idx != NSNotFound { return idx }
        }
        return delegate?.sidebarCurrentPageIndex() ?? 0
    }

    @objc private func ctxRotateRight() { delegate?.sidebarRequestRotatePage(index: activeThumbnailPageIndex(), delta: 90) }
    @objc private func ctxRotateLeft() { delegate?.sidebarRequestRotatePage(index: activeThumbnailPageIndex(), delta: -90) }
    @objc private func ctxDuplicate() { delegate?.sidebarRequestDuplicatePage(index: activeThumbnailPageIndex()) }
    @objc private func ctxInsertBlank() { delegate?.sidebarRequestInsertBlankAfter(index: activeThumbnailPageIndex()) }
    @objc private func ctxExtract() { delegate?.sidebarRequestExtractPage(index: activeThumbnailPageIndex()) }
    @objc private func ctxDelete() { delegate?.sidebarRequestDeletePage(index: activeThumbnailPageIndex()) }

    @objc private func toggleCurrentBookmark() {
        let cur = delegate?.sidebarCurrentPageIndex() ?? 0
        bookmarks = BookmarkStore.shared.toggle(pageIndex: cur, for: delegate?.sidebarDocumentURL())
        bmTable.reloadData()
        updateBookmarkButtonTitle()
        updateEmptyStates()
    }

    // MARK: - NSOutlineViewDataSource & Delegate
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let outline = item as? PDFOutline {
            return outline.numberOfChildren
        }
        return document?.outlineRoot?.numberOfChildren ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let outline = item as? PDFOutline {
            return outline.child(at: index) ?? PDFOutline()
        }
        return document?.outlineRoot?.child(at: index) ?? PDFOutline()
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? PDFOutline)?.numberOfChildren ?? 0 > 0
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let outline = item as? PDFOutline else { return nil }
        let cell = NSTableCellView()
        let tf = NSTextField(labelWithString: outline.label ?? "")
        tf.font = .systemFont(ofSize: 12.5)
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf)
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        let row = outlineView.selectedRow
        if row >= 0, let outline = outlineView.item(atRow: row) as? PDFOutline {
            delegate?.sidebarDidSelectOutline(outline)
        }
    }

    // MARK: - NSTableViewDataSource & Delegate (Annotations & Bookmarks)
    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === annTable { return annotationItems.count }
        if tableView === bmTable { return bookmarks.count }
        return 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let L = LocalizationManager.shared
        if tableView === annTable {
            guard row < annotationItems.count else { return nil }
            let item = annotationItems[row]
            let cell = NSTableCellView()

            let iconName = symbolForAnnotation(item.annotation)
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)
            icon.contentTintColor = item.annotation.color.alphaComponent > 0.1 ? item.annotation.color.withAlphaComponent(1.0) : .controlAccentColor
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)

            let titleText = L.tf("side.pageNum", item.pageIndex + 1) + " · " + (item.annotation.type ?? "Note")
            let titleLabel = NSTextField(labelWithString: titleText)
            titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
            titleLabel.textColor = .labelColor
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(titleLabel)

            let snippetRaw = item.annotation.contents ?? ""
            let snippet = snippetRaw == "PRISM_REDACT" ? "Redaction" : (snippetRaw == "PrismSignatureStamp" ? "Signature" : snippetRaw)
            let subLabel = NSTextField(labelWithString: snippet.isEmpty ? "—" : snippet)
            subLabel.font = .systemFont(ofSize: 11)
            subLabel.textColor = .secondaryLabelColor
            subLabel.lineBreakMode = .byTruncatingTail
            subLabel.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(subLabel)

            let delBtn = NSButton(image: NSImage(systemSymbolName: "trash", accessibilityDescription: nil)!, target: self, action: #selector(deleteAnnRow(_:)))
            delBtn.tag = row
            delBtn.isBordered = false
            delBtn.contentTintColor = .tertiaryLabelColor
            delBtn.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(delBtn)

            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),

                titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
                titleLabel.trailingAnchor.constraint(equalTo: delBtn.leadingAnchor, constant: -4),
                titleLabel.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),

                subLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
                subLabel.trailingAnchor.constraint(equalTo: delBtn.leadingAnchor, constant: -4),
                subLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),

                delBtn.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                delBtn.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                delBtn.widthAnchor.constraint(equalToConstant: 20),
                delBtn.heightAnchor.constraint(equalToConstant: 20)
            ])
            return cell
        }

        if tableView === bmTable {
            guard row < bookmarks.count else { return nil }
            let pageIdx = bookmarks[row]
            let cell = NSTableCellView()

            let icon = NSImageView(image: NSImage(systemSymbolName: "bookmark.fill", accessibilityDescription: nil)!)
            icon.contentTintColor = .controlAccentColor
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)

            let label = NSTextField(labelWithString: L.tf("side.pageNum", pageIdx + 1))
            label.font = .systemFont(ofSize: 12.5, weight: .medium)
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)

            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 14),
                icon.heightAnchor.constraint(equalToConstant: 14),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }
        return nil
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if let tv = notification.object as? NSTableView {
            let row = tv.selectedRow
            guard row >= 0 else { return }
            if tv === annTable, row < annotationItems.count {
                let item = annotationItems[row]
                delegate?.sidebarDidSelectAnnotation(item.annotation, on: item.page)
            } else if tv === bmTable, row < bookmarks.count {
                delegate?.sidebarDidSelectPage(index: bookmarks[row])
            }
        }
    }

    @objc private func deleteAnnRow(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0, row < annotationItems.count else { return }
        let item = annotationItems[row]
        delegate?.sidebarDidDeleteAnnotation(item.annotation, on: item.page)
    }

    private func symbolForAnnotation(_ ann: PDFAnnotation) -> String {
        switch ann.type ?? "" {
        case "Highlight": return "highlighter"
        case "Underline": return "underline"
        case "StrikeOut": return "strikethrough"
        case "Ink": return "pencil.tip"
        case "Square": return ann.contents == "PRISM_REDACT" ? "rectangle.fill" : "rectangle"
        case "Circle": return "circle"
        case "Line": return "arrow.up.right"
        case "FreeText": return "textformat"
        case "Text": return "note.text"
        case "Stamp": return "signature"
        default: return "pencil.and.outline"
        }
    }
}
