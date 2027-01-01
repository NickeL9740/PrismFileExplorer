import Foundation
import Security
import os

/// Prism 支持的远程服务器与云存储协议
public enum RemoteProtocol: String, Codable, CaseIterable, Sendable {
    case smb
    case nfs
    case afp
    case sftp
    case webdav
    case ftp
    case ftps
    case s3

    public var displayName: String {
        switch self {
        case .smb: return "SMB"
        case .nfs: return "NFS"
        case .afp: return "AFP"
        case .sftp: return "SFTP"
        case .webdav: return "WebDAV"
        case .ftp: return "FTP"
        case .ftps: return "FTPS"
        case .s3: return "S3"
        }
    }

    public var defaultPort: Int {
        switch self {
        case .smb: return 445
        case .nfs: return 2049
        case .afp: return 548
        case .sftp: return 22
        case .webdav: return 443
        case .ftp: return 21
        case .ftps: return 21
        case .s3: return 443
        }
    }

    public var symbolName: String {
        switch self {
        case .smb, .nfs, .afp: return "externaldrive.connected.to.line.below"
        case .sftp: return "terminal"
        case .webdav: return "globe"
        case .ftp, .ftps: return "arrow.up.arrow.down.circle"
        case .s3: return "cloud"
        }
    }

    /// 是否通过 macOS NetFS 原生挂载到本地卷
    public var isNativeMountProtocol: Bool {
        switch self {
        case .smb, .nfs, .afp: return true
        default: return false
        }
    }
}

/// 远程服务器书签（严禁包含任何明文密码、SSH 口令或 S3 Secret Key）
public struct ServerBookmark: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var proto: RemoteProtocol
    public var host: String
    public var port: Int?
    public var username: String
    public var initialPath: String
    public var useTLS: Bool
    public var allowInsecureTLS: Bool
    public var sshIdentityFilePath: String?
    public var s3Region: String?
    public var s3Bucket: String?
    public var s3Endpoint: String?
    public var s3UsePathStyle: Bool
    public var pinnedInSidebar: Bool
    public var lastConnectedAt: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        proto: RemoteProtocol,
        host: String,
        port: Int? = nil,
        username: String = "",
        initialPath: String = "/",
        useTLS: Bool = true,
        allowInsecureTLS: Bool = false,
        sshIdentityFilePath: String? = nil,
        s3Region: String? = nil,
        s3Bucket: String? = nil,
        s3Endpoint: String? = nil,
        s3UsePathStyle: Bool = false,
        pinnedInSidebar: Bool = true,
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.proto = proto
        self.host = host
        self.port = port
        self.username = username
        self.initialPath = initialPath
        self.useTLS = useTLS
        self.allowInsecureTLS = allowInsecureTLS
        self.sshIdentityFilePath = sshIdentityFilePath
        self.s3Region = s3Region
        self.s3Bucket = s3Bucket
        self.s3Endpoint = s3Endpoint
        self.s3UsePathStyle = s3UsePathStyle
        self.pinnedInSidebar = pinnedInSidebar
        self.lastConnectedAt = lastConnectedAt
    }

    public var effectivePort: Int {
        if let port, port > 0 && port <= 65535 { return port }
        if proto == .webdav { return useTLS ? 443 : 80 }
        return proto.defaultPort
    }

    public var displaySubtitle: String {
        if proto == .s3 {
            let bucketPart = (s3Bucket?.isEmpty == false) ? "/\(s3Bucket!)" : ""
            let ep = (s3Endpoint?.isEmpty == false) ? s3Endpoint! : host
            return "S3 · \(ep)\(bucketPart)"
        }
        let userPart = username.isEmpty ? "" : "\(username)@"
        let portPart = (effectivePort == proto.defaultPort) ? "" : ":\(effectivePort)"
        return "\(proto.displayName) · \(userPart)\(host)\(portPart)"
    }

    /// 解析用户粘贴的完整远程 URL（支持 smb://、nfs://、afp://、sftp://、https://、http://、webdav(s)://、ftp(s)://、s3://）
    public static func parseURL(_ rawInput: String) -> (bookmark: ServerBookmark, extractedPassword: String?)? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let comps = URLComponents(string: trimmed),
              let rawScheme = comps.scheme?.lowercased() else {
            return nil
        }

        let proto: RemoteProtocol
        var useTLS = true
        switch rawScheme {
        case "smb", "cifs": proto = .smb; useTLS = false
        case "nfs": proto = .nfs; useTLS = false
        case "afp": proto = .afp; useTLS = false
        case "sftp", "ssh": proto = .sftp; useTLS = true
        case "https", "webdavs", "davs": proto = .webdav; useTLS = true
        case "http", "webdav", "dav": proto = .webdav; useTLS = false
        case "ftp": proto = .ftp; useTLS = false
        case "ftps": proto = .ftps; useTLS = true
        case "s3": proto = .s3; useTLS = true
        default: return nil
        }

        guard let host = comps.host, !host.isEmpty else { return nil }
        let user = comps.user ?? ""
        let pwd = comps.password
        let rawPath = comps.path.isEmpty ? "/" : comps.path

        if proto == .s3 {
            let bucket = host
            let prefix = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
            let bm = ServerBookmark(
                name: bucket,
                proto: .s3,
                host: "s3.amazonaws.com",
                port: 443,
                username: user,
                initialPath: prefix.isEmpty ? "/" : "/\(prefix)",
                useTLS: true,
                s3Region: "us-east-1",
                s3Bucket: bucket,
                s3Endpoint: "s3.amazonaws.com"
            )
            return (bm, pwd)
        }

        let bm = ServerBookmark(
            name: host,
            proto: proto,
            host: host,
            port: comps.port,
            username: user,
            initialPath: rawPath,
            useTLS: useTLS
        )
        return (bm, pwd)
    }
}

