import Foundation
import Darwin

/// Thread-safe persistent 1–5 star rating store for Prism.
/// Stores ratings in `~/Library/Application Support/Prism/ratings.json` (`0o600` atomic write)
/// and mirrors an extended attribute (`com.nickel9740.prism.rating`) on local files.
/// On cache miss, transparently reads back the xattr (for files moved/renamed externally or across volumes)
/// and lazily backfills `ratings.json` without touching cloud placeholders (`SF_DATALESS`).
/// All disk writes serialize onto `persistQueue` with monotonic revision guards, and all notifications
/// dispatch asynchronously on `DispatchQueue.main` to prevent background-thread AppKit UI deadlocks.
public final class FileRatingStore: @unchecked Sendable {
    public static let shared = FileRatingStore()

    public static let didChangeNotification = Notification.Name("PrismFileRatingStoreDidChange")
    public static let xattrKey = "com.nickel9740.prism.rating"

    private let lock = NSLock()
    private var ratingsByPath: [String: Int] = [:]
    private let storeURL: URL
    private let persistQueue = DispatchQueue(label: "com.nickel9740.prism.ratingstore.persist", qos: .utility)
    private var pendingPersistWorkItem: DispatchWorkItem?
    private var persistRevision: UInt64 = 0
    private var lastWrittenRevision: UInt64 = 0

    public init(storeURL: URL? = nil) {
        if let customURL = storeURL {
            self.storeURL = customURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.storeURL = appSupport
                .appendingPathComponent("Prism", isDirectory: true)
                .appendingPathComponent("ratings.json")
        }
        loadFromDisk()
    }

    private func normalizedPath(for url: URL) -> String {
        url.standardizedFileURL.path
    }

    /// True if `url` resides inside Trash or an internal replace-undo staging folder (`PrismReplaceUndo_*`),
    /// meaning its rating is preserved for undo/restore but hidden from normal star-rating queries & counts.
    public static func isHiddenSystemStagingURL(_ url: URL) -> Bool {
        if FileOperationQueue.isInsideTrash(url) { return true }
        let path = url.standardizedFileURL.path
        return path.contains("/PrismReplaceUndo_")
    }

