import Foundation

/// 紧凑型扁平文件清单记录（供磁盘分析中心三 Tab 零重扫复用，约 100 字节/项）
public struct DiskAnalysisCachedFile: Sendable, Hashable {
    public let path: String
    public let name: String
    public let parentPath: String
    public let ext: String
    public let allocBytes: Int64
    public let logicalBytes: Int64
    public let mtime: Int64
    public let isDataless: Bool
    public let isSymlink: Bool

    public init(
        path: String,
        name: String,
        parentPath: String,
        ext: String,
        allocBytes: Int64,
        logicalBytes: Int64,
        mtime: Int64,
        isDataless: Bool,
        isSymlink: Bool = false
    ) {
        self.path = path
        self.name = name
        self.parentPath = parentPath
        self.ext = ext
        self.allocBytes = allocBytes
        self.logicalBytes = logicalBytes
        self.mtime = mtime
        self.isDataless = isDataless
        self.isSymlink = isSymlink
    }
}

/// 磁盘分析中心三 Tab 共享会话扫描缓存（磁盘空间透视 / 智能去重中心 / 膨胀追踪雷达）
/// - 最多缓存 4 个扫描根目录，默认 5 分钟 TTL
/// - 扁平文件清单设 250,000 文件软上限：常规目录享受 0ms 跨 Tab 瞬切复用；全盘根目录超限时自动跳过扁平清单，守住低内存底线
/// - 接入 MemoryManager 内存回收与 FileLifecycleCoordinator 文件变更自动失效
public final class DiskAnalysisScanCache: @unchecked Sendable {
    public static let shared = DiskAnalysisScanCache()

    public static let defaultMaxCachedRoots: Int = 4
    public static let defaultTTLSeconds: TimeInterval = 300.0
    public static let defaultMaxFlatFileCount: Int = 250_000

    private struct Entry {
        let rootPath: String
        let scannedAt: TimeInterval
        let snapshot: FastScanSnapshot
        let flatFiles: [DiskAnalysisCachedFile]?
        let flatFilesSkippedDueToCap: Bool
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let ttlSeconds: TimeInterval
    private let maxRoots: Int
    private let maxFlatFiles: Int

    public init(
        ttlSeconds: TimeInterval = defaultTTLSeconds,
        maxRoots: Int = defaultMaxCachedRoots,
        maxFlatFiles: Int = defaultMaxFlatFileCount,
        registerMemoryPurge: Bool = true
    ) {
        self.ttlSeconds = ttlSeconds
        self.maxRoots = max(1, maxRoots)
        self.maxFlatFiles = max(0, maxFlatFiles)
        if registerMemoryPurge {
            _ = MemoryManager.shared.registerPurgeHandler { [weak self] _ in
                self?.clearAll()
            }
        }
    }

    public static func canonicalPath(_ rawPath: String) -> String {
        var std = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL.path
        if std.hasPrefix("/private/var/") || std == "/private/var"
            || std.hasPrefix("/private/tmp/") || std == "/private/tmp"
            || std.hasPrefix("/private/etc/") || std == "/private/etc" {
            std = String(std.dropFirst("/private".count))
        }
        if std.count > 1 && std.hasSuffix("/") {
            return String(std.dropLast())
        }
        return std
    }

    private static func path(_ candidate: String, isInsideOrEqual ancestor: String) -> Bool {
        if candidate == ancestor { return true }
        if ancestor == "/" { return candidate.hasPrefix("/") }
        return candidate.hasPrefix(ancestor + "/")
    }

    /// 写入一份扫描结果（超出 flatFiles 软上限时自动丢弃扁平清单以保护内存）
    public func store(snapshot: FastScanSnapshot, flatFiles: [DiskAnalysisCachedFile]?) {
        guard !snapshot.cancelled else { return }
        let rootKey = Self.canonicalPath(snapshot.root.path)
        let now = CFAbsoluteTimeGetCurrent()

        let exceedsCap = snapshot.totalFiles > Int64(maxFlatFiles)
            || (flatFiles?.count ?? 0) > maxFlatFiles
        let storedFlat: [DiskAnalysisCachedFile]? = exceedsCap ? nil : flatFiles

        let entry = Entry(
            rootPath: rootKey,
            scannedAt: now,
            snapshot: snapshot,
            flatFiles: storedFlat,
            flatFilesSkippedDueToCap: exceedsCap
        )

        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)
        entries[rootKey] = entry
        while entries.count > maxRoots {
            if let oldestKey = entries.min(by: { $0.value.scannedAt < $1.value.scannedAt })?.key {
                entries.removeValue(forKey: oldestKey)
            } else {
                break
            }
        }
    }

    /// 查询指定根目录（或其已缓存父目录的子树）的 FastScanSnapshot
    public func snapshot(for rawPath: String, maxAge: TimeInterval? = nil) -> FastScanSnapshot? {
        let target = Self.canonicalPath(rawPath)
        let limit = maxAge ?? ttlSeconds
        let now = CFAbsoluteTimeGetCurrent()

        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)

        if let exact = entries[target], (now - exact.scannedAt) <= limit {
            return exact.snapshot
        }

        // 查找最近的已缓存祖先目录，尝试切片出子树快照
        let ancestors = entries.values
            .filter { (now - $0.scannedAt) <= limit && Self.path(target, isInsideOrEqual: $0.rootPath) }
            .sorted { $0.rootPath.count > $1.rootPath.count }

