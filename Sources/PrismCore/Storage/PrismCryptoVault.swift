import Foundation
import CryptoKit
import Security

// MARK: - PrismCryptoVault (Shared Internal AES-256-GCM Addon & Secrets Vault)

/// Prism 内部统一的端到端本地加密模块（AES-256-GCM + HKDF-SHA256 按 Addon 隔离派生子密钥 + AAD 上下文绑定）。
///
/// 设计规范：
/// 1. 供 Prism 内置及未来全部 Addon（AI 助手、配置、会话记录、凭据、插件缓存等）统一调用；
/// 不同 `addonID` 通过 `HKDF<SHA256>` 派生出互相独立的 256-bit 加密子密钥，实现跨插件密码学隔离。
/// 2. 支持可选 `aadContext` 绑定至 AES-GCM Additional Authenticated Data（`addonID|aadContext`），
/// 防止同一插件下不同密文文件（如配置文件与会话记录）被跨文件替换。
/// 3. 主密钥（32 字节随机数）默认以 `0o600`（`O_CREAT | O_EXCL | O_NOFOLLOW` + `fchmod`）原子写入容器目录
/// `prism_addon_vault.key`（目录 `0o700`），并可选同步托管至 macOS Keychain（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）。
/// 4. 绝不覆写损坏密钥：若磁盘密钥文件存在但长度异常且 Keychain 无有效备份，拒绝静默覆盖并记录 `vaultKeyError`。
/// 5. 密文封装格式：
/// - `PRISMENC2` (9 字节 ASCII 魔数，带 `addonID|aadContext` AAD 认证防跨文件互换，禁止降级)
/// - `PRISMENC1` (9 字节 ASCII 魔数，v0.7.50 历史无 AAD 格式，只读兼容并在读取/启动迁移时原地原子升级为 `PRISMENC2`)
public final class PrismCryptoVault: @unchecked Sendable {
    public static let shared = PrismCryptoVault(allowKeychainRecovery: true)

    public static let envelopeMagicV1 = Data("PRISMENC1".utf8)
    public static let envelopeMagicV2 = Data("PRISMENC2".utf8)
    public static var envelopeMagic: Data { envelopeMagicV2 }
    private static let hkdfSalt = Data("PrismCryptoVault.v1".utf8)

    public struct KeychainHooks: Sendable {
        public let read: @Sendable () -> Data?
        public let save: @Sendable (Data) -> Bool
        public let delete: @Sendable () -> Bool

        public init(
            read: @escaping @Sendable () -> Data?,
            save: @escaping @Sendable (Data) -> Bool,
            delete: @escaping @Sendable () -> Bool
        ) {
            self.read = read
            self.save = save
            self.delete = delete
        }
    }

    public enum VaultError: LocalizedError, Sendable {
        case fileNotFound(String)
        case symlinkNotAllowed(String)
        case corruptMasterKey(String)
        case encryptionFailed
        case decryptionFailed(String)
        case invalidEnvelope
        case ioError(String)

        public var errorDescription: String? {
            switch self {
            case .fileNotFound(let name): return L("加密文件不存在：\(name)", "Encrypted file not found: \(name)")
            case .symlinkNotAllowed(let name): return L("安全拦截：拒绝读写符号链接目标（\(name)）", "Security block: symlink target not allowed (\(name))")
            case .corruptMasterKey(let msg): return L("主密钥异常：\(msg)", "Corrupt master key: \(msg)")
            case .encryptionFailed: return L("AES-256-GCM 加密失败", "AES-256-GCM encryption failed")
            case .decryptionFailed(let msg): return L("AES-256-GCM 解密失败：\(msg)", "AES-256-GCM decryption failed: \(msg)")
            case .invalidEnvelope: return L("密文信封格式无效", "Invalid ciphertext envelope format")
            case .ioError(let msg): return L("加密存储读写失败：\(msg)", "Encrypted storage I/O error: \(msg)")
            }
        }
    }

