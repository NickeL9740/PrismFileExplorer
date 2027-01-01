import AppKit
import Foundation
import PrismCore

/// 远程代码文件直改上下文（支持 ⌘S 本地保存后原子回传远程 VFS）
public struct RemoteEditorTarget: Sendable {
    public let provider: any RemoteVFSProvider
    public let remoteItem: RemoteItem
    public let localTempURL: URL

    public init(provider: any RemoteVFSProvider, remoteItem: RemoteItem, localTempURL: URL) {
        self.provider = provider
        self.remoteItem = remoteItem
        self.localTempURL = localTempURL
    }
}

/// 纯 Swift 轻量语法高亮器（零第三方依赖，>2MB 自动降级纯文本保证瞬开不卡顿；使用 LayoutManager Temporary Attributes，零污染 Undo 栈且不打断中文/日文 IME 拼写）
public enum PrismSyntaxHighlighter {
    public static let maxHighlightBytes: Int = 2 * 1024 * 1024

    public enum Language: String, Sendable {
        case swift, python, javascript, json, yaml, shell, markdown, html, css, cLike, sql, plain

        public static func detect(fileExtension ext: String) -> Language {
            switch ext.lowercased() {
            case "swift": return .swift
            case "py", "pyi": return .python
            case "js", "jsx", "ts", "tsx", "mjs", "cjs": return .javascript
            case "json", "jsonc": return .json
            case "yml", "yaml", "toml": return .yaml
            case "sh", "bash", "zsh", "command": return .shell
            case "md", "markdown": return .markdown
            case "html", "htm", "xml", "svg", "plist": return .html
            case "css", "scss", "less": return .css
            case "c", "h", "cpp", "hpp", "m", "mm", "rs", "go", "java", "kt": return .cLike
            case "sql": return .sql
            default: return .plain
            }
        }

        public var displayName: String {
            switch self {
            case .swift: return "Swift"
            case .python: return "Python"
            case .javascript: return "JS / TS"
            case .json: return "JSON"
            case .yaml: return "YAML / TOML"
            case .shell: return "Shell"
            case .markdown: return "Markdown"
            case .html: return "HTML / XML"
            case .css: return "CSS"
            case .cLike: return "C / Rust / Go"
            case .sql: return "SQL"
            case .plain: return L("纯文本", "Plain Text")
            }
        }
    }

    public static func shouldHighlight(byteCount: Int, language: Language) -> Bool {
        language != .plain && byteCount <= maxHighlightBytes
    }

