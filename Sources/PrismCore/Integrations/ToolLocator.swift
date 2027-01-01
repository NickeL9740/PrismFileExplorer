import Foundation

public struct CommandResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public var succeeded: Bool { exitCode == 0 && !timedOut }
}

public enum ToolLocator {
    private static let searchDirs = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin"
    ]

    public static func locate(_ name: String) -> String? {
        let fm = FileManager.default
        for dir in searchDirs {
            let path = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let path = "\(dir)/\(name)"
                if fm.isExecutableFile(atPath: path) {
                    return path
                }
            }
        }
        return nil
    }

    public static var ffmpegPath: String? { locate("ffmpeg") }
    public static var ffprobePath: String? { locate("ffprobe") }
    public static var sevenZipPath: String? { locate("7z") ?? locate("7zz") ?? locate("7za") }
    public static var unarPath: String? { locate("unar") }
    public static var gitPath: String? { locate("git") }
    public static var unzipPath: String? { locate("unzip") }
    public static var tarPath: String? { locate("tar") }
    public static var magickPath: String? { locate("magick") }
    public static var zstdPath: String? { locate("zstd") }

    /// 单流输出最大读取字节数（16 MB），防止失控子进程 stdout/stderr 无限吐字导致宿主 OOM
    public static let maxCapturedOutputBytes = 16 * 1024 * 1024

    /// 可取消令牌：允许调用方在关闭预览窗/阅读器时立即向独立进程组发送 SIGTERM→SIGKILL
    /// 通过 `hasExited` + `markExited()` 防止已回收子进程的 PID 被系统复用后遭延迟 SIGKILL 误杀。
    public final class ProcessCancelToken: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var hasExited = false
        private weak var process: Process?
        private var spawnedPID: pid_t = 0

        public init() {}

        public var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }

        public var isExited: Bool {
            lock.lock(); defer { lock.unlock() }
            return hasExited
        }

        @discardableResult
        public func attach(_ process: Process) -> Bool {
            lock.lock()
            let wasCancelled = cancelled
            if !wasCancelled {
                self.process = process
                self.hasExited = false
            }
            lock.unlock()
            return !wasCancelled
        }

        @discardableResult
        fileprivate func attachPID(_ pid: pid_t) -> Bool {
            lock.lock()
            let wasCancelled = cancelled
            if !wasCancelled {
                self.spawnedPID = pid
                self.hasExited = false
            }
            lock.unlock()
            return !wasCancelled
        }

        /// 子进程经 `waitpid` 回收后立即调用，阻断尚未触发的延迟 SIGKILL 误杀复用 PID
        public func markExited() {
            lock.lock()
            hasExited = true
            process = nil
            spawnedPID = 0
            lock.unlock()
        }

        fileprivate func detach() {
            markExited()
        }

        public func cancel() {
            lock.lock()
            cancelled = true
            let alreadyExited = hasExited
            let proc = process
            let pid = spawnedPID > 0 ? spawnedPID : (proc?.processIdentifier ?? 0)
            process = nil
            spawnedPID = 0
            lock.unlock()

            guard !alreadyExited else { return }

            if pid > 0 {
                if getpgid(pid) == pid {
                    _ = kill(-pid, SIGTERM)
                } else {
                    _ = kill(pid, SIGTERM)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let exited = self.hasExited
                    self.lock.unlock()
                    guard !exited else { return }
                    if kill(pid, 0) == 0 {
                        if getpgid(pid) == pid {
                            _ = kill(-pid, SIGKILL)
                        }
                        _ = kill(pid, SIGKILL)
                    }
                }
            } else if let proc, proc.isRunning {
                proc.terminate()
            }
        }
    }

    /// 容错 UTF-8 解码：当字节上限截断落在多字节中文/Emoji 字符中间时，
    /// 绝不返回空字符串或静默丢弃整行，而是保留已截断前的全部有效文本。
    public static func decodeUTF8Safe(_ data: Data) -> String {
        if let exact = String(data: data, encoding: .utf8) {
            return exact
        }
        return String(decoding: data, as: UTF8.self)
    }

    private final class PipeDrainStopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopDeadline: Date?

        func arm(drainSeconds: TimeInterval) {
            lock.lock()
            stopDeadline = Date().addingTimeInterval(max(0.05, drainSeconds))
            lock.unlock()
        }

        func hasExpired() -> Bool {
            lock.lock()
            let dl = stopDeadline
            lock.unlock()
            guard let dl else { return false }
            return Date() >= dl
        }
    }

    private static func readHandleCapped(
        _ handle: FileHandle,
        maxBytes: Int,
        stopFlag: PipeDrainStopFlag? = nil,
        onLine: (@Sendable (String) -> Void)? = nil
    ) -> Data {
        var collected = Data()
        var truncated = false
        let fd = handle.fileDescriptor
        let origFlags = fcntl(fd, F_GETFL, 0)
        if origFlags >= 0 {
            _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
        }
        var buf = [UInt8](repeating: 0, count: 65536)
        var lineBuf = Data()
        let maxLineBytes = 512 * 1024

        func flushLine(_ raw: Data) {
            guard let onLine else { return }
            var trimmed = raw
            if trimmed.last == 0x0D { // \r
                trimmed.removeLast()
            }
            onLine(decodeUTF8Safe(trimmed))
        }

        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if !truncated {
                    let remaining = maxBytes - collected.count
                    if n <= remaining {
                        collected.append(contentsOf: buf[0..<n])
                    } else {
                        if remaining > 0 {
                            collected.append(contentsOf: buf[0..<remaining])
                        }
                        truncated = true
                    }
                }
                if onLine != nil {
                    var start = 0
                    for idx in 0..<n {
                        if buf[idx] == 0x0A { // \n
                            let segLen = idx - start
                            if segLen > 0 && lineBuf.count < maxLineBytes {
                                let take = min(segLen, maxLineBytes - lineBuf.count)
                                lineBuf.append(contentsOf: buf[start..<(start + take)])
                            }
                            flushLine(lineBuf)
                            lineBuf.removeAll(keepingCapacity: true)
                            start = idx + 1
                        }
                    }
                    if start < n && lineBuf.count < maxLineBytes {
                        let take = min(n - start, maxLineBytes - lineBuf.count)
                        lineBuf.append(contentsOf: buf[start..<(start + take)])
                    }
                }
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if stopFlag?.hasExpired() == true {
                        break
                    }
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let pr = Darwin.poll(&pfd, 1, 50)
                    if pr < 0 && errno != EINTR { break }
                    if pr == 0 && stopFlag?.hasExpired() == true { break }
                    continue
                }
                break
            }
        }
        if onLine != nil && !lineBuf.isEmpty {
            flushLine(lineBuf)
        }
        return collected
    }

    /// 安全执行外部命令：使用 posix_spawn + POSIX_SPAWN_SETPGROUP 在 exec 前原子建立独立进程组，
    /// 确保超时/取消时 kill(-pid, ...) 彻底清理所有孙子进程；stdout/stderr 上限 16 MB 防止 OOM。
    /// 可选 `onStdoutLine` 按行流式回调 stdout（用于 Addon NDJSON 进度汇报）。
    public static func run(
        executable: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        stdinData: Data? = nil,
        environment: [String: String]? = nil,
        timeoutSeconds: TimeInterval = 15.0,
        cancelToken: ProcessCancelToken? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        onStderrLine: (@Sendable (String) -> Void)? = nil
    ) -> CommandResult {
        if cancelToken?.isCancelled == true {
            return CommandResult(exitCode: -2, stdout: "", stderr: "cancelled", timedOut: false)
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        var inPipe: Pipe?
        var nullFD: Int32 = -1

        if stdinData != nil {
            inPipe = Pipe()
        } else {
            nullFD = open("/dev/null", O_RDONLY)
        }

        defer {
            if nullFD >= 0 { close(nullFD) }
        }

        var fileActions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        if let inPipe {
            posix_spawn_file_actions_adddup2(&fileActions, inPipe.fileHandleForReading.fileDescriptor, STDIN_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, inPipe.fileHandleForReading.fileDescriptor)
            posix_spawn_file_actions_addclose(&fileActions, inPipe.fileHandleForWriting.fileDescriptor)
        } else if nullFD >= 0 {
            posix_spawn_file_actions_adddup2(&fileActions, nullFD, STDIN_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, nullFD)
        }
        posix_spawn_file_actions_adddup2(&fileActions, outPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outPipe.fileHandleForReading.fileDescriptor)
        posix_spawn_file_actions_addclose(&fileActions, outPipe.fileHandleForWriting.fileDescriptor)

        posix_spawn_file_actions_adddup2(&fileActions, errPipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, errPipe.fileHandleForReading.fileDescriptor)
        posix_spawn_file_actions_addclose(&fileActions, errPipe.fileHandleForWriting.fileDescriptor)

        if let currentDirectory {
            _ = currentDirectory.path.withCString { cPath in
                posix_spawn_file_actions_addchdir_np(&fileActions, cPath)
            }
        }

        var spawnAttrs: posix_spawnattr_t? = nil
        posix_spawnattr_init(&spawnAttrs)
        defer { posix_spawnattr_destroy(&spawnAttrs) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&spawnAttrs, flags)
        posix_spawnattr_setpgroup(&spawnAttrs, 0)

        let allArgs = [executable] + arguments
        var cArgs: [UnsafeMutablePointer<CChar>?] = allArgs.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil { free(ptr) }
        }

        let envDict = environment ?? ProcessInfo.processInfo.environment
        var cEnvs: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") }
        cEnvs.append(nil)
        defer {
            for ptr in cEnvs where ptr != nil { free(ptr) }
        }

        var childPID: pid_t = 0
        let spawnErr = executable.withCString { cExec in
            posix_spawn(&childPID, cExec, &fileActions, &spawnAttrs, &cArgs, &cEnvs)
        }

        // 无论成功与否，父进程立即关闭子进程端描述符，否则读取端永不 EOF
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        if let inPipe {
            try? inPipe.fileHandleForReading.close()
        }

        guard spawnErr == 0, childPID > 0 else {
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            if let inPipe { try? inPipe.fileHandleForWriting.close() }
            let msg = String(cString: strerror(spawnErr))
            return CommandResult(exitCode: -1, stdout: "", stderr: msg, timedOut: false)
        }

        if let cancelToken, !cancelToken.attachPID(childPID) {
            _ = kill(-childPID, SIGKILL)
            var st: Int32 = 0
            _ = waitpid(childPID, &st, 0)
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            if let inPipe { try? inPipe.fileHandleForWriting.close() }
            return CommandResult(exitCode: -2, stdout: "", stderr: "cancelled", timedOut: false)
        }
        defer { cancelToken?.detach() }

        if let data = stdinData, let p = inPipe {
            DispatchQueue.global(qos: .userInitiated).async {
                defer { try? p.fileHandleForWriting.close() }
                _ = fcntl(p.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                let chunkSize = 64 * 1024
                var offset = 0
                while offset < data.count {
                    if cancelToken?.isCancelled == true { break }
                    let end = min(offset + chunkSize, data.count)
                    do {
                        try p.fileHandleForWriting.write(contentsOf: data[offset..<end])
                    } catch {
                        break
                    }
                    offset = end
                }
            }
        }

        final class LockedDataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()
            func set(_ data: Data) {
                lock.lock(); storage = data; lock.unlock()
            }
            func get() -> Data {
                lock.lock(); defer { lock.unlock() }
                return storage
            }
        }

        final class ExitStatusBox: @unchecked Sendable {
            private let lock = NSLock()
            private var code: Int32 = -1
            func set(_ value: Int32) {
                lock.lock(); code = value; lock.unlock()
            }
            func get() -> Int32 {
                lock.lock(); defer { lock.unlock() }
                return code
            }
        }

        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let readGroup = DispatchGroup()
        let drainStopFlag = PipeDrainStopFlag()

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                try? outPipe.fileHandleForReading.close()
                readGroup.leave()
            }
            outBox.set(readHandleCapped(outPipe.fileHandleForReading, maxBytes: maxCapturedOutputBytes, stopFlag: drainStopFlag, onLine: onStdoutLine))
        }

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                try? errPipe.fileHandleForReading.close()
                readGroup.leave()
            }
            errBox.set(readHandleCapped(errPipe.fileHandleForReading, maxBytes: maxCapturedOutputBytes, stopFlag: drainStopFlag, onLine: onStderrLine))
        }

        let exitCond = NSCondition()
        var childExited = false
        let exitBox = ExitStatusBox()
        DispatchQueue.global(qos: .userInitiated).async {
            var status: Int32 = 0
            while true {
                let res = waitpid(childPID, &status, 0)
                if res == -1 && errno == EINTR { continue }
                break
            }
            cancelToken?.markExited()
            if (status & 0x7f) == 0 {
                exitBox.set((status >> 8) & 0xff)
            } else {
                let sig = status & 0x7f
                exitBox.set(128 + sig)
            }
            exitCond.lock(); childExited = true; exitCond.broadcast(); exitCond.unlock()
        }

        func waitForExit(seconds: Double) -> Bool {
            let deadline = Date().addingTimeInterval(max(0.05, seconds))
            exitCond.lock()
            defer { exitCond.unlock() }
            while !childExited {
                if !exitCond.wait(until: deadline) { return childExited }
            }
            return true
        }
        var timedOut = false
        if !waitForExit(seconds: timeoutSeconds) {
            timedOut = true
            _ = kill(-childPID, SIGTERM)
            if !waitForExit(seconds: 0.8) {
                _ = kill(-childPID, SIGKILL)
                _ = kill(childPID, SIGKILL)
                _ = waitForExit(seconds: 0.5)
            }
        }

        // 子进程退出后允许最多 300ms 排空管道缓冲，超时即主动终止读线程避免脱离孙子进程泄漏线程与 FD
        drainStopFlag.arm(drainSeconds: 0.3)
        _ = readGroup.wait(timeout: .now() + 2.0)

        return CommandResult(
            exitCode: exitBox.get(),
            stdout: decodeUTF8Safe(outBox.get()),
            stderr: decodeUTF8Safe(errBox.get()),
            timedOut: timedOut
        )
    }
}
