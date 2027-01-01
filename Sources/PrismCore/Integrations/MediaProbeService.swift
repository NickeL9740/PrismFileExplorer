import Foundation
import ImageIO
import PDFKit
import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import CoreAudio

public enum FFmpegQuickAction: String, CaseIterable, Sendable {
    case extractAudioM4A = "提取音频 (M4A 无损重封装)"
    case convertToMP4 = "快速转封装 / 转码为 MP4 (H.264)"
    case compressHEVC = "高效压缩为 HEVC (H.265)"
    case extractFirstFramePNG = "提取封面帧 (PNG)"
    case convertImageToWebP = "转换为 WebP 压缩图"

    public var localizedName: String {
        switch self {
        case .extractAudioM4A: return L("提取音频 (M4A 无损重封装)", "Extract Audio (Lossless M4A)")
        case .convertToMP4: return L("快速转封装 / 转码为 MP4 (H.264)", "Remux / Transcode to MP4 (H.264)")
        case .compressHEVC: return L("高效压缩为 HEVC (H.265)", "Compress to HEVC (H.265)")
        case .extractFirstFramePNG: return L("提取封面帧 (PNG)", "Extract Cover Frame (PNG)")
        case .convertImageToWebP: return L("转换为 WebP 压缩图", "Convert Image to WebP")
        }
    }
}

/// ⌘I 详细属性媒体深度可视化档案（完整参数结构化展示）
public struct DeepMediaInspection: Sendable {
    public struct VideoStream: Sendable {
        public let index: Int
        public let codecName: String        // e.g. AVC / HEVC / AV1
        public let codecLongName: String    // e.g. Advanced Video Coding
        public let codecTag: String         // e.g. avc1 / hvc1
        public let profileLevel: String     // e.g. High@L5.0
        public let formatSettings: String   // e.g. CABAC / 8 Ref Frames
        public let width: Int
        public let height: Int
        public let aspectRatio: String      // e.g. 16:9
        public let frameRate: String        // e.g. 25.000 FPS
        public let frameRateMode: String    // Constant / Variable
        public let bitRateKbps: Int?
        public let pixelFormat: String      // e.g. yuv420p
        public let chromaSubsampling: String // e.g. 4:2:0
        public let bitDepth: Int            // e.g. 8 / 10
        public let scanType: String         // Progressive / Interlaced
        public let bitsPerPixelFrame: Double? // e.g. 0.049
        public let streamSizeBytes: Int64?
        public let streamSizePercent: Double?
        public let colorRange: String       // Limited / Full
        public let colorPrimaries: String   // BT.709 / BT.2020
        public let colorTransfer: String    // BT.709 / PQ / HLG
        public let colorMatrix: String      // BT.709 / BT.2020nc
    }

    public struct AudioStream: Sendable {
        public let index: Int
        public let codecName: String        // e.g. AAC LC / FLAC / Opus
        public let codecLongName: String
        public let bitRateKbps: Int?
        public let channels: Int
        public let channelLayout: String    // e.g. Stereo / 5.1
        public let sampleRateHz: Int
        public let language: String
        public let streamSizeBytes: Int64?
        public let streamSizePercent: Double?
    }

    public struct SubtitleStream: Sendable {
        public let index: Int
        public let codecName: String
        public let language: String
        public let title: String
    }

    public struct MetadataEntry: Sendable, Equatable {
        public let key: String
        public let value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    public struct MetadataSection: Sendable, Equatable {
        public let title: String
        public let entries: [MetadataEntry]

        public init(title: String, entries: [MetadataEntry]) {
            self.title = title
            self.entries = entries
        }
    }

    public struct GPSLocation: Sendable, Equatable {
        public let latitude: Double
        public let longitude: Double
        public let altitudeMeters: Double?
        public let directionDegrees: Double?
        public let speedKmh: Double?
        public let timestampUTC: String?

        public init(
            latitude: Double,
            longitude: Double,
            altitudeMeters: Double? = nil,
            directionDegrees: Double? = nil,
            speedKmh: Double? = nil,
            timestampUTC: String? = nil
        ) {
            self.latitude = latitude
            self.longitude = longitude
            self.altitudeMeters = altitudeMeters
            self.directionDegrees = directionDegrees
            self.speedKmh = speedKmh
            self.timestampUTC = timestampUTC
        }

        public var decimalPair: String {
            String(format: "%.6f, %.6f", latitude, longitude)
        }

        public var formattedCoordinates: String {
            let latHem = latitude >= 0 ? "N" : "S"
            let lonHem = longitude >= 0 ? "E" : "W"
            return String(format: "%.6f° %@, %.6f° %@  (%@)", abs(latitude), latHem, abs(longitude), lonHem, decimalPair)
        }

        public func appleMapsURL(label: String? = nil) -> URL? {
            var comps = URLComponents(string: "https://maps.apple.com/")
            var items = [URLQueryItem(name: "ll", value: String(format: "%.6f,%.6f", latitude, longitude))]
            if let label, !label.isEmpty {
                items.append(URLQueryItem(name: "q", value: label))
            }
            comps?.queryItems = items
            return comps?.url
        }
    }

    public struct FileExtendedInfo: Sendable, Equatable {
        public let whereFroms: [String]
        public let quarantineSummary: String?
        public let xattrEntries: [MetadataEntry]

        public var isEmpty: Bool {
            whereFroms.isEmpty && quarantineSummary == nil && xattrEntries.isEmpty
        }

        public init(whereFroms: [String] = [], quarantineSummary: String? = nil, xattrEntries: [MetadataEntry] = []) {
            self.whereFroms = whereFroms
            self.quarantineSummary = quarantineSummary
            self.xattrEntries = xattrEntries
        }
    }

    public struct ImageDetail: Sendable {
        public let width: Int
        public let height: Int
        public let colorModel: String
        public let colorProfile: String
        public let bitDepth: Int?
        public let dpi: Int?
        public let cameraMake: String?
        public let cameraModel: String?
        public let lensModel: String?
        public let iso: Int?
        public let aperture: String?
        public let shutterSpeed: String?
        public let dateTimeOriginal: String?
        public let dateTimeDigitized: String?
        public let focalLengthMm: Double?
        public let focalLength35mm: Int?
        public let exposureBiasEV: Double?
        public let exposureProgram: String?
        public let meteringMode: String?
        public let whiteBalance: String?
        public let flash: String?
        public let orientation: String?
        public let software: String?
        public let artist: String?
        public let copyright: String?
        public let hasAlpha: Bool?
        public let frameCount: Int
        public let livePhotoAssetID: String?
        public let iptcCaption: String?
        public let iptcKeywords: [String]
        public let iptcLocation: String?
        public let gps: GPSLocation?
    }

    public let sourceEngine: String // "FFprobe 深度可视化" / "ImageIO 原生" / "PDFKit 原生" / "macOS 扩展属性"
    public let containerFormat: String
    public let fileSizeBytes: Int64
    public let durationSeconds: Double?
    public let overallBitRateKbps: Int?
    public let videoStreams: [VideoStream]
    public let audioStreams: [AudioStream]
    public let subtitleStreams: [SubtitleStream]
    public let imageDetail: ImageDetail?
    public let pdfPageCount: Int?
    public let gps: GPSLocation?
    public let creationDate: String?
    public let deviceSummary: String?
    public let pdfMetadata: [MetadataEntry]
    public let extendedInfo: FileExtendedInfo?
    public let rawMetadataSections: [MetadataSection]

