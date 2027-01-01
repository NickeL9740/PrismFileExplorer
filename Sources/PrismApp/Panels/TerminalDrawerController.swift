import Foundation
import AppKit
import PrismCore

/// 现代交互式内置系统终端抽屉：
/// - 主画布支持完整 VT100/CSI/OSC 行内光标定位与局部覆写（兼容 zsh ZLE、Starship、自动建议与语法高亮）
/// - 底部同时保留可自动增高的多行命令栏，预加载 ~/.zsh_history 历史记录（↑/↓）并支持 Tab 路径与命令自动补全
/// - 自动同步窗口列数/行数到 PTY (TIOCSWINSZ + SIGWINCH) 与当前文件栏目录
@MainActor
public final class TerminalDrawerController: NSViewController, NSTextViewDelegate {
    private let pty = PTYSession()
    private let ansiParser = ANSITerminalParser()

    private let outputScroll = NSScrollView()
    private let outputView = InteractiveTerminalTextView()

    private let inputScroll = NSScrollView()
    private let inputTextView = GrowingCommandTextView()
    private var inputHeightConstraint: NSLayoutConstraint?

    private let interruptBtn = NSButton(title: "^C", target: nil, action: nil)
    private let syncDirBtn = NSButton(title: L("cd 当前", "cd Here"), target: nil, action: nil)
    private let clearBtn = NSButton(title: L("清空", "Clear"), target: nil, action: nil)
    private let restartBtn = NSButton(title: L("重启", "Restart"), target: nil, action: nil)
    private let externalTermBtn = NSButton(title: L("外部终端", "External Terminal"), target: nil, action: nil)

    private var currentDir: URL = FileManager.default.homeDirectoryForCurrentUser
    private var commandHistory: [String] = []
    private var historyCursor: Int = 0

    // VT100 当前行内光标（UTF-16 偏移）与跨分片转义序列缓冲
    private var currentLineCursorOffset: Int = 0
    private var pendingEscapeBuffer: String = ""
    private var bracketedPasteEnabled: Bool = false

    // 底部输入框 Tab 补全状态
    private var tabCompletionBaseText: String = ""
    private var tabCompletionTokenRange: NSRange = NSRange(location: 0, length: 0)
    private var tabCompletionCandidates: [String] = []
    private var tabCompletionIndex: Int = -1
    private var isApplyingTabCompletion: Bool = false

    deinit {
        NotificationCenter.default.removeObserver(self)
        pty.stop()
    }

