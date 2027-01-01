import Foundation

/// 单目录自定义属性列偏好（含精确列顺序），持久化于 Prism 容器：
/// `~/Library/Application Support/Prism/directory_columns.json`
public struct DirectoryColumnPreference: Codable, Equatable, Sendable {
    public var columnIDs: [String]
    public var updatedAt: Date

    public init(columnIDs: [String], updatedAt: Date = Date()) {
        self.columnIDs = columnIDs
        self.updatedAt = updatedAt
    }
}

public final class DirectoryColumnStore: @unchecked Sendable {
    public static let shared = DirectoryColumnStore()

    private let lock = NSLock()
    /// 串行化磁盘落盘队列，杜绝多线程并发更新时旧快照后写覆盖新状态
    private let ioQueue = DispatchQueue(label: "com.nickel9740.prism.dirColumns.io", qos: .utility)
    private let storageURL: URL
    private var records: [String: DirectoryColumnPreference] = [:]

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.storageURL = appSupport
                .appendingPathComponent("Prism", isDirectory: true)
                .appendingPathComponent("directory_columns.json")
        }
        loadFromDisk()
    }

    public static func normalizePath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// 校验并清理列 ID 列表：保留用户顺序、去重、过滤未知列、确保 `"name"` 始终存在
    public static func sanitizeColumnIDs(_ ids: [String]) -> [String] {
        let validSet = Set(ColumnDefinition.allAvailableColumns.map(\.id))
        var seen = Set<String>()
        var result: [String] = []
        for id in ids where validSet.contains(id) {
            if seen.insert(id).inserted {
                result.append(id)
            }
        }
        if !seen.contains("name") {
            result.insert("name", at: 0)
        }
        return result
    }

    /// 返回指定目录应使用的有序属性列（若目录有独立配置则优先使用，否则回退到全局默认）
    public func effectiveColumnIDs(for directoryPath: String, globalDefault: [String]) -> [String] {
        let key = Self.normalizePath(directoryPath)
        lock.lock()
        let custom = records[key]?.columnIDs
        lock.unlock()
        if let custom, !custom.isEmpty {
            return Self.sanitizeColumnIDs(custom)
        }
        return Self.sanitizeColumnIDs(globalDefault)
    }

    /// 判断当前目录是否存在独立属性列配置
    public func hasCustomColumns(for directoryPath: String) -> Bool {
        let key = Self.normalizePath(directoryPath)
        lock.lock()
        let exists = records[key] != nil
        lock.unlock()
        return exists
    }

    /// 保存当前目录的自定义属性列与精确顺序（写入 Container JSON，`0o600` 原子落盘）
    public func setColumnIDs(_ columnIDs: [String], for directoryPath: String) {
        let key = Self.normalizePath(directoryPath)
        let sanitized = Self.sanitizeColumnIDs(columnIDs)
        lock.lock()
        records[key] = DirectoryColumnPreference(columnIDs: sanitized, updatedAt: Date())
        lock.unlock()
        persistLatestSnapshotSerialized()
    }

    /// 清除当前目录的独立属性列覆盖（恢复跟随全局默认）
    public func removeCustomColumns(for directoryPath: String) {
        let key = Self.normalizePath(directoryPath)
        lock.lock()
        let removed = records.removeValue(forKey: key) != nil
        lock.unlock()
        if removed {
            persistLatestSnapshotSerialized()
        }
    }

    /// 目录移动/重命名时同步迁移目录及其后代目录的列偏好
    public func batchMigratePaths(_ pairs: [(from: URL, to: URL)]) {
        let normalizedPairs: [(oldKey: String, newKey: String)] = pairs.compactMap { pair in
            let oldKey = Self.normalizePath(pair.from.path)
            let newKey = Self.normalizePath(pair.to.path)
            guard oldKey != newKey else { return nil }
            return (oldKey, newKey)
        }
        guard !normalizedPairs.isEmpty else { return }

        lock.lock()
        let snapshotBefore = records
        var keysToRemove = Set<String>()
        var entriesToAdd: [(String, DirectoryColumnPreference)] = []
        for item in normalizedPairs {
            if let exact = snapshotBefore[item.oldKey] {
                keysToRemove.insert(item.oldKey)
                entriesToAdd.append((item.newKey, exact))
            }
            let prefix = item.oldKey + "/"
            for (k, v) in snapshotBefore where k.hasPrefix(prefix) {
                keysToRemove.insert(k)
                entriesToAdd.append((item.newKey + "/" + String(k.dropFirst(prefix.count)), v))
            }
        }
        let changed = !keysToRemove.isEmpty || !entriesToAdd.isEmpty
        if changed {
            for k in keysToRemove { records.removeValue(forKey: k) }
            for (k, v) in entriesToAdd { records[k] = v }
        }
        lock.unlock()

        if changed {
            persistLatestSnapshotSerialized()
        }
    }

    /// 目录被真正永久删除时清理该目录及其子目录的列偏好
    public func purge(forDeletedURLs urls: [URL]) {
        guard !urls.isEmpty else { return }
        let targets = urls.map { Self.normalizePath($0.path) }
        lock.lock()
        var changed = false
        for target in targets {
            if records.removeValue(forKey: target) != nil { changed = true }
            let prefix = target.hasSuffix("/") ? target : target + "/"
            for k in records.keys.filter({ $0.hasPrefix(prefix) }) {
                records.removeValue(forKey: k)
                changed = true
            }
        }
        lock.unlock()
        if changed {
            persistLatestSnapshotSerialized()
        }
    }

    private func persistLatestSnapshotSerialized() {
        ioQueue.sync {
            lock.lock()
            let latest = records
            lock.unlock()
            saveToDisk(latest)
        }
    }

    /// 清空全部目录独立列配置（例如同步到全局并统一所有目录时可选）
    public func allCustomDirectoryCount() -> Int {
        lock.lock()
        let count = records.count
        lock.unlock()
        return count
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([String: DirectoryColumnPreference].self, from: data) else {
            return
        }
        lock.lock()
        records = decoded
        lock.unlock()
    }

    private func saveToDisk(_ snapshot: [String: DirectoryColumnPreference]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(snapshot) {
            try? PrismAtomicFileWriter.write0600(data, to: storageURL)
        }
    }
}
