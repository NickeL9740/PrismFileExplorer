import Foundation
import CryptoKit

/// 壁纸存储模式：实时引用原图（省空间） vs 缓存至软件容器（防原图删除或外置硬盘拔出后失效）
public enum WallpaperStorageMode: String, Codable, CaseIterable, Sendable {
    case liveReference = "liveReference"
    case managedContainer = "managedContainer"

    public var displayName: String {
        switch self {
        case .liveReference: return L("实时引用原路径（省空间）", "Live Reference (Saves Space)")
        case .managedContainer: return L("缓存至软件容器（防原图丢失）", "Cache in App Container (Safe Copy)")
        }
    }
}

/// 单目录壁纸规则模式
public enum DirectoryWallpaperMode: String, Codable, CaseIterable, Sendable {
    case autoFirstPhoto = "autoFirstPhoto"
    case autoRandomPhoto = "autoRandomPhoto"
    case fixedImage = "fixedImage"
    case slideshow = "slideshow"
    case disabled = "disabled"

    public var displayName: String {
        switch self {
        case .autoFirstPhoto: return L("自动取首张图片", "Auto First Image")
        case .autoRandomPhoto: return L("自动取随机图片", "Auto Random Image")
        case .fixedImage: return L("指定固定图片", "Fixed Image")
        case .slideshow: return L("幻灯片轮播", "Slideshow")
        case .disabled: return L("禁用壁纸", "Disabled")
        }
    }
}

/// 分目录独立壁纸规则（支持向下兼容继承给所有未单独配置的子目录）
public struct DirectoryWallpaperRule: Codable, Equatable, Sendable {
    public var directoryPath: String
    public var mode: DirectoryWallpaperMode
    /// .fixedImage 时为图片路径；.slideshow 时为可选的自定义图库目录路径（nil 表示轮播当前目录自身）
    public var imagePath: String?
    /// 当开启「缓存至软件容器」时，在 ~/Library/Application Support/Prism/WallpaperCache/ 中的去重文件名
    public var cachedContainerFilename: String?
    /// 向下兼容开关：为 true 时，该目录下所有未单独设置规则的子目录自动继承此规则；下级子目录若另行设置则从该子目录起接管并继续向下传递
    public var inheritToSubdirectories: Bool
    public var slideshowIntervalSeconds: Double
    public var slideshowShuffle: Bool
    public var slideshowIncludeSubfolders: Bool
    public var customOpacity: Double?
    public var updatedAt: Date

    public init(
        directoryPath: String,
        mode: DirectoryWallpaperMode,
        imagePath: String? = nil,
        cachedContainerFilename: String? = nil,
        inheritToSubdirectories: Bool = true,
        slideshowIntervalSeconds: Double = 15.0,
        slideshowShuffle: Bool = true,
        slideshowIncludeSubfolders: Bool = false,
        customOpacity: Double? = nil,
        updatedAt: Date = Date()
    ) {
        self.directoryPath = (directoryPath as NSString).standardizingPath
        self.mode = mode
        self.imagePath = imagePath
        self.cachedContainerFilename = cachedContainerFilename
        self.inheritToSubdirectories = inheritToSubdirectories
        self.slideshowIntervalSeconds = slideshowIntervalSeconds.isFinite ? min(86400.0, max(2.0, slideshowIntervalSeconds)) : 10.0
        self.slideshowShuffle = slideshowShuffle
        self.slideshowIncludeSubfolders = slideshowIncludeSubfolders
        self.customOpacity = customOpacity.flatMap { $0.isFinite ? min(1.0, max(0.0, $0)) : nil }
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawPath = try c.decode(String.self, forKey: .directoryPath)
        let mode = try c.decode(DirectoryWallpaperMode.self, forKey: .mode)
        let imagePath = try c.decodeIfPresent(String.self, forKey: .imagePath)
        let rawCached = try c.decodeIfPresent(String.self, forKey: .cachedContainerFilename)
        let safeCached = rawCached.flatMap { name in
            (name.contains("/") || name.contains("\\") || name.contains("\0") || name == "." || name == "..") ? nil : name
        }
        let inherit = try c.decodeIfPresent(Bool.self, forKey: .inheritToSubdirectories) ?? true
        let rawInterval = try c.decodeIfPresent(Double.self, forKey: .slideshowIntervalSeconds) ?? 15.0
        let shuffle = try c.decodeIfPresent(Bool.self, forKey: .slideshowShuffle) ?? true
        let includeSub = try c.decodeIfPresent(Bool.self, forKey: .slideshowIncludeSubfolders) ?? false
        let rawOpacity = try c.decodeIfPresent(Double.self, forKey: .customOpacity)
        let updated = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.init(
            directoryPath: rawPath,
            mode: mode,
            imagePath: imagePath,
            cachedContainerFilename: safeCached,
            inheritToSubdirectories: inherit,
            slideshowIntervalSeconds: rawInterval,
            slideshowShuffle: shuffle,
            slideshowIncludeSubfolders: includeSub,
            customOpacity: rawOpacity,
            updatedAt: updated
        )
    }

