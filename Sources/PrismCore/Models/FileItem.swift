import Foundation
import UniformTypeIdentifiers
import CoreServices

public enum GitFileBadge: String, Codable, Sendable {
    case clean = ""
    case modified = "M"
    case added = "A"
    case deleted = "D"
    case renamed = "R"
    case untracked = "?"
    case conflict = "!"
    case ignored = "I"

    public var displayLabel: String {
        switch self {
        case .clean: return ""
        case .modified: return "M"
        case .added: return "A"
        case .deleted: return "D"
        case .renamed: return "R"
        case .untracked: return "?"
        case .conflict: return "!"
        case .ignored: return "I"
        }
    }
}

public struct ArchiveVirtualPath: Hashable, Codable, Sendable {
    public let archiveURL: URL
    public let innerPath: String

    public init(archiveURL: URL, innerPath: String) {
        self.archiveURL = archiveURL
        self.innerPath = innerPath
    }
}

public struct MediaMetadata: Codable, Hashable, Sendable {
    public var width: Int?
    public var height: Int?
    public var durationSeconds: Double?
    public var videoCodec: String?
    public var audioCodec: String?
    public var frameRate: String?
    public var bitRateKbps: Int?
    public var cameraModel: String?
    public var colorProfile: String?
    public var audioChannels: Int?
    public var sampleRateHz: Int?
    public var pageCount: Int?
    public var extraFields: [String: String]

    public init(
        width: Int? = nil,
        height: Int? = nil,
        durationSeconds: Double? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        frameRate: String? = nil,
        bitRateKbps: Int? = nil,
        cameraModel: String? = nil,
        colorProfile: String? = nil,
        audioChannels: Int? = nil,
        sampleRateHz: Int? = nil,
        pageCount: Int? = nil,
        extraFields: [String: String] = [:]
    ) {
        self.width = width
        self.height = height
        self.durationSeconds = durationSeconds
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.frameRate = frameRate
        self.bitRateKbps = bitRateKbps
        self.cameraModel = cameraModel
        self.colorProfile = colorProfile
        self.audioChannels = audioChannels
        self.sampleRateHz = sampleRateHz
        self.pageCount = pageCount
        self.extraFields = extraFields
    }

    /// 合并已有 `extraFields`（如 Addon v2 扩展列），避免媒体探测回调覆写抹除插件列数据
    public func mergingExtraFields(from existing: MediaMetadata?) -> MediaMetadata {
        guard let prev = existing, !prev.extraFields.isEmpty else { return self }
        var merged = self
        for (k, v) in prev.extraFields where merged.extraFields[k] == nil {
            merged.extraFields[k] = v
        }
        return merged
    }

    public var dimensionsText: String {
        guard let w = width, let h = height, w > 0, h > 0 else { return "" }
        return "\(w) × \(h)"
    }

