import AppKit
import CryptoKit
import Foundation
import PDFKit
import PrismCore

public struct PDFDocumentSummary: Sendable, Equatable {
    public let pageCount: Int
    public let isEncrypted: Bool
    public let annotationCount: Int
    public let paperSizeLabel: String
    public let title: String
    public let author: String
    public let pdfVersion: String
    public let firstPageExcerpt: String
}

/// 进程内无头 PDF 元数据解析与首页高清渲染工具（前置 CloudGuard 防云盘水合）
public enum PDFHeadlessTools {
    public static func inspect(url: URL) -> PDFDocumentSummary? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        guard let doc = PDFDocument(url: url) else { return nil }
        let pageCount = doc.pageCount
        let isEncrypted = doc.isEncrypted || doc.isLocked
        let annCount = isEncrypted ? 0 : HeadlessCLI.countUserAnnotations(in: doc)
        let sizeLabel = doc.page(at: 0).map { HeadlessCLI.paperSizeLabel(for: $0) } ?? "—"
        let attrs = doc.documentAttributes ?? [:]
        let titleMeta = (attrs[PDFDocumentAttribute.titleAttribute] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let authorMeta = (attrs[PDFDocumentAttribute.authorAttribute] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var excerpt = ""
        if !isEncrypted, let firstPage = doc.page(at: 0), let rawText = firstPage.string {
            let cleaned = rawText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            excerpt = String(cleaned.prefix(400))
        }
        return PDFDocumentSummary(
            pageCount: pageCount,
            isEncrypted: isEncrypted,
            annotationCount: annCount,
            paperSizeLabel: sizeLabel,
            title: titleMeta,
            author: authorMeta,
            pdfVersion: "\(doc.majorVersion).\(doc.minorVersion)",
            firstPageExcerpt: excerpt
        )
    }

    public static func renderFirstPageThumbnail(url: URL, maxDimension: CGFloat = 512) -> NSImage? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        guard let doc = PDFDocument(url: url),
              !(doc.isEncrypted || doc.isLocked),
              let firstPage = doc.page(at: 0) else {
            return nil
        }
        let bounds = firstPage.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(maxDimension / max(bounds.width, bounds.height), 2.0)
        let targetSize = NSSize(width: max(1, round(bounds.width * scale)), height: max(1, round(bounds.height * scale)))
        return firstPage.thumbnail(of: targetSize, for: .mediaBox)
    }
}

