import Foundation
import AppKit
import ImageIO
import AVFoundation
import UniformTypeIdentifiers
import SQLite3
import QuickLookThumbnailing

/// 高性能 SQLite WAL 持久化缩略图 + 媒体元数据 + 哈希缓存库
/// - 零 DispatchSemaphore 阻塞：改用有界 FIFO 双级优先级调度器（可视高优 + 目录后台预加载）
/// - 混合高效管线：本地图片直走 Metal GPU / ImageIO 毫秒级解码，非图片优先系统 QuickLook 缓存并内置 AVFoundation 视频兜底，硬件 HEIC 高效编码入库
/// - 统一规范分辨率：同画质档位下任意图标缩放尺寸直接复用同一份缓存，零重复生成
/// - 批量事务落盘：200ms / 16 张合并一次 SQLite WAL 事务，杜绝高频小事务写盘
/// - 支持外置盘自定义路径与热卸载安全容错、SF_DATALESS 零下载拦截、可取消请求即时归还并发槽
public final class ThumbnailCacheDB: @unchecked Sendable {
    public static let shared = ThumbnailCacheDB()

    private struct PendingWrite {
        let path: String
        let mtimeNs: Int64
        let fileSize: Int64
        let maxDim: Int
        let jpegData: Data
    }

    private final class ThumbTask: @unchecked Sendable {
        let id = UUID()
        let requestKey: ObjectIdentifier?
        let url: URL
        let size: CGSize
        let mtimeNs: Int64
        let fileSize: Int64
        let canonicalPx: Int
        let useFastLocalImage: Bool
        let isVideo: Bool
        let isPreload: Bool
        let preloadToken: UUID?
        let completion: ((NSImage) -> Void)?
        private let stateLock = NSLock()
        private var _qlRequest: QLThumbnailGenerator.Request?
        private var _cancelled = false
        private var _finished = false
        private var _videoFallbackStarted = false

        var qlRequest: QLThumbnailGenerator.Request? {
            get { stateLock.lock(); defer { stateLock.unlock() }; return _qlRequest }
            set { stateLock.lock(); _qlRequest = newValue; stateLock.unlock() }
        }
        var cancelled: Bool {
            get { stateLock.lock(); defer { stateLock.unlock() }; return _cancelled }
            set { stateLock.lock(); _cancelled = newValue; stateLock.unlock() }
        }
        var finished: Bool {
            get { stateLock.lock(); defer { stateLock.unlock() }; return _finished }
            set { stateLock.lock(); _finished = newValue; stateLock.unlock() }
        }
        var videoFallbackStarted: Bool {
            get { stateLock.lock(); defer { stateLock.unlock() }; return _videoFallbackStarted }
            set { stateLock.lock(); _videoFallbackStarted = newValue; stateLock.unlock() }
        }

        init(
            url: URL,
            size: CGSize,
            mtimeNs: Int64,
            fileSize: Int64,
            canonicalPx: Int,
            useFastLocalImage: Bool,
            isVideo: Bool,
            isPreload: Bool,
            preloadToken: UUID?,
            qlRequest: QLThumbnailGenerator.Request?,
            completion: ((NSImage) -> Void)?
        ) {
            self.requestKey = qlRequest.map { ObjectIdentifier($0) }
            self.url = url
            self.size = size
            self.mtimeNs = mtimeNs
            self.fileSize = fileSize
            self.canonicalPx = canonicalPx
            self.useFastLocalImage = useFastLocalImage
            self.isVideo = isVideo
            self.isPreload = isPreload
            self.preloadToken = preloadToken
            self._qlRequest = qlRequest
            self.completion = completion
        }
    }

    /// 预加载条目元数据（传入已扫描到的 mtime 与 fileSize 时可零 stat syscall 直接查缓存与入队）
    public struct PreloadItem: Sendable {
        public let url: URL
        public let mtimeNs: Int64?
        public let fileSize: Int64?

        public init(url: URL, mtime: Date? = nil, fileSize: Int64? = nil) {
            self.url = url
            self.mtimeNs = mtime.map { MediaProbeService.safeMtimeNs(from: $0) }
            self.fileSize = fileSize
        }

        public init(url: URL, mtimeNs: Int64?, fileSize: Int64?) {
            self.url = url
            self.mtimeNs = mtimeNs
            self.fileSize = fileSize
        }
    }

    private let dbQueue = DispatchQueue(label: "com.nickel9740.prism.cachedb", qos: .utility)
    private let schedulerQueue = DispatchQueue(label: "com.nickel9740.prism.thumbsched", qos: .userInitiated)
    private let gpuWorkerQueue = DispatchQueue(label: "com.nickel9740.prism.thumbgpu", qos: .userInitiated, attributes: .concurrent)
    private let preloadScanQueue = DispatchQueue(label: "com.nickel9740.prism.thumbpreload", qos: .utility)
    private let viewportPrefetchQueue = DispatchQueue(label: "com.nickel9740.prism.thumbprefetch", qos: .userInitiated)

    private var highPriorityTasks: [ThumbTask] = []
    private var preloadTasks: [ThumbTask] = []
    private var activePreloadToken: UUID?
    private var inFlightPreloadKeys: Set<String> = []
    private var activeTasksByRequest: [ObjectIdentifier: ThumbTask] = [:]
    private var activeTasksByToken: [UUID: ThumbTask] = [:]
    private let cancelledTokensLock = NSLock()
    private var cancelledTokens: Set<UUID> = []
    private var cancelledTokenOrder: [UUID] = []