    public var durationText: String {
        guard let d = durationSeconds, d > 0 else { return "" }
        let total = Int(d.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

public struct FileItem: Identifiable, Hashable, Sendable {
    public var id: String { archivePath.map { "\($0.archiveURL.path)::\($0.innerPath)" } ?? url.path }
    public let url: URL
    public let name: String
    public let fileExtension: String
    public let isDirectory: Bool
    public let isPackage: Bool
    public let isHidden: Bool
    public let isSymlink: Bool
    public var size: Int64
    public var allocatedSize: Int64
    public let creationDate: Date?
    public let modificationDate: Date?
    public let lastAccessDate: Date?
    public let addedDate: Date?
    public let kindDescription: String
    public let utiIdentifier: String
    public let posixPermissions: Int
    public let ownerName: String
    public let groupName: String
    public var finderTags: [String]
    public var finderComment: String
    public var gitStatus: GitFileBadge
    public var gitSummary: String?
    public var sha256Hash: String?
    public var mediaMetadata: MediaMetadata?
    public var starRating: Int
    public var childItemCount: Int?
    public let archivePath: ArchiveVirtualPath?

    public init(
        url: URL,
        name: String,
        fileExtension: String,
        isDirectory: Bool,
        isPackage: Bool = false,
        isHidden: Bool = false,
        isSymlink: Bool = false,
        size: Int64 = 0,
        allocatedSize: Int64 = 0,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        lastAccessDate: Date? = nil,
        addedDate: Date? = nil,
        kindDescription: String = "",
        utiIdentifier: String = "",
        posixPermissions: Int = 0,
        ownerName: String = "",
        groupName: String = "",
        finderTags: [String] = [],
        finderComment: String = "",
        gitStatus: GitFileBadge = .clean,
        gitSummary: String? = nil,
        sha256Hash: String? = nil,
        mediaMetadata: MediaMetadata? = nil,
        starRating: Int = 0,
        childItemCount: Int? = nil,
        archivePath: ArchiveVirtualPath? = nil
    ) {
        self.url = url
        self.name = name
        self.fileExtension = fileExtension
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.isHidden = isHidden
        self.isSymlink = isSymlink
        self.size = size
        self.allocatedSize = allocatedSize
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.lastAccessDate = lastAccessDate
        self.addedDate = addedDate
        self.kindDescription = kindDescription
        self.utiIdentifier = utiIdentifier
        self.posixPermissions = posixPermissions
        self.ownerName = ownerName
        self.groupName = groupName
        self.finderTags = finderTags
        self.finderComment = finderComment
        self.gitStatus = gitStatus
        self.gitSummary = gitSummary
        self.sha256Hash = sha256Hash
        self.mediaMetadata = mediaMetadata
        self.starRating = starRating
        self.childItemCount = childItemCount
        self.archivePath = archivePath
    }

    public var isArchive: Bool {
        let ext = fileExtension.lowercased()
        return ["zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz", "cbz", "cbr"].contains(ext)
    }

    public var permissionsOctal: String {
        String(format: "%03o", posixPermissions & 0o777)
    }

    public var permissionsSymbolic: String {
        let mode = posixPermissions
        let chars: [(Int, String)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x")
        ]
        let prefix = isDirectory ? "d" : (isSymlink ? "l" : "-")
        return prefix + chars.map { (mode & $0.0) != 0 ? $0.1 : "-" }.joined()
    }

    public var formattedSize: String {
        if isDirectory && !isPackage && size <= 0 {
            return "--"
        }
        if isPackage && !isSymlink && size <= 0 {
            return "…"
        }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    public static let resourceKeys: Set<URLResourceKey> = [
        .nameKey,
        .isDirectoryKey,
        .isPackageKey,
        .isHiddenKey,
        .isSymbolicLinkKey,
        .fileSizeKey,
        .totalFileAllocatedSizeKey,
        .creationDateKey,
        .contentModificationDateKey,
        .contentAccessDateKey,
        .addedToDirectoryDateKey,
        .localizedTypeDescriptionKey,
        .contentTypeKey,
        .tagNamesKey
    ]

    public static func from(
        url: URL,
        includePosix: Bool = true,
        includeComment: Bool = false,
        refreshMetadata: Bool = false
    ) -> FileItem {
        var targetURL = url
        if refreshMetadata {
            targetURL.removeAllCachedResourceValues()
        }
        let values = try? targetURL.resourceValues(forKeys: resourceKeys)
        let name = values?.name ?? targetURL.lastPathComponent
        var isDir = values?.isDirectory ?? false
        let isHidden = values?.isHidden ?? name.hasPrefix(".")
        var isSymlink = values?.isSymbolicLink ?? false
        var size = Int64(values?.fileSize ?? 0)
        var allocSize = Int64(values?.totalFileAllocatedSize ?? 0)
        var createdDate = values?.creationDate
        var modDate = values?.contentModificationDate
        var accessDate = values?.contentAccessDate
        let uti = values?.contentType?.identifier ?? ""
        // 原地刷新时直读 POSIX xattr，彻底绕过 Foundation NSURL 旧 resourceValues 缓存导致颜色标签延迟显示的问题；统一去重中英标准色标别名
        let rawTags = refreshMetadata
            ? FileMetadataTagService.readTags(for: targetURL).map(\.name)
            : (values?.tagNames ?? [])
        let tags = rawTags.isEmpty ? [] : FileMetadataTagService.deduplicatedTagNames(rawTags)
        let comment = includeComment ? FileMetadataTagService.readFinderComment(for: targetURL) : ""

        var perms = 0
        var owner = ""
        var group = ""
        // 优化：使用单次 POSIX lstat 替代 FileManager.attributesOfItem，大目录零 ObjC 字典分配；
        // 同时在部分卷/沙盒环境 resourceValues 返回 nil 时兜底补齐大小与时间戳
        if includePosix || values == nil {
            var st = stat()
            if lstat(url.path, &st) == 0 {
                if values == nil {
                    isDir = (st.st_mode & S_IFMT) == S_IFDIR
                    isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
                    if !isDir { size = Int64(st.st_size) }
                    modDate = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
                    createdDate = Date(timeIntervalSince1970: TimeInterval(st.st_birthtimespec.tv_sec) + TimeInterval(st.st_birthtimespec.tv_nsec) / 1_000_000_000.0)
                    accessDate = Date(timeIntervalSince1970: TimeInterval(st.st_atimespec.tv_sec) + TimeInterval(st.st_atimespec.tv_nsec) / 1_000_000_000.0)
                }
                if includePosix {
                    perms = Int(st.st_mode & 0o7777)
                    owner = PosixNameCache.shared.userName(for: st.st_uid)
                    group = PosixNameCache.shared.groupName(for: st.st_gid)
                }
            }
        }

        let knownPkgExts: Set<String> = ["app", "bundle", "framework", "kext", "plugin", "prefpane", "rtfd", "pages", "numbers", "key", "xcodeproj", "xcworkspace", "playground"]
        let isPkg = (values?.isPackage ?? false) || (isDir && knownPkgExts.contains(url.pathExtension.lowercased()))
        let ext = isDir && !isPkg ? "" : url.pathExtension
        let kind = values?.localizedTypeDescription ?? (isPkg ? "Package" : (isDir ? "Folder" : "Document"))

        // 修复 /Applications 下 .app 等软件包（isPackage == true）因为本身是目录导致 fileSize 返回 0 KB 的问题：
        // 优先走 CoreServices Spotlight 元数据 (kMDItemFSSize) 微秒级直读，零磁盘遍历；未命中时由缓存或后台补全
        if isPkg && size == 0 {
            if let pkgSize = PackageSizeCache.shared.fastLookup(for: url, modificationDate: modDate) {
                size = pkgSize.logical
                allocSize = pkgSize.physical
            }
        }

        return FileItem(
            url: url,
            name: name,
            fileExtension: ext,
            isDirectory: isDir,
            isPackage: isPkg,
            isHidden: isHidden,
            isSymlink: isSymlink,
            size: size,
            allocatedSize: allocSize,
            creationDate: createdDate,
            modificationDate: modDate,
            lastAccessDate: accessDate,
            addedDate: values?.addedToDirectoryDate,
            kindDescription: kind,
            utiIdentifier: uti,
            posixPermissions: perms,
            ownerName: owner,
            groupName: group,
            finderTags: tags,
            finderComment: comment,
            starRating: refreshMetadata
                ? FileRatingStore.shared.rating(for: url)
                : FileRatingStore.shared.cachedRating(for: url)
        )
    }

    /// 线程安全的 POSIX UID/GID 名称缓存（使用可重入 getpwuid_r / getgrgid_r，杜绝多线程并发读写共享静态缓冲区）
    private final class PosixNameCache: @unchecked Sendable {
        static let shared = PosixNameCache()
        private let lock = NSLock()
        private var uidCache: [uid_t: String] = [:]
        private var gidCache: [gid_t: String] = [:]

        func userName(for uid: uid_t) -> String {
            lock.lock()
            if let hit = uidCache[uid] {
                lock.unlock()
                return hit
            }
            lock.unlock()

            var pwd = passwd()
            var result: UnsafeMutablePointer<passwd>?
            var buf = [CChar](repeating: 0, count: 16384)
            let name: String
            if getpwuid_r(uid, &pwd, &buf, buf.count, &result) == 0, let pw = result, let cName = pw.pointee.pw_name {
                name = String(cString: cName)
            } else {
                name = String(uid)
            }
            lock.lock()
            if uidCache.count > 256 { uidCache.removeAll(keepingCapacity: true) }
            uidCache[uid] = name
            lock.unlock()
            return name
        }

        func groupName(for gid: gid_t) -> String {
            lock.lock()
            if let hit = gidCache[gid] {
                lock.unlock()
                return hit
            }
            lock.unlock()

            var grp = group()
            var result: UnsafeMutablePointer<group>?
            var buf = [CChar](repeating: 0, count: 16384)
            let name: String
            if getgrgid_r(gid, &grp, &buf, buf.count, &result) == 0, let gr = result, let cGroup = gr.pointee.gr_name {
                name = String(cString: cGroup)
            } else {
                name = String(gid)
            }
            lock.lock()
            if gidCache.count > 256 { gidCache.removeAll(keepingCapacity: true) }
            gidCache[gid] = name
            lock.unlock()
            return name
        }
    }

    /// Unix 极客能力：读取符号链接目标路径
    public static func symlinkDestination(for url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    /// Unix 极客能力：POSIX chmod 修改权限（支持八进制如 0o755 / 0o644；拒绝穿透符号链接修改外部目标权限）
    @discardableResult
    public static func setPosixPermissions(_ mode: Int, for url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) != S_IFLNK else { return false }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return fchmod(fd, mode_t(mode & 0o7777)) == 0
    }

    /// 应用程序与软件包（.app / .bundle / .framework / .prefPane / .plugin / .kext / .appex 等）版本号信息
    public struct BundleVersionInfo: Equatable, Sendable {
        public let shortVersion: String?
        public let buildVersion: String?
        public let bundleIdentifier: String?
        public let minimumOSVersion: String?

        /// 完整版本展示文案：如 "1.2.3 (45)"；若短版本号与构建号相同或已包含，则自动去重为 "1.2.3"
        public var displayString: String {
            switch (shortVersion, buildVersion) {
            case let (s?, b?) where b != s && !s.contains(b):
                return "\(s) (\(b))"
            case let (s?, _):
                return s
            case let (nil, b?):
                return b
            case (nil, nil):
                return ""
            }
        }

        /// 紧凑版本文案（用于副标题一行展示）：优先短版本号，否则回退构建号
        public var compactDisplayString: String {
            shortVersion ?? buildVersion ?? ""
        }
    }

    /// 轻量无缓存直读软件包 Info.plist（兼容标准 macOS Contents/Info.plist 与浅层 iOS/PlayCover 根目录 Info.plist），
    /// 自动跳过云端未下载占位文件 (SF_DATALESS)，绝不触发 iCloud 下载或保留 Bundle 对象
    public static func bundleVersionInfo(for url: URL) -> BundleVersionInfo? {
        let fm = FileManager.default
        let candidates = [
            url.appendingPathComponent("Contents/Info.plist"),
            url.appendingPathComponent("Info.plist")
        ]
        var plistURL: URL?
        for candidate in candidates {
            var st = stat()
            if lstat(candidate.path, &st) == 0,
               (st.st_mode & S_IFMT) == S_IFREG,
               (st.st_flags & UInt32(SF_DATALESS)) == 0,
               fm.isReadableFile(atPath: candidate.path) {
                plistURL = candidate
                break
            }
        }
        guard let plistURL,
              let data = try? Data(contentsOf: plistURL, options: [.mappedIfSafe]),
              let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = raw as? [String: Any] else {
            return nil
        }

        func clean(_ key: String) -> String? {
            if let s = dict[key] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            if let n = dict[key] as? NSNumber {
                return n.stringValue
            }
            return nil
        }

        let shortV = clean("CFBundleShortVersionString")
        let buildV = clean("CFBundleVersion")
        guard shortV != nil || buildV != nil else { return nil }
        let bundleID = clean("CFBundleIdentifier")
        let minOS = clean("LSMinimumSystemVersion") ?? clean("MinimumOSVersion")
        return BundleVersionInfo(
            shortVersion: shortV,
            buildVersion: buildV,
            bundleIdentifier: bundleID,
            minimumOSVersion: minOS
        )
    }
}

/// 软件包（.app / .bundle / .rtfd / .pages 等 isPackage 目录）真实体积缓存：
/// 1) 优先微秒级读取 macOS Spotlight 元数据 (kMDItemFSSize / kMDItemPhysicalSize)，/Applications 200+ 应用零磁盘遍历瞬时出数
/// 2) 未被 Spotlight 索引的卷或新建软件包，提供后台递归统计回退并按 (路径 + mtime) 缓存
public final class PackageSizeCache: @unchecked Sendable {
    public static let shared = PackageSizeCache()

    public struct Entry: Sendable {
        public let logical: Int64
        public let physical: Int64
        public let mtime: TimeInterval
    }

    private let lock = NSLock()
    private var cache: [String: Entry] = [:]

    private init() {}

    /// 极速同步查询：内存缓存命中 -> CoreServices MDItem 元数据直读（绝不阻塞主线程做磁盘遍历）
    public func fastLookup(for url: URL, modificationDate: Date? = nil) -> (logical: Int64, physical: Int64)? {
        let key = url.standardizedFileURL.path
        let mtime = modificationDate?.timeIntervalSince1970 ?? 0

        lock.lock()
        if let hit = cache[key], (hit.mtime == 0 || mtime == 0 || abs(hit.mtime - mtime) < 1.0) {
            lock.unlock()
            return (hit.logical, hit.physical)
        }
        lock.unlock()

        if let mdItem = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) {
            let logicalNum = MDItemCopyAttribute(mdItem, kMDItemFSSize) as? NSNumber
            let physicalNum = MDItemCopyAttribute(mdItem, "kMDItemPhysicalSize" as CFString) as? NSNumber
            let logical = logicalNum?.int64Value ?? 0
            let physical = physicalNum?.int64Value ?? 0
            // macOS Spotlight 对刚创建的 .app 常返回占位哨兵值 logical=1 且 physical=nil，忽略此类未索引哨兵并回退真实递归统计
            let isValidSpotlightSize = (physical > 0 && logical > 0) || (logical > 4096)
            if isValidSpotlightSize {
                let effectivePhysical = max(physical, logical)
                store(key: key, logical: logical, physical: effectivePhysical, mtime: mtime)
                return (logical, effectivePhysical)
            }
        }
        return nil
    }

    public static let knownPackageExtensions: Set<String> = [
        "app", "bundle", "framework", "kext", "plugin", "prefpane",
        "rtfd", "pages", "numbers", "key", "xcodeproj", "xcworkspace", "playground"
    ]

    /// 后台回退统计：针对未被 Spotlight 索引的外置卷、刚安装或更新的软件包，使用 POSIX lstat 统计真实体积并写入缓存
    /// - 自动跳过 SF_DATALESS 云端占位文件（零云盘触发下载）
    /// - 仅累加普通文件 (S_IFREG)，避免将 .app/Contents/Frameworks 内的符号链接重复计入
    /// - 支持 Task.isCancelled 协作取消
    public func computeFallback(for url: URL, modificationDate: Date? = nil) -> (logical: Int64, physical: Int64) {
        if let fast = fastLookup(for: url, modificationDate: modificationDate) {
            return fast
        }
        let fm = FileManager.default
        var logicalTotal: Int64 = 0
        var physicalTotal: Int64 = 0
        var scanned = 0
        if let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in true }
        ) {
            while let child = enumerator.nextObject() as? URL {
                scanned += 1
                if scanned % 256 == 0, Task.isCancelled {
                    return (0, 0)
                }
                var st = stat()
                guard lstat(child.path, &st) == 0 else { continue }
                if (st.st_flags & UInt32(SF_DATALESS)) != 0 { continue }
                guard (st.st_mode & S_IFMT) == S_IFREG else { continue }
                let sz = Int64(st.st_size)
                let alloc = Int64(st.st_blocks) * 512
                logicalTotal += sz
                physicalTotal += max(alloc, sz)
            }
        }
        if Task.isCancelled {
            return (0, 0)
        }
        let key = url.standardizedFileURL.path
        let mtime = modificationDate?.timeIntervalSince1970 ?? 0
        store(key: key, logical: logicalTotal, physical: physicalTotal, mtime: mtime)
        return (logicalTotal, physicalTotal)
    }

    private struct HardlinkKey: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    /// 高性能精准统计目录总大小（逻辑字节数 + 磁盘实际占用字节数）
    /// - 采用 POSIX `fts_open` / `fts_read` (`FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV`) 直接在内核 stat 结构上累加：
    /// 1. 不跟随符号链接（杜绝循环链接与 `.app/Contents/Frameworks` 重复统计）
    /// 2. 不跨越挂载点边界（防止把外置卷/虚拟挂载重复计入父目录）
    /// 3. 自动跳过 `SF_DATALESS` 云端占位文件（零云盘触发下载）
    /// 4. 对硬链接 (`st_nlink > 1`) 按 `(st_dev, st_ino)` 去重，避免 APFS/Git 对象库重复计算
    /// 5. 默认 `maxEntries = 0` 表示不设截断上限，彻底修复大型开发目录因 30,000 项截断导致体积严重偏小的问题
    /// 6. 支持 `Task.isCancelled` 协作取消
    public func computeDirectorySizeDetailed(for url: URL, maxEntries: Int = 0) -> (logical: Int64, physical: Int64)? {
        let path = url.standardizedFileURL.path
        guard let cPath = strdup(path) else { return nil }
        defer { free(cPath) }

        var pathList: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let fts = fts_open(&pathList, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            return nil
        }
        defer { fts_close(fts) }

        var logicalTotal: Int64 = 0
        var physicalTotal: Int64 = 0
        var scanned = 0
        var seenHardlinks = Set<HardlinkKey>()

        while let ent = fts_read(fts) {
            scanned += 1
            if (scanned & 511) == 0, Task.isCancelled {
                return nil
            }
            if maxEntries > 0 && scanned > maxEntries {
                break
            }
            guard Int32(ent.pointee.fts_info) == FTS_F, let statPtr = ent.pointee.fts_statp else {
                continue
            }
            let st = statPtr.pointee
            // 跳过云端未下载占位文件 (SF_DATALESS = 0x40000000) 防止触发自动下载
            if (st.st_flags & UInt32(SF_DATALESS)) != 0 { continue }
            if st.st_nlink > 1 {
                let key = HardlinkKey(dev: st.st_dev, ino: st.st_ino)
                if !seenHardlinks.insert(key).inserted { continue }
            }
            logicalTotal += Int64(st.st_size)
            physicalTotal += Int64(st.st_blocks) * 512
        }

        if Task.isCancelled { return nil }
        return (logicalTotal, physicalTotal)
    }

    /// 统计普通目录总大小（逻辑字节数），兼容既有调用方；默认不设截断上限
    public func computeDirectorySize(for url: URL, maxEntries: Int = 0) -> Int64? {
        computeDirectorySizeDetailed(for: url, maxEntries: maxEntries)?.logical
    }

    private func store(key: String, logical: Int64, physical: Int64, mtime: TimeInterval) {
        lock.lock()
        if cache.count > 2048 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = Entry(logical: logical, physical: physical, mtime: mtime)
        lock.unlock()
    }
}