    /// 通过 `NSLayoutManager.setTemporaryAttributes` 着色，完全不修改 `NSTextStorage` 属性，避免污染 `NSUndoManager` 与打断 IME 组合输入
    @MainActor
    public static func applyTemporaryHighlighting(to layoutManager: NSLayoutManager, text: String, language: Language) {
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
        guard fullRange.length > 0, shouldHighlight(byteCount: text.utf8.count, language: language) else {
            return
        }

        let rules = regexRules(for: language)
        for (pattern, color) in rules {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { continue }
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                if let range = match?.range, range.length > 0 {
                    layoutManager.setTemporaryAttributes([.foregroundColor: color], forCharacterRange: range)
                }
            }
        }
    }

    private static func regexRules(for language: Language) -> [(String, NSColor)] {
        let kwColor = NSColor.systemPink
        let strColor = NSColor.systemRed
        let numColor = NSColor.systemBlue
        let commentColor = NSColor.systemGreen
        let typeColor = NSColor.systemPurple

        switch language {
        case .swift, .cLike, .javascript:
            let kws = "\\b(import|func|let|var|struct|class|enum|protocol|extension|public|private|internal|fileprivate|static|final|override|return|if|else|guard|switch|case|default|for|while|in|try|catch|throw|throws|async|await|actor|def|const|function|export|true|false|nil|null|self|Self|super|init|deinit|typealias|where|defer|do)\\b"
            return [
                (kws, kwColor),
                ("\\b[A-Z][A-Za-z0-9_]*\\b", typeColor),
                ("\\b\\d+(?:\\.\\d+)?\\b", numColor),
                ("\"(?:\\\\.|[^\"\\\\])*\"", strColor),
                ("//.*$", commentColor)
            ]
        case .python, .shell, .yaml:
            let kws = "\\b(def|class|import|from|as|return|if|elif|else|for|while|in|try|except|finally|with|lambda|yield|pass|break|continue|True|False|None|and|or|not|async|await|then|fi|done|esac|export|local)\\b"
            return [
                (kws, kwColor),
                ("\\b\\d+(?:\\.\\d+)?\\b", numColor),
                ("\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*'", strColor),
                ("#.*$", commentColor)
            ]
        case .json:
            return [
                ("\"(?:\\\\.|[^\"\\\\])*\"(?=\\s*:)", typeColor),
                (":\\s*\"(?:\\\\.|[^\"\\\\])*\"", strColor),
                ("\\b(true|false|null)\\b", kwColor),
                ("\\b-?\\d+(?:\\.\\d+)?\\b", numColor)
            ]
        case .markdown:
            return [
                ("^#{1,6}\\s+.*$", typeColor),
                ("`[^`]+`", strColor),
                ("\\*\\*[^*]+\\*\\*", kwColor)
            ]
        case .html, .css:
            return [
                ("</?[A-Za-z0-9_-]+|/?>", kwColor),
                ("\"(?:\\\\.|[^\"\\\\])*\"", strColor),
                ("/\\*[\\s\\S]*?\\*/|<!--.*?-->", commentColor)
            ]
        case .sql:
            return [
                ("\\b(SELECT|FROM|WHERE|INSERT|INTO|VALUES|UPDATE|SET|DELETE|CREATE|TABLE|INDEX|DROP|JOIN|LEFT|RIGHT|INNER|ON|GROUP|BY|ORDER|LIMIT|AS|AND|OR|NOT|NULL|PRIMARY|KEY)\\b", kwColor),
                ("'(?:''|[^'])*'", strColor),
                ("--.*$", commentColor)
            ]
        case .plain:
            return []
        }
    }
}

/// 独立编辑器窗口子类：拦截 ⌘Z / ⇧⌘Z 路由至当前 textView.undoManager，避免被主窗口文件操作菜单劫持
private final class CodeEditorWindow: NSWindow {
    weak var editorTextView: NSTextView?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if chars == "z" && flags == .command {
            if let um = editorTextView?.undoManager, um.canUndo {
                um.undo()
            }
            return true
        } else if chars == "z" && flags == [.command, .shift] {
            if let um = editorTextView?.undoManager, um.canRedo {
                um.redo()
            }
            return true
        } else if chars == "p" && flags == .command {
            (windowController as? PrismCodeEditorWindowController)?.printDocument()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 轻量行号标尺视图
private final class PrismLineNumberRulerView: NSRulerView {
    private weak var textView: NSTextView?

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = 44
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return }
        NSColor.controlBackgroundColor.setFill()
        rect.fill()

        let visibleRect = scrollView?.contentView.bounds ?? textView.visibleRect
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let text = textView.string as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]

        var lineNumber = 1
        let charIndexBefore = layoutManager.characterIndexForGlyph(at: glyphRange.location)
        if charIndexBefore > 0 {
            let prefix = text.substring(to: min(charIndexBefore, text.length))
            lineNumber = prefix.components(separatedBy: "\n").count
        }

        var index = charIndexBefore
        let endIndex = NSMaxRange(layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil))
        while index < endIndex {
            let lineRange = text.lineRange(for: NSRange(location: index, length: 0))
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: lineRange.location)
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let yPos = lineRect.minY + textView.textContainerInset.height - visibleRect.minY + 2
            let numStr = "\(lineNumber)" as NSString
            let size = numStr.size(withAttributes: attrs)
            numStr.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: yPos), withAttributes: attrs)
            lineNumber += 1
            index = NSMaxRange(lineRange)
            if lineRange.length == 0 { break }
        }
    }
}

