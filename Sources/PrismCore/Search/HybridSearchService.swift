import Foundation
import SQLite3
import CoreServices

private let SQLITE_TRANSIENT_HYBRID = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct EverythingHit: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let size: Int64

    public var url: URL { URL(fileURLWithPath: path) }

    public init(path: String, name: String, isDirectory: Bool, size: Int64) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
    }
}

/// 极速全路径索引引擎（SQLite Schema v2 归一化目录表 + 拆分 FTS5 trigram + 零写放大 UPSERT + FSEvents 实时增量监听）
/// 覆盖 Spotlight 未索引的外置卷（如外置高速硬盘）以及隐藏文件（.gitignore / .env）
public final class EverythingIndexService: @unchecked Sendable {
    public static let shared = EverythingIndexService()
    public static let currentSchemaVersion: Int32 = 2

    private let dbQueue = DispatchQueue(label: "com.nickel9740.prism.globalindex", qos: .utility)
    private var db: OpaquePointer?
    private let dbPath: String
    private var fsEventStream: FSEventStreamRef?
    private var watchedRoots: [String] = []
    private var dirIDCache: [String: Int64] = [:]
    private let autoIndexLock = NSLock()
    private var autoIndexedTimestamps: [String: Date] = [:]
    private var isAutoIndexing: Bool = false