    /// 线程安全的离屏 NSImage 绘制器（替代 NSImage.lockFocus()，可在任意后台队列安全使用）
    private static func renderOffscreenImage(size: NSSize, draw: () -> Void) -> NSImage {
        let w = max(1, Int(ceil(size.width)))
        let h = max(1, Int(ceil(size.height)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: w,
            pixelsHigh: h,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
            return NSImage(size: size)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        draw()
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        return img
    }
    private let preloadStateLock = NSLock()
    private var preloadTokenShadow: UUID?
    private var viewportPrefetchGeneration: UInt64 = 0
    private var highPriorityPendingCount: Int = 0
    private var preloadQueuedCount: Int = 0
    /// 强持有正在执行的高优与预加载任务，杜绝 ARC 提前释放导致 activeCount 永久泄漏死锁
    private var runningTasks: [UUID: ThumbTask] = [:]
    private var activeCount: Int = 0

    private var pendingWrites: [PendingWrite] = []
    private var pendingAccessTouches: Set<String> = []
    private var writesSinceLastLRUCheck: Int = 0
    private var flushWorkItem: DispatchWorkItem?
    /// 磁盘缩略图缓存硬上限（默认 512 MB / 50,000 行），超限时按 LRU 淘汰最久未访问条目
    public var maxDiskCacheBytes: Int64 = 512 * 1024 * 1024
    public var maxThumbnailRows: Int = 50_000

    public struct PreviewPolicy: Equatable, Sendable {
        public var mode: ThumbnailCacheMode
        public var quality: ThumbnailQualityPreset
        public var preloadMode: ThumbnailPreloadMode
        public var previewImages: Bool
        public var previewVideos: Bool
        public var previewPDFAndDocs: Bool
        public var previewTextAndCode: Bool
        public var previewArchives: Bool
        public var archiveIconThumbnailCount: Int
        public var deepPreviewFolderPaths: Set<String>

        public init(
            mode: ThumbnailCacheMode = .hybridSystemThenPrism,
            quality: ThumbnailQualityPreset = .balanced,
            preloadMode: ThumbnailPreloadMode = .preloadAllInDirectory,
            previewImages: Bool = true,
            previewVideos: Bool = true,
            previewPDFAndDocs: Bool = true,
            previewTextAndCode: Bool = true,
            previewArchives: Bool = true,
            archiveIconThumbnailCount: Int = 1,
            deepPreviewFolderPaths: Set<String> = []
        ) {
            self.mode = mode
            self.quality = quality
            self.preloadMode = preloadMode
            self.previewImages = previewImages
            self.previewVideos = previewVideos
            self.previewPDFAndDocs = previewPDFAndDocs
            self.previewTextAndCode = previewTextAndCode
            self.previewArchives = previewArchives
            self.archiveIconThumbnailCount = min(4, max(1, archiveIconThumbnailCount))
            self.deepPreviewFolderPaths = deepPreviewFolderPaths
        }
    }

    private var db: OpaquePointer?
    private let memoryImageCache = NSCache<NSString, NSImage>()
    private let memoryIconCache = NSCache<NSString, NSImage>()
    private let folderCollageCache = NSCache<NSString, NSImage>()
    private let policyLock = NSLock()
    private var _previewPolicy: PreviewPolicy = PreviewPolicy()
    private var dbPath: String
    private var mountedVolumeUUID: String?
    private var volumeObserversInstalled = false
    private var volumeObserverTokens: [NSObjectProtocol] = []
    private static let schemaVersion: Int32 = 1

    private static let metalFastImageExts: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "tiff", "tif", "bmp", "gif", "avif", "icns", "ico"
    ]
    private static let imageExts: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "tiff", "tif", "bmp", "gif", "avif", "svg", "psd", "raw", "dng", "icns", "ico"
    ]
    private static let videoExts: Set<String> = [
        "mp4", "mov", "mkv", "avi", "webm", "m4v", "ts", "mts", "m2ts", "flv", "wmv", "mpg", "mpeg", "3gp"
    ]
    private static let pdfDocExts: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf", "rtfd", "epub"
    ]
    public static let liveTextExts: Set<String> = [
        "txt", "md", "markdown", "py", "swift", "js", "ts", "tsx", "jsx", "json", "xml", "yaml", "yml",
        "sh", "zsh", "bash", "log", "srt", "ass", "vtt", "csv", "html", "css", "scss", "c", "cpp", "h",
        "hpp", "m", "mm", "rs", "go", "java", "kt", "ini", "conf", "toml", "plist", "sql", "env", "gitignore", "reg", "rpt"
    ]
    private static let archiveExts: Set<String> = [
        "zip", "cbz", "rar", "cbr", "7z", "tar", "gz", "bz2", "xz", "tgz"
    ]

    public var previewPolicy: PreviewPolicy {
        policyLock.lock()
        defer { policyLock.unlock() }
        return _previewPolicy
    }

    public static var defaultCacheDirectoryURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches.appendingPathComponent("com.nickel9740.prism", isDirectory: true)
    }

    public init(customPath: String? = nil) {
        if let customPath {
            self.dbPath = customPath
            self._previewPolicy = PreviewPolicy(mode: .customSQLiteFile)
        } else {
            let cfg = ThemeConfig.load()
            self._previewPolicy = PreviewPolicy(
                mode: cfg.thumbnailCacheMode,
                quality: cfg.thumbnailQuality,
                preloadMode: cfg.thumbnailPreloadMode,
                previewImages: cfg.previewImages,
                previewVideos: cfg.previewVideos,
                previewPDFAndDocs: cfg.previewPDFAndDocs,
                previewTextAndCode: cfg.previewTextAndCode,
                previewArchives: cfg.previewArchives,
                archiveIconThumbnailCount: cfg.archiveIconThumbnailCount,
                deepPreviewFolderPaths: Set(cfg.deepPreviewFolderPaths.map { ($0 as NSString).standardizingPath })
            )
            if let savedFile = cfg.customThumbnailCacheFile, !savedFile.isEmpty {
                let fileURL = URL(fileURLWithPath: savedFile)
                try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                self.dbPath = fileURL.path
            } else if let savedDir = cfg.customThumbnailCacheDir, !savedDir.isEmpty {
                let dirURL = URL(fileURLWithPath: savedDir, isDirectory: true)
                try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                self.dbPath = dirURL.appendingPathComponent("PrismCache.sqlite").path
            } else {
                let dir = Self.defaultCacheDirectoryURL
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                self.dbPath = dir.appendingPathComponent("PrismCache.sqlite").path
            }
        }

        memoryIconCache.countLimit = 512
        folderCollageCache.totalCostLimit = 24 * 1024 * 1024
        folderCollageCache.countLimit = 192
        applyMemoryCacheLimitsForPolicy()

        dbQueue.sync {
            if self.usesDiskSQLite {
                self.openAndMigrate()
            }
        }
        installVolumeObservers()
        if customPath == nil {
            dbQueue.asyncAfter(deadline: .now() + 30.0) { [weak self] in
                guard let self, self.usesDiskSQLite else { return }
                _ = self.enforceLRUCacheLimitLocked()
            }
        }
    }

    deinit {
        for token in volumeObserverTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        volumeObserverTokens.removeAll()
        flushWorkItem?.cancel()
        flushWorkItem = nil
        flushPendingWritesLocked()
        if let db = self.db {
            sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_close(db)
            self.db = nil
        }
    }

    /// 根据当前预加载策略动态配置 L1 内存位图缓存上限（全目录预加载支持千级项目常驻内存，关窗即释放）
    private func applyMemoryCacheLimitsForPolicy() {
        switch previewPolicy.preloadMode {
        case .preloadAllInDirectory:
            memoryImageCache.totalCostLimit = 384 * 1024 * 1024 // ~1500-2500 张 256px 解码位图常驻 L1 内存
            memoryImageCache.countLimit = 3000
        case .visibleFirst:
            memoryImageCache.totalCostLimit = 128 * 1024 * 1024
            memoryImageCache.countLimit = 1000
        case .onDemandOnly:
            memoryImageCache.totalCostLimit = 64 * 1024 * 1024
            memoryImageCache.countLimit = 512
        }
    }

    /// 结合当前预加载策略给出 MemoryManager 巡检应尊重的最低常驻内存红线，防止活动浏览期间误清空 L1 缓存
    public func recommendedMemorySoftLimitMB() -> Int {
        switch previewPolicy.preloadMode {
        case .preloadAllInDirectory: return 640
        case .visibleFirst: return 384
        case .onDemandOnly: return 280
        }
    }

    public var l1CacheCostLimitBytes: Int { memoryImageCache.totalCostLimit }
    public var l1CacheCountLimit: Int { memoryImageCache.countLimit }

    public var currentDatabasePath: String {
        dbQueue.sync { dbPath }
    }

    private var usesDiskSQLite: Bool {
        let m = previewPolicy.mode
        return m == .hybridSystemThenPrism || m == .customSQLiteFile
    }

    /// 同步应用用户的缩略图预览类别、画质档位、预加载优先级与缓存模式策略
    public func configurePreviewPolicy(_ policy: PreviewPolicy, customCacheFilePath: String? = nil) {
        let prevPolicy = previewPolicy
        let prevUsedDisk = (prevPolicy.mode == .hybridSystemThenPrism || prevPolicy.mode == .customSQLiteFile)
        let nowUsesDisk = (policy.mode == .hybridSystemThenPrism || policy.mode == .customSQLiteFile)
        policyLock.lock()
        _previewPolicy = policy
        policyLock.unlock()

        applyMemoryCacheLimitsForPolicy()
        if prevPolicy.mode != policy.mode
            || prevPolicy.quality != policy.quality
            || prevPolicy.previewArchives != policy.previewArchives
            || prevPolicy.archiveIconThumbnailCount != policy.archiveIconThumbnailCount
            || prevPolicy.deepPreviewFolderPaths != policy.deepPreviewFolderPaths {
            memoryImageCache.removeAllObjects()
            folderCollageCache.removeAllObjects()
        }
        if policy.preloadMode == .onDemandOnly {
            cancelAllPreloads()
        }

        if nowUsesDisk, let customCacheFilePath, !customCacheFilePath.isEmpty {
            switchCacheFile(to: URL(fileURLWithPath: customCacheFilePath))
        } else if nowUsesDisk {
            dbQueue.sync {
                if self.db == nil {
                    self.openAndMigrate()
                }
            }
        } else if prevUsedDisk && !nowUsesDisk {
            dbQueue.sync {
                self.flushPendingWritesLocked()
                self.closeDatabaseLocked()
            }
        }
    }

    /// 切换 SQLite 缓存库存放目录（支持放到外置高速 SSD 或其他卷）
    public func switchCacheDirectory(to directoryURL: URL?) {
        let targetDir = directoryURL ?? Self.defaultCacheDirectoryURL
        try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        switchCacheFile(to: targetDir.appendingPathComponent("PrismCache.sqlite"))
    }

    /// 切换为指定路径的单一独立缓存库文件 (.sqlite)
    public func switchCacheFile(to fileURL: URL) {
        let parentDir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let newPath = fileURL.path

        dbQueue.sync {
            flushPendingWritesLocked()
            closeDatabaseLocked()
            self.dbPath = newPath
            if self.usesDiskSQLite {
                self.openAndMigrate()
            }
        }
    }

    /// 完整迁移当前缓存库文件到新位置（自动合并 WAL 后以临时文件拷贝 + 原子替换迁移，失败自动回滚重连原库）
    public func moveCacheFile(to destinationFileURL: URL) throws {
        let fm = FileManager.default
        let destDir = destinationFileURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        try dbQueue.sync {
            flushPendingWritesLocked()
            if let db = self.db {
                sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            }
            closeDatabaseLocked()

            defer {
                if self.db == nil && self.usesDiskSQLite {
                    self.openAndMigrate()
                }
            }

            let oldPath = self.dbPath
            let newPath = destinationFileURL.path
            if oldPath != newPath && fm.fileExists(atPath: oldPath) {
                let tmpURL = destDir.appendingPathComponent(".\(destinationFileURL.lastPathComponent).prism_move_\(UUID().uuidString)")
                try? fm.removeItem(at: tmpURL)
                do {
                    try fm.copyItem(at: URL(fileURLWithPath: oldPath), to: tmpURL)
                    if fm.fileExists(atPath: newPath) {
                        _ = try fm.replaceItemAt(destinationFileURL, withItemAt: tmpURL)
                    } else {
                        try fm.moveItem(at: tmpURL, to: destinationFileURL)
                    }
                    // Only remove stale target WAL/SHM after the replacement DB is safely committed in place
                    try? fm.removeItem(atPath: newPath + "-wal")
                    try? fm.removeItem(atPath: newPath + "-shm")
                    try? fm.removeItem(atPath: oldPath)
                    try? fm.removeItem(atPath: oldPath + "-wal")
                    try? fm.removeItem(atPath: oldPath + "-shm")
                } catch {
                    try? fm.removeItem(at: tmpURL)
                    throw error
                }
            }
            self.dbPath = newPath
        }
    }

    /// 根据用户自定义的预览类别开关判断该文件是否应生成内容缩略图
    public func shouldGenerateThumbnail(for url: URL) -> Bool {
        let policy = previewPolicy
        let ext = url.pathExtension.lowercased()
        if Self.imageExts.contains(ext) { return policy.previewImages }
        if Self.videoExts.contains(ext) { return policy.previewVideos }
        if Self.pdfDocExts.contains(ext) { return policy.previewPDFAndDocs }
        if Self.liveTextExts.contains(ext) { return policy.previewTextAndCode }
        if Self.archiveExts.contains(ext) { return policy.previewArchives }
        return policy.previewPDFAndDocs
    }

    /// 实时渲染纯文本 / 代码文件的第一页缩略图（仅读取头部 4KB，纯内存即时生成，绝不写入磁盘缓存）
    public static func renderLiveFirstPageTextThumbnail(for url: URL, size: CGSize) -> NSImage? {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) { return nil }
        let resolved = url.resolvingSymlinksInPath()
        if resolved.path != url.path && CloudGuard.isDatalessOrSymlinkTargetDataless(resolved) { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let headData = (try? handle.read(upToCount: 4096)) ?? Data()
        let rawText: String
        if let utf8 = String(data: headData, encoding: .utf8) {
            rawText = utf8
        } else if let utf16 = String(data: headData, encoding: .utf16) {
            rawText = utf16
        } else if let latin1 = String(data: headData, encoding: .isoLatin1) {
            rawText = latin1
        } else {
            return nil
        }

        let lines = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .prefix(20)
            .map { line -> String in
                if line.count > 64 { return String(line.prefix(64)) + "…" }
                return line
            }
        let pageText = lines.joined(separator: "\n")

        let maxDim = max(120, min(320, max(size.width, size.height)))
        let pageSize = NSSize(width: round(maxDim * 0.78), height: round(maxDim))
        return Self.renderOffscreenImage(size: pageSize) {
            let bounds = NSRect(origin: .zero, size: pageSize)
            let cardRect = bounds.insetBy(dx: 3, dy: 3)
            let path = NSBezierPath(roundedRect: cardRect, xRadius: 5, yRadius: 5)
            NSColor(calibratedWhite: 0.985, alpha: 1.0).setFill()
            path.fill()
            NSColor(calibratedWhite: 0.78, alpha: 1.0).setStroke()
            path.lineWidth = 1.0
            path.stroke()

            // 顶部扩展名小条
            let extLabel = url.pathExtension.uppercased()
            if !extLabel.isEmpty {
                let badgeRect = NSRect(x: cardRect.minX + 8, y: cardRect.maxY - 18, width: cardRect.width - 16, height: 12)
                let badgeAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedSystemFont(ofSize: 8.5, weight: .semibold),
                    .foregroundColor: NSColor(calibratedWhite: 0.42, alpha: 1.0)
                ]
                (extLabel as NSString).draw(in: badgeRect, withAttributes: badgeAttrs)

                let div = NSBezierPath()
                div.move(to: NSPoint(x: cardRect.minX + 8, y: cardRect.maxY - 21))
                div.line(to: NSPoint(x: cardRect.maxX - 8, y: cardRect.maxY - 21))
                NSColor(calibratedWhite: 0.88, alpha: 1.0).setStroke()
                div.lineWidth = 0.75
                div.stroke()
            }

            let para = NSMutableParagraphStyle()
            para.lineSpacing = 1.6
            para.lineBreakMode = .byTruncatingTail
            let textAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: max(6.5, min(8.5, pageSize.height / 28.0)), weight: .regular),
                .foregroundColor: NSColor(calibratedWhite: 0.14, alpha: 1.0),
                .paragraphStyle: para
            ]
            let textRect = NSRect(x: cardRect.minX + 8, y: cardRect.minY + 8, width: cardRect.width - 16, height: cardRect.height - 34)
            (pageText as NSString).draw(in: textRect, withAttributes: textAttrs)
        }
    }

    private static func isPath(_ path: String, underVolume volPath: String) -> Bool {
        let prefix = volPath.hasSuffix("/") ? volPath : volPath + "/"
        return path == volPath || path.hasPrefix(prefix)
    }

    private func installVolumeObservers() {
        guard !volumeObserversInstalled else { return }
        volumeObserversInstalled = true
        let nc = NSWorkspace.shared.notificationCenter

        // 外置盘准备推出前，立刻刷盘、checkpoint 并关闭 SQLite
        let unmountToken = nc.addObserver(forName: NSWorkspace.willUnmountNotification, object: nil, queue: nil) { [weak self] note in
            guard let self,
                  let volURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            self.dbQueue.sync {
                if Self.isPath(self.dbPath, underVolume: volURL.path) {
                    self.flushPendingWritesLocked()
                    self.closeDatabaseLocked()
                }
            }
        }
        volumeObserverTokens.append(unmountToken)

        // 外置盘重新挂载时，校验 volumeUUID 并自动重连 SQLite
        let mountToken = nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: nil) { [weak self] note in
            guard let self,
                  let volURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            let vals = try? volURL.resourceValues(forKeys: [.volumeUUIDStringKey])
            let mountedUUID = vals?.volumeUUIDString
            self.dbQueue.async {
                guard self.db == nil else { return }
                if (mountedUUID != nil && mountedUUID == self.mountedVolumeUUID) || Self.isPath(self.dbPath, underVolume: volURL.path) {
                    if FileManager.default.fileExists(atPath: (self.dbPath as NSString).deletingLastPathComponent) {
                        self.openAndMigrate()
                    }
                }
            }
        }
        volumeObserverTokens.append(mountToken)
    }

    private func closeDatabaseLocked() {
        if let db {
            sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_close(db)
            self.db = nil
        }
    }

    private func openAndMigrate() {
        let parentDir = (dbPath as NSString).deletingLastPathComponent
        guard FileManager.default.fileExists(atPath: parentDir) else {
            self.db = nil
            return
        }

        let parentURL = URL(fileURLWithPath: parentDir)
        mountedVolumeUUID = (try? parentURL.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString

        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbPath, &db, flags, nil) != SQLITE_OK {
            if let db { sqlite3_close(db) }
            self.db = nil
            try? FileManager.default.removeItem(atPath: dbPath)
            try? FileManager.default.removeItem(atPath: dbPath + "-wal")
            try? FileManager.default.removeItem(atPath: dbPath + "-shm")
            guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK else { return }
        }

        if let db { sqlite3_busy_timeout(db, 3000) }
        exec("PRAGMA auto_vacuum = INCREMENTAL;")
        exec("PRAGMA journal_mode = WAL;")
        exec("PRAGMA wal_autocheckpoint = 1000;")
        exec("PRAGMA synchronous = NORMAL;")
        exec("PRAGMA cache_size = -4000;") // 限制 SQLite 页缓存 ≤ 4MB
        exec("PRAGMA temp_store = MEMORY;")
        CloudGuard.hardenPrivateSQLitePermissions(dbPath: dbPath)

        var currentVersion: Int32 = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                currentVersion = sqlite3_column_int(stmt, 0)
            }
        }
        sqlite3_finalize(stmt)

        if currentVersion != Self.schemaVersion {
            exec("DROP TABLE IF EXISTS thumbnails;")
            exec("DROP TABLE IF EXISTS file_metadata;")
            exec("PRAGMA user_version = \(Self.schemaVersion);")
        }

        exec("""
        CREATE TABLE IF NOT EXISTS thumbnails (
            path TEXT PRIMARY KEY,
            mtime_ns INTEGER NOT NULL,
            file_size INTEGER NOT NULL,
            max_dim INTEGER NOT NULL,
            blob BLOB NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_thumbnails_updated_at ON thumbnails(updated_at);
        """)

        exec("""
        CREATE TABLE IF NOT EXISTS file_metadata (
            path TEXT PRIMARY KEY,
            mtime_ns INTEGER NOT NULL,
            file_size INTEGER NOT NULL,
            sha256 TEXT,
            media_json BLOB,
            updated_at REAL NOT NULL
        );
        """)

        // 历史库若为 auto_vacuum = 0，一次性迁移至 INCREMENTAL(2) 使 incremental_vacuum 真正生效
        var avMode: Int32 = 0
        var avStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA auto_vacuum;", -1, &avStmt, nil) == SQLITE_OK {
            if sqlite3_step(avStmt) == SQLITE_ROW {
                avMode = sqlite3_column_int(avStmt, 0)
            }
        }
        sqlite3_finalize(avStmt)
        if avMode != 2 {
            exec("PRAGMA auto_vacuum = INCREMENTAL;")
            exec("VACUUM;")
            exec("PRAGMA wal_checkpoint(TRUNCATE);")
        }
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

    /// 查询当前 SQLite 缓存库的 auto_vacuum 模式（0=NONE, 1=FULL, 2=INCREMENTAL）
    public func currentAutoVacuumMode() -> Int32 {
        dbQueue.sync {
            guard let db else { return -1 }
            var mode: Int32 = -1
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "PRAGMA auto_vacuum;", -1, &stmt, nil) == SQLITE_OK {
                if sqlite3_step(stmt) == SQLITE_ROW {
                    mode = sqlite3_column_int(stmt, 0)
                }
            }
            sqlite3_finalize(stmt)
            return mode
        }
    }

    private static let perPathIconExts: Set<String> = [
        "app", "pkg", "mpkg", "prefpane", "bundle", "plugin", "appex",
        "icns", "alias", "webloc", "inetloc", "framework", "kext", "xpc",
        "xcodeproj", "xcworkspace", "playground", "rtfd"
    ]

    /// 解析替身 (Alias) 或符号链接 (Symlink) 的目标路径（不弹窗、不自动挂载远端卷）
    public static func resolveAliasOrSymlinkTarget(for url: URL) -> URL? {
        let vals = try? url.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
        let isAlias = vals?.isAliasFile ?? false
        let isSymlink = vals?.isSymbolicLink ?? false
        guard isAlias || isSymlink else { return nil }

        if isAlias {
            if let resolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]),
               resolved.standardizedFileURL.path != url.standardizedFileURL.path,
               FileManager.default.fileExists(atPath: resolved.path) {
                return resolved
            }
        }
        if isSymlink {
            let resolved = url.resolvingSymlinksInPath()
            if resolved.standardizedFileURL.path != url.standardizedFileURL.path,
               FileManager.default.fileExists(atPath: resolved.path) {
                return resolved
            }
        }
        return nil
    }

    /// 在目标图标或缩略图左下角叠加清晰的原生风格弯箭头替身角标
    public static func composeAliasBadge(onto baseImage: NSImage, canvasSize: CGSize = CGSize(width: 128, height: 128)) -> NSImage {
        let targetSize = NSSize(
            width: max(32, canvasSize.width > 0 ? canvasSize.width : 128),
            height: max(32, canvasSize.height > 0 ? canvasSize.height : 128)
        )
        return Self.renderOffscreenImage(size: targetSize) {
            baseImage.draw(
                in: NSRect(origin: .zero, size: targetSize),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )

            let minDim = min(targetSize.width, targetSize.height)
            let badgeDim = max(14, round(minDim * 0.28))
            let inset = max(2, round(minDim * 0.05))
            let badgeRect = NSRect(x: inset, y: inset, width: badgeDim, height: badgeDim)

            // 白色圆角底框 + 柔和描边
            let bgPath = NSBezierPath(roundedRect: badgeRect, xRadius: badgeDim * 0.22, yRadius: badgeDim * 0.22)
            NSColor(calibratedWhite: 0.98, alpha: 0.96).setFill()
            bgPath.fill()
            NSColor(calibratedWhite: 0.0, alpha: 0.28).setStroke()
            bgPath.lineWidth = max(0.75, badgeDim * 0.045)
            bgPath.stroke()

            // 经典右上指向弯曲箭头
            let arrow = NSBezierPath()
            let x0 = badgeRect.minX + badgeDim * 0.22
            let y0 = badgeRect.minY + badgeDim * 0.24
            let xTip = badgeRect.minX + badgeDim * 0.78
            let yTip = badgeRect.minY + badgeDim * 0.74
            arrow.move(to: NSPoint(x: x0, y: y0))
            arrow.curve(
                to: NSPoint(x: xTip - badgeDim * 0.08, y: yTip),
                controlPoint1: NSPoint(x: x0 + badgeDim * 0.04, y: badgeRect.minY + badgeDim * 0.66),
                controlPoint2: NSPoint(x: badgeRect.minX + badgeDim * 0.42, y: yTip)
            )
            arrow.lineWidth = max(1.6, badgeDim * 0.115)
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            NSColor(calibratedWhite: 0.12, alpha: 0.96).setStroke()
            arrow.stroke()

            // 箭头头部三角形
            let head = NSBezierPath()
            let headLen = badgeDim * 0.28
            head.move(to: NSPoint(x: xTip, y: yTip))
            head.line(to: NSPoint(x: xTip - headLen, y: yTip + headLen * 0.56))
            head.line(to: NSPoint(x: xTip - headLen * 0.88, y: yTip - headLen * 0.56))
            head.close()
            NSColor(calibratedWhite: 0.12, alpha: 0.96).setFill()
            head.fill()
        }
    }

    private static let customIconProbeQueue = DispatchQueue(label: "com.prism.customIconProbe", qos: .utility)
    private static let customIconProbeLock = NSLock()
    private static var customIconProbeInFlight: Set<String> = []

    /// 低优先级后台按需回填冷启动列表模式中未探测过自定义图标的普通文件标志（零主线程 I/O）
    private func scheduleBackgroundCustomIconProbeIfNeeded(for url: URL) {
        let stdPath = url.standardizedFileURL.path
        Self.customIconProbeLock.lock()
        if Self.customIconProbeInFlight.count > 4096 {
            Self.customIconProbeInFlight.removeAll(keepingCapacity: true)
        }
        let inserted = Self.customIconProbeInFlight.insert(stdPath).inserted
        Self.customIconProbeLock.unlock()
        guard inserted else { return }
        Self.customIconProbeQueue.async { [weak self] in
            defer {
                Self.customIconProbeLock.lock()
                Self.customIconProbeInFlight.remove(stdPath)
                Self.customIconProbeLock.unlock()
            }
            if CustomIconService.shared.hasCustomIcon(at: url) {
                self?.memoryIconCache.removeObject(forKey: "path:\(stdPath)" as NSString)
            }
        }
    }

    /// 零磁盘 syscall 快速图标查询（已知文件元信息时优先命中纯内存自定义图标标志或扩展名内存缓存，绝不在主线程做 fileExists/getxattr）
    public func fileIconFast(for url: URL, isDirectory: Bool, isPackage: Bool, isSymlink: Bool) -> NSImage {
        let ext = url.pathExtension.lowercased()
        if !isDirectory && !isPackage && !isSymlink && !ext.isEmpty && !Self.perPathIconExts.contains(ext) {
            let cachedFlag = CustomIconService.shared.cachedHasCustomIcon(at: url)
            if cachedFlag == true {
                let pathKey = "path:\(url.standardizedFileURL.path)" as NSString
                if let cached = memoryIconCache.object(forKey: pathKey) {
                    return cached
                }
                let icon = NSWorkspace.shared.icon(forFile: url.path)
                memoryIconCache.setObject(icon, forKey: pathKey)
                return icon
            } else if cachedFlag == nil {
                scheduleBackgroundCustomIconProbeIfNeeded(for: url)
            }
            let key = "ext:\(ext)" as NSString
            if let cached = memoryIconCache.object(forKey: key) {
                return cached
            }
            let icon: NSImage
            if ext == "prismaddon", let docIcon = Self.prismAddonDocIcon {
                icon = docIcon
            } else {
                icon = NSWorkspace.shared.icon(forFile: url.path)
            }
            memoryIconCache.setObject(icon, forKey: key)
            return icon
        }
        return fileIcon(for: url)
    }

    /// 内置 `.prismaddon` 专属折角文档图标（即使系统 LaunchServices 尚未刷新图标缓存，Prism 内也能即时渲染）
    public static let prismAddonDocIcon: NSImage? = {
        if let icnsURL = Bundle.main.url(forResource: "PrismAddonDoc", withExtension: "icns"),
           let img = NSImage(contentsOf: icnsURL) {
            return img
        }
        return nil
    }()

    public func fileIcon(for url: URL) -> NSImage {
        let ext = url.pathExtension.lowercased()
        let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isAliasFileKey, .isSymbolicLinkKey])
        let isAliasOrSymlink = (vals?.isAliasFile ?? false) || (vals?.isSymbolicLink ?? false)
        let cachedFlag = CustomIconService.shared.cachedHasCustomIcon(at: url)
        if cachedFlag == nil {
            scheduleBackgroundCustomIconProbeIfNeeded(for: url)
        }
        let hasCustom = cachedFlag ?? false
        let needsPerPathKey = hasCustom
            || ext.isEmpty
            || Self.perPathIconExts.contains(ext)
            || (vals?.isDirectory ?? false)
            || (vals?.isPackage ?? false)
            || isAliasOrSymlink

        let key = needsPerPathKey ? "path:\(url.standardizedFileURL.path)" : "ext:\(ext)"
        if let cached = memoryIconCache.object(forKey: key as NSString) {
            return cached
        }
        let icon: NSImage
        if isAliasOrSymlink, let target = Self.resolveAliasOrSymlinkTarget(for: url) {
            let targetIcon: NSImage
            if target.pathExtension.lowercased() == "prismaddon", let docIcon = Self.prismAddonDocIcon {
                targetIcon = docIcon
            } else {
                targetIcon = NSWorkspace.shared.icon(forFile: target.path)
            }
            icon = Self.composeAliasBadge(onto: targetIcon, canvasSize: CGSize(width: 128, height: 128))
        } else if ext == "prismaddon", !hasCustom, !(vals?.isDirectory ?? false), !(vals?.isPackage ?? false), let docIcon = Self.prismAddonDocIcon {
            icon = docIcon
        } else {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        }
        memoryIconCache.setObject(icon, forKey: key as NSString)
        return icon
    }

    /// 立即失效指定文件或文件夹的图标、内存缩略图、文件夹拼贴与磁盘缓存
    public func invalidateIconAndThumbnail(for url: URL, resetCustomIconFlag: Bool = true) {
        invalidateIconsAndThumbnails(for: [url], resetCustomIconFlags: resetCustomIconFlag)
    }

    /// 批量失效多个文件或文件夹的自定义图标与缩略图缓存（单次清理 L1，避免循环 N 次全清抖动）
    public func invalidateIconsAndThumbnails(for urls: [URL], resetCustomIconFlags: Bool = true) {
        guard !urls.isEmpty else { return }
        if resetCustomIconFlags {
            CustomIconService.shared.invalidateCustomIconFlags(for: urls)
        }
        let stdPaths = urls.map { $0.standardizedFileURL.path }
        for stdPath in stdPaths {
            memoryIconCache.removeObject(forKey: "path:\(stdPath)" as NSString)
        }
        memoryImageCache.removeAllObjects()
        folderCollageCache.removeAllObjects()
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else { return }
            let sql = "DELETE FROM thumbnails WHERE path = ? OR path LIKE ? ESCAPE '\\';"
            for stdPath in stdPaths {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, (stdPath as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    let escaped = Self.escapeSQLiteLike(stdPath)
                    let likePattern = "\(escaped)#arch:%"
                    sqlite3_bind_text(stmt, 2, (likePattern as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_step(stmt)
                }
                sqlite3_finalize(stmt)
            }
        }
    }

    /// 转义 SQLite `LIKE` 通配符（`\`、`%`、`_`），避免含 `%`/`_` 的路径误删其它缩略图缓存
    public static func escapeSQLiteLike(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// 当前画质档位对应的统一规范像素分辨率（列表 / 网格 / 画廊缩放滑块拖动时统一复用此缓存，零重复生成）
    public func canonicalBucketPixels() -> Int {
        previewPolicy.quality.canonicalPixels
    }

    /// 硬件高效编码：优先使用 Apple Silicon 硬件加速 HEIC（体积较 JPEG 小 ~45%），不支持时自动回退 JPEG
    private static func encodeEfficientThumbnail(from cgImage: CGImage, quality: CGFloat = 0.80) -> Data? {
        for uti in [UTType.heic.identifier, UTType.jpeg.identifier] {
            let mutableData = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(mutableData, uti as CFString, 1, nil) {
                let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
                CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
                if CGImageDestinationFinalize(dest), mutableData.length > 0 {
                    return mutableData as Data
                }
            }
        }
        return nil
    }

    /// 进程内零 XPC 毫秒级图片缩略图解码（彻底杜绝 QuickLook XPC 并发限流导致的通用 PNG/JPG 图标回退）
    private static func decodeImageThumbnailFast(url: URL, maxPixelSize: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// 视频文件兜底抽帧（当系统 QuickLook 无现成视频缩略图时，使用 macOS 15 异步 AVAssetImageGenerator 硬件解码抽取首帧）
    private static func decodeVideoThumbnailFast(url: URL, maxPixelSize: Int, completion: @escaping @Sendable (CGImage?) -> Void) {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: max(64, maxPixelSize), height: max(64, maxPixelSize))
        let targetTime = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.generateCGImageAsynchronously(for: targetTime) { cg, _, _ in
            if let cg {
                completion(cg)
            } else {
                gen.generateCGImageAsynchronously(for: .zero) { cgZero, _, _ in
                    completion(cgZero)
                }
            }
        }
    }

    /// 将请求尺寸量化到固定档位（仅用于纯内存实时文本预览与文件夹四宫格拼贴）
    private static func quantizedDim(_ raw: Int) -> Int {
        if raw <= 64 { return 64 }
        if raw <= 160 { return 160 }
        if raw <= 440 { return 440 }
        return 960
    }

    /// 保持 CGImage 原始像素宽高比构造 NSImage，防止非 1:1 图片/视频缩略图被强制挤压成正方形
    private static func aspectPreservingImage(from cgImage: CGImage) -> NSImage {
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    /// 按解码后真实 RGBA 位图字节数计费（防止压缩体积低估 12x 导致 NSCache 膨胀至 400MB+）
    private static func decodedBitmapCost(cgImage: CGImage) -> Int {
        max(4096, cgImage.bytesPerRow * cgImage.height)
    }

    private static func decodedBitmapCost(nsImage: NSImage) -> Int {
        if let rep = nsImage.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return max(4096, rep.pixelsWide * rep.pixelsHigh * 4)
        }
        return max(4096, Int(nsImage.size.width * nsImage.size.height * 16))
    }

    /// 后台预解码 HEIC/JPEG 二进制为就绪 CGImage，彻底消除主线程绘制时的隐式解码卡顿
    private static func decodePrewarmedImage(from data: Data) -> (image: NSImage, cost: Int)? {
        if let src = CGImageSourceCreateWithData(data as CFData, nil) {
            let opts: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldCache: true
            ]
            if let cg = CGImageSourceCreateImageAtIndex(src, 0, opts as CFDictionary) {
                return (aspectPreservingImage(from: cg), decodedBitmapCost(cgImage: cg))
            }
        }
        guard let fallback = NSImage(data: data) else { return nil }
        return (fallback, decodedBitmapCost(nsImage: fallback))
    }

    /// 零磁盘 I/O、零 syscall 的纯 L1 内存缩略图快查（供高速滚动时单元格同步命中直出）
    public func cachedMemoryThumbnail(for url: URL, knownMtime: Date?, knownSize: Int64?) -> NSImage? {
        guard let knownMtime, let knownSize else { return nil }
        let mtimeNs = MediaProbeService.safeMtimeNs(from: knownMtime)
        let bucket = canonicalBucketPixels()
        let memKey = "\(url.path)|\(mtimeNs)|\(knownSize)|\(bucket)" as NSString
        return memoryImageCache.object(forKey: memKey)
    }

    private func readBlobFromSQLiteLocked(path: String, mtimeNs: Int64, fileSize: Int64, bucket: Int) -> Data? {
        // 先查尚未落盘的写缓冲（最多 16 条，O(1) 零磁盘刷写）
        for pending in pendingWrites.reversed() {
            if pending.path == path && pending.mtimeNs == mtimeNs && pending.fileSize == fileSize && pending.maxDim >= bucket {
                return pending.jpegData
            }
        }
        guard let db else { return nil }
        var blobData: Data?
        var stmt: OpaquePointer?
        let sql = "SELECT blob FROM thumbnails WHERE path = ? AND mtime_ns = ? AND file_size = ? AND max_dim >= ? LIMIT 1;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int64(stmt, 2, mtimeNs)
            sqlite3_bind_int64(stmt, 3, fileSize)
            sqlite3_bind_int(stmt, 4, Int32(bucket))
            if sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) {
                let len = Int(sqlite3_column_bytes(stmt, 0))
                blobData = Data(bytes: bytes, count: len)
                if pendingAccessTouches.count < 512 {
                    pendingAccessTouches.insert(path)
                }
            }
        }
        sqlite3_finalize(stmt)
        return blobData
    }

    public func getCachedThumbnail(path: String, mtimeNs: Int64, fileSize: Int64, maxDim: Int = 256) -> NSImage? {
        let bucket = canonicalBucketPixels()
        let memKey = "\(path)|\(mtimeNs)|\(fileSize)|\(bucket)" as NSString
        if let img = memoryImageCache.object(forKey: memKey) {
            return img
        }

        guard usesDiskSQLite else { return nil }

        var blobData: Data?
        dbQueue.sync {
            blobData = readBlobFromSQLiteLocked(path: path, mtimeNs: mtimeNs, fileSize: fileSize, bucket: bucket)
        }

        guard let data = blobData, let decoded = Self.decodePrewarmedImage(from: data) else { return nil }
        memoryImageCache.setObject(decoded.image, forKey: memKey, cost: decoded.cost)
        return decoded.image
    }

    public func saveThumbnail(cgImage: CGImage, size: NSSize, path: String, mtimeNs: Int64, fileSize: Int64, maxDim: Int = 256) {
        let bucket = canonicalBucketPixels()
        let nsImage = Self.aspectPreservingImage(from: cgImage)
        let memKey = "\(path)|\(mtimeNs)|\(fileSize)|\(bucket)" as NSString
        memoryImageCache.setObject(nsImage, forKey: memKey, cost: Self.decodedBitmapCost(cgImage: cgImage))
        guard usesDiskSQLite else { return }
        guard let encoded = Self.encodeEfficientThumbnail(from: cgImage, quality: previewPolicy.quality.compressionQuality) else { return }
        enqueueThumbnailWrite(encoded, path: path, mtimeNs: mtimeNs, fileSize: fileSize, maxDim: bucket)
    }

    public func saveThumbnail(_ image: NSImage, path: String, mtimeNs: Int64, fileSize: Int64, maxDim: Int = 256) {
        let bucket = canonicalBucketPixels()
        let memKey = "\(path)|\(mtimeNs)|\(fileSize)|\(bucket)" as NSString
        var rect = NSRect(origin: .zero, size: image.size)
        if let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            memoryImageCache.setObject(image, forKey: memKey, cost: Self.decodedBitmapCost(cgImage: cg))
            guard usesDiskSQLite else { return }
            if let encoded = Self.encodeEfficientThumbnail(from: cg, quality: previewPolicy.quality.compressionQuality) {
                enqueueThumbnailWrite(encoded, path: path, mtimeNs: mtimeNs, fileSize: fileSize, maxDim: bucket)
            }
        } else {
            memoryImageCache.setObject(image, forKey: memKey, cost: Self.decodedBitmapCost(nsImage: image))
        }
    }

    /// 批量事务缓冲落盘：200ms 防抖或满 16 条即合并为单次 WAL 事务，减少磁盘刷写次数 10x+
    private func enqueueThumbnailWrite(_ jpegData: Data, path: String, mtimeNs: Int64, fileSize: Int64, maxDim: Int) {
        dbQueue.async { [weak self] in
            guard let self else { return }
            self.pendingWrites.append(PendingWrite(path: path, mtimeNs: mtimeNs, fileSize: fileSize, maxDim: maxDim, jpegData: jpegData))
            if self.pendingWrites.count >= 16 {
                self.flushWorkItem?.cancel()
                self.flushWorkItem = nil
                self.flushPendingWritesLocked()
            } else if self.flushWorkItem == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.flushWorkItem = nil
                    self.flushPendingWritesLocked()
                }
                self.flushWorkItem = work
                self.dbQueue.asyncAfter(deadline: .now() + 0.2, execute: work)
            }
        }
    }

    private func flushPendingWritesLocked() {
        guard (!pendingWrites.isEmpty || !pendingAccessTouches.isEmpty), let db else { return }
        let batch = pendingWrites
        let touches = pendingAccessTouches

        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            return
        }
        let now = Date().timeIntervalSince1970
        var allOK = true

        if !batch.isEmpty {
            var stmt: OpaquePointer?
            let sql = """
            INSERT INTO thumbnails(path, mtime_ns, file_size, max_dim, blob, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
              mtime_ns = excluded.mtime_ns,
              file_size = excluded.file_size,
              max_dim = excluded.max_dim,
              blob = excluded.blob,
              updated_at = excluded.updated_at;
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                for item in batch {
                    sqlite3_bind_text(stmt, 1, item.path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_bind_int64(stmt, 2, item.mtimeNs)
                    sqlite3_bind_int64(stmt, 3, item.fileSize)
                    sqlite3_bind_int(stmt, 4, Int32(item.maxDim))
                    _ = item.jpegData.withUnsafeBytes { rawBuf in
                        sqlite3_bind_blob(stmt, 5, rawBuf.baseAddress, Int32(item.jpegData.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    }
                    sqlite3_bind_double(stmt, 6, now)
                    if sqlite3_step(stmt) != SQLITE_DONE {
                        allOK = false
                    }
                    sqlite3_reset(stmt)
                }
            } else {
                allOK = false
            }
            sqlite3_finalize(stmt)
        }

        if allOK && !touches.isEmpty {
            var touchStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "UPDATE thumbnails SET updated_at = ? WHERE path = ?;", -1, &touchStmt, nil) == SQLITE_OK {
                for p in touches {
                    sqlite3_bind_double(touchStmt, 1, now)
                    sqlite3_bind_text(touchStmt, 2, p, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    _ = sqlite3_step(touchStmt)
                    sqlite3_reset(touchStmt)
                }
            }
            sqlite3_finalize(touchStmt)
        }

        if allOK && sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
            pendingWrites.removeAll(keepingCapacity: true)
            pendingAccessTouches.removeAll(keepingCapacity: true)
            writesSinceLastLRUCheck += batch.count
            if writesSinceLastLRUCheck >= 500 {
                writesSinceLastLRUCheck = 0
                _ = enforceLRUCacheLimitLocked()
            }
        } else {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            if pendingWrites.count > 2000 {
                pendingWrites.removeFirst(pendingWrites.count - 2000)
            }
        }
    }

    /// 按容量上限与行数上限执行 LRU 淘汰，返回实际删除的行数
    @discardableResult
    public func enforceLRUCacheLimit(maxBytes: Int64? = nil, maxRows: Int? = nil) -> Int {
        dbQueue.sync {
            flushPendingWritesLocked()
            return enforceLRUCacheLimitLocked(maxBytes: maxBytes, maxRows: maxRows)
        }
    }

    @discardableResult
    private func enforceLRUCacheLimitLocked(maxBytes: Int64? = nil, maxRows: Int? = nil) -> Int {
        guard let db else { return 0 }
        let byteCap = maxBytes ?? maxDiskCacheBytes
        let rowCap = maxRows ?? maxThumbnailRows
        guard byteCap > 0 && rowCap > 0 else { return 0 }

        var rowCount: Int = 0
        var blobBytes: Int64 = 0
        var statStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*), COALESCE(SUM(LENGTH(blob)), 0) FROM thumbnails;", -1, &statStmt, nil) == SQLITE_OK {
            if sqlite3_step(statStmt) == SQLITE_ROW {
                rowCount = Int(sqlite3_column_int64(statStmt, 0))
                blobBytes = sqlite3_column_int64(statStmt, 1)
            }
        }
        sqlite3_finalize(statStmt)

        guard rowCount > 0 else { return 0 }
        let overRows = rowCount > rowCap
        let overBytes = blobBytes > byteCap
        if !(overRows || overBytes) {
            var freelistCount: Int64 = 0
            var flStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "PRAGMA freelist_count;", -1, &flStmt, nil) == SQLITE_OK {
                if sqlite3_step(flStmt) == SQLITE_ROW {
                    freelistCount = sqlite3_column_int64(flStmt, 0)
                }
            }
            sqlite3_finalize(flStmt)
            if freelistCount > 256 {
                exec("PRAGMA incremental_vacuum(0);")
                exec("PRAGMA wal_checkpoint(TRUNCATE);")
            }
            return 0
        }

        let targetRows = max(1, Int(Double(rowCap) * 0.8))
        var deleteCount = max(rowCount - targetRows, max(1, rowCount / 5))
        if blobBytes > byteCap && blobBytes > 0 {
            let avgBytes = max(1, blobBytes / Int64(rowCount))
            let targetBytes = Int64(Double(byteCap) * 0.8)
            let bytesNeeded = Int((blobBytes - targetBytes + avgBytes - 1) / avgBytes)
            deleteCount = max(deleteCount, bytesNeeded)
        }
        deleteCount = min(deleteCount, rowCount)

        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return 0 }
        var delStmt: OpaquePointer?
        var deleted = 0
        let delSQL = "DELETE FROM thumbnails WHERE path IN (SELECT path FROM thumbnails ORDER BY updated_at ASC LIMIT ?);"
        if sqlite3_prepare_v2(db, delSQL, -1, &delStmt, nil) == SQLITE_OK {
            sqlite3_bind_int(delStmt, 1, Int32(deleteCount))
            if sqlite3_step(delStmt) == SQLITE_DONE {
                deleted = Int(sqlite3_changes(db))
            }
        }
        sqlite3_finalize(delStmt)
        if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return 0
        }
        if deleted > 0 {
            exec("PRAGMA incremental_vacuum(0);")
            exec("PRAGMA wal_checkpoint(TRUNCATE);")
        }
        return deleted
    }

    public func flushPendingWrites() {
        dbQueue.sync {
            flushWorkItem?.cancel()
            flushWorkItem = nil
            flushPendingWritesLocked()
        }
    }

    public func getCachedMetadata(path: String, mtimeNs: Int64, fileSize: Int64) -> (sha256: String?, media: MediaMetadata?)? {
        var result: (String?, MediaMetadata?)?
        dbQueue.sync {
            guard let db else { return }
            var stmt: OpaquePointer?
            let sql = "SELECT sha256, media_json FROM file_metadata WHERE path = ? AND mtime_ns = ? AND file_size = ? LIMIT 1;"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_int64(stmt, 2, mtimeNs)
                sqlite3_bind_int64(stmt, 3, fileSize)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    var sha: String?
                    if let cStr = sqlite3_column_text(stmt, 0) {
                        sha = String(cString: cStr)
                    }
                    var media: MediaMetadata?
                    if let blob = sqlite3_column_blob(stmt, 1) {
                        let len = Int(sqlite3_column_bytes(stmt, 1))
                        let data = Data(bytes: blob, count: len)
                        media = try? JSONDecoder().decode(MediaMetadata.self, from: data)
                    }
                    result = (sha, media)
                }
            }
            sqlite3_finalize(stmt)
        }
        return result
    }

    public func saveMetadata(path: String, mtimeNs: Int64, fileSize: Int64, sha256: String?, media: MediaMetadata?) {
        let mediaData = media.flatMap { try? JSONEncoder().encode($0) }
        dbQueue.sync {
            guard let db else { return }
            var stmt: OpaquePointer?
            let sql = """
            INSERT INTO file_metadata(path, mtime_ns, file_size, sha256, media_json, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
              mtime_ns = excluded.mtime_ns,
              file_size = excluded.file_size,
              sha256 = COALESCE(excluded.sha256, file_metadata.sha256),
              media_json = COALESCE(excluded.media_json, file_metadata.media_json),
              updated_at = excluded.updated_at;
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_int64(stmt, 2, mtimeNs)
                sqlite3_bind_int64(stmt, 3, fileSize)
                if let sha256 {
                    sqlite3_bind_text(stmt, 4, sha256, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } else {
                    sqlite3_bind_null(stmt, 4)
                }
                if let mediaData {
                    _ = mediaData.withUnsafeBytes { rawBuf in
                        sqlite3_bind_blob(stmt, 5, rawBuf.baseAddress, Int32(mediaData.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    }
                } else {
                    sqlite3_bind_null(stmt, 5)
                }
                sqlite3_bind_double(stmt, 6, Date().timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    private func isTokenCancelled(_ token: UUID) -> Bool {
        cancelledTokensLock.lock()
        defer { cancelledTokensLock.unlock() }
        return cancelledTokens.contains(token)
    }

    private struct UncheckedImageBox: @unchecked Sendable {
        let image: NSImage
    }

    /// 零主线程阻塞的高速滚动缩略图请求：
    /// - L1 命中：零 syscall、零磁盘 I/O 同步回调
    /// - L1 未命中：所有 stat / SQLite WAL 读取 / HEIC 预解码 / Metal GPU 渲染全部在后台异步执行，主线程仅负责最终贴图
    @MainActor
    @discardableResult
    public func requestThumbnailAsync(
        for url: URL,
        knownMtime: Date? = nil,
        knownSize: Int64? = nil,
        isSymlink: Bool = false,
        size: CGSize = CGSize(width: 192, height: 192),
        completion: @escaping @MainActor @Sendable (NSImage) -> Void
    ) -> UUID? {
        if !isSymlink {
            guard shouldGenerateThumbnail(for: url) else { return nil }
            if let hit = cachedMemoryThumbnail(for: url, knownMtime: knownMtime, knownSize: knownSize) {
                completion(hit)
                return nil
            }
        }

        let token = UUID()
        let canonicalPx = canonicalBucketPixels()
        let mode = previewPolicy.mode
        let useDisk = usesDiskSQLite
        let knownMtimeNs = knownMtime.map { MediaProbeService.safeMtimeNs(from: $0) }
        dispatchThumbnailAsyncWork(
            token: token,
            url: url,
            knownMtimeNs: knownMtimeNs,
            knownSize: knownSize,
            isSymlink: isSymlink,
            size: size,
            canonicalPx: canonicalPx,
            mode: mode,
            useDisk: useDisk,
            completion: completion
        )
        return token
    }

    private func dispatchThumbnailAsyncWork(
        token: UUID,
        url: URL,
        knownMtimeNs: Int64?,
        knownSize: Int64?,
        isSymlink: Bool,
        size: CGSize,
        canonicalPx: Int,
        mode: ThumbnailCacheMode,
        useDisk: Bool,
        completion: @escaping @MainActor @Sendable (NSImage) -> Void
    ) {
        gpuWorkerQueue.async { [weak self] in
            guard let self, !self.isTokenCancelled(token) else { return }

            let aliasTarget = isSymlink ? Self.resolveAliasOrSymlinkTarget(for: url) : nil
            let effectiveURL = aliasTarget ?? url
            let isAliasOverlay = (aliasTarget != nil)

            let deliverOnMain: @Sendable (NSImage) -> Void = { img in
                let finalImg = isAliasOverlay ? Self.composeAliasBadge(onto: img, canvasSize: img.size) : img
                let box = UncheckedImageBox(image: finalImg)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { completion(box.image) }
                }
            }

            if CloudGuard.isDatalessOrSymlinkTargetDataless(effectiveURL) {
                let box = UncheckedImageBox(image: self.fileIcon(for: url))
                if !self.isTokenCancelled(token) {
                    DispatchQueue.main.async { MainActor.assumeIsolated { completion(box.image) } }
                }
                return
            }

            if CustomIconService.shared.hasCustomIcon(at: effectiveURL) {
                let box = UncheckedImageBox(image: self.fileIcon(for: url))
                if !self.isTokenCancelled(token) {
                    DispatchQueue.main.async { MainActor.assumeIsolated { completion(box.image) } }
                }
                return
            }

            let effectiveExt = effectiveURL.pathExtension.lowercased()
            if Self.archiveExts.contains(effectiveExt) {
                let policy = self.previewPolicy
                if policy.previewArchives && !CloudGuard.isDatalessOrSymlinkTargetDataless(effectiveURL) {
                    let count = min(4, max(1, policy.archiveIconThumbnailCount))
                    let vals = try? effectiveURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    let mtimeNs = knownMtimeNs ?? MediaProbeService.safeMtimeNs(from: vals?.contentModificationDate)
                    let fileSize = knownSize ?? Int64(vals?.fileSize ?? 0)
                    let dbPathKey = "\(effectiveURL.standardizedFileURL.path)#arch:\(count)"
                    let archKeyStr = "archThumb|\(dbPathKey)|\(mtimeNs)|\(canonicalPx)"
                    let archKey = archKeyStr as NSString
                    if let cached = self.memoryImageCache.object(forKey: archKey) {
                        if !self.isTokenCancelled(token) { deliverOnMain(cached) }
                        return
                    }
                    if self.usesDiskSQLite {
                        let diskBlob = self.dbQueue.sync {
                            self.readBlobFromSQLiteLocked(path: dbPathKey, mtimeNs: mtimeNs, fileSize: fileSize, bucket: canonicalPx)
                        }
                        if let data = diskBlob, let decoded = Self.decodePrewarmedImage(from: data) {
                            self.memoryImageCache.setObject(decoded.image, forKey: archKey, cost: decoded.cost)
                            if !self.isTokenCancelled(token) { deliverOnMain(decoded.image) }
                            return
                        }
                    }
                    // 投递至独立 2 路并发 OperationQueue，绝不在 .concurrent 线程池内阻塞等待信号量
                    Self.archiveCollageQueue.addOperation { [weak self] in
                        guard let self, !self.isTokenCancelled(token) else { return }
                        if let rendered = Self.buildArchiveCollageSync(for: effectiveURL, count: count, size: size) {
                            self.memoryImageCache.setObject(rendered, forKey: archKeyStr as NSString, cost: Self.decodedBitmapCost(nsImage: rendered))
                            if self.usesDiskSQLite {
                                self.saveThumbnail(rendered, path: dbPathKey, mtimeNs: mtimeNs, fileSize: fileSize, maxDim: canonicalPx)
                            }
                            if !self.isTokenCancelled(token) { deliverOnMain(rendered) }
                            return
                        }
                        let fallbackBox = UncheckedImageBox(image: self.fileIcon(for: url))
                        if !self.isTokenCancelled(token) {
                            DispatchQueue.main.async { MainActor.assumeIsolated { completion(fallbackBox.image) } }
                        }
                    }
                    return
                }
                let box = UncheckedImageBox(image: self.fileIcon(for: url))
                if !self.isTokenCancelled(token) {
                    DispatchQueue.main.async { MainActor.assumeIsolated { completion(box.image) } }
                }
                return
            }

            if isAliasOverlay {
                let tVals = try? effectiveURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                if (tVals?.isDirectory ?? false) && !(tVals?.isPackage ?? false) {
                    let box = UncheckedImageBox(image: self.fileIcon(for: url))
                    if !self.isTokenCancelled(token) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { completion(box.image) } }
                    }
                    return
                }
            }

            guard self.shouldGenerateThumbnail(for: effectiveURL) else {
                if isAliasOverlay, !self.isTokenCancelled(token) {
                    let box = UncheckedImageBox(image: self.fileIcon(for: url))
                    DispatchQueue.main.async { MainActor.assumeIsolated { completion(box.image) } }
                }
                return
            }

            let mtimeNs: Int64
            let fileSize: Int64
            if !isAliasOverlay, let km = knownMtimeNs, let ks = knownSize {
                mtimeNs = km
                fileSize = ks
            } else {
                let values = try? effectiveURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                mtimeNs = MediaProbeService.safeMtimeNs(from: values?.contentModificationDate)
                fileSize = Int64(values?.fileSize ?? 0)
            }

            if Self.liveTextExts.contains(effectiveExt) {
                let bucket = Self.quantizedDim(Int(max(size.width, size.height)))
                let memKey = "\(effectiveURL.path)|\(mtimeNs)|\(fileSize)|\(bucket)" as NSString
                if let cached = self.memoryImageCache.object(forKey: memKey) {
                    if !self.isTokenCancelled(token) {
                        deliverOnMain(cached)
                    }
                    return
                }
                if let rendered = Self.renderLiveFirstPageTextThumbnail(for: effectiveURL, size: size) {
                    self.memoryImageCache.setObject(rendered, forKey: memKey, cost: Self.decodedBitmapCost(nsImage: rendered))
                    if !self.isTokenCancelled(token) {
                        deliverOnMain(rendered)
                    }
                }
                return
            }

            let memKey = "\(effectiveURL.path)|\(mtimeNs)|\(fileSize)|\(canonicalPx)" as NSString
            if let memHit = self.memoryImageCache.object(forKey: memKey) {
                if !self.isTokenCancelled(token) {
                    deliverOnMain(memHit)
                }
                return
            }

            if useDisk {
                var blobData: Data?
                self.dbQueue.sync {
                    blobData = self.readBlobFromSQLiteLocked(path: effectiveURL.path, mtimeNs: mtimeNs, fileSize: fileSize, bucket: canonicalPx)
                }
                if self.isTokenCancelled(token) { return }
                if let data = blobData, let decoded = Self.decodePrewarmedImage(from: data) {
                    self.memoryImageCache.setObject(decoded.image, forKey: memKey, cost: decoded.cost)
                    if !self.isTokenCancelled(token) {
                        deliverOnMain(decoded.image)
                    }
                    return
                }
            }

            guard !self.isTokenCancelled(token) else { return }

            let scale: CGFloat = 2.0
            let requestSize = CGSize(width: CGFloat(canonicalPx) / scale, height: CGFloat(canonicalPx) / scale)
            let isFastLocalImage = (mode != .systemNative) && Self.metalFastImageExts.contains(effectiveExt)
            let isVideo = Self.videoExts.contains(effectiveExt)
            let qlReq: QLThumbnailGenerator.Request? = isFastLocalImage ? nil : QLThumbnailGenerator.Request(
                fileAt: effectiveURL,
                size: requestSize,
                scale: scale,
                representationTypes: [.lowQualityThumbnail, .thumbnail]
            )

            let task = ThumbTask(
                url: effectiveURL,
                size: requestSize,
                mtimeNs: mtimeNs,
                fileSize: fileSize,
                canonicalPx: canonicalPx,
                useFastLocalImage: isFastLocalImage,
                isVideo: isVideo,
                isPreload: false,
                preloadToken: nil,
                qlRequest: qlReq,
                completion: { img in
                    deliverOnMain(img)
                }
            )

            self.schedulerQueue.async { [weak self] in
                guard let self else { return }
                if self.isTokenCancelled(token) {
                    task.cancelled = true
                    task.qlRequest = nil
                    return
                }
                self.activeTasksByToken[token] = task
                if let q = qlReq { self.activeTasksByRequest[ObjectIdentifier(q)] = task }
                self.highPriorityTasks.append(task)
                self.drainSchedulerLocked()
            }
        }
    }

    public func cancelThumbnailToken(_ token: UUID?) {
        guard let token else { return }
        cancelledTokensLock.lock()
        if cancelledTokens.insert(token).inserted {
            cancelledTokenOrder.append(token)
            if cancelledTokenOrder.count > 4096 {
                let dropCount = 1024
                for old in cancelledTokenOrder.prefix(dropCount) {
                    cancelledTokens.remove(old)
                }
                cancelledTokenOrder.removeFirst(dropCount)
            }
        }
        cancelledTokensLock.unlock()

        schedulerQueue.async { [weak self] in
            guard let self, let task = self.activeTasksByToken.removeValue(forKey: token) else { return }
            task.cancelled = true
            if let q = task.qlRequest {
                QLThumbnailGenerator.shared.cancel(q)
                self.activeTasksByRequest.removeValue(forKey: ObjectIdentifier(q))
            }
            task.qlRequest = nil
            if let idx = self.highPriorityTasks.firstIndex(where: { $0.id == task.id }) {
                self.highPriorityTasks.remove(at: idx)
            } else if !task.finished {
                task.finished = true
                self.runningTasks.removeValue(forKey: task.id)
                self.activeCount = self.runningTasks.count
                self.drainSchedulerLocked()
            }
        }
    }

    /// 异步请求缩略图（零信号量阻塞有界 FIFO 调度器）：
    /// L1/L2 SQLite → SF_DATALESS 零下载拦截 → 本地图片 Metal GPU 硬件直出 / 其余文件 QuickLook XPC → 批量事务落盘
    @discardableResult
    public func requestThumbnail(
        for url: URL,
        size: CGSize = CGSize(width: 192, height: 192),
        completion: @escaping (NSImage) -> Void
    ) -> QLThumbnailGenerator.Request? {
        let aliasTarget = Self.resolveAliasOrSymlinkTarget(for: url)
        let effectiveURL = aliasTarget ?? url
        let isAliasOverlay = (aliasTarget != nil)

        if CloudGuard.isDatalessOrSymlinkTargetDataless(effectiveURL) {
            completion(fileIcon(for: url))
            return nil
        }

        if CustomIconService.shared.hasCustomIcon(at: effectiveURL) {
            completion(fileIcon(for: url))
            return nil
        }

        let effectiveExt = effectiveURL.pathExtension.lowercased()
        if Self.archiveExts.contains(effectiveExt) {
            let policy = self.previewPolicy
            if policy.previewArchives && !CloudGuard.isDatalessOrSymlinkTargetDataless(effectiveURL) {
                let count = min(4, max(1, policy.archiveIconThumbnailCount))
                let vals = try? effectiveURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let mtimeNs = MediaProbeService.safeMtimeNs(from: vals?.contentModificationDate)
                let fileSize = Int64(vals?.fileSize ?? 0)
                let canonicalPx = canonicalBucketPixels()
                let dbPathKey = "\(effectiveURL.standardizedFileURL.path)#arch:\(count)"
                let archKeyStr = "archThumb|\(dbPathKey)|\(mtimeNs)|\(canonicalPx)"
                let archKey = archKeyStr as NSString
                if let cached = self.memoryImageCache.object(forKey: archKey) {
                    completion(isAliasOverlay ? Self.composeAliasBadge(onto: cached, canvasSize: cached.size) : cached)
                    return nil
                }
                Self.archiveCollageQueue.addOperation { [weak self] in
                    guard let self else { return }
                    if self.usesDiskSQLite {
                        let diskBlob = self.dbQueue.sync {
                            self.readBlobFromSQLiteLocked(path: dbPathKey, mtimeNs: mtimeNs, fileSize: fileSize, bucket: canonicalPx)
                        }
                        if let data = diskBlob, let decoded = Self.decodePrewarmedImage(from: data) {
                            self.memoryImageCache.setObject(decoded.image, forKey: archKeyStr as NSString, cost: decoded.cost)
                            let finalImg = isAliasOverlay ? Self.composeAliasBadge(onto: decoded.image, canvasSize: decoded.image.size) : decoded.image
                            DispatchQueue.main.async { completion(finalImg) }
                            return
                        }
                    }
                    if let rendered = Self.buildArchiveCollageSync(for: effectiveURL, count: count, size: size) {
                        self.memoryImageCache.setObject(rendered, forKey: archKeyStr as NSString, cost: Self.decodedBitmapCost(nsImage: rendered))
                        if self.usesDiskSQLite {
                            self.saveThumbnail(rendered, path: dbPathKey, mtimeNs: mtimeNs, fileSize: fileSize, maxDim: canonicalPx)
                        }
                        let finalImg = isAliasOverlay ? Self.composeAliasBadge(onto: rendered, canvasSize: rendered.size) : rendered
                        DispatchQueue.main.async { completion(finalImg) }
                        return
                    }
                    let fallback = self.fileIcon(for: url)
                    DispatchQueue.main.async { completion(fallback) }
                }
                return nil
            }
            completion(fileIcon(for: url))
            return nil
        }

        // 若替身/符号链接指向普通目录，直接使用带左下角弯箭头的目标目录图标
        if isAliasOverlay {
            let tVals = try? effectiveURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if (tVals?.isDirectory ?? false) && !(tVals?.isPackage ?? false) {
                completion(fileIcon(for: url))
                return nil
            }
        }

        // 按用户自定义的缩略图预览文件类别过滤：关闭的类别保持清晰文件图标，不生成内容缩略图
        guard shouldGenerateThumbnail(for: effectiveURL) else {
            if isAliasOverlay {
                completion(fileIcon(for: url))
            }
            return nil
        }

        let deliver: (NSImage) -> Void = isAliasOverlay
            ? { img in completion(Self.composeAliasBadge(onto: img, canvasSize: img.size)) }
            : completion

        let values = try? effectiveURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
        let mtimeNs = MediaProbeService.safeMtimeNs(from: values?.contentModificationDate)
        let fileSize = Int64(values?.fileSize ?? 0)
        let maxDim = Int(max(size.width, size.height))
        let ext = effectiveURL.pathExtension.lowercased()

        // 纯文本 / 代码类：永远只由代码实时渲染第一页到内存，绝不写入磁盘缓存
        if Self.liveTextExts.contains(ext) {
            let bucket = Self.quantizedDim(maxDim)
            let memKeyStr = "\(effectiveURL.path)|\(mtimeNs)|\(fileSize)|\(bucket)"
            if let cached = memoryImageCache.object(forKey: memKeyStr as NSString) {
                deliver(cached)
                return nil
            }
            gpuWorkerQueue.async { [weak self] in
                guard let self else { return }
                if let rendered = Self.renderLiveFirstPageTextThumbnail(for: effectiveURL, size: size) {
                    self.memoryImageCache.setObject(rendered, forKey: memKeyStr as NSString, cost: Self.decodedBitmapCost(nsImage: rendered))
                    DispatchQueue.main.async { deliver(rendered) }
                }
            }
            return nil
        }

        let canonicalPx = canonicalBucketPixels()
        if let cached = getCachedThumbnail(path: effectiveURL.path, mtimeNs: mtimeNs, fileSize: fileSize, maxDim: canonicalPx) {
            deliver(cached)
            return nil
        }

        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let requestSize = CGSize(width: CGFloat(canonicalPx) / scale, height: CGFloat(canonicalPx) / scale)
        let request = QLThumbnailGenerator.Request(
            fileAt: effectiveURL,
            size: requestSize,
            scale: scale,
            representationTypes: [.lowQualityThumbnail, .thumbnail]
        )

        let mode = previewPolicy.mode
        let isFastLocalImage = (mode != .systemNative) && Self.metalFastImageExts.contains(ext)
        let isVideo = Self.videoExts.contains(ext)

        let task = ThumbTask(
            url: effectiveURL,
            size: requestSize,
            mtimeNs: mtimeNs,
            fileSize: fileSize,
            canonicalPx: canonicalPx,
            useFastLocalImage: isFastLocalImage,
            isVideo: isVideo,
            isPreload: false,
            preloadToken: nil,
            qlRequest: request,
            completion: deliver
        )

        schedulerQueue.async { [weak self] in
            guard let self else { return }
            self.activeTasksByRequest[ObjectIdentifier(request)] = task
            self.highPriorityTasks.append(task)
            self.drainSchedulerLocked()
        }
        return request
    }

    private func isPreloadTokenCurrent(_ token: UUID) -> Bool {
        preloadStateLock.lock()
        let match = (preloadTokenShadow == token)
        preloadStateLock.unlock()
        return match
    }

    private func snapshotSchedulerPressure() -> (highPriority: Int, preloadQueued: Int) {
        preloadStateLock.lock()
        let result = (highPriorityPendingCount, preloadQueuedCount)
        preloadStateLock.unlock()
        return result
    }

    private func syncSchedulerPressureLocked() {
        preloadStateLock.lock()
        highPriorityPendingCount = highPriorityTasks.count
        preloadQueuedCount = preloadTasks.count
        preloadStateLock.unlock()
    }

    private func preloadDedupeKey(path: String, mtimeNs: Int64, fileSize: Int64, bucket: Int) -> String {
        "\(path)|\(mtimeNs)|\(fileSize)|\(bucket)"
    }

    private func resolvePreloadCandidates(from batch: [PreloadItem], canonicalPx: Int) -> [(url: URL, ext: String, mtimeNs: Int64, fileSize: Int64, memKey: String)] {
        var candidates: [(url: URL, ext: String, mtimeNs: Int64, fileSize: Int64, memKey: String)] = []
        candidates.reserveCapacity(batch.count)
        for item in batch {
            let rawURL = item.url
            let ext = rawURL.pathExtension.lowercased()
            if Self.liveTextExts.contains(ext) { continue }
            if CloudGuard.isDatalessOrSymlinkTargetDataless(rawURL) { continue }
            guard shouldGenerateThumbnail(for: rawURL) else { continue }

            let mtimeNs: Int64
            let fileSize: Int64
            if let km = item.mtimeNs, let ks = item.fileSize {
                mtimeNs = km
                fileSize = ks
            } else {
                guard let vals = try? rawURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey, .isPackageKey]),
                      !(vals.isDirectory ?? false) || (vals.isPackage ?? false) else { continue }
                mtimeNs = MediaProbeService.safeMtimeNs(from: vals.contentModificationDate)
                fileSize = Int64(vals.fileSize ?? 0)
            }

            let memKey = preloadDedupeKey(path: rawURL.path, mtimeNs: mtimeNs, fileSize: fileSize, bucket: canonicalPx)
            if memoryImageCache.object(forKey: memKey as NSString) != nil {
                continue
            }
            candidates.append((rawURL, ext, mtimeNs, fileSize, memKey))
        }
        return candidates
    }

    /// 后台流式预加载当前目录缩略图（兼容旧 URL 数组入口）
    @discardableResult
    public func preloadDirectoryThumbnails(urls: [URL], maxCount: Int = 3000) -> UUID? {
        let items = urls.map { PreloadItem(url: $0) }
        return preloadDirectoryThumbnails(items: items, maxCount: maxCount)
    }

    /// 后台流式分片预加载当前目录缩略图：
    /// - 每 24 项为一个分片立即查库/入队，进入目录后毫秒级启动预热（不再阻塞等全量 2000 项扫完）
    /// - 传入已扫描到的 mtime/fileSize 时零 stat syscall；SQLite L2 命中分批读取并在后台预解码进 L1 内存
    /// - 发现可视区高优任务时主动礼让，绝不抢占实时滚动带宽
    @discardableResult
    public func preloadDirectoryThumbnails(items: [PreloadItem], maxCount: Int = 3000) -> UUID? {
        let mode = previewPolicy.preloadMode
        guard mode != .onDemandOnly else {
            cancelAllPreloads()
            return nil
        }
        let token = UUID()
        let limit = (mode == .visibleFirst) ? min(items.count, 96) : min(items.count, maxCount)
        let slice = Array(items.prefix(limit))
        let canonicalPx = canonicalBucketPixels()
        let cacheMode = previewPolicy.mode
        let useDisk = usesDiskSQLite

        preloadStateLock.lock()
        preloadTokenShadow = token
        preloadStateLock.unlock()

        schedulerQueue.async { [weak self] in
            guard let self else { return }
            self.activePreloadToken = token
            for t in self.preloadTasks {
                t.cancelled = true
                if let q = t.qlRequest { QLThumbnailGenerator.shared.cancel(q) }
                t.qlRequest = nil
            }
            self.preloadTasks.removeAll(keepingCapacity: true)
            self.inFlightPreloadKeys.removeAll(keepingCapacity: true)
            self.syncSchedulerPressureLocked()
        }

        preloadScanQueue.async { [weak self] in
            guard let self else { return }
            let chunkSize = 24
            let scale: CGFloat = 2.0
            let reqSize = CGSize(width: CGFloat(canonicalPx) / scale, height: CGFloat(canonicalPx) / scale)

            var cursor = 0
            while cursor < slice.count {
                guard self.isPreloadTokenCurrent(token) else { return }

                // 礼让实时可视区域高优请求，并在预加载队列积压过多时短暂背压
                var pressure = self.snapshotSchedulerPressure()
                while pressure.highPriority > 0 || pressure.preloadQueued > 160 {
                    guard self.isPreloadTokenCurrent(token) else { return }
                    usleep(pressure.highPriority > 0 ? 15_000 : 35_000)
                    pressure = self.snapshotSchedulerPressure()
                }

                let end = min(cursor + chunkSize, slice.count)
                let batch = Array(slice[cursor..<end])
                cursor = end

                let candidates = self.resolvePreloadCandidates(from: batch, canonicalPx: canonicalPx)
                if candidates.isEmpty { continue }

                var diskHits: [(memKey: String, data: Data)] = []
                var misses: [(url: URL, ext: String, mtimeNs: Int64, fileSize: Int64, memKey: String)] = []
                if useDisk {
                    self.dbQueue.sync {
                        for c in candidates {
                            if let blob = self.readBlobFromSQLiteLocked(path: c.url.path, mtimeNs: c.mtimeNs, fileSize: c.fileSize, bucket: canonicalPx) {
                                diskHits.append((c.memKey, blob))
                            } else {
                                misses.append(c)
                            }
                        }
                    }
                } else {
                    misses = candidates
                }

                // 将 SQLite L2 命中分批后台解码预热进 L1 内存，滑动到该区域时零延迟直出
                for hit in diskHits {
                    guard self.isPreloadTokenCurrent(token) else { return }
                    if self.memoryImageCache.object(forKey: hit.memKey as NSString) != nil { continue }
                    if let decoded = Self.decodePrewarmedImage(from: hit.data) {
                        self.memoryImageCache.setObject(decoded.image, forKey: hit.memKey as NSString, cost: decoded.cost)
                    }
                }

                if !misses.isEmpty {
                    var chunkTasks: [(key: String, task: ThumbTask)] = []
                    chunkTasks.reserveCapacity(misses.count)
                    for m in misses {
                        let isFastLocalImage = (cacheMode != .systemNative) && Self.metalFastImageExts.contains(m.ext)
                        let isVideo = Self.videoExts.contains(m.ext)
                        let qlReq = isFastLocalImage ? nil : QLThumbnailGenerator.Request(
                            fileAt: m.url,
                            size: reqSize,
                            scale: scale,
                            representationTypes: .thumbnail
                        )
                        let task = ThumbTask(
                            url: m.url,
                            size: reqSize,
                            mtimeNs: m.mtimeNs,
                            fileSize: m.fileSize,
                            canonicalPx: canonicalPx,
                            useFastLocalImage: isFastLocalImage,
                            isVideo: isVideo,
                            isPreload: true,
                            preloadToken: token,
                            qlRequest: qlReq,
                            completion: nil
                        )
                        chunkTasks.append((m.memKey, task))
                    }

                    let immutableChunkTasks = chunkTasks
                    self.schedulerQueue.async { [weak self] in
                        guard let self, self.activePreloadToken == token else { return }
                        for entry in immutableChunkTasks {
                            if self.inFlightPreloadKeys.insert(entry.key).inserted {
                                self.preloadTasks.append(entry.task)
                            }
                        }
                        self.syncSchedulerPressureLocked()
                        self.drainSchedulerLocked()
                    }
                }
            }
        }
        return token
    }

    /// 视口前瞻预热：滚动时优先将即将进入可视区的缩略图从 SQLite 解码进 L1 内存，未缓存项插队至预加载队首
    public func prefetchViewportWindow(items: [PreloadItem]) {
        let mode = previewPolicy.preloadMode
        guard mode != .onDemandOnly, !items.isEmpty else { return }

        let canonicalPx = canonicalBucketPixels()
        let cacheMode = previewPolicy.mode
        let useDisk = usesDiskSQLite

        preloadStateLock.lock()
        viewportPrefetchGeneration &+= 1
        let myGen = viewportPrefetchGeneration
        preloadStateLock.unlock()

        viewportPrefetchQueue.async { [weak self] in
            guard let self else { return }
            let isStale: () -> Bool = { [weak self] in
                guard let self else { return true }
                self.preloadStateLock.lock()
                let stale = (self.viewportPrefetchGeneration != myGen)
                self.preloadStateLock.unlock()
                return stale
            }
            guard !isStale() else { return }

            let candidates = self.resolvePreloadCandidates(from: items, canonicalPx: canonicalPx)
            guard !candidates.isEmpty, !isStale() else { return }

            var diskHits: [(memKey: String, data: Data)] = []
            var misses: [(url: URL, ext: String, mtimeNs: Int64, fileSize: Int64, memKey: String)] = []
            if useDisk {
                self.dbQueue.sync {
                    for c in candidates {
                        if let blob = self.readBlobFromSQLiteLocked(path: c.url.path, mtimeNs: c.mtimeNs, fileSize: c.fileSize, bucket: canonicalPx) {
                            diskHits.append((c.memKey, blob))
                        } else {
                            misses.append(c)
                        }
                    }
                }
            } else {
                misses = candidates
            }

            for hit in diskHits {
                if isStale() { return }
                if self.memoryImageCache.object(forKey: hit.memKey as NSString) != nil { continue }
                if let decoded = Self.decodePrewarmedImage(from: hit.data) {
                    self.memoryImageCache.setObject(decoded.image, forKey: hit.memKey as NSString, cost: decoded.cost)
                }
            }

            guard !misses.isEmpty, !isStale() else { return }
            let scale: CGFloat = 2.0
            let reqSize = CGSize(width: CGFloat(canonicalPx) / scale, height: CGFloat(canonicalPx) / scale)
            var frontTasks: [(key: String, task: ThumbTask)] = []
            frontTasks.reserveCapacity(misses.count)
            for m in misses {
                let isFastLocalImage = (cacheMode != .systemNative) && Self.metalFastImageExts.contains(m.ext)
                let isVideo = Self.videoExts.contains(m.ext)
                let qlReq = isFastLocalImage ? nil : QLThumbnailGenerator.Request(
                    fileAt: m.url,
                    size: reqSize,
                    scale: scale,
                    representationTypes: .thumbnail
                )
                let task = ThumbTask(
                    url: m.url,
                    size: reqSize,
                    mtimeNs: m.mtimeNs,
                    fileSize: m.fileSize,
                    canonicalPx: canonicalPx,
                    useFastLocalImage: isFastLocalImage,
                    isVideo: isVideo,
                    isPreload: true,
                    preloadToken: nil,
                    qlRequest: qlReq,
                    completion: nil
                )
                frontTasks.append((m.memKey, task))
            }

            self.schedulerQueue.async { [weak self] in
                guard let self, !isStale() else { return }
                var toInsert: [ThumbTask] = []
                toInsert.reserveCapacity(frontTasks.count)
                for entry in frontTasks {
                    if self.inFlightPreloadKeys.insert(entry.key).inserted {
                        toInsert.append(entry.task)
                    }
                }
                if !toInsert.isEmpty {
                    self.preloadTasks.insert(contentsOf: toInsert, at: 0)
                    self.syncSchedulerPressureLocked()
                    self.drainSchedulerLocked()
                }
            }
        }
    }

    public func cancelAllPreloads() {
        preloadStateLock.lock()
        preloadTokenShadow = nil
        viewportPrefetchGeneration &+= 1
        preloadStateLock.unlock()

        schedulerQueue.async { [weak self] in
            guard let self else { return }
            self.activePreloadToken = nil
            for t in self.preloadTasks {
                t.cancelled = true
                if let q = t.qlRequest { QLThumbnailGenerator.shared.cancel(q) }
                t.qlRequest = nil
            }
            self.preloadTasks.removeAll(keepingCapacity: false)
            self.inFlightPreloadKeys.removeAll(keepingCapacity: false)
            self.syncSchedulerPressureLocked()
        }
    }

    public func cancelThumbnailRequest(_ request: QLThumbnailGenerator.Request?) {
        guard let request else { return }
        QLThumbnailGenerator.shared.cancel(request)
        let key = ObjectIdentifier(request)
        schedulerQueue.async { [weak self] in
            guard let self, let task = self.activeTasksByRequest.removeValue(forKey: key) else { return }
            task.cancelled = true
            task.qlRequest = nil
            if let idx = self.highPriorityTasks.firstIndex(where: { $0.id == task.id }) {
                self.highPriorityTasks.remove(at: idx)
                self.syncSchedulerPressureLocked()
            } else if !task.finished {
                task.finished = true
                self.runningTasks.removeValue(forKey: task.id)
                self.activeCount = self.runningTasks.count
                self.drainSchedulerLocked()
            }
        }
    }

    private func drainSchedulerLocked() {
        let maxConcurrent = PerformanceEngine.shared.effectiveThumbnailConcurrency()
        while runningTasks.count < maxConcurrent {
            let nextTask: ThumbTask?
            if !highPriorityTasks.isEmpty {
                nextTask = highPriorityTasks.removeFirst()
            } else if !preloadTasks.isEmpty {
                nextTask = preloadTasks.removeFirst()
            } else {
                nextTask = nil
            }
            guard let task = nextTask else { break }
            if task.cancelled || (task.isPreload && task.preloadToken != nil && task.preloadToken != activePreloadToken) {
                task.qlRequest = nil
                if task.isPreload {
                    let dedupe = preloadDedupeKey(path: task.url.path, mtimeNs: task.mtimeNs, fileSize: task.fileSize, bucket: task.canonicalPx)
                    inFlightPreloadKeys.remove(dedupe)
                }
                continue
            }
            runningTasks[task.id] = task
            activeCount = runningTasks.count
            startTaskLocked(task)
        }
        syncSchedulerPressureLocked()
    }

    private func finishTask(_ task: ThumbTask) {
        finishTask(id: task.id)
    }

    private func finishTask(id taskID: UUID) {
        schedulerQueue.async { [weak self] in
            guard let self else { return }
            guard let task = self.runningTasks.removeValue(forKey: taskID) else {
                self.activeCount = self.runningTasks.count
                return
            }
            task.finished = true
            task.qlRequest = nil
            if task.isPreload {
                let dedupe = self.preloadDedupeKey(path: task.url.path, mtimeNs: task.mtimeNs, fileSize: task.fileSize, bucket: task.canonicalPx)
                self.inFlightPreloadKeys.remove(dedupe)
            }
            if let rk = task.requestKey {
                self.activeTasksByRequest.removeValue(forKey: rk)
            }
            if !self.activeTasksByToken.isEmpty {
                self.activeTasksByToken = self.activeTasksByToken.filter { $0.value.id != taskID }
            }
            self.activeCount = self.runningTasks.count
            self.drainSchedulerLocked()
        }
    }

    private func startTaskLocked(_ task: ThumbTask) {
        let taskID = task.id
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12.0) { [weak self] in
            self?.finishTask(id: taskID)
        }

        if task.useFastLocalImage {
            gpuWorkerQueue.async { [weak self] in
                guard let self, !task.cancelled else {
                    self?.finishTask(id: taskID)
                    return
                }
                let targetPx = task.canonicalPx
                var decodedCG: CGImage?
                if PerformanceEngine.shared.shouldUseMetalGPU(forFileBytes: task.fileSize) {
                    decodedCG = PerformanceEngine.shared.renderImageThumbnailWithMetal(url: task.url, maxPixelSize: targetPx)
                }
                if decodedCG == nil {
                    decodedCG = Self.decodeImageThumbnailFast(url: task.url, maxPixelSize: targetPx)
                }
                if let cg = decodedCG {
                    let nsImage = Self.aspectPreservingImage(from: cg)
                    self.saveThumbnail(
                        cgImage: cg,
                        size: nsImage.size,
                        path: task.url.path,
                        mtimeNs: task.mtimeNs,
                        fileSize: task.fileSize,
                        maxDim: targetPx
                    )
                    if !task.cancelled, let completion = task.completion {
                        DispatchQueue.main.async { completion(nsImage) }
                    }
                    self.finishTask(id: taskID)
                    return
                }
                self.runQuickLookTask(task)
            }
        } else {
            runQuickLookTask(task)
        }
    }

    private func runQuickLookTask(_ task: ThumbTask) {
        let taskID = task.id
        guard !task.cancelled, let qlReq = task.qlRequest else {
            finishTask(id: taskID)
            return
        }
        QLThumbnailGenerator.shared.generateRepresentations(for: qlReq) { [weak self] rep, type, error in
            guard let self else { return }
            if !task.cancelled, type != .icon, let cgImage = rep?.cgImage {
                let nsImage = Self.aspectPreservingImage(from: cgImage)
                if type == .thumbnail {
                    self.saveThumbnail(
                        cgImage: cgImage,
                        size: task.size,
                        path: task.url.path,
                        mtimeNs: task.mtimeNs,
                        fileSize: task.fileSize,
                        maxDim: task.canonicalPx
                    )
                }
                if let completion = task.completion {
                    DispatchQueue.main.async { completion(nsImage) }
                }
                if type == .thumbnail {
                    self.finishTask(id: taskID)
                }
                return
            }

            // 视频文件在系统 QuickLook 返回通用图标、失败或无有效帧时，自动走 AVAssetImageGenerator -> FFmpeg 双级兜底抽帧
            if !task.cancelled, task.isVideo, self.previewPolicy.mode != .systemNative,
               (type == .icon || type == .thumbnail || error != nil) {
                guard !task.videoFallbackStarted else { return }
                task.videoFallbackStarted = true
                Self.decodeVideoThumbnailFast(url: task.url, maxPixelSize: task.canonicalPx) { [weak self] cg in
                    guard let self else { return }
                    if !task.cancelled, let cg {
                        let sz = NSSize(width: cg.width, height: cg.height)
                        self.saveThumbnail(
                            cgImage: cg,
                            size: sz,
                            path: task.url.path,
                            mtimeNs: task.mtimeNs,
                            fileSize: task.fileSize,
                            maxDim: task.canonicalPx
                        )
                        if let completion = task.completion {
                            DispatchQueue.main.async { completion(Self.aspectPreservingImage(from: cg)) }
                        }
                        self.finishTask(id: taskID)
                        return
                    }
                    // Layer-3: 对 hev1 编码 MP4 / MKV / WebM 使用 FFmpeg 抽取真实视频帧
                    self.gpuWorkerQueue.async { [weak self] in
                        guard let self else { return }
                        if !task.cancelled,
                           let ffImg = MediaProbeService.extractPreviewFrame(url: task.url) {
                            var rect = NSRect(origin: .zero, size: ffImg.size)
                            if let cgFF = ffImg.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
                                let szFF = NSSize(width: cgFF.width, height: cgFF.height)
                                self.saveThumbnail(
                                    cgImage: cgFF,
                                    size: szFF,
                                    path: task.url.path,
                                    mtimeNs: task.mtimeNs,
                                    fileSize: task.fileSize,
                                    maxDim: task.canonicalPx
                                )
                                if let completion = task.completion {
                                    DispatchQueue.main.async { completion(Self.aspectPreservingImage(from: cgFF)) }
                                }
                            }
                        }
                        self.finishTask(id: taskID)
                    }
                }
                return
            }

            if type == .thumbnail || type == .icon || error != nil {
                self.finishTask(id: taskID)
            }
        }
    }

    private static let archiveCollageQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.prism.archive.collage"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .utility
        return q
    }()

    /// 同步生成压缩包缩略图（从头提取 1~4 张图片拼贴渲染，右上角附格式角标）
    public static func buildArchiveCollageSync(for archiveURL: URL, count: Int = 1, size: CGSize = CGSize(width: 220, height: 220)) -> NSImage? {
        let wanted = min(4, max(1, count))
        let maxPx = max(160, min(384, Int(max(size.width, size.height) * 2)))
        let images = CustomIconService.shared.extractFirstImagesFromArchive(url: archiveURL, count: wanted, maxPixelSize: maxPx)
        guard !images.isEmpty else { return nil }
        let cgImages = images.compactMap { $0.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        guard !cgImages.isEmpty else { return nil }

        let w = max(96, round(size.width))
        let h = max(96, round(size.height))
        let canvas = NSSize(width: w, height: h)
        let extBadge = archiveURL.pathExtension.uppercased()

        return Self.renderOffscreenImage(size: canvas) {
            let pad = round(min(w, h) * 0.05)
            let cardRect = NSRect(x: pad, y: pad, width: w - pad * 2, height: h - pad * 2)
            let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 10, yRadius: 10)
            NSColor(calibratedWhite: 0.14, alpha: 0.94).setFill()
            cardPath.fill()
            NSColor(calibratedWhite: 1.0, alpha: 0.22).setStroke()
            cardPath.lineWidth = 1.0
            cardPath.stroke()

            let inset = round(min(cardRect.width, cardRect.height) * 0.055)
            let gridRect = cardRect.insetBy(dx: inset, dy: inset)
            let gap: CGFloat = max(3, round(min(gridRect.width, gridRect.height) * 0.035))
            let cellW = (gridRect.width - gap) / 2.0
            let cellH = (gridRect.height - gap) / 2.0

            let slots: [NSRect]
            if cgImages.count == 1 {
                slots = [gridRect]
            } else if cgImages.count == 2 {
                slots = [
                    NSRect(x: gridRect.minX, y: gridRect.minY, width: cellW, height: gridRect.height),
                    NSRect(x: gridRect.minX + cellW + gap, y: gridRect.minY, width: cellW, height: gridRect.height)
                ]
            } else if cgImages.count == 3 {
                slots = [
                    NSRect(x: gridRect.minX, y: gridRect.minY, width: cellW, height: gridRect.height),
                    NSRect(x: gridRect.minX + cellW + gap, y: gridRect.minY + cellH + gap, width: cellW, height: cellH),
                    NSRect(x: gridRect.minX + cellW + gap, y: gridRect.minY, width: cellW, height: cellH)
                ]
            } else {
                slots = [
                    NSRect(x: gridRect.minX, y: gridRect.minY + cellH + gap, width: cellW, height: cellH),
                    NSRect(x: gridRect.minX + cellW + gap, y: gridRect.minY + cellH + gap, width: cellW, height: cellH),
                    NSRect(x: gridRect.minX, y: gridRect.minY, width: cellW, height: cellH),
                    NSRect(x: gridRect.minX + cellW + gap, y: gridRect.minY, width: cellW, height: cellH)
                ]
            }

            for (idx, cg) in cgImages.prefix(4).enumerated() {
                let slot = slots[idx]
                NSGraphicsContext.saveGraphicsState()
                let clip = NSBezierPath(roundedRect: slot, xRadius: 5, yRadius: 5)
                clip.addClip()
                let imgW = CGFloat(cg.width)
                let imgH = CGFloat(cg.height)
                let scale = max(slot.width / max(1, imgW), slot.height / max(1, imgH))
                let drawW = imgW * scale
                let drawH = imgH * scale
                let drawRect = NSRect(x: slot.midX - drawW / 2.0, y: slot.midY - drawH / 2.0, width: drawW, height: drawH)
                NSImage(cgImage: cg, size: NSSize(width: imgW, height: imgH)).draw(in: drawRect)
                NSGraphicsContext.restoreGraphicsState()
            }

            if !extBadge.isEmpty {
                let fontSize = max(9, round(min(w, h) * 0.085))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
                    .foregroundColor: NSColor.white
                ]
                let attrStr = NSAttributedString(string: extBadge, attributes: attrs)
                let textSz = attrStr.size()
                let bw = textSz.width + 10
                let bh = textSz.height + 4
                let badgeRect = NSRect(x: cardRect.maxX - bw - 6, y: cardRect.maxY - bh - 6, width: bw, height: bh)
                let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4)
                NSColor(calibratedRed: 0.12, green: 0.13, blue: 0.16, alpha: 0.86).setFill()
                badgePath.fill()
                NSColor(calibratedRed: 0.96, green: 0.77, blue: 0.0, alpha: 0.85).setStroke()
                badgePath.lineWidth = 0.8
                badgePath.stroke()
                attrStr.draw(at: NSPoint(x: badgeRect.minX + 5, y: badgeRect.minY + 2))
            }
        }
    }

    /// 同步生成文件夹 4 图拼贴预览（根目录无图且开启 deepSearch 时按 BFS 递归子目录查找图片，严格跳过云端未下载文件与包目录）
    public static func buildFolderCollageSync(for folderURL: URL, size: CGSize = CGSize(width: 220, height: 196), deepSearch: Bool = false) -> NSImage? {
        let candidateURLs = CustomIconService.shared.findFirstImagesInDirectory(folderURL, maxCount: 4, deepSearch: deepSearch)
        var sampleImages: [CGImage] = []
        sampleImages.reserveCapacity(4)
        for entry in candidateURLs {
            if CloudGuard.isDatalessOrSymlinkTargetDataless(entry) { continue }
            if let src = CGImageSourceCreateWithURL(entry as CFURL, nil) {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 180,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                    sampleImages.append(cg)
                    if sampleImages.count >= 4 { break }
                }
            }
        }
        guard !sampleImages.isEmpty else { return nil }

        let w = max(96, round(size.width))
        let h = max(84, round(size.height))
        let canvas = NSSize(width: w, height: h)
        return Self.renderOffscreenImage(size: canvas) {
            // 绘制 macOS 风格圆角文件夹背板 + 左上角折耳
            let padX = round(w * 0.05)
            let padY = round(h * 0.06)
            let bodyRect = NSRect(x: padX, y: padY, width: w - padX * 2, height: h - padY * 2 - round(h * 0.11))
            let tabW = round(bodyRect.width * 0.36)
            let tabH = round(h * 0.13)
            let tabRect = NSRect(x: bodyRect.minX, y: bodyRect.maxY - tabH * 0.35, width: tabW, height: tabH)

            let tabPath = NSBezierPath(roundedRect: tabRect, xRadius: 6, yRadius: 6)
            NSColor(calibratedRed: 0.25, green: 0.56, blue: 0.90, alpha: 0.95).setFill()
            tabPath.fill()

            let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: 9, yRadius: 9)
            let grad = NSGradient(
                starting: NSColor(calibratedRed: 0.36, green: 0.69, blue: 0.98, alpha: 0.96),
                ending: NSColor(calibratedRed: 0.20, green: 0.50, blue: 0.86, alpha: 0.98)
            )
            grad?.draw(in: bodyPath, angle: -90)
            NSColor(calibratedWhite: 1.0, alpha: 0.26).setStroke()
            bodyPath.lineWidth = 1.0
            bodyPath.stroke()

            // 内部 2x2 拼贴网格区域
            let gridInset = round(min(bodyRect.width, bodyRect.height) * 0.085)
            let gridRect = bodyRect.insetBy(dx: gridInset, dy: gridInset)
            let gap: CGFloat = max(3, round(min(gridRect.width, gridRect.height) * 0.04))
            let cellW = (gridRect.width - gap) / 2.0
            let cellH = (gridRect.height - gap) / 2.0

            let slots: [NSRect]
            if sampleImages.count == 1 {
                slots = [gridRect]
            } else if sampleImages.count == 2 {
                slots = [
                    NSRect(x: gridRect.minX, y: gridRect.minY, width: cellW, height: gridRect.height),
                    NSRect(x: gridRect.minX + cellW + gap, y: gridRect.minY, width: cellW, height: gridRect.height)
                ]
            } else {
                slots = [
                    NSRect(x: gridRect.minX, y: gridRect.minY + cellH + gap, width: cellW, height: cellH),
                    NSRect(x: gridRect.minX + cellW + gap, y: gridRect.minY + cellH + gap, width: cellW, height: cellH),
                    NSRect(x: gridRect.minX, y: gridRect.minY, width: cellW, height: cellH),
                    NSRect(x: gridRect.minX + cellW + gap, y: gridRect.minY, width: cellW, height: cellH)
                ]
            }

            for (idx, cg) in sampleImages.prefix(4).enumerated() {
                let slot = slots[idx]
                NSGraphicsContext.saveGraphicsState()
                let clip = NSBezierPath(roundedRect: slot, xRadius: 4, yRadius: 4)
                NSColor(calibratedWhite: 1.0, alpha: 0.92).setFill()
                clip.fill()
                clip.addClip()

                let imgW = CGFloat(cg.width)
                let imgH = CGFloat(cg.height)
                let scale = max(slot.width / max(1, imgW), slot.height / max(1, imgH))
                let drawW = imgW * scale
                let drawH = imgH * scale
                let drawRect = NSRect(
                    x: slot.midX - drawW / 2.0,
                    y: slot.midY - drawH / 2.0,
                    width: drawW,
                    height: drawH
                )
                NSImage(cgImage: cg, size: NSSize(width: imgW, height: imgH)).draw(in: drawRect)
                NSGraphicsContext.restoreGraphicsState()

                NSColor(calibratedWhite: 1.0, alpha: 0.55).setStroke()
                clip.lineWidth = 0.8
                clip.stroke()
            }
        }
    }

    /// 异步请求文件夹 4 图拼贴预览（若文件夹已设置自定义图标则返回 nil 保留自定义图标；若命中深度预览列表则递归子目录查图）
    public func requestFolderCollageThumbnail(
        for folderURL: URL,
        size: CGSize = CGSize(width: 220, height: 196),
        deepSearch: Bool? = nil,
        completion: @escaping (NSImage?) -> Void
    ) {
        let stdPath = folderURL.standardizedFileURL.path
        let useDeep = deepSearch ?? previewPolicy.deepPreviewFolderPaths.contains(stdPath)
        let vals = try? folderURL.resourceValues(forKeys: [.contentModificationDateKey])
        let mtimeNs = MediaProbeService.safeMtimeNs(from: vals?.contentModificationDate)
        let bucket = Self.quantizedDim(Int(max(size.width, size.height)))
        let keyStr = "collage|\(stdPath)|\(mtimeNs)|\(bucket)|deep:\(useDeep ? 1 : 0)"
        if let cached = folderCollageCache.object(forKey: keyStr as NSString) {
            completion(cached)
            return
        }
        gpuWorkerQueue.async { [weak self] in
            guard let self else { return }
            if CustomIconService.shared.hasCustomIcon(at: folderURL) {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let rendered = Self.buildFolderCollageSync(for: folderURL, size: size, deepSearch: useDeep)
            if let rendered {
                self.folderCollageCache.setObject(rendered, forKey: keyStr as NSString, cost: Self.decodedBitmapCost(nsImage: rendered))
            }
            DispatchQueue.main.async { completion(rendered) }
        }
    }

    public func cacheDiskSizeBytes() -> Int64 {
        flushPendingWrites()
        let path = currentDatabasePath
        let fm = FileManager.default
        let mainSz = ((try? fm.attributesOfItem(atPath: path))?[.size] as? Int64) ?? 0
        let walSz = ((try? fm.attributesOfItem(atPath: path + "-wal"))?[.size] as? Int64) ?? 0
        return mainSz + walSz
    }

    public func clearDiskCache() {
        memoryImageCache.removeAllObjects()
        folderCollageCache.removeAllObjects()
        dbQueue.sync {
            flushWorkItem?.cancel()
            flushWorkItem = nil
            pendingWrites.removeAll()
            exec("DELETE FROM thumbnails;")
            exec("DELETE FROM file_metadata;")
            exec("VACUUM;")
        }
    }

    public func purgeMemory(aggressive: Bool) {
        memoryImageCache.removeAllObjects()
        folderCollageCache.removeAllObjects()
        if aggressive {
            memoryIconCache.removeAllObjects()
        }
        dbQueue.sync {
            flushPendingWritesLocked()
            if aggressive {
                _ = enforceLRUCacheLimitLocked()
            }
            exec("PRAGMA shrink_memory;")
            if aggressive {
                exec("PRAGMA wal_checkpoint(PASSIVE);")
            }
        }
    }
}
