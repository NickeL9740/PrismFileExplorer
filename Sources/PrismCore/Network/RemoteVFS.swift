import Foundation

/// 远程虚拟文件系统中的单个条目（由 WebDAV / SFTP / FTP / S3 Provider 统一产出）
public struct RemoteItem: Sendable, Hashable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let modificationDate: Date?
    public let permissions: String
    public let contentType: String?
    public let etag: String?

    public init(
        path: String,
        name: String,
        isDirectory: Bool,
        size: Int64 = 0,
        modificationDate: Date? = nil,
        permissions: String = "",
        contentType: String? = nil,
        etag: String? = nil
    ) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modificationDate = modificationDate
        self.permissions = permissions
        self.contentType = contentType
        self.etag = etag
    }

    /// 转换为 Prism 双栏通用的 FileItem，用于在现有表格/网格/筛选/排序视图中无缝展示
    public func toFileItem(bookmark: ServerBookmark) -> FileItem {
        let normalizedPath = RemoteInputValidator.normalizeRemotePath(path)
        let syntheticURL = URL(fileURLWithPath: "/prism-remote/\(bookmark.id.uuidString)\(normalizedPath)", isDirectory: isDirectory)
        let ext = isDirectory ? "" : (name as NSString).pathExtension.lowercased()
        let kind: String = isDirectory
            ? L("远程文件夹", "Remote Folder")
            : (ext.isEmpty ? L("远程文件", "Remote File") : "\(ext.uppercased()) (\(bookmark.proto.displayName))")
        return FileItem(
            url: syntheticURL,
            name: name,
            fileExtension: ext,
            isDirectory: isDirectory,
            isPackage: false,
            isHidden: name.hasPrefix("."),
            isSymlink: false,
            size: size,
            allocatedSize: size,
            creationDate: modificationDate,
            modificationDate: modificationDate,
            kindDescription: kind,
            utiIdentifier: contentType ?? (isDirectory ? "public.folder" : "public.data"),
            posixPermissions: isDirectory ? 0o755 : 0o644
        )
    }
}

/// 远程 VFS 统一错误类型
public enum RemoteVFSError: Error, LocalizedError, Sendable {
    case invalidInput(String)
    case authenticationFailed(String)
    case notFound(String)
    case hostKeyVerificationRequired(host: String, port: Int, fingerprint: String)
    case hostKeyMismatch(host: String, port: Int, expected: String, actual: String)
    case commandFailed(String)
    case unsupportedOperation(String)
    case fileTooLargeForPreview(Int64)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let msg): return msg
        case .authenticationFailed(let msg): return L("认证失败：\(msg)", "Authentication failed: \(msg)")
        case .notFound(let path): return L("远程路径不存在：\(path)", "Remote path not found: \(path)")
        case .hostKeyVerificationRequired(let host, let port, let fp):
            return L("需要确认主机指纹 \(host):\(port) (\(fp))", "Host key confirmation required for \(host):\(port) (\(fp))")
        case .hostKeyMismatch(let host, let port, _, _):
            return L("安全警报：主机 \(host):\(port) 的 SSH 公钥指纹与已知记录不匹配，已中止连接！", "Security Alert: SSH host key for \(host):\(port) does NOT match known_hosts. Connection aborted!")
        case .commandFailed(let msg): return msg
        case .unsupportedOperation(let msg): return msg
        case .fileTooLargeForPreview(let bytes):
            let mb = Double(bytes) / (1024 * 1024)
            return L(String(format: "远程文件过大（%.1f MB），超过 50 MB 预览上限，请先下载后查看。", mb),
                     String(format: "Remote file is too large (%.1f MB > 50 MB preview limit). Download it to view.", mb))
        case .networkError(let msg): return msg
        }
    }
}

