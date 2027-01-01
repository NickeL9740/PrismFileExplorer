import Foundation

/// 基于系统 `/usr/bin/curl --config -` 的 FTP / FTPS 远程文件系统 Provider
/// 安全硬线：所有用户名与密码均通过 stdin `--config -` 管道传入，绝不出现在 Process.arguments 或环境变量中！
public final class FTPProvider: RemoteVFSProvider, @unchecked Sendable {
    public let bookmark: ServerBookmark
    private let password: String?
    private let validHost: String
    private let validUser: String
    private let validPort: Int

    public init(bookmark: ServerBookmark, password: String?) throws {
        self.validHost = try RemoteInputValidator.validateHost(bookmark.host)
        self.validUser = try RemoteInputValidator.validateUsername(bookmark.username)
        self.validPort = try RemoteInputValidator.validatePort(bookmark.effectivePort)
        self.bookmark = bookmark
        self.password = password
    }

    public func connect() async throws {
        let initial = RemoteInputValidator.normalizeRemotePath(bookmark.initialPath)
        _ = try await listDirectory(at: initial)
    }

    public func disconnect() async {}

    public func listDirectory(at remotePath: String) async throws -> [RemoteItem] {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let urlStr = buildFTPURLString(for: normPath, trailingSlash: true)
        let (stdout, stderr, code) = try await runCurl(extraArgs: [urlStr])
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "curl ftp list failed (\(code))" : stderr)
        }
        return Self.parseFTPListOutput(stdout, directoryPath: normPath)
    }

    public func download(remotePath: String, to localURL: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let urlStr = buildFTPURLString(for: normPath, trailingSlash: false)
        let tempURL = RemoteAtomicDownloadMover.prepareTempURL(nextTo: localURL)
        var committed = false
        defer {
            if !committed {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        let (_, stderr, code) = try await runCurl(extraArgs: ["-o", tempURL.path, urlStr])
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "curl ftp download failed (\(code))" : stderr)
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
        let urlStr = buildFTPURLString(for: normPath, trailingSlash: false)
        let (_, stderr, code) = try await runCurl(extraArgs: ["--ftp-create-dirs", "-T", localURL.path, urlStr])
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "curl ftp upload failed (\(code))" : stderr)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
           let sz = (attrs[.size] as? NSNumber)?.int64Value {
            progress?(sz, sz)
        }
    }

    public func createDirectory(at remotePath: String) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let rootURL = buildFTPURLString(for: "/", trailingSlash: true)
        let (_, stderr, code) = try await runCurl(extraArgs: ["-Q", "MKD \(normPath)", rootURL])
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "curl ftp MKD failed (\(code))" : stderr)
        }
    }

    public func delete(remotePath: String, isDirectory: Bool) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let rootURL = buildFTPURLString(for: "/", trailingSlash: true)
        let cmd = isDirectory ? "RMD \(normPath)" : "DELE \(normPath)"
        let (_, stderr, code) = try await runCurl(extraArgs: ["-Q", cmd, rootURL])
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "curl ftp delete failed (\(code))" : stderr)
        }
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        let normOld = RemoteInputValidator.normalizeRemotePath(oldPath)
        let normNew = RemoteInputValidator.normalizeRemotePath(newPath)
        let rootURL = buildFTPURLString(for: "/", trailingSlash: true)
        let (_, stderr, code) = try await runCurl(extraArgs: ["-Q", "RNFR \(normOld)", "-Q", "RNTO \(normNew)", rootURL])
        guard code == 0 else {
            throw RemoteVFSError.commandFailed(stderr.isEmpty ? "curl ftp rename failed (\(code))" : stderr)
        }
    }

    // MARK: - Helpers

    private func buildFTPURLString(for normalizedPath: String, trailingSlash: Bool) -> String {
        let encodedPath = normalizedPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? normalizedPath
        let finalPath = trailingSlash && !encodedPath.hasSuffix("/") ? encodedPath + "/" : encodedPath
        return "ftp://\(validHost):\(validPort)\(finalPath)"
    }

    /// 构建通过 stdin 喂给 `curl --config -` 的配置文本（凭据不落盘、不入 argv，限制协议白名单并拦截换行注入）
    public func buildStdinConfig() throws -> String {
        var lines: [String] = [
            "silent",
            "show-error",
            "connect-timeout = 15",
            "proto = \"=ftp,ftps\""
        ]
        if bookmark.proto == .ftps || bookmark.useTLS {
            lines.append("ssl-reqd")
        }
        let rawPass = password ?? ""
        if rawPass.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) {
            throw RemoteVFSError.invalidInput(L("FTP 密码包含非法的换行符或控制字符，已拦截。", "FTP password contains disallowed newline or control characters."))
        }
        if !validUser.isEmpty || !rawPass.isEmpty {
            let escaped = "\(validUser):\(rawPass)"
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            lines.append("user = \"\(escaped)\"")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func runCurl(extraArgs: [String]) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let stdinConfig = try buildStdinConfig()
        let args = ["--config", "-"] + extraArgs
        return try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            proc.arguments = args
            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            inPipe.fileHandleForWriting.write(Data(stdinConfig.utf8))
            try? inPipe.fileHandleForWriting.close()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? "",
                proc.terminationStatus
            )
        }.value
    }

    /// 解析标准 Unix 风格 FTP LIST 输出为统一 RemoteItem 列表
    public static func parseFTPListOutput(_ output: String, directoryPath: String) -> [RemoteItem] {
        var items: [RemoteItem] = []
        let normDir = RemoteInputValidator.normalizeRemotePath(directoryPath)
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("total ") else { continue }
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