    public static var defaultDatabaseURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches
            .appendingPathComponent("com.nickel9740.prism", isDirectory: true)
            .appendingPathComponent("PrismEverythingIndex.sqlite")
    }

    public init(customDBPath: String? = nil) {
        if let customDBPath {
            self.dbPath = customDBPath
        } else {
            let defaultURL = Self.defaultDatabaseURL
            try? FileManager.default.createDirectory(at: defaultURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            self.dbPath = defaultURL.path
        }
        dbQueue.sync { openAndInit() }
    }

    deinit {
        stopWatching()
        dbQueue.sync {
            if let db { sqlite3_close(db) }
        }
    }

    public var schemaVersion: Int32 {
        dbQueue.sync { queryUserVersion() }
    }

    public var databaseFileSizeBytes: Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: dbPath)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func openAndInit() {
        let dir = (dbPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbPath, &db, flags, nil) != SQLITE_OK {
            if let db { sqlite3_close(db) }
            self.db = nil
            try? FileManager.default.removeItem(atPath: dbPath)
            try? FileManager.default.removeItem(atPath: dbPath + "-wal")
            try? FileManager.default.removeItem(atPath: dbPath + "-shm")
            guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK else { return }
        }
        if let db { sqlite3_busy_timeout(db, 3000) }
        exec("PRAGMA journal_mode = WAL;")
        exec("PRAGMA wal_autocheckpoint = 2000;")
        exec("PRAGMA synchronous = NORMAL;")
        exec("PRAGMA cache_size = -2000;") // 严格限制 SQLite 页缓存 ≤ 2MB
        exec("PRAGMA temp_store = MEMORY;")
        exec("PRAGMA secure_delete = ON;")
        CloudGuard.hardenPrivateSQLitePermissions(dbPath: dbPath)

        let version = queryUserVersion()
        let hasLegacyTable = tableExists("files_v1_legacy")
        if hasLegacyTable && (version < Self.currentSchemaVersion || tableRowCount("files") == 0) {
            migrateV1ToV2(resumeFromLegacy: true)
        } else if version < Self.currentSchemaVersion {
            if tableHasColumn(table: "files", column: "path") {
                migrateV1ToV2(resumeFromLegacy: false)
            } else {
                createV2Schema()
                exec("PRAGMA user_version = \(Self.currentSchemaVersion);")
            }
        } else {
            createV2Schema()
        }
        // Re-harden permissions after schema creation / migration creates -wal and -shm sidecars
        CloudGuard.hardenPrivateSQLitePermissions(dbPath: dbPath)
    }

    private func queryUserVersion() -> Int32 {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    private func tableExists(_ name: String) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, SQLITE_TRANSIENT_HYBRID)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func tableRowCount(_ table: String) -> Int {
        guard let db, tableExists(table) else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table);", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    private func tableHasColumn(table: String, column: String) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cName = sqlite3_column_text(stmt, 1), String(cString: cName) == column {
                return true
            }
        }
        return false
    }

    @discardableResult
    private func createV2Tables() -> Bool {
        execChecked("""
            CREATE TABLE IF NOT EXISTS dirs (
                id INTEGER PRIMARY KEY,
                path TEXT NOT NULL UNIQUE
            );
            CREATE TABLE IF NOT EXISTS files (
                id INTEGER PRIMARY KEY,
                parent_id INTEGER NOT NULL,
                name TEXT NOT NULL,
                ext TEXT NOT NULL,
                is_dir INTEGER NOT NULL,
                size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                UNIQUE(parent_id, name)
            );
            CREATE INDEX IF NOT EXISTS idx_files_ext ON files(ext) WHERE ext != '';
            CREATE INDEX IF NOT EXISTS idx_files_name_nocase ON files(name COLLATE NOCASE);
        """)
    }

    @discardableResult
    private func createV2FTSAndTriggers() -> Bool {
        execChecked("""
            CREATE VIRTUAL TABLE IF NOT EXISTS files_fts USING fts5(
                name,
                content='files',
                content_rowid='id',
                tokenize='trigram',
                columnsize=0
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS dirs_fts USING fts5(
                path,
                content='dirs',
                content_rowid='id',
                tokenize='trigram',
                columnsize=0
            );
            CREATE TRIGGER IF NOT EXISTS dirs_ai AFTER INSERT ON dirs BEGIN
                INSERT INTO dirs_fts(rowid, path) VALUES (new.id, new.path);
            END;
            CREATE TRIGGER IF NOT EXISTS dirs_ad AFTER DELETE ON dirs BEGIN
                INSERT INTO dirs_fts(dirs_fts, rowid, path) VALUES('delete', old.id, old.path);
            END;
            CREATE TRIGGER IF NOT EXISTS dirs_au AFTER UPDATE ON dirs WHEN old.path != new.path BEGIN
                INSERT INTO dirs_fts(dirs_fts, rowid, path) VALUES('delete', old.id, old.path);
                INSERT INTO dirs_fts(rowid, path) VALUES (new.id, new.path);
            END;
            CREATE TRIGGER IF NOT EXISTS files_ai AFTER INSERT ON files BEGIN
                INSERT INTO files_fts(rowid, name) VALUES (new.id, new.name);
            END;
            CREATE TRIGGER IF NOT EXISTS files_ad AFTER DELETE ON files BEGIN
                INSERT INTO files_fts(files_fts, rowid, name) VALUES('delete', old.id, old.name);
            END;
            CREATE TRIGGER IF NOT EXISTS files_au AFTER UPDATE ON files WHEN old.name != new.name BEGIN
                INSERT INTO files_fts(files_fts, rowid, name) VALUES('delete', old.id, old.name);
                INSERT INTO files_fts(rowid, name) VALUES (new.id, new.name);
            END;
        """)
    }

    private func createV2Schema() {
        createV2Tables()
        createV2FTSAndTriggers()
    }

    /// 无损自动将旧版 v1 宽表（全路径 FTS5，~1.5KB/行）在线压缩迁移至 v2 归一化目录架构（~100-170B/行）并执行 VACUUM 回收磁盘空间
    /// 全流程原子化包裹在单次 BEGIN IMMEDIATE 事务中，任意步骤失败立即 ROLLBACK 保留源表；并支持从残留 files_v1_legacy 自动续迁
    @discardableResult
    private func migrateV1ToV2(resumeFromLegacy: Bool = false) -> Bool {
        guard let db else { return false }
        dirIDCache.removeAll()
        guard execChecked("BEGIN IMMEDIATE;") else { return false }

        var ok = true
        ok = ok && execChecked("DROP TRIGGER IF EXISTS files_ai;")
        ok = ok && execChecked("DROP TRIGGER IF EXISTS files_ad;")
        ok = ok && execChecked("DROP TRIGGER IF EXISTS files_au;")
        ok = ok && execChecked("DROP TRIGGER IF EXISTS dirs_ai;")
        ok = ok && execChecked("DROP TRIGGER IF EXISTS dirs_ad;")
        ok = ok && execChecked("DROP TRIGGER IF EXISTS dirs_au;")
        ok = ok && execChecked("DROP TABLE IF EXISTS files_fts;")
        ok = ok && execChecked("DROP TABLE IF EXISTS dirs_fts;")
        ok = ok && execChecked("DROP INDEX IF EXISTS idx_files_name_lower;")
        ok = ok && execChecked("DROP INDEX IF EXISTS idx_files_ext;")
        ok = ok && execChecked("DROP INDEX IF EXISTS idx_files_name_nocase;")

        if resumeFromLegacy {
            ok = ok && execChecked("DROP TABLE IF EXISTS files;")
            ok = ok && execChecked("DROP TABLE IF EXISTS dirs;")
        } else {
            ok = ok && execChecked("DROP TABLE IF EXISTS files_v1_legacy;")
            ok = ok && execChecked("ALTER TABLE files RENAME TO files_v1_legacy;")
        }

        ok = ok && createV2Tables()

        var selectStmt: OpaquePointer?
        var insertDirStmt: OpaquePointer?
        var lookupDirStmt: OpaquePointer?
        var insertFileStmt: OpaquePointer?

        if ok {
            let p1 = sqlite3_prepare_v2(db, "SELECT path, name, ext, is_dir, size, mtime FROM files_v1_legacy;", -1, &selectStmt, nil)
            let p2 = sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO dirs (path) VALUES (?);", -1, &insertDirStmt, nil)
            let p3 = sqlite3_prepare_v2(db, "SELECT id FROM dirs WHERE path = ?;", -1, &lookupDirStmt, nil)
            let p4 = sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO files (parent_id, name, ext, is_dir, size, mtime) VALUES (?, ?, ?, ?, ?, ?);", -1, &insertFileStmt, nil)
            if p1 != SQLITE_OK || p2 != SQLITE_OK || p3 != SQLITE_OK || p4 != SQLITE_OK {
                ok = false
            }
        }

        if ok, let selectStmt, let insertDirStmt, let lookupDirStmt, let insertFileStmt {
            var selectRC: Int32 = SQLITE_ROW
            while true {
                selectRC = sqlite3_step(selectStmt)
                if selectRC != SQLITE_ROW { break }
                guard let cPath = sqlite3_column_text(selectStmt, 0) else { continue }
                let rawPath = String(cString: cPath)
                let split = Self.splitParentAndName(rawPath)
                guard !split.name.isEmpty else { continue }
                let name: String
                if let cName = sqlite3_column_text(selectStmt, 1) {
                    let existing = String(cString: cName)
                    name = existing.isEmpty ? split.name : existing
                } else {
                    name = split.name
                }
                let ext = sqlite3_column_text(selectStmt, 2).map { String(cString: $0) } ?? ""
                let isDir = sqlite3_column_int(selectStmt, 3)
                let size = sqlite3_column_int64(selectStmt, 4)
                let mtime = sqlite3_column_double(selectStmt, 5)

                guard let parentID = resolveDirIDLocked(
                    split.parent,
                    insertStmt: insertDirStmt,
                    lookupStmt: lookupDirStmt
                ) else {
                    ok = false
                    break
                }

                sqlite3_bind_int64(insertFileStmt, 1, parentID)
                sqlite3_bind_text(insertFileStmt, 2, name, -1, SQLITE_TRANSIENT_HYBRID)
                sqlite3_bind_text(insertFileStmt, 3, ext, -1, SQLITE_TRANSIENT_HYBRID)
                sqlite3_bind_int(insertFileStmt, 4, isDir)
                sqlite3_bind_int64(insertFileStmt, 5, size)
                sqlite3_bind_double(insertFileStmt, 6, mtime)
                let stepRC = sqlite3_step(insertFileStmt)
                sqlite3_reset(insertFileStmt)
                if stepRC != SQLITE_DONE {
                    ok = false
                    break
                }
            }
            if ok && selectRC != SQLITE_DONE {
                ok = false
            }
        }

        sqlite3_finalize(selectStmt)
        sqlite3_finalize(insertDirStmt)
        sqlite3_finalize(lookupDirStmt)
        sqlite3_finalize(insertFileStmt)

        if ok {
            ok = ok && execChecked("DROP TABLE IF EXISTS files_v1_legacy;")
            ok = ok && createV2FTSAndTriggers()
            ok = ok && execChecked("INSERT INTO files_fts(files_fts) VALUES('rebuild');")
            ok = ok && execChecked("INSERT INTO dirs_fts(dirs_fts) VALUES('rebuild');")
            ok = ok && execChecked("PRAGMA user_version = \(Self.currentSchemaVersion);")
            ok = ok && execChecked("COMMIT;")
        }

        if !ok {
            exec("ROLLBACK;")
            dirIDCache.removeAll()
            return false
        }

        // 迁移提交成功后，回收旧表 + 旧 FTS5 占用的数百 MB 物理磁盘页
        exec("VACUUM;")
        exec("PRAGMA wal_checkpoint(TRUNCATE);")
        exec("PRAGMA shrink_memory;")
        return true
    }

    @discardableResult
    private func execChecked(_ sql: String) -> Bool {
        guard let db else { return false }
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        if rc != SQLITE_OK {
            let errCode = sqlite3_errcode(db)
            if errCode == SQLITE_CORRUPT || errCode == SQLITE_NOTADB {
                sqlite3_close(db)
                self.db = nil
                try? FileManager.default.removeItem(atPath: dbPath)
                try? FileManager.default.removeItem(atPath: dbPath + "-wal")
                try? FileManager.default.removeItem(atPath: dbPath + "-shm")
            }
            return false
        }
        return true
    }

    private func exec(_ sql: String) {
        _ = execChecked(sql)
    }

    /// 统一解析真实规范路径（使用 POSIX realpath，与 FileManager.enumerator / FSEvents 保持 /private/var 一致，避免 Foundation resolvingSymlinksInPath 剥离 /private 前缀导致路径失配）
    internal static func canonicalRealPath(_ rawPath: String) -> String {
        let fm = FileManager.default
        var cur = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        var missingTail: [String] = []
        while cur != "/" && !fm.fileExists(atPath: cur) {
            let ns = cur as NSString
            missingTail.append(ns.lastPathComponent)
            let parent = ns.deletingLastPathComponent
            if parent.isEmpty || parent == cur { break }
            cur = parent
        }
        var out: String
        if let resolvedPtr = realpath(cur, nil) {
            out = String(cString: resolvedPtr)
            free(resolvedPtr)
        } else {
            out = cur
        }
        for comp in missingTail.reversed() {
            out = (out == "/") ? ("/" + comp) : (out + "/" + comp)
        }
        while out.count > 1 && out.hasSuffix("/") {
            out.removeLast()
        }
        return out
    }

    internal static func splitParentAndName(_ rawPath: String) -> (parent: String, name: String) {
        var trimmed = rawPath
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard trimmed != "/" else { return ("/", "") }
        let ns = trimmed as NSString
        let parent = ns.deletingLastPathComponent
        let name = ns.lastPathComponent
        return (parent.isEmpty ? "/" : parent, name)
    }

    private func resolveDirIDLocked(
        _ parentPath: String,
        insertStmt: OpaquePointer,
        lookupStmt: OpaquePointer
    ) -> Int64? {
        if let cached = dirIDCache[parentPath] {
            return cached
        }
        sqlite3_bind_text(insertStmt, 1, parentPath, -1, SQLITE_TRANSIENT_HYBRID)
        sqlite3_step(insertStmt)
        sqlite3_reset(insertStmt)

        sqlite3_bind_text(lookupStmt, 1, parentPath, -1, SQLITE_TRANSIENT_HYBRID)
        var resolved: Int64?
        if sqlite3_step(lookupStmt) == SQLITE_ROW {
            resolved = sqlite3_column_int64(lookupStmt, 0)
        }
        sqlite3_reset(lookupStmt)

        if let resolved {
            if dirIDCache.count >= 100_000 {
                dirIDCache.removeAll(keepingCapacity: true)
            }
            dirIDCache[parentPath] = resolved
        }
        return resolved
    }

    /// 低写入频率自动索引守卫：仅当目录（及其任意祖先目录）尚未被实时监听且超过冷却期（默认 5 分钟）时才触发一次后台增量扫描，避免频繁高写入伤 SSD
    @discardableResult
    public func indexDirectoryIfStale(
        _ rootURL: URL,
        cooldownSeconds: TimeInterval = 300,
        onCompleted: (@Sendable (Int, Int) -> Void)? = nil
    ) -> Bool {
        let canon = rootURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard !canon.isEmpty else { return false }
        let now = Date()

        // 先在短锁内检查状态与冷却期，绝不持 autoIndexLock 调用 dbQueue.sync（消除潜在锁序反转死锁）
        autoIndexLock.lock()
        if isAutoIndexing {
            autoIndexLock.unlock()
            return false
        }
        let coveredByCooldown = autoIndexedTimestamps.contains { (indexedRoot, ts) in
            let sameOrAncestor = (canon == indexedRoot) || canon.hasPrefix(indexedRoot == "/" ? "/" : indexedRoot + "/")
            return sameOrAncestor && now.timeIntervalSince(ts) < cooldownSeconds
        }
        if coveredByCooldown {
            autoIndexLock.unlock()
            return false
        }
        autoIndexLock.unlock()

        let coveredByWatch = dbQueue.sync {
            watchedRoots.contains { root in
                let std = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
                return canon == std || canon.hasPrefix(std == "/" ? "/" : std + "/")
            }
        }

        autoIndexLock.lock()
        if coveredByWatch {
            autoIndexedTimestamps[canon] = now
            autoIndexLock.unlock()
            return false
        }
        if isAutoIndexing {
            autoIndexLock.unlock()
            return false
        }
        isAutoIndexing = true
        autoIndexedTimestamps[canon] = now
        autoIndexLock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let added = self.indexDirectory(rootURL, maxItems: 250_000, includeHidden: true)
            let total = self.totalIndexedCount()
            self.autoIndexLock.lock()
            self.autoIndexedTimestamps[canon] = Date()
            self.isAutoIndexing = false
            self.autoIndexLock.unlock()
            onCompleted?(added, total)
        }
        return true
    }

    private static let upsertFileSQL = """
        INSERT INTO files (parent_id, name, ext, is_dir, size, mtime)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(parent_id, name) DO UPDATE SET
            ext = excluded.ext,
            is_dir = excluded.is_dir,
            size = excluded.size,
            mtime = excluded.mtime
        WHERE files.size != excluded.size
           OR ABS(files.mtime - excluded.mtime) > 0.0005
           OR files.is_dir != excluded.is_dir
           OR files.ext != excluded.ext;
    """

    /// 扫描指定根目录（含隐藏文件与无 Spotlight 卷）并写入 SQLite v2 归一化 FTS5 索引（未变动条目 0 磁盘写入，并自动剔除已删除幽灵行）
    @discardableResult
    public func indexDirectory(_ rootURL: URL, maxItems: Int = 250_000, includeHidden: Bool = true, startWatcher: Bool = true) -> Int {
        let stdRoot = URL(fileURLWithPath: Self.canonicalRealPath(rootURL.path), isDirectory: true)
        var batch: [(parent: String, name: String, ext: String, isDir: Int, size: Int64, mtime: Double)] = []
        batch.reserveCapacity(4096)
        var seenByParent: [String: Set<String>] = [:]

        let fm = FileManager.default
        let skipNames: Set<String> = [".git", "node_modules", ".Trash"]
        let skipSubpaths: [String] = ["/Library/Caches", "/Library/Logs"]
        let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]

        var totalIndexed = 0

        func flushBatch() {
            guard !batch.isEmpty else { return }
            let toWrite = batch
            batch.removeAll(keepingCapacity: true)
            dbQueue.sync {
                guard let db else { return }
                exec("BEGIN TRANSACTION;")
                var insertDirStmt: OpaquePointer?
                var lookupDirStmt: OpaquePointer?
                var upsertFileStmt: OpaquePointer?
                sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO dirs (path) VALUES (?);", -1, &insertDirStmt, nil)
                sqlite3_prepare_v2(db, "SELECT id FROM dirs WHERE path = ?;", -1, &lookupDirStmt, nil)
                sqlite3_prepare_v2(db, Self.upsertFileSQL, -1, &upsertFileStmt, nil)

                if let insertDirStmt, let lookupDirStmt, let upsertFileStmt {
                    for item in toWrite {
                        guard let parentID = resolveDirIDLocked(
                            item.parent,
                            insertStmt: insertDirStmt,
                            lookupStmt: lookupDirStmt
                        ) else { continue }
                        sqlite3_bind_int64(upsertFileStmt, 1, parentID)
                        sqlite3_bind_text(upsertFileStmt, 2, item.name, -1, SQLITE_TRANSIENT_HYBRID)
                        sqlite3_bind_text(upsertFileStmt, 3, item.ext, -1, SQLITE_TRANSIENT_HYBRID)
                        sqlite3_bind_int(upsertFileStmt, 4, Int32(item.isDir))
                        sqlite3_bind_int64(upsertFileStmt, 5, item.size)
                        sqlite3_bind_double(upsertFileStmt, 6, item.mtime)
                        sqlite3_step(upsertFileStmt)
                        sqlite3_reset(upsertFileStmt)
                    }
                }
                sqlite3_finalize(insertDirStmt)
                sqlite3_finalize(lookupDirStmt)
                sqlite3_finalize(upsertFileStmt)
                exec("COMMIT;")
            }
        }

        autoreleasepool {
            if let enumerator = fm.enumerator(
                at: stdRoot,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isPackageKey],
                options: options
            ) {
                for case let url as URL in enumerator {
                    if totalIndexed >= maxItems { break }
                    let name = url.lastPathComponent
                    let p = url.path
                    if skipNames.contains(name) || skipSubpaths.contains(where: { p.hasSuffix($0) }) {
                        enumerator.skipDescendants()
                        continue
                    }
                    let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isPackageKey])
                    let isDir = vals?.isDirectory ?? false
                    let isPkg = vals?.isPackage ?? false
                    if isPkg { enumerator.skipDescendants() }
                    let size = Int64(vals?.fileSize ?? 0)
                    let mtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
                    let ext = isDir && !isPkg ? "" : url.pathExtension.lowercased()
                    let split = Self.splitParentAndName(p)
                    guard !split.name.isEmpty else { continue }
                    seenByParent[split.parent, default: []].insert(split.name)
                    batch.append((split.parent, split.name, ext, isDir ? 1 : 0, size, mtime))
                    totalIndexed += 1
                    if batch.count >= 4000 {
                        flushBatch()
                    }
                }
            }
        }
        flushBatch()

        // 完整扫描（未触达 maxItems 上限）后自动清理当前子树下已删除的幽灵文件行与孤立空目录（无删除时 0 写入）
        if totalIndexed < maxItems {
            let rootPath = stdRoot.path
            let prefixPattern = rootPath == "/" ? "/%" : "\(Self.escapeSQLLike(rootPath))/%"
            dbQueue.sync {
                guard let db else { return }
                var staleFileIDs: [Int64] = []
                var checkStmt: OpaquePointer?
                if sqlite3_prepare_v2(
                    db,
                    "SELECT f.id, d.path, f.name FROM files f JOIN dirs d ON d.id = f.parent_id WHERE d.path = ? OR d.path LIKE ? ESCAPE '\\';",
                    -1,
                    &checkStmt,
                    nil
                ) == SQLITE_OK, let checkStmt {
                    sqlite3_bind_text(checkStmt, 1, rootPath, -1, SQLITE_TRANSIENT_HYBRID)
                    sqlite3_bind_text(checkStmt, 2, prefixPattern, -1, SQLITE_TRANSIENT_HYBRID)
                    while sqlite3_step(checkStmt) == SQLITE_ROW {
                        let fid = sqlite3_column_int64(checkStmt, 0)
                        guard let cDir = sqlite3_column_text(checkStmt, 1),
                              let cName = sqlite3_column_text(checkStmt, 2) else { continue }
                        let dPath = String(cString: cDir)
                        let fName = String(cString: cName)
                        if !(seenByParent[dPath]?.contains(fName) ?? false) {
                            staleFileIDs.append(fid)
                        }
                    }
                    sqlite3_finalize(checkStmt)
                }

                var orphanDirIDs: [(Int64, String)] = []
                var dirCheckStmt: OpaquePointer?
                if sqlite3_prepare_v2(
                    db,
                    "SELECT id, path FROM dirs WHERE path LIKE ? ESCAPE '\\';",
                    -1,
                    &dirCheckStmt,
                    nil
                ) == SQLITE_OK, let dirCheckStmt {
                    sqlite3_bind_text(dirCheckStmt, 1, prefixPattern, -1, SQLITE_TRANSIENT_HYBRID)
                    while sqlite3_step(dirCheckStmt) == SQLITE_ROW {
                        let did = sqlite3_column_int64(dirCheckStmt, 0)
                        guard let cPath = sqlite3_column_text(dirCheckStmt, 1) else { continue }
                        let dPath = String(cString: cPath)
                        if seenByParent[dPath] == nil && !fm.fileExists(atPath: dPath) {
                            orphanDirIDs.append((did, dPath))
                        }
                    }
                    sqlite3_finalize(dirCheckStmt)
                }

                if !staleFileIDs.isEmpty || !orphanDirIDs.isEmpty {
                    exec("BEGIN TRANSACTION;")
                    if !staleFileIDs.isEmpty {
                        var delFileStmt: OpaquePointer?
                        if sqlite3_prepare_v2(db, "DELETE FROM files WHERE id = ?;", -1, &delFileStmt, nil) == SQLITE_OK, let delFileStmt {
                            for fid in staleFileIDs {
                                sqlite3_bind_int64(delFileStmt, 1, fid)
                                sqlite3_step(delFileStmt)
                                sqlite3_reset(delFileStmt)
                            }
                            sqlite3_finalize(delFileStmt)
                        }
                    }
                    if !orphanDirIDs.isEmpty {
                        var delDirStmt: OpaquePointer?
                        if sqlite3_prepare_v2(db, "DELETE FROM dirs WHERE id = ?;", -1, &delDirStmt, nil) == SQLITE_OK, let delDirStmt {
                            for (did, dPath) in orphanDirIDs {
                                sqlite3_bind_int64(delDirStmt, 1, did)
                                sqlite3_step(delDirStmt)
                                sqlite3_reset(delDirStmt)
                                dirIDCache.removeValue(forKey: dPath)
                            }
                            sqlite3_finalize(delDirStmt)
                        }
                    }
                    exec("COMMIT;")
                }
            }
        }

        dbQueue.sync {
            exec("PRAGMA wal_checkpoint(PASSIVE);")
        }
        if startWatcher {
            startWatching(roots: [stdRoot.path])
        }
        return totalIndexed
    }

    /// 返回上一次数据库写入操作实际变动的行数（用于测试验证零写放大）
    public func lastChangesCount() -> Int {
        dbQueue.sync {
            guard let db else { return 0 }
            return Int(sqlite3_changes(db))
        }
    }

    /// 返回自连接打开以来的累计变动行数（用于测试验证零写放大）
    public func totalChangesCount() -> Int {
        dbQueue.sync {
            guard let db else { return 0 }
            return Int(sqlite3_total_changes(db))
        }
    }

    /// 转义 SQLite LIKE 通配符（\、%、_），防止文件名含 % 或 _ 时误触发全表通配匹配
    public static func escapeSQLLike(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// 为 B-tree 前缀范围查询生成紧致上界（`name COLLATE NOCASE >= lower AND name COLLATE NOCASE < upper`）
    internal static func prefixRangeUpperBound(for prefix: String) -> String? {
        var scalars = Array(prefix.unicodeScalars)
        while let last = scalars.popLast() {
            if let next = UnicodeScalar(last.value + 1) {
                scalars.append(next)
                return String(String.UnicodeScalarView(scalars))
            }
        }
        return nil
    }

    /// 毫秒级查询
    public func search(query: String, limit: Int = 150) -> [EverythingHit] {
        let limit = max(1, min(limit, 5_000))
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let tokens = trimmed.split(separator: " ").map(String.init)
        var extFilter: String?
        var terms: [String] = []
        for t in tokens {
            if t.lowercased().hasPrefix("ext:") {
                extFilter = String(t.dropFirst(4)).lowercased()
            } else {
                terms.append(t.lowercased())
            }
        }

        return dbQueue.sync {
            guard let db else { return [] }
            let fullPathExpr = "(CASE WHEN d.path = '/' THEN '/' || f.name ELSE d.path || '/' || f.name END)"
            let activeExt = (extFilter?.isEmpty == false) ? extFilter : nil

            func collectHits(stmt: OpaquePointer?, seenPaths: inout Set<String>, into hits: inout [EverythingHit]) {
                guard let stmt else { return }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let cPath = sqlite3_column_text(stmt, 0),
                          let cName = sqlite3_column_text(stmt, 1) else { continue }
                    let path = String(cString: cPath)
                    guard seenPaths.insert(path).inserted else { continue }
                    let name = String(cString: cName)
                    let isDir = sqlite3_column_int(stmt, 2) != 0
                    let size = sqlite3_column_int64(stmt, 3)
                    hits.append(EverythingHit(path: path, name: name, isDirectory: isDir, size: size))
                    if hits.count >= limit { break }
                }
            }

            // Fast Path A: 单关键词 >= 3 字符（不含引号与斜杠）—— 先查 files_fts，不足再补 dirs_fts，杜绝 MULTI-INDEX OR 与全表排序
            if terms.count == 1, let term = terms.first, term.count >= 3, !term.contains("\""), !term.contains("/") {
                let quoted = "\"\(term)\""
                let primaryPrefix = "\(Self.escapeSQLLike(term))%"
                let extClause = activeExt != nil ? "AND f.ext = ?" : ""
                let ftsCap = Int32(max(limit * 8, 1200))
                let dirCap = Int32(max(limit * 4, 600))
                var seenPaths = Set<String>()
                var hits: [EverythingHit] = []
                hits.reserveCapacity(limit)

                let sqlFiles = """
                    SELECT \(fullPathExpr) AS full_path, f.name, f.is_dir, f.size
                    FROM (SELECT rowid FROM files_fts WHERE files_fts MATCH ? LIMIT ?) m
                    JOIN files f ON f.id = m.rowid
                    JOIN dirs d ON d.id = f.parent_id
                    WHERE 1=1 \(extClause)
                    ORDER BY (CASE WHEN lower(f.name) LIKE ? ESCAPE '\\' THEN 0 ELSE 1 END), length(f.name) ASC
                    LIMIT ?;
                """
                var stmt1: OpaquePointer?
                if sqlite3_prepare_v2(db, sqlFiles, -1, &stmt1, nil) == SQLITE_OK {
                    var idx: Int32 = 1
                    sqlite3_bind_text(stmt1, idx, quoted, -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                    sqlite3_bind_int(stmt1, idx, ftsCap); idx += 1
                    if let activeExt {
                        sqlite3_bind_text(stmt1, idx, activeExt, -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                    }
                    sqlite3_bind_text(stmt1, idx, primaryPrefix, -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                    sqlite3_bind_int(stmt1, idx, Int32(limit))
                    collectHits(stmt: stmt1, seenPaths: &seenPaths, into: &hits)
                    sqlite3_finalize(stmt1)
                }

                if hits.count < limit {
                    let remaining = Int32(limit - hits.count)
                    let sqlDirs = """
                        SELECT \(fullPathExpr) AS full_path, f.name, f.is_dir, f.size
                        FROM (SELECT rowid FROM dirs_fts WHERE dirs_fts MATCH ? LIMIT ?) dm
                        JOIN dirs d ON d.id = dm.rowid
                        JOIN files f ON f.parent_id = d.id
                        WHERE 1=1 \(extClause)
                        ORDER BY length(f.name) ASC
                        LIMIT ?;
                    """
                    var stmt2: OpaquePointer?
                    if sqlite3_prepare_v2(db, sqlDirs, -1, &stmt2, nil) == SQLITE_OK {
                        var idx: Int32 = 1
                        sqlite3_bind_text(stmt2, idx, quoted, -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                        sqlite3_bind_int(stmt2, idx, dirCap); idx += 1
                        if let activeExt {
                            sqlite3_bind_text(stmt2, idx, activeExt, -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                        }
                        sqlite3_bind_int(stmt2, idx, remaining)
                        collectHits(stmt: stmt2, seenPaths: &seenPaths, into: &hits)
                        sqlite3_finalize(stmt2)
                    }
                }
                return hits
            }

            // Fast Path B: 单关键词 < 3 字符（不含斜杠）—— 走 idx_files_name_nocase B-tree 前缀范围查询，消除 50 万行 SCAN f
            if terms.count == 1, let term = terms.first, term.count < 3, !term.contains("/"),
               let upper = Self.prefixRangeUpperBound(for: term) {
                let extClause = activeExt != nil ? "AND f.ext = ?" : ""
                var seenPaths = Set<String>()
                var hits: [EverythingHit] = []
                hits.reserveCapacity(limit)

                let sqlPrefix = """
                    SELECT \(fullPathExpr) AS full_path, f.name, f.is_dir, f.size
                    FROM files f
                    JOIN dirs d ON d.id = f.parent_id
                    WHERE f.name COLLATE NOCASE >= ? AND f.name COLLATE NOCASE < ? \(extClause)
                    ORDER BY length(f.name) ASC
                    LIMIT ?;
                """
                var stmt1: OpaquePointer?
                if sqlite3_prepare_v2(db, sqlPrefix, -1, &stmt1, nil) == SQLITE_OK {
                    var idx: Int32 = 1
                    sqlite3_bind_text(stmt1, idx, term, -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                    sqlite3_bind_text(stmt1, idx, upper, -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                    if let activeExt {
                        sqlite3_bind_text(stmt1, idx, activeExt, -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                    }
                    sqlite3_bind_int(stmt1, idx, Int32(limit))
                    collectHits(stmt: stmt1, seenPaths: &seenPaths, into: &hits)
                    sqlite3_finalize(stmt1)
                }

                // 仅在小型索引库（< 50,000 行）且前缀命中不足时才兜底子串扫描，避免大库全表 SCAN f
                if hits.count < limit && tableRowCount("files") < 50_000 {
                    let remaining = Int32(limit - hits.count)
                    let sqlSub = """
                        SELECT \(fullPathExpr) AS full_path, f.name, f.is_dir, f.size
                        FROM files f
                        JOIN dirs d ON d.id = f.parent_id
                        WHERE lower(f.name) LIKE ? ESCAPE '\\' \(extClause)
                        ORDER BY length(f.name) ASC
                        LIMIT ?;
                    """
                    var stmt2: OpaquePointer?
                    if sqlite3_prepare_v2(db, sqlSub, -1, &stmt2, nil) == SQLITE_OK {
                        var idx: Int32 = 1
                        sqlite3_bind_text(stmt2, idx, "%\(Self.escapeSQLLike(term))%", -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                        if let activeExt {
                            sqlite3_bind_text(stmt2, idx, activeExt, -1, SQLITE_TRANSIENT_HYBRID); idx += 1
                        }
                        sqlite3_bind_int(stmt2, idx, remaining)
                        collectHits(stmt: stmt2, seenPaths: &seenPaths, into: &hits)
                        sqlite3_finalize(stmt2)
                    }
                }
                return hits
            }

            // General Path: 多关键词 AND / 含斜杠路径片段 / 纯 ext: 过滤
            var clauses: [String] = []
            var bindStrings: [String] = []

            if let activeExt {
                clauses.append("f.ext = ?")
                bindStrings.append(activeExt)
            }

            for term in terms {
                if term.count >= 3 && !term.contains("\"") && !term.contains("/") {
                    let quoted = "\"\(term)\""
                    clauses.append("(f.id IN (SELECT rowid FROM files_fts WHERE files_fts MATCH ?) OR f.parent_id IN (SELECT rowid FROM dirs_fts WHERE dirs_fts MATCH ?))")
                    bindStrings.append(quoted)
                    bindStrings.append(quoted)
                } else {
                    if term.contains("/") && !term.contains("\"") {
                        let subSegments = term.split(separator: "/").map(String.init).filter { $0.count >= 3 }
                        if let firstSeg = subSegments.first {
                            let quoted = "\"\(firstSeg)\""
                            clauses.append("(f.id IN (SELECT rowid FROM files_fts WHERE files_fts MATCH ?) OR f.parent_id IN (SELECT rowid FROM dirs_fts WHERE dirs_fts MATCH ?))")
                            bindStrings.append(quoted)
                            bindStrings.append(quoted)
                        }
                    }
                    clauses.append("lower(\(fullPathExpr)) LIKE ? ESCAPE '\\'")
                    bindStrings.append("%\(Self.escapeSQLLike(term))%")
                }
            }
            guard !clauses.isEmpty else { return [] }

            let primaryPrefix = terms.first.map { "\(Self.escapeSQLLike($0))%" } ?? "%"
            let sql = """
                SELECT \(fullPathExpr) AS full_path, f.name, f.is_dir, f.size
                FROM files f
                JOIN dirs d ON d.id = f.parent_id
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY (CASE WHEN lower(f.name) LIKE ? ESCAPE '\\' THEN 0 ELSE 1 END), length(f.name) ASC
                LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }

            var idx: Int32 = 1
            for s in bindStrings {
                sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT_HYBRID)
                idx += 1
            }
            sqlite3_bind_text(stmt, idx, primaryPrefix, -1, SQLITE_TRANSIENT_HYBRID)
            idx += 1
            sqlite3_bind_int(stmt, idx, Int32(limit))

            var seenPaths = Set<String>()
            var hits: [EverythingHit] = []
            collectHits(stmt: stmt, seenPaths: &seenPaths, into: &hits)
            return hits
        }
    }

    public func totalIndexedCount() -> Int {
        dbQueue.sync {
            guard let db else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM files;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }
    }

    public func clearIndex() {
        dbQueue.sync {
            dirIDCache.removeAll()
            exec("DELETE FROM files;")
            exec("DELETE FROM dirs;")
            exec("INSERT INTO files_fts(files_fts) VALUES('rebuild');")
            exec("INSERT INTO dirs_fts(dirs_fts) VALUES('rebuild');")
            exec("VACUUM;")
            exec("PRAGMA wal_checkpoint(TRUNCATE);")
            exec("PRAGMA shrink_memory;")
        }
    }

    // MARK: - FSEvents Incremental Live Watcher (线程安全：全部在 dbQueue 上串行管理)
    public func startWatching(roots: [String]) {
        dbQueue.async { [weak self] in
            guard let self else { return }
            let merged = Array(Set(self.watchedRoots + roots)).sorted()
            guard merged != self.watchedRoots else { return }
            self.stopWatchingLocked()
            self.watchedRoots = merged
            guard !self.watchedRoots.isEmpty else { return }

            final class WeakServiceBox {
                weak var service: EverythingIndexService?
                init(_ service: EverythingIndexService) { self.service = service }
            }
            let box = WeakServiceBox(self)
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passRetained(box).toOpaque(),
                retain: { ptr in
                    guard let ptr else { return nil }
                    _ = Unmanaged<WeakServiceBox>.fromOpaque(ptr).retain()
                    return UnsafeRawPointer(ptr)
                },
                release: { ptr in
                    guard let ptr else { return }
                    Unmanaged<WeakServiceBox>.fromOpaque(ptr).release()
                },
                copyDescription: nil
            )
            let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
                guard let info else { return }
                let box = Unmanaged<WeakServiceBox>.fromOpaque(info).takeUnretainedValue()
                guard let service = box.service else { return }
                let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
                let count = min(numEvents, paths.count)
                let flagsBuf = UnsafeBufferPointer(start: eventFlags, count: count)
                let rescans = service.handleFSEventsLocked(Array(paths.prefix(count)), flags: Array(flagsBuf))
                if !rescans.isEmpty {
                    DispatchQueue.global(qos: .utility).async { [weak service] in
                        guard let service else { return }
                        for dir in rescans {
                            service.indexDirectory(URL(fileURLWithPath: dir), maxItems: 250_000, includeHidden: true, startWatcher: false)
                        }
                    }
                }
            }
            guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &context,
                self.watchedRoots as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                1.2,
                FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
            ) else {
                Unmanaged<WeakServiceBox>.fromOpaque(context.info!).release()
                return
            }
            Unmanaged<WeakServiceBox>.fromOpaque(context.info!).release()

            FSEventStreamSetDispatchQueue(stream, self.dbQueue)
            FSEventStreamStart(stream)
            self.fsEventStream = stream
        }
    }

    public func stopWatching() {
        dbQueue.sync {
            stopWatchingLocked()
        }
    }

    private func stopWatchingLocked() {
        if let stream = fsEventStream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            fsEventStream = nil
        }
    }

    /// 显式处理一批 FSEvents 事件（支持目录重命名/MustScanSubDirs/批截断触发子树补偿扫描；syncRescan 供测试同步验证）
    public func processFSEvents(_ paths: [String], flags: [FSEventStreamEventFlags] = [], syncRescan: Bool = false) {
        let rescans = dbQueue.sync {
            handleFSEventsLocked(paths, flags: flags)
        }
        guard !rescans.isEmpty else { return }
        if syncRescan {
            for dir in rescans {
                indexDirectory(URL(fileURLWithPath: dir), maxItems: 250_000, includeHidden: true, startWatcher: false)
            }
        } else {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                for dir in rescans {
                    self.indexDirectory(URL(fileURLWithPath: dir), maxItems: 250_000, includeHidden: true, startWatcher: false)
                }
            }
        }
    }

    private func handleFSEventsLocked(_ paths: [String], flags: [FSEventStreamEventFlags]) -> [String] {
        guard let db, !paths.isEmpty else { return [] }
        let noiseSegments = ["/.git/", "/node_modules/", "/.build/", "/DerivedData/", "/.Trash/", "/Library/Caches/", "/Library/Logs/"]
        let noiseSuffixes = ["/.git", "/node_modules", "/.build", "/DerivedData", "/.Trash", "/Library/Caches", "/Library/Logs"]
        var seen = Set<String>()
        var filteredEvents: [(path: String, flag: FSEventStreamEventFlags)] = []
        filteredEvents.reserveCapacity(min(paths.count, 2000))
        var truncated = false

        for (i, rawPath) in paths.enumerated() {
            let p = Self.canonicalRealPath(rawPath)
            if noiseSegments.contains(where: { p.contains($0) }) || noiseSuffixes.contains(where: { p.hasSuffix($0) }) {
                continue
            }
            if seen.insert(p).inserted {
                let f = i < flags.count ? flags[i] : 0
                filteredEvents.append((p, f))
                if filteredEvents.count >= 2000 {
                    truncated = true
                    break
                }
            }
        }
        guard !filteredEvents.isEmpty else { return [] }

        let rescanFlagMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagUserDropped |
            kFSEventStreamEventFlagKernelDropped
        )
        let renamedFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)
        var dirsToRescan = Set<String>()
        if truncated {
            for root in watchedRoots { dirsToRescan.insert(root) }
        }

        let fm = FileManager.default
        exec("BEGIN TRANSACTION;")
        var insertDirStmt: OpaquePointer?
        var lookupDirStmt: OpaquePointer?
        var upsertStmt: OpaquePointer?
        var deleteFileStmt: OpaquePointer?
        var deleteSubtreeFilesStmt: OpaquePointer?
        var deleteSubtreeDirsStmt: OpaquePointer?

        sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO dirs (path) VALUES (?);", -1, &insertDirStmt, nil)
        sqlite3_prepare_v2(db, "SELECT id FROM dirs WHERE path = ?;", -1, &lookupDirStmt, nil)
        sqlite3_prepare_v2(db, Self.upsertFileSQL, -1, &upsertStmt, nil)
        sqlite3_prepare_v2(db, "DELETE FROM files WHERE parent_id = ? AND name = ?;", -1, &deleteFileStmt, nil)
        sqlite3_prepare_v2(db, "DELETE FROM files WHERE parent_id IN (SELECT id FROM dirs WHERE path = ? OR path LIKE ? ESCAPE '\\');", -1, &deleteSubtreeFilesStmt, nil)
        sqlite3_prepare_v2(db, "DELETE FROM dirs WHERE path = ? OR path LIKE ? ESCAPE '\\';", -1, &deleteSubtreeDirsStmt, nil)

        for ev in filteredEvents {
            let p = ev.path
            let split = Self.splitParentAndName(p)
            guard !split.name.isEmpty else { continue }
            let mustRescan = (ev.flag & rescanFlagMask) != 0
            let isRenamed = (ev.flag & renamedFlag) != 0

            if fm.fileExists(atPath: p) {
                guard let insertDirStmt, let lookupDirStmt, let upsertStmt,
                      let parentID = resolveDirIDLocked(split.parent, insertStmt: insertDirStmt, lookupStmt: lookupDirStmt) else { continue }
                let u = URL(fileURLWithPath: p)
                if CloudGuard.isDatalessOrSymlinkTargetDataless(u) { continue }
                let vals = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isPackageKey])
                let isDir = vals?.isDirectory ?? false
                let isPkg = vals?.isPackage ?? false
                sqlite3_bind_int64(upsertStmt, 1, parentID)
                sqlite3_bind_text(upsertStmt, 2, split.name, -1, SQLITE_TRANSIENT_HYBRID)
                sqlite3_bind_text(upsertStmt, 3, isDir && !isPkg ? "" : u.pathExtension.lowercased(), -1, SQLITE_TRANSIENT_HYBRID)
                sqlite3_bind_int(upsertStmt, 4, isDir ? 1 : 0)
                sqlite3_bind_int64(upsertStmt, 5, Int64(vals?.fileSize ?? 0))
                sqlite3_bind_double(upsertStmt, 6, vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
                sqlite3_step(upsertStmt)
                sqlite3_reset(upsertStmt)

                // 目录重命名、首次出现或收到 MustScanSubDirs/UserDropped 时，触发该目录子树递归同步
                if isDir && !isPkg {
                    var alreadyKnownDir = dirIDCache[p] != nil
                    if !alreadyKnownDir {
                        sqlite3_bind_text(lookupDirStmt, 1, p, -1, SQLITE_TRANSIENT_HYBRID)
                        alreadyKnownDir = (sqlite3_step(lookupDirStmt) == SQLITE_ROW)
                        sqlite3_reset(lookupDirStmt)
                    }
                    if mustRescan || isRenamed || !alreadyKnownDir {
                        dirsToRescan.insert(p)
                    }
                } else if mustRescan {
                    dirsToRescan.insert(split.parent)
                }
            } else {
                if let lookupDirStmt, let deleteFileStmt {
                    var parentID = dirIDCache[split.parent]
                    if parentID == nil {
                        sqlite3_bind_text(lookupDirStmt, 1, split.parent, -1, SQLITE_TRANSIENT_HYBRID)
                        if sqlite3_step(lookupDirStmt) == SQLITE_ROW {
                            parentID = sqlite3_column_int64(lookupDirStmt, 0)
                        }
                        sqlite3_reset(lookupDirStmt)
                    }
                    if let parentID {
                        sqlite3_bind_int64(deleteFileStmt, 1, parentID)
                        sqlite3_bind_text(deleteFileStmt, 2, split.name, -1, SQLITE_TRANSIENT_HYBRID)
                        sqlite3_step(deleteFileStmt)
                        sqlite3_reset(deleteFileStmt)
                    }
                }
                // 若被删路径曾作为目录存在，级联清理其子树目录与文件条目
                let prefixPattern = "\(Self.escapeSQLLike(p))/%"
                if let deleteSubtreeFilesStmt {
                    sqlite3_bind_text(deleteSubtreeFilesStmt, 1, p, -1, SQLITE_TRANSIENT_HYBRID)
                    sqlite3_bind_text(deleteSubtreeFilesStmt, 2, prefixPattern, -1, SQLITE_TRANSIENT_HYBRID)
                    sqlite3_step(deleteSubtreeFilesStmt)
                    sqlite3_reset(deleteSubtreeFilesStmt)
                }
                if let deleteSubtreeDirsStmt {
                    sqlite3_bind_text(deleteSubtreeDirsStmt, 1, p, -1, SQLITE_TRANSIENT_HYBRID)
                    sqlite3_bind_text(deleteSubtreeDirsStmt, 2, prefixPattern, -1, SQLITE_TRANSIENT_HYBRID)
                    sqlite3_step(deleteSubtreeDirsStmt)
                    sqlite3_reset(deleteSubtreeDirsStmt)
                }
                let prefixSlash = p == "/" ? "/" : p + "/"
                dirIDCache = dirIDCache.filter { key, _ in key != p && !key.hasPrefix(prefixSlash) }
            }
        }
        sqlite3_finalize(insertDirStmt)
        sqlite3_finalize(lookupDirStmt)
        sqlite3_finalize(upsertStmt)
        sqlite3_finalize(deleteFileStmt)
        sqlite3_finalize(deleteSubtreeFilesStmt)
        sqlite3_finalize(deleteSubtreeDirsStmt)
        exec("COMMIT;")
        exec("PRAGMA wal_checkpoint(PASSIVE);")

        // 合并去重：若父目录已在重扫集合中，剔除其嵌套子目录避免重复遍历
        let sortedDirs = dirsToRescan.sorted { $0.count < $1.count }
        var deduped: [String] = []
        for dir in sortedDirs {
            let covered = deduped.contains { parent in
                dir == parent || dir.hasPrefix(parent == "/" ? "/" : parent + "/")
            }
            if !covered && fm.fileExists(atPath: dir) {
                deduped.append(dir)
            }
        }
        return deduped
    }
}

/// 原生 macOS Spotlight (NSMetadataQuery) 异步全文检索器（支持按文件内容/名称快速检索）
@MainActor
public final class SpotlightSearchService: NSObject {
    nonisolated(unsafe) private var query: NSMetadataQuery?
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    deinit {
        if let obs = observer {
            NotificationCenter.default.removeObserver(obs)
        }
        query?.stop()
    }

    public func cancel() {
        if let obs = observer {
            NotificationCenter.default.removeObserver(obs)
            observer = nil
        }
        query?.stop()
        query = nil
    }

    public func search(keyword: String, scopeURLs: [URL]? = nil, limit: Int = 100, onResults: @escaping @MainActor ([EverythingHit]) -> Void) {
        let limit = max(1, min(limit, 5_000))
        cancel()
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onResults([])
            return
        }

        let q = NSMetadataQuery()
        q.searchScopes = scopeURLs ?? [NSMetadataQueryUserHomeScope, NSMetadataQueryLocalComputerScope]
        q.predicate = NSPredicate(
            format: "(kMDItemDisplayName CONTAINS[cd] %@) OR (kMDItemTextContent CONTAINS[cd] %@) OR (kMDItemFinderComment CONTAINS[cd] %@)",
            trimmed, trimmed, trimmed
        )
        q.sortDescriptors = [NSSortDescriptor(key: kMDItemContentModificationDate as String, ascending: false)]

        let qID = ObjectIdentifier(q)
        observer = NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidFinishGathering,
            object: q,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let active = self.query, ObjectIdentifier(active) == qID else { return }
                active.disableUpdates()
                var hits: [EverythingHit] = []
                let count = min(active.resultCount, limit)
                for i in 0..<count {
                    if let item = active.result(at: i) as? NSMetadataItem,
                       let path = item.value(forAttribute: kMDItemPath as String) as? String {
                        let name = (item.value(forAttribute: kMDItemDisplayName as String) as? String) ?? (path as NSString).lastPathComponent
                        let size = (item.value(forAttribute: kMDItemFSSize as String) as? NSNumber)?.int64Value ?? 0
                        let contentType = (item.value(forAttribute: kMDItemContentType as String) as? String) ?? ""
                        let isDir = contentType == "public.folder"
                        hits.append(EverythingHit(path: path, name: name, isDirectory: isDir, size: size))
                    }
                }
                active.stop()
                onResults(hits)
            }
        }
        self.query = q
        q.start()
    }
}

// MARK: - Unified Smart Search Merger (多引擎并发智能去重与相关性融合)

public enum UnifiedSearchSource: String, CaseIterable, Hashable, Sendable {
    case currentFolder = "当前目录"
    case everythingIndex = "全盘索引"
    case spotlight = "Spotlight"
    case visionSemantic = "Vision"

    public var localizedName: String {
        switch self {
        case .currentFolder: return L("当前目录", "Current Folder")
        case .everythingIndex: return L("全盘索引", "Full-Disk Index")
        case .spotlight: return "Spotlight"
        case .visionSemantic: return "Vision"
        }
    }
}

public struct UnifiedSearchHit: Identifiable, Hashable, Sendable {
    public var id: String { canonicalPath }
    public let canonicalPath: String
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let sources: [UnifiedSearchSource]
    public let score: Double
    public let visionNote: String?

    public var url: URL { URL(fileURLWithPath: path) }

    public var sourceBadgeText: String {
        sources.map(\.localizedName).joined(separator: " · ")
    }

    public init(
        canonicalPath: String,
        path: String,
        name: String,
        isDirectory: Bool,
        sources: [UnifiedSearchSource],
        score: Double,
        visionNote: String? = nil
    ) {
        self.canonicalPath = canonicalPath
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.sources = sources
        self.score = score
        self.visionNote = visionNote
    }
}

public enum UnifiedSearchMerger {
    /// 统一将文件路径规范化为去重主键（消除尾斜杠、相对段与软链差异）
    public static func canonicalPath(for rawPath: String) -> String {
        URL(fileURLWithPath: rawPath).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// 合并四引擎命中结果，按规范化路径严格去重、聚合多来源与 Vision 摘要，并按相关性智能排序
    public static func merge(
        query: String,
        currentFolderURL: URL?,
        fastHits: [SearchHit] = [],
        everythingHits: [EverythingHit] = [],
        spotlightHits: [EverythingHit] = [],
        visionHits: [SemanticSearchHit] = [],
        limit: Int = 150
    ) -> [UnifiedSearchHit] {
        struct Acc {
            let canonicalPath: String
            var path: String
            var name: String
            var isDirectory: Bool
            var sources: [UnifiedSearchSource]
            var baseScore: Double
            var visionNote: String?
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryTokens = trimmedQuery
            .split(separator: " ")
            .map { $0.lowercased() }
            .filter { !$0.hasPrefix("ext:") && !$0.hasPrefix("type:") && !$0.hasPrefix("!") && !$0.hasPrefix(">") && !$0.hasPrefix("<") }
        let primaryTerm = queryTokens.first ?? trimmedQuery.lowercased()
        let curFolderPath: String? = currentFolderURL.map {
            let p = $0.standardizedFileURL.resolvingSymlinksInPath().path
            return p == "/" ? "/" : p + "/"
        }
        let curFolderExact = currentFolderURL?.standardizedFileURL.resolvingSymlinksInPath().path

        var byCanonical: [String: Acc] = [:]
        byCanonical.reserveCapacity(fastHits.count + everythingHits.count + spotlightHits.count + visionHits.count)

        func upsert(
            rawPath: String,
            name: String,
            isDirectory: Bool,
            source: UnifiedSearchSource,
            extraScore: Double,
            visionNote: String? = nil
        ) {
            let canon = canonicalPath(for: rawPath)
            guard !canon.isEmpty else { return }
            if var existing = byCanonical[canon] {
                if !existing.sources.contains(source) {
                    existing.sources.append(source)
                }
                existing.baseScore = max(existing.baseScore, extraScore)
                if existing.visionNote == nil, let note = visionNote, !note.isEmpty {
                    existing.visionNote = note
                }
                byCanonical[canon] = existing
            } else {
                byCanonical[canon] = Acc(
                    canonicalPath: canon,
                    path: rawPath,
                    name: name.isEmpty ? (rawPath as NSString).lastPathComponent : name,
                    isDirectory: isDirectory,
                    sources: [source],
                    baseScore: extraScore,
                    visionNote: (visionNote?.isEmpty == false) ? visionNote : nil
                )
            }
        }

        for h in fastHits {
            upsert(
                rawPath: h.candidate.url.path,
                name: h.candidate.name,
                isDirectory: h.candidate.isDirectory,
                source: .currentFolder,
                extraScore: min(60.0, Double(h.score) * 0.4)
            )
        }
        for h in everythingHits {
            upsert(
                rawPath: h.path,
                name: h.name,
                isDirectory: h.isDirectory,
                source: .everythingIndex,
                extraScore: 22.0
            )
        }
        for h in spotlightHits {
            upsert(
                rawPath: h.path,
                name: h.name,
                isDirectory: h.isDirectory,
                source: .spotlight,
                extraScore: 18.0
            )
        }
        for h in visionHits {
            let noteParts = [
                h.matchedLabels.isEmpty ? nil : L("视觉: \(h.matchedLabels)", "Vision: \(h.matchedLabels)"),
                h.ocrSnippet.isEmpty ? nil : "OCR: \(h.ocrSnippet)"
            ].compactMap { $0 }
            upsert(
                rawPath: h.path,
                name: h.name,
                isDirectory: false,
                source: .visionSemantic,
                extraScore: 26.0,
                visionNote: noteParts.isEmpty ? nil : noteParts.joined(separator: " ｜ ")
            )
        }

        let sourcePriorityOrder: [UnifiedSearchSource] = [.currentFolder, .everythingIndex, .spotlight, .visionSemantic]

        var merged: [UnifiedSearchHit] = []
        merged.reserveCapacity(byCanonical.count)
        for (_, acc) in byCanonical {
            var score = acc.baseScore
            let lowerName = acc.name.lowercased()
            let stem = (lowerName as NSString).deletingPathExtension

            if !primaryTerm.isEmpty {
                if lowerName == primaryTerm || stem == primaryTerm {
                    score += 120.0
                } else if lowerName.hasPrefix(primaryTerm) {
                    score += 70.0
                } else if lowerName.contains(primaryTerm) {
                    score += 35.0
                }
            }

            if let prefix = curFolderPath, acc.canonicalPath.hasPrefix(prefix) {
                score += 45.0
                let parentPath = (acc.canonicalPath as NSString).deletingLastPathComponent
                if parentPath == curFolderExact {
                    score += 20.0
                }
            }

            // 多引擎交叉命中加权（同时出现在当前目录/全盘/Spotlight/Vision 权重更高）
            if acc.sources.count > 1 {
                score += Double(acc.sources.count - 1) * 14.0
            }

            let orderedSources = sourcePriorityOrder.filter { acc.sources.contains($0) }
            merged.append(UnifiedSearchHit(
                canonicalPath: acc.canonicalPath,
                path: acc.path,
                name: acc.name,
                isDirectory: acc.isDirectory,
                sources: orderedSources,
                score: score,
                visionNote: acc.visionNote
            ))
        }

        merged.sort { a, b in
            if abs(a.score - b.score) > 0.001 {
                return a.score > b.score
            }
            if a.name.count != b.name.count {
                return a.name.count < b.name.count
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }

        let safeLimit = max(1, min(limit, 5_000))
        return merged.count > safeLimit ? Array(merged.prefix(safeLimit)) : merged
    }
}
