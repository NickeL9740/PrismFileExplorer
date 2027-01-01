import AppKit

@MainActor
final class SignatureCanvasView: NSView {
    private var strokes: [[CGPoint]] = []
    private var currentStroke: [CGPoint] = []
    var inkColor: NSColor = NSColor(calibratedWhite: 0.08, alpha: 1.0) {
        didSet { needsDisplay = true }
    }
    var strokeWidth: CGFloat = 3.2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.cornerRadius = 10
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.borderWidth = 1
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    var isEmpty: Bool {
        strokes.isEmpty && currentStroke.isEmpty
    }

    func clear() {
        strokes.removeAll()
        currentStroke.removeAll()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        currentStroke = [pt]
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let last = currentStroke.last, hypot(pt.x - last.x, pt.y - last.y) < 1.2 {
            return
        }
        currentStroke.append(pt)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if !currentStroke.isEmpty {
            strokes.append(currentStroke)
            currentStroke.removeAll()
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // Subtle baseline guide
        let guideY: CGFloat = 42
        let guide = NSBezierPath()
        guide.move(to: CGPoint(x: 28, y: guideY))
        guide.line(to: CGPoint(x: bounds.width - 28, y: guideY))
        let dash: [CGFloat] = [4, 4]
        guide.setLineDash(dash, count: 2, phase: 0)
        NSColor.black.withAlphaComponent(0.14).setStroke()
        guide.lineWidth = 1
        guide.stroke()

        inkColor.setStroke()
        for stroke in strokes {
            drawSmoothed(stroke)
        }
        if !currentStroke.isEmpty {
            drawSmoothed(currentStroke)
        }
    }

    private func drawSmoothed(_ pts: [CGPoint]) {
        let path = NSBezierPath()
        path.lineWidth = strokeWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        guard let first = pts.first else { return }
        if pts.count == 1 {
            path.move(to: first)
            path.line(to: CGPoint(x: first.x + 0.5, y: first.y + 0.5))
        } else if pts.count == 2 {
            path.move(to: first)
            path.line(to: pts[1])
        } else {
            path.move(to: first)
            for i in 1..<(pts.count - 1) {
                let p0 = pts[i]
                let p1 = pts[i + 1]
                let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
                path.curve(to: mid, controlPoint1: p0, controlPoint2: p0)
            }
            if let last = pts.last { path.line(to: last) }
        }
        path.stroke()
    }

    /// Exports a tightly cropped transparent high-res PNG-ready NSImage of the signature
    func renderTransparentImage() -> NSImage? {
        let allPoints = strokes.flatMap { $0 }
        guard !allPoints.isEmpty else { return nil }

        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for pt in allPoints {
            minX = min(minX, pt.x)
            minY = min(minY, pt.y)
            maxX = max(maxX, pt.x)
            maxY = max(maxY, pt.y)
        }

        let pad: CGFloat = 14
        let cropRect = CGRect(
            x: minX - pad,
            y: minY - pad,
            width: max(40, (maxX - minX) + pad * 2),
            height: max(24, (maxY - minY) + pad * 2)
        )

        let scale: CGFloat = 3.0
        let pxW = Int(cropRect.width * scale)
        let pxH = Int(cropRect.height * scale)

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }

        rep.size = cropRect.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

        let transform = NSAffineTransform()
        transform.translateX(by: -cropRect.origin.x, yBy: -cropRect.origin.y)
        transform.concat()

        inkColor.setStroke()
        for stroke in strokes {
            drawSmoothed(stroke)
        }
        NSGraphicsContext.restoreGraphicsState()

        let img = NSImage(size: cropRect.size)
        img.addRepresentation(rep)
        return img
    }
}

@MainActor
final class SignatureSheetController: NSWindowController {
    private let canvas = SignatureCanvasView(frame: .zero)
    private let savedStack = NSStackView()
    private var savedSignatures: [SavedSignature] = []
    private var onSelect: (NSImage) -> Void

    init(onSelect: @escaping (NSImage) -> Void) {
        self.onSelect = onSelect
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 390),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = LocalizationManager.shared.t("dlg.sign.title")
        super.init(window: win)
        buildUI()
        reloadSaved()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let L = LocalizationManager.shared

        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        // Top hint + ink color buttons
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8

        let hintLabel = NSTextField(labelWithString: L.t("dlg.sign.hint"))
        hintLabel.font = .systemFont(ofSize: 12.5)
        hintLabel.textColor = .secondaryLabelColor
        headerRow.addArrangedSubview(hintLabel)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerRow.addArrangedSubview(spacer)

