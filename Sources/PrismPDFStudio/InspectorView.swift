import AppKit
import PDFKit
import Vision

@MainActor
protocol InspectorViewControllerDelegate: AnyObject {
    func inspectorCurrentDocument() -> PDFDocument?
    func inspectorCurrentURL() -> URL?
    func inspectorCurrentPageIndex() -> Int
    func inspectorRotateCurrentPage(delta: Int)
    func inspectorInsertBlankPage()
    func inspectorMergePDF()
    func inspectorSplitPDF()
    func inspectorDeleteCurrentPage()
    func inspectorAddWatermark(text: String)
    func inspectorAddPageNumbers()
    func inspectorEncryptExport()
    func inspectorFlattenExport()
    func inspectorCompressExport()
    func inspectorExportImages()
    func inspectorDidUpdateMetadata()
    func inspectorShowToast(_ message: String)
}

@MainActor
final class InspectorViewController: NSViewController {
    weak var delegate: InspectorViewControllerDelegate?

    private let scrollView = NSScrollView()
    private let stack = NSStackView()

    // Section labels
    private let headerTitle = NSTextField(labelWithString: "")
    private let secInfoTitle = NSTextField(labelWithString: "")
    private let secPageTitle = NSTextField(labelWithString: "")
    private let secOcrTitle = NSTextField(labelWithString: "")
    private let secWmTitle = NSTextField(labelWithString: "")
    private let secSecTitle = NSTextField(labelWithString: "")

    // Info & Metadata
    private let statsLabel = NSTextField(labelWithString: "")
    private let metaTitleField = NSTextField()
    private let metaAuthorField = NSTextField()
    private let metaSubjectField = NSTextField()
    private let metaSaveBtn = NSButton(title: "", target: nil, action: nil)

    // Page ops
    private let btnRotL = NSButton(title: "", target: nil, action: nil)
    private let btnRotR = NSButton(title: "", target: nil, action: nil)
    private let btnInsertBlank = NSButton(title: "", target: nil, action: nil)
    private let btnMerge = NSButton(title: "", target: nil, action: nil)
    private let btnSplit = NSButton(title: "", target: nil, action: nil)
    private let btnDelPage = NSButton(title: "", target: nil, action: nil)

    // OCR
    private let btnOcrPage = NSButton(title: "", target: nil, action: nil)
    private let btnOcrAll = NSButton(title: "", target: nil, action: nil)
    private let btnOcrCopy = NSButton(title: "", target: nil, action: nil)
    private let ocrStatusLabel = NSTextField(labelWithString: "")
    private let ocrTextView = NSTextView()

    // Watermark
    private let wmField = NSTextField()
    private let btnWmApply = NSButton(title: "", target: nil, action: nil)
    private let btnPageNums = NSButton(title: "", target: nil, action: nil)

