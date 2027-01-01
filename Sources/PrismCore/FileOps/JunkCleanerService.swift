import Foundation

public enum JunkConfidence: String, Codable, Sendable {
    case high = "高把握安全清理"
    case medium = "建议确认后清理"

    public var localizedName: String {
        switch self {
        case .high: return L("高把握安全清理", "Safe to Clean")
        case .medium: return L("建议确认后清理", "Review Before Cleaning")
        }
    }
}

public enum JunkCategory: String, CaseIterable, Codable, Sendable {
    case systemCruft = "系统临时残留 (.DS_Store / ._*)"
    case buildCaches = "开发构建缓存 (DerivedData / __pycache__ / .cache)"
    case oldInstallers = "过期安装包 (>30天 .dmg / .pkg)"
    case appLogs = "旧日志文件 (Logs)"
    case emptyFolders = "空文件夹"

    public var localizedName: String {
        switch self {
        case .systemCruft: return L("系统临时残留 (.DS_Store / ._*)", "System Cruft (.DS_Store / ._*)")
        case .buildCaches: return L("开发构建缓存 (DerivedData / __pycache__ / .cache)", "Build Caches (DerivedData / __pycache__ / .cache)")
        case .oldInstallers: return L("过期安装包 (>30天 .dmg / .pkg)", "Old Installers (>30d .dmg / .pkg)")
        case .appLogs: return L("旧日志文件 (Logs)", "Old App Logs")
        case .emptyFolders: return L("空文件夹", "Empty Folders")
        }
    }
}

public struct JunkCandidate: Identifiable, Hashable, Codable, Sendable {
    public var id: String { url.path }
    public let url: URL
    public let category: JunkCategory
    public let confidence: JunkConfidence
    public let sizeBytes: Int64
    public let reason: String

