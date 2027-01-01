import AppKit
import Foundation
import PDFKit
import PrismCore

/// 原生 macOS 打印协调器（100% 走系统 NSPrintOperation 打印面板，绝不静默调用 lpr，零第三方依赖）
@MainActor
public enum PrismPrintService {
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff", "tif", "gif", "bmp"
    ]
    private static let richTextExtensions: Set<String> = [
        "rtf"
    ]
    private static let plainTextExtensions: Set<String> = [
        "txt", "md", "markdown", "swift", "py", "pyi", "js", "jsx", "ts", "tsx", "mjs", "cjs",
        "json", "jsonc", "yml", "yaml", "toml", "sh", "bash", "zsh", "command", "xml", "svg",
        "plist", "css", "scss", "less", "c", "h", "cpp", "hpp", "m", "mm", "rs", "go", "java",
        "kt", "sql", "csv", "tsv", "log", "ini", "conf", "cfg", "env", "gitignore", "dockerfile",
        "makefile", "tex", "rb", "php", "lua", "r", "dart", "zig"
    ]
    private static let maxTextPrintBytes: Int64 = 4 * 1024 * 1024

    /// 文件窗格打印入口：支持单文件（PDF / 图片 / 文本·代码·RTF·HTML）及目录/多选清单打印
    public static func printItems(
        _ items: [FileItem],
        inDirectory dirURL: URL,
        isRemote: Bool,
        isArchive: Bool,
        fromWindow window: NSWindow?,
        statusHandler: ((String) -> Void)? = nil
    ) {
        if isRemote || isArchive || items.contains(where: { $0.archivePath != nil }) {
            let msg = L("请先下载或解压后再打印。", "Please download or extract before printing.")
            statusHandler?(msg)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = L("无法直接打印", "Cannot Print Directly")
            alert.informativeText = msg
            if let win = window {
                alert.beginSheetModal(for: win, completionHandler: nil)
            } else {
                alert.runModal()
            }
            return
        }

        // 单文件打印分流
        if items.count == 1, let single = items.first, !single.isDirectory {
            let url = single.url
            if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
                let msg = L(
                    "「\(single.name)」是仅在云端的 iCloud 占位文件，请先下载到本地后再打印。",
                    "\"\(single.name)\" is a cloud-only iCloud placeholder. Download it locally before printing."
                )
                statusHandler?(msg)
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = L("需要本地文件才能打印", "Local File Required to Print")
                alert.informativeText = msg
                if let win = window {
                    alert.beginSheetModal(for: win, completionHandler: nil)
                } else {
                    alert.runModal()
                }
                return
            }

            let ext = url.pathExtension.lowercased()
            if ext == "pdf" {
                printPDF(at: url, fromWindow: window, statusHandler: statusHandler)
                return
            }
            if imageExtensions.contains(ext) {
                printImage(at: url, fromWindow: window, statusHandler: statusHandler)
                return
            }
            if richTextExtensions.contains(ext) || plainTextExtensions.contains(ext) || isSmallPlainTextFile(url) {
                printTextFile(at: url, ext: ext, fromWindow: window, statusHandler: statusHandler)
                return
            }

            // 其他专有格式（如 .docx/.xlsx/.pages）：友好提示并提供「使用默认应用打开」
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = L("无法在内置打印面板直接排版此格式", "Cannot Print This Format Directly")
            alert.informativeText = L(
                "「\(single.name)」属于外部专有文档格式。你可以使用系统默认应用打开它，并在原应用中打印。",
                "\"\(single.name)\" uses an external document format. You can open it in its default app to print."
            )
            alert.addButton(withTitle: L("使用默认应用打开", "Open with Default App"))
            alert.addButton(withTitle: L("取消", "Cancel"))
            let handleChoice: (NSApplication.ModalResponse) -> Void = { resp in
                if resp == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(url)
                }
            }
            if let win = window {
                alert.beginSheetModal(for: win, completionHandler: handleChoice)
            } else {
                handleChoice(alert.runModal())
            }
            return
        }

        // 目录 / 多选 / 空选：经典文件清单打印
        let targetDir: URL
        let listingItems: [FileItem]
        let jobTitle: String

        if items.count == 1, let folder = items.first, folder.isDirectory {
            targetDir = folder.url
            listingItems = enumerateLocalListing(in: targetDir)
            jobTitle = folder.name
        } else if !items.isEmpty {
            targetDir = dirURL
            listingItems = items
            jobTitle = L("\(dirURL.lastPathComponent)（已选 \(items.count) 项）", "\(dirURL.lastPathComponent) (\(items.count) selected)")
        } else {
            targetDir = dirURL
            listingItems = enumerateLocalListing(in: dirURL)
            jobTitle = dirURL.lastPathComponent
        }

        let listingText = buildDirectoryListingText(directory: targetDir, items: listingItems)
        printPlainText(listingText, jobTitle: jobTitle, fromWindow: window)
    }

    /// 打印纯文本/代码内容（供文件窗格目录清单及内置代码编辑器复用）
    public static func printPlainText(_ text: String, jobTitle: String, fromWindow window: NSWindow?) {
        let info = makePrintInfo()
        let contentWidth = max(320, info.paperSize.width - info.leftMargin - info.rightMargin)
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: 100))
        tv.isEditable = false
        tv.isSelectable = false
        tv.isRichText = false
        tv.drawsBackground = false
        tv.font = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .regular)
        tv.textColor = .black
        tv.string = text
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        tv.sizeToFit()

        let op = NSPrintOperation(view: tv, printInfo: info)
        op.jobTitle = jobTitle
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        runPrintOperation(op, in: window)
    }

    // MARK: - Private Helpers

    private static func makePrintInfo() -> NSPrintInfo {
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.leftMargin = 36
        info.rightMargin = 36
        info.topMargin = 36
        info.bottomMargin = 36
        return info
    }

    private static func runPrintOperation(_ op: NSPrintOperation, in window: NSWindow?) {
        if let win = window {
            op.runModal(for: win, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            op.run()
        }
    }

    private static func printPDF(at url: URL, fromWindow window: NSWindow?, statusHandler: ((String) -> Void)?) {
        let pdfPrintInfo = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        guard let doc = PDFDocument(url: url),
              let op = doc.printOperation(for: pdfPrintInfo, scalingMode: .pageScaleToFit, autoRotate: true) else {
            statusHandler?(L("无法读取 PDF 文件进行打印。", "Could not open PDF document for printing."))
            NSSound.beep()
            return
        }
        op.jobTitle = url.lastPathComponent
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        runPrintOperation(op, in: window)
    }

    private static func printImage(at url: URL, fromWindow window: NSWindow?, statusHandler: ((String) -> Void)?) {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else {
            statusHandler?(L("无法加载图片进行打印。", "Could not load image for printing."))
            NSSound.beep()
            return
        }
        let info = makePrintInfo()
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
        let availW = max(100, info.paperSize.width - info.leftMargin - info.rightMargin)
        let availH = max(100, info.paperSize.height - info.topMargin - info.bottomMargin)
        let scale = min(availW / image.size.width, availH / image.size.height, 1.0)
        let drawSize = NSSize(width: floor(image.size.width * scale), height: floor(image.size.height * scale))

        let iv = NSImageView(frame: NSRect(origin: .zero, size: drawSize))
        iv.image = image
        iv.imageScaling = .scaleProportionallyUpOrDown

        let op = NSPrintOperation(view: iv, printInfo: info)
        op.jobTitle = url.lastPathComponent
        op.showsPrintPanel = true
        op.showsProgressPanel = true
        runPrintOperation(op, in: window)
    }

    private static func printTextFile(at url: URL, ext: String, fromWindow window: NSWindow?, statusHandler: ((String) -> Void)?) {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let sz = (attrs[.size] as? NSNumber)?.int64Value,
           sz > maxTextPrintBytes {
            statusHandler?(L("文本文件超过 4 MB 打印上限，请使用外部编辑器打开打印。", "Text file exceeds 4 MB print limit; open in an external editor to print."))
            NSSound.beep()
            return
        }

        if richTextExtensions.contains(ext) {
            if let attr = try? NSAttributedString(
                url: url,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
            ) {
                let info = makePrintInfo()
                let contentWidth = max(320, info.paperSize.width - info.leftMargin - info.rightMargin)
                let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: 100))
                tv.isEditable = false
                tv.isRichText = true
                tv.drawsBackground = false
                tv.textStorage?.setAttributedString(attr)
                tv.isVerticallyResizable = true
                tv.isHorizontallyResizable = false
                tv.textContainer?.widthTracksTextView = true
                tv.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
                tv.layoutManager?.ensureLayout(for: tv.textContainer!)
                tv.sizeToFit()

                let op = NSPrintOperation(view: tv, printInfo: info)
                op.jobTitle = url.lastPathComponent
                op.showsPrintPanel = true
                op.showsProgressPanel = true
                runPrintOperation(op, in: window)
                return
            }
        }

        guard let data = try? Data(contentsOf: url) else {
            statusHandler?(L("无法读取文件内容进行打印。", "Could not read file contents for printing."))
            NSSound.beep()
            return
        }
        if data.prefix(8192).contains(0) {
            statusHandler?(L("检测到二进制文件，已取消文本打印。", "Binary file detected; text printing canceled."))
            NSSound.beep()
            return
        }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        printPlainText(text, jobTitle: url.lastPathComponent, fromWindow: window)
    }

    private static func isSmallPlainTextFile(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sz = (attrs[.size] as? NSNumber)?.int64Value,
              sz > 0 && sz <= maxTextPrintBytes,
              let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 4096), !head.isEmpty, !head.contains(0) else { return false }
        return String(data: head, encoding: .utf8) != nil
    }

    private static func enumerateLocalListing(in directory: URL) -> [FileItem] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls
            .map { FileItem.from(url: $0, includePosix: false) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func buildDirectoryListingText(directory: URL, items: [FileItem]) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        let bf = ByteCountFormatter()
        bf.countStyle = .file

        var totalBytes: Int64 = 0
        var folderCount = 0
        var fileCount = 0
        var lines: [String] = []
        let displayDir = PathPrivacyFormatter.displayPath(directory.path, mode: ThemeConfig.load().pathPrivacyMode)
        lines.append("Prism — \(L("目录清单", "Folder Listing"))")
        lines.append("\(L("路径", "Path")): \(displayDir)")
        lines.append("\(L("生成时间", "Generated")): \(df.string(from: Date()))")
        lines.append(String(repeating: "-", count: 78))

        for item in items {
            if item.isDirectory {
                folderCount += 1
            } else {
                fileCount += 1
                totalBytes += max(0, item.size)
            }
            let kindTag = item.isDirectory ? "[DIR]" : "     "
            let sizeStr = item.isDirectory ? "--" : bf.string(fromByteCount: item.size)
            let dateStr = item.modificationDate.map { df.string(from: $0) } ?? "--"
            let paddedSize = sizeStr.padding(toLength: 12, withPad: " ", startingAt: 0)
            lines.append("\(kindTag)  \(paddedSize)  \(dateStr)  \(item.name)")
        }

        lines.append(String(repeating: "-", count: 78))
        lines.append(L(
            "总计：\(items.count) 项（\(fileCount) 个文件，\(folderCount) 个文件夹） · 合计大小：\(bf.string(fromByteCount: totalBytes))",
            "Total: \(items.count) items (\(fileCount) files, \(folderCount) folders) · Total Size: \(bf.string(fromByteCount: totalBytes))"
        ))
        return lines.joined(separator: "\n")
    }
}