    private let lock = NSLock()
    private let keyFileURL: URL
    private let keychainService: String
    private let keychainAccount: String
    private var useKeychain: Bool
    private let allowKeychainRecovery: Bool
    private let keychainHooks: KeychainHooks?
    private var cachedMasterKey: SymmetricKey?
    private var _vaultKeyError: String?

    public var vaultKeyError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _vaultKeyError
    }

    public init(
        keyFileURL: URL? = nil,
        keychainService: String = "com.nickel9740.prism.addon-vault",
        keychainAccount: String = "master-key-v1",
        useKeychain: Bool = false,
        allowKeychainRecovery: Bool? = nil,
        keychainHooks: KeychainHooks? = nil
    ) {
        if let custom = keyFileURL {
            self.keyFileURL = custom
        } else {
            let dir = ThemeConfig.dataContainerDirectoryURL
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.keyFileURL = dir.appendingPathComponent("prism_addon_vault.key")
        }
        self.keychainService = keychainService
        self.keychainAccount = keychainAccount
        self.useKeychain = useKeychain
        self.keychainHooks = keychainHooks
        self.allowKeychainRecovery = allowKeychainRecovery ?? (useKeychain || keychainHooks != nil)
    }

    // MARK: - Envelope Detection

    /// 含空明文（0 字节）在内的合法 AES-GCM 密文长度至少为 `magic(9) + nonce(12) + tag(16) = 37` 字节（`>=` 而非 `>`）
    public static func isV2EncryptedPayload(_ data: Data) -> Bool {
        data.count >= envelopeMagicV2.count + 28 && data.prefix(envelopeMagicV2.count) == envelopeMagicV2
    }

    public static func isV1EncryptedPayload(_ data: Data) -> Bool {
        data.count >= envelopeMagicV1.count + 28 && data.prefix(envelopeMagicV1.count) == envelopeMagicV1
    }

    public static func isEncryptedPayload(_ data: Data) -> Bool {
        isV2EncryptedPayload(data) || isV1EncryptedPayload(data)
    }

    public func isEncryptedPayload(_ data: Data) -> Bool {
        Self.isEncryptedPayload(data)
    }

    private static func makeAAD(addonID: String, aadContext: String?) -> Data? {
        guard let ctx = aadContext?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty else {
            return nil
        }
        let normalizedID = addonID.trimmingCharacters(in: .whitespacesAndNewlines)
        let idPart = normalizedID.isEmpty ? "com.nickel9740.prism.default" : normalizedID
        return Data("\(idPart)|\(ctx)".utf8)
    }

    // MARK: - Core Encrypt / Decrypt (Per-Addon HKDF Isolation + PRISMENC2 AAD Binding)

    public func encrypt(_ plaintext: Data, addonID: String, aadContext: String? = nil) throws -> Data {
        let subkey = try deriveSubkey(for: addonID)
        let sealed: AES.GCM.SealedBox
        let magic: Data
        if let aad = Self.makeAAD(addonID: addonID, aadContext: aadContext) {
            sealed = try AES.GCM.seal(plaintext, using: subkey, authenticating: aad)
            magic = Self.envelopeMagicV2
        } else {
            sealed = try AES.GCM.seal(plaintext, using: subkey)
            magic = Self.envelopeMagicV1
        }
        guard let combined = sealed.combined else {
            throw VaultError.encryptionFailed
        }
        var out = Data(capacity: magic.count + combined.count)
        out.append(magic)
        out.append(combined)
        return out
    }

    /// 默认拒绝无 AAD 的 PRISMENC1 降级解密；仅显式迁移路径可传 allowLegacyV1: true
    public func decrypt(_ ciphertext: Data, addonID: String, aadContext: String? = nil, allowLegacyV1: Bool = false) throws -> Data {
        let isV2 = Self.isV2EncryptedPayload(ciphertext)
        let isV1 = !isV2 && Self.isV1EncryptedPayload(ciphertext)
        guard isV2 || isV1 else {
            throw VaultError.invalidEnvelope
        }
        let subkey = try deriveSubkey(for: addonID)
        let magicLen = isV2 ? Self.envelopeMagicV2.count : Self.envelopeMagicV1.count
        let combined = ciphertext.dropFirst(magicLen)
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            if isV2 {
                // PRISMENC2 强制要求匹配的 AAD，严禁降级解密
                guard let aad = Self.makeAAD(addonID: addonID, aadContext: aadContext) else {
                    throw VaultError.decryptionFailed(L("PRISMENC2 密文缺少必需的 AAD 上下文", "PRISMENC2 ciphertext missing required AAD context"))
                }
                return try AES.GCM.open(box, using: subkey, authenticating: aad)
            } else {
                // 严格禁止未显式授权的 PRISMENC1 降级解密（无论 aadContext 是否为 nil）
                guard allowLegacyV1 else {
                    throw VaultError.decryptionFailed(L("已拒绝无 AAD 的历史 PRISMENC1 降级密文", "Rejected legacy PRISMENC1 ciphertext downgrade without AAD"))
                }
                return try AES.GCM.open(box, using: subkey)
            }
        } catch let err as VaultError {
            throw err
        } catch {
            throw VaultError.decryptionFailed(error.localizedDescription)
        }
    }

    // MARK: - Atomic File I/O with Transparent Plaintext Auto-Migration

    public func writeEncryptedData(
        _ plaintext: Data,
        to fileURL: URL,
        addonID: String,
        aadContext: String? = nil
    ) throws {
        try Self.rejectIfSymlink(at: fileURL)
        let encrypted = try encrypt(plaintext, addonID: addonID, aadContext: aadContext)
        try Self.atomicWrite0600(encrypted, to: fileURL)
    }

    /// 单次 `O_NOFOLLOW | O_NONBLOCK` 读取常规文件并原地 `fchmod(0o600)`，彻底消除 `lstat -> Data(contentsOf:)` TOCTOU 竞态
    private static func readRegularFileNoFollow(at fileURL: URL, maxBytes: Int = 64 * 1024 * 1024, tightenMode: mode_t? = 0o600) throws -> Data {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT {
                throw VaultError.fileNotFound(fileURL.lastPathComponent)
            }
            if err == ELOOP {
                throw VaultError.symlinkNotAllowed(fileURL.lastPathComponent)
            }
            throw VaultError.ioError(L("无法打开文件 \(fileURL.lastPathComponent)（errno=\(err)）", "Cannot open file \(fileURL.lastPathComponent) (errno=\(err))"))
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            throw VaultError.ioError(L("无法读取文件状态 \(fileURL.lastPathComponent)（errno=\(err)）", "Cannot fstat file \(fileURL.lastPathComponent) (errno=\(err))"))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw VaultError.symlinkNotAllowed(fileURL.lastPathComponent)
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
            throw VaultError.ioError(L("加密文件超过大小上限：\(fileURL.lastPathComponent)", "Encrypted file exceeds size limit: \(fileURL.lastPathComponent)"))
        }
        if let mode = tightenMode {
            _ = fchmod(fd, mode)
        }
        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), 1024 * 1024))
        let chunkSize = 64 * 1024
        var buf = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, chunkSize) }
            if n < 0 {
                if errno == EINTR { continue }
                let err = errno
                throw VaultError.ioError(L("读取文件失败 \(fileURL.lastPathComponent)（errno=\(err)）", "Failed reading file \(fileURL.lastPathComponent) (errno=\(err))"))
            }
            if n == 0 { break }
            if data.count + n > maxBytes {
                throw VaultError.ioError(L("加密文件超过大小上限：\(fileURL.lastPathComponent)", "Encrypted file exceeds size limit: \(fileURL.lastPathComponent)"))
            }
            data.append(buf, count: n)
        }
        return data
    }

    /// 默认仅允许读取认证密文（PRISMENC2）；allowLegacyV1 与 allowLegacyPlaintext 独立解耦，默认均为 false
    public func readDecryptedData(
        from fileURL: URL,
        addonID: String,
        aadContext: String? = nil,
        autoMigratePlaintext: Bool = true,
        allowLegacyPlaintext: Bool = false,
        allowLegacyV1: Bool = false
    ) throws -> Data {
        let raw = try Self.readRegularFileNoFollow(at: fileURL, tightenMode: 0o600)
        if Self.isV2EncryptedPayload(raw) {
            return try decrypt(raw, addonID: addonID, aadContext: aadContext)
        }
        if Self.isV1EncryptedPayload(raw) {
            guard allowLegacyV1 else {
                throw VaultError.invalidEnvelope
            }
            let plain = try decrypt(raw, addonID: addonID, aadContext: nil, allowLegacyV1: true)
            if autoMigratePlaintext, Self.makeAAD(addonID: addonID, aadContext: aadContext) != nil {
                try? writeEncryptedData(plain, to: fileURL, addonID: addonID, aadContext: aadContext)
            }
            return plain
        }
        if raw.starts(with: Self.envelopeMagicV2) || raw.starts(with: Self.envelopeMagicV1) {
            throw VaultError.invalidEnvelope
        }
        // 默认拒绝任意明文注入，仅在显式迁移模式且为合法 JSON 对象/数组时放行升级
        guard allowLegacyPlaintext else {
            throw VaultError.invalidEnvelope
        }
        if !raw.isEmpty, (try? JSONSerialization.jsonObject(with: raw)) == nil {
            throw VaultError.invalidEnvelope
        }
        if autoMigratePlaintext, !raw.isEmpty {
            try? writeEncryptedData(raw, to: fileURL, addonID: addonID, aadContext: aadContext)
        }
        return raw
    }

    /// 启动时主动扫描既有明文文件或历史 PRISMENC1 文件并原子升级为目标密文（幂等；文件不存在或已是最新密文时返回 false）
    @discardableResult
    public func migratePlaintextFileIfNeeded(
        at fileURL: URL,
        addonID: String,
        aadContext: String? = nil
    ) throws -> Bool {
        let raw: Data
        do {
            raw = try Self.readRegularFileNoFollow(at: fileURL, tightenMode: 0o600)
        } catch VaultError.fileNotFound {
            return false
        }
        let wantsV2 = (Self.makeAAD(addonID: addonID, aadContext: aadContext) != nil)
        if Self.isV2EncryptedPayload(raw) || (!wantsV2 && Self.isV1EncryptedPayload(raw)) {
            return false
        }
        if Self.isV1EncryptedPayload(raw) && wantsV2 {
            let plain = try decrypt(raw, addonID: addonID, aadContext: nil, allowLegacyV1: true)
            try writeEncryptedData(plain, to: fileURL, addonID: addonID, aadContext: aadContext)
            return true
        }
        // 截断的 PRISMENC1/PRISMENC2 信封严禁当明文二次加密，保护损坏现场
        if raw.starts(with: Self.envelopeMagicV2) || raw.starts(with: Self.envelopeMagicV1) {
            throw VaultError.invalidEnvelope
        }
        // 仅对合法明文 JSON 执行自动加密迁移，防止损坏/随机字节被静默二次封装
        guard !raw.isEmpty, (try? JSONSerialization.jsonObject(with: raw)) != nil else {
            throw VaultError.invalidEnvelope
        }
        try writeEncryptedData(raw, to: fileURL, addonID: addonID, aadContext: aadContext)
        return true
    }

    public func writeEncryptedJSON<T: Encodable>(
        _ value: T,
        to fileURL: URL,
        addonID: String,
        aadContext: String? = nil,
        encoder: JSONEncoder? = nil
    ) throws {
        let enc = encoder ?? {
            let e = JSONEncoder()
            e.outputFormatting = [.sortedKeys]
            return e
        }()
        let plain = try enc.encode(value)
        try writeEncryptedData(plain, to: fileURL, addonID: addonID, aadContext: aadContext)
    }

    public func readDecryptedJSON<T: Decodable>(
        _ type: T.Type,
        from fileURL: URL,
        addonID: String,
        aadContext: String? = nil,
        decoder: JSONDecoder = JSONDecoder(),
        autoMigratePlaintext: Bool = true,
        allowLegacyPlaintext: Bool = false,
        allowLegacyV1: Bool = false
    ) throws -> T {
        let plain = try readDecryptedData(
            from: fileURL,
            addonID: addonID,
            aadContext: aadContext,
            autoMigratePlaintext: autoMigratePlaintext,
            allowLegacyPlaintext: allowLegacyPlaintext,
            allowLegacyV1: allowLegacyV1
        )
        return try decoder.decode(type, from: plain)
    }

    // MARK: - Optional macOS Keychain Hosting

    public func hasKeychainHostedKey() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var data = readKeyFromKeychainLocked() else { return false }
        let ok = data.count == 32
        data.resetBytes(in: 0..<data.count)
        return ok
    }

    @discardableResult
    public func setKeychainHostingEnabled(_ enabled: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if enabled {
            guard let master = try? loadOrCreateMasterKeyLocked() else { return false }
            var raw = master.withUnsafeBytes { Data($0) }
            defer { raw.resetBytes(in: 0..<raw.count) }
            let ok = saveKeyToKeychainLocked(raw)
            if ok {
                useKeychain = true
            }
            return ok
        } else {
            useKeychain = false
            return deleteKeyFromKeychainLocked()
        }
    }

    // MARK: - Master Key & HKDF Subkey Derivation

    private func deriveSubkey(for addonID: String) throws -> SymmetricKey {
        let master = try loadOrCreateMasterKey()
        let normalizedID = addonID.trimmingCharacters(in: .whitespacesAndNewlines)
        let info = Data((normalizedID.isEmpty ? "com.nickel9740.prism.default" : normalizedID).utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: master,
            salt: Self.hkdfSalt,
            info: info,
            outputByteCount: 32
        )
    }

    private func loadOrCreateMasterKey() throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        return try loadOrCreateMasterKeyLocked()
    }

    private func loadOrCreateMasterKeyLocked() throws -> SymmetricKey {
        if let cached = cachedMasterKey {
            return cached
        }

        // 1. 若启用 Keychain 托管，优先尝试从 Keychain 读取
        if useKeychain, var kcRaw = readKeyFromKeychainLocked(), kcRaw.count == 32 {
            defer { kcRaw.resetBytes(in: 0..<kcRaw.count) }
            let key = SymmetricKey(data: kcRaw)
            cachedMasterKey = key
            _vaultKeyError = nil
            return key
        }

        // 2. 单次 O_NOFOLLOW 读取本地 0o600 密钥文件（零 TOCTOU，严禁符号链接或静默覆盖损坏密钥）
        do {
            var existing = try Self.readRegularFileNoFollow(at: keyFileURL, maxBytes: 4096, tightenMode: 0o600)
            defer { existing.resetBytes(in: 0..<existing.count) }
            if existing.count == 32 {
                let key = SymmetricKey(data: existing)
                cachedMasterKey = key
                _vaultKeyError = nil
                return key
            } else {
                // 若磁盘密钥损坏但 Keychain 中存在有效备份，自动恢复并修复（不生成新密钥）
                if allowKeychainRecovery, var kcRaw = readKeyFromKeychainLocked(), kcRaw.count == 32 {
                    defer { kcRaw.resetBytes(in: 0..<kcRaw.count) }
                    let key = SymmetricKey(data: kcRaw)
                    cachedMasterKey = key
                    _vaultKeyError = nil
                    return key
                }
                let errMsg = L("密钥文件 \(keyFileURL.lastPathComponent) 已损坏或长度非 32 字节，为防止覆写导致加密数据不可逆丢失已中止写入", "Key file \(keyFileURL.lastPathComponent) is corrupt or not 32 bytes; write aborted to prevent irreversible data loss")
                _vaultKeyError = errMsg
                throw VaultError.corruptMasterKey(errMsg)
            }
        } catch VaultError.fileNotFound {
            // 不存在则继续走 Keychain 恢复或创建新密钥
        } catch VaultError.symlinkNotAllowed {
            let errMsg = L("密钥文件 \(keyFileURL.lastPathComponent) 为非法符号链接，已拒绝读写", "Key file \(keyFileURL.lastPathComponent) is a disallowed symlink")
            _vaultKeyError = errMsg
            throw VaultError.symlinkNotAllowed(keyFileURL.lastPathComponent)
        } catch let err as VaultError {
            _vaultKeyError = err.localizedDescription
            throw err
        }

        // 3. 磁盘密钥不存在时，若允许 Keychain 恢复且 Keychain 有合法主密钥，优先恢复并回写本地 0o600，防止误生成新密钥锁死旧密文
        if allowKeychainRecovery, var kcRaw = readKeyFromKeychainLocked(), kcRaw.count == 32 {
            defer { kcRaw.resetBytes(in: 0..<kcRaw.count) }
            try? Self.atomicWrite0600(kcRaw, to: keyFileURL)
            let key = SymmetricKey(data: kcRaw)
            cachedMasterKey = key
            _vaultKeyError = nil
            return key
        }

        // 4. 首次初始化：生成 256-bit 随机主密钥并原子写入 0o600
        let newKey = SymmetricKey(size: .bits256)
        var raw = newKey.withUnsafeBytes { Data($0) }
        defer { raw.resetBytes(in: 0..<raw.count) }
        try Self.atomicWrite0600(raw, to: keyFileURL)
        if useKeychain {
            _ = saveKeyToKeychainLocked(raw)
        }
        cachedMasterKey = newKey
        _vaultKeyError = nil
        return newKey
    }

    private static func rejectIfSymlink(at url: URL) throws {
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw VaultError.symlinkNotAllowed(url.lastPathComponent)
        }
    }

    private static func atomicWrite0600(_ data: Data, to url: URL) throws {
        try rejectIfSymlink(at: url)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = open(tmpURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw VaultError.ioError(L("无法创建临时文件（errno=\(errno)）", "Cannot create temporary file (errno=\(errno))"))
        }

        _ = fchmod(fd, 0o600)

        var writeOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    writeOK = false
                    break
                }
                written += n
            }
        }
        _ = fsync(fd)
        _ = close(fd)

        guard writeOK else {
            _ = unlink(tmpURL.path)
            throw VaultError.ioError(L("写入加密数据失败", "Failed to write encrypted data"))
        }
        guard rename(tmpURL.path, url.path) == 0 else {
            _ = unlink(tmpURL.path)
            throw VaultError.ioError(L("原子替换加密文件失败（errno=\(errno)）", "Failed to atomically replace encrypted file (errno=\(errno))"))
        }
    }

    private func readKeyFromKeychainLocked() -> Data? {
        if let hooks = keychainHooks {
            guard let data = hooks.read(), data.count == 32 else { return nil }
            return data
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data, data.count == 32 else {
            return nil
        }
        return data
    }

    private func saveKeyToKeychainLocked(_ rawKey: Data) -> Bool {
        if let hooks = keychainHooks {
            return hooks.save(rawKey)
        }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: rawKey,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = rawKey
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    private func deleteKeyFromKeychainLocked() -> Bool {
        if let hooks = keychainHooks {
            return hooks.delete()
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
