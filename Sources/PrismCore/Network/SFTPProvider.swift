import CryptoKit
import Foundation

/// 原生 SSH ControlMaster + sftp 远程文件系统 Provider
/// 安全硬线：
/// 1. 绝不使用 StrictHostKeyChecking=no；采用独立 known_hosts + TOFU 指纹确认弹窗；
/// 2. 严格校验 host/username/port 并使用 `--` 分隔符，阻断 `-oProxyCommand` 注入；
/// 3. 绝不将密码或私钥口令放入 Process.arguments 或环境变量，仅使用 0700 一次性 SSH_ASKPASS 管道脚本。
public final class SFTPProvider: RemoteVFSProvider, @unchecked Sendable {
    public let bookmark: ServerBookmark
    private let secret: String?
    private let tofuApprover: SSHHostKeyApprovalHandler?
    private let validHost: String
    private let validUser: String
    private let validPort: Int
    private let knownHostsURL: URL
    private let controlDirURL: URL
    private let controlSocketPath: String
    private let cleanupLock = NSLock()
    private var cleanedUp: Bool = false

    public init(
        bookmark: ServerBookmark,
        secret: String?,
        tofuApprover: SSHHostKeyApprovalHandler? = nil,
        knownHostsURL: URL? = nil
    ) throws {
        self.validHost = try RemoteInputValidator.validateHost(bookmark.host)
        self.validUser = try RemoteInputValidator.validateUsername(bookmark.username)
        self.validPort = try RemoteInputValidator.validatePort(bookmark.effectivePort)
        self.bookmark = bookmark
        self.secret = secret
        self.tofuApprover = tofuApprover

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let prismDir = appSupport.appendingPathComponent("Prism", isDirectory: true)
        try? FileManager.default.createDirectory(at: prismDir, withIntermediateDirectories: true)
        self.knownHostsURL = knownHostsURL ?? prismDir.appendingPathComponent("known_hosts")

        // UNIX domain socket 路径必须短于 104 字节且不含空格；使用 POSIX mkdtemp 原子独占创建 0700 目录并做 lstat 属主校验
        let ctrlDir = try Self.createExclusiveTempDirectory(prefix: "pssh", in: URL(fileURLWithPath: "/tmp", isDirectory: true))
        let sockPath = ctrlDir.appendingPathComponent("cm.sock").path
        guard !sockPath.contains(" "), sockPath.utf8.count < 100 else {
            try? FileManager.default.removeItem(at: ctrlDir)
            throw RemoteVFSError.commandFailed(L("无法创建安全的 SSH 控制套接字路径。", "Failed to allocate a safe SSH control socket path."))
        }
        self.controlDirURL = ctrlDir
        self.controlSocketPath = sockPath
    }

    /// 使用 POSIX mkdtemp 原子独占创建 0700 随机目录，并通过 lstat 验证为真实目录且属主为当前用户（彻底防 /tmp 抢注/软链劫持）
    private static func createExclusiveTempDirectory(prefix: String, in parentDir: URL) throws -> URL {
        let templatePath = parentDir.appendingPathComponent("\(prefix)-XXXXXX").path
        var buf = Array(templatePath.utf8CString)
        let createdPathOpt: String? = buf.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress, let res = mkdtemp(base) else { return nil }
            return String(cString: res)
        }
        guard let createdPath = createdPathOpt else {
            throw RemoteVFSError.commandFailed(L("无法原子创建安全临时目录。", "Failed to atomically create secure temporary directory."))
        }
        var st = stat()
        guard lstat(createdPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid() else {
            try? FileManager.default.removeItem(atPath: createdPath)
            throw RemoteVFSError.commandFailed(L("临时目录属主或类型安全校验未通过。", "Temporary directory ownership or type verification failed."))
        }
        chmod(createdPath, 0o700)
        return URL(fileURLWithPath: createdPath, isDirectory: true)
    }

    public func connect() async throws {
        try await ensureHostKeyTrusted()
        let initial = RemoteInputValidator.normalizeRemotePath(bookmark.initialPath)
        _ = try await listDirectory(at: initial)
    }

    private func claimCleanup() -> Bool {
        cleanupLock.lock()
        defer { cleanupLock.unlock() }
        guard !cleanedUp else { return false }
        cleanedUp = true
        return true
    }