    @objc private func handleLanguageChanged() {
        syncDirBtn.title = L("cd 当前", "cd Here")
        clearBtn.title = L("清空", "Clear")
        restartBtn.title = L("重启", "Restart")
        externalTermBtn.title = L("外部终端", "External Terminal")
        interruptBtn.toolTip = L("发送 Ctrl+C (SIGINT) 中断当前命令", "Send Ctrl+C (SIGINT) to interrupt running command")
        syncDirBtn.toolTip = L("立即 cd 切换到当前文件栏目录", "cd to active pane directory immediately")
        clearBtn.toolTip = L("清空终端缓冲 (⌘K)", "Clear terminal buffer (⌘K)")
        restartBtn.toolTip = L("重新启动交互式 Shell", "Restart interactive shell")
        externalTermBtn.toolTip = L("在系统默认终端中打开当前目录", "Open current directory in default Terminal app")
        inputTextView.placeholderText = L("输入命令回车执行 · ↑/↓ 历史记录 · Tab 补全路径/命令 · ⇧↩ 换行", "Type command + Enter · ↑/↓ History · Tab Complete · ⇧↩ Newline")
        inputTextView.needsDisplay = true
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 820, height: 240))
        root.appearance = NSAppearance(named: .darkAqua)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 0.96).cgColor

        // 预加载本地 ~/.zsh_history 历史记录，开箱即支持 ↑/↓ 翻阅
        commandHistory = Self.loadPersistentShellHistory(limit: 200)
        historyCursor = commandHistory.count

        // 1. 交互式终端主画布
        outputScroll.translatesAutoresizingMaskIntoConstraints = false
        outputScroll.hasVerticalScroller = true
        outputScroll.drawsBackground = true
        outputScroll.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.96)
        outputScroll.borderType = .noBorder

        outputView.frame = NSRect(x: 0, y: 0, width: 820, height: 196)
        outputView.minSize = NSSize(width: 0, height: 120)
        outputView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        outputView.isVerticallyResizable = true
        outputView.isHorizontallyResizable = false
        outputView.autoresizingMask = [.width]
        outputView.textContainer?.widthTracksTextView = true
        outputView.textContainer?.containerSize = NSSize(width: 820, height: CGFloat.greatestFiniteMagnitude)
        outputView.isEditable = false
        outputView.isSelectable = true
        outputView.isRichText = true
        outputView.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        outputView.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.96)
        outputView.textColor = NSColor(calibratedRed: 0.88, green: 0.93, blue: 0.90, alpha: 1.0)
        outputView.textContainerInset = NSSize(width: 10, height: 8)
        outputView.onSendRaw = { [weak self] raw in
            guard let self else { return }
            if !self.pty.isRunning {
                self.ansiParser.reset()
                self.currentLineCursorOffset = 0
                self.pendingEscapeBuffer = ""
                self.startPTYWithCurrentSize()
            }
            self.pty.sendRaw(raw)
        }
        outputView.onClearScreen = { [weak self] in
            self?.clearOutput()
        }
        outputView.isBracketedPasteEnabled = { [weak self] in
            self?.bracketedPasteEnabled ?? false
        }
        outputScroll.documentView = outputView
        root.addSubview(outputScroll)

        // 2. 底部多行自适应命令输入框（支持 Shift+Return 换行、↑/↓ 历史、Tab 自动补全）
        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        inputScroll.hasVerticalScroller = true
        inputScroll.autohidesScrollers = true
        inputScroll.borderType = .bezelBorder
        inputScroll.drawsBackground = true
        inputScroll.backgroundColor = NSColor(calibratedWhite: 0.14, alpha: 1.0)

        inputTextView.frame = NSRect(x: 0, y: 0, width: 520, height: 28)
        inputTextView.minSize = NSSize(width: 0, height: 28)
        inputTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: 400)
        inputTextView.isVerticallyResizable = true
        inputTextView.isHorizontallyResizable = false
        inputTextView.autoresizingMask = [.width]
        inputTextView.textContainer?.widthTracksTextView = true
        inputTextView.textContainer?.containerSize = NSSize(width: 520, height: CGFloat.greatestFiniteMagnitude)
        inputTextView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        inputTextView.textColor = NSColor(calibratedWhite: 0.92, alpha: 1.0)
        inputTextView.insertionPointColor = .controlAccentColor
        inputTextView.backgroundColor = NSColor(calibratedWhite: 0.14, alpha: 1.0)
        inputTextView.isRichText = false
        inputTextView.isAutomaticQuoteSubstitutionEnabled = false
        inputTextView.isAutomaticDashSubstitutionEnabled = false
        inputTextView.isAutomaticTextReplacementEnabled = false
        inputTextView.textContainerInset = NSSize(width: 4, height: 5)
        inputTextView.placeholderText = L("输入命令回车执行 · ↑/↓ 历史记录 · Tab 补全路径/命令 · ⇧↩ 换行", "Type command + Enter · ↑/↓ History · Tab Complete · ⇧↩ Newline")
        inputTextView.delegate = self
        inputTextView.onSubmit = { [weak self] in
            self?.submitCommand()
        }
        inputTextView.onHistoryUp = { [weak self] in
            self?.navigateHistory(delta: -1)
        }
        inputTextView.onHistoryDown = { [weak self] in
            self?.navigateHistory(delta: 1)
        }
        inputTextView.onTabComplete = { [weak self] in
            self?.handleInputTabCompletion()
        }
        inputScroll.documentView = inputTextView
        root.addSubview(inputScroll)

        for btn in [interruptBtn, syncDirBtn, clearBtn, restartBtn, externalTermBtn] {
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.target = self
            root.addSubview(btn)
        }
        interruptBtn.toolTip = L("发送 Ctrl+C (SIGINT) 中断当前命令", "Send Ctrl+C (SIGINT) to interrupt running command")
        interruptBtn.action = #selector(sendInterrupt)
        syncDirBtn.toolTip = L("立即 cd 切换到当前文件栏目录", "cd to active pane directory immediately")
        syncDirBtn.action = #selector(syncCurrentDirNow)
        clearBtn.toolTip = L("清空终端缓冲 (⌘K)", "Clear terminal buffer (⌘K)")
        clearBtn.action = #selector(clearOutput)
        restartBtn.toolTip = L("重新启动交互式 Shell", "Restart interactive shell")
        restartBtn.action = #selector(restartShell)
        externalTermBtn.toolTip = L("在系统默认终端中打开当前目录", "Open current directory in default Terminal app")
        externalTermBtn.action = #selector(openInSystemTerminal)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageChanged),
            name: LocalizationManager.didChangeNotification,
            object: nil
        )

        let inputH = inputScroll.heightAnchor.constraint(equalToConstant: 30)
        inputHeightConstraint = inputH

        NSLayoutConstraint.activate([
            outputScroll.topAnchor.constraint(equalTo: root.topAnchor),
            outputScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            outputScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            outputScroll.bottomAnchor.constraint(equalTo: inputScroll.topAnchor, constant: -6),

            inputScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            inputScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -6),
            inputH,

            interruptBtn.leadingAnchor.constraint(equalTo: inputScroll.trailingAnchor, constant: 6),
            interruptBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),

            syncDirBtn.leadingAnchor.constraint(equalTo: interruptBtn.trailingAnchor, constant: 4),
            syncDirBtn.centerYAnchor.constraint(equalTo: interruptBtn.centerYAnchor),

            clearBtn.leadingAnchor.constraint(equalTo: syncDirBtn.trailingAnchor, constant: 4),
            clearBtn.centerYAnchor.constraint(equalTo: interruptBtn.centerYAnchor),

            restartBtn.leadingAnchor.constraint(equalTo: clearBtn.trailingAnchor, constant: 4),
            restartBtn.centerYAnchor.constraint(equalTo: interruptBtn.centerYAnchor),

            externalTermBtn.leadingAnchor.constraint(equalTo: restartBtn.trailingAnchor, constant: 4),
            externalTermBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            externalTermBtn.centerYAnchor.constraint(equalTo: interruptBtn.centerYAnchor)
        ])

        self.view = root

        pty.onOutput = { [weak self] chunk in
            self?.handlePTYOutput(chunk)
        }
        pty.onExit = { [weak self] _ in
            guard let self else { return }
            let msg = NSAttributedString(
                string: L("\n[Shell 已退出，按任意键或点击「重启」重新启动]\n", "\n[Shell exited. Press any key or click Restart]\n"),
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            )
            self.outputView.textStorage?.append(msg)
            self.currentLineCursorOffset = 0
            self.pendingEscapeBuffer = ""
            self.outputView.scrollToEndOfDocument(nil)
        }
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        syncPTYWindowSize()
    }

    private func computeGridSize() -> (cols: UInt16, rows: UInt16) {
        let w = max(240, outputScroll.bounds.width - 24)
        let h = max(100, outputScroll.bounds.height - 16)
        let cols = UInt16(max(40, min(300, Int(w / 7.5))))
        let rows = UInt16(max(8, min(120, Int(h / 16.0))))
        return (cols, rows)
    }

    private func startPTYWithCurrentSize() {
        let sz = computeGridSize()
        pty.start(workingDirectory: currentDir, cols: sz.cols, rows: sz.rows)
    }

    private func syncPTYWindowSize() {
        guard pty.isRunning else { return }
        let sz = computeGridSize()
        pty.resize(cols: sz.cols, rows: sz.rows)
    }

    /// 打开抽屉时立即自动聚焦交互式终端画布（可直接打字、Tab 补全、方向键历史）
    public func focusTerminal() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.view.window?.makeFirstResponder(self.outputView)
        }
    }

    public func ensureStarted(at directory: URL) {
        currentDir = directory
        if !pty.isRunning {
            ansiParser.reset()
            currentLineCursorOffset = 0
            pendingEscapeBuffer = ""
            bracketedPasteEnabled = false
            startPTYWithCurrentSize()
        }
        focusTerminal()
    }

    public func syncDirectory(_ directory: URL) {
        currentDir = directory
        if pty.isRunning {
            pty.syncDirectory(directory)
        }
    }

    /// 切换至目标目录并在内置交互式终端中直接运行指定命令（支持带 input() 交互的 Python/Shell 脚本）
    /// 若内置终端正在运行前台子程序（如 vim / ssh / REPL），拒绝盲注并给出安全提示
    public func runCommand(_ command: String, in directory: URL) {
        let wasRunning = pty.isRunning
        if wasRunning && !pty.isShellIdleAtForeground {
            focusTerminal()
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = L("内置终端正忙于运行前台程序", "Built-In Terminal Busy with Foreground Process")
            alert.informativeText = L("为避免向当前活跃的交互式会话（如 vim、ssh 或 REPL）误注入命令，已中止自动执行。请先退出前台程序或按 ^C 后重试。", "Aborted command injection to avoid disrupting an active interactive session (e.g. vim, ssh, REPL). Exit it or press ^C and retry.")
            alert.addButton(withTitle: L("知道了", "Got It"))
            if let win = view.window {
                alert.beginSheetModal(for: win, completionHandler: nil)
            } else {
                alert.runModal()
            }
            return
        }

        currentDir = directory
        if !wasRunning {
            ansiParser.reset()
            currentLineCursorOffset = 0
            pendingEscapeBuffer = ""
            startPTYWithCurrentSize()
        }
        focusTerminal()
        let escapedDir = CustomScriptsService.shellEscape(directory.path)
        // 先发送 Ctrl+U (\u{15}) 清空命令行未提交草稿，再用 `cd --` 防止前导 `-` 目录名被解析为选项
        let fullLine = "\u{15}cd -- \(escapedDir) && \(command)\n"
        if wasRunning {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                guard let self, self.pty.isRunning, self.pty.isShellIdleAtForeground else { return }
                self.pty.sendRaw(fullLine)
                self.focusTerminal()
            }
        } else {
            // 冷启动等待 Shell 就绪（最多轮询 1.2s，兼容 Oh-My-Zsh / Conda / NVM 初始化）
            func dispatchWhenReady(attempt: Int) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.pty.isRunning else { return }
                    if self.pty.isShellIdleAtForeground {
                        self.pty.sendRaw(fullLine)
                        self.focusTerminal()
                    } else if attempt >= 10 {
                        // 冷启动超时仍未就绪：严禁盲注命令到未知前台进程
                        let alert = NSAlert()
                        alert.alertStyle = .informational
                        alert.messageText = L("终端初始化超时，已中止自动注入命令", "Terminal Initialization Timed Out")
                        alert.informativeText = L("内置终端在等待期间未进入空闲提示符状态，为防止误注入已取消本次自动执行。请待提示符就绪后重试。", "The built-in terminal did not reach an idle prompt in time. Automatic execution was aborted for safety.")
                        alert.addButton(withTitle: L("知道了", "Got It"))
                        if let win = self.view.window {
                            alert.beginSheetModal(for: win, completionHandler: nil)
                        }
                    } else {
                        dispatchWhenReady(attempt: attempt + 1)
                    }
                }
            }
            dispatchWhenReady(attempt: 1)
        }
    }

    public func stopForMemoryPurge() {
        pty.stop()
        ansiParser.reset()
        currentLineCursorOffset = 0
        pendingEscapeBuffer = ""
        outputView.textStorage?.setAttributedString(NSAttributedString())
    }

    // MARK: - VT100 / CSI / OSC Line-Buffer Renderer

    private func currentLineStart(in storage: NSTextStorage) -> Int {
        let nsStr = storage.string as NSString
        let lastNL = nsStr.range(of: "\n", options: .backwards)
        return (lastNL.location == NSNotFound) ? 0 : (lastNL.location + 1)
    }

    private func writeToCurrentLine(_ text: String, in storage: NSTextStorage) {
        guard !text.isEmpty else { return }
        let attr = ansiParser.parseAttributed(text, fontSize: 12.5)
        let attrLen = attr.length
        guard attrLen > 0 else { return }

        let lineStart = currentLineStart(in: storage)
        let lineLen = storage.length - lineStart
        if currentLineCursorOffset < 0 { currentLineCursorOffset = 0 }
        if currentLineCursorOffset > lineLen { currentLineCursorOffset = lineLen }

        let writePos = lineStart + currentLineCursorOffset
        let overwriteLen = min(attrLen, storage.length - writePos)
        storage.replaceCharacters(in: NSRange(location: writePos, length: overwriteLen), with: attr)
        currentLineCursorOffset += attrLen
    }

    private func applyCSISequence(params: String, finalByte: Character, in storage: NSTextStorage) {
        // SGR 颜色/样式序列交由 ansiParser 处理，保留完整真彩语法高亮与提示符配色
        if finalByte == "m" {
            _ = ansiParser.parseAttributed("\u{1B}[\(params)m", fontSize: 12.5)
            return
        }

        // 跟踪 DEC 私有模式（如 bracketed paste \e[?2004h/l），其余私有模式静默忽略
        if params.hasPrefix("?") || params.hasPrefix(">") || params.hasPrefix("!") {
            if params == "?2004" {
                if finalByte == "h" { bracketedPasteEnabled = true }
                else if finalByte == "l" { bracketedPasteEnabled = false }
            }
            return
        }

        let firstNum = Int(params.split(separator: ";").first.map(String.init) ?? "")
        // 钳制 CSI 数值参数上限，防止超大 ICH/ED/EL 分配导致主线程冻结或 OOM
        let count = max(1, min(firstNum ?? 1, 4096))

        let lineStart = currentLineStart(in: storage)
        let lineLen = storage.length - lineStart
        currentLineCursorOffset = max(0, min(lineLen, currentLineCursorOffset))

        switch finalByte {
        case "J": // Erase in Display
            let mode = firstNum ?? 0
            if mode == 2 || mode == 3 {
                ansiParser.reset()
                storage.setAttributedString(NSAttributedString())
                currentLineCursorOffset = 0
            } else if mode == 0 {
                let eraseFrom = lineStart + currentLineCursorOffset
                if storage.length > eraseFrom {
                    storage.deleteCharacters(in: NSRange(location: eraseFrom, length: storage.length - eraseFrom))
                }
            }
        case "K": // Erase in Line
            let mode = firstNum ?? 0
            if mode == 0 {
                let eraseFrom = lineStart + currentLineCursorOffset
                if storage.length > eraseFrom {
                    storage.deleteCharacters(in: NSRange(location: eraseFrom, length: storage.length - eraseFrom))
                }
            } else if mode == 1 {
                if currentLineCursorOffset > 0 {
                    storage.deleteCharacters(in: NSRange(location: lineStart, length: currentLineCursorOffset))
                    currentLineCursorOffset = 0
                }
            } else if mode == 2 {
                if storage.length > lineStart {
                    storage.deleteCharacters(in: NSRange(location: lineStart, length: storage.length - lineStart))
                }
                currentLineCursorOffset = 0
            }
        case "A": // Cursor Up (CUU): zsh Tab 补全列表重绘时会上移若干行并覆写，正确截断下方旧补全残留行
            let nsStr = storage.string as NSString
            var cutLineStart = lineStart
            var remaining = count
            while remaining > 0 && cutLineStart > 0 {
                let prevNL = nsStr.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: max(0, cutLineStart - 1)))
                cutLineStart = (prevNL.location == NSNotFound) ? 0 : (prevNL.location + 1)
                remaining -= 1
            }
            if storage.length > cutLineStart {
                let targetLineRange = nsStr.lineRange(for: NSRange(location: cutLineStart, length: 0))
                let targetLineEnd = targetLineRange.location + targetLineRange.length
                let trimEnd = (targetLineEnd > cutLineStart && nsStr.character(at: targetLineEnd - 1) == 0x0A) ? (targetLineEnd - 1) : targetLineEnd
                if storage.length > trimEnd {
                    storage.deleteCharacters(in: NSRange(location: trimEnd, length: storage.length - trimEnd))
                }
                let newLineLen = storage.length - cutLineStart
                currentLineCursorOffset = min(currentLineCursorOffset, newLineLen)
            }
        case "D": // Cursor Backward (CUB)
            currentLineCursorOffset = max(0, currentLineCursorOffset - count)
        case "C": // Cursor Forward (CUF)
            currentLineCursorOffset = min(lineLen, currentLineCursorOffset + count)
        case "G", "`": // Cursor Character Absolute (CHA, 1-indexed)
            currentLineCursorOffset = max(0, min(lineLen, count - 1))
        case "P": // Delete Characters (DCH)
            let delPos = lineStart + currentLineCursorOffset
            let delLen = min(count, storage.length - delPos)
            if delLen > 0 {
                storage.deleteCharacters(in: NSRange(location: delPos, length: delLen))
            }
        case "@": // Insert Blank Characters (ICH)
            let insPos = lineStart + currentLineCursorOffset
            let spaces = ansiParser.parseAttributed(String(repeating: " ", count: count), fontSize: 12.5)
            storage.insert(spaces, at: insPos)
        case "H", "f": // Cursor Position (home -> reset line cursor if at top)
            if params.isEmpty || params == "1;1" {
                currentLineCursorOffset = 0
            }
        default:
            // 其他光标/滚动/模式控制码静默消费，防止原始控制字符泄漏
            break
        }
    }

    private func handlePTYOutput(_ rawChunk: String) {
        guard let storage = outputView.textStorage else { return }
        let input = pendingEscapeBuffer + rawChunk
        pendingEscapeBuffer = ""

        let scalars = Array(input.unicodeScalars)
        let n = scalars.count
        var i = 0
        var plainBuf = ""

        storage.beginEditing()
        while i < n {
            let s = scalars[i]

            if s == "\u{07}" { // BEL
                i += 1
                continue
            }

            if s == "\r" {
                if !plainBuf.isEmpty {
                    writeToCurrentLine(plainBuf, in: storage)
                    plainBuf = ""
                }
                // CRLF 视为普通换行；单独的 \r 将光标移回当前行首而不立即清空（匹配真实 VT100/xterm）
                if i + 1 < n && scalars[i + 1] == "\n" {
                    storage.append(NSAttributedString(string: "\n", attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
                    ]))
                    currentLineCursorOffset = 0
                    i += 2
                } else {
                    currentLineCursorOffset = 0
                    i += 1
                }
                continue
            }

            if s == "\n" {
                if !plainBuf.isEmpty {
                    writeToCurrentLine(plainBuf, in: storage)
                    plainBuf = ""
                }
                storage.append(NSAttributedString(string: "\n", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
                ]))
                currentLineCursorOffset = 0
                i += 1
                continue
            }

            if s == "\u{08}" { // BS: 光标左移 1 位（不直接删除字符，由后续空格或 \e[K 决定擦除）
                if !plainBuf.isEmpty {
                    writeToCurrentLine(plainBuf, in: storage)
                    plainBuf = ""
                }
                currentLineCursorOffset = max(0, currentLineCursorOffset - 1)
                i += 1
                continue
            }

            if s == "\u{1B}" { // ESC
                if !plainBuf.isEmpty {
                    writeToCurrentLine(plainBuf, in: storage)
                    plainBuf = ""
                }
                if i + 1 >= n {
                    pendingEscapeBuffer = "\u{1B}"
                    break
                }
                let next = scalars[i + 1]
                if next == "[" {
                    // CSI: ESC [ <params> <final 0x40...0x7E>
                    var j = i + 2
                    var params = ""
                    var foundFinal: UnicodeScalar?
                    var overflowed = false
                    while j < n {
                        let c = scalars[j]
                        if c.value >= 0x40 && c.value <= 0x7E {
                            foundFinal = c
                            break
                        }
                        // 仅接受合法 CSI 参数/中间字节并封顶 128B
                        if c.value < 0x20 || c.value > 0x3F || params.utf8.count >= 128 {
                            overflowed = true
                            break
                        }
                        params.unicodeScalars.append(c)
                        j += 1
                    }
                    if overflowed {
                        i = min(j + 1, n)
                    } else if let finalScalar = foundFinal {
                        applyCSISequence(params: params, finalByte: Character(finalScalar), in: storage)
                        i = j + 1
                    } else {
                        let tail = String(String.UnicodeScalarView(scalars[i..<n]))
                        pendingEscapeBuffer = tail.utf8.count <= 2048 ? tail : ""
                        break
                    }
                } else if next == "]" {
                    // OSC: ESC ] ... (BEL | ESC \)
                    var j = i + 2
                    var terminated = false
                    while j < n {
                        if scalars[j] == "\u{07}" {
                            i = j + 1
                            terminated = true
                            break
                        }
                        if scalars[j] == "\u{1B}" && j + 1 < n && scalars[j + 1] == "\\" {
                            i = j + 2
                            terminated = true
                            break
                        }
                        j += 1
                    }
                    if !terminated {
                        if n - i < 2048 {
                            pendingEscapeBuffer = String(String.UnicodeScalarView(scalars[i..<n]))
                        }
                        break
                    }
                } else if next == "(" || next == ")" || next == "*" || next == "+" {
                    // 字符集选择序列 ESC ( B 等（3 字节）
                    if i + 2 < n {
                        i += 3
                    } else {
                        pendingEscapeBuffer = String(String.UnicodeScalarView(scalars[i..<n]))
                        break
                    }
                } else {
                    // 单字符 ESC 序列（如 \e=、\e>、\eM）
                    i += 2
                }
                continue
            }

            plainBuf.unicodeScalars.append(s)
            i += 1
        }

        if !plainBuf.isEmpty {
            writeToCurrentLine(plainBuf, in: storage)
        }

        if storage.length > 80_000 {
            let cut = storage.length - 50_000
            storage.deleteCharacters(in: NSRange(location: 0, length: cut))
            let lineLen = storage.length - currentLineStart(in: storage)
            currentLineCursorOffset = min(currentLineCursorOffset, lineLen)
        }
        storage.endEditing()
        outputView.scrollToEndOfDocument(nil)
    }

    // MARK: - Bottom Input Bar History & Tab Completion

    private static func loadPersistentShellHistory(limit: Int = 200) -> [String] {
        let histURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zsh_history")
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(histURL) else { return [] }
        // O_NOFOLLOW + S_ISREG + 仅尾读最后 256 KB，避免超大历史或软链/FIFO 阻塞
        let fd = open(histURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0 else { return [] }
        let maxRead: off_t = 256 * 1024
        let startOffset = max(0, st.st_size - maxRead)
        if startOffset > 0 { _ = lseek(fd, startOffset, SEEK_SET) }
        let toRead = Int(min(st.st_size, maxRead))
        var buf = [UInt8](repeating: 0, count: toRead)
        let n = Darwin.read(fd, &buf, toRead)
        guard n > 0 else { return [] }
        let data = Data(buf[0..<n])
        let raw = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        var result: [String] = []
        var seen: Set<String> = []
        for line in raw.components(separatedBy: .newlines).reversed() {
            var cmd = line
            // 剥离 zsh EXTENDED_HISTORY 前缀（形如 ": 1712345678:0;git status"）
            if cmd.hasPrefix(": "), let semiIdx = cmd.firstIndex(of: ";") {
                cmd = String(cmd[cmd.index(after: semiIdx)...])
            }
            let trimmed = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            result.append(trimmed)
            if result.count >= limit { break }
        }
        return result.reversed()
    }

    private func resetTabCompletionState() {
        tabCompletionBaseText = ""
        tabCompletionTokenRange = NSRange(location: 0, length: 0)
        tabCompletionCandidates = []
        tabCompletionIndex = -1
    }

    private func handleInputTabCompletion() {
        let fullText = inputTextView.string
        let nsText = fullText as NSString
        let cursorLoc = inputTextView.selectedRange().location

        // 连续按 Tab：在候选列表中循环切换
        if !tabCompletionCandidates.isEmpty && tabCompletionIndex >= 0 {
            tabCompletionIndex = (tabCompletionIndex + 1) % tabCompletionCandidates.count
            applyTabCandidate(tabCompletionCandidates[tabCompletionIndex])
            return
        }

        // 提取光标前的当前 token（保留反斜杠转义空格）
        var tokenStart = cursorLoc
        while tokenStart > 0 {
            let ch = nsText.character(at: tokenStart - 1)
            if ch == 0x20 || ch == 0x09 || ch == 0x0A { // space / tab / newline
                if tokenStart >= 2 && nsText.character(at: tokenStart - 2) == 0x5C { // '\ '
                    tokenStart -= 2
                    continue
                }
                break
            }
            tokenStart -= 1
        }

        let tokenRange = NSRange(location: tokenStart, length: cursorLoc - tokenStart)
        let rawToken = nsText.substring(with: tokenRange)
        let unescapedToken = Self.unescapeShellToken(rawToken)
        let isFirstToken = nsText.substring(to: tokenStart).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let candidates = buildTabCompletionCandidates(for: unescapedToken, isFirstToken: isFirstToken)
        guard !candidates.isEmpty else {
            NSSound.beep()
            return
        }

        tabCompletionBaseText = fullText
        tabCompletionTokenRange = tokenRange
        tabCompletionCandidates = candidates

        if candidates.count == 1 {
            let single = candidates[0]
            let suffix = single.hasSuffix("/") ? "" : " "
            applyTabCandidate(single + suffix)
            resetTabCompletionState()
            return
        }

        // 多候选时优先补全最长公共前缀；若公共前缀已无增长，则直接切入候选循环
        let lcp = Self.longestCommonPrefix(candidates)
        if lcp.count > rawToken.count {
            applyTabCandidate(lcp)
            tabCompletionIndex = -1
            tabCompletionCandidates = []
        } else {
            tabCompletionIndex = 0
            applyTabCandidate(candidates[0])
        }
    }

    private func applyTabCandidate(_ replacement: String) {
        let baseNS = tabCompletionBaseText as NSString
        guard tabCompletionTokenRange.location + tabCompletionTokenRange.length <= baseNS.length else {
            resetTabCompletionState()
            return
        }
        let updated = baseNS.replacingCharacters(in: tabCompletionTokenRange, with: replacement)
        isApplyingTabCompletion = true
        inputTextView.string = updated
        let newCaret = tabCompletionTokenRange.location + (replacement as NSString).length
        inputTextView.setSelectedRange(NSRange(location: newCaret, length: 0))
        inputTextView.needsDisplay = true
        updateInputHeight()
        isApplyingTabCompletion = false
    }

    private func buildTabCompletionCandidates(for token: String, isFirstToken: Bool) -> [String] {
        let fm = FileManager.default
        let looksLikePath = token.contains("/") || token.hasPrefix("~") || token.hasPrefix(".")

        if isFirstToken && !looksLikePath {
            var matches: Set<String> = []
            let lower = token.lowercased()

            let builtins = [
                "cd", "ls", "ll", "pwd", "cat", "echo", "mkdir", "rm", "cp", "mv", "touch",
                "chmod", "chown", "find", "grep", "rg", "sed", "awk", "head", "tail", "less",
                "git", "swift", "python3", "pip3", "node", "npm", "brew", "open", "clear",
                "zip", "unzip", "tar", "ffmpeg", "ffprobe", "curl", "which", "history", "exit"
            ]
            for b in builtins where b.lowercased().hasPrefix(lower) {
                matches.insert(b)
            }

            // 加入用户配置的个人快捷脚本与常用 PATH 可执行文件
            var searchDirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
            if let customDir = ThemeConfig.load().customScriptsDirectoryPath, !customDir.isEmpty {
                searchDirs.insert((customDir as NSString).expandingTildeInPath, at: 0)
            }
            for dirPath in searchDirs {
                guard let names = try? fm.contentsOfDirectory(atPath: dirPath) else { continue }
                for name in names where !name.hasPrefix(".") && name.lowercased().hasPrefix(lower) {
                    matches.insert(name)
                    if matches.count >= 80 { break }
                }
                if matches.count >= 80 { break }
            }

            // 同时兼容当前目录下的文件/文件夹补全
            for pathMatch in pathCompletionCandidates(for: token) {
                matches.insert(pathMatch)
            }
            return matches.sorted()
        }

        return pathCompletionCandidates(for: token)
    }

    private func pathCompletionCandidates(for token: String) -> [String] {
        let fm = FileManager.default
        let dirPrefix: String
        let namePrefix: String
        let searchDirURL: URL

        if let lastSlash = token.lastIndex(of: "/") {
            dirPrefix = String(token[...lastSlash])
            namePrefix = String(token[token.index(after: lastSlash)...])
            let expandedPrefix = (dirPrefix as NSString).expandingTildeInPath
            if expandedPrefix.hasPrefix("/") {
                searchDirURL = URL(fileURLWithPath: expandedPrefix, isDirectory: true)
            } else {
                searchDirURL = currentDir.appendingPathComponent(expandedPrefix, isDirectory: true)
            }
        } else if token == "~" {
            return ["~/"]
        } else {
            dirPrefix = ""
            namePrefix = token
            searchDirURL = currentDir
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: searchDirURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else {
            return []
        }

        let showHidden = namePrefix.hasPrefix(".")
        let lowerPrefix = namePrefix.lowercased()
        var results: [String] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if !showHidden && name.hasPrefix(".") { continue }
            guard name.lowercased().hasPrefix(lowerPrefix) else { continue }
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            // 完整转义目录前缀与文件名中的全部 POSIX Shell 元字符，阻断二级 Tab 补全命令注入
            let candidate = Self.formatEscapedPathCandidate(dirPrefix: dirPrefix, entryName: name, isDirectory: isDir)
            results.append(candidate)
        }
        return results.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    internal static func formatEscapedPathCandidate(dirPrefix: String, entryName: String, isDirectory: Bool) -> String {
        let combinedRaw = dirPrefix + entryName + (isDirectory ? "/" : "")
        if combinedRaw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return PTYSession.ansiCEscape(combinedRaw)
        }
        let escapedDir: String
        if dirPrefix.isEmpty {
            escapedDir = ""
        } else {
            var pieces: [String] = []
            let startsWithSlash = dirPrefix.hasPrefix("/")
            let endsWithSlash = dirPrefix.hasSuffix("/")
            var rawComps = dirPrefix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if startsWithSlash, !rawComps.isEmpty { rawComps.removeFirst() }
            if endsWithSlash, !rawComps.isEmpty { rawComps.removeLast() }
            for (idx, comp) in rawComps.enumerated() {
                if comp.isEmpty { continue }
                if idx == 0 && !startsWithSlash && comp == "~" {
                    pieces.append("~")
                } else {
                    pieces.append(Self.escapeShellToken(comp))
                }
            }
            escapedDir = (startsWithSlash ? "/" : "") + pieces.joined(separator: "/") + (endsWithSlash ? "/" : "")
        }
        let escapedName = Self.escapeShellToken(entryName)
        return escapedDir + escapedName + (isDirectory ? "/" : "")
    }

    /// 循环剥离所有嵌套/分片 bracketed paste 终结序列与 ESC/C1/危险控制字节直至收敛
    internal static func sanitizeForBracketedPaste(_ raw: String) -> String {
        let markers = ["\u{1B}[200~", "\u{1B}[201~", "\u{9B}200~", "\u{9B}201~"]
        var current = raw
        while true {
            var next = current
            for m in markers {
                next = next.replacingOccurrences(of: m, with: "")
            }
            next = String(next.unicodeScalars.filter { scalar in
                let v = scalar.value
                if v == 0x1B || v == 0x9B { return false } // 彻底阻断 ESC/C1 构造残片重组
                if v == 0x09 || v == 0x0A || v == 0x0D { return true }
                return v >= 0x20 && v != 0x7F
            })
            if next == current { break }
            current = next
        }
        return current
    }

    /// 完整转义 POSIX Shell 元字符（若含换行/控制字符则使用 ANSI-C $'...' 引用）
    internal static func escapeShellToken(_ raw: String) -> String {
        if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return PTYSession.ansiCEscape(raw)
        }
        let meta: Set<Character> = [" ", "\t", ";", "&", "|", "(", ")", "<", ">", "`", "$", "\"", "'", "\\", "*", "?", "[", "]", "{", "}", "~", "#", "!", "="]
        var out = ""
        out.reserveCapacity(raw.count + 8)
        for ch in raw {
            if meta.contains(ch) {
                out.append("\\")
            }
            out.append(ch)
        }
        return out
    }

    internal static func unescapeShellToken(_ raw: String) -> String {
        var out = ""
        var escaping = false
        for ch in raw {
            if escaping {
                out.append(ch)
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func longestCommonPrefix(_ strings: [String]) -> String {
        guard var prefix = strings.first else { return "" }
        for s in strings.dropFirst() {
            while !s.hasPrefix(prefix) && !prefix.isEmpty {
                prefix.removeLast()
            }
            if prefix.isEmpty { break }
        }
        return prefix
    }

    private func submitCommand() {
        let cmd = inputTextView.string
        guard !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        resetTabCompletionState()
        if commandHistory.last != cmd {
            commandHistory.append(cmd)
            if commandHistory.count > 200 { commandHistory.removeFirst() }
        }
        historyCursor = commandHistory.count

        if !pty.isRunning {
            ansiParser.reset()
            currentLineCursorOffset = 0
            pendingEscapeBuffer = ""
            bracketedPasteEnabled = false
            startPTYWithCurrentSize()
        }
        pty.send(command: cmd)
        inputTextView.string = ""
        inputTextView.needsDisplay = true
        updateInputHeight()
    }

    private func navigateHistory(delta: Int) {
        guard !commandHistory.isEmpty else { return }
        resetTabCompletionState()
        historyCursor = max(0, min(commandHistory.count, historyCursor + delta))
        inputTextView.string = (historyCursor < commandHistory.count) ? commandHistory[historyCursor] : ""
        inputTextView.setSelectedRange(NSRange(location: (inputTextView.string as NSString).length, length: 0))
        inputTextView.needsDisplay = true
        updateInputHeight()
    }

    public func textDidChange(_ notification: Notification) {
        if !isApplyingTabCompletion {
            resetTabCompletionState()
        }
        inputTextView.needsDisplay = true
        updateInputHeight()
    }

    private func updateInputHeight() {
        guard let layoutManager = inputTextView.layoutManager,
              let textContainer = inputTextView.textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer).height + 12
        let target = max(30, min(112, ceil(used)))
        if abs((inputHeightConstraint?.constant ?? 30) - target) > 0.5 {
            inputHeightConstraint?.constant = target
            view.layoutSubtreeIfNeeded()
        }
    }

    @objc private func sendInterrupt() {
        if pty.isRunning {
            pty.sendRaw("\u{03}")
        }
        focusTerminal()
    }

    @objc private func syncCurrentDirNow() {
        ensureStarted(at: currentDir)
        pty.syncDirectory(currentDir)
    }

    @objc private func clearOutput() {
        ansiParser.reset()
        currentLineCursorOffset = 0
        pendingEscapeBuffer = ""
        outputView.textStorage?.setAttributedString(NSAttributedString())
        if pty.isRunning {
            pty.sendRaw("\u{0C}")
        }
        focusTerminal()
    }

    @objc private func restartShell() {
        ansiParser.reset()
        currentLineCursorOffset = 0
        pendingEscapeBuffer = ""
        outputView.textStorage?.setAttributedString(NSAttributedString())
        startPTYWithCurrentSize()
        focusTerminal()
    }

    @objc private func openInSystemTerminal() {
        SystemIntegrationService.openInSystemTerminal(directory: currentDir)
    }
}

/// 直接将所有按键透传给 PTY 的原生交互式终端视图（支持直接拖入文件/文件夹自动粘贴转义路径）
@MainActor
private final class InteractiveTerminalTextView: NSTextView {
    var onSendRaw: ((String) -> Void)?
    var onClearScreen: (() -> Void)?
    var isBracketedPasteEnabled: (() -> Bool)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.isEmpty ? [] : .copy
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return !urls.isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        let escaped = urls.map { CustomScriptsService.shellEscape($0.path) }.joined(separator: " ") + " "
        window?.makeFirstResponder(self)
        onSendRaw?(escaped)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // ⌘C 复制选中文本 / ⌘V 粘贴到终端 / ⌘K 清屏 / ⌘A 全选
        if flags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if key == "v" {
                if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
                    if str.contains("\n") || str.contains("\r") {
                        // 多行粘贴防误执行：包裹 Bracketed Paste 序列并在超 1 行时弹出确认
                        let lines = str.components(separatedBy: .newlines).filter { !$0.isEmpty }
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = L("确认向终端粘贴多行文本（共 \(max(1, lines.count)) 行）？", "Paste Multi-Line Text (\(max(1, lines.count)) lines) into Terminal?")
                        let preview = String(str.prefix(240))
                        alert.informativeText = L("包含换行符的文本可能会立即触发多条 Shell 命令执行。请确认内容安全：\n\n\(preview)", "Text containing newlines may immediately execute multiple shell commands. Verify before pasting:\n\n\(preview)")
                        alert.addButton(withTitle: L("安全粘贴", "Paste Safely"))
                        alert.addButton(withTitle: L("取消", "Cancel"))
                        guard alert.runModal() == .alertFirstButtonReturn else { return }
                        if isBracketedPasteEnabled?() == true {
                            let sanitized = TerminalDrawerController.sanitizeForBracketedPaste(str)
                            onSendRaw?("\u{1B}[200~" + sanitized + "\u{1B}[201~")
                        } else {
                            onSendRaw?(str)
                        }
                    } else {
                        onSendRaw?(str)
                    }
                }
                return
            }
            if key == "c" && selectedRange().length > 0 {
                copy(nil)
                return
            }
            if key == "k" {
                onClearScreen?()
                return
            }
            if key == "a" {
                selectAll(nil)
                return
            }
            super.keyDown(with: event)
            return
        }

        // Ctrl + 字母控制字节（Ctrl+C, Ctrl+D, Ctrl+L, Ctrl+Z, Ctrl+A, Ctrl+E 等）
        if flags.contains(.control), let chars = event.charactersIgnoringModifiers?.lowercased(), let scalar = chars.unicodeScalars.first {
            let val = scalar.value
            if val >= 0x61 && val <= 0x7A {
                let ctrlCode = val - 0x60
                if let ctrlScalar = UnicodeScalar(ctrlCode) {
                    onSendRaw?(String(ctrlScalar))
                    return
                }
            }
        }

        switch event.keyCode {
        case 36, 76: // Return / Enter
            onSendRaw?("\r")
            return
        case 51: // Backspace
            onSendRaw?("\u{7F}")
            return
        case 117: // Forward Delete
            onSendRaw?("\u{1B}[3~")
            return
        case 48: // Tab
            onSendRaw?("\t")
            return
        case 53: // Escape
            onSendRaw?("\u{1B}")
            return
        case 126: // Up Arrow
            onSendRaw?("\u{1B}[A")
            return
        case 125: // Down Arrow
            onSendRaw?("\u{1B}[B")
            return
        case 124: // Right Arrow
            onSendRaw?("\u{1B}[C")
            return
        case 123: // Left Arrow
            onSendRaw?("\u{1B}[D")
            return
        default:
            if let chars = event.characters, !chars.isEmpty {
                onSendRaw?(chars)
                return
            }
        }
        super.keyDown(with: event)
    }
}

/// 支持 Shift+Return 换行自动变大、Return 直接执行、↑/↓ 历史、Tab 补全与文件拖入粘贴路径的多行命令输入框
@MainActor
private final class GrowingCommandTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onHistoryUp: (() -> Void)?
    var onHistoryDown: (() -> Void)?
    var onTabComplete: (() -> Void)?
    var placeholderText: String = ""

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        let escaped = urls.map { CustomScriptsService.shellEscape($0.path) }.joined(separator: " ") + " "
        insertText(escaped, replacementRange: selectedRange())
        window?.makeFirstResponder(self)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !placeholderText.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
            let pt = NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height)
            (placeholderText as NSString).draw(at: pt, withAttributes: attrs)
        }
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            if flags.contains(.shift) {
                insertNewline(nil)
                return
            } else {
                onSubmit?()
                return
            }
        }
        if event.keyCode == 48 && flags.isEmpty { // Tab 自动补全
            onTabComplete?()
            return
        }
        if !string.contains("\n") {
            if event.keyCode == 126 {
                onHistoryUp?()
                return
            }
            if event.keyCode == 125 {
                onHistoryDown?()
                return
            }
        }
        super.keyDown(with: event)
    }
}