    private func postDidChangeNotification() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return
        }
        var sanitized: [String: Int] = [:]
        for (path, stars) in decoded where (1...5).contains(stars) {
            sanitized[path] = stars
        }
        ratingsByPath = sanitized
    }

    /// Snapshots state under `lock` (already held by caller) and returns `(snapshot, rev)` for serialized IO outside `lock`.
    private func bumpRevisionLocked() -> ([String: Int], UInt64) {
        pendingPersistWorkItem?.cancel()
        pendingPersistWorkItem = nil
        persistRevision += 1
        return (ratingsByPath, persistRevision)
    }

    private func persistSerialized(snapshot: [String: Int], revision: UInt64, sync: Bool) {
        let block = { [weak self] in
            guard let self else { return }
            guard revision > self.lastWrittenRevision else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(snapshot) {
                try? PrismAtomicFileWriter.write0600(data, to: self.storeURL)
                self.lastWrittenRevision = revision
            }
        }
        if sync {
            persistQueue.sync(execute: block)
        } else {
            persistQueue.async(execute: block)
        }
    }

    private func scheduleDebouncedPersistLocked() {
        pendingPersistWorkItem?.cancel()
        persistRevision += 1
        let targetRev = persistRevision
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let snapshot = self.ratingsByPath
            let currentRev = self.persistRevision
            self.pendingPersistWorkItem = nil
            self.lock.unlock()
            guard currentRev >= targetRev, currentRev > self.lastWrittenRevision else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(snapshot) {
                try? PrismAtomicFileWriter.write0600(data, to: self.storeURL)
                self.lastWrittenRevision = currentRev
            }
        }
        pendingPersistWorkItem = work
        persistQueue.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// Reads the `com.nickel9740.prism.rating` xattr without following symlinks or materializing cloud placeholders.
    public static func readXattrRating(for url: URL) -> Int? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        return readXattrRating(atPath: url.standardizedFileURL.path)
    }

    private static func readXattrRating(atPath path: String) -> Int? {
        var buf = [UInt8](repeating: 0, count: 16)
        let len = getxattr(path, xattrKey, &buf, buf.count, 0, XATTR_NOFOLLOW)
        guard len > 0, len <= buf.count else { return nil }
        guard let str = String(bytes: buf[0..<len], encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let val = Int(str),
              (1...5).contains(val) else {
            return nil
        }
        return val
    }

    private static func writeXattrRating(_ stars: Int, for url: URL) {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return }
        let path = url.standardizedFileURL.path
        if stars == 0 {
            _ = removexattr(path, xattrKey, XATTR_NOFOLLOW)
        } else {
            let bytes = Array("\(stars)".utf8)
            _ = setxattr(path, xattrKey, bytes, bytes.count, 0, XATTR_NOFOLLOW)
        }
    }

    /// O(1) 纯内存星级查询（零磁盘 syscall，专供目录枚举热路径 `FileItem.from(url:)` 使用）
    public func cachedRating(for url: URL) -> Int {
        let key = normalizedPath(for: url)
        lock.lock()
        let cached = ratingsByPath[key] ?? 0
        lock.unlock()
        return cached
    }

    /// Returns the star rating (0 = unrated, 1...5 = rated) for a file URL.
    /// Checks the in-memory/JSON cache first; on miss, falls back to the file's xattr
    /// and lazily backfills the cache so ratings survive external moves, renames, and cross-disk transfers.
    public func rating(for url: URL) -> Int {
        let key = normalizedPath(for: url)
        lock.lock()
        let cached = ratingsByPath[key]
        lock.unlock()
        if let cached { return cached }

        // Fallback to xattr on local non-dataless files (recovers ratings after moves/renames/cross-volume transfers)
        if let xattrStars = Self.readXattrRating(for: url) {
            if !Self.isHiddenSystemStagingURL(url) {
                lock.lock()
                if ratingsByPath[key] == nil {
                    ratingsByPath[key] = xattrStars
                    scheduleDebouncedPersistLocked()
                }
                lock.unlock()
            }
            return xattrStars
        }
        return 0
    }

    /// Sets a 0–5 star rating for a URL (0 clears the rating).
    @discardableResult
    public func setRating(_ stars: Int, for url: URL) -> Int {
        let clamped = max(0, min(5, stars))
        let key = normalizedPath(for: url)

        lock.lock()
        if clamped == 0 {
            ratingsByPath.removeValue(forKey: key)
        } else {
            ratingsByPath[key] = clamped
        }
        let (snapshot, rev) = bumpRevisionLocked()
        lock.unlock()

        Self.writeXattrRating(clamped, for: url)
        persistSerialized(snapshot: snapshot, revision: rev, sync: true)
        postDidChangeNotification()
        return clamped
    }

    /// Batch sets rating for multiple URLs in one atomic save + single notification.
    public func setRating(_ stars: Int, for urls: [URL]) {
        guard !urls.isEmpty else { return }
        let clamped = max(0, min(5, stars))

        lock.lock()
        for url in urls {
            let key = normalizedPath(for: url)
            if clamped == 0 {
                ratingsByPath.removeValue(forKey: key)
            } else {
                ratingsByPath[key] = clamped
            }
        }
        let (snapshot, rev) = bumpRevisionLocked()
        lock.unlock()

        for url in urls {
            Self.writeXattrRating(clamped, for: url)
        }
        persistSerialized(snapshot: snapshot, revision: rev, sync: true)
        postDidChangeNotification()
    }

    /// Migrates stored star ratings when a file or directory is moved or renamed (exact path + all descendants).
    /// Also mirrors the xattr onto the destination for cross-volume moves onto filesystems that may drop xattrs.
    public func migratePath(from oldURL: URL, to newURL: URL) {
        batchMigratePaths([(from: oldURL, to: newURL)])
    }

    /// Atomically migrates multiple moved/renamed paths (safe for cyclic renames like A <-> B and parent directory moves).
    public func batchMigratePaths(_ pairs: [(from: URL, to: URL)]) {
        let normalizedPairs: [(oldKey: String, newKey: String, newURL: URL)] = pairs.compactMap { pair in
            let oldKey = normalizedPath(for: pair.from)
            let newKey = normalizedPath(for: pair.to)
            guard oldKey != newKey else { return nil }
            return (oldKey, newKey, pair.to)
        }
        guard !normalizedPairs.isEmpty else { return }

        var keysToRemove: Set<String> = []
        var entriesToAdd: [(path: String, stars: Int)] = []
        var snapshotToPersist: [String: Int]?
        var revToPersist: UInt64 = 0
        var unmatchedForXattr: [(newKey: String, newURL: URL)] = []

        lock.lock()
        let snapshot = ratingsByPath
        for item in normalizedPairs {
            var matchedExact = false
            if let exactStars = snapshot[item.oldKey] {
                matchedExact = true
                keysToRemove.insert(item.oldKey)
                entriesToAdd.append((item.newKey, exactStars))
            }
            let prefix = item.oldKey + "/"
            for (existingPath, stars) in snapshot where existingPath.hasPrefix(prefix) {
                keysToRemove.insert(existingPath)
                let rel = String(existingPath.dropFirst(prefix.count))
                let remapped = item.newKey + "/" + rel
                entriesToAdd.append((remapped, stars))
            }
            if !matchedExact {
                unmatchedForXattr.append((item.newKey, item.newURL))
            }
        }
        lock.unlock()

        // 在锁外执行磁盘 xattr 回查，避免慢速网络盘/外置盘阻塞主线程读取星级
        var xattrRecovered: [(path: String, stars: Int)] = []
        for item in unmatchedForXattr {
            if let xattrStars = Self.readXattrRating(for: item.newURL) {
                xattrRecovered.append((item.newKey, xattrStars))
            }
        }

        let hasCandidates = !keysToRemove.isEmpty || !entriesToAdd.isEmpty || !xattrRecovered.isEmpty
        var appliedEntries: [(path: String, stars: Int)] = []
        if hasCandidates {
            lock.lock()
            var didMutate = false
            for k in keysToRemove {
                if ratingsByPath.removeValue(forKey: k) != nil { didMutate = true }
            }
            for entry in entriesToAdd {
                ratingsByPath[entry.path] = entry.stars
                appliedEntries.append(entry)
                didMutate = true
            }
            // 仅当目标路径尚未被并发 setRating 写入时才回填 xattr，避免覆盖更新值
            for entry in xattrRecovered where ratingsByPath[entry.path] == nil {
                ratingsByPath[entry.path] = entry.stars
                appliedEntries.append(entry)
                didMutate = true
            }
            if didMutate {
                let (snap, rev) = bumpRevisionLocked()
                snapshotToPersist = snap
                revToPersist = rev
            }
            lock.unlock()

            if let snap = snapshotToPersist {
                // Ensure destination xattr is present (critical for cross-volume moves to non-APFS filesystems)
                for entry in appliedEntries {
                    let dstURL = URL(fileURLWithPath: entry.path)
                    if Self.readXattrRating(for: dstURL) != entry.stars {
                        Self.writeXattrRating(entry.stars, for: dstURL)
                    }
                }
                persistSerialized(snapshot: snap, revision: revToPersist, sync: true)
                postDidChangeNotification()
            }
        }
    }

    /// Copies stored star ratings when a file or directory is duplicated/copied (exact path + all descendants).
    public func copyRating(from srcURL: URL, to dstURL: URL) {
        let srcKey = normalizedPath(for: srcURL)
        let dstKey = normalizedPath(for: dstURL)
        guard srcKey != dstKey else { return }

        var entriesToAdd: [(path: String, stars: Int)] = []
        var snapshotToPersist: [String: Int]?
        var revToPersist: UInt64 = 0

        lock.lock()
        let snapshot = ratingsByPath
        var matchedExact = false
        if let exactStars = snapshot[srcKey] {
            matchedExact = true
            entriesToAdd.append((dstKey, exactStars))
        }
        let prefix = srcKey + "/"
        for (existingPath, stars) in snapshot where existingPath.hasPrefix(prefix) {
            let rel = String(existingPath.dropFirst(prefix.count))
            entriesToAdd.append((dstKey + "/" + rel, stars))
        }
        lock.unlock()

        var xattrRecovered: (path: String, stars: Int)?
        if !matchedExact, let xattrStars = Self.readXattrRating(for: dstURL) ?? Self.readXattrRating(for: srcURL) {
            xattrRecovered = (dstKey, xattrStars)
        }

        var appliedEntries: [(path: String, stars: Int)] = []
        if !entriesToAdd.isEmpty || xattrRecovered != nil {
            lock.lock()
            for entry in entriesToAdd {
                ratingsByPath[entry.path] = entry.stars
                appliedEntries.append(entry)
            }
            if let rec = xattrRecovered, ratingsByPath[rec.path] == nil {
                ratingsByPath[rec.path] = rec.stars
                appliedEntries.append(rec)
            }
            if !appliedEntries.isEmpty {
                let (snap, rev) = bumpRevisionLocked()
                snapshotToPersist = snap
                revToPersist = rev
            }
            lock.unlock()
        }

        if let snap = snapshotToPersist {
            for entry in appliedEntries {
                let targetURL = URL(fileURLWithPath: entry.path)
                if Self.readXattrRating(for: targetURL) != entry.stars {
                    Self.writeXattrRating(entry.stars, for: targetURL)
                }
            }
            persistSerialized(snapshot: snap, revision: revToPersist, sync: true)
            postDidChangeNotification()
        }
    }

    /// Returns all rated file URLs with rating >= minRating (or exact match if exactMatch == true)
    /// that still exist on disk and are not inside Trash or internal replace-undo staging directories.
    public func ratedURLs(minRating: Int, exactMatch: Bool = false) -> [URL] {
        lock.lock()
        let snapshot = ratingsByPath
        lock.unlock()

        let fm = FileManager.default
        let filtered: [(URL, Int)] = snapshot.compactMap { (path, stars) in
            let matches = exactMatch ? (stars == minRating) : (stars >= minRating)
            guard matches, fm.fileExists(atPath: path) else { return nil }
            let url = URL(fileURLWithPath: path)
            guard !Self.isHiddenSystemStagingURL(url) else { return nil }
            return (url, stars)
        }
        return filtered
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.lastPathComponent.localizedStandardCompare(rhs.0.lastPathComponent) == .orderedAscending
            }
            .map(\.0)
    }

    /// Returns count of rated files with rating >= minRating (or exact), matching `ratedURLs` exactly.
    public func count(minRating: Int, exactMatch: Bool = false) -> Int {
        lock.lock()
        let snapshot = ratingsByPath
        lock.unlock()
        let fm = FileManager.default
        var total = 0
        for (path, stars) in snapshot {
            if exactMatch ? (stars == minRating) : (stars >= minRating) {
                guard fm.fileExists(atPath: path) else { continue }
                if Self.isHiddenSystemStagingURL(URL(fileURLWithPath: path)) { continue }
                total += 1
            }
        }
        return total
    }

    /// Permanently removes star-rating index entries when files or directories are
    /// truly permanently deleted (e.g. Option+Cmd+Delete or Empty Trash).
    /// Moving items to Trash must NOT call this — trashed items keep their xattr &
    /// migrated Trash-path entry (hidden from normal queries) so Put Back / Cmd+Z restores them.
    public func purgeRatings(forDeletedURLs urls: [URL]) {
        guard !urls.isEmpty else { return }
        let normalizedTargets = urls.map { normalizedPath(for: $0) }
        var changed = false
        var snapshotToPersist: [String: Int]?
        var revToPersist: UInt64 = 0

        lock.lock()
        for target in normalizedTargets {
            if ratingsByPath.removeValue(forKey: target) != nil {
                changed = true
            }
            let prefix = target.hasSuffix("/") ? target : target + "/"
            let childKeys = ratingsByPath.keys.filter { $0.hasPrefix(prefix) }
            for key in childKeys {
                ratingsByPath.removeValue(forKey: key)
                changed = true
            }
        }
        if changed {
            let (snap, rev) = bumpRevisionLocked()
            snapshotToPersist = snap
            revToPersist = rev
        }
        lock.unlock()

        if changed {
            if let snap = snapshotToPersist {
                persistSerialized(snapshot: snap, revision: revToPersist, sync: true)
            }
            postDidChangeNotification()
        }
    }

    /// Formats a star rating as a compact star string (e.g., "★★★").
    public static func starsString(for rating: Int) -> String {
        guard rating > 0 else { return "" }
        return String(repeating: "★", count: min(5, rating))
    }

    /// Localized human-readable label for a star rating.
    public static func label(for rating: Int) -> String {
        switch rating {
        case 5: return L("★★★★★ 极佳", "★★★★★ Excellent")
        case 4: return L("★★★★ 很好", "★★★★ Good")
        case 3: return L("★★★ 良好", "★★★ Average")
        case 2: return L("★★ 一般", "★★ Fair")
        case 1: return L("★ 糟糕", "★ Poor")
        default: return L("未评级", "Unrated")
        }
    }
}
