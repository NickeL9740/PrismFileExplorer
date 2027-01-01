import Foundation
import Darwin
import Compression

// MARK: - Models

public enum DiskGrowthCategory: String, CaseIterable, Sendable, Codable {
    case all
    case cache
    case devModel
    case logs
    case mediaArchive
    case other

    /// 顶部分类胶囊筛选条可见的 5 个选项（与原版保持一致，不单独展示「其他」胶囊）
    public static let filterPillCases: [DiskGrowthCategory] = [
        .all, .cache, .devModel, .logs, .mediaArchive
    ]

    public var displayTitle: String {
        switch self {
        case .all: return L("全部", "All")
        case .cache: return L("缓存", "Cache")
        case .devModel: return L("开发与模型", "Dev & Models")
        case .logs: return L("日志", "Logs")
        case .mediaArchive: return L("大媒体/压缩包", "Media & Archives")
        case .other: return L("其他", "Other")
        }
    }

    public var shortTag: String {
        switch self {
        case .all: return L("全部", "All")
        case .cache: return L("缓存", "Cache")
        case .devModel: return L("开发/模型", "Dev/Model")
        case .logs: return L("日志", "Logs")
        case .mediaArchive: return L("媒体/包", "Media/Zip")
        case .other: return ""
        }
    }
}

public enum DiskGrowthWindow: Int, CaseIterable, Sendable {
    case hours24 = 1
    case days3 = 3
    case days7 = 7
    case days14 = 14
    case days30 = 30

    public var displayTitle: String {
        switch self {
        case .hours24: return "24h"
        case .days3: return "3d"
        case .days7: return "7d"
        case .days14: return "14d"
        case .days30: return "30d"
        }
    }

    public var seconds: TimeInterval {
        TimeInterval(rawValue) * 86_400.0
    }
}

public enum DiskGrowthBrowseMode: String, CaseIterable, Sendable {
    case lookback
    case diff
    case files
}

public enum DiskGrowthBrowseView: String, CaseIterable, Sendable {
    case hotspots
    case tree
}

public struct DiskGrowthDirEntry: Sendable, Hashable {
    public let path: String
    public let name: String
    public let totalBytes: Int64
    public let recentBytes: Int64
    public let directRecentBytes: Int64
    public let recentFiles: Int
    public let totalFiles: Int
    public let latestActivity: Double
    public let category: DiskGrowthCategory

    public var url: URL { URL(fileURLWithPath: path) }
}

public struct DiskGrowthFileEntry: Sendable, Hashable {
    public let path: String
    public let name: String
    public let parentPath: String
    public let bytes: Int64
    public let activityTime: Double
    public let category: DiskGrowthCategory

    public var url: URL { URL(fileURLWithPath: path) }
}

public struct DiskGrowthDirNode: Sendable {
    public let path: String
    public let name: String
    public let parentPath: String?
    public let totalBytes: Int64
    public let recentBytes: Int64
    public let directTotalBytes: Int64
    public let directRecentBytes: Int64
    public let totalFiles: Int
    public let recentFiles: Int
    public let latestActivity: Double
    public let dirCategory: DiskGrowthCategory
    public let catBytes: [DiskGrowthCategory: Int64]
    public let children: [String]
    public let directBigFiles: [DiskGrowthFileEntry]

    /// 主导分类判定（优先目录自身语义分类，否则取近期增量最大的非 .other 子文件分类）
    public var dominantCategory: DiskGrowthCategory {
        if dirCategory != .other && dirCategory != .all {
            return dirCategory
        }
        var best: DiskGrowthCategory = .other
        var bestBytes: Int64 = 0
        for (cat, bytes) in catBytes where cat != .other && cat != .all {
            if bytes > bestBytes {
                bestBytes = bytes
                best = cat
            }
        }
        return best
    }
}

public struct DiskGrowthBreadcrumb: Sendable, Hashable {
    public let name: String
    public let path: String
}

public struct DiskGrowthBrowseItem: Sendable, Hashable {
    public let path: String
    public let name: String
    public let relPath: String
    public let isDirectory: Bool
    public let category: DiskGrowthCategory
    public let growthBytes: Int64
    public let totalBytes: Int64
    public let prevBytes: Int64?
    public let isNew: Bool
    public let recentFiles: Int
    public let totalFiles: Int
    public let latestActivity: Double
    public let isProtected: Bool

    public var url: URL { URL(fileURLWithPath: path) }
}

public struct DiskGrowthBrowseResult: Sendable {
    public let mode: DiskGrowthBrowseMode
    public let view: DiskGrowthBrowseView
    public let rootPath: String
    public let currentPath: String
    public let breadcrumbs: [DiskGrowthBreadcrumb]
    public let items: [DiskGrowthBrowseItem]
    public let maxGrowthBytes: Int64
    public let scopeTotalBytes: Int64
    public let scopeRecentBytes: Int64
    public let scopeRecentFiles: Int
    public let scopeDeltaBytes: Int64?
    public let baselineMeta: DiskGrowthSnapshotMeta?
}

public struct DiskGrowthDiffEntry: Sendable, Hashable {
    public let path: String
    public let name: String
    public let beforeBytes: Int64
    public let afterBytes: Int64
    public let deltaBytes: Int64
    public let category: DiskGrowthCategory

    public var url: URL { URL(fileURLWithPath: path) }
}

public struct DiskGrowthSnapshotMeta: Sendable, Codable, Hashable {
    public let id: String
    public let rootPath: String
    public let createdAt: Double
    public let totalBytes: Int64
    public let dirCount: Int
    public let fileCount: Int
    public let fileSizeBytes: Int64
}

public struct DiskGrowthVolumeDiagnostics: Sendable {
    public let volumePath: String
    public let totalBytes: Int64
    public let availableBytes: Int64
    public let importantAvailableBytes: Int64
    public let purgeableBytes: Int64
    public let localSnapshotNames: [String]
}

public struct DiskGrowthScanProgress: Sendable {
    public let scannedDirs: Int
    public let scannedFiles: Int
    public let skippedCloudCount: Int
    public let elapsedSeconds: Double
    public let currentDir: String
}

public struct DiskGrowthScanResult: Sendable {
    public let rootPath: String
    public let window: DiskGrowthWindow
    public let minFileBytes: Int64
    public let elapsedSeconds: Double
    public let totalBytes: Int64
    public let recentBytes: Int64
    public let totalDirs: Int
    public let totalFiles: Int
    public let recentFiles: Int
    public let skippedCloudCount: Int
    public let dirNodes: [String: DiskGrowthDirNode]
    public let hotspots: [DiskGrowthDirEntry]
    public let dirTotals: [String: Int64]
    public let largeRecentFiles: [DiskGrowthFileEntry]
    public let wasCancelled: Bool
}

// MARK: - Internal Snapshot Payload & Config

private struct DiskGrowthSnapshotPayload: Codable {
    let id: String
    let rootPath: String
    let createdAt: Double
    let totalBytes: Int64
    let dirCount: Int
    let fileCount: Int
    let dirs: [String: Int64]
}

private struct DiskGrowthConfigPayload: Codable {
    var whitelist: [String]
    var autoSaveSnapshot: Bool

    init(whitelist: [String] = [], autoSaveSnapshot: Bool = false) {
        self.whitelist = whitelist
        self.autoSaveSnapshot = autoSaveSnapshot
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.whitelist = (try? c.decode([String].self, forKey: .whitelist)) ?? []
        self.autoSaveSnapshot = (try? c.decode(Bool.self, forKey: .autoSaveSnapshot)) ?? false
    }
}

// MARK: - DiskGrowthRadarService

/// 磁盘膨胀追踪雷达引擎（纯 Swift POSIX 并行扫描 + 完整目录树内存缓存 + 82% 热点折叠 + 逐层下钻 + iCloud 占位零触发 + zlib 压缩快照对比 + APFS 只读诊断）
public final class DiskGrowthRadarService: @unchecked Sendable {
    public static let shared = DiskGrowthRadarService()

    public static let defaultSnapshotMinDirBytes: Int64 = 10 * 1024 * 1024 // 10 MB
    public static let maxSnapshotsPerRoot: Int = 15
    public static let autoSaveCooldownSeconds: TimeInterval = 1800.0 // 30 minutes
    public static let hotspotFoldDominanceRatio: Double = 0.82
    private static let cachedBigFileFloorBytes: Int64 = 1 * 1024 * 1024 // 1 MB 内存缓存下限（用于 0ms 切换 1/10/50/100 MB 筛选）

    private let storageRoot: URL
    private let snapshotsDir: URL
    private let configURL: URL
    private let ioLock = NSLock()

    private static let maxSnapshotDecompressedBytes: Int = 64 * 1024 * 1024
    private static let maxSnapshotCompressedBytes: Int = 32 * 1024 * 1024

