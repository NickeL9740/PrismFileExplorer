import AppKit
import CoreGraphics
import Foundation
import PDFKit

enum EditorTool: String, CaseIterable {
    case select
    case highlight
    case underline
    case strikeout
    case pen
    case marker
    case rect
    case ellipse
    case arrow
    case line
    case text
    case editText
    case note
    case signature
    case redact
    case eraser

    var titleKey: String { "tool.\(rawValue)" }
    var tipKey: String { "tool.\(rawValue).tip" }

    var symbolName: String {
        switch self {
        case .select: return "cursorarrow"
        case .highlight: return "highlighter"
        case .underline: return "underline"
        case .strikeout: return "strikethrough"
        case .pen: return "pencil.tip"
        case .marker: return "scribble.variable"
        case .rect: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .text: return "textformat"
        case .editText: return "character.cursor.ibeam"
        case .note: return "note.text"
        case .signature: return "signature"
        case .redact: return "rectangle.fill"
        case .eraser: return "eraser"
        }
    }

    var shortcutChar: String {
        switch self {
        case .select: return "v"
        case .highlight: return "h"
        case .underline: return "u"
        case .strikeout: return "s"
        case .pen: return "p"
        case .marker: return "m"
        case .rect: return "r"
        case .ellipse: return "o"
        case .arrow: return "a"
        case .line: return "l"
        case .text: return "t"
        case .editText: return "i"
        case .note: return "n"
        case .signature: return "g"
        case .redact: return "x"
        case .eraser: return "e"
        }
    }

    var showsColorPicker: Bool {
        switch self {
        case .select, .eraser, .redact, .signature: return false
        default: return true
        }
    }

    var showsStrokeWidth: Bool {
        switch self {
        case .pen, .marker, .rect, .ellipse, .arrow, .line: return true
        default: return false
        }
    }

    var showsOpacity: Bool {
        switch self {
        case .highlight, .pen, .marker, .rect, .ellipse, .arrow, .line: return true
        default: return false
        }
    }

    var showsFontSize: Bool {
        self == .text || self == .editText
    }

    var showsEditTextControls: Bool {
        self == .editText
    }

    var showsFillToggle: Bool {
        self == .rect || self == .ellipse
    }
}

enum ReadingTint: Int, CaseIterable {
    case original = 0
    case sepia = 1
    case night = 2
}

struct MatchedTextStyle {
    var font: NSFont
    var exactFontName: String? = nil
    var fontFamily: String
    var fontSize: CGFloat
    var isBold: Bool
    var isItalic: Bool
    var textColor: NSColor
    var backgroundColor: NSColor
}

struct ToolStyleState {
    var color: NSColor = NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.16, alpha: 1.0)
    var strokeWidth: CGFloat = 3.0
    var opacity: CGFloat = 1.0
    var fontSize: CGFloat = 15.0
    var fontFamily: String = "PingFang SC"
    var exactFontName: String? = nil
    var isBold: Bool = false
    var isItalic: Bool = false
    var editBackgroundColor: NSColor = .white
    var shapeFilled: Bool = false
    var activeSignature: NSImage? = nil

    static let swatches: [NSColor] = [
        NSColor(calibratedRed: 0.99, green: 0.84, blue: 0.22, alpha: 1.0), // Yellow
        NSColor(calibratedRed: 0.30, green: 0.82, blue: 0.45, alpha: 1.0), // Green
        NSColor(calibratedRed: 0.22, green: 0.56, blue: 0.98, alpha: 1.0), // Blue
        NSColor(calibratedRed: 0.95, green: 0.36, blue: 0.56, alpha: 1.0), // Pink
        NSColor(calibratedRed: 0.92, green: 0.24, blue: 0.20, alpha: 1.0), // Red
        NSColor(calibratedRed: 0.96, green: 0.54, blue: 0.14, alpha: 1.0), // Orange
        NSColor(calibratedRed: 0.12, green: 0.12, blue: 0.14, alpha: 1.0), // Ink Black
        NSColor(calibratedRed: 1.00, green: 1.00, blue: 1.00, alpha: 1.0)  // White
    ]

    mutating func applyDefaults(for tool: EditorTool) {
        switch tool {
        case .highlight:
            color = Self.swatches[0]
            opacity = 0.45
        case .underline:
            color = Self.swatches[4]
            opacity = 1.0
        case .strikeout:
            color = Self.swatches[4]
            opacity = 1.0
        case .pen:
            color = Self.swatches[6]
            strokeWidth = 2.5
            opacity = 1.0
        case .marker:
            color = Self.swatches[0]
            strokeWidth = 14.0
            opacity = 0.38
        case .rect, .ellipse, .arrow, .line:
            color = Self.swatches[4]
            strokeWidth = 2.5
            opacity = 1.0
        case .text, .editText:
            color = Self.swatches[6]
            opacity = 1.0
        case .note:
            color = Self.swatches[0]
            opacity = 1.0
        case .redact:
            color = .black
            opacity = 1.0
        default:
            break
        }
    }
}

