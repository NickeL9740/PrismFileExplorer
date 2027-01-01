import Foundation
import AppKit
import Carbon
import UniformTypeIdentifiers
import PrismCore

@MainActor
private final class PrismBorderlessClipboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class PrismHoverClipboardTableView: NSTableView {
    var onHoverScreenPoint: ((NSPoint) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onHoverScreenPoint?(NSEvent.mouseLocation)
    }
}

private enum ClipboardDisplayRow {
    case entry(ClipboardEntry, shortcutBadge: String?)
    case separator
}

/// ⇧⌥V / 自定义热键独立非激活剪贴板历史浮窗：
/// - 独立于主窗口运行，在任意 App 中呼出均不激活或拉起 Prism 主窗口，可跨空间/全屏应用浮层显示
/// - 支持可选直贴（CGEvent ⌘V）与 ⇧↩ 纯文本粘贴、RTF/HTML 富文本保留、离线 Vision OCR 图片检索
/// - 支持顺序粘贴队列（⌘E 入队）、自定义分组收藏板、快捷内容动作（打开链接 / 格式化 JSON / 复制图中文字 / 另存 PNG / 在 Prism 中定位）
@MainActor
public final class ClipboardPopover: NSWindowController, NSWindowDelegate, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    public static let shared = ClipboardPopover()

    private let effectView = NSVisualEffectView()
    private let previewContainer = NSView()
    private let listContainer = NSView()
    private let verticalDivider = NSBox()

    // Left preview controls
    private let previewQueueBtn = NSButton()
    private let previewPlainTextBtn = NSButton()
    private let previewPinBtn = NSButton()
    private let previewCopyBtn = NSButton()
    private let previewDeleteBtn = NSButton()
    private let previewImageView = NSImageView()
    private let previewColorSwatch = NSView()
    private let previewColorLabel = NSTextField(labelWithString: "")
    private let previewTextScroll = NSScrollView()
    private let previewTextView = NSTextView()
    private let previewQuickActionsStack = NSStackView()
    private var previewQuickActionsHeightConstraint: NSLayoutConstraint?
    private let previewMetaDivider = NSBox()
    private let previewAppIconView = NSImageView()
    private let previewMetaLabel = NSTextField(wrappingLabelWithString: "")

    // Right list controls
    private let brandLabel = NSTextField(labelWithString: L("Prism 剪贴板", "Prism Clipboard"))
    private let searchField = NSSearchField()
    private let togglePreviewBtn = NSButton()
    private let filterScroll = NSScrollView()
    private let filterStack = NSStackView()
    private let queueBar = NSView()
    private var queueBarHeightConstraint: NSLayoutConstraint?
    private let queueBarLabel = NSTextField(labelWithString: "")
    private let queueNextBtn = NSButton()
    private let queueClearBtn = NSButton()
    private let tableView = PrismHoverClipboardTableView()
    private let tableScroll = NSScrollView()
    private let footerDivider = NSBox()
    private let footerPinBtn = NSButton()
    private let footerQueueBtn = NSButton()
    private let footerDeleteBtn = NSButton()
    private let footerClearBtn = NSButton()

    private var displayRows: [ClipboardDisplayRow] = []
    private var pinnedEntries: [ClipboardEntry] = []
    private var recentEntries: [ClipboardEntry] = []
    private var pasteQueueOrderByID: [UUID: Int] = [:]
    private var activeScope: ClipboardFilterScope = .all
    private var isPreviewVisible: Bool = true
    private var previewWidthConstraint: NSLayoutConstraint?
    private var listWidthConstraint: NSLayoutConstraint?

    private weak var previousFrontmostApp: NSRunningApplication?
    private var isPresentingModalDialog: Bool = false
    private var contextMenuTargetEntryID: UUID?

    private var globalMouseMonitor: Any?
    private var localEventMonitor: Any?
    private var lastHoverScreenPoint: NSPoint = .zero
    private let rowThumbCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 80
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()

    private let panelFullWidth: CGFloat = 800
    private let panelCompactWidth: CGFloat = 480
    private let panelHeight: CGFloat = 584

    private lazy var metaDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    public init() {
        let panel = PrismBorderlessClipboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 584),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        super.init(window: panel)
        panel.delegate = self
        setupUI()
        ClipboardHistoryService.shared.onUpdate = { [weak self] in
            DispatchQueue.main.async { self?.reload(preservingSelectionID: self?.selectedEntry()?.id) }
        }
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
        if let g = globalMouseMonitor { NSEvent.removeMonitor(g) }
        if let l = localEventMonitor { NSEvent.removeMonitor(l) }
    }

    @objc private func handleLanguageChanged() {
        brandLabel.stringValue = L("Prism 剪贴板", "Prism Clipboard")
        searchField.placeholderString = L("搜索剪贴板历史 / 图片 OCR 文字…", "Search clipboard history & image OCR text…")
        togglePreviewBtn.toolTip = L("显示 / 隐藏左侧预览面板", "Show / Hide Left Preview Pane")
        previewQueueBtn.toolTip = L("加入 / 移出顺序粘贴队列 (⌘E)", "Toggle Sequential Paste Queue (⌘E)")
        previewPlainTextBtn.toolTip = L("纯文本粘贴 / 复制 (⇧↩)", "Paste / Copy Plain Text (⇧↩)")
        previewPinBtn.toolTip = L("置顶 / 取消置顶 (⌥P)", "Pin / Unpin (⌥P)")
        previewCopyBtn.toolTip = L("粘贴 / 复制当前项 (↩)", "Paste / Copy Selected (↩)")
        previewDeleteBtn.toolTip = L("删除当前项 (⌥⌫)", "Delete Selected (⌥⌫)")
        queueNextBtn.title = L("粘贴下一项", "Paste Next")
        queueClearBtn.title = L("清空", "Clear")
        func setFooter(_ btn: NSButton, _ title: String, _ shortcut: String) {
            let attr = NSMutableAttributedString(string: title, attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 11.5, weight: .medium)])
            attr.append(NSAttributedString(string: " \(shortcut)", attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)]))
            btn.attributedTitle = attr
        }
        setFooter(footerPinBtn, L("置顶", "Pin"), "⌥P")
        setFooter(footerQueueBtn, L("入队", "Queue"), "⌘E")
        setFooter(footerDeleteBtn, L("删除", "Delete"), "⌥⌫")
        setFooter(footerClearBtn, L("清空未置顶", "Clear Unpinned"), "⌥⌘⌫")
        reload(preservingSelectionID: selectedEntry()?.id)
    }

    private func setupUI() {
        guard let panel = window, let root = panel.contentView else { return }
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor

        effectView.translatesAutoresizingMaskIntoConstraints = false
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 12
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        root.addSubview(effectView)

        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        listContainer.translatesAutoresizingMaskIntoConstraints = false
        verticalDivider.translatesAutoresizingMaskIntoConstraints = false
        verticalDivider.boxType = .separator

        effectView.addSubview(previewContainer)
        effectView.addSubview(verticalDivider)
        effectView.addSubview(listContainer)

        let pWidth = previewContainer.widthAnchor.constraint(equalToConstant: 318)
        previewWidthConstraint = pWidth

        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: root.topAnchor),
            effectView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            effectView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            previewContainer.topAnchor.constraint(equalTo: effectView.topAnchor),
            previewContainer.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            previewContainer.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            pWidth,

            verticalDivider.topAnchor.constraint(equalTo: effectView.topAnchor),
            verticalDivider.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            verticalDivider.leadingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            verticalDivider.widthAnchor.constraint(equalToConstant: 1),

            listContainer.topAnchor.constraint(equalTo: effectView.topAnchor),
            listContainer.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            listContainer.leadingAnchor.constraint(equalTo: verticalDivider.trailingAnchor),
            listContainer.trailingAnchor.constraint(equalTo: effectView.trailingAnchor)
        ])

        setupPreviewPane()
        setupListPane()
    }

    private func setupPreviewPane() {
        func configureToolIcon(_ btn: NSButton, symbol: String, tooltip: String, action: Selector) {
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.isBordered = false
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
            btn.contentTintColor = .secondaryLabelColor
            btn.toolTip = tooltip
            btn.target = self
            btn.action = action
            previewContainer.addSubview(btn)
        }

        configureToolIcon(previewQueueBtn, symbol: "text.badge.plus", tooltip: L("加入 / 移出顺序粘贴队列 (⌘E)", "Toggle Sequential Paste Queue (⌘E)"), action: #selector(toggleQueueSelected))
        configureToolIcon(previewPlainTextBtn, symbol: "doc.plaintext", tooltip: L("纯文本粘贴 / 复制 (⇧↩)", "Paste / Copy Plain Text (⇧↩)"), action: #selector(copySelectedPlainText))
        configureToolIcon(previewPinBtn, symbol: "pin", tooltip: L("置顶 / 取消置顶 (⌥P)", "Pin / Unpin (⌥P)"), action: #selector(togglePinSelected))
        configureToolIcon(previewCopyBtn, symbol: "doc.on.doc", tooltip: L("粘贴 / 复制当前项 (↩)", "Paste / Copy Selected (↩)"), action: #selector(copySelected))
        configureToolIcon(previewDeleteBtn, symbol: "trash", tooltip: L("删除当前项 (⌥⌫)", "Delete Selected (⌥⌫)"), action: #selector(deleteSelected))

        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        previewImageView.imageScaling = .scaleProportionallyDown
        previewImageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewImageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        previewImageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        previewImageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        previewImageView.wantsLayer = true
        previewImageView.layer?.cornerRadius = 8
        previewImageView.layer?.masksToBounds = true
        previewImageView.isHidden = true
        previewContainer.addSubview(previewImageView)

        previewColorSwatch.translatesAutoresizingMaskIntoConstraints = false
        previewColorSwatch.wantsLayer = true
        previewColorSwatch.layer?.cornerRadius = 12
        previewColorSwatch.layer?.borderWidth = 1
        previewColorSwatch.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
        previewColorSwatch.isHidden = true
        previewContainer.addSubview(previewColorSwatch)

        previewColorLabel.translatesAutoresizingMaskIntoConstraints = false
        previewColorLabel.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        previewColorLabel.alignment = .center
        previewColorLabel.textColor = .labelColor
        previewColorLabel.isHidden = true
        previewContainer.addSubview(previewColorLabel)

        previewTextScroll.translatesAutoresizingMaskIntoConstraints = false
        previewTextScroll.hasVerticalScroller = true
        previewTextScroll.drawsBackground = false
        previewTextScroll.borderType = .noBorder
        previewTextView.isEditable = false
        previewTextView.isSelectable = true
        previewTextView.drawsBackground = false
        previewTextView.font = .systemFont(ofSize: 12.5)
        previewTextView.textColor = .labelColor
        previewTextView.textContainerInset = NSSize(width: 4, height: 6)
        previewTextView.isVerticallyResizable = true
        previewTextView.isHorizontallyResizable = false
        previewTextView.autoresizingMask = [.width]
        previewTextScroll.documentView = previewTextView
        previewContainer.addSubview(previewTextScroll)

        previewQuickActionsStack.translatesAutoresizingMaskIntoConstraints = false
        previewQuickActionsStack.orientation = .horizontal
        previewQuickActionsStack.alignment = .centerY
        previewQuickActionsStack.spacing = 6
        previewQuickActionsStack.isHidden = true
        previewContainer.addSubview(previewQuickActionsStack)
        let qaHeight = previewQuickActionsStack.heightAnchor.constraint(equalToConstant: 0)
        previewQuickActionsHeightConstraint = qaHeight

        previewMetaDivider.translatesAutoresizingMaskIntoConstraints = false
        previewMetaDivider.boxType = .separator
        previewContainer.addSubview(previewMetaDivider)

        previewAppIconView.translatesAutoresizingMaskIntoConstraints = false
        previewAppIconView.imageScaling = .scaleProportionallyDown
        previewContainer.addSubview(previewAppIconView)

        previewMetaLabel.translatesAutoresizingMaskIntoConstraints = false
        previewMetaLabel.font = .systemFont(ofSize: 11)
        previewMetaLabel.textColor = .secondaryLabelColor
        previewMetaLabel.maximumNumberOfLines = 9
        previewContainer.addSubview(previewMetaLabel)

        NSLayoutConstraint.activate([
            previewDeleteBtn.topAnchor.constraint(equalTo: previewContainer.topAnchor, constant: 10),
            previewDeleteBtn.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -12),
            previewDeleteBtn.widthAnchor.constraint(equalToConstant: 24),
            previewDeleteBtn.heightAnchor.constraint(equalToConstant: 24),

            previewCopyBtn.centerYAnchor.constraint(equalTo: previewDeleteBtn.centerYAnchor),
            previewCopyBtn.trailingAnchor.constraint(equalTo: previewDeleteBtn.leadingAnchor, constant: -5),
            previewCopyBtn.widthAnchor.constraint(equalToConstant: 24),
            previewCopyBtn.heightAnchor.constraint(equalToConstant: 24),

            previewPinBtn.centerYAnchor.constraint(equalTo: previewDeleteBtn.centerYAnchor),
            previewPinBtn.trailingAnchor.constraint(equalTo: previewCopyBtn.leadingAnchor, constant: -5),
            previewPinBtn.widthAnchor.constraint(equalToConstant: 24),
            previewPinBtn.heightAnchor.constraint(equalToConstant: 24),

            previewPlainTextBtn.centerYAnchor.constraint(equalTo: previewDeleteBtn.centerYAnchor),
            previewPlainTextBtn.trailingAnchor.constraint(equalTo: previewPinBtn.leadingAnchor, constant: -5),
            previewPlainTextBtn.widthAnchor.constraint(equalToConstant: 24),
            previewPlainTextBtn.heightAnchor.constraint(equalToConstant: 24),

            previewQueueBtn.centerYAnchor.constraint(equalTo: previewDeleteBtn.centerYAnchor),
            previewQueueBtn.trailingAnchor.constraint(equalTo: previewPlainTextBtn.leadingAnchor, constant: -5),
            previewQueueBtn.widthAnchor.constraint(equalToConstant: 24),
            previewQueueBtn.heightAnchor.constraint(equalToConstant: 24),

            previewImageView.topAnchor.constraint(equalTo: previewDeleteBtn.bottomAnchor, constant: 10),
            previewImageView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 12),
            previewImageView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -12),
            previewImageView.bottomAnchor.constraint(equalTo: previewQuickActionsStack.topAnchor, constant: -8),

            previewColorSwatch.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            previewColorSwatch.topAnchor.constraint(equalTo: previewDeleteBtn.bottomAnchor, constant: 56),
            previewColorSwatch.widthAnchor.constraint(equalToConstant: 120),
            previewColorSwatch.heightAnchor.constraint(equalToConstant: 120),

            previewColorLabel.topAnchor.constraint(equalTo: previewColorSwatch.bottomAnchor, constant: 12),
            previewColorLabel.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 12),
            previewColorLabel.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -12),

            previewTextScroll.topAnchor.constraint(equalTo: previewDeleteBtn.bottomAnchor, constant: 10),
            previewTextScroll.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 12),
            previewTextScroll.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -12),
            previewTextScroll.bottomAnchor.constraint(equalTo: previewQuickActionsStack.topAnchor, constant: -8),

            previewQuickActionsStack.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 12),
            previewQuickActionsStack.trailingAnchor.constraint(lessThanOrEqualTo: previewContainer.trailingAnchor, constant: -12),
            previewQuickActionsStack.bottomAnchor.constraint(equalTo: previewMetaDivider.topAnchor, constant: -8),
            qaHeight,

            previewMetaDivider.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 10),
            previewMetaDivider.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -10),
            previewMetaDivider.bottomAnchor.constraint(equalTo: previewMetaLabel.topAnchor, constant: -8),

            previewAppIconView.topAnchor.constraint(equalTo: previewMetaLabel.topAnchor, constant: 1),
            previewAppIconView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -12),
            previewAppIconView.widthAnchor.constraint(equalToConstant: 16),
            previewAppIconView.heightAnchor.constraint(equalToConstant: 16),

            previewMetaLabel.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 12),
            previewMetaLabel.trailingAnchor.constraint(equalTo: previewAppIconView.leadingAnchor, constant: -6),
            previewMetaLabel.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -12),
            previewMetaLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 96)
        ])
    }

    private func setupListPane() {
        brandLabel.translatesAutoresizingMaskIntoConstraints = false
        brandLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        brandLabel.textColor = .secondaryLabelColor
        listContainer.addSubview(brandLabel)

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = L("搜索剪贴板历史 / 图片 OCR 文字…", "Search clipboard history & image OCR text…")
        searchField.focusRingType = .default
        searchField.delegate = self
        listContainer.addSubview(searchField)

        togglePreviewBtn.translatesAutoresizingMaskIntoConstraints = false
        togglePreviewBtn.isBordered = false
        togglePreviewBtn.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: L("切换预览面板", "Toggle Preview"))
        togglePreviewBtn.contentTintColor = .secondaryLabelColor
        togglePreviewBtn.toolTip = L("显示 / 隐藏左侧预览面板", "Show / Hide Left Preview Pane")
        togglePreviewBtn.target = self
        togglePreviewBtn.action = #selector(togglePreviewPane)
        listContainer.addSubview(togglePreviewBtn)

        // Filter & Pinboard horizontal pill strip
        filterStack.orientation = .horizontal
        filterStack.alignment = .centerY
        filterStack.spacing = 5
        filterStack.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        filterStack.translatesAutoresizingMaskIntoConstraints = false

        let filterDoc = NSView()
        filterDoc.translatesAutoresizingMaskIntoConstraints = false
        filterDoc.addSubview(filterStack)
        NSLayoutConstraint.activate([
            filterStack.topAnchor.constraint(equalTo: filterDoc.topAnchor),
            filterStack.bottomAnchor.constraint(equalTo: filterDoc.bottomAnchor),
            filterStack.leadingAnchor.constraint(equalTo: filterDoc.leadingAnchor),
            filterStack.trailingAnchor.constraint(equalTo: filterDoc.trailingAnchor),
            filterDoc.heightAnchor.constraint(equalToConstant: 26)
        ])

        filterScroll.translatesAutoresizingMaskIntoConstraints = false
        filterScroll.drawsBackground = false
        filterScroll.borderType = .noBorder
        filterScroll.hasHorizontalScroller = false
        filterScroll.hasVerticalScroller = false
        filterScroll.documentView = filterDoc
        listContainer.addSubview(filterScroll)

        // Conditional Sequential Paste Queue bar
        queueBar.translatesAutoresizingMaskIntoConstraints = false
        queueBar.wantsLayer = true
        queueBar.layer?.cornerRadius = 6
        queueBar.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.13).cgColor
        queueBar.isHidden = true
        listContainer.addSubview(queueBar)

        queueBarLabel.translatesAutoresizingMaskIntoConstraints = false
        queueBarLabel.font = .systemFont(ofSize: 11, weight: .medium)
        queueBarLabel.textColor = .labelColor
        queueBarLabel.lineBreakMode = .byTruncatingTail
        queueBar.addSubview(queueBarLabel)

        queueNextBtn.translatesAutoresizingMaskIntoConstraints = false
        queueNextBtn.title = L("粘贴下一项", "Paste Next")
        queueNextBtn.bezelStyle = .rounded
        queueNextBtn.controlSize = .mini
        queueNextBtn.target = self
        queueNextBtn.action = #selector(pasteNextFromQueueAction)
        queueBar.addSubview(queueNextBtn)

        queueClearBtn.translatesAutoresizingMaskIntoConstraints = false
        queueClearBtn.title = L("清空", "Clear")
        queueClearBtn.bezelStyle = .recessed
        queueClearBtn.controlSize = .mini
        queueClearBtn.target = self
        queueClearBtn.action = #selector(clearPasteQueueAction)
        queueBar.addSubview(queueClearBtn)

        let qHeight = queueBar.heightAnchor.constraint(equalToConstant: 0)
        queueBarHeightConstraint = qHeight

        NSLayoutConstraint.activate([
            queueBarLabel.leadingAnchor.constraint(equalTo: queueBar.leadingAnchor, constant: 8),
            queueBarLabel.centerYAnchor.constraint(equalTo: queueBar.centerYAnchor),
            queueBarLabel.trailingAnchor.constraint(lessThanOrEqualTo: queueNextBtn.leadingAnchor, constant: -6),

            queueNextBtn.centerYAnchor.constraint(equalTo: queueBar.centerYAnchor),
            queueNextBtn.trailingAnchor.constraint(equalTo: queueClearBtn.leadingAnchor, constant: -4),

            queueClearBtn.centerYAnchor.constraint(equalTo: queueBar.centerYAnchor),
            queueClearBtn.trailingAnchor.constraint(equalTo: queueBar.trailingAnchor, constant: -6)
        ])

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("clip"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.intercellSpacing = NSSize(width: 0, height: 1)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(handleTableSingleClick)
        tableView.doubleAction = nil
        tableView.onHoverScreenPoint = { [weak self] pt in
            self?.handleHoverScreenPoint(pt)
        }

        let menu = NSMenu()
        menu.delegate = self
        tableView.menu = menu

        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.drawsBackground = false
        tableScroll.borderType = .noBorder
        listContainer.addSubview(tableScroll)

        footerDivider.frame = NSRect(x: 0, y: 0, width: 100, height: 1)
        footerDivider.translatesAutoresizingMaskIntoConstraints = false
        footerDivider.boxType = .separator
        listContainer.addSubview(footerDivider)

        func configureFooterAction(_ btn: NSButton, title: String, shortcut: String, action: Selector) {
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.isBordered = false
            btn.alignment = .left
            btn.font = .systemFont(ofSize: 11.5, weight: .medium)
            let attr = NSMutableAttributedString(
                string: title,
                attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 11.5, weight: .medium)]
            )
            attr.append(NSAttributedString(
                string: " \(shortcut)",
                attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)]
            ))
            btn.attributedTitle = attr
            btn.target = self
            btn.action = action
            listContainer.addSubview(btn)
        }

        configureFooterAction(footerPinBtn, title: L("置顶", "Pin"), shortcut: "⌥P", action: #selector(togglePinSelected))
        configureFooterAction(footerQueueBtn, title: L("入队", "Queue"), shortcut: "⌘E", action: #selector(toggleQueueSelected))
        configureFooterAction(footerDeleteBtn, title: L("删除", "Delete"), shortcut: "⌥⌫", action: #selector(deleteSelected))
        configureFooterAction(footerClearBtn, title: L("清空未置顶", "Clear Unpinned"), shortcut: "⌥⌘⌫", action: #selector(clearUnpinned))

        let lwc = listContainer.widthAnchor.constraint(equalToConstant: panelFullWidth - 319)
        self.listWidthConstraint = lwc

        NSLayoutConstraint.activate([
            lwc,
            brandLabel.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: 12),
            brandLabel.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),

            searchField.topAnchor.constraint(equalTo: listContainer.topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: brandLabel.trailingAnchor, constant: 8),
            searchField.trailingAnchor.constraint(equalTo: togglePreviewBtn.leadingAnchor, constant: -8),
            searchField.heightAnchor.constraint(equalToConstant: 26),

            togglePreviewBtn.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            togglePreviewBtn.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -10),
            togglePreviewBtn.widthAnchor.constraint(equalToConstant: 24),
            togglePreviewBtn.heightAnchor.constraint(equalToConstant: 24),

            filterScroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 6),
            filterScroll.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: 8),
            filterScroll.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -8),
            filterScroll.heightAnchor.constraint(equalToConstant: 26),

            queueBar.topAnchor.constraint(equalTo: filterScroll.bottomAnchor, constant: 4),
            queueBar.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: 10),
            queueBar.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -10),
            qHeight,

            tableScroll.topAnchor.constraint(equalTo: queueBar.bottomAnchor, constant: 4),
            tableScroll.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: 6),
            tableScroll.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -6),
            tableScroll.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -6),

            footerDivider.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: 8),
            footerDivider.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -8),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),
            footerDivider.bottomAnchor.constraint(equalTo: footerPinBtn.topAnchor, constant: -6),

            footerPinBtn.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: 12),
            footerPinBtn.bottomAnchor.constraint(equalTo: listContainer.bottomAnchor, constant: -10),
            footerPinBtn.heightAnchor.constraint(equalToConstant: 22),

            footerQueueBtn.leadingAnchor.constraint(equalTo: footerPinBtn.trailingAnchor, constant: 12),
            footerQueueBtn.centerYAnchor.constraint(equalTo: footerPinBtn.centerYAnchor),
            footerQueueBtn.heightAnchor.constraint(equalToConstant: 22),

            footerDeleteBtn.leadingAnchor.constraint(equalTo: footerQueueBtn.trailingAnchor, constant: 12),
            footerDeleteBtn.trailingAnchor.constraint(lessThanOrEqualTo: footerClearBtn.leadingAnchor, constant: -8),
            footerDeleteBtn.centerYAnchor.constraint(equalTo: footerPinBtn.centerYAnchor),
            footerDeleteBtn.heightAnchor.constraint(equalToConstant: 22),

            footerClearBtn.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -12),
            footerClearBtn.centerYAnchor.constraint(equalTo: footerPinBtn.centerYAnchor),
            footerClearBtn.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    public func toggleAtCursor() {
        if window?.isVisible == true {
            dismissPopover()
        } else {
            showAndReload()
        }
    }

    public func showAndReload() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousFrontmostApp = front
        }
        // 即使主窗口全部关闭处于低频轮询状态，呼出前也立刻同步最新系统剪贴板条目
        ClipboardHistoryService.shared.pollPasteboard()
        searchField.stringValue = ""
        reload(preservingSelectionID: nil)
        guard let panel = window else { return }
        positionPanelNearCursor(panel)
        lastHoverScreenPoint = NSEvent.mouseLocation
        // 非激活悬浮窗：仅置前并获得键盘焦点，绝不调用 NSApp.activate 或拉起 Prism 主窗口
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(searchField)
        installDismissAndShortcutMonitors()
    }

    public func dismissPopover() {
        removeDismissAndShortcutMonitors()
        window?.orderOut(nil)
        previewImageView.image = nil
        rowThumbCache.removeAllObjects()
        previousFrontmostApp = nil
    }

    /// 跟随鼠标光标定位：优先贴近当前光标所在屏幕位置弹出，右侧列表紧邻光标且严格贴边防裁剪
    private func positionPanelNearCursor(_ panel: NSWindow) {
        let w = isPreviewVisible ? panelFullWidth : panelCompactWidth
        let lockedSize = NSSize(width: w, height: panelHeight)
        panel.contentMinSize = lockedSize
        panel.contentMaxSize = lockedSize

        let mouse = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        if let vis = targetScreen?.visibleFrame {
            let margin: CGFloat = 12
            let listOffsetX: CGFloat = isPreviewVisible ? 334 : 24
            let rawX = mouse.x - listOffsetX
            let rawY = mouse.y - panelHeight + 48
            let minX = vis.minX + margin
            let maxX = max(minX, vis.maxX - w - margin)
            let minY = vis.minY + margin
            let maxY = max(minY, vis.maxY - panelHeight - margin)
            let clampedX = min(max(rawX, minX), maxX)
            let clampedY = min(max(rawY, minY), maxY)
            panel.setFrame(NSRect(x: clampedX, y: clampedY, width: w, height: panelHeight), display: true)
        } else {
            panel.setContentSize(lockedSize)
            panel.center()
        }
    }

    /// 统一安全调度自动直贴：切回目标应用后 80ms 复检 PID 与敏感应用黑名单，任一不符则放弃 ⌘V
    private func scheduleAutoPasteIfSafe(targetApp: NSRunningApplication?) {
        let cfg = ThemeConfig.load()
        guard cfg.clipboardAutoPasteEnabled,
              ClipboardHistoryService.isAccessibilityTrusted(prompt: false),
              let targetApp,
              !targetApp.isTerminated else {
            return
        }
        let targetPID = targetApp.processIdentifier
        let ignoreSensitive = cfg.clipboardIgnoreSensitiveApps
        targetApp.activate(options: [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard !targetApp.isTerminated else { return }
            // 处于系统安全输入（密码框 / sudo 终端）时严禁合成 ⌘V
            guard !IsSecureEventInputEnabled() else { return }
            let front = NSWorkspace.shared.frontmostApplication
            guard ClipboardHistoryService.shouldEmitAutoPaste(
                targetPID: targetPID,
                currentFrontmostPID: front?.processIdentifier,
                frontmostBundleID: front?.bundleIdentifier,
                ignoreSensitiveApps: ignoreSensitive
            ) else {
                return
            }
            ClipboardHistoryService.simulateCommandV()
        }
    }

    /// 执行复制或直接自动粘贴（异步预解 BLOB 防主线程卡顿，严格遵守自动直贴与目标进程安全校验）
    private func commitPaste(_ entry: ClipboardEntry, plainText: Bool) {
        let targetApp = previousFrontmostApp
        dismissPopover()
        ClipboardHistoryService.shared.copyToPasteboardAsync(entry, plainText: plainText) { [weak self] in
            self?.scheduleAutoPasteIfSafe(targetApp: targetApp)
        }
    }

    /// 弹出顺序粘贴队列下一项并自动复制或粘贴（状态栏菜单触发时实时采集当前非 Prism 前台应用，绝不复用过时缓存）
    public func pasteNextFromQueue(plainText: Bool = false) {
        guard let next = ClipboardHistoryService.shared.popNextFromPasteQueue(copyToPasteboard: false, plainText: plainText) else {
            return
        }
        let targetApp: NSRunningApplication?
        if window?.isVisible == true {
            targetApp = previousFrontmostApp
            dismissPopover()
        } else if let front = NSWorkspace.shared.frontmostApplication,
                  front.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetApp = front
        } else {
            targetApp = nil
        }
        ClipboardHistoryService.shared.copyToPasteboardAsync(next, plainText: plainText) { [weak self] in
            self?.scheduleAutoPasteIfSafe(targetApp: targetApp)
        }
    }

    private func handleHoverScreenPoint(_ screenPoint: NSPoint) {
        guard let panel = window, panel.isVisible, !isPresentingModalDialog else { return }
        let dx = screenPoint.x - lastHoverScreenPoint.x
        let dy = screenPoint.y - lastHoverScreenPoint.y
        guard (dx * dx + dy * dy) >= 2.25 else { return }
        lastHoverScreenPoint = screenPoint

        let winPoint = panel.convertPoint(fromScreen: screenPoint)
        let scrollPoint = tableScroll.contentView.convert(winPoint, from: nil)
        guard tableScroll.contentView.bounds.contains(scrollPoint) else { return }

        let tablePoint = tableView.convert(winPoint, from: nil)
        let row = tableView.row(at: tablePoint)
        guard row >= 0 && row < displayRows.count else { return }
        guard case .entry = displayRows[row] else { return }
        if tableView.selectedRow != row {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            updatePreviewForSelection()
        }
    }

    @objc private func handleTableSingleClick() {
        let clickedRow = tableView.clickedRow
        guard clickedRow >= 0 && clickedRow < displayRows.count else { return }
        guard case .entry(let entry, _) = displayRows[clickedRow] else { return }
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
        commitPaste(entry, plainText: shiftHeld)
    }

    private func installDismissAndShortcutMonitors() {
        removeDismissAndShortcutMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isPresentingModalDialog else { return }
                self.dismissPopover()
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .mouseMoved]) { [weak self] event in
            guard let self, let panel = self.window, panel.isVisible, !self.isPresentingModalDialog else { return event }
            if event.type == .mouseMoved {
                self.handleHoverScreenPoint(NSEvent.mouseLocation)
                return event
            }
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                let screenLoc = NSEvent.mouseLocation
                if !panel.frame.contains(screenLoc) {
                    self.dismissPopover()
                }
                return event
            }
            if event.type == .keyDown && panel.isKeyWindow {
                if self.handleKeyDownEvent(event) {
                    return nil
                }
            }
            return event
        }
    }

    private func removeDismissAndShortcutMonitors() {
        if let g = globalMouseMonitor {
            NSEvent.removeMonitor(g)
            globalMouseMonitor = nil
        }
        if let l = localEventMonitor {
            NSEvent.removeMonitor(l)
            localEventMonitor = nil
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard !isPresentingModalDialog else { return }
        dismissPopover()
    }

    private func handleKeyDownEvent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // 保护 CJK 输入法选词期：存在未提交 markedText 时放行 Esc/Return/方向键给 IME
        if let editor = searchField.currentEditor() as? NSTextView, editor.hasMarkedText() {
            return false
        }

        // Esc 关闭
        if event.keyCode == 53 {
            dismissPopover()
            return true
        }
        // ⇧Return 纯文本粘贴/复制并关闭
        if mods == .shift && (event.keyCode == 36 || event.keyCode == 76) {
            copySelectedPlainText()
            return true
        }
        // Return 粘贴/复制并关闭
        if mods.isEmpty && (event.keyCode == 36 || event.keyCode == 76) {
            copySelected()
            return true
        }
        // Up / Down 在列表间移动
        if event.keyCode == 125 {
            moveSelection(delta: 1)
            return true
        }
        if event.keyCode == 126 {
            moveSelection(delta: -1)
            return true
        }
        // ⌘E 加入 / 移出顺序粘贴队列
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "e" {
            toggleQueueSelected()
            return true
        }
        // ⌥P 置顶 / 取消置顶
        if mods == .option && event.charactersIgnoringModifiers?.lowercased() == "p" {
            togglePinSelected()
            return true
        }
        // ⌥⌫ 删除当前项（若焦点在搜索框且搜索框有文本，放行原生按词删除）
        if mods == .option && event.keyCode == 51 {
            if let editor = searchField.currentEditor(), window?.firstResponder === editor, !searchField.stringValue.isEmpty {
                return false
            }
            deleteSelected()
            return true
        }
        // ⌥⌘⌫ 清空未置顶历史
        if mods == [.option, .command] && event.keyCode == 51 {
            clearUnpinned()
            return true
        }
        // ⌘1..⌘9 快速粘贴/复制最近历史前 9 项
        if mods == .command, let ch = event.charactersIgnoringModifiers, let num = Int(ch), (1...9).contains(num) {
            let idx = num - 1
            if idx < recentEntries.count {
                commitPaste(recentEntries[idx], plainText: false)
                return true
            }
        }
        // ⌥1..⌥9 快速粘贴/复制置顶前 9 项
        if mods == .option, let ch = event.charactersIgnoringModifiers, let num = Int(ch), (1...9).contains(num) {
            let idx = num - 1
            if idx < pinnedEntries.count {
                commitPaste(pinnedEntries[idx], plainText: false)
                return true
            }
        }
        return false
    }

    private func moveSelection(delta: Int) {
        guard !displayRows.isEmpty else { return }
        var row = tableView.selectedRow
        if row < 0 {
            row = delta > 0 ? 0 : displayRows.count - 1
        } else {
            row += delta
        }
        while row >= 0 && row < displayRows.count {
            if case .entry = displayRows[row] {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                tableView.scrollRowToVisible(row)
                updatePreviewForSelection()
                return
            }
            row += delta
        }
    }

    // MARK: - Filter Pills & Queue Bar

    private func allAvailableBoardNames() -> [String] {
        var result: [String] = []
        for b in ThemeConfig.load().clipboardCustomBoards {
            let trimmed = b.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !result.contains(trimmed) {
                result.append(trimmed)
            }
        }
        for b in ClipboardHistoryService.shared.usedBoardNames() where !result.contains(b) {
            result.append(b)
        }
        return result
    }

    private func rebuildFilterPills() {
        for v in filterStack.arrangedSubviews {
            filterStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let builtIns: [(String, ClipboardFilterScope)] = [
            (L("全部", "All"), .all),
            (L("置顶", "Pin"), .pinned),
            (L("文本", "Text"), .text),
            (L("图片", "Images"), .image),
            (L("文件", "Files"), .files)
        ]

        var allScopes: [(String, ClipboardFilterScope)] = builtIns
        for board in allAvailableBoardNames() {
            allScopes.append(("#\(board)", .board(board)))
        }

        if case .board(let activeBoard) = activeScope,
           !allAvailableBoardNames().contains(activeBoard) {
            activeScope = .all
        }

        for (title, scope) in allScopes {
            let btn = makeFilterPillButton(title: title, isActive: scope == activeScope)
            btn.target = self
            btn.action = #selector(filterPillClicked(_:))
            btn.identifier = NSUserInterfaceItemIdentifier(scopeKey(for: scope))
            filterStack.addArrangedSubview(btn)
        }

        let addBoardBtn = makeFilterPillButton(title: L("+ 分组", "+ Board"), isActive: false)
        addBoardBtn.target = self
        addBoardBtn.action = #selector(createNewBoardPrompt)
        filterStack.addArrangedSubview(addBoardBtn)
    }

    private func makeFilterPillButton(title: String, isActive: Bool) -> NSButton {
        let btn = NSButton(title: title, target: nil, action: nil)
        btn.isBordered = false
        btn.wantsLayer = true
        btn.font = .systemFont(ofSize: 11, weight: isActive ? .semibold : .regular)
        btn.contentTintColor = isActive ? .controlAccentColor : .secondaryLabelColor
        btn.attributedTitle = NSAttributedString(
            string: "  \(title)  ",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: isActive ? .semibold : .regular),
                .foregroundColor: isActive ? NSColor.controlAccentColor : NSColor.secondaryLabelColor
            ]
        )
        btn.layer?.cornerRadius = 10
        btn.layer?.backgroundColor = isActive
            ? NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
            : NSColor.quaternaryLabelColor.withAlphaComponent(0.16).cgColor
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.heightAnchor.constraint(equalToConstant: 21).isActive = true
        return btn
    }

    private func scopeKey(for scope: ClipboardFilterScope) -> String {
        switch scope {
        case .all: return "scope:all"
        case .pinned: return "scope:pinned"
        case .text: return "scope:text"
        case .image: return "scope:image"
        case .files: return "scope:files"
        case .board(let name): return "board:\(name)"
        }
    }

    private func scope(fromKey key: String) -> ClipboardFilterScope {
        switch key {
        case "scope:pinned": return .pinned
        case "scope:text": return .text
        case "scope:image": return .image
        case "scope:files": return .files
        default:
            if key.hasPrefix("board:") {
                return .board(String(key.dropFirst(6)))
            }
            return .all
        }
    }

    @objc private func filterPillClicked(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        activeScope = scope(fromKey: key)
        reload(preservingSelectionID: selectedEntry()?.id)
    }

    private func updateQueueBar() {
        let queued = ClipboardHistoryService.shared.pasteQueueEntries()
        var orderMap: [UUID: Int] = [:]
        orderMap.reserveCapacity(queued.count)
        for (idx, item) in queued.enumerated() {
            orderMap[item.id] = idx + 1
        }
        pasteQueueOrderByID = orderMap
        if queued.isEmpty {
            queueBar.isHidden = true
            queueBarHeightConstraint?.constant = 0
        } else {
            queueBar.isHidden = false
            queueBarHeightConstraint?.constant = 28
            let headPreview = queued[0].previewLine
            let clipped = headPreview.count > 26 ? String(headPreview.prefix(26)) + "…" : headPreview
            queueBarLabel.stringValue = L("顺序队列 (\(queued.count)) · 下一项: \(clipped)", "Paste Queue (\(queued.count)) · Next: \(clipped)")
        }
    }

    private func reload(preservingSelectionID: UUID? = nil) {
        rebuildFilterPills()
        updateQueueBar()

        let all = ClipboardHistoryService.shared.allEntries(filter: searchField.stringValue, scope: activeScope)
        pinnedEntries = all.filter(\.pinned)
        recentEntries = all.filter { !$0.pinned }

        var rows: [ClipboardDisplayRow] = []
        for (idx, item) in pinnedEntries.enumerated() {
            let badge = idx < 9 ? "⌥\(idx + 1)" : nil
            rows.append(.entry(item, shortcutBadge: badge))
        }
        if !pinnedEntries.isEmpty && !recentEntries.isEmpty {
            rows.append(.separator)
        }
        for (idx, item) in recentEntries.enumerated() {
            let badge = idx < 9 ? "⌘\(idx + 1)" : nil
            rows.append(.entry(item, shortcutBadge: badge))
        }
        displayRows = rows
        tableView.reloadData()

        if let targetID = preservingSelectionID,
           let matchedRow = displayRows.firstIndex(where: {
               if case .entry(let e, _) = $0 { return e.id == targetID }
               return false
           }) {
            tableView.selectRowIndexes(IndexSet(integer: matchedRow), byExtendingSelection: false)
        } else if let firstEntryRow = displayRows.firstIndex(where: {
            if case .entry = $0 { return true }
            return false
        }) {
            tableView.selectRowIndexes(IndexSet(integer: firstEntryRow), byExtendingSelection: false)
        }
        updatePreviewForSelection()
    }

    private func selectedEntry() -> ClipboardEntry? {
        let row = tableView.selectedRow
        guard row >= 0 && row < displayRows.count else { return nil }
        if case .entry(let entry, _) = displayRows[row] {
            return entry
        }
        return nil
    }

    private func entryForContextAction() -> ClipboardEntry? {
        if let targetID = contextMenuTargetEntryID,
           let matched = ClipboardHistoryService.shared.allEntries().first(where: { $0.id == targetID }) {
            return matched
        }
        return selectedEntry()
    }

    // MARK: - Preview & Quick Content Actions

    private func rebuildQuickActions(for entry: ClipboardEntry?) {
        for v in previewQuickActionsStack.arrangedSubviews {
            previewQuickActionsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let entry else {
            previewQuickActionsStack.isHidden = true
            previewQuickActionsHeightConstraint?.constant = 0
            return
        }

        func addActionButton(title: String, symbol: String, action: Selector) {
            let btn = NSButton(title: title, target: self, action: action)
            btn.bezelStyle = .rounded
            btn.controlSize = .mini
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            btn.imagePosition = .imageLeading
            btn.font = .systemFont(ofSize: 10.5, weight: .medium)
            previewQuickActionsStack.addArrangedSubview(btn)
        }

        if entry.detectedURL != nil {
            addActionButton(title: L("在浏览器打开", "Open in Browser"), symbol: "safari", action: #selector(quickOpenURL))
        }
        if entry.prettyPrintedJSON != nil {
            addActionButton(title: L("格式化 JSON", "Format JSON"), symbol: "curlybraces", action: #selector(quickFormatJSON))
        }
        if entry.kind == .image, let ocr = entry.ocrText, !ocr.isEmpty {
            addActionButton(title: L("复制图中文字", "Copy OCR Text"), symbol: "text.viewfinder", action: #selector(quickCopyOCRText))
        }
        if entry.kind == .image {
            addActionButton(title: L("另存 PNG…", "Save PNG…"), symbol: "square.and.arrow.down", action: #selector(quickSaveImagePNG))
        }
        if entry.detectedLocalPath != nil {
            addActionButton(title: L("在 Prism 定位", "Reveal in Prism"), symbol: "folder", action: #selector(quickRevealInPrism))
        }

        let hasActions = !previewQuickActionsStack.arrangedSubviews.isEmpty
        previewQuickActionsStack.isHidden = !hasActions
        previewQuickActionsHeightConstraint?.constant = hasActions ? 24 : 0
    }

    private func updatePreviewForSelection() {
        guard let entry = selectedEntry() else {
            previewImageView.isHidden = true
            previewColorSwatch.isHidden = true
            previewColorLabel.isHidden = true
            previewTextScroll.isHidden = false
            previewTextView.string = L("当前筛选条件下暂无剪贴板历史", "No clipboard items match this filter")
            previewAppIconView.image = nil
            previewMetaLabel.stringValue = ""
            previewPinBtn.image = NSImage(systemSymbolName: "pin", accessibilityDescription: L("置顶", "Pin"))
            previewPinBtn.contentTintColor = .secondaryLabelColor
            previewQueueBtn.contentTintColor = .secondaryLabelColor
            rebuildQuickActions(for: nil)
            return
        }

        previewPinBtn.image = NSImage(
            systemSymbolName: entry.pinned ? "pin.fill" : "pin",
            accessibilityDescription: entry.pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin")
        )
        previewPinBtn.contentTintColor = entry.pinned ? .controlAccentColor : .secondaryLabelColor

        let inQueue = ClipboardHistoryService.shared.isInPasteQueue(id: entry.id)
        previewQueueBtn.image = NSImage(
            systemSymbolName: inQueue ? "text.badge.checkmark" : "text.badge.plus",
            accessibilityDescription: inQueue ? L("移出顺序队列", "Remove from Queue") : L("加入顺序队列", "Add to Queue")
        )
        previewQueueBtn.contentTintColor = inQueue ? .systemBlue : .secondaryLabelColor

        rebuildQuickActions(for: entry)

        if let hex = entry.detectedColorHex, let color = Self.nsColor(fromHex: hex) {
            previewImageView.isHidden = true
            previewTextScroll.isHidden = true
            previewColorSwatch.isHidden = false
            previewColorLabel.isHidden = false
            previewColorSwatch.layer?.backgroundColor = color.cgColor
            previewColorLabel.stringValue = hex
        } else if ClipboardHistoryService.previewMode(for: entry) == .image {
            previewColorSwatch.isHidden = true
            previewColorLabel.isHidden = true
            previewTextScroll.isHidden = true
            previewImageView.isHidden = false
            previewImageView.image = nil
            let targetID = entry.id
            struct SendableImageBox: @unchecked Sendable { let image: NSImage? }
            DispatchQueue.global(qos: .userInitiated).async {
                let imgBox = SendableImageBox(image: ClipboardHistoryService.shared.loadThumbnail(for: entry, maxPixelSize: 512))
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.selectedEntry()?.id == targetID else { return }
                    self.previewImageView.image = imgBox.image
                }
            }
        } else {
            previewImageView.isHidden = true
            previewColorSwatch.isHidden = true
            previewColorLabel.isHidden = true
            previewTextScroll.isHidden = false
            previewTextView.string = entry.kind == .fileURLs ? entry.filePaths.joined(separator: "\n") : entry.text
        }

        var lines: [String] = []
        if let app = entry.sourceAppName, !app.isEmpty {
            lines.append(L("来源应用: \(app)", "Source App: \(app)"))
        } else {
            lines.append(L("来源应用: 系统剪贴板", "Source: System Clipboard"))
        }
        var badges: [String] = []
        if entry.hasRichText { badges.append(L("富文本 RTF/HTML", "Rich Text (RTF/HTML)")) }
        if let board = entry.boardName, !board.isEmpty { badges.append(L("分组 #\(board)", "Board #\(board)")) }
        if !badges.isEmpty {
            lines.append(L("属性: \(badges.joined(separator: " · "))", "Tags: \(badges.joined(separator: " · "))"))
        }
        if let w = entry.imageWidth, let h = entry.imageHeight, w > 0, h > 0 {
            lines.append(L("尺寸: \(w)×\(h)", "Dimensions: \(w)×\(h)"))
        } else if entry.kind == .fileURLs {
            lines.append(L("项目数: \(entry.filePaths.count)", "Items: \(entry.filePaths.count)"))
        } else {
            lines.append(L("字符数: \(entry.text.count)", "Characters: \(entry.text.count)"))
        }
        let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(entry.byteSize), countStyle: .file)
        lines.append(L("大小: \(sizeStr) · 复制 \(entry.copyCount) 次", "Size: \(sizeStr) · Copied \(entry.copyCount)×"))
        lines.append(L("最近复制: \(metaDateFormatter.string(from: entry.timestamp))", "Copied: \(metaDateFormatter.string(from: entry.timestamp))"))
        if let ocr = entry.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines), !ocr.isEmpty {
            let compact = ocr.replacingOccurrences(of: "\n", with: " ")
            let clipped = compact.count > 90 ? String(compact.prefix(90)) + "…" : compact
            lines.append(L("OCR 识别: \(clipped)", "OCR Text: \(clipped)"))
        }
        previewMetaLabel.stringValue = lines.joined(separator: "\n")

        if let bid = entry.sourceAppBundleID,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            previewAppIconView.image = NSWorkspace.shared.icon(forFile: appURL.path)
        } else {
            previewAppIconView.image = nil
        }
    }

    // MARK: - Quick Content Action Handlers

    @objc private func quickOpenURL() {
        guard let entry = selectedEntry(), let url = entry.detectedURL else { return }
        dismissPopover()
        NSWorkspace.shared.open(url)
    }

    /// 在弹出系统模态弹窗前安全降级 .popUpMenu 浮窗层级并激活 Prism，彻底避免 Z-Order 遮挡与键盘焦点锁死
    private func runModalSafely<T>(_ body: () -> T) -> T {
        isPresentingModalDialog = true
        let hostPanel = window
        let wasVisible = hostPanel?.isVisible == true
        hostPanel?.level = .normal
        if wasVisible {
            hostPanel?.orderOut(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        defer {
            hostPanel?.level = .popUpMenu
            isPresentingModalDialog = false
            if wasVisible {
                hostPanel?.orderFrontRegardless()
                hostPanel?.makeKey()
            }
        }
        return body()
    }

    @objc private func quickFormatJSON() {
        guard let entry = selectedEntry(), let pretty = entry.prettyPrintedJSON else { return }
        ClipboardHistoryService.shared.writePlainStringToPasteboard(pretty, suppressCapture: true)
        previewTextView.string = pretty
    }

    @objc private func quickCopyOCRText() {
        guard let entry = selectedEntry(), let ocr = entry.ocrText, !ocr.isEmpty else { return }
        ClipboardHistoryService.shared.writePlainStringToPasteboard(ocr, suppressCapture: true)
        let targetApp = previousFrontmostApp
        dismissPopover()
        scheduleAutoPasteIfSafe(targetApp: targetApp)
    }

    @objc private func quickSaveImagePNG() {
        guard let entry = selectedEntry(), entry.kind == .image else { return }
        let timestamp = Int(entry.timestamp.timeIntervalSince1970)
        ClipboardHistoryService.shared.loadImageDataAsync(for: entry) { [weak self] data in
            guard let self, let data else { return }
            let chosenURL: URL? = self.runModalSafely {
                let panel = NSSavePanel()
                panel.level = .floating
                panel.title = L("另存剪贴板图片为 PNG", "Save Clipboard Image as PNG")
                panel.allowedContentTypes = [.png]
                panel.nameFieldStringValue = "Clipboard-\(timestamp).png"
                return panel.runModal() == .OK ? panel.url : nil
            }
            if let url = chosenURL {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    @objc private func quickRevealInPrism() {
        guard let entry = selectedEntry(), let path = entry.detectedLocalPath else { return }
        dismissPopover()
        let url = URL(fileURLWithPath: path)
        // 定位 .prismaddon 时仅打开其所在目录，避免误触发插件安装流程
        let target = url.pathExtension.lowercased() == "prismaddon" ? url.deletingLastPathComponent() : url
        NSApp.delegate?.application?(NSApp, open: [target])
    }

    // MARK: - Context Menu (NSMenuDelegate)

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let clickedRow = tableView.clickedRow
        let row = clickedRow >= 0 ? clickedRow : tableView.selectedRow
        guard row >= 0, row < displayRows.count, case .entry(let entry, _) = displayRows[row] else {
            contextMenuTargetEntryID = nil
            return
        }
        contextMenuTargetEntryID = entry.id
        if tableView.selectedRow != row {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            updatePreviewForSelection()
        }

        let autoPasteOn = ThemeConfig.load().clipboardAutoPasteEnabled
            && ClipboardHistoryService.isAccessibilityTrusted(prompt: false)
        let pasteTitle = autoPasteOn ? L("直接粘贴 (↩)", "Auto-Paste (↩)") : L("复制 (↩)", "Copy (↩)")
        let plainTitle = autoPasteOn ? L("纯文本粘贴 (⇧↩)", "Paste Plain Text (⇧↩)") : L("以纯文本复制 (⇧↩)", "Copy Plain Text (⇧↩)")

        menu.addItem(withTitle: pasteTitle, action: #selector(contextCopySelected), keyEquivalent: "").target = self
        menu.addItem(withTitle: plainTitle, action: #selector(contextCopyPlainText), keyEquivalent: "").target = self

        let inQueue = ClipboardHistoryService.shared.isInPasteQueue(id: entry.id)
        let queueTitle = inQueue ? L("移出顺序粘贴队列 (⌘E)", "Remove from Paste Queue (⌘E)") : L("加入顺序粘贴队列 (⌘E)", "Add to Paste Queue (⌘E)")
        menu.addItem(withTitle: queueTitle, action: #selector(contextToggleQueue), keyEquivalent: "").target = self
        menu.addItem(.separator())

        let pinTitle = entry.pinned ? L("取消置顶 (⌥P)", "Unpin (⌥P)") : L("置顶 (⌥P)", "Pin (⌥P)")
        menu.addItem(withTitle: pinTitle, action: #selector(contextTogglePin), keyEquivalent: "").target = self

        let boardMenuItem = NSMenuItem(title: L("移动到分组…", "Move to Board…"), action: nil, keyEquivalent: "")
        let boardSubmenu = NSMenu(title: L("移动到分组…", "Move to Board…"))
        let boards = allAvailableBoardNames()
        for b in boards {
            let item = boardSubmenu.addItem(withTitle: "#\(b)", action: #selector(contextAssignBoard(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = b
            item.state = (entry.boardName == b) ? .on : .off
        }
        if !boards.isEmpty {
            boardSubmenu.addItem(.separator())
        }
        if entry.boardName != nil {
            let removeItem = boardSubmenu.addItem(withTitle: L("移出当前分组", "Remove from Board"), action: #selector(contextRemoveBoard), keyEquivalent: "")
            removeItem.target = self
        }
        let newBoardItem = boardSubmenu.addItem(withTitle: L("新建分组…", "New Board…"), action: #selector(contextCreateAndAssignBoard), keyEquivalent: "")
        newBoardItem.target = self
        boardMenuItem.submenu = boardSubmenu
        menu.addItem(boardMenuItem)

        menu.addItem(.separator())
        menu.addItem(withTitle: L("删除 (⌥⌫)", "Delete (⌥⌫)"), action: #selector(contextDeleteSelected), keyEquivalent: "").target = self
    }

    @objc private func contextCopySelected() {
        guard let entry = entryForContextAction() else { return }
        commitPaste(entry, plainText: false)
    }

    @objc private func contextCopyPlainText() {
        guard let entry = entryForContextAction() else { return }
        commitPaste(entry, plainText: true)
    }

    @objc private func contextToggleQueue() {
        guard let entry = entryForContextAction() else { return }
        if ClipboardHistoryService.shared.isInPasteQueue(id: entry.id) {
            ClipboardHistoryService.shared.removeFromPasteQueue(id: entry.id)
        } else {
            ClipboardHistoryService.shared.enqueueForSequentialPaste(id: entry.id)
        }
        reload(preservingSelectionID: entry.id)
    }

    @objc private func contextTogglePin() {
        guard let entry = entryForContextAction() else { return }
        ClipboardHistoryService.shared.togglePin(id: entry.id)
        reload(preservingSelectionID: entry.id)
    }

    @objc private func contextAssignBoard(_ sender: NSMenuItem) {
        guard let entry = entryForContextAction(), let boardName = sender.representedObject as? String else { return }
        ClipboardHistoryService.shared.setBoard(boardName, for: entry.id)
        reload(preservingSelectionID: entry.id)
    }

    @objc private func contextRemoveBoard() {
        guard let entry = entryForContextAction() else { return }
        ClipboardHistoryService.shared.setBoard(nil, for: entry.id)
        reload(preservingSelectionID: entry.id)
    }

    @objc private func contextCreateAndAssignBoard() {
        let targetID = entryForContextAction()?.id
        promptForNewBoardName { [weak self] newName in
            guard let self else { return }
            if let targetID {
                ClipboardHistoryService.shared.setBoard(newName, for: targetID)
            }
            self.reload(preservingSelectionID: targetID)
        }
    }

    @objc private func contextDeleteSelected() {
        guard let entry = entryForContextAction() else { return }
        ClipboardHistoryService.shared.delete(id: entry.id)
        reload(preservingSelectionID: nil)
    }

    @objc private func createNewBoardPrompt() {
        promptForNewBoardName { [weak self] newName in
            guard let self else { return }
            self.activeScope = .board(newName)
            self.reload(preservingSelectionID: nil)
        }
    }

    private func promptForNewBoardName(onCreated: (String) -> Void) {
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.placeholderString = L("分组名称", "Board Name")
        let resp: NSApplication.ModalResponse = runModalSafely {
            let alert = NSAlert()
            alert.messageText = L("新建剪贴板收藏分组", "New Clipboard Pinboard")
            alert.informativeText = L("输入分组名称（例如：工作、代码片段、常用地址、配色）：", "Enter a pinboard name (e.g., Work, Snippets, Links, Colors):")
            alert.addButton(withTitle: L("创建", "Create"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            alert.accessoryView = input
            alert.window.level = .floating
            alert.window.initialFirstResponder = input
            return alert.runModal()
        }

        guard resp == .alertFirstButtonReturn else { return }
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        ThemeConfig.update { cfg in
            if !cfg.clipboardCustomBoards.contains(name) {
                cfg.clipboardCustomBoards.append(name)
            }
        }
        onCreated(name)
    }

    // MARK: - Toolbar & Footer Actions

    @objc private func togglePreviewPane() {
        isPreviewVisible.toggle()
        previewContainer.isHidden = !isPreviewVisible
        verticalDivider.isHidden = !isPreviewVisible
        previewWidthConstraint?.constant = isPreviewVisible ? 318 : 0
        listWidthConstraint?.constant = isPreviewVisible ? (panelFullWidth - 319) : panelCompactWidth
        if let panel = window {
            var frame = panel.frame
            let nextW = isPreviewVisible ? panelFullWidth : panelCompactWidth
            let lockedSize = NSSize(width: nextW, height: panelHeight)
            panel.contentMinSize = lockedSize
            panel.contentMaxSize = lockedSize
            let delta = nextW - frame.width
            frame.origin.x -= delta
            frame.size.width = nextW
            frame.size.height = panelHeight
            if let screenFrame = (panel.screen ?? NSScreen.main)?.visibleFrame {
                if frame.minX < screenFrame.minX + 8 {
                    frame.origin.x = screenFrame.minX + 8
                }
                if frame.maxX > screenFrame.maxX - 8 {
                    frame.origin.x = max(screenFrame.minX + 8, screenFrame.maxX - frame.width - 8)
                }
            }
            panel.setFrame(frame, display: true, animate: true)
        }
    }

    public func controlTextDidChange(_ obj: Notification) {
        reload(preservingSelectionID: selectedEntry()?.id)
    }

    @objc private func copySelected() {
        guard let entry = selectedEntry() else { return }
        commitPaste(entry, plainText: false)
    }

    @objc private func copySelectedPlainText() {
        guard let entry = selectedEntry() else { return }
        commitPaste(entry, plainText: true)
    }

    @objc private func toggleQueueSelected() {
        guard let entry = selectedEntry() else { return }
        if ClipboardHistoryService.shared.isInPasteQueue(id: entry.id) {
            ClipboardHistoryService.shared.removeFromPasteQueue(id: entry.id)
        } else {
            ClipboardHistoryService.shared.enqueueForSequentialPaste(id: entry.id)
        }
        reload(preservingSelectionID: entry.id)
    }

    @objc private func pasteNextFromQueueAction() {
        pasteNextFromQueue(plainText: NSEvent.modifierFlags.contains(.shift))
    }

    @objc private func clearPasteQueueAction() {
        ClipboardHistoryService.shared.clearPasteQueue()
        reload(preservingSelectionID: selectedEntry()?.id)
    }

    @objc private func togglePinSelected() {
        guard let entry = selectedEntry() else { return }
        ClipboardHistoryService.shared.togglePin(id: entry.id)
        reload(preservingSelectionID: entry.id)
    }

    @objc private func deleteSelected() {
        guard let entry = selectedEntry() else { return }
        let curRow = tableView.selectedRow
        var nextID: UUID? = nil
        if curRow >= 0 {
            for r in (curRow + 1)..<displayRows.count {
                if case .entry(let e, _) = displayRows[r] { nextID = e.id; break }
            }
            if nextID == nil {
                for r in stride(from: curRow - 1, through: 0, by: -1) {
                    if case .entry(let e, _) = displayRows[r] { nextID = e.id; break }
                }
            }
        }
        ClipboardHistoryService.shared.delete(id: entry.id)
        reload(preservingSelectionID: nextID)
    }

    @objc private func clearUnpinned() {
        let count = recentEntries.count
        guard count > 0 else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("确认清空全部未置顶的 \(count) 条剪贴板历史？", "Clear all \(count) unpinned clipboard entries?")
        alert.informativeText = L("已置顶项会保留，此操作无法撤销。", "Pinned entries will be kept. This action cannot be undone.")
        alert.addButton(withTitle: L("清空", "Clear"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ClipboardHistoryService.shared.clearUnpinned()
        reload(preservingSelectionID: nil)
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        displayRows.count
    }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < displayRows.count else { return 28 }
        switch displayRows[row] {
        case .separator:
            return 10
        case .entry(let e, _):
            return e.kind == .image ? 42 : 28
        }
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard row < displayRows.count else { return false }
        if case .separator = displayRows[row] { return false }
        return true
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        updatePreviewForSelection()
    }

    private func makeMiniTagLabel(_ text: String, color: NSColor) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = .monospacedSystemFont(ofSize: 9.5, weight: .semibold)
        lbl.textColor = color
        lbl.wantsLayer = true
        lbl.layer?.cornerRadius = 3
        lbl.layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
        lbl.setContentHuggingPriority(.required, for: .horizontal)
        lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
        return lbl
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < displayRows.count else { return nil }
        switch displayRows[row] {
        case .separator:
            let container = NSView()
            let line = NSBox(frame: NSRect(x: 0, y: 0, width: 100, height: 1))
            line.translatesAutoresizingMaskIntoConstraints = false
            line.boxType = .separator
            container.addSubview(line)
            NSLayoutConstraint.activate([
                line.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
                line.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
                line.heightAnchor.constraint(equalToConstant: 1),
                line.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            return container

        case .entry(let e, let badge):
            let cell = NSTableCellView()

            // Trailing stack: optional Q# / RTF / OCR / #board + shortcut badge
            let trailingStack = NSStackView()
            trailingStack.orientation = .horizontal
            trailingStack.alignment = .centerY
            trailingStack.spacing = 4
            trailingStack.translatesAutoresizingMaskIntoConstraints = false
            trailingStack.setContentHuggingPriority(.required, for: .horizontal)
            trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)

            if let qNum = pasteQueueOrderByID[e.id] {
                trailingStack.addArrangedSubview(makeMiniTagLabel(" Q\(qNum) ", color: .systemBlue))
            }
            if e.hasRichText {
                trailingStack.addArrangedSubview(makeMiniTagLabel(" RTF ", color: .systemPurple))
            }
            if e.kind == .image, let ocr = e.ocrText, !ocr.isEmpty {
                trailingStack.addArrangedSubview(makeMiniTagLabel(" OCR ", color: .systemTeal))
            }
            if let board = e.boardName, !board.isEmpty {
                let clippedBoard = board.count > 8 ? String(board.prefix(8)) + "…" : board
                trailingStack.addArrangedSubview(makeMiniTagLabel(" #\(clippedBoard) ", color: .secondaryLabelColor))
            }

            let badgeLabel = NSTextField(labelWithString: badge ?? "")
            badgeLabel.translatesAutoresizingMaskIntoConstraints = false
            badgeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            badgeLabel.textColor = .secondaryLabelColor
            badgeLabel.alignment = .right
            badgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
            trailingStack.addArrangedSubview(badgeLabel)
            cell.addSubview(trailingStack)

            var leadingAnchor = cell.leadingAnchor
            var leadingOffset: CGFloat = 10

            if e.pinned {
                let pinIcon = NSImageView()
                pinIcon.translatesAutoresizingMaskIntoConstraints = false
                pinIcon.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: L("已置顶", "Pinned"))
                pinIcon.contentTintColor = .systemOrange
                cell.addSubview(pinIcon)
                NSLayoutConstraint.activate([
                    pinIcon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                    pinIcon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    pinIcon.widthAnchor.constraint(equalToConstant: 11),
                    pinIcon.heightAnchor.constraint(equalToConstant: 11)
                ])
                leadingAnchor = pinIcon.trailingAnchor
                leadingOffset = 6
            }

            if e.kind == .image {
                let iv = NSImageView()
                iv.translatesAutoresizingMaskIntoConstraints = false
                iv.identifier = NSUserInterfaceItemIdentifier(e.id.uuidString)
                iv.imageScaling = .scaleProportionallyDown
                iv.wantsLayer = true
                iv.layer?.cornerRadius = 4
                iv.layer?.masksToBounds = true
                if let cached = cachedRowThumbnailIfReady(for: e) {
                    iv.image = cached
                } else {
                    iv.image = NSImage(systemSymbolName: "photo", accessibilityDescription: L("图片", "Images"))
                    loadRowThumbnailAsync(for: e, into: iv)
                }
                cell.addSubview(iv)

                let dimLabel = NSTextField(labelWithString: e.previewLine)
                dimLabel.translatesAutoresizingMaskIntoConstraints = false
                dimLabel.font = .systemFont(ofSize: 11.5)
                dimLabel.textColor = .secondaryLabelColor
                dimLabel.lineBreakMode = .byTruncatingTail
                cell.addSubview(dimLabel)

                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingOffset),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 52),
                    iv.heightAnchor.constraint(equalToConstant: 34),

                    dimLabel.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
                    dimLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -6),
                    dimLabel.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

                    trailingStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                    trailingStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
                return cell
            }

            if let hex = e.detectedColorHex, let color = Self.nsColor(fromHex: hex) {
                let swatch = NSView()
                swatch.translatesAutoresizingMaskIntoConstraints = false
                swatch.wantsLayer = true
                swatch.layer?.cornerRadius = 3
                swatch.layer?.backgroundColor = color.cgColor
                swatch.layer?.borderWidth = 0.5
                swatch.layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
                cell.addSubview(swatch)
                NSLayoutConstraint.activate([
                    swatch.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingOffset),
                    swatch.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    swatch.widthAnchor.constraint(equalToConstant: 12),
                    swatch.heightAnchor.constraint(equalToConstant: 12)
                ])
                leadingAnchor = swatch.trailingAnchor
                leadingOffset = 6
            } else if e.kind == .fileURLs {
                let fileIcon = NSImageView()
                fileIcon.translatesAutoresizingMaskIntoConstraints = false
                fileIcon.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: L("文件", "Files"))
                fileIcon.contentTintColor = .secondaryLabelColor
                cell.addSubview(fileIcon)
                NSLayoutConstraint.activate([
                    fileIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingOffset),
                    fileIcon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    fileIcon.widthAnchor.constraint(equalToConstant: 13),
                    fileIcon.heightAnchor.constraint(equalToConstant: 13)
                ])
                leadingAnchor = fileIcon.trailingAnchor
                leadingOffset = 6
            }

            let tf = NSTextField(labelWithString: e.previewLine)
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.font = .systemFont(ofSize: 12.5)
            tf.textColor = .labelColor
            tf.lineBreakMode = .byTruncatingMiddle
            cell.addSubview(tf)

            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingOffset),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -6),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

                trailingStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                trailingStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }
    }

    private func cachedRowThumbnailIfReady(for entry: ClipboardEntry) -> NSImage? {
        rowThumbCache.object(forKey: entry.id.uuidString as NSString)
    }

    private func loadRowThumbnailAsync(for entry: ClipboardEntry, into imageView: NSImageView) {
        let targetID = entry.id.uuidString
        struct SendableThumbBox: @unchecked Sendable { let image: NSImage }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak imageView] in
            guard let thumb = ClipboardHistoryService.shared.loadThumbnail(for: entry, maxPixelSize: 128) else { return }
            let cost = Int(thumb.size.width * thumb.size.height * 4)
            let thumbBox = SendableThumbBox(image: thumb)
            DispatchQueue.main.async { [weak self, weak imageView] in
                self?.rowThumbCache.setObject(thumbBox.image, forKey: targetID as NSString, cost: max(1, cost))
                guard let imageView, imageView.identifier?.rawValue == targetID else { return }
                imageView.image = thumbBox.image
            }
        }
    }

    private static func nsColor(fromHex hex: String) -> NSColor? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        if cleaned.count == 3 {
            cleaned = cleaned.map { "\($0)\($0)" }.joined()
        }
        guard cleaned.count == 6 || cleaned.count == 8, let val = UInt64(cleaned, radix: 16) else { return nil }
        if cleaned.count == 6 {
            let r = CGFloat((val >> 16) & 0xFF) / 255.0
            let g = CGFloat((val >> 8) & 0xFF) / 255.0
            let b = CGFloat(val & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        } else {
            let r = CGFloat((val >> 24) & 0xFF) / 255.0
            let g = CGFloat((val >> 16) & 0xFF) / 255.0
            let b = CGFloat((val >> 8) & 0xFF) / 255.0
            let a = CGFloat(val & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }
}