enum HeadlessCLI {
    /// Checks if launched with `--preview` or `--column` and executes headlessly without starting NSApplication.
    /// Returns `true` if handled (caller should exit 0), `false` to proceed to GUI launch.
    static func handleIfNeeded() -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--preview") {
            runPreview()
            return true
        }
        if args.contains("--column") {
            runColumn()
            return true
        }
        return false
    }

    private static func isChineseLanguage(payload: [String: Any]) -> Bool {
        for key in ["language", "locale", "lang", "uiLanguage"] {
            if let v = payload[key] as? String, !v.isEmpty {
                let low = v.lowercased()
                if low.hasPrefix("zh") || low.contains("chinese") || low.contains("中文") { return true }
                if low.hasPrefix("en") || low.contains("english") { return false }
            }
        }
        if let defaults = UserDefaults(suiteName: "com.nickel9740.prism") {
            for key in ["appLanguage", "language", "uiLanguage", "locale", "selectedLanguage", "prismLanguage"] {
                if let v = defaults.string(forKey: key), !v.isEmpty {
                    let low = v.lowercased()
                    if low.hasPrefix("zh") || low.contains("chinese") { return true }
                    if low.hasPrefix("en") || low.contains("english") { return false }
                }
            }
        }
        let env = ProcessInfo.processInfo.environment
        for k in ["PRISM_LANGUAGE", "PRISM_LOCALE", "PRISM_LANG"] {
            if let v = env[k], !v.isEmpty {
                let low = v.lowercased()
                if low.hasPrefix("zh") { return true }
                if low.hasPrefix("en") { return false }
            }
        }
        if let sys = Locale.preferredLanguages.first?.lowercased() {
            return sys.hasPrefix("zh")
        }
        return true
    }

    private static func readStdinJSON() -> [String: Any] {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private static func writeStdoutJSON(_ dict: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
           let str = String(data: data, encoding: .utf8) {
            print(str)
            fflush(stdout)
        }
    }

    static func paperSizeLabel(for page: PDFPage) -> String {
        let box = page.bounds(for: .mediaBox)
        let wPt = min(box.width, box.height)
        let hPt = max(box.width, box.height)
        let wMm = Int(round(wPt * 25.4 / 72.0))
        let hMm = Int(round(hPt * 25.4 / 72.0))

        if abs(wMm - 210) <= 4 && abs(hMm - 297) <= 4 { return "A4" }
        if abs(wMm - 216) <= 4 && abs(hMm - 279) <= 4 { return "Letter" }
        if abs(wMm - 297) <= 5 && abs(hMm - 420) <= 5 { return "A3" }
        if abs(wMm - 148) <= 4 && abs(hMm - 210) <= 4 { return "A5" }
        if abs(wMm - 216) <= 4 && abs(hMm - 356) <= 5 { return "Legal" }
        return "\(wMm)×\(hMm)mm"
    }

    static func countUserAnnotations(in doc: PDFDocument) -> Int {
        var count = 0
        let limit = min(doc.pageCount, 120) // Fast cap for huge PDFs
        for i in 0..<limit {
            guard let page = doc.page(at: i) else { continue }
            for ann in page.annotations {
                let t = ann.type ?? ""
                if t != "Link" && t != "Widget" {
                    count += 1
                }
            }
        }
        return count
    }

    // MARK: - Preview Slot (`capabilities.preview`)
    private static func runPreview() {
        let payload = readStdinJSON()
        let zh = isChineseLanguage(payload: payload)

        let path = (payload["path"] as? String)
            ?? (payload["selected"] as? [String])?.first
            ?? ""

        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            writeStdoutJSON([
                "title": zh ? "PDF 工具" : "PDF Tools",
                "metadata": [],
                "text": zh ? "文件不存在或无法读取。" : "File not found or unreadable."
            ])
            return
        }

        let url = URL(fileURLWithPath: path)
        guard let doc = PDFDocument(url: url) else {
            writeStdoutJSON([
                "title": url.lastPathComponent,
                "metadata": [],
                "text": zh ? "无法解析此 PDF 文件。" : "Unable to parse this PDF document."
            ])
            return
        }

        let pageCount = doc.pageCount
        let isEncrypted = doc.isEncrypted || doc.isLocked
        let annCount = isEncrypted ? 0 : countUserAnnotations(in: doc)
        let sizeLabel = doc.page(at: 0).map { paperSizeLabel(for: $0) } ?? "—"
        let attrs = doc.documentAttributes ?? [:]
        let titleMeta = (attrs[PDFDocumentAttribute.titleAttribute] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let authorMeta = (attrs[PDFDocumentAttribute.authorAttribute] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fileSize = PDFHelpers.formattedFileSize(url: url)

        var metadata: [[String]] = [
            [zh ? "页数" : "Pages", "\(pageCount)"],
            [zh ? "纸张尺寸" : "Page Size", sizeLabel],
            [zh ? "批注数" : "Annotations", "\(annCount)"],
            [zh ? "文件大小" : "File Size", fileSize],
            [zh ? "PDF 版本" : "PDF Version", "\(doc.majorVersion).\(doc.minorVersion)"]
        ]
        if isEncrypted {
            metadata.append([zh ? "安全状态" : "Security", zh ? "已加密 🔒" : "Encrypted 🔒"])
        }
        if !authorMeta.isEmpty {
            metadata.append([zh ? "作者" : "Author", authorMeta])
        }

        // First page text snippet
        var excerpt = ""
        if isEncrypted {
            excerpt = zh ? "此 PDF 已受密码保护，右键使用 PDF 工具打开。" : "Password-protected PDF. Right-click to open in PDF Tools."
        } else if let firstPage = doc.page(at: 0), let rawText = firstPage.string {
            let cleaned = rawText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty {
                excerpt = zh ? "首页为纯图像/扫描件，可在 PDF 工具中使用离线 OCR 识别文字。" : "Page 1 appears to be a scanned image. Open in PDF Tools for offline OCR."
            } else {
                excerpt = String(cleaned.prefix(380))
                if cleaned.count > 380 { excerpt += "…" }
            }
        }

        // Render cover thumbnail into /tmp
        var result: [String: Any] = [
            "title": titleMeta.isEmpty ? url.lastPathComponent : titleMeta,
            "metadata": metadata,
            "text": excerpt
        ]

        if !isEncrypted, let firstPage = doc.page(at: 0),
           let cgImg = PDFHelpers.renderPageToCGImage(firstPage, scale: 1.5) {
            let rep = NSBitmapImageRep(cgImage: cgImg)
            if let png = rep.representation(using: .png, properties: [:]) {
                let hash = SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
                let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("prism_pdf_preview_\(hash).png")
                if (try? png.write(to: outURL, options: [.atomic])) != nil {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outURL.path)
                    result["imagePath"] = outURL.path
                }
            }
        }

        writeStdoutJSON(result)
    }

    // MARK: - Column Slot (`capabilities.column`)
    private static func runColumn() {
        let payload = readStdinJSON()
        let zh = isChineseLanguage(payload: payload)
        let paths = (payload["paths"] as? [String]) ?? (payload["selected"] as? [String]) ?? []

        var values: [String: String] = [:]
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard url.pathExtension.lowercased() == "pdf",
                  FileManager.default.fileExists(atPath: path),
                  let doc = PDFDocument(url: url) else {
                continue
            }

            if doc.isLocked {
                values[path] = zh ? "🔒 加密 PDF" : "🔒 Locked PDF"
                continue
            }

            let pages = doc.pageCount
            let ann = countUserAnnotations(in: doc)
            let size = doc.page(at: 0).map { paperSizeLabel(for: $0) } ?? ""
            let lockPrefix = doc.isEncrypted ? "🔒 " : ""

            var parts: [String] = []
            parts.append(zh ? "\(pages) 页" : "\(pages)p")
            if ann > 0 {
                parts.append(zh ? "\(ann) 批注" : "\(ann) notes")
            }
            if !size.isEmpty {
                parts.append(size)
            }
            values[path] = lockPrefix + parts.joined(separator: " · ")
        }

        writeStdoutJSON(["values": values])
    }
}