/// Custom stamp annotation that renders an arbitrary NSImage (used for Signatures) cleanly inside PDFKit
/// and survives save by drawing directly into the CGContext.
final class ImageStampAnnotation: PDFAnnotation {
    var stampImage: NSImage?

    init(bounds: CGRect, image: NSImage) {
        self.stampImage = image
        super.init(bounds: bounds, forType: .stamp, withProperties: nil)
        self.contents = "PrismSignatureStamp"
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let image = stampImage,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            super.draw(with: box, in: context)
            return
        }
        context.saveGState()
        context.interpolationQuality = .high
        context.draw(cgImage, in: self.bounds)
        context.restoreGState()
    }
}

/// Custom FreeText annotation that draws with exact macOS NSFont / CJK weights, synthetic italic,
/// exact foreground color, and opaque paper background directly into CGContext (bypassing PDFKit's
/// FreeText standard-14 font fallback) while still baking a vector /AP appearance stream on save.
final class StyledTextOverlayAnnotation: PDFAnnotation {
    var overlayFont: NSFont
    var overlayExactFontName: String?
    var overlayTextColor: NSColor
    var overlayBackgroundColor: NSColor
    var overlayIsItalic: Bool

    init(bounds: CGRect, text: String, font: NSFont, exactFontName: String?, textColor: NSColor, backgroundColor: NSColor, isItalic: Bool) {
        self.overlayFont = font
        self.overlayExactFontName = exactFontName
        self.overlayTextColor = textColor
        self.overlayBackgroundColor = backgroundColor
        self.overlayIsItalic = isItalic
        super.init(bounds: bounds, forType: .freeText, withProperties: nil)
        self.contents = text
        self.font = font
        self.fontColor = textColor
        self.color = backgroundColor
        let border = PDFBorder()
        border.lineWidth = 0
        self.border = border
    }

    required init?(coder: NSCoder) {
        self.overlayFont = NSFont.systemFont(ofSize: 15)
        self.overlayExactFontName = nil
        self.overlayTextColor = .black
        self.overlayBackgroundColor = .white
        self.overlayIsItalic = false
        super.init(coder: coder)
    }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        context.setFillColor(overlayBackgroundColor.cgColor)
        context.fill(self.bounds)

