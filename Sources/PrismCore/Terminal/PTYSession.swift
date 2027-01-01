import Foundation
import Darwin

/// 原生 macOS Darwin forkpty() 交互式伪终端会话
/// - 严格遵循 POSIX async-signal-safe 规范：所有 C 字符串、argv、envp 均在 forkpty() 之前预分配，
/// 子进程仅调用 chdir / execve / _exit，彻底根治 macOS 多线程 AppKit 下 fork 后死锁导致终端无输出的 Bug
/// - 支持窗口尺寸动态同步 (TIOCSWINSZ + SIGWINCH)、完整 ANSI 真彩流、原始控制字节与目录联动
public final class PTYSession: @unchecked Sendable {
    private let stateLock = NSLock()
    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "com.nickel9740.prism.pty", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "com.nickel9740.prism.pty.write", qos: .userInteractive)

    public var onOutput: ((String) -> Void)?
    public var onExit: ((Int32) -> Void)?

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return childPID > 0 && masterFD >= 0
    }

    public init() {}

    deinit {
        stop()
    }

    public func start(workingDirectory: URL, cols: UInt16 = 120, rows: UInt16 = 24) {
        stop()

        // 1. 在 forkpty() 之前于父进程完成全部字符串与环境变量 C 数组构建（100% async-signal-safe）
        let shellPath = ProcessInfo.processInfo.environment["SHELL"].flatMap { !$0.isEmpty ? $0 : nil } ?? "/bin/zsh"
        let dirPath = FileManager.default.fileExists(atPath: workingDirectory.path)
            ? workingDirectory.path
            : FileManager.default.homeDirectoryForCurrentUser.path

        var envDict = ProcessInfo.processInfo.environment
        envDict["TERM"] = "xterm-256color"
        envDict["COLORTERM"] = "truecolor"
        envDict["LANG"] = envDict["LANG"] ?? "en_US.UTF-8"
        envDict["LC_ALL"] = envDict["LC_ALL"] ?? "en_US.UTF-8"
        envDict["TERM_PROGRAM"] = "Prism"
        if envDict["PATH"] == nil || envDict["PATH"]!.isEmpty {
            envDict["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        }

        let cDir = strdup(dirPath)
        let cShell = strdup(shellPath)
        let loginArg0 = strdup("-" + URL(fileURLWithPath: shellPath).lastPathComponent)
        let cInteractive = strdup("-i")
        var argv: [UnsafeMutablePointer<CChar>?] = [loginArg0, cInteractive, nil]

        var envp: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)

        defer {
            if let cDir { free(cDir) }
            if let cShell { free(cShell) }
            if let loginArg0 { free(loginArg0) }
            if let cInteractive { free(cInteractive) }
            for ptr in envp { if let ptr { free(ptr) } }
        }

        var winSize = winsize(ws_row: max(8, rows), ws_col: max(30, cols), ws_xpixel: 0, ws_ypixel: 0)
        var fd: Int32 = -1
        let pid = forkpty(&fd, nil, nil, &winSize)

        if pid < 0 {
            let err = errno
            DispatchQueue.main.async {
                self.onOutput?(L("[Prism Terminal] 无法创建 PTY 会话 (errno=\(err))\n", "[Prism Terminal] Failed to create PTY session (errno=\(err))\n"))
            }
            return
        }

        if pid == 0 {
            // Child process — 严格只调用 POSIX async-signal-safe 系统调用，绝不触发 Swift ARC / ObjC / malloc
            if let cDir { _ = chdir(cDir) }
            if let cShell {
                execve(cShell, &argv, &envp)
            }
            _exit(127)
        }

        // Parent process
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        stateLock.lock()
        masterFD = fd
        childPID = pid
        readSource = source
        stateLock.unlock()

        source.setCancelHandler {
            close(fd)
        }

        var utf8Carry: [UInt8] = []
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let curFD = self.masterFD
            self.stateLock.unlock()
            guard curFD >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = read(curFD, &buffer, buffer.count)
                if n > 0 {
                    var chunk = utf8Carry
                    chunk.append(contentsOf: buffer.prefix(n))
                    utf8Carry.removeAll(keepingCapacity: true)
                    // 保留末尾被 8KB 块截断的 1~3 字节不完整多字节 UTF-8 序列，防止中文字符出现 U+FFFD 乱码
                    var trailingIncomplete = 0
                    let count = chunk.count
                    if count > 0 {
                        var idx = count - 1
                        var contCount = 0
                        while idx >= max(0, count - 3) && (chunk[idx] & 0xC0) == 0x80 {
                            contCount += 1
                            idx -= 1
                        }
                        if idx >= 0 {
                            let lead = chunk[idx]
                            let expectedLen: Int
                            if (lead & 0xE0) == 0xC0 { expectedLen = 2 }
                            else if (lead & 0xF0) == 0xE0 { expectedLen = 3 }
                            else if (lead & 0xF8) == 0xF0 { expectedLen = 4 }
                            else { expectedLen = 1 }
                            if expectedLen > 1 && (contCount + 1) < expectedLen {
                                trailingIncomplete = contCount + 1
                            }
                        }
                    }
                    if trailingIncomplete > 0 {
                        utf8Carry = Array(chunk.suffix(trailingIncomplete))
                        chunk.removeLast(trailingIncomplete)
                    }
                    if !chunk.isEmpty {
                        let str = String(decoding: chunk, as: UTF8.self)
                        DispatchQueue.main.async { self.onOutput?(str) }
                    }
                    if n < buffer.count { break }
                } else if n == 0 {
                    DispatchQueue.main.async {
                        self.stop()
                        self.onExit?(0)
                    }
                    break
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    if errno == EIO {
                        DispatchQueue.main.async {
                            self.stop()
                            self.onExit?(0)
                        }
                    }
                    break
                }
            }
        }
        source.resume()
    }

    public func resize(cols: UInt16, rows: UInt16) {
        stateLock.lock()
        let fd = masterFD
        let pid = childPID
        stateLock.unlock()
        guard fd >= 0 else { return }
        var ws = winsize(ws_row: max(6, rows), ws_col: max(20, cols), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &ws)
        if pid > 0 {
            _ = kill(-pid, SIGWINCH)
        }
    }

    public func send(command: String) {
        guard isRunning else { return }
        let line = command.hasSuffix("\r") || command.hasSuffix("\n") ? command : command + "\r"
        sendRaw(line)
    }

    public func sendRaw(_ raw: String) {
        // 卸载到独立串行 writeQueue，仅在持锁期间 dup(masterFD) 获取内核独立副本后立即解锁，
        // 全程向 dupFD 写入并在 defer 中关闭，既零主线程阻塞又彻底杜绝 stop() 关闭 masterFD 后的 POSIX FD 复用串写竞态。
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty else { return }
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let fd = self.masterFD
            let dupFD: Int32 = fd >= 0 ? fcntl(fd, F_DUPFD_CLOEXEC, 0) : -1
            self.stateLock.unlock()
            guard dupFD >= 0 else { return }
            defer { close(dupFD) }

            bytes.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                var written = 0
                var retryCount = 0
                while written < bytes.count {
                    let n = Darwin.write(dupFD, base.advanced(by: written), bytes.count - written)
                    if n > 0 {
                        written += n
                        retryCount = 0
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        retryCount += 1
                        if retryCount > 100 { break }
                        var pfd = pollfd(fd: dupFD, events: Int16(POLLOUT), revents: 0)
                        _ = poll(&pfd, 1, 20)
                    } else {
                        break
                    }
                }
            }
        }
    }

    /// 检查当前 PTY 前台进程组是否为空闲 Shell 本身（未运行 vim/ssh/python 等交互式子程序）
    public var isShellIdleAtForeground: Bool {
        stateLock.lock()
        let fd = masterFD
        let pid = childPID
        stateLock.unlock()
        guard fd >= 0, pid > 0 else { return false }
        return tcgetpgrp(fd) == pid
    }

    /// 仅当前台进程组确为 Shell 本身时才同步目录；拒绝含 ASCII 控制字节（0x00..0x1F / 0x7F）的路径直注 PTY，杜绝 VINTR/VKILL 命令注入
    public func syncDirectory(_ url: URL) {
        guard isShellIdleAtForeground else { return }
        let path = url.path
        if Self.containsUnsafeTTYControlBytes(path) {
            let safeExpr = Self.ansiCEscape(path)
            send(command: "cd -- \(safeExpr)")
            return
        }
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        send(command: "cd -- '\(escaped)'")
    }

    public static func containsUnsafeTTYControlBytes(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// 将含控制字节或非 ASCII 字节的路径安全编码为 POSIX ANSI-C `$'...'` 十六进制字面量（零原始控制字节与零 Latin-1 损坏）
    public static func ansiCEscape(_ path: String) -> String {
        var out = "$'"
        for byte in path.utf8 {
            if byte < 0x20 || byte == 0x7F || byte >= 0x80 || byte == 0x27 || byte == 0x5C {
                out += String(format: "\\x%02x", byte)
            } else {
                out.append(Character(UnicodeScalar(byte)))
            }
        }
        out.append("'")
        return out
    }

    public func stop() {
        stateLock.lock()
        let source = readSource
        readSource = nil
        let fd = masterFD
        masterFD = -1
        let pid = childPID
        childPID = -1
        stateLock.unlock()

        // close(fd) 唯一交由 DispatchSource.setCancelHandler 执行，彻底消除 FD Use-After-Close
        if let source {
            source.cancel()
        } else if fd >= 0 {
            close(fd)
        }
        if pid > 0 {
            _ = kill(-pid, SIGHUP)
            _ = kill(-pid, SIGTERM)
            DispatchQueue.global(qos: .utility).async {
                var status: Int32 = 0
                for _ in 0..<25 {
                    let r = waitpid(pid, &status, WNOHANG)
                    if r == pid || r == -1 { return }
                    usleep(20_000)
                }
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
                _ = waitpid(pid, &status, 0)
            }
        }
    }
}