    private static func cleanupControlMaster(socketPath: String, destination: String, controlDir: URL) {
        if FileManager.default.fileExists(atPath: socketPath) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = [
                "-S", socketPath,
                "-O", "exit",
                "--",
                destination
            ]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: controlDir)
    }

    deinit {
        guard claimCleanup() else { return }
        let socketPath = controlSocketPath
        let ctrlDir = controlDirURL
        if !FileManager.default.fileExists(atPath: socketPath) {
            try? FileManager.default.removeItem(at: ctrlDir)
            return
        }
        let dest = sshDestination()
        Task.detached(priority: .utility) {
            Self.cleanupControlMaster(socketPath: socketPath, destination: dest, controlDir: ctrlDir)
        }
    }

    public func disconnect() async {
        guard claimCleanup() else { return }
        let socketPath = controlSocketPath
        let dest = sshDestination()
        let ctrlDir = controlDirURL
        await Task.detached(priority: .utility) {
            Self.cleanupControlMaster(socketPath: socketPath, destination: dest, controlDir: ctrlDir)
        }.value
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteItem] {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let batch = "ls -la \(try Self.sftpQuote(normPath))\n"
        let (stdout, stderr, code) = try await runSFTPBatch(batch)
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "sftp ls failed (\(code))" : stderr)
        }
        return Self.parseSFTPListOutput(stdout, directoryPath: normPath)
    }

    public func download(remotePath: String, to localURL: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let tempURL = RemoteAtomicDownloadMover.prepareTempURL(nextTo: localURL)
        var committed = false
        defer {
            if !committed {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        let batch = "get \(try Self.sftpQuote(normPath)) \(try Self.sftpQuote(tempURL.path))\n"
        let (_, stderr, code) = try await runSFTPBatch(batch)
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "sftp get failed (\(code))" : stderr)
        }
        let finalURL = try RemoteAtomicDownloadMover.commitDownloadedFile(from: tempURL, to: localURL)
        committed = true
        if let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path),
           let sz = (attrs[.size] as? NSNumber)?.int64Value {
            progress?(sz, sz)
        }
    }

    public func upload(localURL: URL, to remotePath: String, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let batch = "put \(try Self.sftpQuote(localURL.path)) \(try Self.sftpQuote(normPath))\n"
        let (_, stderr, code) = try await runSFTPBatch(batch)
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "sftp put failed (\(code))" : stderr)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
           let sz = (attrs[.size] as? NSNumber)?.int64Value {
            progress?(sz, sz)
        }
    }

    public func createDirectory(at remotePath: String) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let batch = "mkdir \(try Self.sftpQuote(normPath))\n"
        let (_, stderr, code) = try await runSFTPBatch(batch)
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "sftp mkdir failed (\(code))" : stderr)
        }
    }

    public func delete(remotePath: String, isDirectory: Bool) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let cmd = isDirectory ? "rmdir" : "rm"
        let batch = "\(cmd) \(try Self.sftpQuote(normPath))\n"
        let (_, stderr, code) = try await runSFTPBatch(batch)
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "sftp \(cmd) failed (\(code))" : stderr)
        }
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        let normOld = RemoteInputValidator.normalizeRemotePath(oldPath)
        let normNew = RemoteInputValidator.normalizeRemotePath(newPath)
        let batch = "rename \(try Self.sftpQuote(normOld)) \(try Self.sftpQuote(normNew))\n"
        let (_, stderr, code) = try await runSFTPBatch(batch)
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "sftp rename failed (\(code))" : stderr)
        }
    }

    // MARK: - TOFU Host Key Verification (Zero StrictHostKeyChecking=no)

    public func ensureHostKeyTrusted() async throws {
        let hostEntryKey = validPort == 22 ? validHost : "[\(validHost)]:\(validPort)"
        let scannedLines = try await scanRemoteHostKeys()
        guard let primaryLine = scannedLines.first,
              let scannedFingerprint = Self.computeSSHKeyFingerprint(fromKnownHostLine: primaryLine) else {
            throw RemoteVFSError.networkError(L("无法获取远程服务器 SSH 主机公钥。", "Could not retrieve remote SSH host key."))
        }

        let existingContent = (try? String(contentsOf: knownHostsURL, encoding: .utf8)) ?? ""
        let matchingLines = existingContent.split(separator: "\n").map(String.init).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return false }
            let firstField = trimmed.split(separator: " ").first.map(String.init) ?? ""
            return firstField.split(separator: ",").map(String.init).contains(hostEntryKey)
        }

        if !matchingLines.isEmpty {
            let knownFPs = Set(matchingLines.compactMap { Self.computeSSHKeyFingerprint(fromKnownHostLine: $0) })
            let scannedFPs = Set(scannedLines.compactMap { Self.computeSSHKeyFingerprint(fromKnownHostLine: $0) })
            if !knownFPs.isDisjoint(with: scannedFPs) {
                return
            }
            throw RemoteVFSError.hostKeyMismatch(
                host: validHost,
                port: validPort,
                expected: knownFPs.first ?? "unknown",
                actual: scannedFingerprint
            )
        }

        guard let approver = tofuApprover else {
            throw RemoteVFSError.hostKeyVerificationRequired(host: validHost, port: validPort, fingerprint: scannedFingerprint)
        }
        let approved = await approver(validHost, validPort, scannedFingerprint)
        guard approved else {
            throw RemoteVFSError.authenticationFailed(L("用户拒绝信任该 SSH 主机指纹。", "User declined to trust the SSH host key."))
        }

        let appendText = scannedLines.joined(separator: "\n") + "\n"
        let updated = existingContent.isEmpty ? appendText : (existingContent.hasSuffix("\n") ? existingContent + appendText : existingContent + "\n" + appendText)
        try updated.write(to: knownHostsURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: knownHostsURL.path)
    }

    private func scanRemoteHostKeys() async throws -> [String] {
        try await Task.detached(priority: .userInitiated) { [validHost, validPort] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keyscan")
            proc.arguments = ["-p", "\(validPort)", "-T", "5", "--", validHost]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let outStr = String(data: outData, encoding: .utf8) ?? ""
            return outStr.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }.value
    }

    public static func computeSSHKeyFingerprint(fromKnownHostLine line: String) -> String? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 3, let keyData = Data(base64Encoded: String(parts[2])) else { return nil }
        let digest = SHA256.hash(data: keyData)
        let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(b64)"
    }

    // MARK: - SFTP Batch Execution with Zero CLI/Env Secret Leakage

    private func sshDestination() -> String {
        validUser.isEmpty ? validHost : "\(validUser)@\(validHost)"
    }

    /// 构建安全的 sftp 参数数组（严格禁止 StrictHostKeyChecking=no，绝不含密码）
    public func buildSFTPArguments() -> [String] {
        var args: [String] = [
            "-P", "\(validPort)",
            "-b", "-",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\"\(knownHostsURL.path)\"",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(controlSocketPath)",
            "-o", "ControlPersist=120",
            "-o", "ConnectTimeout=15"
        ]
        if let keyPath = bookmark.sshIdentityFilePath, !keyPath.isEmpty {
            args.append(contentsOf: ["-i", keyPath])
        }
        if secret == nil || secret?.isEmpty == true {
            args.append(contentsOf: ["-o", "BatchMode=yes"])
        }
        args.append(contentsOf: ["--", sshDestination()])
        return args
    }

    private func runSFTPBatch(_ batchScript: String) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let args = buildSFTPArguments()
        let secretValue = self.secret

        return try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/sftp")
            proc.arguments = args

            var ephemeralSecretDir: URL?
            defer {
                if let dir = ephemeralSecretDir {
                    try? FileManager.default.removeItem(at: dir)
                }
            }

            if let secretValue, !secretValue.isEmpty {
                // 明文凭据文件与 SSH_ASKPASS 脚本严格隔离在当前用户独占的 macOS 私有临时目录（绝不写入全局 /tmp）
                let secretDir = try Self.createExclusiveTempDirectory(prefix: "psec", in: FileManager.default.temporaryDirectory)
                ephemeralSecretDir = secretDir
                let secretFile = secretDir.appendingPathComponent("sec-\(UUID().uuidString)")
                let askpassScript = secretDir.appendingPathComponent("ask-\(UUID().uuidString).sh")

                FileManager.default.createFile(atPath: secretFile.path, contents: Data(secretValue.utf8), attributes: [.posixPermissions: 0o600])
                let scriptBody = "#!/bin/sh\ncat \"\(secretFile.path)\"\nrm -f \"\(secretFile.path)\"\n"
                FileManager.default.createFile(atPath: askpassScript.path, contents: Data(scriptBody.utf8), attributes: [.posixPermissions: 0o700])

                var env = ProcessInfo.processInfo.environment
                env["SSH_ASKPASS"] = askpassScript.path
                env["SSH_ASKPASS_REQUIRE"] = "force"
                env["DISPLAY"] = "prism:0"
                proc.environment = env
            }

            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            try proc.run()
            inPipe.fileHandleForWriting.write(Data(batchScript.utf8))
            try? inPipe.fileHandleForWriting.close()

            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            let stdout = String(data: outData, encoding: .utf8) ?? ""
            let stderr = String(data: errData, encoding: .utf8) ?? ""
            return (stdout, stderr, proc.terminationStatus)
        }.value
    }

    public static func sftpQuote(_ value: String) throws -> String {
        if value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw RemoteVFSError.invalidInput(L("SFTP 路径包含非法的换行或控制字符，已拦截。", "SFTP path contains disallowed newline or control characters."))
        }
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// 解析 `sftp ls -la` 输出为统一 RemoteItem 列表
    public static func parseSFTPListOutput(_ output: String, directoryPath: String) -> [RemoteItem] {
        var items: [RemoteItem] = []
        let normDir = RemoteInputValidator.normalizeRemotePath(directoryPath)
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("sftp>"), !line.hasPrefix("total ") else { continue }
            guard let firstChar = line.first, firstChar == "d" || firstChar == "-" || firstChar == "l" else { continue }
            let parts = line.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 9 else { continue }
            let perms = String(parts[0])
            let size = Int64(parts[4]) ?? 0
            var name = String(parts[8])
            if perms.hasPrefix("l"), let arrowRange = name.range(of: " -> ") {
                name = String(name[..<arrowRange.lowerBound])
            }
            if name.isEmpty || name == "." || name == ".." { continue }
            let isDir = perms.hasPrefix("d")
            let fullPath = RemoteInputValidator.joiningRemotePath(normDir, child: name)
            items.append(RemoteItem(
                path: fullPath,
                name: name,
                isDirectory: isDir,
                size: isDir ? 0 : size,
                modificationDate: nil,
                permissions: perms
            ))
        }
        return items
    }
}
