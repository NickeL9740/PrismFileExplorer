import Foundation
import os

public enum ColumnCategory: String, CaseIterable, Codable, Sendable {
    case general = "基础属性"
    case dates = "时间属性"
    case system = "权限与系统"
    case media = "媒体与 EXIF"
    case developer = "开发与校验"
    case addon = "插件扩展"

    public var localizedName: String {
        switch self {
        case .general: return L("基础属性", "General")
        case .dates: return L("时间属性", "Dates")
        case .system: return L("权限与系统", "System & Permissions")
        case .media: return L("媒体与 EXIF", "Media & EXIF")
        case .developer: return L("开发与校验", "Developer & Hash")
        case .addon: return L("插件扩展", "Addons")
        }
    }
}

public struct ColumnDefinition: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let title: String
    public let category: ColumnCategory
    public let defaultWidth: CGFloat
    public let defaultVisible: Bool
    public let rightAligned: Bool
    public let keywords: [String]

    public init(
        id: String,
        title: String,
        category: ColumnCategory,
        defaultWidth: CGFloat,
        defaultVisible: Bool = false,
        rightAligned: Bool = false,
        keywords: [String] = []
    ) {
        self.id = id
        self.title = title
        self.category = category
        self.defaultWidth = defaultWidth
        self.defaultVisible = defaultVisible
        self.rightAligned = rightAligned
        self.keywords = keywords
    }

    public static var allColumns: [ColumnDefinition] {
        [
            // 基础属性
            ColumnDefinition(id: "name", title: L("名称", "Name"), category: .general, defaultWidth: 280, defaultVisible: true, keywords: ["name", "filename", "标题", "名称"]),
            ColumnDefinition(id: "size", title: L("大小", "Size"), category: .general, defaultWidth: 96, defaultVisible: true, rightAligned: true, keywords: ["size", "bytes", "体积", "大小"]),
            ColumnDefinition(id: "allocatedSize", title: L("占用空间", "Size on Disk"), category: .general, defaultWidth: 96, defaultVisible: false, rightAligned: true, keywords: ["disk", "allocated", "磁盘", "占用空间"]),
            ColumnDefinition(id: "kind", title: L("种类", "Kind"), category: .general, defaultWidth: 130, defaultVisible: true, keywords: ["kind", "type", "类型", "种类"]),
            ColumnDefinition(id: "extension", title: L("扩展名", "Extension"), category: .general, defaultWidth: 74, defaultVisible: false, keywords: ["ext", "suffix", "后缀", "扩展名"]),
            ColumnDefinition(id: "tags", title: L("颜色标签", "Tags"), category: .general, defaultWidth: 118, defaultVisible: true, keywords: ["tags", "颜色", "color", "标签"]),
            ColumnDefinition(id: "rating", title: L("星级评分", "Rating"), category: .general, defaultWidth: 96, defaultVisible: false, keywords: ["rating", "star", "评分", "星级"]),
            ColumnDefinition(id: "comment", title: L("备注 (Comment)", "Comments"), category: .general, defaultWidth: 170, defaultVisible: false, keywords: ["comment", "备注", "说明"]),
            ColumnDefinition(id: "path", title: L("完整路径", "Full Path"), category: .general, defaultWidth: 260, defaultVisible: false, keywords: ["path", "fullpath", "路径"]),

            // 时间属性
            ColumnDefinition(id: "dateModified", title: L("修改日期", "Date Modified"), category: .dates, defaultWidth: 150, defaultVisible: true, keywords: ["modified", "mtime", "修改"]),
            ColumnDefinition(id: "dateCreated", title: L("创建日期", "Date Created"), category: .dates, defaultWidth: 150, defaultVisible: false, keywords: ["created", "birthtime", "创建"]),
            ColumnDefinition(id: "dateAccessed", title: L("上次打开", "Date Last Opened"), category: .dates, defaultWidth: 150, defaultVisible: false, keywords: ["accessed", "atime", "访问"]),
            ColumnDefinition(id: "dateAdded", title: L("添加日期", "Date Added"), category: .dates, defaultWidth: 150, defaultVisible: false, keywords: ["added", "添加"]),

            // 权限与系统
            ColumnDefinition(id: "permissions", title: L("权限 (rwx)", "Permissions"), category: .system, defaultWidth: 100, defaultVisible: false, keywords: ["chmod", "posix", "permissions", "权限"]),
            ColumnDefinition(id: "permissionsOctal", title: L("权限 (八进制)", "Octal Mode"), category: .system, defaultWidth: 78, defaultVisible: false, rightAligned: true, keywords: ["octal", "755", "644"]),
            ColumnDefinition(id: "owner", title: L("所有者", "Owner"), category: .system, defaultWidth: 96, defaultVisible: false, keywords: ["owner", "user", "用户"]),
            ColumnDefinition(id: "group", title: L("用户组", "Group"), category: .system, defaultWidth: 90, defaultVisible: false, keywords: ["group", "组"]),
            ColumnDefinition(id: "uti", title: L("UTI 标识", "UTI"), category: .system, defaultWidth: 170, defaultVisible: false, keywords: ["uti", "mime", "type"]),

            // 媒体与 EXIF
            ColumnDefinition(id: "dimensions", title: L("分辨率", "Dimensions"), category: .media, defaultWidth: 105, defaultVisible: false, rightAligned: true, keywords: ["resolution", "width", "height", "尺寸", "像素"]),
            ColumnDefinition(id: "duration", title: L("时长", "Duration"), category: .media, defaultWidth: 80, defaultVisible: false, rightAligned: true, keywords: ["duration", "length", "视频", "音频"]),
            ColumnDefinition(id: "videoCodec", title: L("视频编码", "Video Codec"), category: .media, defaultWidth: 96, defaultVisible: false, keywords: ["codec", "h264", "hevc", "av1", "ffmpeg"]),
            ColumnDefinition(id: "audioCodec", title: L("音频编码", "Audio Codec"), category: .media, defaultWidth: 96, defaultVisible: false, keywords: ["audio", "aac", "flac", "opus"]),
            ColumnDefinition(id: "frameRate", title: L("帧率 (FPS)", "Frame Rate"), category: .media, defaultWidth: 82, defaultVisible: false, rightAligned: true, keywords: ["fps", "framerate", "帧率"]),
            ColumnDefinition(id: "bitRate", title: L("码率 (kbps)", "Bit Rate"), category: .media, defaultWidth: 94, defaultVisible: false, rightAligned: true, keywords: ["bitrate", "kbps", "码率"]),
            ColumnDefinition(id: "cameraModel", title: L("相机型号", "Camera Model"), category: .media, defaultWidth: 140, defaultVisible: false, keywords: ["exif", "camera", "设备"]),
            ColumnDefinition(id: "colorProfile", title: L("色彩空间", "Color Profile"), category: .media, defaultWidth: 115, defaultVisible: false, keywords: ["color", "srgb", "p3", "hdr"]),
            ColumnDefinition(id: "pageCount", title: L("页数", "Pages"), category: .media, defaultWidth: 68, defaultVisible: false, rightAligned: true, keywords: ["pdf", "pages", "页数"]),

            // 开发与校验
            ColumnDefinition(id: "gitStatus", title: L("Git 状态", "Git Status"), category: .developer, defaultWidth: 128, defaultVisible: true, keywords: ["git", "vcs", "status", "仓库", "分支"]),
            ColumnDefinition(id: "sha256", title: "SHA-256", category: .developer, defaultWidth: 160, defaultVisible: false, keywords: ["hash", "sha256", "checksum", "哈希"])
        ]
    }

    public static let addonColumnPrefix = "addon:"

    public static func isAddonColumnID(_ id: String) -> Bool {
        id.hasPrefix(addonColumnPrefix)
    }

    /// 包含所有内置列 + 已启用的 `.column` Addon 动态注册列
    public static var allAvailableColumns: [ColumnDefinition] {
        allColumns + PluginManager.shared.dynamicColumnDefinitions()
    }

    public static func search(_ query: String) -> [ColumnDefinition] {
        let pool = allAvailableColumns
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return pool }
        return pool.filter { col in
            col.title.lowercased().contains(trimmed)
                || col.id.lowercased().contains(trimmed)
                || col.category.localizedName.lowercased().contains(trimmed)
                || col.category.rawValue.lowercased().contains(trimmed)
                || col.keywords.contains(where: { $0.lowercased().contains(trimmed) })
        }
    }

    public static func displayValue(for columnID: String, item: FileItem, dateFormatter: DateFormatter) -> String {
        switch columnID {
        case "name": return item.name
        case "size": return item.formattedSize
        case "allocatedSize": return item.allocatedSize > 0 ? ByteCountFormatter.string(fromByteCount: item.allocatedSize, countStyle: .file) : "--"
        case "kind": return item.kindDescription
        case "extension": return item.fileExtension.isEmpty ? "--" : item.fileExtension.uppercased()
        case "tags":
            return FileMetadataTagService.deduplicatedTagNames(item.finderTags)
                .map { FileMetadataTagService.localizedTagDisplayName(for: $0) }
                .joined(separator: ", ")
        case "rating": return FileRatingStore.starsString(for: item.starRating)
        case "comment": return item.finderComment
        case "path": return item.url.path
        case "dateModified": return item.modificationDate.map { dateFormatter.string(from: $0) } ?? "--"
        case "dateCreated": return item.creationDate.map { dateFormatter.string(from: $0) } ?? "--"
        case "dateAccessed": return item.lastAccessDate.map { dateFormatter.string(from: $0) } ?? "--"
        case "dateAdded": return item.addedDate.map { dateFormatter.string(from: $0) } ?? "--"
        case "permissions": return item.permissionsSymbolic
        case "permissionsOctal": return item.permissionsOctal
        case "owner": return item.ownerName
        case "group": return item.groupName
        case "uti": return item.utiIdentifier
        case "dimensions": return item.mediaMetadata?.dimensionsText ?? ""
        case "duration": return item.mediaMetadata?.durationText ?? ""
        case "videoCodec": return item.mediaMetadata?.videoCodec ?? ""
        case "audioCodec": return item.mediaMetadata?.audioCodec ?? ""
        case "frameRate": return item.mediaMetadata?.frameRate ?? ""
        case "bitRate": return item.mediaMetadata?.bitRateKbps.map { "\($0) kbps" } ?? ""
        case "cameraModel": return item.mediaMetadata?.cameraModel ?? ""
        case "colorProfile": return item.mediaMetadata?.colorProfile ?? ""
        case "pageCount": return item.mediaMetadata?.pageCount.map { "\($0)" } ?? ""
        case "gitStatus": return item.gitSummary ?? item.gitStatus.displayLabel
        case "sha256": return item.sha256Hash.map { String($0.prefix(16)) + "…" } ?? ""
        default: return item.mediaMetadata?.extraFields[columnID] ?? ""
        }
    }

    public static func compare(_ lhs: FileItem, _ rhs: FileItem, by columnID: String, ascending: Bool, foldersFirst: Bool) -> Bool {
        if foldersFirst && lhs.isDirectory != rhs.isDirectory {
            return lhs.isDirectory && !rhs.isDirectory
        }
        let result: ComparisonResult
        switch columnID {
        case "size":
            result = lhs.size == rhs.size ? .orderedSame : (lhs.size < rhs.size ? .orderedAscending : .orderedDescending)
        case "allocatedSize":
            result = lhs.allocatedSize == rhs.allocatedSize ? .orderedSame : (lhs.allocatedSize < rhs.allocatedSize ? .orderedAscending : .orderedDescending)
        case "dateModified":
            result = compareDates(lhs.modificationDate, rhs.modificationDate)
        case "dateCreated":
            result = compareDates(lhs.creationDate, rhs.creationDate)
        case "dateAccessed":
            result = compareDates(lhs.lastAccessDate, rhs.lastAccessDate)
        case "dateAdded":
            result = compareDates(lhs.addedDate, rhs.addedDate)
        case "kind":
            result = lhs.kindDescription.localizedStandardCompare(rhs.kindDescription)
        case "extension":
            result = lhs.fileExtension.localizedStandardCompare(rhs.fileExtension)
        case "rating":
            result = lhs.starRating == rhs.starRating ? .orderedSame : (lhs.starRating < rhs.starRating ? .orderedAscending : .orderedDescending)
        case "comment":
            result = lhs.finderComment.localizedStandardCompare(rhs.finderComment)
        case "gitStatus":
            let lg = lhs.gitSummary ?? lhs.gitStatus.rawValue
            let rg = rhs.gitSummary ?? rhs.gitStatus.rawValue
            result = lg.localizedStandardCompare(rg)
        case "duration":
            let l = lhs.mediaMetadata?.durationSeconds ?? -1
            let r = rhs.mediaMetadata?.durationSeconds ?? -1
            result = l == r ? .orderedSame : (l < r ? .orderedAscending : .orderedDescending)
        case "dimensions":
            let l = (lhs.mediaMetadata?.width ?? 0) * (lhs.mediaMetadata?.height ?? 0)
            let r = (rhs.mediaMetadata?.width ?? 0) * (rhs.mediaMetadata?.height ?? 0)
            result = l == r ? .orderedSame : (l < r ? .orderedAscending : .orderedDescending)
        case "tags":
            let l = FileMetadataTagService.deduplicatedTagNames(lhs.finderTags)
                .map { FileMetadataTagService.localizedTagDisplayName(for: $0) }
                .joined(separator: ",")
            let r = FileMetadataTagService.deduplicatedTagNames(rhs.finderTags)
                .map { FileMetadataTagService.localizedTagDisplayName(for: $0) }
                .joined(separator: ",")
            result = l.localizedStandardCompare(r)
        case "path":
            result = lhs.url.path.localizedStandardCompare(rhs.url.path)
        case "permissions", "permissionsOctal":
            result = lhs.posixPermissions == rhs.posixPermissions ? .orderedSame : (lhs.posixPermissions < rhs.posixPermissions ? .orderedAscending : .orderedDescending)
        case "owner":
            result = lhs.ownerName.localizedStandardCompare(rhs.ownerName)
        case "group":
            result = lhs.groupName.localizedStandardCompare(rhs.groupName)
        case "uti":
            result = lhs.utiIdentifier.localizedStandardCompare(rhs.utiIdentifier)
        case "videoCodec":
            result = (lhs.mediaMetadata?.videoCodec ?? "").localizedStandardCompare(rhs.mediaMetadata?.videoCodec ?? "")
        case "audioCodec":
            result = (lhs.mediaMetadata?.audioCodec ?? "").localizedStandardCompare(rhs.mediaMetadata?.audioCodec ?? "")
        case "frameRate":
            let l = Double((lhs.mediaMetadata?.frameRate ?? "").components(separatedBy: " ").first ?? "") ?? -1
            let r = Double((rhs.mediaMetadata?.frameRate ?? "").components(separatedBy: " ").first ?? "") ?? -1
            result = l == r ? .orderedSame : (l < r ? .orderedAscending : .orderedDescending)
        case "bitRate":
            let l = lhs.mediaMetadata?.bitRateKbps ?? 0
            let r = rhs.mediaMetadata?.bitRateKbps ?? 0
            result = l == r ? .orderedSame : (l < r ? .orderedAscending : .orderedDescending)
        case "cameraModel":
            result = (lhs.mediaMetadata?.cameraModel ?? "").localizedStandardCompare(rhs.mediaMetadata?.cameraModel ?? "")
        case "colorProfile":
            result = (lhs.mediaMetadata?.colorProfile ?? "").localizedStandardCompare(rhs.mediaMetadata?.colorProfile ?? "")
        case "pageCount":
            let l = lhs.mediaMetadata?.pageCount ?? 0
            let r = rhs.mediaMetadata?.pageCount ?? 0
            result = l == r ? .orderedSame : (l < r ? .orderedAscending : .orderedDescending)
        case "sha256":
            result = (lhs.sha256Hash ?? "").localizedStandardCompare(rhs.sha256Hash ?? "")
        default:
            if Self.isAddonColumnID(columnID) {
                let l = lhs.mediaMetadata?.extraFields[columnID] ?? ""
                let r = rhs.mediaMetadata?.extraFields[columnID] ?? ""
                result = l.localizedStandardCompare(r)
            } else {
                result = lhs.name.localizedStandardCompare(rhs.name)
            }
        }
        if result == .orderedSame {
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return ascending ? (result == .orderedAscending) : (result == .orderedDescending)
    }

    private static func compareDates(_ a: Date?, _ b: Date?) -> ComparisonResult {
        switch (a, b) {
        case let (d1?, d2?): return d1.compare(d2)
        case (nil, nil): return .orderedSame
        case (nil, _?): return .orderedAscending
        case (_?, nil): return .orderedDescending
        }
    }

    /// 媒体属性列 ID 集合（用于判断是否需要后台探测 MediaMetadata）
    public static let mediaColumnIDs: Set<String> = [
        "dimensions", "duration", "videoCodec", "audioCodec",
        "frameRate", "bitRate", "cameraModel", "colorProfile", "pageCount"
    ]

    /// 已经在一级分组菜单中直接提供的核心属性列 ID
    public static let primaryGroupedColumnIDs: Set<String> = [
        "kind", "dateModified", "dateCreated", "size", "tags", "rating"
    ]

    /// 供二级菜单「按其他属性分组」展示的全部扩展属性列（按分类排序，媒体属性优先）
    public static var extraGroupableColumns: [ColumnDefinition] {
        let excluded = primaryGroupedColumnIDs.union(["path"])
        let categoryOrder: [ColumnCategory] = [.media, .general, .dates, .system, .developer]
        return categoryOrder.flatMap { cat in
            allColumns.filter { $0.category == cat && !excluded.contains($0.id) }
        }
    }

    /// 根据任意属性列 ID 计算分组桶（用于二级菜单「按其他属性分组」，支持智能分段与精确值聚合）
    private static let groupDateFormatterLock = OSAllocatedUnfairLock()
    private static let sharedGroupDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    public static func customColumnGroupInfo(
        for item: FileItem,
        columnID: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (order: Int, title: String) {
        switch columnID {
        case "duration":
            guard let sec = item.mediaMetadata?.durationSeconds, sec > 0 else {
                return (99, L("无时长信息", "No Duration"))
            }
            if sec >= 3600 { return (1, L("超长（≥ 1 小时）", "Very Long (≥ 1h)")) }
            if sec >= 1800 { return (2, L("长片（30 分钟 – 1 小时）", "Long (30m – 1h)")) }
            if sec >= 600 { return (3, L("中长（10 – 30 分钟）", "Medium-Long (10 – 30m)")) }
            if sec >= 300 { return (4, L("中等（5 – 10 分钟）", "Medium (5 – 10m)")) }
            if sec >= 60 { return (5, L("短片（1 – 5 分钟）", "Short (1 – 5m)")) }
            return (6, L("极短（< 1 分钟）", "Very Short (< 1m)"))

        case "dimensions":
            guard let w = item.mediaMetadata?.width, let h = item.mediaMetadata?.height, w > 0, h > 0 else {
                return (99, L("无分辨率信息", "No Dimensions"))
            }
            let maxSide = max(w, h)
            let minSide = min(w, h)
            if maxSide >= 3840 || minSide >= 2160 { return (1, L("4K / UHD（≥ 2160p）", "4K / UHD (≥ 2160p)")) }
            if minSide >= 1440 { return (2, L("2K / QHD（1440p）", "2K / QHD (1440p)")) }
            if minSide >= 1080 { return (3, L("全高清（1080p）", "Full HD (1080p)")) }
            if minSide >= 720 { return (4, L("高清（720p）", "HD (720p)")) }
            return (5, L("标清（< 720p）", "SD (< 720p)"))

        case "bitRate":
            guard let kbps = item.mediaMetadata?.bitRateKbps, kbps > 0 else {
                return (99, L("无码率信息", "No Bit Rate"))
            }
            if kbps >= 20_000 { return (1, L("超高码率（≥ 20 Mbps）", "Ultra High (≥ 20 Mbps)")) }
            if kbps >= 8_000 { return (2, L("高码率（8 – 20 Mbps）", "High (8 – 20 Mbps)")) }
            if kbps >= 2_000 { return (3, L("中码率（2 – 8 Mbps）", "Medium (2 – 8 Mbps)")) }
            if kbps >= 500 { return (4, L("标准码率（500 – 2000 kbps）", "Standard (500 – 2000 kbps)")) }
            return (5, L("低码率（< 500 kbps）", "Low (< 500 kbps)"))

        case "pageCount":
            guard let pages = item.mediaMetadata?.pageCount, pages > 0 else {
                return (99, L("无页数信息", "No Page Count"))
            }
            if pages >= 100 { return (1, L("100 页以上", "100+ Pages")) }
            if pages >= 20 { return (2, L("20 – 99 页", "20 – 99 Pages")) }
            if pages >= 5 { return (3, L("5 – 19 页", "5 – 19 Pages")) }
            return (4, L("1 – 4 页", "1 – 4 Pages"))

        case "videoCodec":
            let raw = (item.mediaMetadata?.videoCodec ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("无视频编码", "No Video Codec")) : (10, raw)

        case "audioCodec":
            let raw = (item.mediaMetadata?.audioCodec ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("无音频编码", "No Audio Codec")) : (10, raw)

        case "frameRate":
            let raw = (item.mediaMetadata?.frameRate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("无帧率信息", "No Frame Rate")) : (10, raw)

        case "cameraModel":
            let raw = (item.mediaMetadata?.cameraModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("无相机型号", "No Camera Model")) : (10, raw)

        case "colorProfile":
            let raw = (item.mediaMetadata?.colorProfile ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("无色彩空间", "No Color Profile")) : (10, raw)

        case "extension":
            if item.isDirectory && !item.isPackage { return (0, L("文件夹", "Folders")) }
            let ext = item.fileExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            return ext.isEmpty ? (999, L("无扩展名", "No Extension")) : (10, ".\(ext.uppercased())")

        case "allocatedSize":
            if item.isDirectory && !item.isPackage { return (0, L("文件夹", "Folders")) }
            let s = item.allocatedSize
            if s >= 1_073_741_824 { return (1, "≥ 1 GB") }
            if s >= 104_857_600 { return (2, "100 MB – 1 GB") }
            if s >= 10_485_760 { return (3, "10 MB – 100 MB") }
            if s >= 1_048_576 { return (4, "1 MB – 10 MB") }
            if s >= 102_400 { return (5, "100 KB – 1 MB") }
            if s > 0 { return (6, "< 100 KB") }
            return (7, "0 B")

        case "dateAccessed":
            return dateBucketGroupInfo(for: item.lastAccessDate, now: now, calendar: calendar)

        case "dateAdded":
            return dateBucketGroupInfo(for: item.addedDate, now: now, calendar: calendar)

        case "name":
            let firstChar = item.name.trimmingCharacters(in: .whitespacesAndNewlines).first
            guard let ch = firstChar else { return (999, L("其他", "Other")) }
            let upper = String(ch).uppercased()
            if let scalar = upper.unicodeScalars.first {
                if CharacterSet.uppercaseLetters.contains(scalar) && scalar.isASCII {
                    return (Int(scalar.value), upper)
                }
                if CharacterSet.decimalDigits.contains(scalar) {
                    return (200, "0–9")
                }
            }
            return (300, L("中文与符号", "CJK & Symbols"))

        case "comment":
            let raw = item.finderComment.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("无备注", "No Comments")) : (10, String(raw.prefix(24)))

        case "permissions":
            let raw = item.permissionsSymbolic
            return raw.isEmpty ? (999, L("未知权限", "Unknown")) : (10, raw)

        case "permissionsOctal":
            let raw = item.permissionsOctal
            return raw.isEmpty ? (999, L("未知权限", "Unknown")) : (10, raw)

        case "owner":
            let raw = item.ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("未知所有者", "Unknown Owner")) : (10, raw)

        case "group":
            let raw = item.groupName.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("未知用户组", "Unknown Group")) : (10, raw)

        case "uti":
            let raw = item.utiIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("未知 UTI", "Unknown UTI")) : (10, raw)

        case "gitStatus":
            let raw = (item.gitSummary ?? item.gitStatus.displayLabel).trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? (999, L("无 Git 状态", "No Git Status")) : (10, raw)

        case "sha256":
            if let hash = item.sha256Hash, !hash.isEmpty {
                return (10, String(hash.prefix(12)) + "…")
            }
            return (999, L("未计算哈希", "Not Hashed"))

        default:
            let colTitle = allAvailableColumns.first(where: { $0.id == columnID })?.title ?? columnID
            let val: String = Self.groupDateFormatterLock.withLock {
                displayValue(for: columnID, item: item, dateFormatter: Self.sharedGroupDateFormatter)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return (val.isEmpty || val == "--") ? (999, L("无\(colTitle)", "No \(colTitle)")) : (10, val)
        }
    }

    private static func dateBucketGroupInfo(for date: Date?, now: Date, calendar: Calendar) -> (order: Int, title: String) {
        guard let d = date else { return (9999, L("未知日期", "Unknown Date")) }
        if calendar.isDateInToday(d) { return (0, L("今天", "Today")) }
        if calendar.isDateInYesterday(d) { return (1, L("昨天", "Yesterday")) }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: d), to: calendar.startOfDay(for: now)).day ?? 999
        if days >= 0 && days <= 7 { return (2, L("过去 7 天", "Past 7 Days")) }
        if days > 7 && days <= 30 { return (3, L("过去 30 天", "Past 30 Days")) }
        let curYear = calendar.component(.year, from: now)
        let itemYear = calendar.component(.year, from: d)
        if itemYear == curYear {
            let month = calendar.component(.month, from: d)
            return (20 - month, L("\(curYear) 年 \(month) 月", "\(curYear)-\(String(format: "%02d", month))"))
        }
        return (max(21, 3000 - itemYear), L("\(itemYear) 年", "\(itemYear)"))
    }
}
