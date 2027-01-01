import AppKit
import PDFKit
import UniformTypeIdentifiers
import PrismCore

private final class PDFStudioWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              let controller = windowController as? PDFStudioWindowController else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard mods.contains(.command), !mods.contains(.control), !mods.contains(.option) else {
            return super.performKeyEquivalent(with: event)
        }
        let key = (event.charactersIgnoringModifiers ?? "").lowercased()

        if mods == .command {
            switch key {
            case "s":
                controller.saveDocument()
                return true
            case "z":
                controller.doUndo()
                return true
            case "f":
                controller.toggleSearchBar()
                return true
            case "=", "+":
                controller.zoomIn()
                return true
            case "-":
                controller.zoomOut()
                return true
            case "0":
                controller.zoomActual()
                return true
            case "p":
                controller.printDocument()
                return true
            default:
                break
            }
        } else if mods == [.command, .shift] {
            switch key {
            case "s":
                controller.saveDocumentAs()
                return true
            case "z":
                controller.doRedo()
                return true
            case "+", "=":
                controller.zoomIn()
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
public final class PDFStudioWindowController: NSWindowController,
                                              NSWindowDelegate,
                                              NSToolbarDelegate,
                                              NSSearchFieldDelegate,
                                              InteractivePDFViewDelegate,
                                              SidebarViewControllerDelegate,
                                              InspectorViewControllerDelegate {

    private static var openControllers: [PDFStudioWindowController] = []

    /// 原生进程内打开 PDF Studio 窗口（支持多窗口、重复打开自动聚焦已有窗口、前置 CloudGuard 保护、关窗自动释放）
    @discardableResult
    public static func open(url: URL?, relativeTo parentWindow: NSWindow? = nil) -> PDFStudioWindowController? {
        if let url {
            let stdURL = url.standardizedFileURL
            if CloudGuard.isDatalessOrSymlinkTargetDataless(stdURL) {
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = L("该 PDF 位于云端尚未下载到本地", "This PDF is stored in the cloud and not downloaded locally")
                alert.informativeText = L("为避免意外触发云盘自动下载，Prism 已跳过读取该占位文件。请先在云盘中下载后再打开。", "To prevent unexpected cloud downloads, Prism skipped this dataless placeholder. Please download it locally first.")
                alert.runModal()
                return nil
            }
            if let existing = openControllers.first(where: { $0.documentURL?.standardizedFileURL == stdURL }) {
                existing.showWindow(nil)
                existing.window?.makeKeyAndOrderFront(nil)
                return existing
            }
        }

        let controller = PDFStudioWindowController(fileURL: url)
        openControllers.append(controller)
        if let parent = parentWindow, let win = controller.window {
            let offset: CGFloat = CGFloat((openControllers.count - 1) % 6) * 24
            let origin = NSPoint(x: parent.frame.origin.x + 36 + offset, y: max(40, parent.frame.origin.y - 24 - offset))
            win.setFrameOrigin(origin)
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }

    // Core views
    private let splitView = NSSplitView()
    private let sidebarVC = SidebarViewController()
    private let inspectorVC = InspectorViewController()
    private let centerContainer = NSView()
    let pdfView = InteractivePDFView(frame: .zero)

    // Tool & Style Ribbons (always visible, zero-overflow on 14" MacBook Pro)
    private let toolBarStrip = NSVisualEffectView()
    private let toolButtonsStack = NSStackView()
    private var toolButtons: [EditorTool: NSButton] = [:]

    private let styleRibbon = NSVisualEffectView()
    private let styleStack = NSStackView()
    private let colorWell = NSColorWell()
    private let bgColorWell = NSColorWell()
    private let widthSlider = NSSlider(value: 3.0, minValue: 1.0, maxValue: 20.0, target: nil, action: nil)
    private let widthValLabel = NSTextField(labelWithString: "3pt")
    private let opacitySlider = NSSlider(value: 1.0, minValue: 0.2, maxValue: 1.0, target: nil, action: nil)
    private let opacityValLabel = NSTextField(labelWithString: "100%")
    private let fontFamilyPopup = NSPopUpButton()
    private let fontSizePopup = NSPopUpButton()
    private let boldToggleBtn = NSButton(title: "B", target: nil, action: nil)
    private let italicToggleBtn = NSButton(title: "I", target: nil, action: nil)
    private let fillCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let applyRedactBtn = NSButton(title: "", target: nil, action: nil)
    private let openSignPadBtn = NSButton(title: "", target: nil, action: nil)
    private let ribbonHintLabel = NSTextField(labelWithString: "")

    // Floating Search Bar
    private let searchCard = NSVisualEffectView()
    private let searchField = NSSearchField()
    private let searchCountLabel = NSTextField(labelWithString: "")
    private var searchMatches: [PDFSelection] = []
    private var currentMatchIndex: Int = -1

    // Floating Toast
    private let toastView = NSVisualEffectView()
    private let toastLabel = NSTextField(labelWithString: "")
    private var toastTimer: Timer?

    // Welcome Overlay
    private let welcomeOverlay = NSView()
    private let welcomeTitle = NSTextField(labelWithString: "")
    private let welcomeSub = NSTextField(labelWithString: "")
    private let welcomeOpenBtn = NSButton(title: "", target: nil, action: nil)
    private let welcomeBlankBtn = NSButton(title: "", target: nil, action: nil)
    private let welcomeImgBtn = NSButton(title: "", target: nil, action: nil)

    // Toolbar controls
    private let pageInputField = NSTextField()
    private let pageTotalLabel = NSTextField(labelWithString: "/ 0")
    private let zoomLabel = NSTextField(labelWithString: "100%")
    private let tintPopup = NSPopUpButton()

    // State
    private(set) var documentURL: URL?
    private(set) var isDirty: Bool = false {
        didSet { updateWindowTitle() }
    }
    private var isSidebarVisible = true
    private var isInspectorVisible = false
    private var signatureSheet: SignatureSheetController?

    // Toolbar item identifiers
    private enum TBID {
        static let sidebar = NSToolbarItem.Identifier("sidebar")
        static let pageNav = NSToolbarItem.Identifier("pageNav")
        static let zoom = NSToolbarItem.Identifier("zoom")
        static let undoRedo = NSToolbarItem.Identifier("undoRedo")
        static let search = NSToolbarItem.Identifier("search")
        static let tint = NSToolbarItem.Identifier("tint")
        static let save = NSToolbarItem.Identifier("save")
        static let inspector = NSToolbarItem.Identifier("inspector")
    }

    public init(fileURL: URL? = nil, initialDocument: PDFDocument? = nil) {
        let win = PDFStudioWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 920, height: 620)
        win.tabbingMode = .preferred
        win.toolbarStyle = .unified
        win.titlebarAppearsTransparent = false
        win.center()

        super.init(window: win)
        win.delegate = self

        setupToolbar(for: win)
        setupLayout()
        setupToolStrip()
        setupStyleRibbon()
        setupSearchCard()
        setupToast()
        setupWelcomeOverlay()

        pdfView.editorDelegate = self
        sidebarVC.delegate = self
        sidebarVC.pdfView = pdfView
        inspectorVC.delegate = self

        // Load saved signature if available
        if let firstSig = SignatureStore.shared.loadAll().first {
            pdfView.style.activeSignature = firstSig.image
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePageChanged),
            name: .PDFViewPageChanged,
            object: pdfView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScaleChanged),
            name: .PDFViewScaleChanged,
            object: pdfView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: .languageDidChange,
            object: nil
        )

        applyLocalization()
        selectTool(.select)

        if let url = fileURL {
            loadFile(url: url)
        } else if let doc = initialDocument {
            loadDocument(doc, url: nil)
        } else {
            updateWelcomeVisibility()
            updateWindowTitle()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    // MARK: - Window & Toolbar
    private func setupToolbar(for win: NSWindow) {
        let toolbar = NSToolbar(identifier: "PrismPDFStudioToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        win.toolbar = toolbar
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            TBID.sidebar, .space,
            TBID.pageNav, .space,
            TBID.zoom, .flexibleSpace,
            TBID.undoRedo, .space,
            TBID.search, TBID.tint, .space,
            TBID.save, TBID.inspector
        ]
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        let L = LocalizationManager.shared

        switch itemIdentifier {
        case TBID.sidebar:
            let btn = makeToolbarButton(symbol: "sidebar.leading", action: #selector(toggleSidebar))
            btn.toolTip = L.t("tb.sidebar")
            item.view = btn

        case TBID.pageNav:
            let prev = makeToolbarButton(symbol: "chevron.left", action: #selector(prevPage))
            let next = makeToolbarButton(symbol: "chevron.right", action: #selector(nextPage))
            pageInputField.stringValue = "0"
            pageInputField.alignment = .center
            pageInputField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            pageInputField.bezelStyle = .roundedBezel
            pageInputField.target = self
            pageInputField.action = #selector(jumpToEnteredPage)
            pageInputField.translatesAutoresizingMaskIntoConstraints = false
            pageInputField.widthAnchor.constraint(equalToConstant: 44).isActive = true

            pageTotalLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            pageTotalLabel.textColor = .secondaryLabelColor

            let group = NSStackView(views: [prev, pageInputField, pageTotalLabel, next])
            group.orientation = .horizontal
            group.alignment = .centerY
            group.spacing = 4
            item.view = group

        case TBID.zoom:
            let zOut = makeToolbarButton(symbol: "minus.magnifyingglass", action: #selector(zoomOut))
            let zFit = makeToolbarButton(symbol: "arrow.up.left.and.arrow.down.right", action: #selector(zoomFit))
            zFit.toolTip = L.t("tb.zoomFit")
            let zIn = makeToolbarButton(symbol: "plus.magnifyingglass", action: #selector(zoomIn))
            zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            zoomLabel.textColor = .secondaryLabelColor
            zoomLabel.alignment = .center
            zoomLabel.translatesAutoresizingMaskIntoConstraints = false
            zoomLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true

            let group = NSStackView(views: [zOut, zoomLabel, zIn, zFit])
            group.orientation = .horizontal
            group.alignment = .centerY
            group.spacing = 2
            item.view = group

        case TBID.undoRedo:
            let undo = makeToolbarButton(symbol: "arrow.uturn.backward", action: #selector(doUndo))
            undo.toolTip = L.t("tb.undo")
            let redo = makeToolbarButton(symbol: "arrow.uturn.forward", action: #selector(doRedo))
            redo.toolTip = L.t("tb.redo")
            let group = NSStackView(views: [undo, redo])
            group.orientation = .horizontal
            group.spacing = 2
            item.view = group

        case TBID.search:
            let btn = makeToolbarButton(symbol: "magnifyingglass", action: #selector(toggleSearchBar))
            btn.toolTip = L.t("tb.search")
            item.view = btn

        case TBID.tint:
            tintPopup.controlSize = .regular
            tintPopup.bezelStyle = .texturedRounded
            tintPopup.font = .systemFont(ofSize: 11.5)
            tintPopup.target = self
            tintPopup.action = #selector(tintChanged)
            item.view = tintPopup

        case TBID.save:
            let btn = makeToolbarButton(symbol: "square.and.arrow.down", action: #selector(saveDocument))
            btn.toolTip = L.t("tb.save")
            item.view = btn

        case TBID.inspector:
            let btn = makeToolbarButton(symbol: "sidebar.trailing", action: #selector(toggleInspector))
            btn.toolTip = L.t("tb.inspector")
            item.view = btn

        default:
            return nil
        }
        return item
    }

    private func makeToolbarButton(symbol: String, action: Selector) -> NSButton {
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage()
        let btn = NSButton(image: img, target: self, action: action)
        btn.bezelStyle = .texturedRounded
        btn.imagePosition = .imageOnly
        return btn
    }

    // MARK: - Main Layout
    private func setupLayout() {
        guard let content = window?.contentView else { return }

        toolBarStrip.material = .headerView
        toolBarStrip.blendingMode = .withinWindow
        toolBarStrip.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(toolBarStrip)

        let sep1 = NSBox()
        sep1.boxType = .separator
        sep1.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(sep1)

        styleRibbon.material = .titlebar
        styleRibbon.blendingMode = .withinWindow
        styleRibbon.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(styleRibbon)

        let sep2 = NSBox()
        sep2.boxType = .separator
        sep2.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(sep2)

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(splitView)

        sidebarVC.view.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.translatesAutoresizingMaskIntoConstraints = false
        inspectorVC.view.translatesAutoresizingMaskIntoConstraints = false

        pdfView.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(pdfView)
        NSLayoutConstraint.activate([
            pdfView.leadingAnchor.constraint(equalTo: centerContainer.leadingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: centerContainer.trailingAnchor),
            pdfView.topAnchor.constraint(equalTo: centerContainer.topAnchor),
            pdfView.bottomAnchor.constraint(equalTo: centerContainer.bottomAnchor)
        ])

        splitView.addArrangedSubview(sidebarVC.view)
        splitView.addArrangedSubview(centerContainer)
        splitView.addArrangedSubview(inspectorVC.view)

        sidebarVC.view.widthAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true
        sidebarVC.view.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
        inspectorVC.view.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        inspectorVC.view.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
        inspectorVC.view.isHidden = !isInspectorVisible

        NSLayoutConstraint.activate([
            toolBarStrip.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            toolBarStrip.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            toolBarStrip.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            toolBarStrip.heightAnchor.constraint(equalToConstant: 44),

            sep1.topAnchor.constraint(equalTo: toolBarStrip.bottomAnchor),
            sep1.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sep1.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            styleRibbon.topAnchor.constraint(equalTo: sep1.bottomAnchor),
            styleRibbon.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            styleRibbon.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            styleRibbon.heightAnchor.constraint(equalToConstant: 36),

            sep2.topAnchor.constraint(equalTo: styleRibbon.bottomAnchor),
            sep2.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sep2.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            splitView.topAnchor.constraint(equalTo: sep2.bottomAnchor),
            splitView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        DispatchQueue.main.async { [weak self] in
            self?.splitView.setPosition(220, ofDividerAt: 0)
        }
    }

    // MARK: - Studio Tool Strip (All 15 Tools Visually Accessible)
    private func setupToolStrip() {
        toolButtonsStack.orientation = .horizontal
        toolButtonsStack.alignment = .centerY
        toolButtonsStack.spacing = 4
        toolButtonsStack.translatesAutoresizingMaskIntoConstraints = false
        toolBarStrip.addSubview(toolButtonsStack)

        NSLayoutConstraint.activate([
            toolButtonsStack.centerXAnchor.constraint(equalTo: toolBarStrip.centerXAnchor),
            toolButtonsStack.centerYAnchor.constraint(equalTo: toolBarStrip.centerYAnchor)
        ])

        let groups: [[EditorTool]] = [
            [.select],
            [.highlight, .underline, .strikeout],
            [.pen, .marker],
            [.rect, .ellipse, .arrow, .line],
            [.text, .editText, .note, .signature],
            [.redact, .eraser]
        ]

        for (gIdx, group) in groups.enumerated() {
            if gIdx > 0 {
                let div = NSBox()
                div.boxType = .separator
                div.translatesAutoresizingMaskIntoConstraints = false
                div.heightAnchor.constraint(equalToConstant: 20).isActive = true
                toolButtonsStack.addArrangedSubview(div)
            }
            for tool in group {
                let btn = NSButton(title: "", target: self, action: #selector(toolButtonClicked(_:)))
                btn.bezelStyle = .recessed
                btn.setButtonType(.pushOnPushOff)
                btn.image = NSImage(systemSymbolName: tool.symbolName, accessibilityDescription: nil)
                btn.imagePosition = .imageLeading
                btn.font = .systemFont(ofSize: 11.5, weight: .medium)
                btn.controlSize = .regular
                btn.identifier = NSUserInterfaceItemIdentifier(tool.rawValue)
                toolButtons[tool] = btn
                toolButtonsStack.addArrangedSubview(btn)
            }
        }
    }

    // MARK: - Contextual Style Ribbon
    private func setupStyleRibbon() {
        styleStack.orientation = .horizontal
        styleStack.alignment = .centerY
        styleStack.spacing = 10
        styleStack.translatesAutoresizingMaskIntoConstraints = false
        styleRibbon.addSubview(styleStack)

        NSLayoutConstraint.activate([
            styleStack.centerXAnchor.constraint(equalTo: styleRibbon.centerXAnchor),
            styleStack.centerYAnchor.constraint(equalTo: styleRibbon.centerYAnchor)
        ])

        // Color swatches + ColorWell
        colorWell.color = pdfView.style.color
        colorWell.target = self
        colorWell.action = #selector(customColorChanged)
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            colorWell.widthAnchor.constraint(equalToConstant: 28),
            colorWell.heightAnchor.constraint(equalToConstant: 20)
        ])

        widthSlider.target = self
        widthSlider.action = #selector(widthSliderChanged)
        widthSlider.controlSize = .small
        widthSlider.translatesAutoresizingMaskIntoConstraints = false
        widthSlider.widthAnchor.constraint(equalToConstant: 88).isActive = true
        widthValLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        widthValLabel.textColor = .secondaryLabelColor

        opacitySlider.target = self
        opacitySlider.action = #selector(opacitySliderChanged)
        opacitySlider.controlSize = .small
        opacitySlider.translatesAutoresizingMaskIntoConstraints = false
        opacitySlider.widthAnchor.constraint(equalToConstant: 78).isActive = true
        opacityValLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        opacityValLabel.textColor = .secondaryLabelColor

        fontFamilyPopup.controlSize = .small
        fontFamilyPopup.font = .systemFont(ofSize: 11)
        fontFamilyPopup.addItems(withTitles: [
            "PingFang SC", "Songti SC", "Heiti SC", "Kaiti SC",
            "Helvetica Neue", "Arial", "Times New Roman", "Georgia", "Menlo"
        ])
        fontFamilyPopup.selectItem(withTitle: pdfView.style.fontFamily)
        fontFamilyPopup.target = self
        fontFamilyPopup.action = #selector(fontFamilyChanged)
        fontFamilyPopup.translatesAutoresizingMaskIntoConstraints = false
        fontFamilyPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 132).isActive = true

        fontSizePopup.controlSize = .small
        fontSizePopup.addItems(withTitles: ["8", "9", "10", "11", "12", "14", "15", "16", "18", "20", "22", "24", "28", "32", "36", "48", "64"])
        fontSizePopup.selectItem(withTitle: "15")
        fontSizePopup.target = self
        fontSizePopup.action = #selector(fontSizeChanged)

        boldToggleBtn.bezelStyle = .recessed
        boldToggleBtn.setButtonType(.pushOnPushOff)
        boldToggleBtn.controlSize = .small
        boldToggleBtn.font = .boldSystemFont(ofSize: 11.5)
        boldToggleBtn.target = self
        boldToggleBtn.action = #selector(boldToggled)

        italicToggleBtn.bezelStyle = .recessed
        italicToggleBtn.setButtonType(.pushOnPushOff)
        italicToggleBtn.controlSize = .small
        italicToggleBtn.font = NSFontManager.shared.convert(.systemFont(ofSize: 11.5), toHaveTrait: .italicFontMask)
        italicToggleBtn.target = self
        italicToggleBtn.action = #selector(italicToggled)

        bgColorWell.color = pdfView.style.editBackgroundColor
        bgColorWell.target = self
        bgColorWell.action = #selector(bgColorChanged)
        bgColorWell.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bgColorWell.widthAnchor.constraint(equalToConstant: 28),
            bgColorWell.heightAnchor.constraint(equalToConstant: 20)
        ])

        fillCheckbox.controlSize = .small
        fillCheckbox.font = .systemFont(ofSize: 11.5)
        fillCheckbox.target = self
        fillCheckbox.action = #selector(fillToggled)

        applyRedactBtn.bezelStyle = .rounded
        applyRedactBtn.controlSize = .small
        applyRedactBtn.contentTintColor = .systemRed
        applyRedactBtn.target = self
        applyRedactBtn.action = #selector(applyRedactionsPermanently)

        openSignPadBtn.bezelStyle = .rounded
        openSignPadBtn.controlSize = .small
        openSignPadBtn.target = self
        openSignPadBtn.action = #selector(openSignatureStudio)

        ribbonHintLabel.font = .systemFont(ofSize: 11.5)
        ribbonHintLabel.textColor = .secondaryLabelColor
    }

    private func rebuildStyleRibbon() {
        let L = LocalizationManager.shared
        let tool = pdfView.currentTool

        styleStack.arrangedSubviews.forEach {
            styleStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        if tool.showsColorPicker {
            let colorLbl = NSTextField(labelWithString: L.t("ribbon.color"))
            colorLbl.font = .systemFont(ofSize: 11)
            colorLbl.textColor = .secondaryLabelColor
            styleStack.addArrangedSubview(colorLbl)

            let swatchRow = NSStackView()
            swatchRow.orientation = .horizontal
            swatchRow.spacing = 5
            for (idx, swatch) in ToolStyleState.swatches.enumerated() {
                let dot = NSButton(title: "", target: self, action: #selector(swatchClicked(_:)))
                dot.tag = idx
                dot.isBordered = false
                dot.wantsLayer = true
                dot.layer?.backgroundColor = swatch.cgColor
                dot.layer?.cornerRadius = 8
                let isSelected = colorsAreClose(swatch, pdfView.style.color)
                dot.layer?.borderWidth = isSelected ? 2.2 : 1.0
                dot.layer?.borderColor = isSelected ? NSColor.controlAccentColor.cgColor : NSColor.separatorColor.cgColor
                dot.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    dot.widthAnchor.constraint(equalToConstant: 16),
                    dot.heightAnchor.constraint(equalToConstant: 16)
                ])
                swatchRow.addArrangedSubview(dot)
            }
            styleStack.addArrangedSubview(swatchRow)
            colorWell.color = pdfView.style.color
            styleStack.addArrangedSubview(colorWell)
        }

        if tool.showsStrokeWidth {
            let lbl = NSTextField(labelWithString: L.t("ribbon.width"))
            lbl.font = .systemFont(ofSize: 11)
            lbl.textColor = .secondaryLabelColor
            widthSlider.doubleValue = Double(pdfView.style.strokeWidth)
            widthValLabel.stringValue = "\(Int(pdfView.style.strokeWidth))pt"
            styleStack.addArrangedSubview(lbl)
            styleStack.addArrangedSubview(widthSlider)
            styleStack.addArrangedSubview(widthValLabel)
        }

        if tool.showsOpacity {
            let lbl = NSTextField(labelWithString: L.t("ribbon.opacity"))
            lbl.font = .systemFont(ofSize: 11)
            lbl.textColor = .secondaryLabelColor
            opacitySlider.doubleValue = Double(pdfView.style.opacity)
            opacityValLabel.stringValue = "\(Int(pdfView.style.opacity * 100))%"
            styleStack.addArrangedSubview(lbl)
            styleStack.addArrangedSubview(opacitySlider)
            styleStack.addArrangedSubview(opacityValLabel)
        }

        if tool.showsEditTextControls {
            let fontLbl = NSTextField(labelWithString: L.t("ribbon.font"))
            fontLbl.font = .systemFont(ofSize: 11)
            fontLbl.textColor = .secondaryLabelColor
            if fontFamilyPopup.item(withTitle: pdfView.style.fontFamily) == nil {
                fontFamilyPopup.addItem(withTitle: pdfView.style.fontFamily)
            }
            fontFamilyPopup.selectItem(withTitle: pdfView.style.fontFamily)
            styleStack.addArrangedSubview(fontLbl)
            styleStack.addArrangedSubview(fontFamilyPopup)
        }

        if tool.showsFontSize {
            let lbl = NSTextField(labelWithString: L.t("ribbon.fontSize"))
            lbl.font = .systemFont(ofSize: 11)
            lbl.textColor = .secondaryLabelColor
            let sizeTitle = pdfView.style.fontSize.truncatingRemainder(dividingBy: 1) == 0
                ? "\(Int(pdfView.style.fontSize))"
                : String(format: "%.1f", pdfView.style.fontSize)
            if fontSizePopup.item(withTitle: sizeTitle) == nil {
                fontSizePopup.addItem(withTitle: sizeTitle)
            }
            fontSizePopup.selectItem(withTitle: sizeTitle)
            styleStack.addArrangedSubview(lbl)
            styleStack.addArrangedSubview(fontSizePopup)
        }

        if tool.showsEditTextControls {
            boldToggleBtn.state = pdfView.style.isBold ? .on : .off
            boldToggleBtn.toolTip = L.t("ribbon.bold")
            italicToggleBtn.state = pdfView.style.isItalic ? .on : .off
            italicToggleBtn.toolTip = L.t("ribbon.italic")
            styleStack.addArrangedSubview(boldToggleBtn)
            styleStack.addArrangedSubview(italicToggleBtn)

            let bgLbl = NSTextField(labelWithString: L.t("ribbon.bgFill"))
            bgLbl.font = .systemFont(ofSize: 11)
            bgLbl.textColor = .secondaryLabelColor
            bgColorWell.color = pdfView.style.editBackgroundColor
            styleStack.addArrangedSubview(bgLbl)
            styleStack.addArrangedSubview(bgColorWell)
        }

        if tool.showsFillToggle {
            fillCheckbox.title = L.t("ribbon.fill")
            fillCheckbox.state = pdfView.style.shapeFilled ? .on : .off
            styleStack.addArrangedSubview(fillCheckbox)
        }

        if tool == .redact {
            applyRedactBtn.title = L.t("ribbon.applyRedact")
            styleStack.addArrangedSubview(applyRedactBtn)
        }

        if tool == .signature {
            ribbonHintLabel.stringValue = L.t("ribbon.hint.signature")
            openSignPadBtn.title = L.t("ribbon.openSignPad")
            styleStack.addArrangedSubview(ribbonHintLabel)
            styleStack.addArrangedSubview(openSignPadBtn)
        }

        if tool == .select {
            ribbonHintLabel.stringValue = L.t("ribbon.hint.select")
            styleStack.addArrangedSubview(ribbonHintLabel)
        } else if tool == .eraser {
            ribbonHintLabel.stringValue = L.t("ribbon.hint.eraser")
            styleStack.addArrangedSubview(ribbonHintLabel)
        } else if tool == .highlight || tool == .underline || tool == .strikeout {
            ribbonHintLabel.stringValue = L.t("ribbon.hint.highlight")
            styleStack.addArrangedSubview(ribbonHintLabel)
        }
    }

    private func colorsAreClose(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let ca = a.usingColorSpace(.deviceRGB), let cb = b.usingColorSpace(.deviceRGB) else { return false }
        return abs(ca.redComponent - cb.redComponent) < 0.04 &&
               abs(ca.greenComponent - cb.greenComponent) < 0.04 &&
               abs(ca.blueComponent - cb.blueComponent) < 0.04
    }

    // MARK: - Floating Search Bar
    private func setupSearchCard() {
        searchCard.material = .hudWindow
        searchCard.blendingMode = .withinWindow
        searchCard.wantsLayer = true
        searchCard.layer?.cornerRadius = 10
        searchCard.layer?.borderWidth = 0.8
        searchCard.layer?.borderColor = NSColor.separatorColor.cgColor
        searchCard.isHidden = true
        searchCard.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(searchCard)

        searchField.delegate = self
        searchField.sendsSearchStringImmediately = false
        searchField.target = self
        searchField.action = #selector(performSearch)
        searchField.translatesAutoresizingMaskIntoConstraints = false

        searchCountLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        searchCountLabel.textColor = .secondaryLabelColor

        let prevBtn = NSButton(image: NSImage(systemSymbolName: "chevron.up", accessibilityDescription: nil)!, target: self, action: #selector(searchPrev))
        prevBtn.isBordered = false
        let nextBtn = NSButton(image: NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)!, target: self, action: #selector(searchNext))
        nextBtn.isBordered = false
        let closeBtn = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)!, target: self, action: #selector(closeSearchBar))
        closeBtn.isBordered = false

        let row = NSStackView(views: [searchField, searchCountLabel, prevBtn, nextBtn, closeBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        searchCard.addSubview(row)

        NSLayoutConstraint.activate([
            searchCard.topAnchor.constraint(equalTo: centerContainer.topAnchor, constant: 12),
            searchCard.trailingAnchor.constraint(equalTo: centerContainer.trailingAnchor, constant: -16),
            searchField.widthAnchor.constraint(equalToConstant: 210),

            row.leadingAnchor.constraint(equalTo: searchCard.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: searchCard.trailingAnchor),
            row.topAnchor.constraint(equalTo: searchCard.topAnchor),
            row.bottomAnchor.constraint(equalTo: searchCard.bottomAnchor)
        ])
    }

    // MARK: - Toast Notification Pill
    private func setupToast() {
        toastView.material = .hudWindow
        toastView.blendingMode = .withinWindow
        toastView.wantsLayer = true
        toastView.layer?.cornerRadius = 16
        toastView.layer?.borderWidth = 0.8
        toastView.layer?.borderColor = NSColor.separatorColor.cgColor
        toastView.alphaValue = 0
        toastView.isHidden = true
        toastView.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(toastView)

        toastLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        toastLabel.textColor = .labelColor
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastView.addSubview(toastLabel)

        NSLayoutConstraint.activate([
            toastView.centerXAnchor.constraint(equalTo: centerContainer.centerXAnchor),
            toastView.bottomAnchor.constraint(equalTo: centerContainer.bottomAnchor, constant: -22),
            toastLabel.leadingAnchor.constraint(equalTo: toastView.leadingAnchor, constant: 16),
            toastLabel.trailingAnchor.constraint(equalTo: toastView.trailingAnchor, constant: -16),
            toastLabel.topAnchor.constraint(equalTo: toastView.topAnchor, constant: 8),
            toastLabel.bottomAnchor.constraint(equalTo: toastView.bottomAnchor, constant: -8)
        ])
    }

    func showToast(_ message: String) {
        toastTimer?.invalidate()
        toastLabel.stringValue = message
        toastView.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            toastView.animator().alphaValue = 1.0
        }
        toastTimer = Timer.scheduledTimer(withTimeInterval: 2.3, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.25
                    self.toastView.animator().alphaValue = 0.0
                }, completionHandler: {
                    Task { @MainActor in
                        self.toastView.isHidden = true
                    }
                })
            }
        }
    }

    // MARK: - Welcome Overlay
    private func setupWelcomeOverlay() {
        welcomeOverlay.wantsLayer = true
        welcomeOverlay.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        welcomeOverlay.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(welcomeOverlay)

        let icon = NSImageView(image: NSImage(systemSymbolName: "doc.richtext.fill", accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 52, weight: .light)
        icon.contentTintColor = .controlAccentColor

        welcomeTitle.font = .systemFont(ofSize: 24, weight: .bold)
        welcomeSub.font = .systemFont(ofSize: 13.5)
        welcomeSub.textColor = .secondaryLabelColor
        welcomeSub.alignment = .center

        welcomeOpenBtn.bezelStyle = .rounded
        welcomeOpenBtn.controlSize = .large
        welcomeOpenBtn.contentTintColor = .controlAccentColor
        welcomeOpenBtn.target = self
        welcomeOpenBtn.action = #selector(openFileDialog)

        welcomeBlankBtn.bezelStyle = .rounded
        welcomeBlankBtn.controlSize = .large
        welcomeBlankBtn.target = self
        welcomeBlankBtn.action = #selector(createBlankDocument)

        welcomeImgBtn.bezelStyle = .rounded
        welcomeImgBtn.controlSize = .large
        welcomeImgBtn.target = self
        welcomeImgBtn.action = #selector(createFromImages)

        let btnRow = NSStackView(views: [welcomeOpenBtn, welcomeBlankBtn, welcomeImgBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 12

        let card = NSStackView(views: [icon, welcomeTitle, welcomeSub, btnRow])
        card.orientation = .vertical
        card.alignment = .centerX
        card.spacing = 14
        card.translatesAutoresizingMaskIntoConstraints = false
        welcomeOverlay.addSubview(card)

        NSLayoutConstraint.activate([
            welcomeOverlay.leadingAnchor.constraint(equalTo: centerContainer.leadingAnchor),
            welcomeOverlay.trailingAnchor.constraint(equalTo: centerContainer.trailingAnchor),
            welcomeOverlay.topAnchor.constraint(equalTo: centerContainer.topAnchor),
            welcomeOverlay.bottomAnchor.constraint(equalTo: centerContainer.bottomAnchor),

            card.centerXAnchor.constraint(equalTo: welcomeOverlay.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: welcomeOverlay.centerYAnchor)
        ])
    }

    private func updateWelcomeVisibility() {
        welcomeOverlay.isHidden = (pdfView.document != nil)
    }

    // MARK: - Localization
    @objc private func handleLanguageChanged() {
        applyLocalization()
    }

    func applyLocalization() {
        let L = LocalizationManager.shared

        for (tool, btn) in toolButtons {
            btn.title = L.t(tool.titleKey)
            btn.toolTip = L.t(tool.tipKey)
        }

        // Tint popup
        let savedTint = tintPopup.indexOfSelectedItem >= 0 ? tintPopup.indexOfSelectedItem : 0
        tintPopup.removeAllItems()
        tintPopup.addItems(withTitles: [
            L.t("menu.themeLight"),
            L.t("menu.themeSepia"),
            L.t("menu.themeDark")
        ])
        tintPopup.selectItem(at: min(savedTint, 2))


        searchField.placeholderString = L.t("search.placeholder")
        welcomeTitle.stringValue = L.t("dlg.welcome.title")
        welcomeSub.stringValue = L.t("dlg.welcome.sub")
        welcomeOpenBtn.title = L.t("dlg.welcome.open")
        welcomeBlankBtn.title = L.t("dlg.welcome.blank")
        welcomeImgBtn.title = L.t("dlg.welcome.fromImages")

        rebuildStyleRibbon()
        updateWindowTitle()
    }

    private func updateWindowTitle() {
        let L = LocalizationManager.shared
        let name = documentURL?.lastPathComponent ?? L.t("app.untitled")
        let suffix = isDirty ? " — \(L.t("app.modified"))" : ""
        window?.title = "\(name)\(suffix)"
        window?.isDocumentEdited = isDirty
    }

    // MARK: - Document Loading & Saving
    public func loadFile(url: URL) {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else {
            showToast(L("已跳过未下载的云端占位文件", "Skipped cloud dataless placeholder"))
            return
        }
        if let doc = PDFDocument(url: url) {
            loadDocument(doc, url: url)
        } else if let img = NSImage(contentsOf: url), let page = PDFHelpers.makePage(from: img) {
            let doc = PDFDocument()
            doc.insert(page, at: 0)
            loadDocument(doc, url: nil)
            isDirty = true
        }
    }

    func loadDocument(_ doc: PDFDocument, url: URL?) {
        self.documentURL = url
        self.isDirty = false
        pdfView.document = doc
        pdfView.autoScales = true
        sidebarVC.setDocument(doc)
        inspectorVC.refreshDocumentInfo()
        updatePageIndicator()
        updateScaleIndicator()
        updateWelcomeVisibility()
        updateWindowTitle()
    }

    @objc func openFileDialog() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            loadFile(url: url)
        }
    }

    @objc func createBlankDocument() {
        guard let page = PDFHelpers.makeBlankPage() else { return }
        let doc = PDFDocument()
        doc.insert(page, at: 0)
        loadDocument(doc, url: nil)
        isDirty = true
    }

    @objc func createFromImages() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .heic]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let doc = PDFDocument()
        for url in panel.urls {
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { continue }
            if let img = NSImage(contentsOf: url), let page = PDFHelpers.makePage(from: img) {
                doc.insert(page, at: doc.pageCount)
            }
        }
        guard doc.pageCount > 0 else { return }
        loadDocument(doc, url: nil)
        isDirty = true
    }

    @objc func saveDocument() {
        pdfView.commitInlineTextEdit()
        guard pdfView.document != nil else { return }
        guard let url = documentURL else {
            _ = saveDocumentAs(suggestCopyName: false)
            return
        }

        let L = LocalizationManager.shared
        let alert = NSAlert()
        alert.messageText = L.t("dlg.saveChoice.title")
        alert.informativeText = L.tf("dlg.saveChoice.msg", url.lastPathComponent)
        alert.addButton(withTitle: L.t("dlg.saveAsNew"))
        alert.addButton(withTitle: L.t("dlg.saveOverwrite"))
        let cancelBtn = alert.addButton(withTitle: L.t("dlg.cancel"))
        cancelBtn.keyEquivalent = "\u{1b}"

        let res = alert.runModal()
        if res == .alertFirstButtonReturn {
            _ = saveDocumentAs(suggestCopyName: true)
        } else if res == .alertSecondButtonReturn {
            _ = saveDocumentDirectly()
        }
    }

    @discardableResult
    func saveDocumentDirectly() -> Bool {
        pdfView.commitInlineTextEdit()
        guard let doc = pdfView.document else { return false }
        guard let url = documentURL else {
            return saveDocumentAs(suggestCopyName: false)
        }
        if doc.write(to: url) {
            isDirty = false
            inspectorVC.refreshDocumentInfo()
            showToast(LocalizationManager.shared.t("dlg.toast.saved"))
            return true
        }
        return saveDocumentAs(suggestCopyName: true)
    }

    @objc func saveDocumentAs() {
        _ = saveDocumentAs(suggestCopyName: false)
    }

    @discardableResult
    func saveDocumentAs(suggestCopyName: Bool = false) -> Bool {
        pdfView.commitInlineTextEdit()
        guard let doc = pdfView.document else { return false }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        if let dir = documentURL?.deletingLastPathComponent() {
            panel.directoryURL = dir
        }
        if suggestCopyName, let origURL = documentURL {
            let stem = origURL.deletingPathExtension().lastPathComponent
            panel.nameFieldStringValue = "\(stem)_edited.pdf"
        } else {
            panel.nameFieldStringValue = documentURL?.lastPathComponent ?? LocalizationManager.shared.t("app.untitled")
        }
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        if doc.write(to: url) {
            documentURL = url
            isDirty = false
            inspectorVC.refreshDocumentInfo()
            sidebarVC.reloadBookmarks()
            showToast(LocalizationManager.shared.t("dlg.toast.saved"))
            return true
        }
        return false
    }

    @objc func printDocument() {
        guard pdfView.document != nil else { return }
        let info = NSPrintInfo.shared
        pdfView.print(with: info, autoRotate: true)
    }

    @objc func exportPlainText() {
        guard let doc = pdfView.document else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let base = documentURL?.deletingPathExtension().lastPathComponent ?? "Document"
        panel.nameFieldStringValue = "\(base).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = doc.string ?? ""
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            showToast(LocalizationManager.shared.tf("dlg.toast.exported", url.lastPathComponent))
        } catch {
            showToast(LocalizationManager.shared.tf("dlg.error", error.localizedDescription))
        }
    }

    // MARK: - Tool Selection & Style Controls
    func selectTool(_ tool: EditorTool) {
        if tool == .highlight || tool == .underline || tool == .strikeout {
            // If text is already selected in Select mode, apply immediately!
            pdfView.style.applyDefaults(for: tool)
            if pdfView.applyMarkupToCurrentSelection(tool: tool) {
                sidebarVC.reloadAnnotations()
                return
            }
        }

        pdfView.currentTool = tool
        pdfView.style.applyDefaults(for: tool)

        for (t, btn) in toolButtons {
            btn.state = (t == tool) ? .on : .off
            btn.contentTintColor = (t == tool) ? .controlAccentColor : nil
        }

        rebuildStyleRibbon()

        if tool == .signature && pdfView.style.activeSignature == nil {
            openSignatureStudio()
        }
    }

    @objc private func toolButtonClicked(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let tool = EditorTool(rawValue: raw) else { return }
        selectTool(tool)
    }

    @objc private func swatchClicked(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < ToolStyleState.swatches.count else { return }
        pdfView.style.color = ToolStyleState.swatches[sender.tag]
        pdfView.applyCurrentStyleToInlineEditor()
        rebuildStyleRibbon()
    }

    @objc private func customColorChanged() {
        pdfView.style.color = colorWell.color
        pdfView.applyCurrentStyleToInlineEditor()
        rebuildStyleRibbon()
    }

    @objc private func bgColorChanged() {
        pdfView.style.editBackgroundColor = bgColorWell.color
        pdfView.applyCurrentStyleToInlineEditor()
    }

    @objc private func fontFamilyChanged() {
        if let title = fontFamilyPopup.selectedItem?.title {
            pdfView.style.exactFontName = nil
            pdfView.style.fontFamily = title
            pdfView.applyCurrentStyleToInlineEditor()
        }
    }

    @objc private func boldToggled() {
        pdfView.style.exactFontName = nil
        pdfView.style.isBold = (boldToggleBtn.state == .on)
        pdfView.applyCurrentStyleToInlineEditor()
    }

    @objc private func italicToggled() {
        pdfView.style.exactFontName = nil
        pdfView.style.isItalic = (italicToggleBtn.state == .on)
        pdfView.applyCurrentStyleToInlineEditor()
    }

    @objc private func widthSliderChanged() {
        pdfView.style.strokeWidth = CGFloat(widthSlider.doubleValue)
        widthValLabel.stringValue = "\(Int(pdfView.style.strokeWidth))pt"
    }

    @objc private func opacitySliderChanged() {
        pdfView.style.opacity = CGFloat(opacitySlider.doubleValue)
        opacityValLabel.stringValue = "\(Int(pdfView.style.opacity * 100))%"
    }

    @objc private func fontSizeChanged() {
        if let title = fontSizePopup.selectedItem?.title, let val = Double(title) {
            pdfView.style.fontSize = CGFloat(val)
            pdfView.applyCurrentStyleToInlineEditor()
        }
    }

    @objc private func fillToggled() {
        pdfView.style.shapeFilled = (fillCheckbox.state == .on)
    }

    @objc private func openSignatureStudio() {
        let sheet = SignatureSheetController { [weak self] img in
            guard let self = self else { return }
            self.pdfView.style.activeSignature = img
            self.selectTool(.signature)
        }
        self.signatureSheet = sheet
        if let win = window, let sheetWin = sheet.window {
            win.beginSheet(sheetWin) { [weak self] _ in
                self?.signatureSheet = nil
            }
        }
    }

    @objc private func applyRedactionsPermanently() {
        guard let doc = pdfView.document else { return }
        let L = LocalizationManager.shared
        let alert = NSAlert()
        alert.messageText = L.t("dlg.redact.confirmTitle")
        alert.informativeText = L.t("dlg.redact.confirmMsg")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L.t("dlg.redact.apply"))
        alert.addButton(withTitle: L.t("dlg.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var modifiedAny = false
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let hasRedact = page.annotations.contains { $0.contents == "PRISM_REDACT" }
            if hasRedact, let scrubbed = PDFHelpers.rasterizeSinglePage(page, scale: 2.2) {
                doc.removePage(at: i)
                doc.insert(scrubbed, at: i)
                modifiedAny = true
            }
        }
        if modifiedAny {
            isDirty = true
            sidebarVC.reloadAll()
            pdfView.needsDisplay = true
            showToast(L.t("dlg.toast.redacted"))
        }
    }

    // MARK: - Navigation, Zoom, View Modes
    @objc func toggleSidebar() {
        isSidebarVisible.toggle()
        sidebarVC.view.isHidden = !isSidebarVisible
    }

    @objc func toggleInspector() {
        isInspectorVisible.toggle()
        inspectorVC.view.isHidden = !isInspectorVisible
        if isInspectorVisible { inspectorVC.refreshDocumentInfo() }
    }

    @objc func prevPage() { pdfView.goToPreviousPage(nil) }
    @objc func nextPage() { pdfView.goToNextPage(nil) }

    @objc private func jumpToEnteredPage() {
        guard let doc = pdfView.document,
              let num = Int(pageInputField.stringValue.trimmingCharacters(in: .whitespaces)),
              num >= 1, num <= doc.pageCount,
              let page = doc.page(at: num - 1) else {
            updatePageIndicator()
            return
        }
        pdfView.go(to: page)
    }

    @objc func zoomIn() {
        pdfView.autoScales = false
        pdfView.scaleFactor = min(6.0, pdfView.scaleFactor * 1.18)
        updateScaleIndicator()
    }

    @objc func zoomOut() {
        pdfView.autoScales = false
        pdfView.scaleFactor = max(0.2, pdfView.scaleFactor / 1.18)
        updateScaleIndicator()
    }

    @objc func zoomFit() {
        pdfView.autoScales = true
        updateScaleIndicator()
    }

    @objc func zoomActual() {
        pdfView.autoScales = false
        pdfView.scaleFactor = 1.0
        updateScaleIndicator()
    }

    @objc func setDisplayModeContinuous() { pdfView.displayMode = .singlePageContinuous }
    @objc func setDisplayModeSingle() { pdfView.displayMode = .singlePage }
    @objc func setDisplayModeTwoUp() { pdfView.displayMode = .twoUpContinuous }

    @objc func doUndo() {
        if let tv = window?.firstResponder as? NSTextView {
            tv.undoManager?.undo()
            return
        }
        pdfView.undoManager?.undo()
        sidebarVC.reloadAnnotations()
    }

    @objc func doRedo() {
        if let tv = window?.firstResponder as? NSTextView {
            tv.undoManager?.redo()
            return
        }
        pdfView.undoManager?.redo()
        sidebarVC.reloadAnnotations()
    }
    @objc func deleteSelectedAnnotation() { pdfView.deleteSelectedAnnotation(); sidebarVC.reloadAnnotations() }

    @objc private func tintChanged() {
        if let tint = ReadingTint(rawValue: tintPopup.indexOfSelectedItem) {
            pdfView.readingTint = tint
        }
    }


    @objc private func handlePageChanged() {
        updatePageIndicator()
        sidebarVC.updateBookmarkButtonTitle()
    }

    @objc private func handleScaleChanged() {
        pdfView.commitInlineTextEdit()
        updateScaleIndicator()
    }

    private func updatePageIndicator() {
        guard let doc = pdfView.document, doc.pageCount > 0 else {
            pageInputField.stringValue = "0"
            pageTotalLabel.stringValue = "/ 0"
            return
        }
        let cur = currentPageIndex() + 1
        pageInputField.stringValue = "\(cur)"
        pageTotalLabel.stringValue = "/ \(doc.pageCount)"
    }

    private func updateScaleIndicator() {
        let pct = Int(round(pdfView.scaleFactor * 100))
        zoomLabel.stringValue = "\(pct)%"
    }

    func currentPageIndex() -> Int {
        guard let doc = pdfView.document, let cur = pdfView.currentPage else { return 0 }
        let idx = doc.index(for: cur)
        return idx == NSNotFound ? 0 : idx
    }

    // MARK: - Search
    @objc func toggleSearchBar() {
        if searchCard.isHidden {
            searchCard.isHidden = false
            window?.makeFirstResponder(searchField)
        } else {
            closeSearchBar()
        }
    }

    @objc private func closeSearchBar() {
        searchCard.isHidden = true
        searchMatches.removeAll()
        currentMatchIndex = -1
        pdfView.highlightedSelections = nil
        window?.makeFirstResponder(pdfView)
    }

    @objc private func performSearch() {
        guard let doc = pdfView.document else { return }
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            searchMatches.removeAll()
            pdfView.highlightedSelections = nil
            searchCountLabel.stringValue = ""
            return
        }
        searchMatches = doc.findString(query, withOptions: [.caseInsensitive])
        pdfView.highlightedSelections = searchMatches
        if searchMatches.isEmpty {
            currentMatchIndex = -1
            searchCountLabel.stringValue = LocalizationManager.shared.t("search.noMatch")
        } else {
            currentMatchIndex = 0
            jumpToCurrentMatch()
        }
    }

    @objc private func searchNext() {
        guard !searchMatches.isEmpty else { performSearch(); return }
        currentMatchIndex = (currentMatchIndex + 1) % searchMatches.count
        jumpToCurrentMatch()
    }

    @objc private func searchPrev() {
        guard !searchMatches.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex - 1 + searchMatches.count) % searchMatches.count
        jumpToCurrentMatch()
    }

    private func jumpToCurrentMatch() {
        guard currentMatchIndex >= 0, currentMatchIndex < searchMatches.count else { return }
        let sel = searchMatches[currentMatchIndex]
        pdfView.setCurrentSelection(sel, animate: true)
        pdfView.go(to: sel)
        searchCountLabel.stringValue = LocalizationManager.shared.tf("search.counter", currentMatchIndex + 1, searchMatches.count)
    }

    // MARK: - InteractivePDFViewDelegate
    func pdfViewDidModifyDocument(_ pdfView: InteractivePDFView) {
        isDirty = true
        sidebarVC.reloadAnnotations()
    }

    func pdfViewDidChangeSelection(_ pdfView: InteractivePDFView, annotation: PDFAnnotation?) {}

    func pdfViewNeedsSignaturePad(_ pdfView: InteractivePDFView) {
        openSignatureStudio()
    }

    func pdfViewDidSwitchTool(_ pdfView: InteractivePDFView, to tool: EditorTool) {
        selectTool(tool)
    }

    func pdfViewDidSampleTextStyle(_ pdfView: InteractivePDFView, style: MatchedTextStyle) {
        rebuildStyleRibbon()
        let sizeStr = style.fontSize.truncatingRemainder(dividingBy: 1) == 0
            ? "\(Int(style.fontSize))"
            : String(format: "%.1f", style.fontSize)
        showToast(LocalizationManager.shared.tf("toast.styleMatched", style.fontFamily, sizeStr))
    }

    func pdfViewShowToast(_ pdfView: InteractivePDFView, message: String) {
        showToast(message)
    }

    func pdfViewRequestTextInput(title: String, initialText: String, completion: @escaping (String?) -> Void) {
        let L = LocalizationManager.shared
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: L.t("dlg.ok"))
        alert.addButton(withTitle: L.t("dlg.cancel"))

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 340, height: 110))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let tv = NSTextView(frame: scroll.bounds)
        tv.font = .systemFont(ofSize: 13)
        tv.string = initialText
        tv.isEditable = true
        scroll.documentView = tv
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = tv

        if alert.runModal() == .alertFirstButtonReturn {
            completion(tv.string)
        } else {
            completion(nil)
        }
    }

    // MARK: - Page Management Helpers (Shared by Sidebar, Inspector & Menus)
    func rotatePage(index: Int, delta: Int) {
        guard let doc = pdfView.document, let page = doc.page(at: index) else { return }
        page.rotation = (page.rotation + delta + 360) % 360
        isDirty = true
        pdfView.layoutDocumentView()
        sidebarVC.reloadAll()
    }

    func insertBlankPage(after index: Int) {
        guard let doc = pdfView.document, let blank = PDFHelpers.makeBlankPage() else { return }
        let targetIdx = min(doc.pageCount, index + 1)
        doc.insert(blank, at: targetIdx)
        isDirty = true
        if let p = doc.page(at: targetIdx) { pdfView.go(to: p) }
        sidebarVC.reloadAll()
        inspectorVC.refreshDocumentInfo()
        updatePageIndicator()
    }

    func duplicatePage(index: Int) {
        guard let doc = pdfView.document,
              let page = doc.page(at: index),
              let data = page.dataRepresentation,
              let tempDoc = PDFDocument(data: data),
              let copy = tempDoc.page(at: 0) else { return }
        doc.insert(copy, at: index + 1)
        isDirty = true
        sidebarVC.reloadAll()
        inspectorVC.refreshDocumentInfo()
        updatePageIndicator()
    }

    func extractPage(index: Int) {
        guard let doc = pdfView.document, let page = doc.page(at: index) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let base = documentURL?.deletingPathExtension().lastPathComponent ?? "Page"
        panel.nameFieldStringValue = "\(base)_p\(index + 1).pdf"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let newDoc = PDFDocument()
        newDoc.insert(page, at: 0)
        if newDoc.write(to: dest) {
            showToast(LocalizationManager.shared.tf("dlg.toast.exported", dest.lastPathComponent))
        }
    }

    func deletePage(index: Int) {
        guard let doc = pdfView.document else { return }
        if doc.pageCount <= 1 {
            showToast(LocalizationManager.shared.t("dlg.cannotDeleteLast"))
            return
        }
        doc.removePage(at: index)
        isDirty = true
        sidebarVC.reloadAll()
        inspectorVC.refreshDocumentInfo()
        updatePageIndicator()
    }

    @objc func menuRotateLeft() { rotatePage(index: currentPageIndex(), delta: -90) }
    @objc func menuRotateRight() { rotatePage(index: currentPageIndex(), delta: 90) }
    @objc func menuInsertBlank() { insertBlankPage(after: currentPageIndex()) }
    @objc func menuDeletePage() { deletePage(index: currentPageIndex()) }
    @objc func menuExtractPage() { extractPage(index: currentPageIndex()) }

    @objc func menuMergePDF() {
        guard let doc = pdfView.document else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        var addedCount = 0
        for url in panel.urls {
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { continue }
            if let other = PDFDocument(url: url) {
                for i in 0..<other.pageCount {
                    if let p = other.page(at: i) {
                        doc.insert(p, at: doc.pageCount)
                        addedCount += 1
                    }
                }
            }
        }
        if addedCount > 0 {
            isDirty = true
            sidebarVC.reloadAll()
            inspectorVC.refreshDocumentInfo()
            updatePageIndicator()
            showToast(LocalizationManager.shared.tf("dlg.toast.merged", addedCount))
        }
    }

    @objc func menuInsertImages() {
        guard let doc = pdfView.document else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .heic]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        var insertAt = currentPageIndex() + 1
        var added = 0
        for url in panel.urls {
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { continue }
            if let img = NSImage(contentsOf: url), let page = PDFHelpers.makePage(from: img) {
                doc.insert(page, at: min(insertAt, doc.pageCount))
                insertAt += 1
                added += 1
            }
        }
        if added > 0 {
            isDirty = true
            sidebarVC.reloadAll()
            inspectorVC.refreshDocumentInfo()
            updatePageIndicator()
            showToast(LocalizationManager.shared.tf("dlg.toast.merged", added))
        }
    }

    // MARK: - SidebarViewControllerDelegate
    func sidebarDidSelectPage(index: Int) {
        if let page = pdfView.document?.page(at: index) {
            pdfView.go(to: page)
        }
    }

    func sidebarDidSelectOutline(_ outline: PDFOutline) {
        if let dest = outline.destination {
            pdfView.go(to: dest)
        }
    }

    func sidebarDidSelectAnnotation(_ annotation: PDFAnnotation, on page: PDFPage) {
        pdfView.go(to: page)
        pdfView.go(to: annotation.bounds.insetBy(dx: -40, dy: -40), on: page)
    }

    func sidebarDidDeleteAnnotation(_ annotation: PDFAnnotation, on page: PDFPage) {
        pdfView.removeAnnotationWithUndo(annotation, from: page)
        sidebarVC.reloadAnnotations()
    }

    func sidebarRequestRotatePage(index: Int, delta: Int) { rotatePage(index: index, delta: delta) }
    func sidebarRequestDuplicatePage(index: Int) { duplicatePage(index: index) }
    func sidebarRequestInsertBlankAfter(index: Int) { insertBlankPage(after: index) }
    func sidebarRequestExtractPage(index: Int) { extractPage(index: index) }
    func sidebarRequestDeletePage(index: Int) { deletePage(index: index) }
    func sidebarCurrentPageIndex() -> Int { currentPageIndex() }
    func sidebarDocumentURL() -> URL? { documentURL }

    // MARK: - InspectorViewControllerDelegate
    func inspectorCurrentDocument() -> PDFDocument? { pdfView.document }
    func inspectorCurrentURL() -> URL? { documentURL }
    func inspectorCurrentPageIndex() -> Int { currentPageIndex() }
    func inspectorRotateCurrentPage(delta: Int) { rotatePage(index: currentPageIndex(), delta: delta) }
    func inspectorInsertBlankPage() { insertBlankPage(after: currentPageIndex()) }
    func inspectorMergePDF() { menuMergePDF() }
    func inspectorDeleteCurrentPage() { deletePage(index: currentPageIndex()) }
    func inspectorDidUpdateMetadata() { isDirty = true }
    func inspectorShowToast(_ message: String) { showToast(message) }

    func inspectorSplitPDF() {
        guard let doc = pdfView.document, doc.pageCount > 0 else { return }
        let L = LocalizationManager.shared
        let alert = NSAlert()
        alert.messageText = L.t("dlg.split.title")
        alert.informativeText = L.tf("dlg.split.msg", doc.pageCount)
        alert.addButton(withTitle: L.t("dlg.ok"))
        alert.addButton(withTitle: L.t("dlg.cancel"))
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.placeholderString = "1-\(min(3, doc.pageCount))"
        alert.accessoryView = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let indices = PDFHelpers.parsePageRanges(input.stringValue, pageCount: doc.pageCount)
        guard !indices.isEmpty else { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let base = documentURL?.deletingPathExtension().lastPathComponent ?? "Split"
        panel.nameFieldStringValue = "\(base)_split.pdf"
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        let outDoc = PDFDocument()
        for idx in indices {
            if let p = doc.page(at: idx) {
                outDoc.insert(p, at: outDoc.pageCount)
            }
        }
        if outDoc.write(to: dest) {
            showToast(L.tf("dlg.toast.exported", dest.lastPathComponent))
        }
    }

    func inspectorAddWatermark(text: String) {
        guard let doc = pdfView.document else { return }
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let box = page.bounds(for: .mediaBox)
            let w: CGFloat = min(box.width * 0.8, 420)
            let h: CGFloat = 64
            let rect = CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
            let ann = PDFAnnotation(bounds: rect, forType: .freeText, withProperties: nil)
            ann.contents = text
            ann.font = .boldSystemFont(ofSize: 42)
            ann.fontColor = NSColor.gray.withAlphaComponent(0.24)
            ann.color = .clear
            ann.alignment = .center
            page.addAnnotation(ann)
        }
        isDirty = true
        pdfView.needsDisplay = true
        sidebarVC.reloadAnnotations()
        showToast(LocalizationManager.shared.t("dlg.toast.watermarked"))
    }

    func inspectorAddPageNumbers() {
        guard let doc = pdfView.document else { return }
        let total = doc.pageCount
        for i in 0..<total {
            guard let page = doc.page(at: i) else { continue }
            let box = page.bounds(for: .mediaBox)
            let rect = CGRect(x: (box.width - 100) / 2, y: 16, width: 100, height: 22)
            let ann = PDFAnnotation(bounds: rect, forType: .freeText, withProperties: nil)
            ann.contents = "\(i + 1) / \(total)"
            ann.font = .systemFont(ofSize: 11)
            ann.fontColor = NSColor.darkGray
            ann.color = .clear
            ann.alignment = .center
            page.addAnnotation(ann)
        }
        isDirty = true
        pdfView.needsDisplay = true
        sidebarVC.reloadAnnotations()
        showToast(LocalizationManager.shared.t("dlg.toast.pageNumbered"))
    }

    func inspectorEncryptExport() {
        guard let doc = pdfView.document else { return }
        let L = LocalizationManager.shared
        let alert = NSAlert()
        alert.messageText = L.t("dlg.encrypt.title")
        alert.informativeText = L.t("dlg.encrypt.msg")
        alert.addButton(withTitle: L.t("dlg.ok"))
        alert.addButton(withTitle: L.t("dlg.cancel"))
        let pwField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.accessoryView = pwField
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let pw = pwField.stringValue
        guard !pw.isEmpty else { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let base = documentURL?.deletingPathExtension().lastPathComponent ?? "Document"
        panel.nameFieldStringValue = "\(base)_encrypted.pdf"
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        let options: [PDFDocumentWriteOption: Any] = [
            .userPasswordOption: pw,
            .ownerPasswordOption: pw
        ]
        if doc.write(to: dest, withOptions: options) {
            showToast(L.tf("dlg.toast.exported", dest.lastPathComponent))
        }
    }

    @objc func inspectorFlattenExport() {
        guard let doc = pdfView.document else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let base = documentURL?.deletingPathExtension().lastPathComponent ?? "Document"
        panel.nameFieldStringValue = "\(base)_flattened.pdf"
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        if let data = PDFHelpers.flattenDocument(doc, scale: 2.0, jpegQuality: nil) {
            do {
                try data.write(to: dest)
                showToast(LocalizationManager.shared.tf("dlg.toast.exported", dest.lastPathComponent))
            } catch {
                showToast(LocalizationManager.shared.tf("dlg.error", error.localizedDescription))
            }
        }
    }

    func inspectorCompressExport() {
        guard let doc = pdfView.document else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let base = documentURL?.deletingPathExtension().lastPathComponent ?? "Document"
        panel.nameFieldStringValue = "\(base)_compressed.pdf"
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        if let data = PDFHelpers.flattenDocument(doc, scale: 1.4, jpegQuality: 0.65) {
            do {
                try data.write(to: dest)
                showToast(LocalizationManager.shared.tf("dlg.toast.exported", dest.lastPathComponent))
            } catch {
                showToast(LocalizationManager.shared.tf("dlg.error", error.localizedDescription))
            }
        }
    }

    @objc func inspectorExportImages() {
        guard let doc = pdfView.document, doc.pageCount > 0 else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        let base = documentURL?.deletingPathExtension().lastPathComponent ?? "Page"
        var exported = 0
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i),
                  let cgImg = PDFHelpers.renderPageToCGImage(page, scale: 2.0) else { continue }
            let rep = NSBitmapImageRep(cgImage: cgImg)
            if let png = rep.representation(using: .png, properties: [:]) {
                let fileURL = folder.appendingPathComponent(String(format: "%@_p%03d.png", base, i + 1))
                try? png.write(to: fileURL)
                exported += 1
            }
        }
        showToast(LocalizationManager.shared.tf("dlg.toast.exported", "\(exported) PNG"))
    }

    // MARK: - Window Close / App Quit Unsaved Changes Guard
    func confirmCloseIfDirty() -> Bool {
        pdfView.commitInlineTextEdit()
        guard isDirty else { return true }
        let L = LocalizationManager.shared
        let name = documentURL?.lastPathComponent ?? L.t("app.untitled")
        let alert = NSAlert()
        alert.messageText = L.t("dlg.unsaved.title")
        alert.informativeText = L.tf("dlg.unsaved.msg", name)

        if documentURL != nil {
            alert.addButton(withTitle: L.t("dlg.saveAsNew"))
            alert.addButton(withTitle: L.t("dlg.saveOverwrite"))
            alert.addButton(withTitle: L.t("dlg.unsaved.dontSave"))
            let cancelBtn = alert.addButton(withTitle: L.t("dlg.cancel"))
            cancelBtn.keyEquivalent = "\u{1b}"

            let res = alert.runModal()
            if res == .alertFirstButtonReturn {
                return saveDocumentAs(suggestCopyName: true)
            } else if res == .alertSecondButtonReturn {
                return saveDocumentDirectly()
            } else if res == .alertThirdButtonReturn {
                isDirty = false
                return true
            }
            return false
        } else {
            alert.addButton(withTitle: L.t("dlg.saveAsNew"))
            alert.addButton(withTitle: L.t("dlg.unsaved.dontSave"))
            let cancelBtn = alert.addButton(withTitle: L.t("dlg.cancel"))
            cancelBtn.keyEquivalent = "\u{1b}"

            let res = alert.runModal()
            if res == .alertFirstButtonReturn {
                return saveDocumentAs(suggestCopyName: false)
            } else if res == .alertSecondButtonReturn {
                isDirty = false
                return true
            }
            return false
        }
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        confirmCloseIfDirty()
    }

    public func windowWillClose(_ notification: Notification) {
        toastTimer?.invalidate()
        toastTimer = nil
        NotificationCenter.default.removeObserver(self)
        Self.openControllers.removeAll { $0 === self }
    }
}
