import AppKit
import CoreImage
import PDFKit

@MainActor
protocol InteractivePDFViewDelegate: AnyObject {
    func pdfViewDidModifyDocument(_ pdfView: InteractivePDFView)
    func pdfViewDidChangeSelection(_ pdfView: InteractivePDFView, annotation: PDFAnnotation?)
    func pdfViewNeedsSignaturePad(_ pdfView: InteractivePDFView)
    func pdfViewDidSwitchTool(_ pdfView: InteractivePDFView, to tool: EditorTool)
    func pdfViewRequestTextInput(title: String, initialText: String, completion: @escaping (String?) -> Void)
    func pdfViewDidSampleTextStyle(_ pdfView: InteractivePDFView, style: MatchedTextStyle)
    func pdfViewShowToast(_ pdfView: InteractivePDFView, message: String)
}

@MainActor
final class InteractivePDFView: PDFView {
    weak var editorDelegate: InteractivePDFViewDelegate?

    var currentTool: EditorTool = .select {
        didSet {
            if inlineEditor != nil {
                commitInlineTextEdit()
            }
            editTextDragStart = nil
            editTextDragPage = nil
            if currentTool != .select {
                selectedAnnotation = nil
                selectedAnnotationPage = nil
            }
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }

    var style = ToolStyleState()
    var readingTint: ReadingTint = .original {
        didSet { applyReadingTint() }
    }

    private(set) var selectedAnnotation: PDFAnnotation? {
        didSet {
            editorDelegate?.pdfViewDidChangeSelection(self, annotation: selectedAnnotation)
            needsDisplay = true
        }
    }
    private(set) var selectedAnnotationPage: PDFPage?

    // Live drawing state (in page coordinates)
    private var activePage: PDFPage?
    private var inkPoints: [CGPoint] = []
    private var dragStartPagePoint: CGPoint?
    private var dragCurrentPagePoint: CGPoint?

    // Inline existing-text editing state
    private var editTextDragStart: CGPoint?
    private var editTextDragPage: PDFPage?
    private var inlineEditor: InlineEditTextView?
    private var inlineEditPage: PDFPage?
    private var inlineEditOriginalBounds: CGRect = .zero
    private var inlineEditExistingAnnotation: PDFAnnotation?
    private var inlineEditOriginalText: String = ""

    // Annotation move / resize state
    private enum DragMode {
        case none
        case moving(offset: CGPoint, originalBounds: CGRect)
        case resizing(originalBounds: CGRect)
    }
    private var annotationDragMode: DragMode = .none

    // Sepia overlay view
    private lazy var tintOverlayView: NSView = {
        let v = PassthroughTintView()
        v.wantsLayer = true
        v.isHidden = true
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
    }

    private func setupView() {
        wantsLayer = true
        autoScales = true
        displayMode = .singlePageContinuous
        displaysPageBreaks = true
        pageBreakMargins = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        backgroundColor = NSColor.underPageBackgroundColor

        addSubview(tintOverlayView)
        NSLayoutConstraint.activate([
            tintOverlayView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintOverlayView.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintOverlayView.topAnchor.constraint(equalTo: topAnchor),
            tintOverlayView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    private func applyReadingTint() {
        switch readingTint {
        case .original:
            tintOverlayView.isHidden = true
            layer?.filters = nil
            backgroundColor = NSColor.underPageBackgroundColor
        case .sepia:
            layer?.filters = nil
            tintOverlayView.isHidden = false
            tintOverlayView.layer?.backgroundColor = NSColor(calibratedRed: 0.92, green: 0.82, blue: 0.62, alpha: 0.24).cgColor
            backgroundColor = NSColor(calibratedRed: 0.88, green: 0.84, blue: 0.76, alpha: 1.0)
        case .night:
            tintOverlayView.isHidden = true
            backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1.0)
            if let invert = CIFilter(name: "CIColorInvert"),
               let hue = CIFilter(name: "CIHueAdjust") {
                hue.setValue(Float.pi, forKey: kCIInputAngleKey)
                layer?.filters = [invert, hue]
            }
        }
        needsDisplay = true
    }

    override var acceptsFirstResponder: Bool { true }

    // MARK: - Keyboard Shortcuts
    override func keyDown(with event: NSEvent) {
        // Delete / Backspace deletes selected annotation
        if event.keyCode == 51 || event.keyCode == 117 {
            if let ann = selectedAnnotation, let page = selectedAnnotationPage {
                removeAnnotationWithUndo(ann, from: page)
                selectedAnnotation = nil
                selectedAnnotationPage = nil
                return
            }
        }
        // Escape returns to Select tool & clears selection
        if event.keyCode == 53 {
            selectedAnnotation = nil
            selectedAnnotationPage = nil
            if currentTool != .select {
                currentTool = .select
                editorDelegate?.pdfViewDidSwitchTool(self, to: .select)
            }
            return
        }
        super.keyDown(with: event)
    }

    func deleteSelectedAnnotation() {
        guard let ann = selectedAnnotation, let page = selectedAnnotationPage else { return }
        removeAnnotationWithUndo(ann, from: page)
        selectedAnnotation = nil
        selectedAnnotationPage = nil
    }

    // MARK: - Markup from Current Selection
    @discardableResult
    func applyMarkupToCurrentSelection(tool: EditorTool) -> Bool {
        guard let sel = currentSelection else { return false }
        let subtype: PDFAnnotationSubtype
        switch tool {
        case .highlight: subtype = .highlight
        case .underline: subtype = .underline
        case .strikeout: subtype = .strikeOut
        default: return false
        }

        let lineSelections = sel.selectionsByLine()
        guard !lineSelections.isEmpty else { return false }

        var added: [(PDFAnnotation, PDFPage)] = []
        for lineSel in lineSelections {
            for page in lineSel.pages {
                let bounds = lineSel.bounds(for: page)
                guard bounds.width > 1, bounds.height > 1 else { continue }
                let ann = PDFAnnotation(bounds: bounds, forType: subtype, withProperties: nil)
                ann.color = style.color.withAlphaComponent(tool == .highlight ? style.opacity : 1.0)
                ann.contents = lineSel.string
                page.addAnnotation(ann)
                added.append((ann, page))
            }
        }

        guard !added.isEmpty else { return false }
        clearSelection()
        registerBatchAddUndo(added)
        editorDelegate?.pdfViewDidModifyDocument(self)
        needsDisplay = true
        return true
    }

    // MARK: - Mouse Handling
    override func mouseDown(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)
        if let editor = inlineEditor {
            if editor.frame.contains(viewPt) {
                super.mouseDown(with: event)
                return
            }
            commitInlineTextEdit()
        }

        window?.makeFirstResponder(self)
        guard let page = self.page(for: viewPt, nearest: true) else {
            super.mouseDown(with: event)
            return
        }
        let pagePt = convert(viewPt, to: page)

        switch currentTool {
        case .select:
            handleSelectMouseDown(event: event, viewPt: viewPt, page: page, pagePt: pagePt)

        case .highlight, .underline, .strikeout:
            // Let native PDFView handle text drag selection; we commit markup in mouseUp
            super.mouseDown(with: event)

        case .pen, .marker:
            activePage = page
            inkPoints = [pagePt]
            needsDisplay = true

        case .rect, .ellipse, .arrow, .line, .redact:
            activePage = page
            dragStartPagePoint = pagePt
            dragCurrentPagePoint = pagePt
            needsDisplay = true

        case .text:
            placeFreeText(at: pagePt, on: page)

        case .editText:
            if let hit = editableAnnotation(at: pagePt, on: page), (hit.type ?? "") == "FreeText" {
                beginInlineEdit(forExistingAnnotation: hit, on: page)
            } else {
                editTextDragStart = pagePt
                editTextDragPage = page
                clearSelection()
            }

        case .note:
            placeStickyNote(at: pagePt, on: page)

        case .signature:
            placeSignature(at: pagePt, on: page)

        case .eraser:
            eraseAt(pagePt: pagePt, on: page)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)

        switch currentTool {
        case .select:
            if let ann = selectedAnnotation, let page = selectedAnnotationPage {
                let pagePt = convert(viewPt, to: page)
                switch annotationDragMode {
                case .moving(let offset, _):
                    var newBounds = ann.bounds
                    newBounds.origin = CGPoint(x: pagePt.x - offset.x, y: pagePt.y - offset.y)
                    ann.bounds = newBounds
                    needsDisplay = true
                    return
                case .resizing(let orig):
                    let newWidth = max(18, pagePt.x - orig.minX)
                    let newMinY = min(orig.maxY - 18, pagePt.y)
                    let newHeight = max(18, orig.maxY - newMinY)
                    ann.bounds = CGRect(x: orig.minX, y: newMinY, width: newWidth, height: newHeight)
                    needsDisplay = true
                    return
                case .none:
                    break
                }
            }
            super.mouseDragged(with: event)

        case .highlight, .underline, .strikeout:
            super.mouseDragged(with: event)

        case .pen, .marker:
            if let page = activePage {
                let pagePt = convert(viewPt, to: page)
                if let last = inkPoints.last {
                    let dist = hypot(pagePt.x - last.x, pagePt.y - last.y)
                    if dist >= 1.5 {
                        inkPoints.append(pagePt)
                        needsDisplay = true
                    }
                } else {
                    inkPoints.append(pagePt)
                    needsDisplay = true
                }
            }

        case .rect, .ellipse, .arrow, .line, .redact:
            if let page = activePage {
                dragCurrentPagePoint = convert(viewPt, to: page)
                needsDisplay = true
            }

        case .editText:
            if let page = editTextDragPage, let start = editTextDragStart {
                let pagePt = convert(viewPt, to: page)
                if let sel = page.selection(from: start, to: pagePt) {
                    setCurrentSelection(sel, animate: false)
                }
            }

        case .eraser:
            if let page = self.page(for: viewPt, nearest: false) {
                let pagePt = convert(viewPt, to: page)
                eraseAt(pagePt: pagePt, on: page)
            }

        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch currentTool {
        case .select:
            if let ann = selectedAnnotation, let page = selectedAnnotationPage {
                switch annotationDragMode {
                case .moving(_, let origBounds):
                    let finalBounds = ann.bounds
                    if finalBounds != origBounds {
                        registerBoundsUndo(ann, on: page, from: origBounds, to: finalBounds)
                        editorDelegate?.pdfViewDidModifyDocument(self)
                    }
                case .resizing(let origBounds):
                    let finalBounds = ann.bounds
                    if finalBounds != origBounds {
                        registerBoundsUndo(ann, on: page, from: origBounds, to: finalBounds)
                        editorDelegate?.pdfViewDidModifyDocument(self)
                    }
                case .none:
                    break
                }
                annotationDragMode = .none
            }
            super.mouseUp(with: event)

        case .highlight, .underline, .strikeout:
            super.mouseUp(with: event)
            _ = applyMarkupToCurrentSelection(tool: currentTool)

        case .pen, .marker:
            commitInkStroke()

        case .rect, .ellipse, .arrow, .line, .redact:
            commitShape()

        case .editText:
            finishEditTextSelection(event: event)

        default:
            super.mouseUp(with: event)
        }
    }

    // MARK: - Select / Move / Resize / Double-Click Edit
    private func handleSelectMouseDown(event: NSEvent, viewPt: CGPoint, page: PDFPage, pagePt: CGPoint) {
        // Check resize handle on currently selected annotation first
        if let selAnn = selectedAnnotation, selectedAnnotationPage === page {
            let handleRect = resizeHandleRectInView(for: selAnn, on: page)
            if handleRect.insetBy(dx: -5, dy: -5).contains(viewPt) {
                annotationDragMode = .resizing(originalBounds: selAnn.bounds)
                return
            }
        }

        if let hit = editableAnnotation(at: pagePt, on: page) {
            selectedAnnotation = hit
            selectedAnnotationPage = page

            // Double-click edits FreeText or Sticky Note content
            if event.clickCount == 2 {
                let typeStr = hit.type ?? ""
                if typeStr == "FreeText" || typeStr == "Text" {
                    let titleKey = typeStr == "FreeText" ? "dlg.text.title" : "dlg.note.title"
                    editorDelegate?.pdfViewRequestTextInput(
                        title: LocalizationManager.shared.t(titleKey),
                        initialText: hit.contents ?? ""
                    ) { [weak self] newText in
                        guard let self = self, let text = newText else { return }
                        let oldText = hit.contents ?? ""
                        hit.contents = text
                        if typeStr == "FreeText" {
                            self.fitFreeTextBounds(hit, text: text)
                        }
                        let hitBox = SendableBox(hit)
                        self.undoManager?.registerUndo(withTarget: self) { target in
                            MainActor.assumeIsolated {
                                hitBox.value.contents = oldText
                                target.needsDisplay = true
                                target.editorDelegate?.pdfViewDidModifyDocument(target)
                            }
                        }
                        self.editorDelegate?.pdfViewDidModifyDocument(self)
                        self.needsDisplay = true
                    }
                    return
                }
            }

            let offset = CGPoint(x: pagePt.x - hit.bounds.origin.x, y: pagePt.y - hit.bounds.origin.y)
            annotationDragMode = .moving(offset: offset, originalBounds: hit.bounds)
            return
        }

        selectedAnnotation = nil
        selectedAnnotationPage = nil
        annotationDragMode = .none
        super.mouseDown(with: event)
    }

    private func editableAnnotation(at pagePt: CGPoint, on page: PDFPage) -> PDFAnnotation? {
        for ann in page.annotations.reversed() {
            let typeStr = ann.type ?? ""
            if typeStr == "Link" || typeStr == "Widget" { continue }
            let hitBounds = ann.bounds.insetBy(dx: -6, dy: -6)
            if hitBounds.contains(pagePt) {
                return ann
            }
        }
        return nil
    }

    private func resizeHandleRectInView(for ann: PDFAnnotation, on page: PDFPage) -> CGRect {
        let viewRect = convert(ann.bounds, from: page)
        let size: CGFloat = 10
        // Bottom-right in view coordinates (macOS NSView default bottom-left or flipped depending on PDFView)
        let cornerX = viewRect.maxX
        let cornerY = isFlipped ? viewRect.maxY : viewRect.minY
        return CGRect(x: cornerX - size / 2, y: cornerY - size / 2, width: size, height: size)
    }

    // MARK: - Commit Freehand Ink
    private func commitInkStroke() {
        defer {
            activePage = nil
            inkPoints.removeAll()
            needsDisplay = true
        }
        guard let page = activePage, !inkPoints.isEmpty else { return }

        let strokeW = style.strokeWidth
        let pad = max(8.0, strokeW * 1.5)

        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for pt in inkPoints {
            minX = min(minX, pt.x)
            minY = min(minY, pt.y)
            maxX = max(maxX, pt.x)
            maxY = max(maxY, pt.y)
        }

        let bounds = CGRect(
            x: minX - pad,
            y: minY - pad,
            width: max(4, (maxX - minX) + pad * 2),
            height: max(4, (maxY - minY) + pad * 2)
        )

        // PDFAnnotation .ink paths are stored in annotation-local coordinates (relative to bounds.origin)
        let localPoints = inkPoints.map { CGPoint(x: $0.x - bounds.origin.x, y: $0.y - bounds.origin.y) }
        let path = Self.smoothedBezierPath(points: localPoints)

        let ann = PDFAnnotation(bounds: bounds, forType: .ink, withProperties: nil)
        let alpha = currentTool == .marker ? min(style.opacity, 0.45) : style.opacity
        ann.color = style.color.withAlphaComponent(alpha)
        let border = PDFBorder()
        border.lineWidth = strokeW
        ann.border = border
        ann.add(path)

        addAnnotationWithUndo(ann, to: page)
    }

    private static func smoothedBezierPath(points: [CGPoint]) -> NSBezierPath {
        let path = NSBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        guard let first = points.first else { return path }
        if points.count == 1 {
            path.move(to: first)
            path.line(to: CGPoint(x: first.x + 0.5, y: first.y + 0.5))
            return path
        }
        if points.count == 2 {
            path.move(to: first)
            path.line(to: points[1])
            return path
        }
        path.move(to: first)
        for i in 1..<(points.count - 1) {
            let p0 = points[i]
            let p1 = points[i + 1]
            let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            path.curve(to: mid, controlPoint1: p0, controlPoint2: p0)
        }
        if let last = points.last {
            path.line(to: last)
        }
        return path
    }

    // MARK: - Commit Shapes & Redact
    private func commitShape() {
        defer {
            activePage = nil
            dragStartPagePoint = nil
            dragCurrentPagePoint = nil
            needsDisplay = true
        }
        guard let page = activePage,
              let start = dragStartPagePoint,
              let end = dragCurrentPagePoint else { return }

        let dx = end.x - start.x
        let dy = end.y - start.y
        guard hypot(dx, dy) >= 4 else { return }

        let rect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: max(2, abs(dx)),
            height: max(2, abs(dy))
        )

        let ann: PDFAnnotation
        switch currentTool {
        case .rect:
            ann = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
            ann.color = style.color.withAlphaComponent(style.opacity)
            if style.shapeFilled {
                ann.interiorColor = style.color.withAlphaComponent(style.opacity * 0.22)
            }
            let border = PDFBorder()
            border.lineWidth = style.strokeWidth
            ann.border = border

        case .ellipse:
            ann = PDFAnnotation(bounds: rect, forType: .circle, withProperties: nil)
            ann.color = style.color.withAlphaComponent(style.opacity)
            if style.shapeFilled {
                ann.interiorColor = style.color.withAlphaComponent(style.opacity * 0.22)
            }
            let border = PDFBorder()
            border.lineWidth = style.strokeWidth
            ann.border = border

        case .line, .arrow:
            let pad = max(12.0, style.strokeWidth * 3.0)
            let lineBounds = rect.insetBy(dx: -pad, dy: -pad)
            ann = PDFAnnotation(bounds: lineBounds, forType: .line, withProperties: nil)
            ann.startPoint = CGPoint(x: start.x - lineBounds.origin.x, y: start.y - lineBounds.origin.y)
            ann.endPoint = CGPoint(x: end.x - lineBounds.origin.x, y: end.y - lineBounds.origin.y)
            ann.color = style.color.withAlphaComponent(style.opacity)
            if currentTool == .arrow {
                ann.endLineStyle = .openArrow
            }
            let border = PDFBorder()
            border.lineWidth = style.strokeWidth
            ann.border = border

        case .redact:
            ann = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
            ann.color = .black
            ann.interiorColor = .black
            ann.contents = "PRISM_REDACT"
            let border = PDFBorder()
            border.lineWidth = 1.0
            ann.border = border

        default:
            return
        }

        addAnnotationWithUndo(ann, to: page)
    }

    // MARK: - FreeText, Sticky Note, Signature, Eraser
    // MARK: - Inline Existing-Text Editing (Auto Style Matching)
    private func finishEditTextSelection(event: NSEvent) {
        guard let page = editTextDragPage, let start = editTextDragStart else { return }
        defer {
            editTextDragStart = nil
            editTextDragPage = nil
        }
        let viewPt = convert(event.locationInWindow, from: nil)
        let endPt = convert(viewPt, to: page)
        let dist = hypot(endPt.x - start.x, endPt.y - start.y)

        var selection: PDFSelection? = nil
        if dist >= 4.0 {
            selection = page.selection(from: start, to: endPt)
        }
        if selection == nil || (selection?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selection = page.selectionForLine(at: start) ?? page.selectionForWord(at: start)
        }
        guard let sel = selection,
              let rawText = sel.string,
              !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            clearSelection()
            editorDelegate?.pdfViewShowToast(self, message: LocalizationManager.shared.t("toast.noTextHere"))
            return
        }
        let bounds = sel.bounds(for: page)
        guard bounds.width > 1, bounds.height > 1 else {
            clearSelection()
            return
        }

        let matched = PDFHelpers.extractMatchedStyle(from: sel, on: page)
        style.fontFamily = matched.fontFamily
        style.exactFontName = matched.exactFontName
        style.fontSize = matched.fontSize
        style.isBold = matched.isBold
        style.isItalic = matched.isItalic
        style.color = matched.textColor
        style.editBackgroundColor = matched.backgroundColor
        clearSelection()

        editorDelegate?.pdfViewDidSampleTextStyle(self, style: matched)
        let cleanText = rawText.trimmingCharacters(in: CharacterSet.newlines)
        beginInlineEdit(text: cleanText, bounds: bounds, on: page, existingAnnotation: nil)
    }

    private func beginInlineEdit(forExistingAnnotation ann: PDFAnnotation, on page: PDFPage) {
        let styled = ann as? StyledTextOverlayAnnotation
        let f = styled?.overlayFont ?? ann.font ?? PDFHelpers.makeFont(family: style.fontFamily, size: style.fontSize, bold: false, italic: false)
        let traits = f.fontDescriptor.symbolicTraits
        let lower = f.fontName.lowercased()
        let isBold = traits.contains(.bold) || lower.contains("bold") || lower.contains("semibold") || lower.contains("medium") || lower.contains("heavy")
        let isItalic = styled?.overlayIsItalic ?? (traits.contains(.italic) || lower.contains("italic") || lower.contains("oblique"))
        let matched = MatchedTextStyle(
            font: f,
            exactFontName: styled?.overlayExactFontName ?? f.fontName,
            fontFamily: f.familyName ?? style.fontFamily,
            fontSize: f.pointSize,
            isBold: isBold,
            isItalic: isItalic,
            textColor: styled?.overlayTextColor ?? ann.fontColor ?? .black,
            backgroundColor: styled?.overlayBackgroundColor ?? (ann.color.alphaComponent > 0.1 ? ann.color : .white)
        )
        style.fontFamily = matched.fontFamily
        style.exactFontName = matched.exactFontName
        style.fontSize = matched.fontSize
        style.isBold = matched.isBold
        style.isItalic = matched.isItalic
        style.color = matched.textColor
        style.editBackgroundColor = matched.backgroundColor
        editorDelegate?.pdfViewDidSampleTextStyle(self, style: matched)
        beginInlineEdit(text: ann.contents ?? "", bounds: ann.bounds, on: page, existingAnnotation: ann)
    }

    private func beginInlineEdit(text: String, bounds: CGRect, on page: PDFPage, existingAnnotation: PDFAnnotation?) {
        if inlineEditor != nil {
            cancelInlineTextEdit()
        }
        let paddedBounds = existingAnnotation != nil ? bounds : bounds.insetBy(dx: -2.0, dy: -2.0)
        let viewRect = convert(paddedBounds, from: page)
        let editorFrame = CGRect(
            x: viewRect.origin.x,
            y: viewRect.origin.y,
            width: max(viewRect.width + 28, 72),
            height: max(viewRect.height + 6, 24)
        )

        let editor = InlineEditTextView(frame: editorFrame)
        editor.isRichText = false
        editor.isEditable = true
        editor.isSelectable = true
        editor.allowsUndo = true
        editor.drawsBackground = true
        editor.backgroundColor = style.editBackgroundColor
        editor.textColor = style.color
        editor.insertionPointColor = style.color
        let editorFont = PDFHelpers.makeFont(
            family: style.fontFamily,
            size: style.fontSize * scaleFactor,
            bold: style.isBold,
            italic: style.isItalic,
            exactName: style.exactFontName
        )
        editor.font = editorFont
        editor.string = text
        editor.textContainerInset = NSSize(width: 2, height: 1)
        editor.textContainer?.lineFragmentPadding = 1
        editor.wantsLayer = true
        editor.layer?.borderWidth = 1.5
        editor.layer?.borderColor = NSColor.controlAccentColor.cgColor
        editor.layer?.cornerRadius = 3
        editor.onCommit = { [weak self] in self?.commitInlineTextEdit() }
        editor.onCancel = { [weak self] in self?.cancelInlineTextEdit() }

        addSubview(editor)
        inlineEditor = editor
        inlineEditPage = page
        inlineEditOriginalBounds = paddedBounds
        inlineEditExistingAnnotation = existingAnnotation
        inlineEditOriginalText = text

        window?.makeFirstResponder(editor)
        editor.selectAll(nil)
    }

    func applyCurrentStyleToInlineEditor() {
        guard let editor = inlineEditor else { return }
        editor.font = PDFHelpers.makeFont(
            family: style.fontFamily,
            size: style.fontSize * scaleFactor,
            bold: style.isBold,
            italic: style.isItalic,
            exactName: style.exactFontName
        )
        editor.textColor = style.color
        editor.insertionPointColor = style.color
        editor.backgroundColor = style.editBackgroundColor
    }

    func commitInlineTextEdit() {
        guard let editor = inlineEditor, let page = inlineEditPage else { return }
        let newText = editor.string
        let origBounds = inlineEditOriginalBounds
        let existing = inlineEditExistingAnnotation
        let origText = inlineEditOriginalText

        editor.clearLocalUndo()
        editor.removeFromSuperview()
        inlineEditor = nil
        inlineEditPage = nil
        inlineEditExistingAnnotation = nil
        inlineEditOriginalText = ""
        window?.makeFirstResponder(self)

        let font = PDFHelpers.makeFont(
            family: style.fontFamily,
            size: style.fontSize,
            bold: style.isBold,
            italic: style.isItalic,
            exactName: style.exactFontName
        )
        let measured = (newText as NSString).boundingRect(
            with: NSSize(width: max(origBounds.width, 620), height: 600),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        ).size
        let finalWidth = max(origBounds.width, ceil(measured.width) + 12)
        let finalHeight = max(origBounds.height, ceil(measured.height) + 6)
        let finalBounds = CGRect(
            x: origBounds.minX,
            y: origBounds.maxY - finalHeight,
            width: finalWidth,
            height: finalHeight
        )

        if let existingAnn = existing {
            let oldText = origText
            let oldBounds = existingAnn.bounds
            let oldFont = (existingAnn as? StyledTextOverlayAnnotation)?.overlayFont ?? existingAnn.font
            let oldExact = (existingAnn as? StyledTextOverlayAnnotation)?.overlayExactFontName
            let oldFontColor = (existingAnn as? StyledTextOverlayAnnotation)?.overlayTextColor ?? existingAnn.fontColor
            let oldBgColor = (existingAnn as? StyledTextOverlayAnnotation)?.overlayBackgroundColor ?? existingAnn.color
            let oldItalic = (existingAnn as? StyledTextOverlayAnnotation)?.overlayIsItalic ?? false

            existingAnn.contents = newText
            existingAnn.bounds = finalBounds
            existingAnn.font = font
            existingAnn.fontColor = style.color
            existingAnn.color = style.editBackgroundColor
            if let styled = existingAnn as? StyledTextOverlayAnnotation {
                styled.overlayFont = font
                styled.overlayExactFontName = style.exactFontName
                styled.overlayTextColor = style.color
                styled.overlayBackgroundColor = style.editBackgroundColor
                styled.overlayIsItalic = style.isItalic
            }
            let border = PDFBorder()
            border.lineWidth = 0
            existingAnn.border = border

            let annBox = SendableBox(existingAnn)
            let oldFontBox = SendableBox(oldFont)
            let oldFontColorBox = SendableBox(oldFontColor)
            let oldBgBox = SendableBox(oldBgColor)
            undoManager?.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    annBox.value.contents = oldText
                    annBox.value.bounds = oldBounds
                    annBox.value.font = oldFontBox.value
                    annBox.value.fontColor = oldFontColorBox.value
                    annBox.value.color = oldBgBox.value
                    if let styled = annBox.value as? StyledTextOverlayAnnotation {
                        if let f = oldFontBox.value { styled.overlayFont = f }
                        styled.overlayExactFontName = oldExact
                        if let c = oldFontColorBox.value { styled.overlayTextColor = c }
                        styled.overlayBackgroundColor = oldBgBox.value
                        styled.overlayIsItalic = oldItalic
                    }
                    target.editorDelegate?.pdfViewDidModifyDocument(target)
                    target.needsDisplay = true
                }
            }
            editorDelegate?.pdfViewDidModifyDocument(self)
            needsDisplay = true
            return
        }