        let text = self.contents ?? ""
        if !text.isEmpty {
            context.translateBy(x: self.bounds.minX, y: self.bounds.maxY)
            context.scaleBy(x: 1.0, y: -1.0)
            let nsCtx = NSGraphicsContext(cgContext: context, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx

            var attrs: [NSAttributedString.Key: Any] = [
                .font: overlayFont,
                .foregroundColor: overlayTextColor
            ]
            if overlayIsItalic && !overlayFont.fontDescriptor.symbolicTraits.contains(.italic) {
                attrs[.obliqueness] = NSNumber(value: 0.22)
            }
            let attrStr = NSAttributedString(string: text, attributes: attrs)
            let drawWidth = max(4.0, self.bounds.width - 4.0)
            let measured = attrStr.boundingRect(
                with: NSSize(width: drawWidth, height: 1000),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let isSingleLine = !text.contains("\n") && measured.height <= overlayFont.pointSize * 1.65
            let topPad: CGFloat = isSingleLine ? max(0.0, (self.bounds.height - measured.height) * 0.45) : 1.0
            attrStr.draw(in: CGRect(x: 2.0, y: topPad, width: drawWidth, height: max(4.0, self.bounds.height - topPad)))

            NSGraphicsContext.restoreGraphicsState()
        }
        context.restoreGState()
    }
}

struct SavedSignature: Identifiable {
    let id: String
    let url: URL
    let image: NSImage
}

@MainActor
final class SignatureStore {
    static let shared = SignatureStore()

    private let folderURL: URL

    private init() {
        let fm = FileManager.default
        let dataRoot: URL
        if let envDir = ProcessInfo.processInfo.environment["PRISM_ADDON_DATA_DIR"], !envDir.isEmpty {
            dataRoot = URL(fileURLWithPath: envDir, isDirectory: true)
        } else {
            let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            dataRoot = base.appendingPathComponent("Prism/PluginData/com.nickel9740.prism-pdf-studio", isDirectory: true)
        }
        folderURL = dataRoot.appendingPathComponent("signatures", isDirectory: true)
        try? fm.createDirectory(at: folderURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        // One-time non-destructive migration from legacy Application Support/PrismPDFStudio/signatures
        if let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let legacyDir = base.appendingPathComponent("PrismPDFStudio/signatures", isDirectory: true)
            let currentItems = (try? fm.contentsOfDirectory(atPath: folderURL.path)) ?? []
            if currentItems.isEmpty,
               let legacyFiles = try? fm.contentsOfDirectory(at: legacyDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for src in legacyFiles where src.pathExtension.lowercased() == "png" {
                    let dst = folderURL.appendingPathComponent(src.lastPathComponent)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: src, to: dst)
                        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
                    }
                }
            }
        }
    }

    func loadAll() -> [SavedSignature] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return files
            .filter { $0.pathExtension.lowercased() == "png" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .compactMap { url in
                guard let img = NSImage(contentsOf: url) else { return nil }
                return SavedSignature(id: url.deletingPathExtension().lastPathComponent, url: url, image: img)
            }
    }

    @discardableResult
    func save(image: NSImage) -> SavedSignature? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            return nil
        }
        let id = "sig_\(Int(Date().timeIntervalSince1970 * 1000))"
        let url = folderURL.appendingPathComponent("\(id).png")
        do {
            try png.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return SavedSignature(id: id, url: url, image: image)
        } catch {
            return nil
        }
    }

    func delete(_ sig: SavedSignature) {
        try? FileManager.default.removeItem(at: sig.url)
    }
}

@MainActor
final class BookmarkStore {
    static let shared = BookmarkStore()
    private let suite = UserDefaults(suiteName: "com.nickel9740.prism-pdf-studio")

    private func key(for url: URL?) -> String {
        "bookmarks::\(url?.path ?? "__untitled__")"
    }

    func bookmarks(for url: URL?) -> [Int] {
        let arr = suite?.array(forKey: key(for: url)) as? [Int] ?? []
        return Array(Set(arr)).sorted()
    }

    func toggle(pageIndex: Int, for url: URL?) -> [Int] {
        var list = bookmarks(for: url)
        if let idx = list.firstIndex(of: pageIndex) {
            list.remove(at: idx)
        } else {
            list.append(pageIndex)
            list.sort()
        }
        suite?.set(list, forKey: key(for: url))
        return list
    }
}