    public var sourceSummary: String {
        switch mode {
        case .fixedImage:
            if let p = imagePath, !p.isEmpty {
                let name = URL(fileURLWithPath: p).lastPathComponent
                return cachedContainerFilename != nil ? L("\(name)（已容器缓存）", "\(name) (Cached)") : name
            }
            return L("未指定图片", "No Image Selected")
        case .slideshow:
            let sec = Int(slideshowIntervalSeconds.isFinite ? min(86400.0, max(2.0, slideshowIntervalSeconds)) : 10.0)
            let folderLabel = imagePath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).lastPathComponent } ?? L("当前目录", "Current Folder")
            let orderStr = slideshowShuffle ? L("随机", "Shuffle") : L("顺序", "Sequential")
            return L("\(folderLabel) · 每 \(sec) 秒 · \(orderStr)", "\(folderLabel) · Every \(sec)s · \(orderStr)")
        case .autoFirstPhoto:
            return L("目录内首张图片", "First Image in Folder")
        case .autoRandomPhoto:
            return L("目录内随机图片", "Random Image in Folder")
        case .disabled:
            return L("纯色 / 毛玻璃", "Solid / Frosted Glass")
        }
    }
}

/// 最终解析后交给主窗口壁纸视图执行的壁纸指令
public enum ResolvedWallpaperDirective: Equatable, Sendable {
    case none
    case staticImage(url: URL, sourceDescription: String, customOpacity: Double?)
    case slideshow(
        folderURL: URL,
        intervalSeconds: Double,
        shuffle: Bool,
        includeSubfolders: Bool,
        sourceDescription: String,
        customOpacity: Double?
    )
}

/// 分目录动态壁纸、向下继承解析、容器缓存与幻灯片引擎
public final class DirectoryWallpaperService: @unchecked Sendable {
    public static let shared = DirectoryWallpaperService()