    public final class ScanCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        public init() {}
        public func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
        public var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private static func hardenDirectoryNoFollow(_ url: URL, mode: mode_t = 0o700) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
        }
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return }
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var fst = stat()
        if fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFDIR {
            _ = fchmod(fd, mode)
        }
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
        data.reserveCapacity(min(Int(st.st_size), 1024 * 1024))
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

    private static func decompressZlibBounded(_ compressed: Data, maxOutputBytes: Int = maxSnapshotDecompressedBytes) -> Data? {
        guard !compressed.isEmpty, compressed.count <= maxSnapshotCompressedBytes else { return nil }
        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummy,
            dst_size: 0,
            src_ptr: UnsafePointer(dummy),
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initStatus == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(&stream) }

        let dstBufferSize = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstBufferSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        let ok: Bool = compressed.withUnsafeBytes { rawSrc in
            guard let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return false }
            stream.src_ptr = srcBase
            stream.src_size = rawSrc.count
            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = dstBufferSize
                let flags = stream.src_size == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let status = compression_stream_process(&stream, flags)
                let produced = dstBufferSize - stream.dst_size
                if produced > 0 {
                    if output.count + produced > maxOutputBytes { return false }
                    output.append(dstBuffer, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    return true
                }
                if status == COMPRESSION_STATUS_ERROR {
                    return false
                }
                if produced == 0 && stream.src_size == 0 {
                    return false
                }
            }
        }
        return ok ? output : nil
    }

    private static func canonicalRealpath(_ path: String) -> String? {
        guard let ptr = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(ptr) }
        return String(cString: ptr)
    }

    public init(storageDirectory: URL? = nil) {
        if let storageDirectory {
            self.storageRoot = storageDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.storageRoot = appSupport
                .appendingPathComponent("Prism", isDirectory: true)
                .appendingPathComponent("DiskGrowthRadar", isDirectory: true)
        }
        self.snapshotsDir = storageRoot.appendingPathComponent("snapshots", isDirectory: true)
        self.configURL = storageRoot.appendingPathComponent("config.json")
        Self.hardenDirectoryNoFollow(storageRoot, mode: 0o700)
        Self.hardenDirectoryNoFollow(snapshotsDir, mode: 0o700)
    }

    // MARK: - Category Classification

    private static let mediaArchiveExtensions: Set<String> = [
        "mp4", "mov", "mkv", "avi", "wmv", "flv", "webm", "m4v", "ts", "m2ts",
        "wav", "flac", "aiff", "psd", "psb", "blend", "pmx", "vmd", "exr",
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "iso", "vmdk", "qcow2",
        "raw", "cr2", "nef", "arw", "dng", "img"
    ]

    private static let devModelExtensions: Set<String> = [
        "safetensors", "gguf", "ggml", "ckpt", "pt", "pth", "onnx", "mlx",
        "mlmodel", "mlpackage", "xcarchive", "ipa", "dmg", "pkg", "whl",
        "o", "a", "dylib", "swiftmodule", "dsym"
    ]

    /// 可扩展的自定义缓存路径片段表（避免在分类逻辑中硬编码特定工具或个人工作流目录）
    public static let extraCachePathFragments: [String] = []

    public static func classify(path: String, isDirectory: Bool) -> DiskGrowthCategory {
        let lower = path.lowercased()
        let name = (lower as NSString).lastPathComponent
        let ext = isDirectory ? "" : (lower as NSString).pathExtension

        if lower.contains("/library/caches")
            || lower.contains("/.cache")
            || lower.contains("/caches/") || lower.hasSuffix("/caches")
            || lower.contains("/cache/") || lower.hasSuffix("/cache")
            || lower.contains("cachestorage")
            || lower.contains("code cache")
            || lower.contains("gpucache")
            || lower.contains("shader_cache")
            || lower.contains("/.trash")
            || lower.contains("/tmp/") || lower.contains("/temp/")
            || lower.contains("cacheddata")
            || lower.contains("prismeverythingindex")
            || lower.contains("thumbnailcache")
            || Self.extraCachePathFragments.contains(where: { lower.contains($0) })
        {
            return .cache
        }

        if lower.contains("/library/logs")
            || lower.contains("/var/log")
            || lower.contains("/logs/") || lower.hasSuffix("/logs")
            || lower.contains("crashreporter")
            || lower.contains("diagnosticreports")
            || ext == "log" || name.hasSuffix(".log.gz")
        {
            return .logs
        }

        if devModelExtensions.contains(ext)
            || lower.contains("deriveddata")
            || lower.contains("/xcode/")
            || lower.contains("coresimulator")
            || lower.contains("/node_modules/") || name == "node_modules"
            || lower.contains("/.venv") || lower.contains("/venv/") || name == ".venv" || name == "venv"
            || lower.contains("/target/debug") || lower.contains("/target/release")
            || lower.contains("/.cargo") || lower.contains("/.gradle") || lower.contains("/.m2/")
            || lower.contains("/docker") || lower.contains("/orbstack")
            || lower.contains("huggingface") || lower.contains("/.ollama")
            || lower.contains("lm-studio") || lower.contains("/.lmstudio")
            || lower.contains("comfyui") || lower.contains("/models/")
            || lower.contains("/.pyenv") || lower.contains("/homebrew")
            || lower.contains("/pods/") || lower.contains("/.npm")
            || lower.contains("/.pnpm") || lower.contains("/.yarn")
            || lower.contains("/playwright") || lower.contains("_clip")
            || lower.contains("/.build/") || name == ".build"
            || lower.contains("libtorch") || lower.contains("/site-packages/")
            || lower.contains(".xcarchive")
        {
            return .devModel
        }

        if !isDirectory && mediaArchiveExtensions.contains(ext) {
            return .mediaArchive
        }
        if isDirectory && (lower.contains("/movies") || lower.contains("/screen recordings")) {
            return .mediaArchive
        }

        // 兜底：/var/folders 临时目录归入缓存（放在 devModel / mediaArchive 之后，避免误伤临时目录下的模型/媒体文件）
        if lower.contains("/var/folders/") {
            return .cache
        }

        return .other
    }

    // MARK: - Protected Path Guard

    private struct ProtectedPathTables: Sendable {
        let exact: Set<String>
        let prefixes: [String]
    }

    private static let protectedPathTables: ProtectedPathTables = {
        let homeStd = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        let homeReal = canonicalRealpath(homeStd) ?? homeStd
        var homes = [homeStd]
        if homeReal != homeStd { homes.append(homeReal) }

        var exactProtected: Set<String> = [
            "/", "/System", "/Library", "/Applications", "/Users", "/Volumes",
            "/bin", "/sbin", "/usr", "/private", "/var", "/etc", "/opt", "/cores",
            "/private/etc", "/var/db", "/private/var/db", "/Library/Keychains"
        ]
        var systemPrefixes: [String] = [
            "/System/", "/bin/", "/sbin/", "/usr/",
            "/etc/", "/private/etc/", "/var/db/", "/private/var/db/",
            "/Library/Keychains/"
        ]
        for h in homes {
            exactProtected.formUnion([
                h,
                h + "/Desktop",
                h + "/Documents",
                h + "/Downloads",
                h + "/Library",
                h + "/Pictures",
                h + "/Movies",
                h + "/Music",
                h + "/Applications",
                h + "/Public",
                h + "/Library/Application Support",
                h + "/Library/Caches",
                h + "/Library/Preferences",
                h + "/Library/Containers",
                h + "/Library/Keychains",
                h + "/Library/Mail",
                h + "/Library/Messages",
                h + "/Library/Safari",
                h + "/.ssh",
                h + "/.gnupg",
                h + "/.aws"
            ])
            systemPrefixes.append(contentsOf: [
                h + "/.ssh/",
                h + "/.gnupg/",
                h + "/.aws/",
                h + "/Library/Keychains/",
                h + "/Library/Mail/",
                h + "/Library/Messages/",
                h + "/Library/Safari/"
            ])
        }
        return ProtectedPathTables(exact: exactProtected, prefixes: systemPrefixes)
    }()

    public static func isProtectedPath(_ rawPath: String) -> Bool {
        let std = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let real = canonicalRealpath(rawPath)
        let tables = protectedPathTables
        var candidates = [std]
        if let real, real != std { candidates.append(real) }
        for c in candidates {
            if tables.exact.contains(c) { return true }
            if tables.prefixes.contains(where: { c.hasPrefix($0) }) { return true }
        }
        return false
    }

    // MARK: - Whitelist & Config Persistence (supports both paths and bare folder/file names)

    public static func normalizeWhitelistEntry(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains("/") || trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        return trimmed
    }

    public static func isPathWhitelisted(_ path: String, name: String, rules: [String]) -> Bool {
        guard !rules.isEmpty else { return false }
        for rawRule in rules {
            let rule = normalizeWhitelistEntry(rawRule)
            guard !rule.isEmpty else { continue }
            if rule.contains("/") {
                if path == rule || path.hasPrefix(rule == "/" ? "/" : rule + "/") {
                    return true
                }
            } else {
                if name == rule {
                    return true
                }
                // 也检查祖先路径组件中是否包含同名目录（例如 browse 实时过滤子目录时）
                if path.split(separator: "/").contains(Substring(rule)) {
                    return true
                }
            }
        }
        return false
    }

    public func loadWhitelist() -> [String] {
        ioLock.lock()
        defer { ioLock.unlock() }
        return readConfigLocked().whitelist
    }

    @discardableResult
    public func addToWhitelist(_ rawEntry: String) -> [String] {
        let normalized = Self.normalizeWhitelistEntry(rawEntry)
        guard !normalized.isEmpty else { return loadWhitelist() }
        ioLock.lock()
        defer { ioLock.unlock() }
        var cfg = readConfigLocked()
        if !cfg.whitelist.contains(normalized) {
            cfg.whitelist.append(normalized)
            cfg.whitelist.sort()
            saveConfigLocked(cfg)
        }
        return cfg.whitelist
    }

    @discardableResult
    public func removeFromWhitelist(_ rawEntry: String) -> [String] {
        let normalized = Self.normalizeWhitelistEntry(rawEntry)
        ioLock.lock()
        defer { ioLock.unlock() }
        var cfg = readConfigLocked()
        cfg.whitelist.removeAll { $0 == normalized || $0 == rawEntry }
        saveConfigLocked(cfg)
        return cfg.whitelist
    }

    public func clearWhitelist() {
        ioLock.lock()
        defer { ioLock.unlock() }
        var cfg = readConfigLocked()
        cfg.whitelist = []
        saveConfigLocked(cfg)
    }

    public func isAutoSaveSnapshotEnabled() -> Bool {
        ioLock.lock()
        defer { ioLock.unlock() }
        return readConfigLocked().autoSaveSnapshot
    }

    public func setAutoSaveSnapshotEnabled(_ enabled: Bool) {
        ioLock.lock()
        defer { ioLock.unlock() }
        var cfg = readConfigLocked()
        cfg.autoSaveSnapshot = enabled
        saveConfigLocked(cfg)
    }

    private func readConfigLocked() -> DiskGrowthConfigPayload {
        guard let data = Self.readRegularFileNoFollow(at: configURL, maxBytes: 4 * 1024 * 1024),
              let payload = try? JSONDecoder().decode(DiskGrowthConfigPayload.self, from: data) else {
            return DiskGrowthConfigPayload()
        }
        return payload
    }

    private func saveConfigLocked(_ cfg: DiskGrowthConfigPayload) {
        Self.hardenDirectoryNoFollow(storageRoot, mode: 0o700)
        if let data = try? JSONEncoder().encode(cfg) {
            try? PrismAtomicFileWriter.write0600(data, to: configURL)
        }
    }

    // MARK: - Parallel POSIX Disk Growth Scanner

    private struct DirNodeAcc {
        let path: String
        let parentPath: String?
        var directBytes: Int64 = 0
        var directRecentBytes: Int64 = 0
        var directFiles: Int = 0
        var directRecentFiles: Int = 0
        var latestActivity: Double = 0
        var totalBytes: Int64 = 0
        var recentBytes: Int64 = 0
        var totalFiles: Int = 0
        var recentFiles: Int = 0
        var catBytes: [DiskGrowthCategory: Int64] = [:]
        var children: [String] = []
        var directBigFiles: [DiskGrowthFileEntry] = []
    }

    private struct SubtreeScanOutput: Sendable {
        var dirAccs: [String: DirNodeAcc] = [:]
        var largeFiles: [DiskGrowthFileEntry] = []
        var totalDirs: Int = 0
        var totalFiles: Int = 0
        var skippedCloud: Int = 0
    }

    private func buildScanResultFromCachedFiles(
        _ cachedFiles: [DiskAnalysisCachedFile],
        rootPath: String,
        window: DiskGrowthWindow,
        minFileBytes: Int64,
        cutoff: Double,
        fileCaptureFloor: Int64,
        activeWhitelist: [String],
        start: CFAbsoluteTime,
        checkCancelled: @Sendable () -> Bool,
        onProgress: (@Sendable (DiskGrowthScanProgress) -> Void)?
    ) -> DiskGrowthScanResult {
        let rootPrefix = rootPath == "/" ? "/" : (rootPath + "/")
        func isWhitelisted(_ path: String, name: String) -> Bool {
            let relPath: String
            if path.hasPrefix(rootPrefix) {
                relPath = String(path.dropFirst(rootPrefix.count))
            } else if path == rootPath {
                relPath = ""
            } else {
                relPath = name
            }
            let relSegments = relPath.split(separator: "/")
            for rule in activeWhitelist {
                if rule.contains("/") {
                    if path == rule || path.hasPrefix(rule == "/" ? "/" : rule + "/") { return true }
                } else if name == rule || relSegments.contains(Substring(rule)) {
                    return true
                }
            }
            return false
        }

        var allDirs: [String: DirNodeAcc] = [rootPath: DirNodeAcc(path: rootPath, parentPath: nil)]
        var childSets: [String: Set<String>] = [rootPath: []]
        var allLargeFiles: [DiskGrowthFileEntry] = []
        var totalFilesCount = 0
        var totalSkippedCloud = 0

        func ensureDirChain(_ dirPath: String) {
            if allDirs[dirPath] != nil { return }
            var chain: [String] = []
            var cursor = dirPath
            while allDirs[cursor] == nil {
                chain.append(cursor)
                if cursor == rootPath || cursor == "/" || cursor.isEmpty { break }
                let parent = (cursor as NSString).deletingLastPathComponent
                if parent == cursor { break }
                cursor = parent
            }
            for p in chain.reversed() {
                let parent: String? = (p == rootPath) ? nil : (p as NSString).deletingLastPathComponent
                allDirs[p] = DirNodeAcc(path: p, parentPath: parent)
                childSets[p] = []
                if let parent, allDirs[parent] != nil {
                    if childSets[parent, default: []].insert(p).inserted {
                        allDirs[parent]?.children.append(p)
                    }
                }
            }
        }

        for f in cachedFiles {
            if checkCancelled() { break }
            if f.isSymlink { continue }
            if f.isDataless {
                totalSkippedCloud += 1
                continue
            }
            if isWhitelisted(f.path, name: f.name) { continue }
            let parentPath = f.parentPath.isEmpty ? rootPath : f.parentPath
            if parentPath != rootPath && isWhitelisted(parentPath, name: (parentPath as NSString).lastPathComponent) { continue }
            ensureDirChain(parentPath)

            let bytes = f.allocBytes > 0 ? f.allocBytes : max(0, f.logicalBytes)
            let activity = Double(f.mtime)
            totalFilesCount += 1

            var acc = allDirs[parentPath] ?? DirNodeAcc(path: parentPath, parentPath: nil)
            acc.directBytes += bytes
            acc.directFiles += 1
            if activity > acc.latestActivity { acc.latestActivity = activity }
            if activity >= cutoff {
                let fCat = Self.classify(path: f.path, isDirectory: false)
                acc.directRecentBytes += bytes
                acc.directRecentFiles += 1
                if fCat != .other {
                    acc.catBytes[fCat, default: 0] += bytes
                }
                if bytes >= fileCaptureFloor {
                    let fe = DiskGrowthFileEntry(
                        path: f.path,
                        name: f.name,
                        parentPath: parentPath,
                        bytes: bytes,
                        activityTime: activity,
                        category: fCat
                    )
                    allLargeFiles.append(fe)
                    acc.directBigFiles.append(fe)
                }
            }
            allDirs[parentPath] = acc
        }

        let sortedPathsByDepth = allDirs.keys.sorted { a, b in
            let da = a.split(separator: "/").count
            let db = b.split(separator: "/").count
            if da != db { return da > db }
            return a.count > b.count
        }
        for p in sortedPathsByDepth {
            guard var node = allDirs[p] else { continue }
            node.totalBytes += node.directBytes
            node.recentBytes += node.directRecentBytes
            node.totalFiles += node.directFiles
            node.recentFiles += node.directRecentFiles
            if node.directBigFiles.count > 120 {
                node.directBigFiles.sort { $0.bytes > $1.bytes }
                node.directBigFiles = Array(node.directBigFiles.prefix(120))
            }
            allDirs[p] = node
            if let parent = node.parentPath, var parentNode = allDirs[parent] {
                parentNode.totalBytes += node.totalBytes
                parentNode.recentBytes += node.recentBytes
                parentNode.totalFiles += node.totalFiles
                parentNode.recentFiles += node.recentFiles
                if node.latestActivity > parentNode.latestActivity {
                    parentNode.latestActivity = node.latestActivity
                }
                for (cat, b) in node.catBytes where b > 0 {
                    parentNode.catBytes[cat, default: 0] += b
                }
                allDirs[parent] = parentNode
            }
        }

        var frozenNodes: [String: DiskGrowthDirNode] = [:]
        frozenNodes.reserveCapacity(allDirs.count)
        var dirTotals: [String: Int64] = [:]
        dirTotals.reserveCapacity(allDirs.count)
        for (p, acc) in allDirs {
            let name = (p as NSString).lastPathComponent
            let dirCat = Self.classify(path: p, isDirectory: true)
            frozenNodes[p] = DiskGrowthDirNode(
                path: p,
                name: name.isEmpty ? p : name,
                parentPath: acc.parentPath,
                totalBytes: acc.totalBytes,
                recentBytes: acc.recentBytes,
                directTotalBytes: acc.directBytes,
                directRecentBytes: acc.directRecentBytes,
                totalFiles: acc.totalFiles,
                recentFiles: acc.recentFiles,
                latestActivity: acc.latestActivity,
                dirCategory: dirCat,
                catBytes: acc.catBytes,
                children: acc.children,
                directBigFiles: acc.directBigFiles
            )
            dirTotals[p] = acc.totalBytes
        }

        var hotspots: [DiskGrowthDirEntry] = []
        for (p, node) in frozenNodes where p != rootPath {
            guard node.recentBytes >= minFileBytes else { continue }
            let maxChildRecent = node.children.compactMap { frozenNodes[$0]?.recentBytes }.max() ?? 0
            if Double(maxChildRecent) > Double(node.recentBytes) * Self.hotspotFoldDominanceRatio {
                continue
            }
            hotspots.append(DiskGrowthDirEntry(
                path: p,
                name: node.name,
                totalBytes: node.totalBytes,
                recentBytes: node.recentBytes,
                directRecentBytes: node.directRecentBytes,
                recentFiles: node.recentFiles,
                totalFiles: node.totalFiles,
                latestActivity: node.latestActivity,
                category: node.dominantCategory
            ))
        }
        hotspots.sort {
            if $0.recentBytes != $1.recentBytes { return $0.recentBytes > $1.recentBytes }
            return $0.totalBytes > $1.totalBytes
        }
        if hotspots.count > 300 { hotspots = Array(hotspots.prefix(300)) }

        allLargeFiles.sort {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.activityTime > $1.activityTime
        }
        if allLargeFiles.count > 300 { allLargeFiles = Array(allLargeFiles.prefix(300)) }

        let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - start)
        let rootFinal = frozenNodes[rootPath]
        onProgress?(DiskGrowthScanProgress(
            scannedDirs: allDirs.count,
            scannedFiles: totalFilesCount,
            skippedCloudCount: totalSkippedCloud,
            elapsedSeconds: elapsed,
            currentDir: rootPath
        ))
        return DiskGrowthScanResult(
            rootPath: rootPath,
            window: window,
            minFileBytes: minFileBytes,
            elapsedSeconds: elapsed,
            totalBytes: rootFinal?.totalBytes ?? 0,
            recentBytes: rootFinal?.recentBytes ?? 0,
            totalDirs: allDirs.count,
            totalFiles: totalFilesCount,
            recentFiles: rootFinal?.recentFiles ?? 0,
            skippedCloudCount: totalSkippedCloud,
            dirNodes: frozenNodes,
            hotspots: hotspots,
            dirTotals: dirTotals,
            largeRecentFiles: allLargeFiles,
            wasCancelled: checkCancelled() || Task.isCancelled
        )
    }

    /// 扫描指定根目录，保留完整内存目录树以支撑 0ms 热点折叠/逐层下钻/阈值切换；零触发 iCloud 占位下载
    public func scan(
        rootURL: URL,
        window: DiskGrowthWindow = .days7,
        minFileBytes: Int64 = 10 * 1024 * 1024,
        whitelist: [String]? = nil,
        bypassCache: Bool = false,
        isCancelled: (@Sendable () -> Bool)? = nil,
        onProgress: (@Sendable (DiskGrowthScanProgress) -> Void)? = nil
    ) -> DiskGrowthScanResult {
        let start = CFAbsoluteTimeGetCurrent()
        let cancelFlag = ScanCancelFlag()
        if Task.isCancelled || isCancelled?() == true {
            cancelFlag.cancel()
        }
        let checkCancelled: @Sendable () -> Bool = {
            if cancelFlag.isCancelled { return true }
            if isCancelled?() == true {
                cancelFlag.cancel()
                return true
            }
            return false
        }
        let stdRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = stdRoot.path
        let now = Date().timeIntervalSince1970
        let cutoff = now - window.seconds
        let activeWhitelist = (whitelist ?? loadWhitelist()).map { Self.normalizeWhitelistEntry($0) }.filter { !$0.isEmpty }
        // 内存中始终缓存 >= min(minFileBytes, 1 MB) 的大文件，保证切换 1/10/50/100 MB 筛选时 0ms 生效
        let fileCaptureFloor = min(minFileBytes, Self.cachedBigFileFloorBytes)

        // 优先尝试复用 DiskAnalysisScanCache 扁平清单（0ms 聚合重型目录与近期增长，避免重复遍历磁盘）
        if !bypassCache && !checkCancelled(),
           let cached = DiskAnalysisScanCache.shared.flatFiles(under: rootPath) {
            return buildScanResultFromCachedFiles(
                cached.files,
                rootPath: rootPath,
                window: window,
                minFileBytes: minFileBytes,
                cutoff: cutoff,
                fileCaptureFloor: fileCaptureFloor,
                activeWhitelist: activeWhitelist,
                start: start,
                checkCancelled: checkCancelled,
                onProgress: onProgress
            )
        }

        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0 else {
            return DiskGrowthScanResult(
                rootPath: rootPath, window: window, minFileBytes: minFileBytes,
                elapsedSeconds: 0, totalBytes: 0, recentBytes: 0,
                totalDirs: 0, totalFiles: 0, recentFiles: 0, skippedCloudCount: 0,
                dirNodes: [:], hotspots: [], dirTotals: [:], largeRecentFiles: [], wasCancelled: false
            )
        }
        let rootDev = rootStat.st_dev

        func isWhitelisted(_ path: String, name: String) -> Bool {
            for rule in activeWhitelist {
                if rule.contains("/") {
                    if path == rule || path.hasPrefix(rule == "/" ? "/" : rule + "/") { return true }
                } else if name == rule {
                    return true
                }
            }
            return false
        }

        // 先读取顶层目录，将一级子目录拆分给并发队列并行扫描
        var rootAcc = DirNodeAcc(path: rootPath, parentPath: nil)
        struct HardLinkInodeKey: Hashable {
            let dev: dev_t
            let ino: ino_t
        }
        let hardLinkLock = NSLock()
        var seenHardLinkInodes = Set<HardLinkInodeKey>()

        var topLevelSubdirs: [String] = []
        var topLevelLargeFiles: [DiskGrowthFileEntry] = []
        var topSkippedCloud = 0
        var topFiles = 0

        if let dirPtr = opendir(rootPath) {
            defer { closedir(dirPtr) }
            while let entryPtr = readdir(dirPtr) {
                if checkCancelled() { break }
                let name = withUnsafePointer(to: entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                let childPath = rootPath == "/" ? "/\(name)" : "\(rootPath)/\(name)"
                if isWhitelisted(childPath, name: name) { continue }

                var st = stat()
                guard lstat(childPath, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK { continue }
                if st.st_dev != rootDev { continue }
                if (st.st_flags & UInt32(SF_DATALESS)) != 0 {
                    topSkippedCloud += 1
                    continue
                }

                if mode == S_IFDIR {
                    topLevelSubdirs.append(childPath)
                    rootAcc.children.append(childPath)
                } else if mode == S_IFREG {
                    if st.st_nlink > 1 {
                        hardLinkLock.lock()
                        let isNewInode = seenHardLinkInodes.insert(HardLinkInodeKey(dev: st.st_dev, ino: st.st_ino)).inserted
                        hardLinkLock.unlock()
                        if !isNewInode { continue }
                    }
                    let bytes = Self.allocatedBytes(from: st)
                    let activity = Self.activityTimestamp(from: st)
                    topFiles += 1
                    rootAcc.directBytes += bytes
                    rootAcc.directFiles += 1
                    if activity > rootAcc.latestActivity { rootAcc.latestActivity = activity }
                    if activity >= cutoff {
                        let fCat = Self.classify(path: childPath, isDirectory: false)
                        rootAcc.directRecentBytes += bytes
                        rootAcc.directRecentFiles += 1
                        if fCat != .other {
                            rootAcc.catBytes[fCat, default: 0] += bytes
                        }
                        if bytes >= fileCaptureFloor {
                            let fe = DiskGrowthFileEntry(
                                path: childPath,
                                name: name,
                                parentPath: rootPath,
                                bytes: bytes,
                                activityTime: activity,
                                category: fCat
                            )
                            topLevelLargeFiles.append(fe)
                            rootAcc.directBigFiles.append(fe)
                        }
                    }
                }
            }
        }

        let counterLock = NSLock()
        var progressDirs = 1
        var progressFiles = topFiles
        var progressCloud = topSkippedCloud
        var lastProgressEmit = start

        let workerCount = min(max(1, topLevelSubdirs.count), min(6, max(2, ProcessInfo.processInfo.activeProcessorCount)))
        var buckets: [[String]] = Array(repeating: [], count: workerCount)
        for (idx, sub) in topLevelSubdirs.enumerated() {
            buckets[idx % workerCount].append(sub)
        }
        var outputs: [SubtreeScanOutput] = Array(repeating: SubtreeScanOutput(), count: workerCount)
        let outLock = NSLock()

        if !topLevelSubdirs.isEmpty && !checkCancelled() {
            DispatchQueue.concurrentPerform(iterations: workerCount) { workerIdx in
                var local = SubtreeScanOutput()
                var stack: [(path: String, parent: String)] = buckets[workerIdx].map { ($0, rootPath) }
                var localDirsSinceSync = 0
                var localFilesSinceSync = 0
                var localCloudSinceSync = 0

                while let current = stack.popLast() {
                    if checkCancelled() { break }
                    var acc = DirNodeAcc(path: current.path, parentPath: current.parent)
                    local.totalDirs += 1
                    localDirsSinceSync += 1

                    if let dp = opendir(current.path) {
                        while let ep = readdir(dp) {
                            if checkCancelled() { break }
                            let name = withUnsafePointer(to: ep.pointee.d_name) {
                                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) {
                                    String(cString: $0)
                                }
                            }
                            if name == "." || name == ".." { continue }
                            let childPath = current.path == "/" ? "/\(name)" : "\(current.path)/\(name)"
                            if isWhitelisted(childPath, name: name) { continue }

                            var st = stat()
                            guard lstat(childPath, &st) == 0 else { continue }
                            let mode = st.st_mode & S_IFMT
                            if mode == S_IFLNK { continue }
                            if st.st_dev != rootDev { continue }
                            if (st.st_flags & UInt32(SF_DATALESS)) != 0 {
                                local.skippedCloud += 1
                                localCloudSinceSync += 1
                                continue
                            }

                            if mode == S_IFDIR {
                                stack.append((childPath, current.path))
                                acc.children.append(childPath)
                            } else if mode == S_IFREG {
                                if st.st_nlink > 1 {
                                    hardLinkLock.lock()
                                    let isNewInode = seenHardLinkInodes.insert(HardLinkInodeKey(dev: st.st_dev, ino: st.st_ino)).inserted
                                    hardLinkLock.unlock()
                                    if !isNewInode { continue }
                                }
                                let bytes = Self.allocatedBytes(from: st)
                                let activity = Self.activityTimestamp(from: st)
                                local.totalFiles += 1
                                localFilesSinceSync += 1
                                acc.directBytes += bytes
                                acc.directFiles += 1
                                if activity > acc.latestActivity { acc.latestActivity = activity }
                                if activity >= cutoff {
                                    let fCat = Self.classify(path: childPath, isDirectory: false)
                                    acc.directRecentBytes += bytes
                                    acc.directRecentFiles += 1
                                    if fCat != .other {
                                        acc.catBytes[fCat, default: 0] += bytes
                                    }
                                    if bytes >= fileCaptureFloor {
                                        let fe = DiskGrowthFileEntry(
                                            path: childPath,
                                            name: name,
                                            parentPath: current.path,
                                            bytes: bytes,
                                            activityTime: activity,
                                            category: fCat
                                        )
                                        local.largeFiles.append(fe)
                                        acc.directBigFiles.append(fe)
                                        // 防止大盘扫描时内存膨胀，每个 worker 仅保留前 500 个最大近期文件
                                        if local.largeFiles.count > 1000 {
                                            local.largeFiles.sort { $0.bytes > $1.bytes }
                                            local.largeFiles.removeLast(500)
                                        }
                                    }
                                }
                            }
                        }
                        closedir(dp)
                    }

                    if acc.directBigFiles.count > 120 {
                        acc.directBigFiles.sort { $0.bytes > $1.bytes }
                        acc.directBigFiles = Array(acc.directBigFiles.prefix(120))
                    }
                    local.dirAccs[current.path] = acc

                    if localDirsSinceSync >= 180 {
                        counterLock.lock()
                        progressDirs += localDirsSinceSync
                        progressFiles += localFilesSinceSync
                        progressCloud += localCloudSinceSync
                        localDirsSinceSync = 0
                        localFilesSinceSync = 0
                        localCloudSinceSync = 0
                        let nowT = CFAbsoluteTimeGetCurrent()
                        var emitPayload: DiskGrowthScanProgress?
                        if nowT - lastProgressEmit >= 0.14 {
                            lastProgressEmit = nowT
                            emitPayload = DiskGrowthScanProgress(
                                scannedDirs: progressDirs,
                                scannedFiles: progressFiles,
                                skippedCloudCount: progressCloud,
                                elapsedSeconds: nowT - start,
                                currentDir: current.path
                            )
                        }
                        counterLock.unlock()
                        if let emitPayload { onProgress?(emitPayload) }
                    }
                }

                outLock.lock()
                outputs[workerIdx] = local
                outLock.unlock()
            }
        }

        // 合并所有目录累加器并自底向上汇总
        var allDirs: [String: DirNodeAcc] = [rootPath: rootAcc]
        var allLargeFiles = topLevelLargeFiles
        var totalDirsCount = 1
        var totalFilesCount = topFiles
        var totalSkippedCloud = topSkippedCloud

        for out in outputs {
            totalDirsCount += out.totalDirs
            totalFilesCount += out.totalFiles
            totalSkippedCloud += out.skippedCloud
            allLargeFiles.append(contentsOf: out.largeFiles)
            for (k, v) in out.dirAccs {
                allDirs[k] = v
            }
        }

        // 按路径深度降序（最深子目录优先）向上汇总 totalBytes / recentBytes / files / catBytes
        let sortedPathsByDepth = allDirs.keys.sorted { a, b in
            let da = a.split(separator: "/").count
            let db = b.split(separator: "/").count
            if da != db { return da > db }
            return a.count > b.count
        }

        for p in sortedPathsByDepth {
            guard var node = allDirs[p] else { continue }
            node.totalBytes += node.directBytes
            node.recentBytes += node.directRecentBytes
            node.totalFiles += node.directFiles
            node.recentFiles += node.directRecentFiles
            allDirs[p] = node

            if let parent = node.parentPath, var parentNode = allDirs[parent] {
                parentNode.totalBytes += node.totalBytes
                parentNode.recentBytes += node.recentBytes
                parentNode.totalFiles += node.totalFiles
                parentNode.recentFiles += node.recentFiles
                if node.latestActivity > parentNode.latestActivity {
                    parentNode.latestActivity = node.latestActivity
                }
                for (cat, bytes) in node.catBytes where bytes > 0 {
                    parentNode.catBytes[cat, default: 0] += bytes
                }
                allDirs[parent] = parentNode
            }
        }

        // 冻结完整目录树节点
        var frozenNodes: [String: DiskGrowthDirNode] = [:]
        frozenNodes.reserveCapacity(allDirs.count)
        var dirTotals: [String: Int64] = [:]
        dirTotals.reserveCapacity(allDirs.count)

        for (p, acc) in allDirs {
            let name = (p as NSString).lastPathComponent
            let dirCat = Self.classify(path: p, isDirectory: true)
            let node = DiskGrowthDirNode(
                path: p,
                name: name.isEmpty ? p : name,
                parentPath: acc.parentPath,
                totalBytes: acc.totalBytes,
                recentBytes: acc.recentBytes,
                directTotalBytes: acc.directBytes,
                directRecentBytes: acc.directRecentBytes,
                totalFiles: acc.totalFiles,
                recentFiles: acc.recentFiles,
                latestActivity: acc.latestActivity,
                dirCategory: dirCat,
                catBytes: acc.catBytes,
                children: acc.children,
                directBigFiles: acc.directBigFiles
            )
            frozenNodes[p] = node
            dirTotals[p] = acc.totalBytes
        }

        let rootFinal = frozenNodes[rootPath]

        // 兼容旧接口：预计算默认热点列表（应用 82% 子目录折叠）
        var hotspots: [DiskGrowthDirEntry] = []
        for (p, node) in frozenNodes where p != rootPath {
            guard node.recentBytes >= minFileBytes else { continue }
            let maxChildRecent = node.children.compactMap { frozenNodes[$0]?.recentBytes }.max() ?? 0
            if Double(maxChildRecent) > Double(node.recentBytes) * Self.hotspotFoldDominanceRatio {
                continue
            }
            hotspots.append(DiskGrowthDirEntry(
                path: p,
                name: node.name,
                totalBytes: node.totalBytes,
                recentBytes: node.recentBytes,
                directRecentBytes: node.directRecentBytes,
                recentFiles: node.recentFiles,
                totalFiles: node.totalFiles,
                latestActivity: node.latestActivity,
                category: node.dominantCategory
            ))
        }
        hotspots.sort {
            if $0.recentBytes != $1.recentBytes { return $0.recentBytes > $1.recentBytes }
            return $0.totalBytes > $1.totalBytes
        }
        if hotspots.count > 300 {
            hotspots = Array(hotspots.prefix(300))
        }

        allLargeFiles.sort {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.activityTime > $1.activityTime
        }
        if allLargeFiles.count > 300 {
            allLargeFiles = Array(allLargeFiles.prefix(300))
        }

        let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - start)
        return DiskGrowthScanResult(
            rootPath: rootPath,
            window: window,
            minFileBytes: minFileBytes,
            elapsedSeconds: elapsed,
            totalBytes: rootFinal?.totalBytes ?? 0,
            recentBytes: rootFinal?.recentBytes ?? 0,
            totalDirs: totalDirsCount,
            totalFiles: totalFilesCount,
            recentFiles: rootFinal?.recentFiles ?? 0,
            skippedCloudCount: totalSkippedCloud,
            dirNodes: frozenNodes,
            hotspots: hotspots,
            dirTotals: dirTotals,
            largeRecentFiles: allLargeFiles,
            wasCancelled: checkCancelled() || Task.isCancelled
        )
    }

    // MARK: - 0ms In-Memory Browse Engine (Hotspots 82% Folding / Tree Drill-Down / Diff / Files)

    public func browse(
        scan: DiskGrowthScanResult,
        path rawPath: String? = nil,
        mode: DiskGrowthBrowseMode = .lookback,
        view: DiskGrowthBrowseView = .hotspots,
        snapshotID: String? = nil,
        category: DiskGrowthCategory = .all,
        minBytes: Int64 = 10 * 1024 * 1024,
        trashedPaths: Set<String> = [],
        whitelist: [String]? = nil
    ) -> DiskGrowthBrowseResult {
        let root = scan.rootPath
        let requested = rawPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? root
        let curPath = scan.dirNodes[requested] != nil ? requested : root
        let activeWhitelist = whitelist ?? loadWhitelist()

        func isExcluded(_ p: String, name: String) -> Bool {
            for t in trashedPaths {
                if p == t || p.hasPrefix(t == "/" ? "/" : t + "/") { return true }
            }
            if Self.isPathWhitelisted(p, name: name, rules: activeWhitelist) {
                return true
            }
            return false
        }

        func isInsideScope(_ p: String, scope: String) -> Bool {
            if p == scope { return true }
            return p.hasPrefix(scope == "/" ? "/" : scope + "/")
        }

        func relativeSubtitle(for p: String, base: String) -> String {
            if p == base { return (p as NSString).lastPathComponent }
            let prefix = base == "/" ? "/" : base + "/"
            if p.hasPrefix(prefix) {
                return String(p.dropFirst(prefix.count))
            }
            return (p as NSString).abbreviatingWithTildeInPath
        }

        // 面包屑：从 root 到 curPath
        var breadcrumbs: [DiskGrowthBreadcrumb] = []
        let rootName = (root as NSString).lastPathComponent
        breadcrumbs.append(DiskGrowthBreadcrumb(name: rootName.isEmpty ? "/" : rootName, path: root))
        if curPath != root {
            let prefix = root == "/" ? "/" : root + "/"
            if curPath.hasPrefix(prefix) {
                let rel = String(curPath.dropFirst(prefix.count))
                var acc = root
                for part in rel.split(separator: "/") {
                    acc = acc == "/" ? "/\(part)" : "\(acc)/\(part)"
                    breadcrumbs.append(DiskGrowthBreadcrumb(name: String(part), path: acc))
                }
            }
        }

        let curNode = scan.dirNodes[curPath]
        let scopeTotal = curNode?.totalBytes ?? scan.totalBytes
        let scopeRecent = curNode?.recentBytes ?? scan.recentBytes
        let scopeRecentFiles = curNode?.recentFiles ?? scan.recentFiles

        // 模式 3：近期大文件
        if mode == .files {
            var items: [DiskGrowthBrowseItem] = []
            for f in scan.largeRecentFiles {
                guard f.bytes >= minBytes else { continue }
                guard isInsideScope(f.path, scope: curPath) else { continue }
                if isExcluded(f.path, name: f.name) { continue }
                if category != .all && f.category != category { continue }
                let parentDisplay = (f.parentPath as NSString).abbreviatingWithTildeInPath
                items.append(DiskGrowthBrowseItem(
                    path: f.path,
                    name: f.name,
                    relPath: parentDisplay,
                    isDirectory: false,
                    category: f.category,
                    growthBytes: f.bytes,
                    totalBytes: f.bytes,
                    prevBytes: nil,
                    isNew: false,
                    recentFiles: 1,
                    totalFiles: 1,
                    latestActivity: f.activityTime,
                    isProtected: Self.isProtectedPath(f.path)
                ))
                if items.count >= 200 { break }
            }
            let maxG = items.map { abs($0.growthBytes) }.max() ?? 0
            return DiskGrowthBrowseResult(
                mode: mode, view: view, rootPath: root, currentPath: curPath,
                breadcrumbs: breadcrumbs, items: items, maxGrowthBytes: maxG,
                scopeTotalBytes: scopeTotal, scopeRecentBytes: scopeRecent,
                scopeRecentFiles: scopeRecentFiles, scopeDeltaBytes: nil, baselineMeta: nil
            )
        }

        // 模式 2：快照对比
        if mode == .diff {
            ioLock.lock()
            let payload: DiskGrowthSnapshotPayload? = {
                if let snapshotID, !snapshotID.isEmpty {
                    guard let loaded = loadSnapshotPayloadLocked(id: snapshotID),
                          loaded.rootPath == root else {
                        return nil
                    }
                    return loaded
                }
                if let first = listSnapshotsLocked(forRoot: root).first,
                   let loaded = loadSnapshotPayloadLocked(id: first.id),
                   loaded.rootPath == root {
                    return loaded
                }
                return nil
            }()
            let baselineMeta: DiskGrowthSnapshotMeta? = payload.map { p in
                let sz = snapshotFileURL(id: p.id).flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64 } ?? 0
                return DiskGrowthSnapshotMeta(
                    id: p.id, rootPath: p.rootPath, createdAt: p.createdAt,
                    totalBytes: p.totalBytes, dirCount: p.dirCount, fileCount: p.fileCount, fileSizeBytes: sz
                )
            }
            ioLock.unlock()

            guard let payload else {
                return DiskGrowthBrowseResult(
                    mode: mode, view: view, rootPath: root, currentPath: curPath,
                    breadcrumbs: breadcrumbs, items: [], maxGrowthBytes: 0,
                    scopeTotalBytes: scopeTotal, scopeRecentBytes: scopeRecent,
                    scopeRecentFiles: scopeRecentFiles, scopeDeltaBytes: nil, baselineMeta: nil
                )
            }

            let prevDirs = payload.dirs
            let prevScopeTotal = prevDirs[curPath] ?? (curPath == root ? payload.totalBytes : 0)
            let scopeDelta = scopeTotal - prevScopeTotal

            var items: [DiskGrowthBrowseItem] = []

            if view == .hotspots {
                // 82% 子目录主导折叠（按 delta 净增量）
                for (p, node) in scan.dirNodes {
                    if p == root || p == curPath { continue }
                    guard isInsideScope(p, scope: curPath) else { continue }
                    if isExcluded(p, name: node.name) { continue }
                    let prev = prevDirs[p] ?? 0
                    let delta = node.totalBytes - prev
                    guard delta >= minBytes else { continue }
                    let domCat = node.dominantCategory
                    if category != .all && domCat != category { continue }

                    var maxChildDelta: Int64 = 0
                    for childPath in node.children {
                        if let cNode = scan.dirNodes[childPath] {
                            let cDelta = cNode.totalBytes - (prevDirs[childPath] ?? 0)
                            if cDelta > maxChildDelta { maxChildDelta = cDelta }
                        }
                    }
                    if Double(maxChildDelta) > Double(delta) * Self.hotspotFoldDominanceRatio {
                        continue
                    }

                    items.append(DiskGrowthBrowseItem(
                        path: p,
                        name: node.name,
                        relPath: relativeSubtitle(for: p, base: curPath),
                        isDirectory: true,
                        category: domCat,
                        growthBytes: delta,
                        totalBytes: node.totalBytes,
                        prevBytes: prev,
                        isNew: prev == 0,
                        recentFiles: node.recentFiles,
                        totalFiles: node.totalFiles,
                        latestActivity: node.latestActivity,
                        isProtected: Self.isProtectedPath(p)
                    ))
                }
            } else {
                // 逐层浏览（当前目录的直接子目录，正负变化均展示）
                if let curNode {
                    for childPath in curNode.children {
                        guard let cNode = scan.dirNodes[childPath] else { continue }
                        if isExcluded(childPath, name: cNode.name) { continue }
                        let prev = prevDirs[childPath] ?? 0
                        let delta = cNode.totalBytes - prev
                        guard abs(delta) >= minBytes else { continue }
                        let domCat = cNode.dominantCategory
                        if category != .all && domCat != category { continue }
                        items.append(DiskGrowthBrowseItem(
                            path: childPath,
                            name: cNode.name,
                            relPath: relativeSubtitle(for: childPath, base: root),
                            isDirectory: true,
                            category: domCat,
                            growthBytes: delta,
                            totalBytes: cNode.totalBytes,
                            prevBytes: prev,
                            isNew: prev == 0 && delta > 0,
                            recentFiles: cNode.recentFiles,
                            totalFiles: cNode.totalFiles,
                            latestActivity: cNode.latestActivity,
                            isProtected: Self.isProtectedPath(childPath)
                        ))
                    }
                }
            }

            items.sort {
                if $0.growthBytes != $1.growthBytes { return $0.growthBytes > $1.growthBytes }
                return $0.totalBytes > $1.totalBytes
            }
            if items.count > 200 { items = Array(items.prefix(200)) }
            let maxG = items.map { abs($0.growthBytes) }.max() ?? 0
            return DiskGrowthBrowseResult(
                mode: mode, view: view, rootPath: root, currentPath: curPath,
                breadcrumbs: breadcrumbs, items: items, maxGrowthBytes: maxG,
                scopeTotalBytes: scopeTotal, scopeRecentBytes: scopeRecent,
                scopeRecentFiles: scopeRecentFiles, scopeDeltaBytes: scopeDelta, baselineMeta: baselineMeta
            )
        }

        // 模式 1：即时回溯（hotspots 82% 折叠 / tree 逐层浏览）
        var items: [DiskGrowthBrowseItem] = []

        if view == .hotspots {
            for (p, node) in scan.dirNodes {
                if p == root || p == curPath { continue }
                guard isInsideScope(p, scope: curPath) else { continue }
                if isExcluded(p, name: node.name) { continue }
                guard node.recentBytes >= minBytes else { continue }
                let domCat = node.dominantCategory
                if category != .all && domCat != category { continue }

                var maxChildRecent: Int64 = 0
                for childPath in node.children {
                    if let cNode = scan.dirNodes[childPath], !isExcluded(childPath, name: cNode.name) {
                        if cNode.recentBytes > maxChildRecent { maxChildRecent = cNode.recentBytes }
                    }
                }
                if Double(maxChildRecent) > Double(node.recentBytes) * Self.hotspotFoldDominanceRatio {
                    continue
                }

                items.append(DiskGrowthBrowseItem(
                    path: p,
                    name: node.name,
                    relPath: relativeSubtitle(for: p, base: curPath),
                    isDirectory: true,
                    category: domCat,
                    growthBytes: node.recentBytes,
                    totalBytes: node.totalBytes,
                    prevBytes: nil,
                    isNew: false,
                    recentFiles: node.recentFiles,
                    totalFiles: node.totalFiles,
                    latestActivity: node.latestActivity,
                    isProtected: Self.isProtectedPath(p)
                ))
            }
        } else {
            // 逐层浏览：直接子目录 + 当前目录下直接存放的近期大文件
            if let curNode {
                for childPath in curNode.children {
                    guard let cNode = scan.dirNodes[childPath] else { continue }
                    if isExcluded(childPath, name: cNode.name) { continue }
                    guard cNode.recentBytes >= minBytes else { continue }
                    let domCat = cNode.dominantCategory
                    if category != .all {
                        let catMatch = (domCat == category) || ((cNode.catBytes[category] ?? 0) >= minBytes)
                        if !catMatch { continue }
                    }
                    items.append(DiskGrowthBrowseItem(
                        path: childPath,
                        name: cNode.name,
                        relPath: relativeSubtitle(for: childPath, base: root),
                        isDirectory: true,
                        category: domCat,
                        growthBytes: cNode.recentBytes,
                        totalBytes: cNode.totalBytes,
                        prevBytes: nil,
                        isNew: false,
                        recentFiles: cNode.recentFiles,
                        totalFiles: cNode.totalFiles,
                        latestActivity: cNode.latestActivity,
                        isProtected: Self.isProtectedPath(childPath)
                    ))
                }
                for f in curNode.directBigFiles {
                    guard f.bytes >= minBytes else { continue }
                    if isExcluded(f.path, name: f.name) { continue }
                    if category != .all && f.category != category { continue }
                    items.append(DiskGrowthBrowseItem(
                        path: f.path,
                        name: f.name,
                        relPath: (f.parentPath as NSString).abbreviatingWithTildeInPath,
                        isDirectory: false,
                        category: f.category,
                        growthBytes: f.bytes,
                        totalBytes: f.bytes,
                        prevBytes: nil,
                        isNew: false,
                        recentFiles: 1,
                        totalFiles: 1,
                        latestActivity: f.activityTime,
                        isProtected: Self.isProtectedPath(f.path)
                    ))
                }
            }
        }

        items.sort {
            if $0.growthBytes != $1.growthBytes { return $0.growthBytes > $1.growthBytes }
            return $0.totalBytes > $1.totalBytes
        }
        if items.count > 200 { items = Array(items.prefix(200)) }
        let maxG = items.map { abs($0.growthBytes) }.max() ?? 0
        return DiskGrowthBrowseResult(
            mode: mode, view: view, rootPath: root, currentPath: curPath,
            breadcrumbs: breadcrumbs, items: items, maxGrowthBytes: maxG,
            scopeTotalBytes: scopeTotal, scopeRecentBytes: scopeRecent,
            scopeRecentFiles: scopeRecentFiles, scopeDeltaBytes: nil, baselineMeta: nil
        )
    }

    private static func allocatedBytes(from st: stat) -> Int64 {
        let blocksBytes = Int64(st.st_blocks) * 512
        let logical = Int64(st.st_size)
        if blocksBytes > 0 { return blocksBytes }
        return max(0, logical)
    }

    private static func activityTimestamp(from st: stat) -> Double {
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        let btime = Double(st.st_birthtimespec.tv_sec) + Double(st.st_birthtimespec.tv_nsec) / 1_000_000_000.0
        return max(mtime, btime)
    }

    // MARK: - Compressed Snapshot Store (zlib) & Auto-Save Cooldown

    @discardableResult
    public func saveSnapshot(
        from scan: DiskGrowthScanResult,
        minDirBytes: Int64 = DiskGrowthRadarService.defaultSnapshotMinDirBytes
    ) throws -> DiskGrowthSnapshotMeta {
        ioLock.lock()
        defer { ioLock.unlock() }
        return try saveSnapshotLocked(from: scan, minDirBytes: minDirBytes)
    }

    @discardableResult
    public func autoSaveSnapshotIfNeeded(
        from scan: DiskGrowthScanResult,
        cooldownSeconds: TimeInterval = DiskGrowthRadarService.autoSaveCooldownSeconds,
        minDirBytes: Int64 = DiskGrowthRadarService.defaultSnapshotMinDirBytes
    ) -> DiskGrowthSnapshotMeta? {
        guard !scan.wasCancelled else { return nil }
        ioLock.lock()
        defer { ioLock.unlock() }
        guard readConfigLocked().autoSaveSnapshot else { return nil }
        let existing = listSnapshotsLocked(forRoot: scan.rootPath)
        let now = Date().timeIntervalSince1970
        if let latest = existing.first, (now - latest.createdAt) < cooldownSeconds {
            return nil
        }
        return try? saveSnapshotLocked(from: scan, minDirBytes: minDirBytes)
    }

    private func saveSnapshotLocked(
        from scan: DiskGrowthScanResult,
        minDirBytes: Int64
    ) throws -> DiskGrowthSnapshotMeta {
        try? FileManager.default.createDirectory(at: snapshotsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Self.hardenDirectoryNoFollow(snapshotsDir, mode: 0o700)

        let now = Date().timeIntervalSince1970
        let id = "snap_\(Int64(now * 1000))_\(UUID().uuidString.prefix(6))"
        var filteredDirs: [String: Int64] = [:]
        for (p, bytes) in scan.dirTotals {
            if p == scan.rootPath || bytes >= minDirBytes {
                filteredDirs[p] = bytes
            }
        }

        let payload = DiskGrowthSnapshotPayload(
            id: id,
            rootPath: scan.rootPath,
            createdAt: now,
            totalBytes: scan.totalBytes,
            dirCount: filteredDirs.count,
            fileCount: scan.totalFiles,
            dirs: filteredDirs
        )
        let raw = try JSONEncoder().encode(payload)
        let compressed = try (raw as NSData).compressed(using: .zlib) as Data
        guard let targetURL = snapshotFileURL(id: id) else {
            throw NSError(domain: "PrismDiskGrowthRadar", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid snapshot ID"])
        }
        try PrismAtomicFileWriter.write0600(compressed, to: targetURL)

        let meta = DiskGrowthSnapshotMeta(
            id: id,
            rootPath: scan.rootPath,
            createdAt: now,
            totalBytes: scan.totalBytes,
            dirCount: filteredDirs.count,
            fileCount: scan.totalFiles,
            fileSizeBytes: Int64(compressed.count)
        )
        var allMetas = loadSnapshotIndexLocked() ?? rebuildSnapshotIndexLocked()
        allMetas.removeAll { $0.id == id }
        allMetas.append(meta)
        allMetas.sort { $0.createdAt > $1.createdAt }
        saveSnapshotIndexLocked(allMetas)

        pruneSnapshotsLocked(forRoot: scan.rootPath)
        return meta
    }

    public func listSnapshots(forRoot rootPath: String? = nil) -> [DiskGrowthSnapshotMeta] {
        ioLock.lock()
        defer { ioLock.unlock() }
        return listSnapshotsLocked(forRoot: rootPath)
    }

    public func deleteSnapshot(id: String) {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard let url = snapshotFileURL(id: id) else { return }
        try? FileManager.default.removeItem(at: url)
        if var index = loadSnapshotIndexLocked() {
            let before = index.count
            index.removeAll { $0.id == id }
            if index.count != before {
                saveSnapshotIndexLocked(index)
            }
        }
    }

    /// 对比两个快照（或旧快照与最新实时扫描结果）的目录体积变化，按净增量降序排列
    public func diffSnapshots(
        olderID: String,
        newerID: String,
        minDeltaBytes: Int64 = 1_048_576
    ) -> [DiskGrowthDiffEntry] {
        ioLock.lock()
        let older = loadSnapshotPayloadLocked(id: olderID)
        let newer = loadSnapshotPayloadLocked(id: newerID)
        ioLock.unlock()
        guard let older, let newer, older.rootPath == newer.rootPath else { return [] }
        return computeDiff(before: older.dirs, after: newer.dirs, rootPath: newer.rootPath, minDeltaBytes: minDeltaBytes)
    }

    public func diffSnapshotAgainstLive(
        snapshotID: String,
        liveScan: DiskGrowthScanResult,
        minDeltaBytes: Int64 = 1_048_576
    ) -> [DiskGrowthDiffEntry] {
        ioLock.lock()
        let older = loadSnapshotPayloadLocked(id: snapshotID)
        ioLock.unlock()
        guard let older, older.rootPath == liveScan.rootPath else { return [] }
        return computeDiff(before: older.dirs, after: liveScan.dirTotals, rootPath: liveScan.rootPath, minDeltaBytes: minDeltaBytes)
    }

    private func computeDiff(
        before: [String: Int64],
        after: [String: Int64],
        rootPath: String,
        minDeltaBytes: Int64
    ) -> [DiskGrowthDiffEntry] {
        var allKeys = Set(before.keys)
        allKeys.formUnion(after.keys)
        allKeys.remove(rootPath)

        var entries: [DiskGrowthDiffEntry] = []
        for p in allKeys {
            let b = before[p] ?? 0
            let a = after[p] ?? 0
            let delta = a - b
            guard abs(delta) >= minDeltaBytes else { continue }
            let name = (p as NSString).lastPathComponent
            entries.append(DiskGrowthDiffEntry(
                path: p,
                name: name.isEmpty ? p : name,
                beforeBytes: b,
                afterBytes: a,
                deltaBytes: delta,
                category: Self.classify(path: p, isDirectory: true)
            ))
        }
        entries.sort {
            if $0.deltaBytes != $1.deltaBytes { return $0.deltaBytes > $1.deltaBytes }
            return $0.afterBytes > $1.afterBytes
        }
        return entries.count > 300 ? Array(entries.prefix(300)) : entries
    }

    /// 校验快照 ID 不含路径穿越字符（/、\、..、NUL）
    public static func isValidSnapshotID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128 else { return false }
        if id.contains("/") || id.contains("\\") || id.contains("..") || id.contains("\0") {
            return false
        }
        return true
    }

    internal func snapshotFileURL(id: String) -> URL? {
        guard Self.isValidSnapshotID(id) else { return nil }
        return snapshotsDir.appendingPathComponent("\(id).prismradar.zlib")
    }

    private var snapshotIndexURL: URL {
        snapshotsDir.appendingPathComponent("index.json")
    }

    private func loadSnapshotIndexLocked() -> [DiskGrowthSnapshotMeta]? {
        guard let data = Self.readRegularFileNoFollow(at: snapshotIndexURL, maxBytes: 16 * 1024 * 1024),
              let metas = try? JSONDecoder().decode([DiskGrowthSnapshotMeta].self, from: data) else {
            return nil
        }
        return metas.filter { Self.isValidSnapshotID($0.id) }
    }

    private func saveSnapshotIndexLocked(_ metas: [DiskGrowthSnapshotMeta]) {
        Self.hardenDirectoryNoFollow(snapshotsDir, mode: 0o700)
        if let data = try? JSONEncoder().encode(metas) {
            try? PrismAtomicFileWriter.write0600(data, to: snapshotIndexURL)
        }
    }

    private func rebuildSnapshotIndexLocked() -> [DiskGrowthSnapshotMeta] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: snapshotsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var metas: [DiskGrowthSnapshotMeta] = []
        let suffix = ".prismradar.zlib"
        for file in files where file.lastPathComponent.hasSuffix(suffix) {
            let fileName = file.lastPathComponent
            let expectedID = String(fileName.dropLast(suffix.count))
            guard Self.isValidSnapshotID(expectedID),
                  let compressed = Self.readRegularFileNoFollow(at: file, maxBytes: Self.maxSnapshotCompressedBytes),
                  let raw = Self.decompressZlibBounded(compressed, maxOutputBytes: Self.maxSnapshotDecompressedBytes),
                  let payload = try? JSONDecoder().decode(DiskGrowthSnapshotPayload.self, from: raw),
                  Self.isValidSnapshotID(payload.id),
                  payload.id == expectedID else {
                continue
            }
            metas.append(DiskGrowthSnapshotMeta(
                id: payload.id,
                rootPath: payload.rootPath,
                createdAt: payload.createdAt,
                totalBytes: payload.totalBytes,
                dirCount: payload.dirCount,
                fileCount: payload.fileCount,
                fileSizeBytes: Int64(compressed.count)
            ))
        }
        metas.sort { $0.createdAt > $1.createdAt }
        if !metas.isEmpty {
            saveSnapshotIndexLocked(metas)
        }
        return metas
    }

    private func loadSnapshotPayloadLocked(id: String) -> DiskGrowthSnapshotPayload? {
        guard Self.isValidSnapshotID(id), let url = snapshotFileURL(id: id) else { return nil }
        guard let compressed = Self.readRegularFileNoFollow(at: url, maxBytes: Self.maxSnapshotCompressedBytes),
              let raw = Self.decompressZlibBounded(compressed, maxOutputBytes: Self.maxSnapshotDecompressedBytes),
              let payload = try? JSONDecoder().decode(DiskGrowthSnapshotPayload.self, from: raw),
              Self.isValidSnapshotID(payload.id),
              payload.id == id else {
            return nil
        }
        return payload
    }

    private func listSnapshotsLocked(forRoot rootPath: String?) -> [DiskGrowthSnapshotMeta] {
        let allMetas = loadSnapshotIndexLocked() ?? rebuildSnapshotIndexLocked()
        let targetRoot = rootPath.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
        let filtered = targetRoot == nil ? allMetas : allMetas.filter { $0.rootPath == targetRoot }
        return filtered.sorted { $0.createdAt > $1.createdAt }
    }

    private func pruneSnapshotsLocked(forRoot rootPath: String) {
        let metas = listSnapshotsLocked(forRoot: rootPath)
        guard metas.count > Self.maxSnapshotsPerRoot else { return }
        var removedIDs = Set<String>()
        for obsolete in metas.dropFirst(Self.maxSnapshotsPerRoot) {
            if let url = snapshotFileURL(id: obsolete.id) {
                try? FileManager.default.removeItem(at: url)
            }
            removedIDs.insert(obsolete.id)
        }
        if !removedIDs.isEmpty, var index = loadSnapshotIndexLocked() {
            index.removeAll { removedIDs.contains($0.id) }
            saveSnapshotIndexLocked(index)
        }
    }

    // MARK: - Read-Only APFS & Purgeable Volume Diagnostics

    /// 通过 statfs 解析任意路径所属卷的真实挂载点（支持外置卷 /Volumes/...）
    public static func resolveVolumeMountPoint(for url: URL) -> String {
        let std = url.standardizedFileURL
        var sfs = statfs()
        if statfs(std.path, &sfs) == 0 {
            let mount = withUnsafePointer(to: &sfs.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            if !mount.isEmpty { return mount }
        }
        return "/"
    }

    public static func readVolumeDiagnostics(for url: URL) -> DiskGrowthVolumeDiagnostics {
        let std = url.standardizedFileURL
        let mountPoint = resolveVolumeMountPoint(for: std)
        let vals = try? std.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey
        ])
        let total = Int64(vals?.volumeTotalCapacity ?? 0)
        let avail = Int64(vals?.volumeAvailableCapacity ?? 0)
        let important = vals?.volumeAvailableCapacityForImportantUsage ?? avail
        let purgeable = max(Int64(0), important - avail)

        var snapshotNames: [String] = []
        let tmRes = ToolLocator.run(
            executable: "/usr/bin/tmutil",
            arguments: ["listlocalsnapshots", mountPoint],
            timeoutSeconds: 2.0
        )
        if tmRes.succeeded {
            for line in tmRes.stdout.split(separator: "\n") {
                let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.hasPrefix("com.apple.TimeMachine.") {
                    snapshotNames.append(s)
                }
            }
        }

        return DiskGrowthVolumeDiagnostics(
            volumePath: mountPoint,
            totalBytes: total,
            availableBytes: avail,
            importantAvailableBytes: important,
            purgeableBytes: purgeable,
            localSnapshotNames: snapshotNames
        )
    }
}