    public init(url: URL, category: JunkCategory, confidence: JunkConfidence, sizeBytes: Int64, reason: String) {
        self.url = url
        self.category = category
        self.confidence = confidence
        self.sizeBytes = sizeBytes
        self.reason = reason
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

/// 用户主动标记“待手动清理”或“定时提醒清理”的文件记录
public struct ScheduledCleanupItem: Identifiable, Hashable, Codable, Sendable {
    public var id: String { path }
    public let path: String
    public var note: String
    public var markedAt: Date
    public var dueDate: Date? // nil 表示“仅标记，手动集中删除”

    public init(path: String, note: String = "", markedAt: Date = Date(), dueDate: Date? = nil) {
        self.path = path
        self.note = note
        self.markedAt = markedAt
        self.dueDate = dueDate
    }

    public var url: URL { URL(fileURLWithPath: path) }
    public var existsOnDisk: Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    public func isDue(asOf now: Date = Date()) -> Bool {
        guard let dueDate else { return false }
        return dueDate <= now
    }

    /// 返回用于文件图标角标与列表标签的简洁显示文本、SF Symbol 与提示信息
    public func badgeDisplay(asOf now: Date = Date()) -> (shortText: String, symbolName: String, tooltip: String, isUrgent: Bool) {
        guard let dueDate else {
            return (L("待删", "To Trash"), "trash.fill", L("已标记为「待手动删」（右键或属性面板可取消）", "Marked for manual cleanup (clear via context menu or Inspector)"), false)
        }
        let remaining = dueDate.timeIntervalSince(now)
        if remaining <= 0 {
            return (L("已到期", "Due"), "clock.badge.exclamationmark.fill", L("定时清理已到期，可在清理中心一键移至废纸篓", "Scheduled cleanup is due — move to Trash in Cleaner"), true)
        }
        let days = Int(ceil(remaining / 86400.0))
        if days <= 1 {
            return (L("<1天删", "<1d"), "clock.fill", L("计划于 24 小时内定时清理", "Scheduled for cleanup within 24 hours"), true)
        }
        return (L("\(days)天删", "\(days)d"), "clock.fill", L("计划于 \(days) 天后定时清理", "Scheduled for cleanup in \(days) days"), days <= 3)
    }
}

/// 智能垃圾识别 + 标记/定时清理管理器（所有删除默认走废纸篓，绝不静默硬删）
public final class JunkCleanerService: @unchecked Sendable {
    public static let shared = JunkCleanerService()
    public static let markedItemsDidChangeNotification = Notification.Name("PrismJunkCleanerMarkedItemsDidChange")

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.nickel9740.prism.junkcleaner.io", qos: .utility)
    private var markedItems: [ScheduledCleanupItem] = []
    private var saveRevision: UInt64 = 0
    private var lastWrittenRevision: UInt64 = 0
    private let storageURL: URL

    public init(customStorageURL: URL? = nil) {
        if let customStorageURL {
            self.storageURL = customStorageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("Prism", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.storageURL = dir.appendingPathComponent("scheduled_cleanup.json")
        }
        loadFromDisk()
    }

    // MARK: - Smart Junk Scanner (Read-Only)
    /// 扫描指定目录（或常见用户垃圾区）中可安全清理的垃圾文件
    public func scanDirectory(_ rootURL: URL, maxDepth: Int = 5) -> [JunkCandidate] {
        var results: [JunkCandidate] = []
        let fm = FileManager.default
        let now = Date()
        let thirtyDaysAgo = now.addingTimeInterval(-30 * 86400)

        let cacheDirNames: Set<String> = ["__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".sass-cache", ".parcel-cache"]
        let skipWalkDirs: Set<String> = [".git", "node_modules", ".build"]

        func walk(_ dir: URL, depth: Int) {
            guard !Task.isCancelled, depth <= maxDepth else { return }
            guard let contents = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey],
                options: []
            ) else { return }

            if contents.isEmpty && depth > 0 {
                results.append(JunkCandidate(
                    url: dir,
                    category: .emptyFolders,
                    confidence: .medium,
                    sizeBytes: 0,
                    reason: L("空文件夹（无任何子项）", "Empty folder (no items)")
                ))
                return
            }

            for item in contents {
                if Task.isCancelled { return }
                var subdirToWalk: URL?
                autoreleasepool {
                    // 绝不触碰云端占位文件
                    if CloudGuard.isDatalessOrSymlinkTargetDataless(item) { return }
                    let name = item.lastPathComponent
                    let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey])
                    if vals?.isSymbolicLink == true { return }
                    let isDir = vals?.isDirectory ?? false
                    let isPkg = vals?.isPackage ?? false
                    let size = Int64(vals?.fileSize ?? 0)
                    let mtime = vals?.contentModificationDate ?? now

                    if !isDir {
                        let isVerifiedAppleDouble: Bool = {
                            guard name.hasPrefix("._"), !CloudGuard.isDatalessOrSymlinkTargetDataless(item) else { return false }
                            var st = stat()
                            guard lstat(item.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
                            let fd = Darwin.open(item.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                            guard fd >= 0 else { return false }
                            defer { Darwin.close(fd) }
                            var magic = [UInt8](repeating: 0, count: 4)
                            let n = Darwin.read(fd, &magic, 4)
                            return n == 4 && magic[0] == 0x00 && magic[1] == 0x05 && magic[2] == 0x16 && magic[3] == 0x07
                        }()
                        if name == ".DS_Store" || isVerifiedAppleDouble || name == "Thumbs.db" || name == "desktop.ini" {
                            results.append(JunkCandidate(
                                url: item,
                                category: .systemCruft,
                                confidence: .high,
                                sizeBytes: size,
                                reason: L("系统自动生成的目录元数据缓存，删除完全安全", "System-generated folder metadata cache; safe to remove")
                            ))
                            return
                        }

                        let ext = item.pathExtension.lowercased()
                        if (ext == "dmg" || ext == "pkg") && mtime < thirtyDaysAgo {
                            results.append(JunkCandidate(
                                url: item,
                                category: .oldInstallers,
                                confidence: .medium,
                                sizeBytes: size,
                                reason: L("超过 30 天未修改的安装包，安装完成后通常可安全清理", "Installer package untouched for 30+ days; usually safe to remove")
                            ))
                            return
                        }

                        if ext == "log" && size > 5 * 1024 * 1024 && mtime < thirtyDaysAgo {
                            results.append(JunkCandidate(
                                url: item,
                                category: .appLogs,
                                confidence: .high,
                                sizeBytes: size,
                                reason: L("超过 30 天且大于 5MB 的历史日志文件", "Historical log file older than 30 days and larger than 5 MB")
                            ))
                            return
                        }
                    } else if !isPkg {
                        if cacheDirNames.contains(name) {
                            let bytes = directoryLocalBytes(item)
                            results.append(JunkCandidate(
                                url: item,
                                category: .buildCaches,
                                confidence: .high,
                                sizeBytes: bytes,
                                reason: L("可自动重建的开发/脚本临时缓存目录", "Auto-regenerated dev/script temporary cache directory")
                            ))
                            return
                        }
                        if name == "node_modules" {
                            let nmCache = item.appendingPathComponent(".cache")
                            if fm.fileExists(atPath: nmCache.path) {
                                results.append(JunkCandidate(
                                    url: nmCache,
                                    category: .buildCaches,
                                    confidence: .high,
                                    sizeBytes: directoryLocalBytes(nmCache),
                                    reason: L("node_modules/.cache 可安全重建缓存", "node_modules/.cache regenerable cache")
                                ))
                            }
                            return
                        }
                        if skipWalkDirs.contains(name) { return }
                        subdirToWalk = item
                    }
                }
                if let sub = subdirToWalk {
                    walk(sub, depth: depth + 1)
                }
            }
        }

        walk(rootURL, depth: 0)
        return results.sorted {
            if $0.confidence != $1.confidence { return $0.confidence == .high }
            return $0.sizeBytes > $1.sizeBytes
        }
    }

    /// 一键扫描 macOS 常见高把握安全垃圾区（Xcode DerivedData、Downloads 旧安装包、用户旧日志）
    public func scanSystemCommonJunk() -> [JunkCandidate] {
        var results: [JunkCandidate] = []
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fm = FileManager.default

        // 1. Xcode DerivedData 子项目
        let derived = home.appendingPathComponent("Library/Developer/Xcode/DerivedData")
        if let children = try? fm.contentsOfDirectory(at: derived, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for child in children {
                var cSt = stat()
                guard lstat(child.path, &cSt) == 0, (cSt.st_mode & S_IFMT) != S_IFLNK else { continue }
                guard !CloudGuard.isDatalessOrSymlinkTargetDataless(child) else { continue }
                let bytes = directoryLocalBytes(child)
                results.append(JunkCandidate(
                    url: child,
                    category: .buildCaches,
                    confidence: .high,
                    sizeBytes: bytes,
                    reason: L("Xcode 编译中间产物 (DerivedData)，删除后下次编译自动重建", "Xcode build intermediates (DerivedData); rebuilt on next build")
                ))
            }
        }

        // 2. Downloads 过期 .dmg/.pkg 与 .DS_Store
        let downloads = home.appendingPathComponent("Downloads")
        if fm.fileExists(atPath: downloads.path) {
            results.append(contentsOf: scanDirectory(downloads, maxDepth: 2))
        }

        // 3. ~/Library/Logs 超过 30 天的旧日志
        let logs = home.appendingPathComponent("Library/Logs")
        if fm.fileExists(atPath: logs.path) {
            results.append(contentsOf: scanDirectory(logs, maxDepth: 2).filter { $0.category == .appLogs })
        }

        return results.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    /// 安全移入废纸篓（接入 FileOperationQueue 撤销栈，支持 ⌘Z 恢复）
    public func moveToTrash(urls: [URL]) -> (trashedCount: Int, freedBytes: Int64, errors: [String]) {
        var sizesByPath: [String: Int64] = [:]
        var existing: [URL] = []
        for u in urls {
            var st = stat()
            guard lstat(u.path, &st) == 0 else {
                unmarkItem(url: u)
                continue
            }
            let isDir = ((st.st_mode & S_IFMT) == S_IFDIR)
            if isDir {
                let detailed = PackageSizeCache.shared.computeDirectorySizeDetailed(for: u)
                sizesByPath[u.standardizedFileURL.path] = detailed?.physical ?? CloudGuard.localAllocatedBytes(for: u)
            } else {
                sizesByPath[u.standardizedFileURL.path] = CloudGuard.localAllocatedBytes(for: u)
            }
            existing.append(u)
        }
        guard !existing.isEmpty else { return (0, 0, []) }
        let res = FileOperationQueue.shared.trashItemsBestEffort(existing)
        var freed: Int64 = 0
        for u in res.trashedOriginals {
            freed += sizesByPath[u.standardizedFileURL.path] ?? 0
            unmarkItem(url: u)
        }
        return (res.trashedOriginals.count, freed, res.errors)
    }

    // MARK: - Scheduled / Manual Cleanup Tagging Registry
    public func markItem(url: URL, note: String = "", dueDate: Date? = nil) {
        let stdPath = url.standardizedFileURL.path
        lock.lock()
        markedItems.removeAll { $0.path == stdPath }
        markedItems.insert(ScheduledCleanupItem(path: stdPath, note: note, markedAt: Date(), dueDate: dueDate), at: 0)
        lock.unlock()
        saveToDisk()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: JunkCleanerService.markedItemsDidChangeNotification, object: nil)
        }
    }

    public func unmarkItem(url: URL) {
        let stdPath = url.standardizedFileURL.path
        lock.lock()
        let before = markedItems.count
        markedItems.removeAll { $0.path == stdPath }
        let changed = markedItems.count != before
        lock.unlock()
        if changed {
            saveToDisk()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: JunkCleanerService.markedItemsDidChangeNotification, object: nil)
            }
        }
    }

    public func isMarked(url: URL) -> ScheduledCleanupItem? {
        let stdPath = url.standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        return markedItems.first { $0.path == stdPath }
    }

    public func batchMigratePaths(_ pairs: [(from: URL, to: URL)]) {
        let normPairs: [(oldKey: String, newKey: String)] = pairs.compactMap { pair in
            let o = pair.from.standardizedFileURL.path
            let n = pair.to.standardizedFileURL.path
            return o == n ? nil : (o, n)
        }
        guard !normPairs.isEmpty else { return }
        lock.lock()
        var changed = false
        var updated: [ScheduledCleanupItem] = []
        updated.reserveCapacity(markedItems.count)
        for item in markedItems {
            var remappedPath: String? = nil
            for p in normPairs {
                if item.path == p.oldKey {
                    remappedPath = p.newKey
                    break
                }
                let prefix = p.oldKey + "/"
                if item.path.hasPrefix(prefix) {
                    remappedPath = p.newKey + "/" + String(item.path.dropFirst(prefix.count))
                    break
                }
            }
            if let newPath = remappedPath {
                changed = true
                if !FileRatingStore.isHiddenSystemStagingURL(URL(fileURLWithPath: newPath)) {
                    updated.append(ScheduledCleanupItem(path: newPath, note: item.note, markedAt: item.markedAt, dueDate: item.dueDate))
                }
            } else {
                updated.append(item)
            }
        }
        if changed { markedItems = updated }
        lock.unlock()
        if changed {
            saveToDisk()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: JunkCleanerService.markedItemsDidChangeNotification, object: nil)
            }
        }
    }

    public func purge(forDeletedURLs urls: [URL]) {
        guard !urls.isEmpty else { return }
        let targets = urls.map { $0.standardizedFileURL.path }
        lock.lock()
        let before = markedItems.count
        markedItems.removeAll { item in
            targets.contains { t in
                item.path == t || item.path.hasPrefix(t.hasSuffix("/") ? t : t + "/")
            }
        }
        let changed = markedItems.count != before
        lock.unlock()
        if changed {
            saveToDisk()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: JunkCleanerService.markedItemsDidChangeNotification, object: nil)
            }
        }
    }

    public func allMarkedItems() -> [ScheduledCleanupItem] {
        lock.lock()
        defer { lock.unlock() }
        return markedItems
    }

    public func dueItems(asOf now: Date = Date()) -> [ScheduledCleanupItem] {
        allMarkedItems().filter { $0.isDue(asOf: now) && $0.existsOnDisk }
    }

    private func directoryLocalBytes(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: []) else {
            return 0
        }
        var sum: Int64 = 0
        for case let f as URL in en {
            if CloudGuard.isDatalessOrSymlinkTargetDataless(f) { continue }
            sum += CloudGuard.localAllocatedBytes(for: f)
        }
        return sum
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([ScheduledCleanupItem].self, from: data) else { return }
        lock.lock()
        markedItems = decoded
        lock.unlock()
    }

    private func saveToDisk() {
        lock.lock()
        saveRevision += 1
        let rev = saveRevision
        let copy = markedItems
        lock.unlock()
        ioQueue.sync {
            guard rev > self.lastWrittenRevision else { return }
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(copy) {
                try? PrismAtomicFileWriter.write0600(data, to: self.storageURL)
                self.lastWrittenRevision = rev
            }
        }
    }
}