/// 远程输入严格校验器：防御 `-oProxyCommand` 参数注入、控制字符/CRLF 注入与非法端口
public enum RemoteInputValidator {
    public static func validateHost(_ host: String) throws -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 253 else {
            throw RemoteVFSError.invalidInput(L("主机名不能为空或超过 253 个字符。", "Hostname cannot be empty or exceed 253 characters."))
        }
        guard !trimmed.hasPrefix("-") else {
            throw RemoteVFSError.invalidInput(L("非法主机名：不允许以 '-' 开头。", "Invalid hostname: cannot start with '-'."))
        }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(CharacterSet(charactersIn: ";|&$`\\'\"<>(){}[]!*?"))
        guard trimmed.rangeOfCharacter(from: forbidden) == nil else {
            throw RemoteVFSError.invalidInput(L("非法主机名：包含不允许的特殊字符或空白。", "Invalid hostname: contains disallowed characters or whitespace."))
        }
        return trimmed
    }

    public static func validateUsername(_ username: String) throws -> String {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasPrefix("-") else {
            throw RemoteVFSError.invalidInput(L("非法用户名：不允许以 '-' 开头。", "Invalid username: cannot start with '-'."))
        }
        let forbidden = CharacterSet.newlines.union(.controlCharacters).union(CharacterSet(charactersIn: "\0"))
        guard trimmed.rangeOfCharacter(from: forbidden) == nil else {
            throw RemoteVFSError.invalidInput(L("非法用户名：包含控制字符或换行符。", "Invalid username: contains control characters or newlines."))
        }
        return trimmed
    }

    public static func validatePort(_ port: Int) throws -> Int {
        guard (1...65535).contains(port) else {
            throw RemoteVFSError.invalidInput(L("端口号必须在 1–65535 之间。", "Port must be between 1 and 65535."))
        }
        return port
    }

    public static func normalizeRemotePath(_ raw: String) -> String {
        let sanitized = String(raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        })
        let trimmed = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" { return "/" }
        var parts: [String] = []
        for comp in trimmed.split(separator: "/") {
            let s = String(comp)
            if s.isEmpty || s == "." { continue }
            if s == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(s)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    public static func joiningRemotePath(_ base: String, child: String) -> String {
        let normBase = normalizeRemotePath(base)
        let cleanChild = child.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleanChild.isEmpty { return normBase }
        return normBase == "/" ? "/\(cleanChild)" : "\(normBase)/\(cleanChild)"
    }

    public static func parentRemotePath(of path: String) -> String {
        let norm = normalizeRemotePath(path)
        if norm == "/" { return "/" }
        let parts = norm.split(separator: "/").dropLast()
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }
}

/// SSH TOFU 主机指纹确认回调（返回 true 表示用户同意信任并写入 Prism 独立 known_hosts）
public typealias SSHHostKeyApprovalHandler = @Sendable (_ host: String, _ port: Int, _ fingerprint: String) async -> Bool

/// 统一远程虚拟文件系统协议（WebDAV / SFTP / FTP / S3 共用）
public protocol RemoteVFSProvider: Sendable {
    var bookmark: ServerBookmark { get }
    func connect() async throws
    func disconnect() async
    func listDirectory(at remotePath: String) async throws -> [RemoteItem]
    func download(remotePath: String, to localURL: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws
    func upload(localURL: URL, to remotePath: String, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws
    func createDirectory(at remotePath: String) async throws
    func delete(remotePath: String, isDirectory: Bool) async throws
    func rename(from oldPath: String, to newPath: String) async throws
}

/// 远程文件 Quick Look / 预览临时缓存（严格 0700 权限目录 + 50 MB 单文件上限）
public final class RemotePreviewCache: @unchecked Sendable {
    public static let shared = RemotePreviewCache()
    public static let maxPreviewBytes: Int64 = 50 * 1024 * 1024

    private let lock = NSLock()
    private let cacheRootURL: URL
    private var entries: [String: URL] = [:]

    public init(rootDirectory: URL? = nil) {
        let base = rootDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-remote-preview-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        self.cacheRootURL = base
        ensureSecureDirectory()
    }

    private func ensureSecureDirectory() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: cacheRootURL.path) {
            try? fm.createDirectory(at: cacheRootURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheRootURL.path)
    }

    public func cacheDirectoryURL() -> URL {
        ensureSecureDirectory()
        return cacheRootURL
    }

    /// 获取或下载远程文件至本地 0700 临时目录以供空格 Quick Look / 预览面板读取
    public func fetchForPreview(
        provider: any RemoteVFSProvider,
        item: RemoteItem,
        progress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> URL {
        guard !item.isDirectory else {
            throw RemoteVFSError.unsupportedOperation(L("无法直接预览远程文件夹。", "Cannot preview a remote directory."))
        }
        if item.size > Self.maxPreviewBytes {
            throw RemoteVFSError.fileTooLargeForPreview(item.size)
        }
        let mtimeStamp = Int64(item.modificationDate?.timeIntervalSince1970 ?? 0)
        let key = "\(provider.bookmark.id.uuidString)|\(item.path)|\(item.size)|\(mtimeStamp)"

        if let cached = lock.withLock({ entries[key] }), FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }

        ensureSecureDirectory()
        let safeName = item.name.replacingOccurrences(of: "/", with: "_")
        let subdir = cacheRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let localURL = subdir.appendingPathComponent(safeName.isEmpty ? "remote-file" : safeName)
        try await provider.download(remotePath: item.path, to: localURL, progress: progress)

        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let downloadedSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        if downloadedSize > Self.maxPreviewBytes {
            try? FileManager.default.removeItem(at: subdir)
            throw RemoteVFSError.fileTooLargeForPreview(downloadedSize)
        }

        lock.withLock { entries[key] = localURL }
        return localURL
    }

    public func clearAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        try? FileManager.default.removeItem(at: cacheRootURL)
    }
}