    public static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "bmp", "tiff", "tif", "avif", "jxl"
    ]

    public static var cacheDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("Prism/WallpaperCache", isDirectory: true)
    }

    private init() {}

    /// 将图片按内容 SHA-256 去重拷贝至 Prism 容器缓存目录，返回缓存文件名
    @discardableResult
    public func cacheImageToContainer(from sourceURL: URL, in customCacheDir: URL? = nil) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path),
              !CloudGuard.isDatalessOrSymlinkTargetDataless(sourceURL) else { return nil }
        let cacheDir = customCacheDir ?? Self.cacheDirectoryURL
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        guard let data = try? Data(contentsOf: sourceURL, options: .mappedIfSafe), !data.isEmpty else {
            return nil
        }
        let digest = SHA256.hash(data: data)
        let hashPrefix = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        let ext = sourceURL.pathExtension.lowercased().isEmpty ? "jpg" : sourceURL.pathExtension.lowercased()
        let filename = "\(hashPrefix).\(ext)"
        let dstURL = cacheDir.appendingPathComponent(filename)
        if !fm.fileExists(atPath: dstURL.path) {
            do {
                try fm.copyItem(at: sourceURL, to: dstURL)
            } catch {
                return nil
            }
        }
        return filename
    }

    public func cachedImageURL(filename: String, in customCacheDir: URL? = nil) -> URL {
        let rawLeaf = URL(fileURLWithPath: filename).lastPathComponent
        let safeLeaf = (rawLeaf.isEmpty || rawLeaf == "." || rawLeaf == ".." || rawLeaf.contains("/") || rawLeaf.contains("\0"))
            ? "_invalid_wallpaper"
            : rawLeaf
        return (customCacheDir ?? Self.cacheDirectoryURL).appendingPathComponent(safeLeaf)
    }

    /// 统计容器壁纸缓存目录占用的磁盘空间与文件数量
    public func cacheDiskUsage(in customCacheDir: URL? = nil) -> (bytes: Int64, fileCount: Int) {
        let fm = FileManager.default
        let dir = customCacheDir ?? Self.cacheDirectoryURL
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return (0, 0)
        }
        var total: Int64 = 0
        var count = 0
        for url in entries {
            if let sz = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(sz)
                count += 1
            }
        }
        return (total, count)
    }

    /// 一键清空全部容器壁纸缓存
    @discardableResult
    public func clearAllCachedWallpapers(in customCacheDir: URL? = nil) -> Int {
        let fm = FileManager.default
        let dir = customCacheDir ?? Self.cacheDirectoryURL
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: []) else {
            return 0
        }
        var removed = 0
        for url in entries {
            if (try? fm.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// 清理未被任何规则引用的孤立容器壁纸缓存
    @discardableResult
    public func pruneOrphanedCachedWallpapers(referencedFilenames: Set<String>, in customCacheDir: URL? = nil) -> Int {
        let fm = FileManager.default
        let dir = customCacheDir ?? Self.cacheDirectoryURL
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: []) else {
            return 0
        }
        var removed = 0
        for url in entries where !referencedFilenames.contains(url.lastPathComponent) {
            if (try? fm.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// 扫描目录中第一张可用的本地图片（自然排序，自动跳过隐藏文件与 iCloud 云端未下载占位文件）
    public func findFirstImage(in directoryURL: URL) -> URL? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let imageURLs = entries.filter { url in
            let ext = url.pathExtension.lowercased()
            guard Self.supportedImageExtensions.contains(ext) else { return false }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
            return !CloudGuard.isDatalessOrSymlinkTargetDataless(url)
        }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        return imageURLs.first
    }

    /// 扫描目录中随机一张可用的本地图片
    public func findRandomImage(in directoryURL: URL) -> URL? {
        let images = collectSlideshowImages(in: directoryURL, includeSubfolders: false, maxCount: 240)
        return images.randomElement()
    }

    /// 收集用于幻灯片轮播的本地图片列表（上限防 OOM，跳过云端占位文件）
    public func collectSlideshowImages(in directoryURL: URL, includeSubfolders: Bool, maxCount: Int = 300) -> [URL] {
        let fm = FileManager.default
        var results: [URL] = []

        if !includeSubfolders {
            guard let entries = try? fm.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            for url in entries {
                let ext = url.pathExtension.lowercased()
                guard Self.supportedImageExtensions.contains(ext) else { continue }
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { continue }
                results.append(url)
                if results.count >= maxCount { break }
            }
        } else {
            guard let enumerator = fm.enumerator(
                at: directoryURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isPackageKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { return [] }
            while let url = enumerator.nextObject() as? URL {
                let depth = url.pathComponents.count - directoryURL.pathComponents.count
                if depth > 4 {
                    enumerator.skipDescendants()
                    continue
                }
                let ext = url.pathExtension.lowercased()
                guard Self.supportedImageExtensions.contains(ext) else { continue }
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { continue }
                results.append(url)
                if results.count >= maxCount { break }
            }
        }

        results.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        return results
    }

    /// 查找作用于目标目录的有效规则（精确匹配优先；否则沿父目录向上查找最近开启向下继承的母目录规则）
    public func effectiveRule(for directoryURL: URL, rules: [DirectoryWallpaperRule]) -> (rule: DirectoryWallpaperRule, isInherited: Bool)? {
        guard !rules.isEmpty else { return nil }
        var map: [String: DirectoryWallpaperRule] = [:]
        map.reserveCapacity(rules.count)
        for r in rules {
            map[(r.directoryPath as NSString).standardizingPath] = r
        }

        let targetStd = directoryURL.standardizedFileURL.path
        if let exact = map[targetStd] {
            return (exact, false)
        }

        var cursor = directoryURL.standardizedFileURL
        while true {
            let parent = cursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == cursor.path { break }
            if let ancestorRule = map[parent.path], ancestorRule.inheritToSubdirectories {
                return (ancestorRule, true)
            }
            cursor = parent
            if cursor.path == "/" { break }
        }
        return nil
    }

    /// 完整解析目标目录当前应当显示的壁纸指令（严格遵守：本目录规则 > 最近母目录继承 > 默认自动首张图 > 全局幻灯片 > 全局静态壁纸）
    public func resolveDirective(
        for directoryURL: URL,
        config: ThemeConfig,
        customCacheDir: URL? = nil
    ) -> ResolvedWallpaperDirective {
        guard config.wallpaperEnabled else { return .none }
        if config.enablePerDirectoryWallpapers {
            if let matched = effectiveRule(for: directoryURL, rules: config.directoryWallpaperRules) {
                let rule = matched.rule
                let parentName = URL(fileURLWithPath: rule.directoryPath).lastPathComponent
                let inheritTag = matched.isInherited ? L("（继承自母目录 \(parentName)）", " (Inherited from \(parentName))") : ""
                let ruleDirURL = URL(fileURLWithPath: rule.directoryPath, isDirectory: true)
                let resolved = resolveSingleRule(
                    rule,
                    activeDirectoryURL: directoryURL,
                    ruleDirectoryURL: ruleDirURL,
                    inheritTag: inheritTag,
                    storageMode: config.wallpaperStorageMode,
                    customCacheDir: customCacheDir
                )
                if resolved != nil {
                    return resolved!
                }
            } else if config.autoUseFirstImageWhenUnset {
                // 未手动设置本目录或任何母目录规则时，默认自动取当前目录找到的第一张照片
                if let firstImg = findFirstImage(in: directoryURL) {
                    return .staticImage(
                        url: firstImg,
                        sourceDescription: L("自动取目录首张图片：\(firstImg.lastPathComponent)", "Auto First Image: \(firstImg.lastPathComponent)"),
                        customOpacity: nil
                    )
                }
            }
        }

        return resolveGlobalFallback(config: config)
    }

    private func resolveSingleRule(
        _ rule: DirectoryWallpaperRule,
        activeDirectoryURL: URL,
        ruleDirectoryURL: URL,
        inheritTag: String,
        storageMode: WallpaperStorageMode,
        customCacheDir: URL?
    ) -> ResolvedWallpaperDirective? {
        let fm = FileManager.default
        switch rule.mode {
        case .disabled:
            return ResolvedWallpaperDirective.none

        case .fixedImage:
            // 若为容器托管模式，优先使用容器内缓存副本（原图删除或外置盘拔出仍能正常显示）；实时模式优先原路径
            if storageMode == .managedContainer,
               let cached = rule.cachedContainerFilename {
                let cachedURL = cachedImageURL(filename: cached, in: customCacheDir)
                if fm.fileExists(atPath: cachedURL.path), !CloudGuard.isDatalessOrSymlinkTargetDataless(cachedURL) {
                    return .staticImage(
                        url: cachedURL,
                        sourceDescription: L("目录固定壁纸（容器缓存）\(inheritTag)", "Folder Fixed Wallpaper (Cached)\(inheritTag)"),
                        customOpacity: rule.customOpacity
                    )
                }
            }
            if let path = rule.imagePath, !path.isEmpty, fm.fileExists(atPath: path) {
                let imgURL = URL(fileURLWithPath: path)
                if !CloudGuard.isDatalessOrSymlinkTargetDataless(imgURL) {
                    return .staticImage(
                        url: imgURL,
                        sourceDescription: L("目录固定壁纸\(inheritTag)", "Folder Fixed Wallpaper\(inheritTag)"),
                        customOpacity: rule.customOpacity
                    )
                }
            }
            if let cached = rule.cachedContainerFilename {
                let cachedURL = cachedImageURL(filename: cached, in: customCacheDir)
                if fm.fileExists(atPath: cachedURL.path), !CloudGuard.isDatalessOrSymlinkTargetDataless(cachedURL) {
                    return .staticImage(
                        url: cachedURL,
                        sourceDescription: L("目录固定壁纸（容器回退）\(inheritTag)", "Folder Fixed Wallpaper (Cache Fallback)\(inheritTag)"),
                        customOpacity: rule.customOpacity
                    )
                }
            }
            return nil

        case .autoFirstPhoto:
            // 若是继承自母目录，优先取当前子目录自身首张图；若当前子目录无图，则回退取母目录首张图
            if let img = findFirstImage(in: activeDirectoryURL) ?? findFirstImage(in: ruleDirectoryURL) {
                return .staticImage(
                    url: img,
                    sourceDescription: L("目录首张图片\(inheritTag)", "Folder First Image\(inheritTag)"),
                    customOpacity: rule.customOpacity
                )
            }
            return nil

        case .autoRandomPhoto:
            if let img = findRandomImage(in: activeDirectoryURL) ?? findRandomImage(in: ruleDirectoryURL) {
                return .staticImage(
                    url: img,
                    sourceDescription: L("目录随机图片\(inheritTag)", "Folder Random Image\(inheritTag)"),
                    customOpacity: rule.customOpacity
                )
            }
            return nil

        case .slideshow:
            let folderURL: URL
            if let customPath = rule.imagePath, !customPath.isEmpty, fm.fileExists(atPath: customPath) {
                folderURL = URL(fileURLWithPath: customPath, isDirectory: true)
            } else {
                folderURL = ruleDirectoryURL
            }
            return .slideshow(
                folderURL: folderURL,
                intervalSeconds: rule.slideshowIntervalSeconds,
                shuffle: rule.slideshowShuffle,
                includeSubfolders: rule.slideshowIncludeSubfolders,
                sourceDescription: L("目录幻灯片\(inheritTag)", "Folder Slideshow\(inheritTag)"),
                customOpacity: rule.customOpacity
            )
        }
    }

    public func resolveGlobalFallback(config: ThemeConfig) -> ResolvedWallpaperDirective {
        let fm = FileManager.default
        if config.globalWallpaperSlideshowEnabled,
           let folder = config.globalSlideshowFolderPath,
           !folder.isEmpty,
           fm.fileExists(atPath: folder) {
            return .slideshow(
                folderURL: URL(fileURLWithPath: folder, isDirectory: true),
                intervalSeconds: max(2.0, config.globalSlideshowIntervalSeconds),
                shuffle: config.globalSlideshowShuffle,
                includeSubfolders: config.globalSlideshowIncludeSubfolders,
                sourceDescription: L("全局幻灯片壁纸", "Global Slideshow Wallpaper"),
                customOpacity: nil
            )
        }
        if let wp = config.wallpaperPath, !wp.isEmpty, fm.fileExists(atPath: wp) {
            let wpURL = URL(fileURLWithPath: wp)
            if !CloudGuard.isDatalessOrSymlinkTargetDataless(wpURL) {
                return .staticImage(
                    url: wpURL,
                    sourceDescription: L("全局壁纸", "Global Wallpaper"),
                    customOpacity: nil
                )
            }
        }
        return .none
    }

    /// 清理失效规则（目标目录已不存在，或实时模式下固定图片已丢失且无容器缓存）
    @discardableResult
    public func pruneInvalidRules(in config: inout ThemeConfig, customCacheDir: URL? = nil) -> Int {
        let fm = FileManager.default
        let before = config.directoryWallpaperRules.count
        config.directoryWallpaperRules.removeAll { rule in
            guard fm.fileExists(atPath: rule.directoryPath) else { return true }
            if rule.mode == .fixedImage {
                let hasLive = rule.imagePath.map { !$0.isEmpty && fm.fileExists(atPath: $0) } ?? false
                let hasCache = rule.cachedContainerFilename.map { fm.fileExists(atPath: cachedImageURL(filename: $0, in: customCacheDir).path) } ?? false
                return !hasLive && !hasCache
            }
            return false
        }
        return before - config.directoryWallpaperRules.count
    }
}