        for anc in ancestors {
            if let subNode = anc.snapshot.root.node(atPath: target) {
                let subPrefix = target == "/" ? "/" : (target + "/")
                let subTop = anc.snapshot.topFiles.filter { $0.path == target || $0.path.hasPrefix(subPrefix) }
                let subExts = Self.computeSubtreeExtensions(subNode: subNode, flatFiles: anc.flatFiles, targetPath: target)
                return FastScanSnapshot(
                    rootPath: target,
                    elapsedMs: 0,
                    totalAllocBytes: subNode.allocBytes,
                    totalLogicalBytes: subNode.logicalBytes,
                    totalFiles: subNode.fileCount,
                    totalDirs: subNode.dirCount,
                    permissionErrors: anc.snapshot.permissionErrors,
                    cancelled: false,
                    root: subNode,
                    extensions: subExts,
                    topFiles: subTop
                )
            }
        }
        return nil
    }

    /// 查询指定目录（或已缓存祖先目录的子目录）的扁平文件清单；若因超上限跳过则返回 nil
    public func flatFiles(under rawPath: String, maxAge: TimeInterval? = nil) -> (files: [DiskAnalysisCachedFile], sourceRoot: String)? {
        let target = Self.canonicalPath(rawPath)
        let limit = maxAge ?? ttlSeconds
        let now = CFAbsoluteTimeGetCurrent()

        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)

        if let exact = entries[target], (now - exact.scannedAt) <= limit {
            guard let files = exact.flatFiles else { return nil }
            return (files, exact.rootPath)
        }

        let ancestors = entries.values
            .filter { (now - $0.scannedAt) <= limit && $0.flatFiles != nil && Self.path(target, isInsideOrEqual: $0.rootPath) }
            .sorted { $0.rootPath.count > $1.rootPath.count }

        guard let best = ancestors.first, let allFiles = best.flatFiles else { return nil }
        let filtered = allFiles.filter { Self.path($0.path, isInsideOrEqual: target) }
        return (filtered, best.rootPath)
    }

    public func wasFlatFilesSkippedDueToCap(for rawPath: String) -> Bool {
        let target = Self.canonicalPath(rawPath)
        lock.lock()
        defer { lock.unlock() }
        return entries[target]?.flatFilesSkippedDueToCap ?? false
    }

    /// 当任何路径发生移动/复制/删除时，自动失效所有受影响的缓存根（包含子路径或祖先路径）
    public func invalidate(affecting rawPaths: [String]) {
        guard !rawPaths.isEmpty else { return }
        let targets = rawPaths.map { Self.canonicalPath($0) }
        lock.lock()
        defer { lock.unlock() }
        let keysToRemove = entries.keys.filter { cachedRoot in
            targets.contains { t in
                Self.path(t, isInsideOrEqual: cachedRoot) || Self.path(cachedRoot, isInsideOrEqual: t)
            }
        }
        for k in keysToRemove {
            entries.removeValue(forKey: k)
        }
    }

    public func clearAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    public var cachedRootCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func pruneExpiredLocked(now: TimeInterval) {
        let expired = entries.filter { (now - $0.value.scannedAt) > ttlSeconds }.map(\.key)
        for k in expired {
            entries.removeValue(forKey: k)
        }
    }

    private static func computeSubtreeExtensions(
        subNode: FastScanNode,
        flatFiles: [DiskAnalysisCachedFile]?,
        targetPath: String
    ) -> [FastScanTypeBucket] {
        struct Acc {
            var alloc: Int64 = 0
            var logical: Int64 = 0
            var count: Int64 = 0
        }
        var buckets: [String: Acc] = [:]

        func normalizeBucketKey(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty || trimmed == "(none)" { return "(none)" }
            return trimmed.hasPrefix(".") ? trimmed : ("." + trimmed)
        }

        if let flatFiles {
            for f in flatFiles where Self.path(f.path, isInsideOrEqual: targetPath) {
                let key = normalizeBucketKey(f.ext)
                var acc = buckets[key] ?? Acc()
                acc.alloc += f.allocBytes
                acc.logical += f.logicalBytes
                acc.count += 1
                buckets[key] = acc
            }
        } else {
            func walk(_ node: FastScanNode) {
                if !node.isDirectory {
                    let key = normalizeBucketKey(node.ext)
                    var acc = buckets[key] ?? Acc()
                    acc.alloc += node.allocBytes
                    acc.logical += node.logicalBytes
                    acc.count += 1
                    buckets[key] = acc
                    return
                }
                for child in node.children {
                    walk(child)
                }
            }
            walk(subNode)
        }

        return buckets.map { (ext, acc) in
            FastScanTypeBucket(
                ext: ext,
                category: FastScanFileCategory.classify(ext: ext),
                allocBytes: acc.alloc,
                logicalBytes: acc.logical,
                fileCount: acc.count
            )
        }
        .sorted { lhs, rhs in
            if lhs.allocBytes != rhs.allocBytes { return lhs.allocBytes > rhs.allocBytes }
            if lhs.fileCount != rhs.fileCount { return lhs.fileCount > rhs.fileCount }
            return lhs.ext < rhs.ext
        }
        .prefix(256)
        .map { $0 }
    }
}
