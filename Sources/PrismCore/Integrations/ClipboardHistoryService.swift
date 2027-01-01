import Foundation
import AppKit
import ImageIO
import CryptoKit
import SQLite3
import Vision
import Security
import ApplicationServices

public enum ClipboardEntryKind: String, Codable, Sendable {
    case text
    case fileURLs
    case image
}

public struct ClipboardRichPayload: Codable, Equatable, Sendable {
    public let rtfData: Data?
    public let htmlData: Data?

    public init(rtfData: Data? = nil, htmlData: Data? = nil) {
        self.rtfData = rtfData
        self.htmlData = htmlData
    }

    public var isEmpty: Bool {
        (rtfData == nil || rtfData?.isEmpty == true) && (htmlData == nil || htmlData?.isEmpty == true)
    }
}

public enum ClipboardFilterScope: Equatable, Sendable {
    case all
    case pinned
    case text
    case image
    case files
    case board(String)
}

public struct ClipboardEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let kind: ClipboardEntryKind
    public let text: String
    public let filePaths: [String]
    public let imageFileName: String?
    public let imageWidth: Int?
    public let imageHeight: Int?
    public let byteSize: Int
    public let sourceAppName: String?
    public let sourceAppBundleID: String?
    public let firstCopiedAt: Date
    public var timestamp: Date
    public var copyCount: Int
    public var pinned: Bool
    public var hasRichText: Bool
    public var ocrText: String?
    public var boardName: String?

    public init(
        id: UUID = UUID(),
        kind: ClipboardEntryKind,
        text: String,
        filePaths: [String] = [],
        imageFileName: String? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        byteSize: Int? = nil,
        sourceAppName: String? = nil,
        sourceAppBundleID: String? = nil,
        firstCopiedAt: Date? = nil,
        timestamp: Date = Date(),
        copyCount: Int = 1,
        pinned: Bool = false,
        hasRichText: Bool = false,
        ocrText: String? = nil,
        boardName: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.filePaths = filePaths
        self.imageFileName = imageFileName
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.byteSize = byteSize ?? text.utf8.count
        self.sourceAppName = sourceAppName
        self.sourceAppBundleID = sourceAppBundleID
        self.firstCopiedAt = firstCopiedAt ?? timestamp
        self.timestamp = timestamp
        self.copyCount = max(1, copyCount)
        self.pinned = pinned
        self.hasRichText = hasRichText
        self.ocrText = ocrText
        self.boardName = boardName
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, text, filePaths, imageFileName, imageWidth, imageHeight, byteSize
        case sourceAppName, sourceAppBundleID, firstCopiedAt, timestamp, copyCount, pinned
        case hasRichText, ocrText, boardName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(ClipboardEntryKind.self, forKey: .kind)
        text = try c.decode(String.self, forKey: .text)
        filePaths = try c.decodeIfPresent([String].self, forKey: .filePaths) ?? []
        imageFileName = try c.decodeIfPresent(String.self, forKey: .imageFileName)
        imageWidth = try c.decodeIfPresent(Int.self, forKey: .imageWidth)
        imageHeight = try c.decodeIfPresent(Int.self, forKey: .imageHeight)
        byteSize = try c.decodeIfPresent(Int.self, forKey: .byteSize) ?? text.utf8.count
        sourceAppName = try c.decodeIfPresent(String.self, forKey: .sourceAppName)
        sourceAppBundleID = try c.decodeIfPresent(String.self, forKey: .sourceAppBundleID)
        let ts = try c.decode(Date.self, forKey: .timestamp)
        timestamp = ts
        firstCopiedAt = try c.decodeIfPresent(Date.self, forKey: .firstCopiedAt) ?? ts
        copyCount = max(1, try c.decodeIfPresent(Int.self, forKey: .copyCount) ?? 1)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        hasRichText = try c.decodeIfPresent(Bool.self, forKey: .hasRichText) ?? false
        ocrText = try c.decodeIfPresent(String.self, forKey: .ocrText)
        boardName = try c.decodeIfPresent(String.self, forKey: .boardName)
    }

    public var previewLine: String {
        if kind == .image {
            let base: String
            if let w = imageWidth, let h = imageHeight, w > 0, h > 0 {
                base = L("图像 (\(w)×\(h))", "Image (\(w)×\(h))")
            } else {
                base = text.isEmpty ? L("图像", "Image") : text
            }
            if let ocr = ocrText?.trimmingCharacters(in: .whitespacesAndNewlines), !ocr.isEmpty {
                let compactOCR = ocr.replacingOccurrences(of: "\n", with: " ")
                let clipped = compactOCR.count > 48 ? String(compactOCR.prefix(48)) + "…" : compactOCR
                return "\(base) · \(clipped)"
            }
            return base
        }
        let single = text.replacingOccurrences(of: "\n", with: " ↵ ").trimmingCharacters(in: .whitespacesAndNewlines)
        if single.count > 110 {
            return String(single.prefix(110)) + "…"
        }
        return single
    }

    /// 若文本为标准十六进制颜色码（如 `#555555` 或 `#FF8800`），返回标准化十六进制字符串用于色块预览
    public var detectedColorHex: String? {
        guard kind == .text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let hex = String(trimmed.dropFirst())
        guard hex.count == 6 || hex.count == 3 || hex.count == 8 else { return nil }
        guard hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return trimmed.uppercased()
    }

    /// 若文本为单个有效的 http/https 链接，返回 URL 用于快捷浏览器打开（拒绝控制字符、空白与非 HTTP(S) scheme）
    public var detectedURL: URL? {
        guard kind == .text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    /// 若文本为合法 JSON 对象或数组，返回格式化后的美化 JSON 字符串
    public var prettyPrintedJSON: String? {
        guard kind == .text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) else {
            return nil
        }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              JSONSerialization.isValidJSONObject(obj),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let out = String(data: pretty, encoding: .utf8) else {
            return nil
        }
        return out
    }

    /// 检测本地存在的非云端占位路径（含软链目标 SF_DATALESS 守卫，防止触发云盘误下载）
    public var detectedLocalPath: String? {
        if kind == .fileURLs, let first = filePaths.first, !first.isEmpty {
            let url = URL(fileURLWithPath: first)
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
            return FileManager.default.fileExists(atPath: first) ? first : nil
        }
        guard kind == .text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return nil }
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        return FileManager.default.fileExists(atPath: expanded) ? expanded : nil
    }
}

public struct ClipboardVaultStats: Sendable {
    public let totalCount: Int
    public let pinnedCount: Int
    public let imageCount: Int
    public let diskBytes: Int64
    public let vaultPath: String
    public let isEncrypted: Bool
}

/// 商业级加密单文件剪贴板历史管理器
/// - 单一不透明加密容器 `clipboard_vault.prismcb`（SQLite3 WAL + Apple CryptoKit AES-256-GCM 逐条加密）
/// - 支持富文本（RTF / HTML）加密保留与纯文本剥离、离线 Vision OCR 图片文字检索、顺序粘贴队列、自定义分组收藏板、自动过期策略与可选钥匙串主密钥托管
public enum ClipboardPreviewMode: Equatable, Sendable {
    case colorSwatch
    case image
    case text
}

public final class ClipboardHistoryService: @unchecked Sendable {
    public static let shared = ClipboardHistoryService()
    public static let didUpdateNotification = Notification.Name("com.nickel9740.prism.clipboardDidUpdate")
    public static let didCaptureNewEntryNotification = Notification.Name("com.nickel9740.prism.clipboardDidCaptureNewEntry")

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// 即使开启「单图不限制（0）」也保留的硬性防 OOM / 防 SQLITE_TOOBIG 安全护栏
    public static let hardMaxImagePixels = 100_000_000
    public static let hardMaxImageBlobBytes = 256 * 1024 * 1024
    /// 富文本 RTF / HTML 载荷单条体积上限（512 KB）
    public static let maxRichTextBytes = 512 * 1024
    /// 图像编码队列背压总字节上限（128 MB）与离线 OCR 队列最大排队任务数（4 项），防止高频截图 OOM
    public static let maxPendingImageEncodeBytes = 128 * 1024 * 1024
    public static let maxPendingOCRJobs = 4

    private static let keychainServiceName = "com.nickel9740.prism.clipboard.vaultkey"

    private let lock = NSLock()
    private let diskQueue = DispatchQueue(label: "com.nickel9740.prism.clipboard.vault", qos: .utility)
    /// 串行图像编码队列：避免连续复制多张高分辨率图像时并行解码叠加峰值内存 OOM
    private let imageEncodeQueue = DispatchQueue(label: "com.nickel9740.prism.clipboard.imgencode", qos: .utility)
    /// 串行低优先级离线 Vision OCR 队列：零主线程阻塞
    private let ocrQueue = DispatchQueue(label: "com.nickel9740.prism.clipboard.ocr", qos: .utility)

    private var db: OpaquePointer?
    private let vaultKey: SymmetricKey?
    public let vaultKeyError: String?
    private var entries: [ClipboardEntry] = []
    private var pasteQueueIDs: [UUID] = []
    private var pasteboardOverride: NSPasteboard?
    private var activePasteboard: NSPasteboard {
        lock.lock()
        let pb = pasteboardOverride
        lock.unlock()
        return pb ?? .general
    }

    /// Test-only override so tests operate on `NSPasteboard.withUniqueName()` instead of mutating `NSPasteboard.general`.
    public func setPasteboardForTesting(_ pasteboard: NSPasteboard?) {
        lock.lock()
        pasteboardOverride = pasteboard
        lastChangeCount = (pasteboard ?? .general).changeCount
        lock.unlock()
    }