/// 内置零常驻语法代码编辑器（支持本地文件与远程 VFS 文件 ⌘S 原子回传，关闭窗口即释放全部内存）
@MainActor
public final class PrismCodeEditorWindowController: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    public static let maxOpenFileBytes: Int64 = 16 * 1024 * 1024
    private static var openEditors: [String: PrismCodeEditorWindowController] = [:]

    /// 打开前安全门禁：CloudGuard 云占位检查 + 16 MB 上限 + 前 8 KB NUL 字节二进制嗅探
    public static func validateOpenableTextFile(at url: URL) -> String? {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
            return L("「\(url.lastPathComponent)」是仅在云端的 iCloud 占位文件，请先下载到本地后再编辑。",
                     "\"\(url.lastPathComponent)\" is a cloud-only iCloud placeholder. Download it locally before editing.")
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
           fileSize > maxOpenFileBytes {
            let mb = Double(fileSize) / (1024 * 1024)
            return L(String(format: "文件过大（%.1f MB，超过 16 MB 内置编辑器上限），建议使用外部专业编辑器打开。", mb),
                     String(format: "File is too large (%.1f MB > 16 MB built-in editor limit). Open with an external editor.", mb))
        }
        if let fh = try? FileHandle(forReadingFrom: url) {
            defer { try? fh.close() }
            if let head = try? fh.read(upToCount: 8192), head.contains(0) {
                return L("「\(url.lastPathComponent)」看起来是二进制文件（包含 NUL 字节），为防止损坏数据已拒绝在文本编辑器中打开。",
                         "\"\(url.lastPathComponent)\" appears to be a binary file (contains NUL bytes) and cannot be opened in the text editor.")
            }
        }
        return nil
    }

    public static func open(localURL: URL) {
        if let rejectReason = validateOpenableTextFile(at: localURL) {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = L("无法在内置代码编辑器中打开", "Cannot Open in Built-In Code Editor")
            alert.informativeText = rejectReason
            alert.runModal()
            return
        }
        let key = "local:\(localURL.standardizedFileURL.path)"
        if let existing = openEditors[key] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let wc = PrismCodeEditorWindowController(editorKey: key, localURL: localURL, remoteTarget: nil)
        openEditors[key] = wc
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    public static func open(remoteTarget: RemoteEditorTarget) {
        if let rejectReason = validateOpenableTextFile(at: remoteTarget.localTempURL) {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = L("无法在内置代码编辑器中打开", "Cannot Open in Built-In Code Editor")
            alert.informativeText = rejectReason
            alert.runModal()
            return
        }
        let key = "remote:\(remoteTarget.provider.bookmark.id.uuidString):\(remoteTarget.remoteItem.path)"
        if let existing = openEditors[key] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let wc = PrismCodeEditorWindowController(editorKey: key, localURL: remoteTarget.localTempURL, remoteTarget: remoteTarget)
        openEditors[key] = wc
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    private let editorKey: String
    private let localURL: URL
    private let remoteTarget: RemoteEditorTarget?
    private let language: PrismSyntaxHighlighter.Language
    private let editorFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)

    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let saveBtn = NSButton(title: "", target: nil, action: nil)
    private var isDirty: Bool = false
    private var highlightDebounceWork: DispatchWorkItem?
    private var clipBoundsObserver: NSObjectProtocol?

    private init(editorKey: String, localURL: URL, remoteTarget: RemoteEditorTarget?) {
        self.editorKey = editorKey
        self.localURL = localURL
        self.remoteTarget = remoteTarget
        let fileName = remoteTarget?.remoteItem.name ?? localURL.lastPathComponent
        self.language = PrismSyntaxHighlighter.Language.detect(fileExtension: (fileName as NSString).pathExtension)

        let win = CodeEditorWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = remoteTarget != nil ? "\(fileName) — \(remoteTarget!.provider.bookmark.name)" : fileName
        win.center()
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.editorTextView = textView
        win.delegate = self
        setupUI()
        loadInitialText()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setupUI() {
        guard let content = window?.contentView else { return }

        // 顶部极简工具条（保存 ⌘S + 查找 ⌘F + 远程标识）
        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(topBar)

        saveBtn.title = remoteTarget != nil ? L("保存并回传 (⌘S)", "Save & Upload (⌘S)") : L("保存 (⌘S)", "Save (⌘S)")
        saveBtn.bezelStyle = .rounded
        saveBtn.controlSize = .small
        saveBtn.keyEquivalent = "s"
        saveBtn.keyEquivalentModifierMask = [.command]
        saveBtn.target = self
        saveBtn.action = #selector(handleSave)
        saveBtn.translatesAutoresizingMaskIntoConstraints = false

        let findBtn = NSButton(title: L("查找/替换 (⌘F)", "Find/Replace (⌘F)"), target: self, action: #selector(handleFind))
        findBtn.bezelStyle = .rounded
        findBtn.controlSize = .small
        findBtn.keyEquivalent = "f"
        findBtn.keyEquivalentModifierMask = [.command]
        findBtn.translatesAutoresizingMaskIntoConstraints = false

        let printBtn = NSButton(title: L("打印 (⌘P)", "Print (⌘P)"), target: self, action: #selector(printDocument))
        printBtn.bezelStyle = .rounded
        printBtn.controlSize = .small
        printBtn.translatesAutoresizingMaskIntoConstraints = false

        let pathInfo = NSTextField(labelWithString: remoteTarget.map { "\($0.provider.bookmark.proto.displayName)://\($0.provider.bookmark.host)\($0.remoteItem.path)" } ?? localURL.path)
        pathInfo.font = .systemFont(ofSize: 11.5)
        pathInfo.textColor = .secondaryLabelColor
        pathInfo.lineBreakMode = .byTruncatingMiddle
        pathInfo.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(pathInfo)
        topBar.addSubview(printBtn)
        topBar.addSubview(findBtn)
        topBar.addSubview(saveBtn)

        // 中央代码编辑区
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.font = editorFont
        textView.textColor = .labelColor
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.allowsUndo = true
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.delegate = self

        scrollView.documentView = textView
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        scrollView.verticalRulerView = PrismLineNumberRulerView(textView: textView)

        // 实时监听滚动边界变化，确保滚动时行号标尺丝滑重绘不静止
        scrollView.contentView.postsBoundsChangedNotifications = true
        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scrollView.verticalRulerView?.needsDisplay = true
            }
        }
        content.addSubview(scrollView)

        // 底部状态栏
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: content.topAnchor, constant: 6),
            topBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            topBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            topBar.heightAnchor.constraint(equalToConstant: 26),

            pathInfo.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            pathInfo.trailingAnchor.constraint(lessThanOrEqualTo: printBtn.leadingAnchor, constant: -8),
            pathInfo.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            saveBtn.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            saveBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            findBtn.trailingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: -8),
            findBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            printBtn.trailingAnchor.constraint(equalTo: findBtn.leadingAnchor, constant: -8),
            printBtn.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            scrollView.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -4),

            statusLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            statusLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6),
            statusLabel.heightAnchor.constraint(equalToConstant: 18)
        ])
    }

    private func loadInitialText() {
        let data = (try? Data(contentsOf: localURL)) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        textView.string = text
        textView.font = editorFont
        textView.textColor = .labelColor
        textView.undoManager?.removeAllActions()
        if let lm = textView.layoutManager {
            PrismSyntaxHighlighter.applyTemporaryHighlighting(to: lm, text: text, language: language)
        }
        isDirty = false
        window?.isDocumentEdited = false
        scrollView.verticalRulerView?.needsDisplay = true
        updateStatusBar(extra: data.count > PrismSyntaxHighlighter.maxHighlightBytes ? L("大文件模式（>2MB 纯文本）", "Large file (>2MB plain text)") : nil)
    }

    private func updateStatusBar(extra: String? = nil) {
        let str = textView.string as NSString
        let selLoc = min(textView.selectedRange().location, str.length)
        let prefix = str.substring(to: selLoc)
        let lines = prefix.components(separatedBy: "\n")
        let lineNum = lines.count
        let colNum = (lines.last?.count ?? 0) + 1
        let byteStr = ByteCountFormatter.string(fromByteCount: Int64(textView.string.utf8.count), countStyle: .file)
        var parts = [
            "Ln \(lineNum), Col \(colNum)",
            language.displayName,
            "UTF-8",
            byteStr
        ]
        if let extra, !extra.isEmpty { parts.append(extra) }
        statusLabel.stringValue = parts.joined(separator: "  ·  ")
    }

    @objc private func handleFind() {
        let item = NSMenuItem()
        item.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        textView.performTextFinderAction(item)
    }

    @objc private func handleSave() {
        performSave(closeAfterUpload: false)
    }

    private func performSave(closeAfterUpload: Bool) {
        let content = textView.string
        do {
            try content.write(to: localURL, atomically: true, encoding: .utf8)
            if let remoteTarget {
                saveBtn.isEnabled = false
                updateStatusBar(extra: L("正在回传至远程服务器...", "Uploading to remote server..."))
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        try await remoteTarget.provider.upload(localURL: self.localURL, to: remoteTarget.remoteItem.path, progress: nil)
                        self.isDirty = false
                        self.window?.isDocumentEdited = false
                        self.saveBtn.isEnabled = true
                        self.updateStatusBar(extra: L("已保存并原子回传至远程", "Saved & uploaded to remote"))
                        if closeAfterUpload {
                            self.window?.close()
                        }
                    } catch {
                        self.saveBtn.isEnabled = true
                        self.updateStatusBar(extra: L("远程回传失败：\(error.localizedDescription)", "Remote upload failed: \(error.localizedDescription)"))
                    }
                }
            } else {
                isDirty = false
                window?.isDocumentEdited = false
                updateStatusBar(extra: L("已保存", "Saved"))
                if closeAfterUpload {
                    window?.close()
                }
            }
        } catch {
            updateStatusBar(extra: L("保存失败：\(error.localizedDescription)", "Save failed: \(error.localizedDescription)"))
        }
    }

    // MARK: - NSTextViewDelegate / NSWindowDelegate

    public func textDidChange(_ notification: Notification) {
        isDirty = true
        window?.isDocumentEdited = true
        scrollView.verticalRulerView?.needsDisplay = true
        updateStatusBar()

        highlightDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  !self.textView.hasMarkedText(),
                  let lm = self.textView.layoutManager else { return }
            PrismSyntaxHighlighter.applyTemporaryHighlighting(to: lm, text: self.textView.string, language: self.language)
        }
        highlightDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    public func textViewDidChangeSelection(_ notification: Notification) {
        updateStatusBar()
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isDirty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("是否保存对「\(sender.title)」的更改？", "Do you want to save changes to \"\(sender.title)\"?")
        alert.informativeText = remoteTarget != nil
            ? L("如果不保存，你所做的修改将丢失且不会回传到远程服务器。", "Your changes will be lost and will not be uploaded to the remote server if you don't save.")
            : L("如果不保存，你所做的修改将会丢失。", "Your changes will be lost if you don't save.")
        alert.addButton(withTitle: L("保存", "Save"))
        alert.addButton(withTitle: L("不保存", "Don't Save"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        let resp = alert.runModal()
        switch resp {
        case .alertFirstButtonReturn:
            if remoteTarget != nil {
                performSave(closeAfterUpload: true)
                return false
            } else {
                performSave(closeAfterUpload: false)
                return !isDirty
            }
        case .alertSecondButtonReturn:
            isDirty = false
            window?.isDocumentEdited = false
            return true
        default:
            return false
        }
    }

    @objc public func printDocument() {
        let title = remoteTarget?.remoteItem.name ?? localURL.lastPathComponent
        PrismPrintService.printPlainText(textView.string, jobTitle: title, fromWindow: window)
    }

    public func windowWillClose(_ notification: Notification) {
        highlightDebounceWork?.cancel()
        highlightDebounceWork = nil
        if let obs = clipBoundsObserver {
            NotificationCenter.default.removeObserver(obs)
            clipBoundsObserver = nil
        }
        Self.openEditors.removeValue(forKey: editorKey)
    }
}