    public init(
        sourceEngine: String,
        containerFormat: String,
        fileSizeBytes: Int64,
        durationSeconds: Double?,
        overallBitRateKbps: Int?,
        videoStreams: [VideoStream],
        audioStreams: [AudioStream],
        subtitleStreams: [SubtitleStream],
        imageDetail: ImageDetail?,
        pdfPageCount: Int?,
        gps: GPSLocation? = nil,
        creationDate: String? = nil,
        deviceSummary: String? = nil,
        pdfMetadata: [MetadataEntry] = [],
        extendedInfo: FileExtendedInfo? = nil,
        rawMetadataSections: [MetadataSection] = []
    ) {
        self.sourceEngine = sourceEngine
        self.containerFormat = containerFormat
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
        self.overallBitRateKbps = overallBitRateKbps
        self.videoStreams = videoStreams
        self.audioStreams = audioStreams
        self.subtitleStreams = subtitleStreams
        self.imageDetail = imageDetail
        self.pdfPageCount = pdfPageCount
        self.gps = gps
        self.creationDate = creationDate
        self.deviceSummary = deviceSummary
        self.pdfMetadata = pdfMetadata
        self.extendedInfo = extendedInfo
        self.rawMetadataSections = rawMetadataSections
    }

    public var formattedDuration: String {
        guard let d = durationSeconds, d > 0 else { return "--" }
        let total = MediaProbeService.safeInt(d, min: 0, max: 86_400 * 365 * 100) ?? 0
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return "\(h) h \(m) min \(s) s" }
        if m > 0 { return "\(m) min \(s) s" }
        return "\(s) s"
    }
}

/// 会话级常驻内存媒体元信息缓存（窗口/标签页存活期间绝不主动驱逐，也不受 MemoryManager 清理影响）：
/// 每条 MediaMetadata 仅约 120 字节，即使缓存 50,000 个视频/音频文件也仅占用约 6 MB 内存；
/// 设有 100,000 条高水位上限（超限时仅淘汰最旧 20%），防止跨周常驻无限增长。
/// 目录刷新、移动/删除文件或跨标签页切回时可微秒级 O(1) 回填，彻底杜绝属性丢失与重复探测。
public final class MediaMetadataSessionCache: @unchecked Sendable {
    public static let shared = MediaMetadataSessionCache()
    public let maxEntries: Int

    private struct Entry: Sendable {
        let mtimeNs: Int64
        let fileSize: Int64
        let media: MediaMetadata
        var stamp: UInt64
    }

    private let lock = NSLock()
    private var storage: [String: Entry] = [:]
    private var clock: UInt64 = 0

    public init(maxEntries: Int = 100_000) {
        self.maxEntries = max(16, maxEntries)
    }

    public func get(path: String, mtimeNs: Int64, fileSize: Int64) -> MediaMetadata? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = storage[path] else { return nil }
        let mtimeMatches: Bool
        if mtimeNs == 0 || entry.mtimeNs == 0 {
            mtimeMatches = true
        } else {
            let delta = entry.mtimeNs >= mtimeNs
                ? entry.mtimeNs.subtractingReportingOverflow(mtimeNs)
                : mtimeNs.subtractingReportingOverflow(entry.mtimeNs)
            mtimeMatches = !delta.overflow && delta.partialValue <= 1_000
        }
        if mtimeMatches,
           (entry.fileSize == fileSize || fileSize == 0 || entry.fileSize == 0) {
            clock &+= 1
            entry.stamp = clock
            storage[path] = entry
            return entry.media
        }
        return nil
    }

    public func set(path: String, mtimeNs: Int64, fileSize: Int64, media: MediaMetadata) {
        lock.lock()
        clock &+= 1
        storage[path] = Entry(mtimeNs: mtimeNs, fileSize: fileSize, media: media, stamp: clock)
        if storage.count > maxEntries {
            let evictCount = max(1, maxEntries / 5)
            let oldestKeys = storage.sorted { $0.value.stamp < $1.value.stamp }.prefix(evictCount).map(\.key)
            for k in oldestKeys {
                storage.removeValue(forKey: k)
            }
        }
        lock.unlock()
    }

    public func removeAll() {
        lock.lock()
        storage.removeAll(keepingCapacity: false)
        clock = 0
        lock.unlock()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }
}

public enum MediaProbeService {
    /// 安全浮点转整数：拦截 NaN / Inf / 越界值，防止畸形 EXIF、FFprobe 或未来 mtime 触发 Swift 运行时 Trap
    internal static func safeInt(_ value: Double, min minVal: Int = Int.min, max maxVal: Int = Int.max) -> Int? {
        guard value.isFinite else { return nil }
        let rounded = value.rounded()
        guard rounded >= Double(minVal), rounded <= Double(maxVal),
              rounded > Double(Int.min) * 0.999999, rounded < Double(Int.max) * 0.999999 else {
            return nil
        }
        return Int(rounded)
    }

    internal static func safeInt64(_ value: Double) -> Int64? {
        guard value.isFinite else { return nil }
        // Int64.max = 9.223372036854775e18; 留出 Double 精度安全裕度
        guard value >= -9_000_000_000_000_000_000.0, value <= 9_000_000_000_000_000_000.0 else {
            return nil
        }
        return Int64(value)
    }

    /// 从 lstat 整数 timespec 安全计算纳秒时间戳（对 2262 年后 / 1677 年前饱和钳制，不溢出 Trap）
    internal static func safeMtimeNs(for url: URL) -> Int64 {
        var st = stat()
        if lstat(url.path, &st) == 0 {
            let sec = Int64(st.st_mtimespec.tv_sec)
            let nsec = Int64(st.st_mtimespec.tv_nsec)
            let (prod, ov1) = sec.multipliedReportingOverflow(by: 1_000_000_000)
            if ov1 { return sec >= 0 ? Int64.max : Int64.min }
            let (sum, ov2) = prod.addingReportingOverflow(nsec)
            return ov2 ? (sec >= 0 ? Int64.max : Int64.min) : sum
        }
        return 0
    }

    internal static func safeMtimeNs(from date: Date?) -> Int64 {
        guard let date else { return 0 }
        let secs = date.timeIntervalSince1970
        guard secs.isFinite else { return 0 }
        return safeInt64(secs * 1_000_000_000.0) ?? (secs >= 0 ? Int64.max : Int64.min)
    }

    /// 安全格式化快门速度：拦截极小曝光时间（如 1e-25）导致的 Int 溢出 Trap
    internal static func formatShutterSpeed(_ exp: Double) -> String? {
        guard exp.isFinite, exp > 0 else { return nil }
        if exp < 1.0 {
            let inv = 1.0 / exp
            if inv.isFinite, inv <= 1_000_000_000.0, let denom = safeInt(inv, min: 1, max: 1_000_000_000) {
                return "1/\(denom) s"
            }
            return String(format: "%.2e s", exp)
        }
        return String(format: "%.2f s", exp)
    }

