import Foundation
import Vision
import SQLite3
import ImageIO

private let SQLITE_TRANSIENT_VISION = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct SemanticSearchHit: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let matchedLabels: String
    public let ocrSnippet: String

    public var url: URL { URL(fileURLWithPath: path) }

    public init(path: String, name: String, matchedLabels: String, ocrSnippet: String) {
        self.path = path
        self.name = name
        self.matchedLabels = matchedLabels
        self.ocrSnippet = ocrSnippet
    }
}

/// 0-MB 零体积 Apple 原生 Vision 语义与 OCR 索引器（默认关闭，仅对用户勾选目录在后台低优运行）
/// 调用 M1 Pro Neural Engine 的 VNClassifyImageRequest + VNRecognizeTextRequest，零额外模型下载
public final class VisionSemanticIndexer: @unchecked Sendable {
    public static let shared = VisionSemanticIndexer()

    private let dbQueue = DispatchQueue(label: "com.nickel9740.prism.vision.db", qos: .background)
    private let workQueue = DispatchQueue(label: "com.nickel9740.prism.vision.work", qos: .background)
    private var db: OpaquePointer?
    private let dbPath: String
    private var isIndexing = false
    private var writesSinceCheckpoint = 0

    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "tiff", "bmp", "gif"]

    /// 中英文常见视觉概念同义词扩展表（让“小鸟”精准命中 Apple Vision 的 bird/sparrow/owl/duck 等标签）
    private static let cnToEnSynonyms: [String: [String]] = [
        "小鸟": ["bird", "sparrow", "owl", "duck", "eagle", "parrot", "pigeon", "finch", "swan", "crow", "feather"],
        "鸟": ["bird", "sparrow", "owl", "duck", "eagle", "parrot", "pigeon", "swan"],
        "猫": ["cat", "kitten", "feline", "pet"],
        "狗": ["dog", "puppy", "canine", "pet"],
        "车": ["car", "vehicle", "automobile", "truck", "sedan", "motorcycle"],
        "汽车": ["car", "vehicle", "automobile", "sedan"],
        "花": ["flower", "blossom", "petal", "rose", "plant", "botanical"],
        "山": ["mountain", "hill", "peak", "landscape", "cliff"],
        "海": ["ocean", "sea", "beach", "water", "coast", "wave"],
        "天空": ["sky", "cloud", "sunset", "sunrise"],
        "日落": ["sunset", "dusk", "sky", "twilight"],
        "夜景": ["night", "cityscape", "neon", "dark"],
        "美食": ["food", "dish", "meal", "dessert", "cake", "coffee", "noodle", "sushi"],
        "食物": ["food", "dish", "meal", "fruit"],
        "文档": ["document", "text", "screenshot", "paper", "receipt", "page"],
        "截图": ["screenshot", "screen", "monitor", "text", "ui"],
        "人像": ["person", "portrait", "face", "human", "people"],
        "建筑": ["building", "architecture", "house", "skyscraper", "bridge"],
        "动漫": ["anime", "cartoon", "illustration", "drawing", "art"],
        "游戏": ["game", "screenshot", "controller", "character"]
    ]

    public init(customDBPath: String? = nil) {
        if let customDBPath {
            self.dbPath = customDBPath
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            let dir = caches.appendingPathComponent("com.nickel9740.prism", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.dbPath = dir.appendingPathComponent("PrismVisionIndex.sqlite").path
        }
        dbQueue.sync { openAndInit() }
    }

    deinit {
        dbQueue.sync {
            if let db { sqlite3_close(db) }
        }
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
        exec("PRAGMA wal_autocheckpoint = 1000;")
        exec("PRAGMA synchronous = NORMAL;")
        exec("PRAGMA cache_size = -1000;")
        exec("PRAGMA secure_delete = ON;")
        CloudGuard.hardenPrivateSQLitePermissions(dbPath: dbPath)
        exec("""
            CREATE TABLE IF NOT EXISTS vision_meta (
                path TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                mtime REAL NOT NULL,
                labels TEXT NOT NULL,
                ocr_text TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_vision_labels ON vision_meta(labels);
        """)
        CloudGuard.hardenPrivateSQLitePermissions(dbPath: dbPath)
    }

    private func exec(_ sql: String) {
        guard let db else { return }
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            let errCode = sqlite3_errcode(db)
            if errCode == SQLITE_CORRUPT || errCode == SQLITE_NOTADB {
                sqlite3_close(db)
                self.db = nil
                try? FileManager.default.removeItem(atPath: dbPath)
                try? FileManager.default.removeItem(atPath: dbPath + "-wal")
                try? FileManager.default.removeItem(atPath: dbPath + "-shm")
            }
        }
    }

    /// 异步低优扫描用户选定的目录（绝不下载云端占位文件，单张图 autoreleasepool 控内存）
    public func indexFoldersAsync(_ folderPaths: [String], maxImages: Int = 500, onProgress: (@Sendable (Int, Int) -> Void)? = nil) {
        workQueue.async { [weak self] in
            guard let self, !self.isIndexing else { return }
            self.isIndexing = true
            defer { self.isIndexing = false }

            var imageURLs: [URL] = []
            let fm = FileManager.default
            for folder in folderPaths {
                let root = URL(fileURLWithPath: folder)
                guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                for case let url as URL in en {
                    if imageURLs.count >= maxImages { break }
                    if Self.imageExtensions.contains(url.pathExtension.lowercased()), !CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
                        imageURLs.append(url)
                    }
                }
            }

            let total = imageURLs.count
            var batch: [(path: String, name: String, mtime: Double, labels: String, ocrText: String)] = []
            batch.reserveCapacity(16)

            for (idx, url) in imageURLs.enumerated() {
                autoreleasepool {
                    if let record = self.analyzeSingleImageIfNeeded(url) {
                        batch.append(record)
                    }
                }
                if batch.count >= 16 {
                    self.saveEntriesBatch(batch)
                    batch.removeAll(keepingCapacity: true)
                }
                if idx % 5 == 0 || idx + 1 == total {
                    onProgress?(idx + 1, total)
                }
            }
            if !batch.isEmpty {
                self.saveEntriesBatch(batch)
            }
            self.checkpointWAL()
        }
    }

    /// 同步分析单张图片并立即入库（供单元测试或按需分析调用）
    public func indexSingleImageIfNeeded(_ url: URL) {
        if let record = analyzeSingleImageIfNeeded(url) {
            saveEntry(path: record.path, name: record.name, mtime: record.mtime, labels: record.labels, ocrText: record.ocrText)
        }
    }

    private func analyzeSingleImageIfNeeded(_ url: URL) -> (path: String, name: String, mtime: Double, labels: String, ocrText: String)? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
        if isUpToDate(path: url.path, mtime: mtime) { return nil }

        guard let cgImage = loadDownsampledCGImage(url: url, maxPixel: 768) else { return nil }
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])

        var labels: [String] = []
        let classifyReq = VNClassifyImageRequest()

        let ocrReq = VNRecognizeTextRequest()
        ocrReq.recognitionLevel = .fast
        ocrReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        ocrReq.usesLanguageCorrection = false

        try? handler.perform([classifyReq, ocrReq])

        if let obs = classifyReq.results {
            labels = obs.filter { $0.confidence >= 0.25 }.prefix(12).map { $0.identifier.lowercased() }
        }
        var ocrLines: [String] = []
        if let textObs = ocrReq.results {
            for item in textObs.prefix(40) {
                if let top = item.topCandidates(1).first?.string {
                    ocrLines.append(top)
                }
            }
        }

        let labelStr = labels.joined(separator: ", ")
        let ocrStr = String(ocrLines.joined(separator: " ").prefix(1200))
        return (url.path, url.lastPathComponent, mtime, labelStr, ocrStr)
    }

    /// 优化：16 张图合并为单次 SQLite 事务落盘，大幅降低磁盘写放大
    private func saveEntriesBatch(_ entries: [(path: String, name: String, mtime: Double, labels: String, ocrText: String)]) {
        dbQueue.sync {
            guard let db else { return }
            exec("BEGIN TRANSACTION;")
            let sql = "INSERT OR REPLACE INTO vision_meta (path, name, mtime, labels, ocr_text) VALUES (?, ?, ?, ?, ?);"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                for e in entries {
                    sqlite3_bind_text(stmt, 1, e.path, -1, SQLITE_TRANSIENT_VISION)
                    sqlite3_bind_text(stmt, 2, e.name, -1, SQLITE_TRANSIENT_VISION)
                    sqlite3_bind_double(stmt, 3, e.mtime)
                    sqlite3_bind_text(stmt, 4, e.labels, -1, SQLITE_TRANSIENT_VISION)
                    sqlite3_bind_text(stmt, 5, e.ocrText, -1, SQLITE_TRANSIENT_VISION)
                    sqlite3_step(stmt)
                    sqlite3_reset(stmt)
                }
            }
            sqlite3_finalize(stmt)
            exec("COMMIT;")
            writesSinceCheckpoint += entries.count
            if writesSinceCheckpoint >= 64 {
                writesSinceCheckpoint = 0
                exec("PRAGMA wal_checkpoint(TRUNCATE);")
            }
        }
    }

    public func checkpointWAL() {
        dbQueue.sync {
            writesSinceCheckpoint = 0
            exec("PRAGMA wal_checkpoint(TRUNCATE);")
        }
    }

    public func handleFileMoved(from oldURL: URL, to newURL: URL) {
        handleFilesMoved([(from: oldURL, to: newURL)])
    }

    public func handleFilesMoved(_ pairs: [(from: URL, to: URL)]) {
        guard !pairs.isEmpty else { return }
        let normalizedPairs: [(oldPath: String, newPath: String, newName: String, oldPrefix: String, likePattern: String)] = pairs.map { pair in
            let oldPath = pair.from.standardizedFileURL.path
            let newPath = pair.to.standardizedFileURL.path
            let newName = pair.to.lastPathComponent
            let oldPrefix = oldPath == "/" ? "/" : oldPath + "/"
            let escapedOldPrefix = EverythingIndexService.escapeSQLLike(oldPrefix)
            return (oldPath, newPath, newName, oldPrefix, "\(escapedOldPrefix)%")
        }
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else { return }
            sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
            var directStmt: OpaquePointer?
            var subStmt: OpaquePointer?
            var descUpdStmt: OpaquePointer?
            let directReady = sqlite3_prepare_v2(db, "UPDATE vision_meta SET path = ?, name = ? WHERE path = ?;", -1, &directStmt, nil) == SQLITE_OK
            let subReady = sqlite3_prepare_v2(db, "SELECT path FROM vision_meta WHERE path LIKE ? ESCAPE '\\';", -1, &subStmt, nil) == SQLITE_OK
            let descUpdReady = sqlite3_prepare_v2(db, "UPDATE vision_meta SET path = ? WHERE path = ?;", -1, &descUpdStmt, nil) == SQLITE_OK
            defer {
                if directStmt != nil { sqlite3_finalize(directStmt) }
                if subStmt != nil { sqlite3_finalize(subStmt) }
                if descUpdStmt != nil { sqlite3_finalize(descUpdStmt) }
            }

            for item in normalizedPairs {
                if directReady, let directStmt {
                    sqlite3_bind_text(directStmt, 1, (item.newPath as NSString).utf8String, -1, SQLITE_TRANSIENT_VISION)
                    sqlite3_bind_text(directStmt, 2, (item.newName as NSString).utf8String, -1, SQLITE_TRANSIENT_VISION)
                    sqlite3_bind_text(directStmt, 3, (item.oldPath as NSString).utf8String, -1, SQLITE_TRANSIENT_VISION)
                    sqlite3_step(directStmt)
                    sqlite3_reset(directStmt)
                }

                // Update descendant rows if a directory was moved/renamed (escaping LIKE wildcards)
                if subReady, let subStmt {
                    sqlite3_bind_text(subStmt, 1, (item.likePattern as NSString).utf8String, -1, SQLITE_TRANSIENT_VISION)
                    var descendants: [(String, String)] = []
                    while sqlite3_step(subStmt) == SQLITE_ROW {
                        if let c = sqlite3_column_text(subStmt, 0) {
                            let p = String(cString: c)
                            if p.hasPrefix(item.oldPrefix) {
                                let rel = String(p.dropFirst(item.oldPrefix.count))
                                let dest = item.newPath == "/" ? "/\(rel)" : "\(item.newPath)/\(rel)"
                                descendants.append((p, dest))
                            }
                        }
                    }
                    sqlite3_reset(subStmt)
                    if !descendants.isEmpty, descUpdReady, let descUpdStmt {
                        for (src, dst) in descendants {
                            sqlite3_bind_text(descUpdStmt, 1, (dst as NSString).utf8String, -1, SQLITE_TRANSIENT_VISION)
                            sqlite3_bind_text(descUpdStmt, 2, (src as NSString).utf8String, -1, SQLITE_TRANSIENT_VISION)
                            sqlite3_step(descUpdStmt)
                            sqlite3_reset(descUpdStmt)
                        }
                    }
                }
            }
            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        }
    }

    public func removePaths(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let paths = urls.map { $0.standardizedFileURL.path }
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else { return }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM vision_meta WHERE path = ? OR path LIKE ? ESCAPE '\\';", -1, &stmt, nil) == SQLITE_OK {
                for p in paths {
                    let escapedPath = EverythingIndexService.escapeSQLLike(p)
                    let prefix = p == "/" ? "/%" : "\(escapedPath)/%"
                    sqlite3_bind_text(stmt, 1, (p as NSString).utf8String, -1, SQLITE_TRANSIENT_VISION)
                    sqlite3_bind_text(stmt, 2, (prefix as NSString).utf8String, -1, SQLITE_TRANSIENT_VISION)
                    sqlite3_step(stmt)
                    sqlite3_reset(stmt)
                }
            }
            sqlite3_finalize(stmt)
        }
    }

    public func saveEntry(path: String, name: String, mtime: Double, labels: String, ocrText: String) {
        saveEntriesBatch([(path, name, mtime, labels, ocrText)])
    }

    /// 语义 + OCR 检索（自动展开中文同义词，支持“小鸟”→ bird/sparrow 等）
    public func search(query: String, limit: Int = 80) -> [SemanticSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return [] }

        var synonymSet = Set<String>()
        for (cn, enList) in Self.cnToEnSynonyms {
            if trimmed.contains(cn) {
                for term in enList where term != trimmed {
                    synonymSet.insert(term)
                }
            }
        }
        var expandedTerms: [String] = [trimmed]
        expandedTerms.append(contentsOf: synonymSet.sorted().prefix(15))
        let safeLimit = max(1, min(limit, 500))

        return dbQueue.sync {
            guard let db else { return [] }
            let clauses = expandedTerms.map { _ in "(lower(labels) LIKE ? ESCAPE '\\' OR lower(ocr_text) LIKE ? ESCAPE '\\' OR lower(name) LIKE ? ESCAPE '\\')" }
            let sql = """
                SELECT path, name, labels, ocr_text FROM vision_meta
                WHERE \(clauses.joined(separator: " OR "))
                LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }

            var idx: Int32 = 1
            for term in expandedTerms {
                let escaped = term
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_")
                let pat = "%\(escaped)%"
                sqlite3_bind_text(stmt, idx, pat, -1, SQLITE_TRANSIENT_VISION); idx += 1
                sqlite3_bind_text(stmt, idx, pat, -1, SQLITE_TRANSIENT_VISION); idx += 1
                sqlite3_bind_text(stmt, idx, pat, -1, SQLITE_TRANSIENT_VISION); idx += 1
            }
            sqlite3_bind_int(stmt, idx, Int32(safeLimit))

            var hits: [SemanticSearchHit] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let cPath = sqlite3_column_text(stmt, 0),
                      let cName = sqlite3_column_text(stmt, 1) else { continue }
                let labels = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                let ocr = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                hits.append(SemanticSearchHit(
                    path: String(cString: cPath),
                    name: String(cString: cName),
                    matchedLabels: labels,
                    ocrSnippet: String(ocr.prefix(120))
                ))
            }
            return hits
        }
    }

    public func indexedImageCount() -> Int {
        dbQueue.sync {
            guard let db else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM vision_meta;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }
    }

    public func clearIndex() {
        dbQueue.sync {
            exec("DELETE FROM vision_meta;")
            exec("VACUUM;")
            exec("PRAGMA wal_checkpoint(TRUNCATE);")
            exec("PRAGMA shrink_memory;")
        }
    }

    private func isUpToDate(path: String, mtime: Double) -> Bool {
        dbQueue.sync {
            guard let db else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT mtime FROM vision_meta WHERE path = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT_VISION)
            if sqlite3_step(stmt) == SQLITE_ROW {
                let stored = sqlite3_column_double(stmt, 0)
                return abs(stored - mtime) < 1.0
            }
            return false
        }
    }

    private func loadDownsampledCGImage(url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}
