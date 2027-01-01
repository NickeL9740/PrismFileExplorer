import Foundation
import Darwin

/// 压缩包/漫画阅读器「上次看到」阅读进度持久化存储（隐私优先：默认关闭，关闭即清空全部记录）
/// 同步将进度伴随写入文件扩展属性 `com.nickel9740.prism.archive.progress`（`XATTR_NOFOLLOW` + 云盘零误下载守卫），
/// 确保压缩包在卷内/跨卷或外部移动/重命名后仍可无损续读，并随 `FileLifecycleCoordinator` 同步迁移与永久删除清理。
public final class ArchiveReadingProgressStore: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let pageIndex: Int
        public let totalPages: Int
        public let updatedAt: Date

        public init(pageIndex: Int, totalPages: Int, updatedAt: Date = Date()) {
            self.pageIndex = pageIndex
            self.totalPages = totalPages
            self.updatedAt = updatedAt
        }
    }

    private struct XattrPayload: Codable {
        let p: Int
        let t: Int
    }

    public static let xattrKey = "com.nickel9740.prism.archive.progress"

    public static let shared = ArchiveReadingProgressStore(
        fileURL: ThemeConfig.dataContainerDirectoryURL.appendingPathComponent("archive_reading_progress.json")
    )

    public static let didChangeNotification = Notification.Name("com.nickel9740.prism.archiveReadingProgressDidChange")

    private let fileURL: URL
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.nickel9740.prism.archiveProgress.io", qos: .utility)
    private var entries: [String: Entry] = [:]
    private var loaded: Bool = false
    private var revision: UInt64 = 0
    private var lastWrittenRevision: UInt64 = 0

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private func normalizedKey(for archiveURL: URL) -> String {
        archiveURL.standardizedFileURL.path
    }

    private func postDidChangeNotification() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            entries = [:]
            return
        }
        entries = decoded
    }

    private func persistSnapshot(snapshot: [String: Entry], rev: UInt64, sync: Bool) {
        let block = { [weak self] in
            guard let self else { return }
            guard rev > self.lastWrittenRevision else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(snapshot) {
                try? PrismAtomicFileWriter.write0600(data, to: self.fileURL)
                self.lastWrittenRevision = rev
            }
        }
        if sync {
            ioQueue.sync(execute: block)
        } else {
            ioQueue.async(execute: block)
        }
    }

    private static func readXattrProgress(for url: URL) -> (pageIndex: Int, totalPages: Int)? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let path = url.standardizedFileURL.path
        let size = getxattr(path, xattrKey, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 && size <= 128 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        let read = getxattr(path, xattrKey, &buf, size, 0, XATTR_NOFOLLOW)
        guard read == size,
              let decoded = try? JSONDecoder().decode(XattrPayload.self, from: Data(buf)),
              decoded.t > 1, decoded.p >= 0, decoded.p < decoded.t else {
            return nil
        }
        return (decoded.p, decoded.t)
    }

    private static func writeXattrProgress(pageIndex: Int, totalPages: Int, for url: URL) {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return }
        let path = url.standardizedFileURL.path
        guard let data = try? JSONEncoder().encode(XattrPayload(p: pageIndex, t: totalPages)) else { return }
        _ = data.withUnsafeBytes { rawBuf in
            setxattr(path, xattrKey, rawBuf.baseAddress, rawBuf.count, 0, XATTR_NOFOLLOW)
        }
    }

    /// 记录指定压缩包的阅读进度；未开启开关时绝不写入
    public func recordProgress(archiveURL: URL, pageIndex: Int, totalPages: Int, enabled: Bool) {
        guard enabled, totalPages > 1 else { return }
        let clamped = max(0, min(totalPages - 1, pageIndex))
        let key = normalizedKey(for: archiveURL)

        lock.lock()
        ensureLoadedLocked()
        entries[key] = Entry(pageIndex: clamped, totalPages: totalPages, updatedAt: Date())
        if entries.count > 500 {
            let sortedKeys = entries.sorted { $0.value.updatedAt < $1.value.updatedAt }.map(\.key)
            for k in sortedKeys.prefix(entries.count - 500) {
                entries.removeValue(forKey: k)
            }
        }
        revision += 1
        let rev = revision
        let snapshot = entries
        lock.unlock()

        Self.writeXattrProgress(pageIndex: clamped, totalPages: totalPages, for: archiveURL)
        persistSnapshot(snapshot: snapshot, rev: rev, sync: true)
        postDidChangeNotification()
    }

    /// 查询指定压缩包上次看到的页码（0-based）；开关关闭时始终返回 nil；缓存未命中时自动回读文件 xattr 恢复外部移动后的进度
    public func savedPageIndex(for archiveURL: URL, enabled: Bool) -> Int? {
        guard enabled else { return nil }
        let key = normalizedKey(for: archiveURL)
        lock.lock()
        ensureLoadedLocked()
        if let page = entries[key]?.pageIndex {
            lock.unlock()
            return page
        }
        lock.unlock()

        if let xattr = Self.readXattrProgress(for: archiveURL) {
            lock.lock()
            ensureLoadedLocked()
            entries[key] = Entry(pageIndex: xattr.pageIndex, totalPages: xattr.totalPages, updatedAt: Date())
            revision += 1
            let rev = revision
            let snapshot = entries
            lock.unlock()
            persistSnapshot(snapshot: snapshot, rev: rev, sync: false)
            return xattr.pageIndex
        }
        return nil
    }

    /// 移动/重命名时原子同步迁移压缩包及子目录内所有压缩包的阅读进度
    public func migratePath(from oldURL: URL, to newURL: URL) {
        batchMigratePaths([(from: oldURL, to: newURL)])
    }

    public func batchMigratePaths(_ pairs: [(from: URL, to: URL)]) {
        let normalizedPairs: [(oldKey: String, newKey: String)] = pairs.compactMap { pair in
            let oldKey = normalizedKey(for: pair.from)
            let newKey = normalizedKey(for: pair.to)
            guard oldKey != newKey else { return nil }
            return (oldKey, newKey)
        }
        guard !normalizedPairs.isEmpty else { return }

        lock.lock()
        ensureLoadedLocked()
        let snapshotBefore = entries
        var keysToRemove = Set<String>()
        var entriesToAdd: [(String, Entry)] = []
        for item in normalizedPairs {
            if let exact = snapshotBefore[item.oldKey] {
                keysToRemove.insert(item.oldKey)
                entriesToAdd.append((item.newKey, exact))
            }
            let prefix = item.oldKey + "/"
            for (k, v) in snapshotBefore where k.hasPrefix(prefix) {
                keysToRemove.insert(k)
                let remapped = item.newKey + "/" + String(k.dropFirst(prefix.count))
                entriesToAdd.append((remapped, v))
            }
        }
        let changed = !keysToRemove.isEmpty || !entriesToAdd.isEmpty
        var snapshotAfter: [String: Entry] = [:]
        var rev: UInt64 = 0
        if changed {
            for k in keysToRemove { entries.removeValue(forKey: k) }
            for (k, v) in entriesToAdd { entries[k] = v }
            revision += 1
            rev = revision
            snapshotAfter = entries
        }
        lock.unlock()

        if changed {
            persistSnapshot(snapshot: snapshotAfter, rev: rev, sync: false)
            postDidChangeNotification()
        }
    }

    /// 文件或目录被真正永久删除时清除其阅读进度索引
    public func purge(forDeletedURLs urls: [URL]) {
        guard !urls.isEmpty else { return }
        let targets = urls.map { normalizedKey(for: $0) }
        lock.lock()
        ensureLoadedLocked()
        var changed = false
        for target in targets {
            if entries.removeValue(forKey: target) != nil { changed = true }
            let prefix = target.hasSuffix("/") ? target : target + "/"
            for k in entries.keys.filter({ $0.hasPrefix(prefix) }) {
                entries.removeValue(forKey: k)
                changed = true
            }
        }
        var snapshotAfter: [String: Entry] = [:]
        var rev: UInt64 = 0
        if changed {
            revision += 1
            rev = revision
            snapshotAfter = entries
        }
        lock.unlock()

        if changed {
            persistSnapshot(snapshot: snapshotAfter, rev: rev, sync: false)
            postDidChangeNotification()
        }
    }

    /// 当前已记录的压缩包数量
    public func count() -> Int {
        lock.lock()
        ensureLoadedLocked()
        let c = entries.count
        lock.unlock()
        return c
    }

    /// 一键彻底清空全部阅读进度记录并删除磁盘文件（关闭开关时自动调用）
    public func clearAll() {
        lock.lock()
        let oldPaths = Array(entries.keys)
        entries.removeAll()
        loaded = true
        revision += 1
        let rev = revision
        lock.unlock()

        ioQueue.sync {
            for p in oldPaths {
                _ = removexattr(p, Self.xattrKey, XATTR_NOFOLLOW)
            }
            self.lastWrittenRevision = max(self.lastWrittenRevision, rev)
            try? FileManager.default.removeItem(at: self.fileURL)
        }
        postDidChangeNotification()
    }
}