    /// 为 ffmpeg/ffprobe 本地文件参数加 file: 前缀（隔离以 '-' 开头的文件名与协议注入）
    private static func safeFileInputArg(_ url: URL) -> String {
        let p = url.standardizedFileURL.path
        return "file:" + p
    }

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "avif", "jxl", "cr2", "nef", "arw", "dng", "psd"
    ]
    private static let avFoundationFastExtensions: Set<String> = [
        "mp4", "mov", "m4v", "m4a", "mp3", "aac", "wav", "aiff", "caf"
    ]
    private static let avExtensions: Set<String> = [
        "mp4", "mov", "mkv", "avi", "webm", "flv", "m4v", "ts", "wmv", "rmvb", "m2ts",
        "mp3", "m4a", "flac", "wav", "aac", "ogg", "opus", "aiff", "caf"
    ]

    /// 判断文件扩展名是否支持媒体元信息探测（用于在后台任务开始前快速跳过无关文件）
    public static func isProbeableExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        return lower == "pdf" || imageExtensions.contains(lower) || avExtensions.contains(lower)
    }

    /// O(1) 同步内存缓存查询（绝不触发磁盘 I/O 或子进程，供目录加载与增量刷新瞬时回填）
    public static func cachedInMemory(for url: URL, modificationDate: Date? = nil, fileSize: Int64 = 0) -> MediaMetadata? {
        let key = url.standardizedFileURL.path
        let mtimeNs = safeMtimeNs(from: modificationDate)
        return MediaMetadataSessionCache.shared.get(path: key, mtimeNs: mtimeNs, fileSize: fileSize)
    }

    /// 手动写入会话内存缓存（例如右侧预览区完成深度探测后立即反哺列表视图）
    public static func storeInMemory(_ media: MediaMetadata, for url: URL, modificationDate: Date? = nil, fileSize: Int64 = 0) {
        let key = url.standardizedFileURL.path
        let mtimeNs = safeMtimeNs(from: modificationDate)
        MediaMetadataSessionCache.shared.set(path: key, mtimeNs: mtimeNs, fileSize: fileSize, media: media)
    }

    /// 异步协程探测接口（供列表并发流式补全使用：原生 AVFoundation 容器零子进程 ~1-2ms 极速解析）
    public static func probeAsync(url: URL) async -> MediaMetadata? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let ext = url.pathExtension.lowercased()
        guard isProbeableExtension(ext) else { return nil }

        let stdPath = url.standardizedFileURL.path
        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
        guard vals?.isDirectory != true else { return nil }
        let mtimeNs = safeMtimeNs(for: url)
        let size = Int64(vals?.fileSize ?? 0)

        if let memHit = MediaMetadataSessionCache.shared.get(path: stdPath, mtimeNs: mtimeNs, fileSize: size) {
            return memHit
        }
        if let cached = ThumbnailCacheDB.shared.getCachedMetadata(path: stdPath, mtimeNs: mtimeNs, fileSize: size),
           let media = cached.media {
            MediaMetadataSessionCache.shared.set(path: stdPath, mtimeNs: mtimeNs, fileSize: size, media: media)
            return media
        }

        var meta: MediaMetadata?
        if ext == "pdf" {
            if let pdf = PDFDocument(url: url) {
                meta = MediaMetadata(pageCount: pdf.pageCount)
            }
        } else if imageExtensions.contains(ext) {
            meta = probeImageIO(url: url)
        } else if avFoundationFastExtensions.contains(ext) {
            if let fast = await probeAVFoundationAsync(url: url) {
                meta = fast
            } else {
                meta = probeFFprobe(url: url)
            }
        } else if avExtensions.contains(ext) {
            meta = probeFFprobe(url: url)
        }

        if let meta {
            MediaMetadataSessionCache.shared.set(path: stdPath, mtimeNs: mtimeNs, fileSize: size, media: meta)
            ThumbnailCacheDB.shared.saveMetadata(path: stdPath, mtimeNs: mtimeNs, fileSize: size, sha256: nil, media: meta)
        }
        return meta
    }

    public static func probe(url: URL) -> MediaMetadata? {
        // SF_DATALESS 云端占位文件（含软链目标）绝对不触发探测或自动下载
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let ext = url.pathExtension.lowercased()
        guard isProbeableExtension(ext) else { return nil }

        let stdPath = url.standardizedFileURL.path
        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
        guard vals?.isDirectory != true else { return nil }
        let mtimeNs = safeMtimeNs(for: url)
        let size = Int64(vals?.fileSize ?? 0)

        // 1) 优先命中常驻会话内存缓存（微秒级，窗口存活期间永不丢失）
        if let memHit = MediaMetadataSessionCache.shared.get(path: stdPath, mtimeNs: mtimeNs, fileSize: size) {
            return memHit
        }

        // 2) 其次命中本地 SQLite 缓存并回填至会话内存
        if let cached = ThumbnailCacheDB.shared.getCachedMetadata(path: stdPath, mtimeNs: mtimeNs, fileSize: size),
           let media = cached.media {
            MediaMetadataSessionCache.shared.set(path: stdPath, mtimeNs: mtimeNs, fileSize: size, media: media)
            return media
        }

        var meta: MediaMetadata?
        if ext == "pdf" {
            if let pdf = PDFDocument(url: url) {
                meta = MediaMetadata(pageCount: pdf.pageCount)
            }
        } else if imageExtensions.contains(ext) {
            meta = probeImageIO(url: url)
        } else if avExtensions.contains(ext) {
            meta = probeFFprobe(url: url)
        }

        if let meta {
            MediaMetadataSessionCache.shared.set(path: stdPath, mtimeNs: mtimeNs, fileSize: size, media: meta)
            ThumbnailCacheDB.shared.saveMetadata(path: stdPath, mtimeNs: mtimeNs, fileSize: size, sha256: nil, media: meta)
        }
        return meta
    }

    /// 供 ⌘I 详细属性面板使用的深度媒体探测（支持可选 FFprobe 深度解析，返回结构化卡片模型）
    public static func inspectDeep(url: URL, useFFprobe: Bool = true) -> DeepMediaInspection? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? Int64) ?? 0
        let ext = url.pathExtension.lowercased()
        let extInfo = inspectExtendedAttributes(url: url)
        let nonEmptyExtInfo = extInfo.isEmpty ? nil : extInfo

        if ext == "pdf", let pdf = PDFDocument(url: url) {
            var pdfMeta: [DeepMediaInspection.MetadataEntry] = []
            if let docAttrs = pdf.documentAttributes {
                let mapping: [(PDFDocumentAttribute, String)] = [
                    (.titleAttribute, L("文档标题", "Title")),
                    (.authorAttribute, L("作者", "Author")),
                    (.subjectAttribute, L("主题", "Subject")),
                    (.creatorAttribute, L("创建工具", "Creator")),
                    (.producerAttribute, L("生成引擎", "Producer")),
                    (.keywordsAttribute, L("关键词", "Keywords"))
                ]
                for (attrKey, label) in mapping {
                    if let val = docAttrs[attrKey], let str = formatMetadataValue(val) {
                        pdfMeta.append(DeepMediaInspection.MetadataEntry(key: label, value: str))
                    }
                }
            }
            if let firstPage = pdf.page(at: 0) {
                let b = firstPage.bounds(for: .mediaBox)
                pdfMeta.append(DeepMediaInspection.MetadataEntry(key: L("首页尺寸", "First Page Size"), value: String(format: "%.0f × %.0f pt (%.1f × %.1f mm)", b.width, b.height, b.width * 25.4 / 72.0, b.height * 25.4 / 72.0)))
            }
            pdfMeta.append(DeepMediaInspection.MetadataEntry(key: L("加密保护", "Encrypted"), value: pdf.isEncrypted ? L("是（已加密）", "Yes (Encrypted)") : L("否", "No")))
            return DeepMediaInspection(
                sourceEngine: L("PDFKit 原生", "PDFKit Native"),
                containerFormat: "PDF Document",
                fileSizeBytes: fileSize,
                durationSeconds: nil,
                overallBitRateKbps: nil,
                videoStreams: [],
                audioStreams: [],
                subtitleStreams: [],
                imageDetail: nil,
                pdfPageCount: pdf.pageCount,
                pdfMetadata: pdfMeta,
                extendedInfo: nonEmptyExtInfo
            )
        }

        if imageExtensions.contains(ext), let imgResult = inspectImageDetail(url: url) {
            let img = imgResult.detail
            let cam = [img.cameraMake, img.cameraModel].compactMap { $0 }.joined(separator: " ")
            return DeepMediaInspection(
                sourceEngine: L("ImageIO 原生", "ImageIO Native"),
                containerFormat: ext.uppercased(),
                fileSizeBytes: fileSize,
                durationSeconds: nil,
                overallBitRateKbps: nil,
                videoStreams: [],
                audioStreams: [],
                subtitleStreams: [],
                imageDetail: img,
                pdfPageCount: nil,
                gps: img.gps,
                creationDate: img.dateTimeOriginal ?? img.dateTimeDigitized,
                deviceSummary: cam.isEmpty ? nil : cam,
                extendedInfo: nonEmptyExtInfo,
                rawMetadataSections: imgResult.rawSections
            )
        }

        if useFFprobe, avExtensions.contains(ext), let ffprobe = ToolLocator.ffprobePath {
            let res = ToolLocator.run(
                executable: ffprobe,
                arguments: ["-v", "quiet", "-protocol_whitelist", "file", "-enable_drefs", "0", "-print_format", "json", "-show_format", "-show_streams", "-i", safeFileInputArg(url)],
                timeoutSeconds: 10.0
            )
            if res.succeeded, let data = res.stdout.data(using: .utf8), let parsed = parseFFprobeJSON(data, fileSizeBytes: fileSize) {
                return DeepMediaInspection(
                    sourceEngine: parsed.sourceEngine,
                    containerFormat: parsed.containerFormat,
                    fileSizeBytes: parsed.fileSizeBytes,
                    durationSeconds: parsed.durationSeconds,
                    overallBitRateKbps: parsed.overallBitRateKbps,
                    videoStreams: parsed.videoStreams,
                    audioStreams: parsed.audioStreams,
                    subtitleStreams: parsed.subtitleStreams,
                    imageDetail: parsed.imageDetail,
                    pdfPageCount: parsed.pdfPageCount,
                    gps: parsed.gps,
                    creationDate: parsed.creationDate,
                    deviceSummary: parsed.deviceSummary,
                    pdfMetadata: parsed.pdfMetadata,
                    extendedInfo: nonEmptyExtInfo,
                    rawMetadataSections: parsed.rawMetadataSections
                )
            }
        }

        if let nonEmptyExtInfo {
            return DeepMediaInspection(
                sourceEngine: L("macOS 扩展属性", "macOS Extended Attributes"),
                containerFormat: ext.isEmpty ? L("文件", "File") : ext.uppercased(),
                fileSizeBytes: fileSize,
                durationSeconds: nil,
                overallBitRateKbps: nil,
                videoStreams: [],
                audioStreams: [],
                subtitleStreams: [],
                imageDetail: nil,
                pdfPageCount: nil,
                extendedInfo: nonEmptyExtInfo
            )
        }
        return nil
    }

    /// 纯 JSON 解析器（可供单元测试离线验证 MediaInfo 级所有参数计算）
    public static func parseFFprobeJSON(_ data: Data, fileSizeBytes: Int64) -> DeepMediaInspection? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let format = json["format"] as? [String: Any] ?? [:]
        let streams = json["streams"] as? [[String: Any]] ?? []

        let formatLong = (format["format_long_name"] as? String) ?? (format["format_name"] as? String) ?? "Media Container"
        let duration = (format["duration"] as? String).flatMap(Double.init)
        let overallBR = (format["bit_rate"] as? String).flatMap(Int.init).map { $0 / 1000 }
        let effectiveFileSize = fileSizeBytes > 0 ? fileSizeBytes : ((format["size"] as? String).flatMap(Int64.init) ?? 0)

        var videos: [DeepMediaInspection.VideoStream] = []
        var audios: [DeepMediaInspection.AudioStream] = []
        var subs: [DeepMediaInspection.SubtitleStream] = []

        for s in streams {
            let idx = (s["index"] as? Int) ?? 0
            let type = (s["codec_type"] as? String) ?? ""
            let rawCodec = (s["codec_name"] as? String) ?? "unknown"
            let codecLong = (s["codec_long_name"] as? String) ?? rawCodec.uppercased()
            let tags = s["tags"] as? [String: Any] ?? [:]

            if type == "video" {
                let w = (s["width"] as? Int) ?? 0
                let h = (s["height"] as? Int) ?? 0
                let dar = (s["display_aspect_ratio"] as? String) ?? computeAspectRatio(w: w, h: h)
                let avgFps = parseFraction(s["avg_frame_rate"] as? String)
                let rFps = parseFraction(s["r_frame_rate"] as? String)
                let fpsVal = avgFps ?? rFps ?? 0
                let fpsText = fpsVal > 0 ? String(format: "%.3f FPS", fpsVal) : "--"
                let fpsMode = (avgFps != nil && rFps != nil && abs(avgFps! - rFps!) > 0.05) ? "Variable" : "Constant"

                let streamDuration = (s["duration"] as? String).flatMap(Double.init) ?? duration ?? 0
                let brBps = (s["bit_rate"] as? String).flatMap(Int64.init)
                let brKbps = brBps.map { Int($0 / 1000) }
                let streamBytes: Int64? = brBps.map { bps in
                    streamDuration > 0 ? (safeInt64(Double(bps) * streamDuration / 8.0) ?? 0) : 0
                }
                let pct: Double? = (streamBytes != nil && effectiveFileSize > 0)
                    ? min(100.0, Double(streamBytes!) / Double(effectiveFileSize) * 100.0)
                    : nil

                let bpp: Double? = (brBps != nil && w > 0 && h > 0 && fpsVal > 0)
                    ? Double(brBps!) / (Double(w) * Double(h) * fpsVal)
                    : nil

                let profile = (s["profile"] as? String) ?? ""
                let levelInt = (s["level"] as? Int) ?? 0
                let levelStr = levelInt > 0 ? String(format: "L%.1f", Double(levelInt) / 10.0).replacingOccurrences(of: ".0", with: "") : ""
                let profileLevel = [profile, levelStr].filter { !$0.isEmpty }.joined(separator: "@")

                var settingParts: [String] = []
                if let isAvc = s["is_avc"] as? String, isAvc == "true" { settingParts.append("CABAC") }
                if let refs = s["refs"] as? Int, refs > 0 { settingParts.append("\(refs) Ref Frames") }
                let formatSettings = settingParts.isEmpty ? "Standard" : settingParts.joined(separator: " / ")

                let pixFmt = (s["pix_fmt"] as? String) ?? "yuv420p"
                let (chroma, bitDepth) = parsePixelFormat(pixFmt, explicitBits: (s["bits_per_raw_sample"] as? String).flatMap(Int.init))

                let fieldOrder = (s["field_order"] as? String) ?? "progressive"
                let scanType = (fieldOrder == "progressive" || fieldOrder == "unknown") ? "Progressive" : "Interlaced (\(fieldOrder))"

                let displayCodec: String = {
                    switch rawCodec.lowercased() {
                    case "h264": return "AVC (H.264)"
                    case "hevc": return "HEVC (H.265)"
                    case "av1": return "AV1"
                    case "vp9": return "VP9"
                    case "prores": return "Apple ProRes"
                    default: return rawCodec.uppercased()
                    }
                }()

                videos.append(DeepMediaInspection.VideoStream(
                    index: idx + 1,
                    codecName: displayCodec,
                    codecLongName: codecLong,
                    codecTag: (s["codec_tag_string"] as? String) ?? "",
                    profileLevel: profileLevel.isEmpty ? "--" : profileLevel,
                    formatSettings: formatSettings,
                    width: w,
                    height: h,
                    aspectRatio: dar,
                    frameRate: fpsText,
                    frameRateMode: fpsMode,
                    bitRateKbps: brKbps,
                    pixelFormat: pixFmt,
                    chromaSubsampling: chroma,
                    bitDepth: bitDepth,
                    scanType: scanType,
                    bitsPerPixelFrame: bpp,
                    streamSizeBytes: streamBytes,
                    streamSizePercent: pct,
                    colorRange: normalizeColorRange(s["color_range"] as? String),
                    colorPrimaries: normalizeColorStandard(s["color_primaries"] as? String),
                    colorTransfer: normalizeColorStandard(s["color_transfer"] as? String),
                    colorMatrix: normalizeColorStandard(s["color_space"] as? String)
                ))
            } else if type == "audio" {
                let profile = (s["profile"] as? String) ?? ""
                let codecDisplay = profile.isEmpty ? rawCodec.uppercased() : "\(rawCodec.uppercased()) \(profile)"
                let streamDuration = (s["duration"] as? String).flatMap(Double.init) ?? duration ?? 0
                let brBps = (s["bit_rate"] as? String).flatMap(Int64.init)
                let streamBytes: Int64? = brBps.map { streamDuration > 0 ? (safeInt64(Double($0) * streamDuration / 8.0) ?? 0) : 0 }
                let pct: Double? = (streamBytes != nil && effectiveFileSize > 0)
                    ? min(100.0, Double(streamBytes!) / Double(effectiveFileSize) * 100.0)
                    : nil
                let channels = (s["channels"] as? Int) ?? 2
                let layout = (s["channel_layout"] as? String) ?? (channels == 2 ? "Stereo" : "\(channels) ch")
                let sr = (s["sample_rate"] as? String).flatMap(Int.init) ?? 0
                let lang = (tags["language"] as? String) ?? "und"

                audios.append(DeepMediaInspection.AudioStream(
                    index: idx + 1,
                    codecName: codecDisplay,
                    codecLongName: codecLong,
                    bitRateKbps: brBps.map { Int($0 / 1000) },
                    channels: channels,
                    channelLayout: layout,
                    sampleRateHz: sr,
                    language: lang,
                    streamSizeBytes: streamBytes,
                    streamSizePercent: pct
                ))
            } else if type == "subtitle" {
                subs.append(DeepMediaInspection.SubtitleStream(
                    index: idx + 1,
                    codecName: rawCodec.uppercased(),
                    language: (tags["language"] as? String) ?? "und",
                    title: (tags["title"] as? String) ?? ""
                ))
            }
        }

        let formatTags = format["tags"] as? [String: Any] ?? [:]
        var videoGPS: DeepMediaInspection.GPSLocation? = nil
        for key in ["com.apple.quicktime.location.ISO6709", "location", "location-eng"] {
            if let raw = formatTags[key] as? String, let parsed = parseISO6709Location(raw) {
                videoGPS = parsed
                break
            }
        }
        let creationDate = (formatTags["com.apple.quicktime.creationdate"] as? String)
            ?? (formatTags["creation_time"] as? String)
        let qtDevice = [
            formatTags["com.apple.quicktime.make"] as? String,
            formatTags["com.apple.quicktime.model"] as? String,
            formatTags["com.apple.quicktime.software"] as? String
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")

        var rawSections: [DeepMediaInspection.MetadataSection] = []
        let fmtEntries = flattenMetadataDictionary(formatTags)
        if !fmtEntries.isEmpty {
            rawSections.append(DeepMediaInspection.MetadataSection(title: L("容器标签 (Format Tags)", "Format Tags"), entries: fmtEntries))
        }

        return DeepMediaInspection(
            sourceEngine: L("FFprobe 深度可视化", "FFprobe Deep Inspection"),
            containerFormat: formatLong,
            fileSizeBytes: effectiveFileSize,
            durationSeconds: duration,
            overallBitRateKbps: overallBR,
            videoStreams: videos,
            audioStreams: audios,
            subtitleStreams: subs,
            imageDetail: nil,
            pdfPageCount: nil,
            gps: videoGPS,
            creationDate: creationDate,
            deviceSummary: qtDevice.isEmpty ? nil : qtDevice,
            rawMetadataSections: rawSections
        )
    }

    private static func inspectImageDetail(url: URL) -> (detail: DeepMediaInspection.ImageDetail, rawSections: [DeepMediaInspection.MetadataSection])? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let frameCount = max(1, CGImageSourceGetCount(src))
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let colorModel = (props[kCGImagePropertyColorModel] as? String) ?? "RGB"
        let profile = (props[kCGImagePropertyProfileName] as? String) ?? "sRGB"
        let depth = props[kCGImagePropertyDepth] as? Int
        let dpi = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.intValue
        let hasAlpha = props[kCGImagePropertyHasAlpha] as? Bool
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let gpsDict = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        let makerApple = props[kCGImagePropertyMakerAppleDictionary] as? [CFString: Any]

        let isoArr = exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int]
        let fNum = (exif?[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue
        let exp = (exif?[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue
        let shutter: String? = exp.flatMap { formatShutterSpeed($0) }

        let dtOrigBase = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dtOrigOffset = (exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dateTimeOriginal: String? = dtOrigBase.map { base in
            if let off = dtOrigOffset, !off.isEmpty { return "\(base) (\(off))" }
            return base
        }
        let dateTimeDigitized = (exif?[kCGImagePropertyExifDateTimeDigitized] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let focalMm = (exif?[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue
        let focal35 = (exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.intValue
        let evBias = (exif?[kCGImagePropertyExifExposureBiasValue] as? NSNumber)?.doubleValue

        let exposureProgram: String? = (exif?[kCGImagePropertyExifExposureProgram] as? NSNumber).map { n in
            switch n.intValue {
            case 1: return L("手动 (Manual)", "Manual")
            case 2: return L("程序自动 (Normal)", "Program Auto")
            case 3: return L("光圈优先 (Aperture Priority)", "Aperture Priority")
            case 4: return L("快门优先 (Shutter Priority)", "Shutter Priority")
            case 5: return L("创意模式 (Creative)", "Creative")
            case 6: return L("运动模式 (Action)", "Action")
            case 7: return L("人像模式 (Portrait)", "Portrait")
            case 8: return L("风景模式 (Landscape)", "Landscape")
            default: return L("程序 #\(n.intValue)", "Program #\(n.intValue)")
            }
        }
        let meteringMode: String? = (exif?[kCGImagePropertyExifMeteringMode] as? NSNumber).map { n in
            switch n.intValue {
            case 1: return L("平均测光", "Average")
            case 2: return L("中央重点测光", "Center-Weighted")
            case 3: return L("点测光", "Spot")
            case 4: return L("多点测光", "Multi-Spot")
            case 5: return L("评价/矩阵测光", "Pattern / Matrix")
            case 6: return L("局部测光", "Partial")
            default: return L("测光 #\(n.intValue)", "Metering #\(n.intValue)")
            }
        }
        let whiteBalance: String? = (exif?[kCGImagePropertyExifWhiteBalance] as? NSNumber).map { n in
            n.intValue == 0 ? L("自动白平衡", "Auto White Balance") : L("手动白平衡", "Manual White Balance")
        }
        let flash: String? = (exif?[kCGImagePropertyExifFlash] as? NSNumber).map { n in
            let fired = (n.intValue & 1) != 0
            return fired ? L("已闪光 (0x\(String(n.intValue, radix: 16)))", "Fired (0x\(String(n.intValue, radix: 16)))") : L("未闪光", "Did Not Fire")
        }

        let rawOrientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue
            ?? (tiff?[kCGImagePropertyTIFFOrientation] as? NSNumber)?.intValue
        let orientation: String? = rawOrientation.map { o in
            switch o {
            case 1: return L("1（正常 0°）", "1 (Normal 0°)")
            case 2: return L("2（水平翻转）", "2 (Flip Horizontal)")
            case 3: return L("3（旋转 180°）", "3 (Rotate 180°)")
            case 4: return L("4（垂直翻转）", "4 (Flip Vertical)")
            case 5: return L("5（顺时针 90° + 镜像）", "5 (Rotate 90° CW + Mirror)")
            case 6: return L("6（顺时针 90°）", "6 (Rotate 90° CW)")
            case 7: return L("7（逆时针 90° + 镜像）", "7 (Rotate 90° CCW + Mirror)")
            case 8: return L("8（逆时针 90°）", "8 (Rotate 90° CCW)")
            default: return "\(o)"
            }
        }

        // GPS 经纬度、海拔、朝向、速度与 UTC 时间戳
        var gpsLoc: DeepMediaInspection.GPSLocation? = nil
        if let g = gpsDict,
           let rawLat = (g[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue,
           let rawLon = (g[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue {
            let latRef = (g[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() ?? "N"
            let lonRef = (g[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() ?? "E"
            let lat = latRef == "S" ? -abs(rawLat) : abs(rawLat)
            let lon = lonRef == "W" ? -abs(rawLon) : abs(rawLon)
            var alt = (g[kCGImagePropertyGPSAltitude] as? NSNumber)?.doubleValue
            if let a = alt, let altRef = (g[kCGImagePropertyGPSAltitudeRef] as? NSNumber)?.intValue, altRef == 1 {
                alt = -abs(a)
            }
            let dir = (g[kCGImagePropertyGPSImgDirection] as? NSNumber)?.doubleValue
            var spd = (g[kCGImagePropertyGPSSpeed] as? NSNumber)?.doubleValue
            if let s = spd {
                let spdRef = (g[kCGImagePropertyGPSSpeedRef] as? String)?.uppercased() ?? "K"
                if spdRef == "M" { spd = s * 1.60934 }
                else if spdRef == "N" { spd = s * 1.852 }
            }
            let dStamp = g[kCGImagePropertyGPSDateStamp] as? String
            let tStamp = g[kCGImagePropertyGPSTimeStamp] as? String
            let ts = [dStamp, tStamp].compactMap { $0 }.joined(separator: " ")
            gpsLoc = DeepMediaInspection.GPSLocation(
                latitude: lat,
                longitude: lon,
                altitudeMeters: alt,
                directionDegrees: dir,
                speedKmh: spd,
                timestampUTC: ts.isEmpty ? nil : "\(ts) UTC"
            )
        }

        let livePhotoID = (makerApple?["17" as CFString] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let iptcCaption = (iptc?[kCGImagePropertyIPTCCaptionAbstract] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let iptcKeywords = (iptc?[kCGImagePropertyIPTCKeywords] as? [String]) ?? []
        let iptcLocParts = [
            iptc?[kCGImagePropertyIPTCSubLocation] as? String,
            iptc?[kCGImagePropertyIPTCCity] as? String,
            iptc?[kCGImagePropertyIPTCProvinceState] as? String,
            iptc?[kCGImagePropertyIPTCCountryPrimaryLocationName] as? String
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }

        // 收集完整原始元数据字典（EXIF / GPS / TIFF / IPTC / Apple / 顶层属性），确保 100% 不遗漏任何字段
        var rawSections: [DeepMediaInspection.MetadataSection] = []
        let dictSpecs: [(String, CFString)] = [
            (L("GPS 地理定位字典", "GPS Metadata"), kCGImagePropertyGPSDictionary),
            (L("EXIF 拍摄字典", "EXIF Metadata"), kCGImagePropertyExifDictionary),
            (L("TIFF 设备字典", "TIFF Metadata"), kCGImagePropertyTIFFDictionary),
            (L("IPTC 编目字典", "IPTC Metadata"), kCGImagePropertyIPTCDictionary),
            ("Apple MakerNote", kCGImagePropertyMakerAppleDictionary),
            (L("JFIF / PNG / HEIC 容器字典", "JFIF / PNG / HEIC Metadata"), kCGImagePropertyJFIFDictionary)
        ]
        var handledKeys = Set<String>()
        for (title, key) in dictSpecs {
            handledKeys.insert(key as String)
            if let sub = props[key] as? [AnyHashable: Any] {
                let entries = flattenMetadataDictionary(sub)
                if !entries.isEmpty {
                    rawSections.append(DeepMediaInspection.MetadataSection(title: title, entries: entries))
                }
            }
        }
        var topEntries: [DeepMediaInspection.MetadataEntry] = []
        for (k, v) in props {
            let ks = k as String
            if handledKeys.contains(ks) { continue }
            if let sub = v as? [AnyHashable: Any] {
                let subEntries = flattenMetadataDictionary(sub)
                if !subEntries.isEmpty {
                    rawSections.append(DeepMediaInspection.MetadataSection(title: ks, entries: subEntries))
                }
            } else if let formatted = formatMetadataValue(v) {
                topEntries.append(DeepMediaInspection.MetadataEntry(key: ks, value: formatted))
            }
        }
        if !topEntries.isEmpty {
            topEntries.sort { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            rawSections.insert(DeepMediaInspection.MetadataSection(title: L("图像顶层属性", "Top-Level Image Properties"), entries: topEntries), at: 0)
        }

        let detail = DeepMediaInspection.ImageDetail(
            width: w,
            height: h,
            colorModel: colorModel,
            colorProfile: profile,
            bitDepth: depth,
            dpi: dpi,
            cameraMake: (tiff?[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            cameraModel: (tiff?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            lensModel: (exif?[kCGImagePropertyExifLensModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            iso: isoArr?.first,
            aperture: fNum.map { String(format: "f/%.1f", $0) },
            shutterSpeed: shutter,
            dateTimeOriginal: dateTimeOriginal,
            dateTimeDigitized: dateTimeDigitized,
            focalLengthMm: focalMm,
            focalLength35mm: focal35,
            exposureBiasEV: evBias,
            exposureProgram: exposureProgram,
            meteringMode: meteringMode,
            whiteBalance: whiteBalance,
            flash: flash,
            orientation: orientation,
            software: (tiff?[kCGImagePropertyTIFFSoftware] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            artist: (tiff?[kCGImagePropertyTIFFArtist] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            copyright: (tiff?[kCGImagePropertyTIFFCopyright] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            hasAlpha: hasAlpha,
            frameCount: frameCount,
            livePhotoAssetID: (livePhotoID?.isEmpty == false) ? livePhotoID : nil,
            iptcCaption: (iptcCaption?.isEmpty == false) ? iptcCaption : nil,
            iptcKeywords: iptcKeywords,
            iptcLocation: iptcLocParts.isEmpty ? nil : iptcLocParts.joined(separator: " · "),
            gps: gpsLoc
        )
        return (detail, rawSections)
    }

    /// 解析 iPhone/QuickTime 视频 ISO-6709 经纬度字符串（如 "+40.5865-073.9496+012.345/"）
    public static func parseISO6709Location(_ raw: String) -> DeepMediaInspection.GPSLocation? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !s.isEmpty else { return nil }
        var parts: [Double] = []
        var current = ""
        for ch in s {
            if (ch == "+" || ch == "-") && !current.isEmpty {
                if let val = Double(current) { parts.append(val) }
                current = String(ch)
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty, let val = Double(current) { parts.append(val) }
        guard parts.count >= 2, abs(parts[0]) <= 90.0, abs(parts[1]) <= 180.0 else { return nil }
        let alt = parts.count >= 3 ? parts[2] : nil
        return DeepMediaInspection.GPSLocation(latitude: parts[0], longitude: parts[1], altitudeMeters: alt)
    }

    /// 提取 macOS 文件系统扩展属性（下载来源 WhereFroms、隔离来源 Quarantine 及全部 xattr 键名）
    public static func inspectExtendedAttributes(url: URL) -> DeepMediaInspection.FileExtendedInfo {
        let path = url.path
        let listSize = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard listSize > 0 else { return DeepMediaInspection.FileExtendedInfo() }
        var buf = [CChar](repeating: 0, count: listSize)
        let actual = listxattr(path, &buf, listSize, XATTR_NOFOLLOW)
        guard actual > 0 else { return DeepMediaInspection.FileExtendedInfo() }

        var names: [String] = []
        var start = 0
        for i in 0..<actual {
            if buf[i] == 0 {
                if i > start {
                    let slice = buf[start..<i].map { UInt8(bitPattern: $0) }
                    if let name = String(bytes: slice, encoding: .utf8) {
                        names.append(name)
                    }
                }
                start = i + 1
            }
        }

        var whereFroms: [String] = []
        var quarantineSummary: String? = nil
        var entries: [DeepMediaInspection.MetadataEntry] = []

        for name in names.sorted() {
            let valSize = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard valSize >= 0 else { continue }
            if valSize == 0 {
                entries.append(DeepMediaInspection.MetadataEntry(key: name, value: "(0 bytes)"))
                continue
            }
            var data = Data(count: min(valSize, 65_536))
            let readLen = data.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return getxattr(path, name, base, ptr.count, 0, XATTR_NOFOLLOW)
            }
            guard readLen > 0 else { continue }
            let slice = data.prefix(readLen)

            if name == "com.apple.metadata:kMDItemWhereFroms" {
                if let arr = try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil) as? [String] {
                    let nonEmpty = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    whereFroms = nonEmpty
                    entries.append(DeepMediaInspection.MetadataEntry(key: name, value: nonEmpty.joined(separator: "  |  ")))
                    continue
                }
            }
            if name == "com.apple.quarantine", let qStr = String(data: slice, encoding: .utf8) {
                let cols = qStr.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
                var parts: [String] = []
                if cols.count >= 3, !cols[2].isEmpty { parts.append(L("来源应用：\(cols[2])", "Source App: \(cols[2])")) }
                if cols.count >= 2, let ts = UInt64(cols[1], radix: 16) {
                    let formatted = formatLocalDateTime(Date(timeIntervalSince1970: TimeInterval(ts)))
                    parts.append(L("记录时间：\(formatted)", "Recorded: \(formatted)"))
                }
                quarantineSummary = parts.isEmpty ? qStr : parts.joined(separator: "  ·  ")
                entries.append(DeepMediaInspection.MetadataEntry(key: name, value: quarantineSummary ?? qStr))
                continue
            }
            if let plist = try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil),
               let formatted = formatMetadataValue(plist) {
                entries.append(DeepMediaInspection.MetadataEntry(key: name, value: formatted))
            } else if let utf8 = String(data: slice, encoding: .utf8), !utf8.contains("\0") {
                let clean = utf8.trimmingCharacters(in: .whitespacesAndNewlines)
                entries.append(DeepMediaInspection.MetadataEntry(key: name, value: clean.count > 220 ? String(clean.prefix(220)) + "…" : clean))
            } else {
                entries.append(DeepMediaInspection.MetadataEntry(key: name, value: "<Binary \(valSize) bytes>"))
            }
        }
        return DeepMediaInspection.FileExtendedInfo(whereFroms: whereFroms, quarantineSummary: quarantineSummary, xattrEntries: entries)
    }

    private static func flattenMetadataDictionary(_ dict: [AnyHashable: Any]) -> [DeepMediaInspection.MetadataEntry] {
        var result: [DeepMediaInspection.MetadataEntry] = []
        for (k, v) in dict {
            let keyStr = String(describing: k)
            if let formatted = formatMetadataValue(v), !formatted.isEmpty {
                result.append(DeepMediaInspection.MetadataEntry(key: keyStr, value: formatted))
            }
        }
        result.sort { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        return result
    }

    private static func formatMetadataValue(_ value: Any) -> String? {
        if let s = value as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : (t.count > 240 ? String(t.prefix(240)) + "…" : t)
        }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            let d = n.doubleValue
            if d.rounded() == d && abs(d) < 1e15 {
                return safeInt64(d).map(String.init) ?? String(format: "%.2f", d)
            }
            return String(format: "%.6g", d)
        }
        if let arr = value as? [Any] {
            let items = arr.prefix(16).compactMap { formatMetadataValue($0) }
            if items.isEmpty { return nil }
            return items.joined(separator: ", ") + (arr.count > 16 ? L(" … (共 \(arr.count) 项)", " … (\(arr.count) total)") : "")
        }
        if let d = value as? Data {
            return "<Binary \(d.count) bytes>"
        }
        if let date = value as? Date {
            return formatLocalDateTime(date)
        }
        return nil
    }

    private static func formatLocalDateTime(_ date: Date) -> String {
        var t = time_t(date.timeIntervalSince1970)
        var tmVal = tm()
        localtime_r(&t, &tmVal)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d",
            Int(tmVal.tm_year) + 1900,
            Int(tmVal.tm_mon) + 1,
            Int(tmVal.tm_mday),
            Int(tmVal.tm_hour),
            Int(tmVal.tm_min),
            Int(tmVal.tm_sec)
        )
    }

    private static func parseFraction(_ str: String?) -> Double? {
        guard let str else { return nil }
        let parts = str.split(separator: "/")
        if parts.count == 2, let n = Double(parts[0]), let d = Double(parts[1]), d > 0 { return n / d }
        return Double(str)
    }

    private static func computeAspectRatio(w: Int, h: Int) -> String {
        guard w > 0, h > 0 else { return "--" }
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let g = gcd(w, h)
        return "\(w / g):\(h / g)"
    }

    private static func parsePixelFormat(_ pixFmt: String, explicitBits: Int?) -> (chroma: String, bits: Int) {
        let lower = pixFmt.lowercased()
        let chroma: String
        if lower.contains("444") { chroma = "4:4:4" }
        else if lower.contains("422") { chroma = "4:2:2" }
        else if lower.contains("420") { chroma = "4:2:0" }
        else if lower.contains("rgb") || lower.contains("bgr") { chroma = "RGB" }
        else { chroma = pixFmt }

        let bits: Int
        if let explicitBits, explicitBits > 0 { bits = explicitBits }
        else if lower.contains("12le") || lower.contains("12be") || lower.contains("p12") { bits = 12 }
        else if lower.contains("10le") || lower.contains("10be") || lower.contains("p10") { bits = 10 }
        else { bits = 8 }
        return (chroma, bits)
    }

    private static func normalizeColorRange(_ raw: String?) -> String {
        switch raw?.lowercased() {
        case "tv", "mpeg": return "Limited"
        case "pc", "jpeg": return "Full"
        default: return raw ?? "--"
        }
    }

    private static func normalizeColorStandard(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty, raw != "unknown" else { return "--" }
        switch raw.lowercased() {
        case "bt709": return "BT.709"
        case "bt2020", "bt2020nc", "bt2020c": return "BT.2020"
        case "smpte2084": return "PQ (HDR10)"
        case "arib-std-b67": return "HLG"
        case "smpte170m": return "BT.601"
        default: return raw.uppercased()
        }
    }

    private static func probeImageIO(url: URL) -> MediaMetadata? {
        guard let detail = inspectImageDetail(url: url)?.detail else { return nil }
        return MediaMetadata(
            width: detail.width,
            height: detail.height,
            cameraModel: detail.cameraModel,
            colorProfile: detail.colorProfile
        )
    }

    /// 进程内原生 AVFoundation 极速容器头解析（零子进程开销，单文件 ~1-2ms，支持 MP4/MOV/M4V/M4A/MP3/AAC/WAV）
    private static func probeAVFoundationAsync(url: URL) async -> MediaMetadata? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let durationTime = (try? await asset.load(.duration)) ?? .invalid
        let durationSec = CMTimeGetSeconds(durationTime)
        let validDuration: Double? = (durationSec.isFinite && durationSec > 0) ? durationSec : nil

        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard validDuration != nil || !videoTracks.isEmpty || !audioTracks.isEmpty else {
            return nil
        }

        var width: Int?
        var height: Int?
        var videoCodec: String?
        var frameRate: String?
        var bitRateBps: Float = 0

        if let vTrack = videoTracks.first {
            if let natSize = try? await vTrack.load(.naturalSize),
               let transform = try? await vTrack.load(.preferredTransform) {
                let transformed = natSize.applying(transform)
                let w = safeInt(abs(transformed.width), min: 0, max: 1_000_000) ?? 0
                let h = safeInt(abs(transformed.height), min: 0, max: 1_000_000) ?? 0
                if w > 0 && h > 0 {
                    width = w
                    height = h
                }
            }
            if let fps = try? await vTrack.load(.nominalFrameRate), fps > 0 {
                frameRate = String(format: "%.2f", fps).replacingOccurrences(of: ".00", with: "")
            }
            if let dr = try? await vTrack.load(.estimatedDataRate), dr > 0 {
                bitRateBps += dr
            }
            if let descs = try? await vTrack.load(.formatDescriptions), let desc = descs.first {
                videoCodec = fourCCDisplayName(CMFormatDescriptionGetMediaSubType(desc), isVideo: true)
            }
        }

        var audioCodec: String?
        var audioChannels: Int?
        var sampleRateHz: Int?
        if let aTrack = audioTracks.first {
            if let dr = try? await aTrack.load(.estimatedDataRate), dr > 0 {
                bitRateBps += dr
            }
            if let descs = try? await aTrack.load(.formatDescriptions), let desc = descs.first {
                audioCodec = fourCCDisplayName(CMFormatDescriptionGetMediaSubType(desc), isVideo: false)
                if let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                    let asbd = asbdPtr.pointee
                    if asbd.mChannelsPerFrame > 0 { audioChannels = Int(asbd.mChannelsPerFrame) }
                    if asbd.mSampleRate > 0 { sampleRateHz = safeInt(asbd.mSampleRate, min: 1, max: 10_000_000) }
                }
            }
        }

        let totalBitRateKbps: Int? = bitRateBps > 0 ? safeInt(Double(bitRateBps) / 1000.0, min: 0, max: 10_000_000) : nil
        return MediaMetadata(
            width: width,
            height: height,
            durationSeconds: validDuration,
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            frameRate: frameRate,
            bitRateKbps: totalBitRateKbps,
            audioChannels: audioChannels,
            sampleRateHz: sampleRateHz
        )
    }

    private static func fourCCDisplayName(_ code: FourCharCode, isVideo: Bool) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xff),
            UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff),
            UInt8(code & 0xff)
        ]
        let raw = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = raw.lowercased()
        if isVideo {
            switch lower {
            case "hvc1", "hev1", "hevc": return "HEVC (H.265)"
            case "avc1", "avc3", "h264": return "AVC (H.264)"
            case "av01": return "AV1"
            case "vp09", "vp9": return "VP9"
            case "vp08", "vp8": return "VP8"
            case "apch", "apcn", "apcs", "apco", "ap4h", "ap4x": return "Apple ProRes"
            case "mp4v": return "MPEG-4"
            default: return raw.isEmpty ? "Video" : raw.uppercased()
            }
        } else {
            switch lower {
            case "aac", "aacp", "aach", "aace": return "AAC LC"
            case ".mp3", "mp3": return "MP3"
            case "alac": return "ALAC"
            case "flac": return "FLAC"
            case "opus": return "Opus"
            case "lpcm": return "PCM"
            case "ac-3": return "AC-3"
            case "ec-3": return "E-AC-3"
            default: return raw.isEmpty ? "Audio" : raw.uppercased()
            }
        }
    }

    private static func probeFFprobe(url: URL) -> MediaMetadata? {
        guard let deep = inspectDeep(url: url, useFFprobe: true) else { return nil }
        let v = deep.videoStreams.first
        let a = deep.audioStreams.first
        return MediaMetadata(
            width: v?.width,
            height: v?.height,
            durationSeconds: deep.durationSeconds,
            videoCodec: v?.codecName,
            audioCodec: a?.codecName,
            frameRate: v?.frameRate.replacingOccurrences(of: " FPS", with: ""),
            bitRateKbps: deep.overallBitRateKbps ?? v?.bitRateKbps,
            colorProfile: v?.colorPrimaries,
            audioChannels: a?.channels,
            sampleRateHz: a?.sampleRateHz
        )
    }

    /// 使用本机 FFmpeg 为冷门视频/音频生成单帧预览图
    public static func extractPreviewFrame(url: URL) -> NSImage? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        guard let ffmpeg = ToolLocator.ffmpegPath else { return nil }
        let tmpOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism_frame_\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tmpOut) }

        let res = ToolLocator.run(
            executable: ffmpeg,
            arguments: ["-n", "-protocol_whitelist", "file", "-enable_drefs", "0", "-ss", "00:00:01", "-i", safeFileInputArg(url), "-frames:v", "1", "-vf", "scale=640:-1", tmpOut.path],
            timeoutSeconds: 10.0
        )
        guard res.succeeded, let img = NSImage(contentsOf: tmpOut) else { return nil }
        return img
    }

    /// 右键快捷调用 FFmpeg 执行转码/提取音频/抽帧（输出到新文件，不覆写原文件）
    public static func runQuickAction(_ action: FFmpegQuickAction, on url: URL) -> (outputURL: URL?, error: String?) {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
            return (nil, L("「\(url.lastPathComponent)」是尚未下载到本地的 iCloud 云端占位文件，请先下载到本地后再处理", "\"\(url.lastPathComponent)\" is an iCloud placeholder not yet downloaded locally. Please download it first."))
        }
        guard let ffmpeg = ToolLocator.ffmpegPath else {
            return (nil, L("未在本机检测到 ffmpeg（请确认已安装于 /opt/homebrew/bin/ffmpeg）", "ffmpeg was not found on this Mac (please verify /opt/homebrew/bin/ffmpeg is installed)"))
        }
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let outURL: URL
        let args: [String]

        let safeInput = safeFileInputArg(url)
        let baseSecArgs = ["-n", "-protocol_whitelist", "file", "-enable_drefs", "0"]

        switch action {
        case .extractAudioM4A:
            outURL = FolderMergeEngine.uniqueDestinationURL(for: dir.appendingPathComponent("\(stem)_audio.m4a"))
            // 优先尝试真无损流拷贝（-c:a copy），仅当原音轨不兼容 M4A 容器时回退 AAC 192k 重编码
            let copyArgs = baseSecArgs + ["-i", safeInput, "-vn", "-c:a", "copy", outURL.path]
            let copyRes = ToolLocator.run(executable: ffmpeg, arguments: copyArgs, timeoutSeconds: 180.0)
            if copyRes.succeeded {
                return (outURL, nil)
            }
            try? FileManager.default.removeItem(at: outURL)
            args = baseSecArgs + ["-i", safeInput, "-vn", "-c:a", "aac", "-b:a", "192k", outURL.path]
        case .convertToMP4:
            outURL = FolderMergeEngine.uniqueDestinationURL(for: dir.appendingPathComponent("\(stem)_converted.mp4"))
            args = baseSecArgs + ["-i", safeInput, "-c:v", "h264_videotoolbox", "-q:v", "65", "-c:a", "aac", outURL.path]
        case .compressHEVC:
            outURL = FolderMergeEngine.uniqueDestinationURL(for: dir.appendingPathComponent("\(stem)_hevc.mp4"))
            args = baseSecArgs + ["-i", safeInput, "-c:v", "hevc_videotoolbox", "-q:v", "60", "-tag:v", "hvc1", "-c:a", "aac", outURL.path]
        case .extractFirstFramePNG:
            outURL = FolderMergeEngine.uniqueDestinationURL(for: dir.appendingPathComponent("\(stem)_frame.png"))
            args = baseSecArgs + ["-ss", "00:00:01", "-i", safeInput, "-frames:v", "1", outURL.path]
        case .convertImageToWebP:
            outURL = FolderMergeEngine.uniqueDestinationURL(for: dir.appendingPathComponent("\(stem).webp"))
            args = baseSecArgs + ["-i", safeInput, "-quality", "85", outURL.path]
        }

        let res = ToolLocator.run(executable: ffmpeg, arguments: args, timeoutSeconds: 180.0)
        if res.succeeded {
            return (outURL, nil)
        } else {
            return (nil, res.stderr.isEmpty ? L("FFmpeg 执行失败 (code \(res.exitCode))", "FFmpeg failed (code \(res.exitCode))") : String(res.stderr.suffix(300)))
        }
    }
}