    private var lastChangeCount: Int = NSPasteboard.general.changeCount
    private var cachedDiskBytes: Int64 = 0
    private var pendingImageEncodeBytes: Int = 0
    private var pendingOCRJobs: Int = 0
    private var timer: Timer?
    private var sleepObserversInstalled = false
    private var sleepObserverTokens: [NSObjectProtocol] = []
    private let containerDir: URL
    private var maxEntriesLimit: Int
    private var maxImageBytesLimit: Int
    private var ignoreSensitiveAppsFlag: Bool = true
    private var preserveRichTextFlag: Bool = true
    private var autoOCRImagesFlag: Bool = true
    private var autoExpireHoursLimit: Int = 0
    private var useKeychainKeyFlag: Bool = false
    private var lastExpireSweepAt: Date = .distantPast
    private let maxTextBytes = 256 * 1024 // 单条纯文本上限 256 KB

    private static let ignoredTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
        NSPasteboard.PasteboardType("com.agilebits.onepassword"),
        NSPasteboard.PasteboardType("com.apple.passwordmanager")
    ]

    private static let ignoredBundleIDs: Set<String> = [
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc"
    ]

    private var _onUpdate: (() -> Void)?
    public var onUpdate: (() -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onUpdate
        }
        set {
            lock.lock()
            _onUpdate = newValue
            lock.unlock()
        }
    }

    /// 统一预览路由判定（供 ClipboardPopover 与自动化测试复用，避免依赖已废弃的 imageFileName）
    public static func previewMode(for entry: ClipboardEntry) -> ClipboardPreviewMode {
        if entry.detectedColorHex != nil { return .colorSwatch }
        if entry.kind == .image || entry.imageFileName != nil { return .image }
        return .text
    }

    /// 检查辅助功能权限（用于可选的「选中即直接自动粘贴 ⌘V」功能）
    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = ["AXTrustedCheckOptionPrompt" as CFString: kCFBooleanTrue as Any] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    /// 纯函数安全门控：发送合成 ⌘V 前校验目标 PID 与当前前台进程完全一致且非敏感密码管理器应用
    public static func shouldEmitAutoPaste(
        targetPID: pid_t?,
        currentFrontmostPID: pid_t?,
        frontmostBundleID: String?,
        ignoreSensitiveApps: Bool
    ) -> Bool {
        guard let targetPID, let currentFrontmostPID, targetPID == currentFrontmostPID else {
            return false
        }
        if ignoreSensitiveApps, let bid = frontmostBundleID, ignoredBundleIDs.contains(bid) {
            return false
        }
        return true
    }

    /// 向当前获得焦点的前置应用发送合成 ⌘V 粘贴事件（仅在已授辅助功能权限时调用）
    public static func simulateCommandV() {
        guard AXIsProcessTrusted() else { return }
        let src = CGEventSource(stateID: .hidSystemState)
        let vKeyCode: CGKeyCode = 9 // kVK_ANSI_V
        guard let keyDown = CGEvent(keyboardEventSource: src, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: vKeyCode, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    public var vaultFileURL: URL {
        containerDir.appendingPathComponent("clipboard_vault.prismcb")
    }

    private var vaultKeyFileURL: URL {
        containerDir.appendingPathComponent(".clipboard_vault.key")
    }

    private var legacyStoreURL: URL {
        containerDir.appendingPathComponent("clipboard_history.json")
    }

    private var legacyImagesDirectoryURL: URL {
        containerDir.appendingPathComponent("clipboard_images", isDirectory: true)
    }

    private var keychainAccountName: String {
        if containerDir.standardizedFileURL == Self.defaultContainerDirURL.standardizedFileURL {
            return "default_vault_key"
        }
        let digest = SHA256.hash(data: Data(containerDir.standardizedFileURL.path.utf8))
        return "custom_" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// 检测容器目录是否存在遗留明文 JSON 或散落图片目录（例如旧版进程回写）
    public var hasLegacyPlaintextFiles: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: legacyStoreURL.path) || fm.fileExists(atPath: legacyImagesDirectoryURL.path)
    }

    public init(
        containerDirectory: URL? = nil,
        maxEntries: Int = 200,
        maxImageMB: Int = 16,
        keychainKeyLoader: ((String) -> Data?)? = nil
    ) {
        if let dir = containerDirectory {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            Self.enforcePrivatePermissions(on: dir, isDirectory: true)
            self.containerDir = dir
        } else {
            self.containerDir = Self.defaultContainerDirURL
        }
        self.maxEntriesLimit = max(1, min(2000, maxEntries))
        self.maxImageBytesLimit = maxImageMB <= 0 ? 0 : max(1, min(64, maxImageMB)) * 1024 * 1024
        let keyURL = self.containerDir.appendingPathComponent(".clipboard_vault.key")
        let vaultURL = self.containerDir.appendingPathComponent("clipboard_vault.prismcb")
        let account = Self.keychainAccountName(for: self.containerDir)
        let loader = keychainKeyLoader ?? { acct in Self.loadKeyFromKeychain(account: acct) }
        let (loadedKey, keyErr, loadedFromKeychain) = Self.loadOrCreateVaultKey(
            at: keyURL,
            vaultURL: vaultURL,
            keychainAccount: account,
            keychainKeyLoader: loader
        )
        self.vaultKey = loadedKey
        self.vaultKeyError = keyErr
        self.useKeychainKeyFlag = loadedFromKeychain
        if loadedKey != nil {
            diskQueue.sync {
                self.openVaultDBLocked()
                self.migrateLegacyPlaintextIfNeededLocked()
                self.loadEntriesFromVaultLocked()
                self.refreshCachedDiskBytesLocked()
            }
            diskQueue.async { [weak self] in
                self?.upgradeLegacyBlobsToV3Locked()
            }
        }
    }

    /// 按需在后台迁移并清理残留的旧版明文剪贴板文件
    public func migrateLegacyPlaintextAsync(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        diskQueue.async { [weak self] in
            guard let self, self.vaultKey != nil else {
                Task { @MainActor in completion(false) }
                return
            }
            self.migrateLegacyPlaintextIfNeededLocked()
            self.loadEntriesFromVaultLocked()
            let cleaned = !self.hasLegacyPlaintextFiles
            self.notifyUpdate()
            Task { @MainActor in completion(cleaned) }
        }
    }

    deinit {
        for token in sleepObserverTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        sleepObserverTokens.removeAll()
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    /// 当前单张图片体积上限（字节；0 表示不限制）
    public var currentMaxImageBytesLimit: Int {
        lock.lock(); defer { lock.unlock() }
        return maxImageBytesLimit
    }

    /// 向后兼容旧版签名：动态更新容量上限、单图上限与密码管理器过滤策略
    public func applyLimits(maxEntries: Int, maxImageMB: Int, ignoreSensitiveApps: Bool = true) {
        let clampedMax = max(1, min(2000, maxEntries))
        let clampedImgBytes = maxImageMB <= 0 ? 0 : max(1, min(64, maxImageMB)) * 1024 * 1024
        var evictedIDs: [UUID] = []

        lock.lock()
        maxEntriesLimit = clampedMax
        maxImageBytesLimit = clampedImgBytes
        ignoreSensitiveAppsFlag = ignoreSensitiveApps
        while entries.count > maxEntriesLimit {
            if let oldestIdx = Self.oldestUnpinnedIndex(in: entries) {
                evictedIDs.append(entries[oldestIdx].id)
                entries.remove(at: oldestIdx)
            } else {
                break
            }
        }
        if !evictedIDs.isEmpty {
            let evictedSet = Set(evictedIDs)
            pasteQueueIDs.removeAll { evictedSet.contains($0) }
        }
        lock.unlock()

        if !evictedIDs.isEmpty {
            diskQueue.async { [weak self] in
                self?.deleteRowsLocked(ids: evictedIDs)
            }
            notifyUpdate()
        }
    }

    /// 完整同步全部剪贴板 v2 运行时配置（容量、图片上限、隐私过滤、富文本、离线 OCR、自动过期、钥匙串托管）
    public func applySettings(
        maxEntries: Int,
        maxImageMB: Int,
        ignoreSensitiveApps: Bool,
        preserveRichText: Bool,
        autoOCRImages: Bool,
        autoExpireHours: Int,
        useKeychainKey: Bool
    ) {
        applyLimits(maxEntries: maxEntries, maxImageMB: maxImageMB, ignoreSensitiveApps: ignoreSensitiveApps)
        let clampedExpire = max(0, min(8760, autoExpireHours))
        var shouldSyncKeychain = false
        lock.lock()
        preserveRichTextFlag = preserveRichText
        autoOCRImagesFlag = autoOCRImages
        autoExpireHoursLimit = clampedExpire
        if useKeychainKeyFlag != useKeychainKey {
            shouldSyncKeychain = true
        }
        lock.unlock()

        if clampedExpire > 0 {
            _ = purgeExpiredEntriesIfNeeded()
        }
        if shouldSyncKeychain, setKeychainHostingEnabled(useKeychainKey) {
            lock.lock()
            useKeychainKeyFlag = useKeychainKey
            lock.unlock()
        }
    }

    /// 当前内存状态是否标记为钥匙串托管密钥
    public var isUsingKeychainKey: Bool {
        lock.lock()
        defer { lock.unlock() }
        return useKeychainKeyFlag
    }

    /// 可选将当前 256-bit 保险库主密钥托管至 macOS 钥匙串：
    /// 开启时在回读校验完全一致后删除本地 `.clipboard_vault.key`；关闭时先原子写回 `0o600` 本地密钥再删除钥匙串条目（零数据丢失）
    @discardableResult
    public func setKeychainHostingEnabled(_ enabled: Bool) -> Bool {
        guard let vaultKey else { return false }
        let account = keychainAccountName
        let keyURL = containerDir.appendingPathComponent(".clipboard_vault.key")
        let keyData = vaultKey.withUnsafeBytes { Data($0) }
        if enabled {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.keychainServiceName,
                kSecAttrAccount as String: account
            ]
            let attrs: [String: Any] = [
                kSecValueData as String: keyData,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
            let savedOK: Bool
            if updateStatus == errSecSuccess {
                savedOK = true
            } else {
                var addQuery = query
                addQuery[kSecValueData as String] = keyData
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                savedOK = (SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess)
            }
            guard savedOK,
                  let verified = Self.loadKeyFromKeychain(account: account),
                  verified == keyData else {
                return false
            }
            // 回读验证一致后移除磁盘明文主密钥副本
            var st = stat()
            if lstat(keyURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
                try? FileManager.default.removeItem(at: keyURL)
            }
            return true
        } else {
            // 先写回本地 0o600 密钥文件并确认有效，再删除钥匙串副本
            do {
                try PrismAtomicFileWriter.write0600(keyData, to: keyURL)
                guard let check = Self.readRegularFileNoFollow(at: keyURL, maxBytes: 4096), check == keyData else {
                    return false
                }
            } catch {
                return false
            }
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.keychainServiceName,
                kSecAttrAccount as String: account
            ]
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
    }

    /// 检测钥匙串中是否已托管当前容器的加密主密钥
    public func hasKeychainHostedKey() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainServiceName,
            kSecAttrAccount as String: keychainAccountName,
            kSecReturnData as String: false
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    /// 按过期时长自动清理未置顶的旧剪贴板条目（置顶条目永久保留）
    @discardableResult
    public func purgeExpiredEntriesIfNeeded(now: Date = Date()) -> Int {
        lock.lock()
        let hours = autoExpireHoursLimit
        guard hours > 0 else {
            lock.unlock()
            return 0
        }
        let cutoff = now.addingTimeInterval(-Double(hours) * 3600.0)
        var expiredIDs: [UUID] = []
        entries.removeAll { entry in
            if !entry.pinned && entry.timestamp < cutoff {
                expiredIDs.append(entry.id)
                return true
            }
            return false
        }
        if !expiredIDs.isEmpty {
            let expiredSet = Set(expiredIDs)
            pasteQueueIDs.removeAll { expiredSet.contains($0) }
        }
        lastExpireSweepAt = now
        lock.unlock()

        guard !expiredIDs.isEmpty else { return 0 }
        diskQueue.async { [weak self] in
            self?.deleteRowsLocked(ids: expiredIDs)
        }
        notifyUpdate()
        return expiredIDs.count
    }

    private static func oldestUnpinnedIndex(in list: [ClipboardEntry]) -> Int? {
        list.enumerated()
            .filter { !$0.element.pinned }
            .min(by: { $0.element.timestamp < $1.element.timestamp })?
            .offset
    }

    private func computeVaultDiskBytesLocked() -> Int64 {
        var sum: Int64 = 0
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let p = vaultFileURL.path + suffix
            if let attrs = try? fm.attributesOfItem(atPath: p),
               let sz = attrs[.size] as? NSNumber {
                sum += sz.int64Value
            }
        }
        return sum
    }

    private func refreshCachedDiskBytesLocked() {
        let bytes = computeVaultDiskBytesLocked()
        lock.lock()
        cachedDiskBytes = bytes
        lock.unlock()
    }

    /// O(1) 无阻塞读取当前保险库统计快照（绝不在主线程同步等待 diskQueue）
    public func vaultStats() -> ClipboardVaultStats {
        lock.lock()
        let total = entries.count
        let pinned = entries.filter(\.pinned).count
        let images = entries.filter { $0.kind == .image }.count
        let bytes = cachedDiskBytes
        lock.unlock()

        return ClipboardVaultStats(
            totalCount: total,
            pinnedCount: pinned,
            imageCount: images,
            diskBytes: bytes,
            vaultPath: vaultFileURL.path,
            isEncrypted: vaultKey != nil
        )
    }

    /// 异步读取加密保险库磁盘统计，绝不阻塞主线程 UI
    public func vaultStatsAsync(completion: @escaping @MainActor @Sendable (ClipboardVaultStats) -> Void) {
        lock.lock()
        let total = entries.count
        let pinned = entries.filter(\.pinned).count
        let images = entries.filter { $0.kind == .image }.count
        lock.unlock()
        let path = vaultFileURL.path
        let encrypted = vaultKey != nil
        diskQueue.async { [weak self] in
            let bytes = self?.computeVaultDiskBytesLocked() ?? 0
            let stats = ClipboardVaultStats(
                totalCount: total,
                pinnedCount: pinned,
                imageCount: images,
                diskBytes: bytes,
                vaultPath: path,
                isEncrypted: encrypted
            )
            Task { @MainActor in completion(stats) }
        }
    }

    private func notifyUpdate() {
        let cb = onUpdate
        let fire = {
            cb?()
            NotificationCenter.default.post(name: Self.didUpdateNotification, object: self)
        }
        if Thread.isMainThread {
            fire()
        } else {
            DispatchQueue.main.async(execute: fire)
        }
    }

    private func notifyCapturedEntry(_ entry: ClipboardEntry) {
        let userInfo: [String: Any] = [
            "entryID": entry.id,
            "kind": entry.kind.rawValue,
            "entry": entry,
            "preview": String(entry.text.prefix(120))
        ]
        let fire = {
            NotificationCenter.default.post(name: Self.didCaptureNewEntryNotification, object: self, userInfo: userInfo)
        }
        if Thread.isMainThread {
            fire()
        } else {
            DispatchQueue.main.async(execute: fire)
        }
    }

    private var isIdleMode = false

    @MainActor
    public func startMonitoring() {
        installSleepWakeObserversIfNeeded()
        rescheduleTimer()
    }

    @MainActor
    public func setIdleMode(_ idle: Bool) {
        guard isIdleMode != idle else { return }
        isIdleMode = idle
        if timer != nil {
            rescheduleTimer()
        }
    }

    @MainActor
    private func rescheduleTimer() {
        timer?.invalidate()
        let cc = activePasteboard.changeCount
        lock.lock()
        lastChangeCount = cc
        lock.unlock()
        let interval: TimeInterval = isIdleMode ? 2.0 : 0.6
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.pollPasteboard()
        }
        t.tolerance = isIdleMode ? 0.5 : 0.2
        timer = t
    }

    @MainActor
    public func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    @MainActor
    private func installSleepWakeObserversIfNeeded() {
        guard !sleepObserversInstalled else { return }
        sleepObserversInstalled = true
        let nc = NSWorkspace.shared.notificationCenter
        let t1 = nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopMonitoring() }
        }
        let t2 = nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                let cfg = ThemeConfig.load()
                if cfg.clipboardAutoExpireHours > 0 {
                    _ = self?.purgeExpiredEntriesIfNeeded()
                }
                if cfg.clipboardMonitoringEnabled {
                    self?.startMonitoring()
                }
            }
        }
        sleepObserverTokens.append(contentsOf: [t1, t2])
    }

    public func allEntries(filter: String = "") -> [ClipboardEntry] {
        allEntries(filter: filter, scope: .all)
    }

    public func allEntries(filter: String = "", scope: ClipboardFilterScope) -> [ClipboardEntry] {
        lock.lock()
        let copy = entries
        lock.unlock()

        let scoped: [ClipboardEntry]
        switch scope {
        case .all:
            scoped = copy
        case .pinned:
            scoped = copy.filter(\.pinned)
        case .text:
            scoped = copy.filter { $0.kind == .text }
        case .image:
            scoped = copy.filter { $0.kind == .image }
        case .files:
            scoped = copy.filter { $0.kind == .fileURLs }
        case .board(let name):
            scoped = copy.filter { $0.boardName == name }
        }

        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty ? scoped : scoped.filter {
            $0.text.lowercased().contains(q)
                || ($0.ocrText?.lowercased().contains(q) == true)
                || ($0.boardName?.lowercased().contains(q) == true)
                || ($0.sourceAppName?.lowercased().contains(q) == true)
                || $0.filePaths.contains { $0.lowercased().contains(q) }
        }
        return filtered.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            return lhs.timestamp > rhs.timestamp
        }
    }

    // MARK: - Pinboards / Category Boards

    public func setBoard(_ boardName: String?, for id: UUID) {
        let normalized = boardName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (normalized?.isEmpty == false) ? normalized : nil
        var updated: ClipboardEntry?
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].boardName = finalName
            updated = entries[idx]
        }
        lock.unlock()
        if let entry = updated {
            diskQueue.async { [weak self] in
                _ = self?.upsertMetaOnlyLocked(entry)
            }
            notifyUpdate()
        }
    }

    public func renameBoard(from oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != oldName else { return }
        var updatedList: [ClipboardEntry] = []
        lock.lock()
        for i in entries.indices where entries[i].boardName == oldName {
            entries[i].boardName = trimmed
            updatedList.append(entries[i])
        }
        lock.unlock()
        if !updatedList.isEmpty {
            diskQueue.async { [weak self] in
                guard let self else { return }
                for e in updatedList {
                    _ = self.upsertMetaOnlyLocked(e)
                }
            }
            notifyUpdate()
        }
    }

    public func deleteBoard(_ name: String) {
        var updatedList: [ClipboardEntry] = []
        lock.lock()
        for i in entries.indices where entries[i].boardName == name {
            entries[i].boardName = nil
            updatedList.append(entries[i])
        }
        lock.unlock()
        if !updatedList.isEmpty {
            diskQueue.async { [weak self] in
                guard let self else { return }
                for e in updatedList {
                    _ = self.upsertMetaOnlyLocked(e)
                }
            }
            notifyUpdate()
        }
    }

    public func usedBoardNames() -> [String] {
        lock.lock()
        let set = Set(entries.compactMap(\.boardName).filter { !$0.isEmpty })
        lock.unlock()
        return set.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // MARK: - Sequential Paste Queue (FIFO)

    public func pasteQueueEntries() -> [ClipboardEntry] {
        lock.lock()
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let validIDs = pasteQueueIDs.filter { byID[$0] != nil }
        pasteQueueIDs = validIDs
        let result = validIDs.compactMap { byID[$0] }
        lock.unlock()
        return result
    }

    public func pasteQueueCount() -> Int {
        pasteQueueEntries().count
    }

    public func isInPasteQueue(id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pasteQueueIDs.contains(id)
    }

    public func enqueueForSequentialPaste(id: UUID) {
        var changed = false
        lock.lock()
        if entries.contains(where: { $0.id == id }), !pasteQueueIDs.contains(id) {
            pasteQueueIDs.append(id)
            changed = true
        }
        lock.unlock()
        if changed { notifyUpdate() }
    }

    public func removeFromPasteQueue(id: UUID) {
        var changed = false
        lock.lock()
        if let idx = pasteQueueIDs.firstIndex(of: id) {
            pasteQueueIDs.remove(at: idx)
            changed = true
        }
        lock.unlock()
        if changed { notifyUpdate() }
    }

    public func clearPasteQueue() {
        var changed = false
        lock.lock()
        if !pasteQueueIDs.isEmpty {
            pasteQueueIDs.removeAll()
            changed = true
        }
        lock.unlock()
        if changed { notifyUpdate() }
    }

    /// 按 FIFO 弹出顺序粘贴队列首项，并可选立即写入系统剪贴板
    @discardableResult
    public func popNextFromPasteQueue(copyToPasteboard shouldCopy: Bool = true, plainText: Bool = false) -> ClipboardEntry? {
        var nextEntry: ClipboardEntry?
        lock.lock()
        while !pasteQueueIDs.isEmpty {
            let headID = pasteQueueIDs.removeFirst()
            if let found = entries.first(where: { $0.id == headID }) {
                nextEntry = found
                break
            }
        }
        lock.unlock()

        if let entry = nextEntry {
            if shouldCopy {
                copyToPasteboard(entry, plainText: plainText)
            } else {
                notifyUpdate()
            }
        }
        return nextEntry
    }

    // MARK: - Pin / Delete / Clear

    public func togglePin(id: UUID) {
        var updated: ClipboardEntry?
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].pinned.toggle()
            updated = entries[idx]
        }
        lock.unlock()
        if let entry = updated {
            diskQueue.async { [weak self] in
                self?.upsertMetaOnlyLocked(entry)
            }
        }
        notifyUpdate()
    }

    public func delete(id: UUID) {
        lock.lock()
        entries.removeAll { $0.id == id }
        pasteQueueIDs.removeAll { $0 == id }
        lock.unlock()
        diskQueue.async { [weak self] in
            self?.deleteRowLocked(id: id)
            self?.runIncrementalVacuumLocked()
        }
        notifyUpdate()
    }

    public func clearUnpinned() {
        var removedIDs: [UUID] = []
        lock.lock()
        for e in entries where !e.pinned {
            removedIDs.append(e.id)
        }
        entries.removeAll { !$0.pinned }
        let removedSet = Set(removedIDs)
        pasteQueueIDs.removeAll { removedSet.contains($0) }
        lock.unlock()
        if !removedIDs.isEmpty {
            diskQueue.async { [weak self] in
                self?.deleteRowsLocked(ids: removedIDs)
            }
        }
        notifyUpdate()
    }

    /// 清空全部条目（含置顶）并执行 SQLite VACUUM 立即回收加密保险库磁盘空间（同步版，仅供测试或退出屏障）
    public func clearAllAndVacuum() {
        lock.lock()
        entries.removeAll()
        pasteQueueIDs.removeAll()
        lock.unlock()
        diskQueue.sync {
            self.executeClearAllAndVacuumLocked()
        }
        notifyUpdate()
    }

    /// 异步清空并执行 SQLite VACUUM，避免大库压缩期间冻结主线程 UI
    public func clearAllAndVacuumAsync(completion: (@MainActor @Sendable () -> Void)? = nil) {
        lock.lock()
        entries.removeAll()
        pasteQueueIDs.removeAll()
        lock.unlock()
        notifyUpdate()
        diskQueue.async { [weak self] in
            self?.executeClearAllAndVacuumLocked()
            if let completion {
                Task { @MainActor in completion() }
            }
        }
    }

    private func executeClearAllAndVacuumLocked() {
        guard let db else { return }
        sqlite3_exec(db, "DELETE FROM entries;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        sqlite3_exec(db, "VACUUM;", nil, nil, nil)
        hardenVaultFilePermissionsLocked()
        refreshCachedDiskBytesLocked()
    }

    // MARK: - Decrypted Payload Readers (Image & Rich Text)

    /// 解密并读取单条图像记录的原始 PNG 数据（全程内存解密，绝不向磁盘落地明文临时文件）
    public func loadImageData(for entry: ClipboardEntry) -> Data? {
        guard entry.kind == .image else { return nil }
        return diskQueue.sync {
            self.readDecryptedBlobLocked(column: "image_blob", id: entry.id)
        }
    }

    /// 异步解密读取单条图像 PNG 数据，绝不阻塞主线程 UI
    public func loadImageDataAsync(for entry: ClipboardEntry, completion: @escaping @MainActor @Sendable (Data?) -> Void) {
        guard entry.kind == .image else {
            Task { @MainActor in completion(nil) }
            return
        }
        let id = entry.id
        diskQueue.async { [weak self] in
            let data = self?.readDecryptedBlobLocked(column: "image_blob", id: id)
            Task { @MainActor in completion(data) }
        }
    }

    /// 解密并读取单条文本记录的富文本（RTF / HTML）载荷
    public func loadRichPayload(for entry: ClipboardEntry) -> ClipboardRichPayload? {
        guard entry.kind == .text, entry.hasRichText else { return nil }
        return diskQueue.sync {
            guard let data = self.readDecryptedBlobLocked(column: "rich_blob", id: entry.id) else { return nil }
            return try? JSONDecoder().decode(ClipboardRichPayload.self, from: data)
        }
    }

    public func loadImage(for entry: ClipboardEntry) -> NSImage? {
        if entry.kind == .image, let data = loadImageData(for: entry), let img = NSImage(data: data) {
            return img
        }
        if entry.kind == .fileURLs, let first = entry.filePaths.first {
            let fileURL = URL(fileURLWithPath: first)
            if CloudGuard.isDatalessOrSymlinkTargetDataless(fileURL) { return nil }
            let ext = fileURL.pathExtension.lowercased()
            if ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "bmp"].contains(ext) {
                return NSImage(contentsOfFile: first)
            }
        }
        return nil
    }

    /// 按最大像素边长降采样解码图像缩略图（内存直解加密 BLOB，避免列表滚动解码 4K 原图，并跳过云端未下载文件）
    public func loadThumbnail(for entry: ClipboardEntry, maxPixelSize: Int = 128) -> NSImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(16, maxPixelSize)
        ]
        if entry.kind == .image {
            guard let data = loadImageData(for: entry),
                  let src = CGImageSourceCreateWithData(data as CFData, nil) else {
                return nil
            }
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                return NSImage(data: data)
            }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        if entry.kind == .fileURLs, let first = entry.filePaths.first {
            let fileURL = URL(fileURLWithPath: first)
            if CloudGuard.isDatalessOrSymlinkTargetDataless(fileURL) { return nil }
            let ext = fileURL.pathExtension.lowercased()
            guard ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "bmp"].contains(ext),
                  let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
                return nil
            }
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                return NSImage(contentsOf: fileURL)
            }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return nil
    }

    // MARK: - Vision Offline OCR for Clipboard Images

    /// 离线 Vision OCR 识别图片文字（返回识别结果与底层错误，便于诊断无头/沙盒 IOSurface 隔离）
    public static func recognizeTextDetailed(from imageData: Data) -> (text: String?, error: Error?) {
        guard !imageData.isEmpty,
              let src = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return (nil, nil)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return (joined.isEmpty ? nil : joined, nil)
        } catch {
            return (nil, error)
        }
    }

    /// 离线 Vision OCR 识别图片文字（同步辅助函数，需在后台线程调用）
    public static func recognizeTextSync(from imageData: Data) -> String? {
        recognizeTextDetailed(from: imageData).text
    }

    /// 写入或更新指定条目的 OCR 文字（加密持久化并实时可搜索）
    public func setOCRText(_ text: String?, for id: UUID) {
        let cleaned = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalOCR = (cleaned?.isEmpty == false) ? cleaned : nil
        var updated: ClipboardEntry?
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].ocrText = finalOCR
            updated = entries[idx]
        }
        lock.unlock()
        if let entry = updated {
            diskQueue.async { [weak self] in
                _ = self?.upsertMetaOnlyLocked(entry)
            }
            notifyUpdate()
        }
    }

    /// 当前排队中的离线 OCR 任务数（用于背压观测与测试）
    public var currentPendingOCRJobs: Int {
        lock.lock(); defer { lock.unlock() }
        return pendingOCRJobs
    }

    /// 按需在后台 OCR 队列执行识别：仅传递 entryID（不长期在闭包中持有整张 PNG 内存），超过 4 项背压上限自动跳过
    private func scheduleOCRIfEnabled(entryID: UUID) {
        lock.lock()
        let enabled = autoOCRImagesFlag
        let canEnqueue = enabled && pendingOCRJobs < Self.maxPendingOCRJobs
        if canEnqueue { pendingOCRJobs += 1 }
        lock.unlock()
        guard canEnqueue else { return }
        ocrQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.pendingOCRJobs = max(0, self.pendingOCRJobs - 1)
                self.lock.unlock()
            }
            self.lock.lock()
            let stillExists = self.entries.contains(where: { $0.id == entryID })
            self.lock.unlock()
            guard stillExists else { return }
            guard let pngData = self.diskQueue.sync(execute: { self.readDecryptedBlobLocked(column: "image_blob", id: entryID) }),
                  !pngData.isEmpty else {
                return
            }
            if let recognized = Self.recognizeTextSync(from: pngData) {
                self.setOCRText(recognized, for: entryID)
            }
        }
    }

    // MARK: - Copy to Pasteboard & Polling

    /// 向系统剪贴板写入纯文本，并可选同步 lastChangeCount 以避免 0.6s 轮询自回采产生重复条目
    public func writePlainStringToPasteboard(_ text: String, suppressCapture: Bool = true) {
        let pb = activePasteboard
        pb.clearContents()
        pb.setString(text, forType: .string)
        if suppressCapture {
            lock.lock()
            lastChangeCount = pb.changeCount
            lock.unlock()
        }
    }

    private func writePreparedEntryToPasteboard(_ entry: ClipboardEntry, plainText: Bool, pngData: Data?, rich: ClipboardRichPayload?) {
        let pb = activePasteboard
        pb.clearContents()
        if plainText {
            let str: String
            if entry.kind == .fileURLs {
                str = entry.filePaths.joined(separator: "\n")
            } else if entry.kind == .image, let ocr = entry.ocrText, !ocr.isEmpty {
                str = ocr
            } else {
                str = entry.text
            }
            pb.setString(str, forType: .string)
        } else if entry.kind == .image, let pngData {
            pb.setData(pngData, forType: .png)
        } else if entry.kind == .fileURLs && !entry.filePaths.isEmpty {
            let urls = entry.filePaths.map { URL(fileURLWithPath: $0) as NSURL }
            pb.writeObjects(urls)
        } else if entry.kind == .text, entry.hasRichText, let rich, !rich.isEmpty {
            var types: [NSPasteboard.PasteboardType] = [.string]
            if rich.rtfData != nil { types.insert(.rtf, at: 0) }
            if rich.htmlData != nil { types.insert(.html, at: 0) }
            pb.declareTypes(types, owner: nil)
            if let rtf = rich.rtfData { pb.setData(rtf, forType: .rtf) }
            if let html = rich.htmlData { pb.setData(html, forType: .html) }
            pb.setString(entry.text, forType: .string)
        } else {
            pb.setString(entry.text, forType: .string)
        }

        var updated: ClipboardEntry?
        lock.lock()
        lastChangeCount = pb.changeCount
        if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
            var item = entries.remove(at: idx)
            item.timestamp = Date()
            item.copyCount += 1
            entries.insert(item, at: 0)
            updated = item
        }
        lock.unlock()
        if let u = updated {
            diskQueue.async { [weak self] in
                _ = self?.upsertMetaOnlyLocked(u)
            }
        }
        notifyUpdate()
    }

    public func copyToPasteboard(_ entry: ClipboardEntry, plainText: Bool = false) {
        let pngData: Data? = (!plainText && entry.kind == .image) ? loadImageData(for: entry) : nil
        let rich: ClipboardRichPayload? = (!plainText && entry.kind == .text && entry.hasRichText) ? loadRichPayload(for: entry) : nil
        writePreparedEntryToPasteboard(entry, plainText: plainText, pngData: pngData, rich: rich)
    }

    /// 异步预解 BLOB 后再切回主线程写入系统剪贴板，避免大库 VACUUM/写入期间主线程冻结
    public func copyToPasteboardAsync(_ entry: ClipboardEntry, plainText: Bool = false, completion: (@MainActor @Sendable () -> Void)? = nil) {
        let needsImageBlob = !plainText && entry.kind == .image
        let needsRichBlob = !plainText && entry.kind == .text && entry.hasRichText
        if !needsImageBlob && !needsRichBlob {
            writePreparedEntryToPasteboard(entry, plainText: plainText, pngData: nil, rich: nil)
            if let completion {
                Task { @MainActor in completion() }
            }
            return
        }
        let id = entry.id
        diskQueue.async { [weak self] in
            guard let self else {
                if let completion { Task { @MainActor in completion() } }
                return
            }
            let pngData: Data? = needsImageBlob ? self.readDecryptedBlobLocked(column: "image_blob", id: id) : nil
            let rich: ClipboardRichPayload? = needsRichBlob ? {
                guard let data = self.readDecryptedBlobLocked(column: "rich_blob", id: id) else { return nil }
                return try? JSONDecoder().decode(ClipboardRichPayload.self, from: data)
            }() : nil
            Task { @MainActor in
                self.writePreparedEntryToPasteboard(entry, plainText: plainText, pngData: pngData, rich: rich)
                completion?()
            }
        }
    }

    public func pollPasteboard() {
        let now = Date()
        let pb = activePasteboard
        let currentChange = pb.changeCount
        lock.lock()
        let needSweep = autoExpireHoursLimit > 0 && now.timeIntervalSince(lastExpireSweepAt) >= 60.0
        let unchanged = (currentChange == lastChangeCount)
        if !unchanged { lastChangeCount = currentChange }
        let shouldIgnoreSensitive = ignoreSensitiveAppsFlag
        let maxBytes = maxImageBytesLimit
        let preserveRich = preserveRichTextFlag
        lock.unlock()
        if needSweep {
            _ = purgeExpiredEntriesIfNeeded(now: now)
        }
        guard !unchanged else { return }
        guard vaultKey != nil else { return }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName
        let appBundleID = frontApp?.bundleIdentifier

        if shouldIgnoreSensitive {
            if let frontID = appBundleID, Self.ignoredBundleIDs.contains(frontID) {
                return
            }
            if let types = pb.types, types.contains(where: { Self.ignoredTypes.contains($0) }) {
                return
            }
            // 逐项检查 pasteboardItems（部分密码管理器仅在单个 item 标注 ConcealedType）并二次校验 changeCount
            if let items = pb.pasteboardItems {
                for item in items {
                    if item.types.contains(where: { Self.ignoredTypes.contains($0) }) {
                        return
                    }
                }
            }
            if pb.changeCount != currentChange {
                return
            }
        }

        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let paths = urls.map { $0.path }
            let namesJoined = urls.map(\.lastPathComponent).joined(separator: ", ")
            let summary = paths.count == 1 ? paths[0] : L("\(paths.count) 个文件: \(namesJoined)", "\(paths.count) files: \(namesJoined)")
            insert(ClipboardEntry(
                kind: .fileURLs,
                text: summary,
                filePaths: paths,
                byteSize: summary.utf8.count,
                sourceAppName: appName,
                sourceAppBundleID: appBundleID
            ))
            return
        }

        // 支持图像剪贴板条目：前置体积门控 + 128MB 队列背压保护 + 串行队列编码
        let effectiveMaxBytes = maxBytes > 0 ? min(maxBytes, Self.hardMaxImageBlobBytes) : Self.hardMaxImageBlobBytes
        if pb.availableType(from: [.png]) != nil {
            if shouldIgnoreSensitive && pb.changeCount != currentChange { return }
            if let directPNG = pb.data(forType: .png), !directPNG.isEmpty {
                if shouldIgnoreSensitive && pb.changeCount != currentChange { return }
                guard directPNG.count <= effectiveMaxBytes else { return }
                let payloadBytes = directPNG.count
                lock.lock()
                let canQueue = (pendingImageEncodeBytes + payloadBytes) <= Self.maxPendingImageEncodeBytes
                if canQueue { pendingImageEncodeBytes += payloadBytes }
                lock.unlock()
                guard canQueue else { return }
                imageEncodeQueue.async { [weak self] in
                    guard let self else { return }
                    defer {
                        self.lock.lock()
                        self.pendingImageEncodeBytes = max(0, self.pendingImageEncodeBytes - payloadBytes)
                        self.lock.unlock()
                    }
                    let dims = Self.readImageDimensions(from: directPNG)
                    if let dims, dims.width * dims.height > Self.hardMaxImagePixels { return }
                    self.insertImage(
                        pngData: directPNG,
                        width: dims?.width,
                        height: dims?.height,
                        sourceAppName: appName,
                        sourceAppBundleID: appBundleID
                    )
                }
                return
            }
        }
        if pb.availableType(from: [.tiff]) != nil {
            if shouldIgnoreSensitive && pb.changeCount != currentChange { return }
            if let directTIFF = pb.data(forType: .tiff), !directTIFF.isEmpty {
                if shouldIgnoreSensitive && pb.changeCount != currentChange { return }
                let maxRawTIFF = maxBytes > 0 ? min(maxBytes * 6, Self.hardMaxImageBlobBytes * 2) : Self.hardMaxImageBlobBytes * 2
                guard directTIFF.count <= maxRawTIFF else { return }
                let payloadBytes = directTIFF.count
                lock.lock()
                let canQueue = (pendingImageEncodeBytes + payloadBytes) <= Self.maxPendingImageEncodeBytes
                if canQueue { pendingImageEncodeBytes += payloadBytes }
                lock.unlock()
                guard canQueue else { return }
                imageEncodeQueue.async { [weak self] in
                    guard let self else { return }
                    defer {
                        self.lock.lock()
                        self.pendingImageEncodeBytes = max(0, self.pendingImageEncodeBytes - payloadBytes)
                        self.lock.unlock()
                    }
                    let pixelLimit = maxBytes > 0 ? 40_000_000 : Self.hardMaxImagePixels
                    if let dims = Self.readImageDimensions(from: directTIFF), dims.width * dims.height > pixelLimit {
                        return
                    }
                    guard let pngData = self.convertTIFFToPNG(directTIFF), !pngData.isEmpty, pngData.count <= effectiveMaxBytes else { return }
                    let dims = Self.readImageDimensions(from: pngData)
                    self.insertImage(
                        pngData: pngData,
                        width: dims?.width,
                        height: dims?.height,
                        sourceAppName: appName,
                        sourceAppBundleID: appBundleID
                    )
                }
                return
            }
        }

        if let str = pb.string(forType: .string), !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard str.utf8.count <= maxTextBytes else { return }
            var richPayload: ClipboardRichPayload? = nil
            if preserveRich {
                let rtf = pb.data(forType: .rtf)
                let html = pb.data(forType: .html)
                let totalRichBytes = (rtf?.count ?? 0) + (html?.count ?? 0)
                if totalRichBytes > 0 && totalRichBytes <= Self.maxRichTextBytes {
                    richPayload = ClipboardRichPayload(rtfData: rtf, htmlData: html)
                }
            }
            let totalBytes = str.utf8.count + (richPayload?.rtfData?.count ?? 0) + (richPayload?.htmlData?.count ?? 0)
            insert(ClipboardEntry(
                kind: .text,
                text: str,
                byteSize: totalBytes,
                sourceAppName: appName,
                sourceAppBundleID: appBundleID,
                hasRichText: richPayload != nil
            ), richPayload: richPayload)
        }
    }

    private func convertTIFFToPNG(_ tiffData: Data?) -> Data? {
        autoreleasepool {
            guard let tiffData, !tiffData.isEmpty, let rep = NSBitmapImageRep(data: tiffData) else { return nil }
            return rep.representation(using: .png, properties: [:])
        }
    }

    /// 插入加密富文本条目（保留 RTF / HTML 加密载荷）
    @discardableResult
    public func insertRichText(
        _ text: String,
        rtfData: Data? = nil,
        htmlData: Data? = nil,
        sourceAppName: String? = nil,
        sourceAppBundleID: String? = nil
    ) -> ClipboardEntry {
        let payload = ClipboardRichPayload(rtfData: rtfData, htmlData: htmlData)
        let validRich = !payload.isEmpty && ((rtfData?.count ?? 0) + (htmlData?.count ?? 0) <= Self.maxRichTextBytes)
        let totalBytes = text.utf8.count + (validRich ? ((rtfData?.count ?? 0) + (htmlData?.count ?? 0)) : 0)
        let entry = ClipboardEntry(
            kind: .text,
            text: text,
            byteSize: totalBytes,
            sourceAppName: sourceAppName,
            sourceAppBundleID: sourceAppBundleID,
            hasRichText: validRich
        )
        insert(entry, richPayload: validRich ? payload : nil)
        return entry
    }

    /// 插入加密图像条目（直接加密 BLOB 存入单文件保险库，不落盘任何散落 PNG，并自动触发离线 OCR）
    @discardableResult
    public func insertImage(
        pngData: Data,
        width: Int? = nil,
        height: Int? = nil,
        sourceAppName: String? = nil,
        sourceAppBundleID: String? = nil
    ) -> ClipboardEntry {
        let entryID = UUID()
        let dimLabel = (width != nil && height != nil) ? L("图像 \(width!)×\(height!)", "Image \(width!)×\(height!)") : L("图像", "Image")
        let entry = ClipboardEntry(
            id: entryID,
            kind: .image,
            text: dimLabel,
            imageFileName: nil,
            imageWidth: width,
            imageHeight: height,
            byteSize: pngData.count,
            sourceAppName: sourceAppName,
            sourceAppBundleID: sourceAppBundleID
        )
        insert(entry, imageData: pngData)
        scheduleOCRIfEnabled(entryID: entryID)
        return entry
    }

    public func insert(_ entry: ClipboardEntry, imageData: Data? = nil, richPayload: ClipboardRichPayload? = nil) {
        var evictedEntries: [ClipboardEntry] = []
        var persistedEntry = entry
        var wasMerged = false

        lock.lock()
        if entry.kind != .image,
           let existing = entries.firstIndex(where: {
               guard $0.kind == entry.kind else { return false }
               if entry.kind == .fileURLs { return $0.filePaths == entry.filePaths }
               return $0.text == entry.text
           }) {
            wasMerged = true
            let prev = entries[existing]
            entries.remove(at: existing)
            let merged = ClipboardEntry(
                id: prev.id,
                kind: entry.kind,
                text: entry.text,
                filePaths: entry.filePaths,
                imageFileName: prev.imageFileName,
                imageWidth: entry.imageWidth ?? prev.imageWidth,
                imageHeight: entry.imageHeight ?? prev.imageHeight,
                byteSize: entry.byteSize,
                sourceAppName: entry.sourceAppName ?? prev.sourceAppName,
                sourceAppBundleID: entry.sourceAppBundleID ?? prev.sourceAppBundleID,
                firstCopiedAt: prev.firstCopiedAt,
                timestamp: entry.timestamp,
                copyCount: prev.copyCount + 1,
                pinned: prev.pinned,
                hasRichText: entry.hasRichText || prev.hasRichText,
                ocrText: entry.ocrText ?? prev.ocrText,
                boardName: entry.boardName ?? prev.boardName
            )
            entries.insert(merged, at: 0)
            persistedEntry = merged
        } else {
            entries.insert(entry, at: 0)
            while entries.count > maxEntriesLimit {
                if let oldestIdx = Self.oldestUnpinnedIndex(in: entries) {
                    evictedEntries.append(entries[oldestIdx])
                    entries.remove(at: oldestIdx)
                } else {
                    break
                }
            }
        }
        if !evictedEntries.isEmpty {
            let evictedSet = Set(evictedEntries.map(\.id))
            pasteQueueIDs.removeAll { evictedSet.contains($0) }
        }
        lock.unlock()

        let finalEntry = persistedEntry
        let evictedSnapshot = evictedEntries
        let isNewEntry = !wasMerged
        diskQueue.async { [weak self] in
            guard let self else { return }
            let saved = self.upsertRowLocked(entry: finalEntry, imageData: imageData, richPayload: richPayload)
            if saved {
                for ev in evictedSnapshot {
                    self.deleteRowLocked(id: ev.id)
                }
                if !evictedSnapshot.isEmpty {
                    self.runIncrementalVacuumLocked()
                }
            } else if isNewEntry {
                // 落盘失败（如只读保护态或超限 BLOB）：立即回滚内存幽灵条目并恢复被淘汰的旧条目
                self.lock.lock()
                self.entries.removeAll { $0.id == finalEntry.id }
                for ev in evictedSnapshot where !self.entries.contains(where: { $0.id == ev.id }) {
                    self.entries.append(ev)
                }
                self.entries.sort { ($0.pinned != $1.pinned) ? $0.pinned : ($0.timestamp > $1.timestamp) }
                self.lock.unlock()
                self.notifyUpdate()
            }
        }
        notifyUpdate()
        notifyCapturedEntry(finalEntry)
    }

    /// 同步落盘屏障（等待后台加密写入与 WAL 刷盘完成，用于应用退出前或自动化测试断言）
    public func flushSaveSync() {
        diskQueue.sync {
            guard let db else { return }
            sqlite3_exec(db, "PRAGMA wal_checkpoint(PASSIVE);", nil, nil, nil)
            self.hardenVaultFilePermissionsLocked()
        }
    }

    // MARK: - AES-256-GCM Encrypted Single-File SQLite Vault Internals

    private static var defaultContainerDirURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Prism", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        enforcePrivatePermissions(on: dir, isDirectory: true)
        return dir
    }

    private static func enforcePrivatePermissions(on url: URL, isDirectory: Bool) {
        let mode: Int = isDirectory ? 0o700 : 0o600
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private static func readImageDimensions(from data: Data) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { return nil }
        return (w, h)
    }

    private static func keychainAccountName(for dir: URL) -> String {
        if dir.standardizedFileURL == Self.defaultContainerDirURL.standardizedFileURL {
            return "default_vault_key"
        }
        let digest = SHA256.hash(data: Data(dir.standardizedFileURL.path.utf8))
        return "custom_" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func loadKeyFromKeychain(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainServiceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              data.count == 32 else {
            return nil
        }
        return data
    }

    private static func readRegularFileNoFollow(at url: URL, maxBytes: Int) -> Data? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
            return nil
        }
        var data = Data()
        let chunkSize = 64 * 1024
        var buf = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, chunkSize) }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if data.count + n > maxBytes { return nil }
            data.append(buf, count: n)
        }
        return data
    }

    private static func isSafeLegacyImageFileName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), !name.contains("\0"), !name.contains("..") else {
            return false
        }
        return true
    }

    /// 安全加载或首次创建 256-bit 保险库密钥：
    /// 若本地密钥缺失或损坏但本机钥匙串存在托管的 32 字节密钥副本，直接从钥匙串加载（不擅自重新落盘明文副本）；
    /// 若无钥匙串副本且本地密钥损坏，严禁覆盖，进入只读保护态以防既有密文永久失效。
    private static func loadOrCreateVaultKey(
        at url: URL,
        vaultURL: URL,
        keychainAccount: String,
        keychainKeyLoader: (String) -> Data?
    ) -> (key: SymmetricKey?, error: String?, loadedFromKeychain: Bool) {
        let fm = FileManager.default
        if let raw = readRegularFileNoFollow(at: url, maxBytes: 4096) {
            if raw.count == 32 {
                enforcePrivatePermissions(on: url, isDirectory: false)
                return (SymmetricKey(data: raw), nil, false)
            }
            if let recovered = keychainKeyLoader(keychainAccount), recovered.count == 32 {
                return (SymmetricKey(data: recovered), nil, true)
            }
            return (nil, L("检测到剪贴板加密密钥损坏或无法读取，已暂停写入以保护现有加密保险库", "Clipboard encryption key is corrupted or unreadable; writes paused to protect the existing vault"), false)
        }
        var st = stat()
        if lstat(url.path, &st) == 0 {
            if let recovered = keychainKeyLoader(keychainAccount), recovered.count == 32 {
                return (SymmetricKey(data: recovered), nil, true)
            }
            return (nil, L("检测到剪贴板加密密钥为非法符号链接或损坏文件，已暂停写入以保护现有加密保险库", "Clipboard encryption key is an invalid symlink or corrupted file; writes paused to protect the existing vault"), false)
        }
        if let recovered = keychainKeyLoader(keychainAccount), recovered.count == 32 {
            return (SymmetricKey(data: recovered), nil, true)
        }
        if let attrs = try? fm.attributesOfItem(atPath: vaultURL.path),
           let sz = attrs[.size] as? NSNumber, sz.int64Value > 0 {
            let stamp = Int(Date().timeIntervalSince1970)
            for suffix in ["", "-wal", "-shm"] {
                let src = URL(fileURLWithPath: vaultURL.path + suffix)
                if fm.fileExists(atPath: src.path) {
                    let bak = URL(fileURLWithPath: vaultURL.path + ".orphan.\(stamp).bak" + suffix)
                    try? fm.moveItem(at: src, to: bak)
                }
            }
        }
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data($0) }
        do {
            try PrismAtomicFileWriter.write0600(keyData, to: url)
            return (key, nil, false)
        } catch {
            return (nil, L("无法创建剪贴板加密密钥：\(error.localizedDescription)", "Failed to create clipboard encryption key: \(error.localizedDescription)"), false)
        }
    }

    private static let cbAADTagV2 = Data("prism.clipboard.v2".utf8)
    private static let cbV2Prefix = Data("PRISMCB2".utf8)
    private static let cbV3Prefix = Data("PRISMCB3".utf8)

    private static func cbAADTagV3(entryID: UUID, column: String) -> Data {
        Data("prism.clipboard.v3|\(entryID.uuidString)|\(column)".utf8)
    }

    private func encryptPayload(_ plain: Data, entryID: UUID, column: String) -> Data? {
        guard let vaultKey else { return nil }
        let aad = Self.cbAADTagV3(entryID: entryID, column: column)
        guard let combined = try? AES.GCM.seal(plain, using: vaultKey, authenticating: aad).combined else {
            return nil
        }
        var out = Data(capacity: Self.cbV3Prefix.count + combined.count)
        out.append(Self.cbV3Prefix)
        out.append(combined)
        return out
    }

    private func decryptPayload(_ combined: Data, entryID: UUID? = nil, column: String? = nil) -> Data? {
        guard let vaultKey else { return nil }
        if combined.count > Self.cbV3Prefix.count, combined.starts(with: Self.cbV3Prefix) {
            guard let entryID, let column else { return nil }
            let payload = combined.dropFirst(Self.cbV3Prefix.count)
            guard let box = try? AES.GCM.SealedBox(combined: payload) else { return nil }
            let aad = Self.cbAADTagV3(entryID: entryID, column: column)
            return try? AES.GCM.open(box, using: vaultKey, authenticating: aad)
        }
        if combined.count > Self.cbV2Prefix.count, combined.starts(with: Self.cbV2Prefix) {
            let payload = combined.dropFirst(Self.cbV2Prefix.count)
            guard let box = try? AES.GCM.SealedBox(combined: payload) else { return nil }
            return try? AES.GCM.open(box, using: vaultKey, authenticating: Self.cbAADTagV2)
        }
        // 兼容旧版无前缀历史密文（向后兼容解密，新写入与后台迁移一律使用 PRISMCB3 + (entryID, column) AAD）
        guard let box = try? AES.GCM.SealedBox(combined: combined) else { return nil }
        return try? AES.GCM.open(box, using: vaultKey)
    }

    /// 幂等后台无损升级历史 v1 / v2 剪贴板密文至 PRISMCB3（绑定 entryID 与列名 AAD，零数据丢失）
    private func upgradeLegacyBlobsToV3Locked() {
        guard let db, vaultKey != nil else { return }
        var rows: [(id: UUID, meta: Data, img: Data?, rich: Data?)] = []
        var sel: OpaquePointer?
        let selSQL = "SELECT id, meta_blob, image_blob, rich_blob FROM entries;"
        guard sqlite3_prepare_v2(db, selSQL, -1, &sel, nil) == SQLITE_OK, let sel else { return }
        while sqlite3_step(sel) == SQLITE_ROW {
            guard let cID = sqlite3_column_text(sel, 0),
                  let id = UUID(uuidString: String(cString: cID)),
                  let metaPtr = sqlite3_column_blob(sel, 1) else { continue }
            let metaLen = Int(sqlite3_column_bytes(sel, 1))
            guard metaLen > 0 else { continue }
            let metaData = Data(bytes: metaPtr, count: metaLen)
            let imgData: Data? = {
                guard let p = sqlite3_column_blob(sel, 2) else { return nil }
                let l = Int(sqlite3_column_bytes(sel, 2))
                return l > 0 ? Data(bytes: p, count: l) : nil
            }()
            let richData: Data? = {
                guard let p = sqlite3_column_blob(sel, 3) else { return nil }
                let l = Int(sqlite3_column_bytes(sel, 3))
                return l > 0 ? Data(bytes: p, count: l) : nil
            }()
            let needsUpgrade = !metaData.starts(with: Self.cbV3Prefix)
                || (imgData != nil && !imgData!.starts(with: Self.cbV3Prefix))
                || (richData != nil && !richData!.starts(with: Self.cbV3Prefix))
            if needsUpgrade {
                rows.append((id, metaData, imgData, richData))
            }
        }
        sqlite3_finalize(sel)
        guard !rows.isEmpty else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return }
        var changed = 0
        for row in rows {
            var newMeta: Data? = nil
            if !row.meta.starts(with: Self.cbV3Prefix),
               let plain = decryptPayload(row.meta, entryID: row.id, column: "meta_blob"),
               (try? JSONDecoder().decode(ClipboardEntry.self, from: plain)) != nil,
               let sealed = encryptPayload(plain, entryID: row.id, column: "meta_blob") {
                newMeta = sealed
            }
            var newImg: Data? = nil
            if let img = row.img, !img.starts(with: Self.cbV3Prefix),
               let plain = decryptPayload(img, entryID: row.id, column: "image_blob"),
               let sealed = encryptPayload(plain, entryID: row.id, column: "image_blob") {
                newImg = sealed
            }
            var newRich: Data? = nil
            if let rich = row.rich, !rich.starts(with: Self.cbV3Prefix),
               let plain = decryptPayload(rich, entryID: row.id, column: "rich_blob"),
               let sealed = encryptPayload(plain, entryID: row.id, column: "rich_blob") {
                newRich = sealed
            }
            guard newMeta != nil || newImg != nil || newRich != nil else { continue }
            var upd: OpaquePointer?
            let updSQL = "UPDATE entries SET meta_blob = COALESCE(?1, meta_blob), image_blob = COALESCE(?2, image_blob), rich_blob = COALESCE(?3, rich_blob) WHERE id = ?4;"
            guard sqlite3_prepare_v2(db, updSQL, -1, &upd, nil) == SQLITE_OK, let upd else { continue }
            if let newMeta {
                _ = newMeta.withUnsafeBytes { sqlite3_bind_blob(upd, 1, $0.baseAddress, Int32($0.count), Self.sqliteTransient) }
            } else {
                sqlite3_bind_null(upd, 1)
            }
            if let newImg {
                _ = newImg.withUnsafeBytes { sqlite3_bind_blob(upd, 2, $0.baseAddress, Int32($0.count), Self.sqliteTransient) }
            } else {
                sqlite3_bind_null(upd, 2)
            }
            if let newRich {
                _ = newRich.withUnsafeBytes { sqlite3_bind_blob(upd, 3, $0.baseAddress, Int32($0.count), Self.sqliteTransient) }
            } else {
                sqlite3_bind_null(upd, 3)
            }
            sqlite3_bind_text(upd, 4, row.id.uuidString, -1, Self.sqliteTransient)
            if sqlite3_step(upd) == SQLITE_DONE { changed += 1 }
            sqlite3_finalize(upd)
        }
        if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
        } else if changed > 0 {
            hardenVaultFilePermissionsLocked()
        }
    }

    private func hardenVaultFilePermissionsLocked() {
        for suffix in ["", "-wal", "-shm"] {
            let u = URL(fileURLWithPath: vaultFileURL.path + suffix)
            if FileManager.default.fileExists(atPath: u.path) {
                Self.enforcePrivatePermissions(on: u, isDirectory: false)
            }
        }
    }

    private func openVaultDBLocked() {
        // 预创建 0o600 常规库文件并拒跟符号链接，避免 sqlite3_open_v2 以默认 umask (0o644) 短暂暴露敏感剪贴板库
        let fd = Darwin.open(vaultFileURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        var st = stat()
        let isReg = (fstat(fd, &st) == 0) && ((st.st_mode & S_IFMT) == S_IFREG)
        if isReg { _ = fchmod(fd, 0o600) }
        Darwin.close(fd)
        guard isReg else { return }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(vaultFileURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return
        }
        self.db = handle
        sqlite3_busy_timeout(handle, 3000)
        sqlite3_exec(handle, "PRAGMA secure_delete = ON;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA auto_vacuum = INCREMENTAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA journal_mode = WAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA synchronous = NORMAL;", nil, nil, nil)
        let createSQL = """
        CREATE TABLE IF NOT EXISTS entries (
            id TEXT PRIMARY KEY,
            pinned INTEGER NOT NULL,
            timestamp REAL NOT NULL,
            meta_blob BLOB NOT NULL,
            image_blob BLOB,
            rich_blob BLOB
        );
        CREATE INDEX IF NOT EXISTS idx_entries_order ON entries (pinned DESC, timestamp DESC);
        """
        sqlite3_exec(handle, createSQL, nil, nil, nil)
        // 无损迁移旧版保险库表结构：补齐 rich_blob 列（若已存在则忽略错误）
        sqlite3_exec(handle, "ALTER TABLE entries ADD COLUMN rich_blob BLOB;", nil, nil, nil)
        hardenVaultFilePermissionsLocked()
    }

    /// 事务化迁移旧版明文 JSON 与散落图片目录：仅在 DB 可用、解析成功且整批事务 COMMIT 成功后才清理旧明文
    private func migrateLegacyPlaintextIfNeededLocked() {
        guard let db, vaultKey != nil else { return }
        let fm = FileManager.default
        let legacyJSONExists = fm.fileExists(atPath: legacyStoreURL.path)
        let legacyImgDirExists = fm.fileExists(atPath: legacyImagesDirectoryURL.path)
        guard legacyJSONExists || legacyImgDirExists else { return }

        if legacyJSONExists {
            guard let data = Self.readRegularFileNoFollow(at: legacyStoreURL, maxBytes: 64 * 1024 * 1024),
                  let decoded = try? JSONDecoder().decode([ClipboardEntry].self, from: data) else {
                return
            }
            let baseImgDir = legacyImagesDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
            let baseImgPrefix = baseImgDir.path.hasSuffix("/") ? baseImgDir.path : (baseImgDir.path + "/")
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return }
            var allSucceeded = true
            for old in decoded {
                var imgData: Data? = nil
                if old.kind == .image, let imgName = old.imageFileName, Self.isSafeLegacyImageFileName(imgName) {
                    let candidate = baseImgDir.appendingPathComponent(imgName).standardizedFileURL
                    let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
                    if candidate.path.hasPrefix(baseImgPrefix) && resolved.path.hasPrefix(baseImgPrefix) {
                        imgData = Self.readRegularFileNoFollow(at: candidate, maxBytes: Self.hardMaxImageBlobBytes)
                    }
                }
                let clean = ClipboardEntry(
                    id: old.id,
                    kind: old.kind,
                    text: old.text,
                    filePaths: old.filePaths,
                    imageFileName: nil,
                    imageWidth: old.imageWidth,
                    imageHeight: old.imageHeight,
                    byteSize: old.byteSize,
                    sourceAppName: old.sourceAppName,
                    sourceAppBundleID: old.sourceAppBundleID,
                    firstCopiedAt: old.firstCopiedAt,
                    timestamp: old.timestamp,
                    copyCount: old.copyCount,
                    pinned: old.pinned,
                    hasRichText: old.hasRichText,
                    ocrText: old.ocrText,
                    boardName: old.boardName
                )
                if !upsertRowLocked(entry: clean, imageData: imgData, richPayload: nil) {
                    allSucceeded = false
                    break
                }
            }
            guard allSucceeded, sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                return
            }
            try? fm.removeItem(at: legacyStoreURL)
            if legacyImgDirExists {
                try? fm.removeItem(at: legacyImagesDirectoryURL)
            }
            return
        }

        if legacyImgDirExists {
            try? fm.removeItem(at: legacyImagesDirectoryURL)
        }
    }

    private func loadEntriesFromVaultLocked() {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = "SELECT id, meta_blob FROM entries ORDER BY pinned DESC, timestamp DESC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        let decoder = JSONDecoder()
        var loaded: [ClipboardEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cID = sqlite3_column_text(stmt, 0),
                  let rowID = UUID(uuidString: String(cString: cID)),
                  let ptr = sqlite3_column_blob(stmt, 1) else { continue }
            let len = Int(sqlite3_column_bytes(stmt, 1))
            guard len > 0 else { continue }
            let sealed = Data(bytes: ptr, count: len)
            if let plain = decryptPayload(sealed, entryID: rowID, column: "meta_blob"),
               let entry = try? decoder.decode(ClipboardEntry.self, from: plain),
               entry.id == rowID {
                loaded.append(entry)
            }
        }
        lock.lock()
        entries = loaded
        lock.unlock()
    }

    @discardableResult
    private func upsertRowLocked(entry: ClipboardEntry, imageData: Data?, richPayload: ClipboardRichPayload?) -> Bool {
        guard let db,
              let metaPlain = try? JSONEncoder().encode(entry),
              let metaSealed = encryptPayload(metaPlain, entryID: entry.id, column: "meta_blob") else { return false }
        let imgSealed: Data?
        if let imageData {
            guard let sealed = encryptPayload(imageData, entryID: entry.id, column: "image_blob") else { return false }
            imgSealed = sealed
        } else {
            imgSealed = nil
        }

        let richSealed: Data?
        if let richPayload, !richPayload.isEmpty,
           let richPlain = try? JSONEncoder().encode(richPayload) {
            guard let sealed = encryptPayload(richPlain, entryID: entry.id, column: "rich_blob") else { return false }
            richSealed = sealed
        } else {
            richSealed = nil
        }

        let sql = "INSERT INTO entries (id, pinned, timestamp, meta_blob, image_blob, rich_blob) VALUES (?1, ?2, ?3, ?4, ?5, ?6) ON CONFLICT(id) DO UPDATE SET pinned = excluded.pinned, timestamp = excluded.timestamp, meta_blob = excluded.meta_blob, image_blob = COALESCE(excluded.image_blob, entries.image_blob), rich_blob = COALESCE(excluded.rich_blob, entries.rich_blob);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, entry.id.uuidString, -1, Self.sqliteTransient)
        sqlite3_bind_int(stmt, 2, entry.pinned ? 1 : 0)
        sqlite3_bind_double(stmt, 3, entry.timestamp.timeIntervalSince1970)
        metaSealed.withUnsafeBytes { buf in
            _ = sqlite3_bind_blob(stmt, 4, buf.baseAddress, Int32(buf.count), Self.sqliteTransient)
        }
        if let imgSealed {
            guard imgSealed.count <= Self.hardMaxImageBlobBytes + 4096, imgSealed.count <= Int(Int32.max) else {
                return false
            }
            imgSealed.withUnsafeBytes { buf in
                _ = sqlite3_bind_blob(stmt, 5, buf.baseAddress, Int32(buf.count), Self.sqliteTransient)
            }
        } else {
            sqlite3_bind_null(stmt, 5)
        }
        if let richSealed {
            richSealed.withUnsafeBytes { buf in
                _ = sqlite3_bind_blob(stmt, 6, buf.baseAddress, Int32(buf.count), Self.sqliteTransient)
            }
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_DONE else { return false }
        hardenVaultFilePermissionsLocked()
        refreshCachedDiskBytesLocked()
        return true
    }

    /// 仅原地 UPDATE 已存在的元数据行（绝不 INSERT），彻底根除异步 OCR/置顶竞态复活已删除或回滚幽灵行
    @discardableResult
    private func upsertMetaOnlyLocked(_ entry: ClipboardEntry) -> Bool {
        guard let db,
              let metaPlain = try? JSONEncoder().encode(entry),
              let metaSealed = encryptPayload(metaPlain, entryID: entry.id, column: "meta_blob") else { return false }
        let sql = "UPDATE entries SET pinned = ?1, timestamp = ?2, meta_blob = ?3 WHERE id = ?4;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, entry.pinned ? 1 : 0)
        sqlite3_bind_double(stmt, 2, entry.timestamp.timeIntervalSince1970)
        metaSealed.withUnsafeBytes { buf in
            _ = sqlite3_bind_blob(stmt, 3, buf.baseAddress, Int32(buf.count), Self.sqliteTransient)
        }
        sqlite3_bind_text(stmt, 4, entry.id.uuidString, -1, Self.sqliteTransient)
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_DONE else { return false }
        hardenVaultFilePermissionsLocked()
        refreshCachedDiskBytesLocked()
        return true
    }

    private func deleteRowLocked(id: UUID) {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM entries WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.sqliteTransient)
        _ = sqlite3_step(stmt)
        sqlite3_exec(db, "PRAGMA incremental_vacuum(16);", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        refreshCachedDiskBytesLocked()
    }

    private func deleteRowsLocked(ids: [UUID]) {
        guard !ids.isEmpty, let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM entries WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
        for id in ids {
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.sqliteTransient)
            _ = sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA incremental_vacuum(16);", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA wal_checkpoint(PASSIVE);", nil, nil, nil)
        refreshCachedDiskBytesLocked()
    }

    private func readDecryptedBlobLocked(column: String, id: UUID) -> Data? {
        guard let db else { return nil }
        let sql: String
        switch column {
        case "image_blob":
            sql = "SELECT image_blob FROM entries WHERE id = ?1;"
        case "rich_blob":
            sql = "SELECT rich_blob FROM entries WHERE id = ?1;"
        default:
            return nil
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let ptr = sqlite3_column_blob(stmt, 0) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, 0))
        guard len > 0 else { return nil }
        let sealed = Data(bytes: ptr, count: len)
        return decryptPayload(sealed, entryID: id, column: column)
    }

    private func runIncrementalVacuumLocked() {
        guard let db else { return }
        sqlite3_exec(db, "PRAGMA incremental_vacuum(32);", nil, nil, nil)
        refreshCachedDiskBytesLocked()
    }
}