/// 远程 VFS 会话管理器（维护已连接的远程会话并按协议路由至对应 Provider）
public final class RemoteSessionManager: @unchecked Sendable {
    public static let shared = RemoteSessionManager()

    /// 供 Wave 3 注入 S3Provider 工厂（避免前向依赖）
    public typealias ProviderFactory = @Sendable (ServerBookmark, String?, SSHHostKeyApprovalHandler?) throws -> any RemoteVFSProvider

    private let lock = NSLock()
    private var sessions: [UUID: any RemoteVFSProvider] = [:]
    private var customFactories: [RemoteProtocol: ProviderFactory] = [:]

    public init() {}

    public func registerFactory(for proto: RemoteProtocol, factory: @escaping ProviderFactory) {
        lock.lock()
        customFactories[proto] = factory
        lock.unlock()
    }

    public func session(for bookmarkID: UUID) -> (any RemoteVFSProvider)? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[bookmarkID]
    }

    public func makeProvider(
        for bookmark: ServerBookmark,
        secret: String?,
        tofuApprover: SSHHostKeyApprovalHandler? = nil
    ) throws -> any RemoteVFSProvider {
        lock.lock()
        let custom = customFactories[bookmark.proto]
        lock.unlock()
        if let custom {
            return try custom(bookmark, secret, tofuApprover)
        }
        switch bookmark.proto {
        case .webdav:
            return try WebDAVProvider(bookmark: bookmark, password: secret)
        case .sftp:
            return try SFTPProvider(bookmark: bookmark, secret: secret, tofuApprover: tofuApprover)
        case .ftp, .ftps:
            return try FTPProvider(bookmark: bookmark, password: secret)
        case .s3:
            return try S3Provider(bookmark: bookmark, secretAccessKey: secret)
        case .smb, .nfs, .afp:
            throw RemoteVFSError.unsupportedOperation(L("该协议请使用系统 NetFS 原生挂载。", "Use native NetFS mount for this protocol."))
        }
    }

    @discardableResult
    public func connect(
        bookmark: ServerBookmark,
        secret: String?,
        tofuApprover: SSHHostKeyApprovalHandler? = nil
    ) async throws -> any RemoteVFSProvider {
        let provider = try makeProvider(for: bookmark, secret: secret, tofuApprover: tofuApprover)
        try await provider.connect()
        let old: (any RemoteVFSProvider)? = lock.withLock {
            let prev = sessions[bookmark.id]
            sessions[bookmark.id] = provider
            return prev
        }
        if let old {
            await old.disconnect()
        }
        return provider
    }

    public func disconnect(bookmarkID: UUID) async {
        let provider: (any RemoteVFSProvider)? = lock.withLock { sessions.removeValue(forKey: bookmarkID) }
        if let provider {
            await provider.disconnect()
        }
    }

    public func disconnectAll() async {
        let all: [any RemoteVFSProvider] = lock.withLock {
            let list = Array(sessions.values)
            sessions.removeAll()
            return list
        }
        for p in all {
            await p.disconnect()
        }
    }
}

/// 4 大远程协议（WebDAV / S3 / SFTP / FTP）统一的原子临时下载与零侵犯落盘器：
/// 先写同目录隐藏临时文件 → 下载成功后再原子移入不冲突路径；绝不删除或移动用户已有本地文件。
public enum RemoteAtomicDownloadMover {
    public static func prepareTempURL(nextTo destinationURL: URL) -> URL {
        let dir = destinationURL.deletingLastPathComponent()
        let tempName = ".prism-dl-\(UUID().uuidString).tmp"
        let tempURL = dir.appendingPathComponent(tempName)
        FileManager.default.createFile(atPath: tempURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        return tempURL
    }

    @discardableResult
    public static func commitDownloadedFile(from tempURL: URL, to requestedURL: URL) throws -> URL {
        let fm = FileManager.default
        var candidate = requestedURL
        for _ in 0..<8 {
            if fm.fileExists(atPath: candidate.path) {
                candidate = FolderMergeEngine.uniqueDestinationURL(for: requestedURL)
            }
            do {
                try fm.moveItem(at: tempURL, to: candidate)
                return candidate
            } catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileWriteFileExistsError {
                candidate = FolderMergeEngine.uniqueDestinationURL(for: requestedURL)
                continue
            } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(EEXIST) {
                candidate = FolderMergeEngine.uniqueDestinationURL(for: requestedURL)
                continue
            }
        }
        let finalFallback = FolderMergeEngine.uniqueDestinationURL(for: requestedURL)
        try fm.moveItem(at: tempURL, to: finalFallback)
        return finalFallback
    }
}