/// 书签本地持久化存储（0600 原子 JSON，绝不写入密码/密钥）
public final class ServerBookmarkStore: @unchecked Sendable {
    public static let shared = ServerBookmarkStore()
    public static let didChangeNotification = Notification.Name("PrismServerBookmarksDidChange")

    private let storageURL: URL
    private let lock = OSAllocatedUnfairLock(initialState: [ServerBookmark]())

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            let dir = appSupport.appendingPathComponent("Prism", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            self.storageURL = dir.appendingPathComponent("server_bookmarks.json")
        }
        reloadFromDisk()
    }

    public func reloadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([ServerBookmark].self, from: data) else {
            return
        }
        lock.withLock { $0 = decoded }
    }

    public func allBookmarks() -> [ServerBookmark] {
        lock.withLock { $0 }
    }

    public func sidebarBookmarks() -> [ServerBookmark] {
        lock.withLock { $0.filter(\.pinnedInSidebar) }
    }

    public func bookmark(id: UUID) -> ServerBookmark? {
        lock.withLock { $0.first(where: { $0.id == id }) }
    }

    public func upsert(_ bookmark: ServerBookmark) throws {
        let updated: [ServerBookmark] = lock.withLock { list in
            if let idx = list.firstIndex(where: { $0.id == bookmark.id }) {
                list[idx] = bookmark
            } else {
                list.append(bookmark)
            }
            return list
        }
        try persist(updated)
    }

    public func delete(id: UUID) throws {
        let updated: [ServerBookmark] = lock.withLock { list in
            list.removeAll { $0.id == id }
            return list
        }
        ServerKeychainVault.shared.deleteSecrets(for: id)
        try persist(updated)
    }

    public func touchLastConnected(id: UUID) {
        let updated: [ServerBookmark]? = lock.withLock { list in
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return nil }
            list[idx].lastConnectedAt = Date()
            return list
        }
        if let updated {
            try? persist(updated)
        }
    }

    private func persist(_ list: [ServerBookmark]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(list)
        try PrismAtomicFileWriter.write0600(data, to: storageURL)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }
}

/// 凭据种类（全部存于 macOS Keychain，绝不落明文 JSON）
public enum ServerSecretKind: String, CaseIterable, Sendable {
    case password
    case sshPassphrase
    case s3SecretKey
}

/// Keychain 存储后端协议（允许单测注入纯内存后端，避免 CI/无头环境触发系统弹窗）
public protocol ServerSecretStorageBackend: Sendable {
    func save(secret: String, service: String, account: String) throws
    func load(service: String, account: String) -> String?
    func delete(service: String, account: String)
}

/// 苹果原生 Security.framework Keychain 后端（kSecAttrAccessibleWhenUnlockedThisDeviceOnly）
public final class AppleKeychainSecretBackend: ServerSecretStorageBackend, @unchecked Sendable {
    public init() {}

    public func save(secret: String, service: String, account: String) throws {
        let data = Data(secret.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus), userInfo: [
                    NSLocalizedDescriptionKey: L("写入钥匙串失败 (OSStatus \(addStatus))", "Failed to save secret to Keychain (OSStatus \(addStatus))")
                ])
            }
        } else if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: L("更新钥匙串失败 (OSStatus \(status))", "Failed to update Keychain secret (OSStatus \(status))")
            ])
        }
    }

    public func load(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func delete(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// 纯内存 Keychain 替身（供自动化单测验证安全读写而不触碰宿主机 Keychain）
public final class InMemoryServerSecretBackend: ServerSecretStorageBackend, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [String: String]())

    public init() {}

    public func save(secret: String, service: String, account: String) throws {
        lock.withLock { $0["\(service)::\(account)"] = secret }
    }

    public func load(service: String, account: String) -> String? {
        lock.withLock { $0["\(service)::\(account)"] }
    }

    public func delete(service: String, account: String) {
        lock.withLock { _ = $0.removeValue(forKey: "\(service)::\(account)") }
    }
}

/// Prism 远程凭据保险库（统一管理服务器密码、SSH 私钥口令与 S3 Secret Key）
public final class ServerKeychainVault: @unchecked Sendable {
    public static let shared = ServerKeychainVault()
    public static let serviceName = "com.nickel9740.prism.remote"

    private let backend: any ServerSecretStorageBackend

    public init(backend: any ServerSecretStorageBackend = AppleKeychainSecretBackend()) {
        self.backend = backend
    }

    private func accountKey(bookmarkID: UUID, kind: ServerSecretKind) -> String {
        "\(bookmarkID.uuidString)::\(kind.rawValue)"
    }

    public func saveSecret(_ secret: String, for bookmarkID: UUID, kind: ServerSecretKind) throws {
        if secret.isEmpty {
            backend.delete(service: Self.serviceName, account: accountKey(bookmarkID: bookmarkID, kind: kind))
            return
        }
        try backend.save(secret: secret, service: Self.serviceName, account: accountKey(bookmarkID: bookmarkID, kind: kind))
    }

    public func loadSecret(for bookmarkID: UUID, kind: ServerSecretKind) -> String? {
        backend.load(service: Self.serviceName, account: accountKey(bookmarkID: bookmarkID, kind: kind))
    }

    public func deleteSecrets(for bookmarkID: UUID) {
        for kind in ServerSecretKind.allCases {
            backend.delete(service: Self.serviceName, account: accountKey(bookmarkID: bookmarkID, kind: kind))
        }
    }
}