        let ann = StyledTextOverlayAnnotation(
            bounds: finalBounds,
            text: newText,
            font: font,
            exactFontName: style.exactFontName,
            textColor: style.color,
            backgroundColor: style.editBackgroundColor,
            isItalic: style.isItalic
        )
        addAnnotationWithUndo(ann, to: page)
    }

    func cancelInlineTextEdit() {
        guard let editor = inlineEditor else { return }
        editor.clearLocalUndo()
        editor.removeFromSuperview()
        inlineEditor = nil
        inlineEditPage = nil
        inlineEditExistingAnnotation = nil
        inlineEditOriginalText = ""
        window?.makeFirstResponder(self)
    }

    private func placeFreeText(at pagePt: CGPoint, on page: PDFPage) {
        editorDelegate?.pdfViewRequestTextInput(
            title: LocalizationManager.shared.t("dlg.text.title"),
            initialText: ""
        ) { [weak self] text in
            guard let self = self, let text = text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let font = PDFHelpers.makeFont(family: self.style.fontFamily, size: self.style.fontSize, bold: self.style.isBold, italic: self.style.isItalic)
            let approxSize = (text as NSString).boundingRect(
                with: NSSize(width: 340, height: 600),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font]
            ).size
            let width = max(120, approxSize.width + 20)
            let height = max(28, approxSize.height + 14)
            let bounds = CGRect(x: pagePt.x, y: pagePt.y - height * 0.5, width: width, height: height)

            let ann = PDFAnnotation(bounds: bounds, forType: .freeText, withProperties: nil)
            ann.contents = text
            ann.font = font
            ann.fontColor = self.style.color
            ann.color = .clear
            self.addAnnotationWithUndo(ann, to: page)
            self.selectedAnnotation = ann
            self.selectedAnnotationPage = page
        }
    }

    private func fitFreeTextBounds(_ ann: PDFAnnotation, text: String) {
        let font = ann.font ?? NSFont.systemFont(ofSize: style.fontSize)
        let size = (text as NSString).boundingRect(
            with: NSSize(width: max(220, ann.bounds.width), height: 600),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        ).size
        var b = ann.bounds
        b.size.width = max(b.width, size.width + 20)
        b.size.height = max(28, size.height + 14)
        ann.bounds = b
    }

    private func placeStickyNote(at pagePt: CGPoint, on page: PDFPage) {
        editorDelegate?.pdfViewRequestTextInput(
            title: LocalizationManager.shared.t("dlg.note.title"),
            initialText: ""
        ) { [weak self] text in
            guard let self = self, let text = text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let bounds = CGRect(x: pagePt.x - 12, y: pagePt.y - 12, width: 24, height: 24)
            let ann = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
            ann.contents = text
            ann.color = self.style.color
            self.addAnnotationWithUndo(ann, to: page)
        }
    }

    private func placeSignature(at pagePt: CGPoint, on page: PDFPage) {
        guard let sigImage = style.activeSignature else {
            editorDelegate?.pdfViewNeedsSignaturePad(self)
            return
        }
        let aspect = sigImage.size.height > 0 ? sigImage.size.width / sigImage.size.height : 2.5
        let w: CGFloat = 170
        let h: CGFloat = max(40, w / max(0.5, aspect))
        let bounds = CGRect(x: pagePt.x - w / 2, y: pagePt.y - h / 2, width: w, height: h)
        let ann = ImageStampAnnotation(bounds: bounds, image: sigImage)
        addAnnotationWithUndo(ann, to: page)

        // Immediately switch to select mode with the signature selected so user can drag/resize effortlessly
        currentTool = .select
        selectedAnnotation = ann
        selectedAnnotationPage = page
        editorDelegate?.pdfViewDidSwitchTool(self, to: .select)
    }

    private func eraseAt(pagePt: CGPoint, on page: PDFPage) {
        if let hit = editableAnnotation(at: pagePt, on: page) {
            removeAnnotationWithUndo(hit, from: page)
        }
    }

    // MARK: - Undo / Redo Helpers
    func addAnnotationWithUndo(_ ann: PDFAnnotation, to page: PDFPage) {
        page.addAnnotation(ann)
        let annBox = SendableBox(ann)
        let pageBox = SendableBox(page)
        undoManager?.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.removeAnnotationWithUndo(annBox.value, from: pageBox.value)
            }
        }
        editorDelegate?.pdfViewDidModifyDocument(self)
        needsDisplay = true
    }

    func removeAnnotationWithUndo(_ ann: PDFAnnotation, from page: PDFPage) {
        page.removeAnnotation(ann)
        if selectedAnnotation === ann {
            selectedAnnotation = nil
            selectedAnnotationPage = nil
        }
        let annBox = SendableBox(ann)
        let pageBox = SendableBox(page)
        undoManager?.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.addAnnotationWithUndo(annBox.value, to: pageBox.value)
            }
        }
        editorDelegate?.pdfViewDidModifyDocument(self)
        needsDisplay = true
    }

    private func registerBatchAddUndo(_ items: [(PDFAnnotation, PDFPage)]) {
        let itemsBox = SendableBox(items)
        undoManager?.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                for (ann, page) in itemsBox.value {
                    page.removeAnnotation(ann)
                }
                target.editorDelegate?.pdfViewDidModifyDocument(target)
                target.needsDisplay = true
                target.undoManager?.registerUndo(withTarget: target) { redoTarget in
                    MainActor.assumeIsolated {
                        for (ann, page) in itemsBox.value {
                            page.addAnnotation(ann)
                        }
                        redoTarget.editorDelegate?.pdfViewDidModifyDocument(redoTarget)
                        redoTarget.needsDisplay = true
                    }
                }
            }
        }
    }

    private func registerBoundsUndo(_ ann: PDFAnnotation, on page: PDFPage, from oldBounds: CGRect, to newBounds: CGRect) {
        let annBox = SendableBox(ann)
        let pageBox = SendableBox(page)
        undoManager?.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                annBox.value.bounds = oldBounds
                target.editorDelegate?.pdfViewDidModifyDocument(target)
                target.needsDisplay = true
                target.registerBoundsUndo(annBox.value, on: pageBox.value, from: newBounds, to: oldBounds)
            }
        }
    }

    // MARK: - Live Overlay Drawing (Ink Preview, Shape Preview, Selection Box)
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // 1. Live freehand ink preview
        if let page = activePage, (currentTool == .pen || currentTool == .marker), inkPoints.count >= 2 {
            let viewPts = inkPoints.map { convert($0, from: page) }
            let path = Self.smoothedBezierPath(points: viewPts)
            let alpha = currentTool == .marker ? min(style.opacity, 0.45) : style.opacity
            style.color.withAlphaComponent(alpha).setStroke()
            path.lineWidth = style.strokeWidth * scaleFactor
            path.stroke()
        }

        // 2. Live shape / redaction preview
        if let page = activePage,
           let start = dragStartPagePoint,
           let end = dragCurrentPagePoint,
           [.rect, .ellipse, .arrow, .line, .redact].contains(currentTool) {
            let vStart = convert(start, from: page)
            let vEnd = convert(end, from: page)
            let vRect = CGRect(
                x: min(vStart.x, vEnd.x),
                y: min(vStart.y, vEnd.y),
                width: abs(vEnd.x - vStart.x),
                height: abs(vEnd.y - vStart.y)
            )
            let strokeW = max(1.0, style.strokeWidth * scaleFactor)

            switch currentTool {
            case .rect:
                let p = NSBezierPath(rect: vRect)
                p.lineWidth = strokeW
                if style.shapeFilled {
                    style.color.withAlphaComponent(style.opacity * 0.22).setFill()
                    p.fill()
                }
                style.color.withAlphaComponent(style.opacity).setStroke()
                p.stroke()

            case .ellipse:
                let p = NSBezierPath(ovalIn: vRect)
                p.lineWidth = strokeW
                if style.shapeFilled {
                    style.color.withAlphaComponent(style.opacity * 0.22).setFill()
                    p.fill()
                }
                style.color.withAlphaComponent(style.opacity).setStroke()
                p.stroke()

            case .line, .arrow:
                let p = NSBezierPath()
                p.lineCapStyle = .round
                p.lineWidth = strokeW
                p.move(to: vStart)
                p.line(to: vEnd)
                if currentTool == .arrow {
                    let angle = atan2(vEnd.y - vStart.y, vEnd.x - vStart.x)
                    let headLen = max(12, strokeW * 4.5)
                    let a1 = angle + .pi * 0.82
                    let a2 = angle - .pi * 0.82
                    p.move(to: vEnd)
                    p.line(to: CGPoint(x: vEnd.x + cos(a1) * headLen, y: vEnd.y + sin(a1) * headLen))
                    p.move(to: vEnd)
                    p.line(to: CGPoint(x: vEnd.x + cos(a2) * headLen, y: vEnd.y + sin(a2) * headLen))
                }
                style.color.withAlphaComponent(style.opacity).setStroke()
                p.stroke()

            case .redact:
                NSColor.black.withAlphaComponent(0.85).setFill()
                vRect.fill()
                NSColor.systemRed.setStroke()
                let border = NSBezierPath(rect: vRect)
                border.lineWidth = 1.5
                border.stroke()

            default:
                break
            }
        }

        // 3. Selected annotation bounding box + resize handle
        if let ann = selectedAnnotation, let page = selectedAnnotationPage {
            let vRect = convert(ann.bounds, from: page)
            let box = NSBezierPath(rect: vRect.insetBy(dx: -2, dy: -2))
            box.lineWidth = 1.5
            let dash: [CGFloat] = [4, 3]
            box.setLineDash(dash, count: 2, phase: 0)
            NSColor.controlAccentColor.setStroke()
            box.stroke()

            let handle = resizeHandleRectInView(for: ann, on: page)
            let handlePath = NSBezierPath(ovalIn: handle)
            NSColor.white.setFill()
            handlePath.fill()
            NSColor.controlAccentColor.setStroke()
            handlePath.lineWidth = 2.0
            handlePath.stroke()
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        switch currentTool {
        case .select:
            break
        case .highlight, .underline, .strikeout, .editText:
            addCursorRect(bounds, cursor: .iBeam)
        case .pen, .marker, .rect, .ellipse, .arrow, .line, .redact, .text, .note, .signature, .eraser:
            addCursorRect(bounds, cursor: .crosshair)
        }
    }
}

@MainActor
private final class InlineEditTextView: NSTextView {
    private let localUndoManager = UndoManager()
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    // Isolate text-typing undo from the window's shared NSUndoManager so deallocating
    // this transient editor never leaves dangling _undoRedoTextOperation: targets.
    override var undoManager: UndoManager? { localUndoManager }

    func clearLocalUndo() {
        localUndoManager.removeAllActions()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            if event.modifierFlags.contains(.shift) {
                super.keyDown(with: event)
            } else {
                onCommit?()
            }
            return
        }
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class PassthroughTintView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