enum PDFHelpers {
    /// Creates a clean blank A4 PDFPage (595 x 842 pt)
    static func makeBlankPage(size: CGSize = CGSize(width: 595, height: 842)) -> PDFPage? {
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return nil
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor.white)
        ctx.fill(mediaBox)
        ctx.endPDFPage()
        ctx.closePDF()
        guard let doc = PDFDocument(data: data as Data), let page = doc.page(at: 0) else {
            return nil
        }
        return page
    }

    /// Creates a PDFPage from an NSImage preserving aspect ratio cleanly
    static func makePage(from image: NSImage) -> PDFPage? {
        return PDFPage(image: image)
    }

    /// Parses page ranges like "1-3, 5, 8-10" (1-based) into sorted unique 0-based indices
    static func parsePageRanges(_ raw: String, pageCount: Int) -> [Int] {
        guard pageCount > 0 else { return [] }
        var result = Set<Int>()
        let parts = raw.replacingOccurrences(of: "，", with: ",")
            .split(separator: ",")
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("-") {
                let bounds = trimmed.split(separator: "-").map { $0.trimmingCharacters(in: .whitespaces) }
                if bounds.count == 2, let start = Int(bounds[0]), let end = Int(bounds[1]) {
                    let lo = max(1, min(start, end))
                    let hi = min(pageCount, max(start, end))
                    if lo <= hi {
                        for p in lo...hi { result.insert(p - 1) }
                    }
                }
            } else if let single = Int(trimmed), single >= 1, single <= pageCount {
                result.insert(single - 1)
            }
        }
        return result.sorted()
    }

    /// Renders a PDFPage (including all annotations & custom ImageStampAnnotations) into a high-res CGImage
    static func renderPageToCGImage(_ page: PDFPage, scale: CGFloat = 2.0) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        let width = max(1, Int(bounds.width * scale))
        let height = max(1, Int(bounds.height * scale))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor.white)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }

    /// Flattens an entire PDFDocument (burns all annotations, signatures, redactions into page content)
    /// Optionally compresses via JPEG rasterization when `jpegQuality` is provided.
    static func flattenDocument(_ document: PDFDocument, scale: CGFloat = 2.0, jpegQuality: CGFloat? = nil) -> Data? {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            return nil
        }

        for i in 0..<document.pageCount {
            guard let page = document.page(at: i) else { continue }
            var mediaBox = page.bounds(for: .mediaBox)
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size)
            ]
            ctx.beginPDFPage(pageInfo as CFDictionary)
            if let q = jpegQuality {
                if let img = renderPageToCGImage(page, scale: scale) {
                    let rep = NSBitmapImageRep(cgImage: img)
                    if let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: q]),
                       let provider = CGDataProvider(data: jpegData as CFData),
                       let decoded = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
                        ctx.draw(decoded, in: mediaBox)
                    } else {
                        ctx.draw(img, in: mediaBox)
                    }
                }
            } else {
                // Vector-preserving flatten (draws PDF page + annotations cleanly into PDF context)
                ctx.setFillColor(CGColor.white)
                ctx.fill(mediaBox)
                page.draw(with: .mediaBox, to: ctx)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    /// Rasterizes a single page (used for irreversible Redaction scrubbing so underlying text is truly gone)
    static func rasterizeSinglePage(_ page: PDFPage, scale: CGFloat = 2.2) -> PDFPage? {
        guard let cgImg = renderPageToCGImage(page, scale: scale) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        let data = NSMutableData()
        var mediaBox = bounds
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return nil
        }
        ctx.beginPDFPage(nil)
        ctx.draw(cgImg, in: mediaBox)
        ctx.endPDFPage()
        ctx.closePDF()
        return PDFDocument(data: data as Data)?.page(at: 0)
    }

    static func formattedFileSize(url: URL?) -> String {
        guard let url = url,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64 else {
            return "—"
        }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    // MARK: - Smart Existing Text Style Matching (Font, Size, Weight, Color, Paper Background)
    static func makeFont(family: String, size: CGFloat, bold: Bool, italic: Bool, exactName: String? = nil) -> NSFont {
        let clampedSize = max(6.0, min(144.0, size))
        let fm = NSFontManager.shared

        if let exact = exactName, !exact.isEmpty, let exactFont = NSFont(name: exact, size: clampedSize) {
            return exactFont
        }

        // Reliable macOS CJK PostScript faces before generic NSFontManager lookup
        if family == "PingFang SC" {
            let ps = bold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
            if let f = NSFont(name: ps, size: clampedSize) { return f }
        } else if family == "Songti SC" {
            let ps = bold ? "STSongti-SC-Bold" : "STSongti-SC-Regular"
            if let f = NSFont(name: ps, size: clampedSize) { return f }
        } else if family == "Heiti SC" {
            let ps = bold ? "STHeitiSC-Medium" : "STHeitiSC-Light"
            if let f = NSFont(name: ps, size: clampedSize) { return f }
        } else if family == "Kaiti SC" {
            let ps = bold ? "STKaitiSC-Bold" : "STKaiti"
            if let f = NSFont(name: ps, size: clampedSize) ?? NSFont(name: "STKaiti", size: clampedSize) { return f }
        }

        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        let weight = bold ? 9 : 5

        if let f = fm.font(withFamily: family, traits: traits, weight: weight, size: clampedSize) {
            return f
        }
        if let direct = NSFont(name: family, size: clampedSize) {
            var adjusted = direct
            if bold { adjusted = fm.convert(adjusted, toHaveTrait: .boldFontMask) }
            if italic { adjusted = fm.convert(adjusted, toHaveTrait: .italicFontMask) }
            return adjusted
        }
        var fallback = NSFont.systemFont(ofSize: clampedSize, weight: bold ? .bold : .regular)
        if italic { fallback = fm.convert(fallback, toHaveTrait: .italicFontMask) }
        return fallback
    }

    static func extractMatchedStyle(from selection: PDFSelection, on page: PDFPage) -> MatchedTextStyle {
        let bounds = selection.bounds(for: page)
        let rawText = selection.string ?? ""
        let hasCJK = rawText.unicodeScalars.contains { ($0.value >= 0x4E00 && $0.value <= 0x9FFF) || ($0.value >= 0x3000 && $0.value <= 0x30FF) }
        var detectedFont: NSFont? = nil
        var detectedColor: NSColor? = nil

        if let attr = selection.attributedString, attr.length > 0 {
            var fontCounts: [String: (NSFont, Int)] = [:]
            var colorCounts: [NSColor: Int] = [:]
            attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length), options: []) { dict, range, _ in
                if let f = dict[.font] as? NSFont {
                    let key = "\(f.fontName)@\(Int(round(f.pointSize * 10)))"
                    let prev = fontCounts[key]?.1 ?? 0
                    fontCounts[key] = (f, prev + range.length)
                }
                if let c = dict[.foregroundColor] as? NSColor,
                   let rgb = c.usingColorSpace(.deviceRGB),
                   rgb.alphaComponent > 0.1 {
                    colorCounts[rgb, default: 0] += range.length
                }
            }
            detectedFont = fontCounts.values.max(by: { $0.1 < $1.1 })?.0
            detectedColor = colorCounts.max(by: { $0.value < $1.value })?.key
        }

        let sampled = sampleTextAndBackgroundColors(in: bounds, on: page)
        let bgColor = sampled.background
        // Always prefer the actual rendered pixel foreground color over attributedString's
        // foregroundColor, because invisible OCR text layers frequently carry bogus debug colors (e.g. pure red).
        let textColor = sampled.hasInk ? sampled.foreground : (detectedColor ?? sampled.foreground)

        // Strip 6-char PDF subset prefix (e.g. "ABCDEF+PingFangSC-Semibold" -> "PingFangSC-Semibold")
        var rawName = detectedFont?.fontName ?? ""
        if let plusIdx = rawName.firstIndex(of: "+"), rawName.distance(from: rawName.startIndex, to: plusIdx) == 6 {
            rawName = String(rawName[rawName.index(after: plusIdx)...])
        }
        let lowerName = rawName.lowercased()
        let traits = detectedFont?.fontDescriptor.symbolicTraits ?? []

        let nameHasWeight = lowerName.contains("bold") || lowerName.contains("semibold") || lowerName.contains("demi") || lowerName.contains("heavy") || lowerName.contains("black") || lowerName.contains("medium") || lowerName.contains("-w6") || lowerName.contains("-w7") || lowerName.contains("-w8")
        let isGenericFallback = rawName.isEmpty || (hasCJK && (lowerName.hasPrefix("helvetica") || lowerName.hasPrefix("arial") || lowerName.hasPrefix("times")))
        let isBold = traits.contains(.bold) || nameHasWeight || (isGenericFallback && sampled.inkDensity > 0.27)
        let isItalic = traits.contains(.italic) || lowerName.contains("italic") || lowerName.contains("oblique")

        let rawSize = detectedFont?.pointSize ?? 0
        let isSingleLine = !rawText.trimmingCharacters(in: .whitespacesAndNewlines).contains("\n")
        let estimatedSize = max(8.0, min(96.0, round(bounds.height * 0.78 * 2.0) / 2.0))
        let sizeLooksPlausible: Bool
        if rawSize < 5.0 || rawSize > 144.0 {
            sizeLooksPlausible = false
        } else if isSingleLine && bounds.height > 6.0 {
            sizeLooksPlausible = (rawSize >= bounds.height * 0.42 && rawSize <= bounds.height * 1.40)
        } else {
            sizeLooksPlausible = true
        }
        let finalSize: CGFloat = sizeLooksPlausible ? round(rawSize * 2.0) / 2.0 : estimatedSize

        let exactInstalledName: String?
        if !isGenericFallback, !rawName.isEmpty, NSFont(name: rawName, size: finalSize) != nil {
            exactInstalledName = rawName
        } else {
            exactInstalledName = nil
        }

        let family = resolveFriendlyFontFamily(rawFont: detectedFont, strippedName: rawName, text: rawText)
        let resolvedFont = makeFont(family: family, size: finalSize, bold: isBold, italic: isItalic, exactName: exactInstalledName)

        return MatchedTextStyle(
            font: resolvedFont,
            exactFontName: exactInstalledName,
            fontFamily: family,
            fontSize: finalSize,
            isBold: isBold,
            isItalic: isItalic,
            textColor: textColor,
            backgroundColor: bgColor
        )
    }

    private static func resolveFriendlyFontFamily(rawFont: NSFont?, strippedName: String, text: String) -> String {
        let lower = strippedName.lowercased()
        let hasCJK = text.unicodeScalars.contains { ($0.value >= 0x4E00 && $0.value <= 0x9FFF) || ($0.value >= 0x3000 && $0.value <= 0x30FF) }

        if lower.contains("pingfang") { return "PingFang SC" }
        if lower.contains("song") || lower.contains("simsun") || lower.contains("ming") || (lower.contains("serif") && hasCJK) { return "Songti SC" }
        if lower.contains("kai") || lower.contains("stkaiti") { return "Kaiti SC" }
        if lower.contains("stheiti") || lower.contains("simhei") { return "Heiti SC" }
        if lower.contains("hei") || lower.contains("yahei") || lower.contains("notosanscjk") || lower.contains("sourcehansans") || lower.contains("hiragino") { return "PingFang SC" }
        if hasCJK && (lower.contains("helvetica") || lower.contains("arial") || lower.isEmpty) { return "PingFang SC" }
        if hasCJK && (lower.contains("times") || lower.contains("georgia")) { return "Songti SC" }
        if lower.contains("times") { return "Times New Roman" }
        if lower.contains("georgia") { return "Georgia" }
        if lower.contains("arial") { return "Arial" }
        if lower.contains("helvetica") { return "Helvetica Neue" }
        if lower.contains("courier") || lower.contains("menlo") || lower.contains("mono") || lower.contains("consolas") { return "Menlo" }

        if let fam = rawFont?.familyName, !fam.isEmpty, !fam.hasPrefix("."),
           NSFontManager.shared.availableFontFamilies.contains(fam) {
            return fam
        }
        return hasCJK ? "PingFang SC" : "Helvetica Neue"
    }

    private static func sampleTextAndBackgroundColors(in bounds: CGRect, on page: PDFPage) -> (foreground: NSColor, background: NSColor, inkDensity: Double, hasInk: Bool) {
        let pad: CGFloat = 4.0
        let cropRect = bounds.insetBy(dx: -pad, dy: -pad)
        let scale: CGFloat = 2.0
        let w = max(8, min(600, Int(ceil(cropRect.width * scale))))
        let h = max(8, min(240, Int(ceil(cropRect.height * scale))))
        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 255, count: bytesPerRow * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (NSColor.black, NSColor.white, 0.0, false)
        }
        ctx.setFillColor(CGColor.white)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -cropRect.origin.x, y: -cropRect.origin.y)
        page.draw(with: .mediaBox, to: ctx)

        // Sample border pixels (3px ring around crop) for median background color
        var brs: [UInt8] = [], bgs: [UInt8] = [], bbs: [UInt8] = []
        for y in 0..<h {
            for x in 0..<w {
                if x < 3 || x >= w - 3 || y < 3 || y >= h - 3 {
                    let off = (y * w + x) * 4
                    brs.append(pixels[off])
                    bgs.append(pixels[off + 1])
                    bbs.append(pixels[off + 2])
                }
            }
        }
        brs.sort(); bgs.sort(); bbs.sort()
        let bgR = brs.isEmpty ? 255 : Int(brs[brs.count / 2])
        let bgG = bgs.isEmpty ? 255 : Int(bgs[bgs.count / 2])
        let bgB = bbs.isEmpty ? 255 : Int(bbs[bbs.count / 2])
        let bgColor = NSColor(calibratedRed: CGFloat(bgR) / 255.0, green: CGFloat(bgG) / 255.0, blue: CGFloat(bgB) / 255.0, alpha: 1.0)

        // Find interior pixels with highest color distance from background + ink density
        var candidates: [(dist: Int, r: Int, g: Int, b: Int)] = []
        let insetX = min(w / 4, Int(pad * scale))
        let insetY = min(h / 4, Int(pad * scale))
        var interiorCount = 0
        if w > insetX * 2 && h > insetY * 2 {
            for y in insetY..<(h - insetY) {
                for x in insetX..<(w - insetX) {
                    interiorCount += 1
                    let off = (y * w + x) * 4
                    let r = Int(pixels[off]), g = Int(pixels[off + 1]), b = Int(pixels[off + 2])
                    let dist = abs(r - bgR) + abs(g - bgG) + abs(b - bgB)
                    if dist > 60 {
                        candidates.append((dist, r, g, b))
                    }
                }
            }
        }
        let inkDensity = interiorCount > 0 ? Double(candidates.count) / Double(interiorCount) : 0.0
        let fgColor: NSColor
        let hasInk = !candidates.isEmpty
        if hasInk {
            candidates.sort { $0.dist > $1.dist }
            let topN = max(1, min(candidates.count, candidates.count / 5))
            var rs: [Int] = [], gs: [Int] = [], bs: [Int] = []
            rs.reserveCapacity(topN); gs.reserveCapacity(topN); bs.reserveCapacity(topN)
            for i in 0..<topN {
                rs.append(candidates[i].r); gs.append(candidates[i].g); bs.append(candidates[i].b)
            }
            rs.sort(); gs.sort(); bs.sort()
            let medR = rs[rs.count / 2]
            let medG = gs[gs.count / 2]
            let medB = bs[bs.count / 2]
            fgColor = NSColor(calibratedRed: CGFloat(medR) / 255.0, green: CGFloat(medG) / 255.0, blue: CGFloat(medB) / 255.0, alpha: 1.0)
        } else {
            let bgLum = (bgR * 299 + bgG * 587 + bgB * 114) / 1000
            fgColor = bgLum < 128 ? NSColor.white : NSColor(calibratedWhite: 0.1, alpha: 1.0)
        }
        return (fgColor, bgColor, inkDensity, hasInk)
    }
}