        let inkColors: [(String, NSColor)] = [
            ("Black", NSColor(calibratedWhite: 0.08, alpha: 1.0)),
            ("Blue", NSColor(calibratedRed: 0.08, green: 0.25, blue: 0.72, alpha: 1.0)),
            ("Red", NSColor(calibratedRed: 0.78, green: 0.14, blue: 0.14, alpha: 1.0))
        ]
        for (idx, (_, color)) in inkColors.enumerated() {
            let dot = NSButton(title: "", target: self, action: #selector(pickInkColor(_:)))
            dot.tag = idx
            dot.isBordered = false
            dot.wantsLayer = true
            dot.layer?.backgroundColor = color.cgColor
            dot.layer?.cornerRadius = 9
            dot.layer?.borderWidth = 1.5
            dot.layer?.borderColor = NSColor.separatorColor.cgColor
            dot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 18),
                dot.heightAnchor.constraint(equalToConstant: 18)
            ])
            headerRow.addArrangedSubview(dot)
        }
        root.addArrangedSubview(headerRow)

        // Drawing canvas
        canvas.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            canvas.heightAnchor.constraint(equalToConstant: 170)
        ])
        root.addArrangedSubview(canvas)

        // Saved signatures strip
        let savedLabel = NSTextField(labelWithString: L.t("dlg.sign.saved"))
        savedLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        savedLabel.textColor = .secondaryLabelColor
        root.addArrangedSubview(savedLabel)

        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.heightAnchor.constraint(equalToConstant: 66)
        ])

        savedStack.orientation = .horizontal
        savedStack.spacing = 10
        savedStack.edgeInsets = NSEdgeInsets(top: 4, left: 2, bottom: 4, right: 2)
        savedStack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = savedStack
        root.addArrangedSubview(scroll)

        // Action buttons
        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.spacing = 10

        let clearBtn = NSButton(title: L.t("dlg.clear"), target: self, action: #selector(clearCanvas))
        clearBtn.bezelStyle = .rounded
        footer.addArrangedSubview(clearBtn)

        let fSpacer = NSView()
        fSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footer.addArrangedSubview(fSpacer)

        let cancelBtn = NSButton(title: L.t("dlg.cancel"), target: self, action: #selector(cancelSheet))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"
        footer.addArrangedSubview(cancelBtn)

        let useBtn = NSButton(title: L.t("dlg.sign.use"), target: self, action: #selector(saveAndUse))
        useBtn.bezelStyle = .rounded
        useBtn.keyEquivalent = "\r"
        useBtn.contentTintColor = .controlAccentColor
        footer.addArrangedSubview(useBtn)

        root.addArrangedSubview(footer)
    }

    private func reloadSaved() {
        savedSignatures = SignatureStore.shared.loadAll()
        savedStack.arrangedSubviews.forEach {
            savedStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        for (idx, sig) in savedSignatures.enumerated() {
            let card = NSView()
            card.wantsLayer = true
            card.layer?.backgroundColor = NSColor.white.cgColor
            card.layer?.cornerRadius = 7
            card.layer?.borderWidth = 1
            card.layer?.borderColor = NSColor.separatorColor.cgColor
            card.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                card.widthAnchor.constraint(equalToConstant: 112),
                card.heightAnchor.constraint(equalToConstant: 54)
            ])

            let btn = NSButton(image: sig.image, target: self, action: #selector(selectSaved(_:)))
            btn.tag = idx
            btn.imageScaling = .scaleProportionallyDown
            btn.isBordered = false
            btn.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(btn)

            let del = NSButton(title: "×", target: self, action: #selector(deleteSaved(_:)))
            del.tag = idx
            del.isBordered = false
            del.font = .systemFont(ofSize: 12, weight: .bold)
            del.contentTintColor = .secondaryLabelColor
            del.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(del)

            NSLayoutConstraint.activate([
                btn.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 6),
                btn.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
                btn.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
                btn.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -4),
                del.topAnchor.constraint(equalTo: card.topAnchor, constant: 2),
                del.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -3),
                del.widthAnchor.constraint(equalToConstant: 16),
                del.heightAnchor.constraint(equalToConstant: 16)
            ])

            savedStack.addArrangedSubview(card)
        }
    }

    @objc private func pickInkColor(_ sender: NSButton) {
        switch sender.tag {
        case 0: canvas.inkColor = NSColor(calibratedWhite: 0.08, alpha: 1.0)
        case 1: canvas.inkColor = NSColor(calibratedRed: 0.08, green: 0.25, blue: 0.72, alpha: 1.0)
        case 2: canvas.inkColor = NSColor(calibratedRed: 0.78, green: 0.14, blue: 0.14, alpha: 1.0)
        default: break
        }
    }

    @objc private func clearCanvas() {
        canvas.clear()
    }

    @objc private func selectSaved(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < savedSignatures.count else { return }
        let img = savedSignatures[sender.tag].image
        closeSheet()
        onSelect(img)
    }

    @objc private func deleteSaved(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < savedSignatures.count else { return }
        SignatureStore.shared.delete(savedSignatures[sender.tag])
        reloadSaved()
    }

    @objc private func saveAndUse() {
        if let img = canvas.renderTransparentImage() {
            SignatureStore.shared.save(image: img)
            closeSheet()
            onSelect(img)
        } else if let first = savedSignatures.first {
            closeSheet()
            onSelect(first.image)
        } else {
            closeSheet()
        }
    }

    @objc private func cancelSheet() {
        closeSheet()
    }

    private func closeSheet() {
        if let win = window, let parent = win.sheetParent {
            parent.endSheet(win)
        } else {
            window?.close()
        }
    }
}