    // Security & Export
    private let btnEncrypt = NSButton(title: "", target: nil, action: nil)
    private let btnFlatten = NSButton(title: "", target: nil, action: nil)
    private let btnCompress = NSButton(title: "", target: nil, action: nil)
    private let btnExportImg = NSButton(title: "", target: nil, action: nil)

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
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)

        let clipDoc = FlippedView()
        clipDoc.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = clipDoc

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 20, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        clipDoc.addSubview(stack)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            clipDoc.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            clipDoc.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            clipDoc.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            clipDoc.widthAnchor.constraint(equalTo: scrollView.widthAnchor),

            stack.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clipDoc.trailingAnchor),
            stack.topAnchor.constraint(equalTo: clipDoc.topAnchor),
            stack.bottomAnchor.constraint(equalTo: clipDoc.bottomAnchor)
        ])

        headerTitle.font = .systemFont(ofSize: 13.5, weight: .semibold)
        stack.addArrangedSubview(headerTitle)

        // 1. Info & Metadata
        addSection(titleLabel: secInfoTitle, views: [
            statsLabel,
            metaTitleField,
            metaAuthorField,
            metaSubjectField,
            metaSaveBtn
        ])
        statsLabel.font = .systemFont(ofSize: 11.5)
        statsLabel.textColor = .secondaryLabelColor
        for field in [metaTitleField, metaAuthorField, metaSubjectField] {
            field.font = .systemFont(ofSize: 12)
            field.bezelStyle = .roundedBezel
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 230).isActive = true
        }
        configureButton(metaSaveBtn, action: #selector(saveMetadata))

        // 2. Page Ops (2-column grid)
        let row1 = makePairRow(btnRotL, btnRotR)
        let row2 = makePairRow(btnInsertBlank, btnMerge)
        let row3 = makePairRow(btnSplit, btnDelPage)
        configureButton(btnRotL, action: #selector(rotL))
        configureButton(btnRotR, action: #selector(rotR))
        configureButton(btnInsertBlank, action: #selector(insertBlank))
        configureButton(btnMerge, action: #selector(mergePDF))
        configureButton(btnSplit, action: #selector(splitPDF))
        configureButton(btnDelPage, action: #selector(delPage))
        btnDelPage.contentTintColor = .systemRed
        addSection(titleLabel: secPageTitle, views: [row1, row2, row3])

        // 3. OCR
        configureButton(btnOcrPage, action: #selector(runOCRCurrentPage))
        configureButton(btnOcrAll, action: #selector(runOCRAllAndExport))
        configureButton(btnOcrCopy, action: #selector(copyOCRText))
        ocrStatusLabel.font = .systemFont(ofSize: 11)
        ocrStatusLabel.textColor = .secondaryLabelColor

        let ocrScroll = NSScrollView()
        ocrScroll.hasVerticalScroller = true
        ocrScroll.borderType = .bezelBorder
        ocrScroll.translatesAutoresizingMaskIntoConstraints = false
        ocrScroll.heightAnchor.constraint(equalToConstant: 96).isActive = true
        ocrScroll.widthAnchor.constraint(equalToConstant: 230).isActive = true

        ocrTextView.isEditable = true
        ocrTextView.font = .systemFont(ofSize: 11.5)
        ocrTextView.isVerticallyResizable = true
        ocrTextView.autoresizingMask = [.width]
        ocrScroll.documentView = ocrTextView

        let ocrBtns = makePairRow(btnOcrPage, btnOcrCopy)
        addSection(titleLabel: secOcrTitle, views: [ocrBtns, btnOcrAll, ocrStatusLabel, ocrScroll])

        // 4. Watermark & Page Numbers
        wmField.font = .systemFont(ofSize: 12)
        wmField.bezelStyle = .roundedBezel
        wmField.translatesAutoresizingMaskIntoConstraints = false
        wmField.widthAnchor.constraint(equalToConstant: 230).isActive = true
        configureButton(btnWmApply, action: #selector(applyWatermark))
        configureButton(btnPageNums, action: #selector(applyPageNumbers))
        addSection(titleLabel: secWmTitle, views: [wmField, makePairRow(btnWmApply, btnPageNums)])

        // 5. Security & Export
        configureButton(btnEncrypt, action: #selector(encryptExport))
        configureButton(btnFlatten, action: #selector(flattenExport))
        configureButton(btnCompress, action: #selector(compressExport))
        configureButton(btnExportImg, action: #selector(exportImg))
        addSection(titleLabel: secSecTitle, views: [btnEncrypt, btnFlatten, btnCompress, btnExportImg])
    }

    private func addSection(titleLabel: NSTextField, views: [NSView]) {
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.widthAnchor.constraint(equalToConstant: 232).isActive = true
        stack.addArrangedSubview(sep)

        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(titleLabel)

        let group = NSStackView(views: views)
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 7
        stack.addArrangedSubview(group)
    }

    private func makePairRow(_ left: NSButton, _ right: NSButton) -> NSStackView {
        let row = NSStackView(views: [left, right])
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 232).isActive = true
        return row
    }

    private func configureButton(_ btn: NSButton, action: Selector) {
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.font = .systemFont(ofSize: 11.5)
        btn.target = self
        btn.action = action
    }

    func refreshDocumentInfo() {
        let L = LocalizationManager.shared
        guard let doc = delegate?.inspectorCurrentDocument() else {
            statsLabel.stringValue = "—"
            metaTitleField.stringValue = ""
            metaAuthorField.stringValue = ""
            metaSubjectField.stringValue = ""
            return
        }
        let sizeStr = PDFHelpers.formattedFileSize(url: delegate?.inspectorCurrentURL())
        statsLabel.stringValue = "\(L.t("insp.pages")): \(doc.pageCount)   ·   \(L.t("insp.fileSize")): \(sizeStr)"

        let attrs = doc.documentAttributes ?? [:]
        metaTitleField.stringValue = attrs[PDFDocumentAttribute.titleAttribute] as? String ?? ""
        metaAuthorField.stringValue = attrs[PDFDocumentAttribute.authorAttribute] as? String ?? ""
        metaSubjectField.stringValue = attrs[PDFDocumentAttribute.subjectAttribute] as? String ?? ""
    }

    @objc private func handleLanguageChange() {
        applyLocalization()
    }

    func applyLocalization() {
        let L = LocalizationManager.shared
        headerTitle.stringValue = L.t("insp.title")
        secInfoTitle.stringValue = L.t("insp.sec.info")
        secPageTitle.stringValue = L.t("insp.sec.pageOps")
        secOcrTitle.stringValue = L.t("insp.sec.ocr")
        secWmTitle.stringValue = L.t("insp.sec.watermark")
        secSecTitle.stringValue = L.t("insp.sec.security")

        metaTitleField.placeholderString = L.t("insp.meta.title")
        metaAuthorField.placeholderString = L.t("insp.meta.author")
        metaSubjectField.placeholderString = L.t("insp.meta.subject")
        metaSaveBtn.title = L.t("insp.meta.save")

        btnRotL.title = L.t("insp.op.rotateL")
        btnRotR.title = L.t("insp.op.rotateR")
        btnInsertBlank.title = L.t("insp.op.insertBlank")
        btnMerge.title = L.t("insp.op.mergePDF")
        btnSplit.title = L.t("insp.op.splitPDF")
        btnDelPage.title = L.t("insp.op.deletePage")

        btnOcrPage.title = L.t("insp.ocr.current")
        btnOcrAll.title = L.t("insp.ocr.all")
        btnOcrCopy.title = L.t("insp.ocr.copy")

        wmField.placeholderString = L.t("insp.wm.placeholder")
        btnWmApply.title = L.t("insp.wm.apply")
        btnPageNums.title = L.t("insp.wm.pageNumbers")

        btnEncrypt.title = L.t("insp.sec.encrypt")
        btnFlatten.title = L.t("insp.sec.flatten")
        btnCompress.title = L.t("insp.sec.compress")
        btnExportImg.title = L.t("insp.sec.exportImg")

        refreshDocumentInfo()
    }

    // MARK: - Actions
    @objc private func saveMetadata() {
        guard let doc = delegate?.inspectorCurrentDocument() else { return }
        var attrs = doc.documentAttributes ?? [:]
        attrs[PDFDocumentAttribute.titleAttribute] = metaTitleField.stringValue
        attrs[PDFDocumentAttribute.authorAttribute] = metaAuthorField.stringValue
        attrs[PDFDocumentAttribute.subjectAttribute] = metaSubjectField.stringValue
        doc.documentAttributes = attrs
        delegate?.inspectorDidUpdateMetadata()
        delegate?.inspectorShowToast(LocalizationManager.shared.t("dlg.toast.metaUpdated"))
    }

    @objc private func rotL() { delegate?.inspectorRotateCurrentPage(delta: -90) }
    @objc private func rotR() { delegate?.inspectorRotateCurrentPage(delta: 90) }
    @objc private func insertBlank() { delegate?.inspectorInsertBlankPage() }
    @objc private func mergePDF() { delegate?.inspectorMergePDF() }
    @objc private func splitPDF() { delegate?.inspectorSplitPDF() }
    @objc private func delPage() { delegate?.inspectorDeleteCurrentPage() }

    @objc private func applyWatermark() {
        let text = wmField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        delegate?.inspectorAddWatermark(text: text)
    }

    @objc private func applyPageNumbers() { delegate?.inspectorAddPageNumbers() }
    @objc private func encryptExport() { delegate?.inspectorEncryptExport() }
    @objc private func flattenExport() { delegate?.inspectorFlattenExport() }
    @objc private func compressExport() { delegate?.inspectorCompressExport() }
    @objc private func exportImg() { delegate?.inspectorExportImages() }

    // MARK: - Offline Apple Vision OCR (ZH + EN)
    @objc private func runOCRCurrentPage() {
        guard let doc = delegate?.inspectorCurrentDocument(),
              let pageIdx = delegate?.inspectorCurrentPageIndex(),
              let page = doc.page(at: pageIdx),
              let cgImg = PDFHelpers.renderPageToCGImage(page, scale: 2.2) else { return }

        let L = LocalizationManager.shared
        ocrStatusLabel.stringValue = L.t("insp.ocr.running")
        btnOcrPage.isEnabled = false

        DispatchQueue.global(qos: .userInitiated).async {
            let text = Self.performVisionOCR(on: cgImg)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.btnOcrPage.isEnabled = true
                self.ocrTextView.string = text
                if text.isEmpty {
                    self.ocrStatusLabel.stringValue = L.t("insp.ocr.empty")
                } else {
                    self.ocrStatusLabel.stringValue = L.tf("insp.ocr.done", text.count)
                }
            }
        }
    }

    @objc private func runOCRAllAndExport() {
        guard let doc = delegate?.inspectorCurrentDocument(), doc.pageCount > 0 else { return }
        let L = LocalizationManager.shared

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let baseName = delegate?.inspectorCurrentURL()?.deletingPathExtension().lastPathComponent ?? "OCR"
        panel.nameFieldStringValue = "\(baseName)_OCR.txt"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        // Render all pages to CGImages on MainActor first, then OCR in background
        var images: [CGImage] = []
        for i in 0..<doc.pageCount {
            if let page = doc.page(at: i), let img = PDFHelpers.renderPageToCGImage(page, scale: 2.0) {
                images.append(img)
            }
        }

        ocrStatusLabel.stringValue = L.t("insp.ocr.running")
        btnOcrAll.isEnabled = false

        let capturedImages = images
        DispatchQueue.global(qos: .userInitiated).async {
            var chunks: [String] = []
            for (idx, img) in capturedImages.enumerated() {
                let pageText = Self.performVisionOCR(on: img)
                chunks.append("--- Page \(idx + 1) ---\n\(pageText)")
            }
            let combined = chunks.joined(separator: "\n\n")
            let writeResult: Result<Void, Error> = Result {
                try combined.write(to: destURL, atomically: true, encoding: .utf8)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.btnOcrAll.isEnabled = true
                switch writeResult {
                case .success:
                    self.ocrTextView.string = combined
                    self.ocrStatusLabel.stringValue = L.tf("insp.ocr.done", combined.count)
                    self.delegate?.inspectorShowToast(L.tf("dlg.toast.exported", destURL.lastPathComponent))
                case .failure(let err):
                    self.ocrStatusLabel.stringValue = L.tf("dlg.error", err.localizedDescription)
                }
            }
        }
    }

    @objc private func copyOCRText() {
        let text = ocrTextView.string
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        delegate?.inspectorShowToast(LocalizationManager.shared.t("dlg.toast.copied"))
    }

    private nonisolated static func performVisionOCR(on cgImage: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            let observations = request.results ?? []
            return observations
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n")
        } catch {
            return ""
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
