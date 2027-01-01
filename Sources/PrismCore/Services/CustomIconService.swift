import Foundation
import AppKit
import ImageIO
import CoreGraphics

/// 自定义图标管理与批量封面生成服务（支持单项目自定义/粘贴/还原图标，及多选目录/压缩包批量提取首图标清版本作为封面图标）
/// 严格遵守：1) 全链路 CloudGuard.isDataless 守卫（绝不触发云盘占位文件下载）；2) 后台线程仅用纯 CoreGraphics，NSWorkspace.setIcon 仅在主线程调用；3) 内存标志缓存避免 fileIconFast 主线程磁盘 syscall。
public final class CustomIconService: @unchecked Sendable {
    public static let shared = CustomIconService()

    public static let supportedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "bmp", "tiff", "tif", "avif", "jxl"
    ]
    public static let supportedArchiveExtensions: Set<String> = [
        "zip", "cbz", "rar", "cbr", "7z", "tar", "tgz", "gz", "bz2", "xz"
    ]
    private static let skippedDeepSearchDirectories: Set<String> = [
        "node_modules", ".git", "deriveddata", ".venv", "venv", ".build", "pods",
        "target", "__pycache__", ".cache", "dist", "build", ".svn", ".hg"
    ]

    public static func isSupportedArchive(_ url: URL) -> Bool {
        supportedArchiveExtensions.contains(url.pathExtension.lowercased())
    }

    private let flagCacheLock = NSLock()
    private var customIconFlagCache: [String: Bool] = [:]

    private init() {}

    /// 纯内存 O(1) 查询自定义图标标志（零磁盘 syscall，供 fileIconFast 主线程热路径安全调用）
    public func cachedHasCustomIcon(at url: URL) -> Bool? {
        let key = url.standardizedFileURL.path
        flagCacheLock.lock()
        defer { flagCacheLock.unlock() }
        return customIconFlagCache[key]
    }

    public func invalidateCustomIconFlag(for url: URL) {
        let key = url.standardizedFileURL.path
        flagCacheLock.lock()
        customIconFlagCache.removeValue(forKey: key)
        flagCacheLock.unlock()
    }

    public func invalidateCustomIconFlags(for urls: [URL]) {
        flagCacheLock.lock()
        for url in urls {
            customIconFlagCache.removeValue(forKey: url.standardizedFileURL.path)
        }
        flagCacheLock.unlock()
    }

    private func storeCustomIconFlag(_ value: Bool, for url: URL) {
        let key = url.standardizedFileURL.path
        flagCacheLock.lock()
        if customIconFlagCache.count > 8_000 {
            customIconFlagCache.removeAll(keepingCapacity: true)
        }
        customIconFlagCache[key] = value
        flagCacheLock.unlock()
    }

    /// 检测文件或文件夹是否已设置了自定义图标（含 CloudGuard 守卫；同时回填内存标志缓存）
    public func hasCustomIcon(at url: URL) -> Bool {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
            storeCustomIconFlag(false, for: url)
            return false
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            let iconFile = url.appendingPathComponent("Icon\r")
            if fm.fileExists(atPath: iconFile.path) {
                storeCustomIconFlag(true, for: url)
                return true
            }
        }
        // 检查 com.apple.FinderInfo xattr（32 字节，偏移 8..9 为 UInt16 大端 finderFlags，bit 0x0400 = kHasCustomIcon）
        let attrName = "com.apple.FinderInfo"
        var buf = [UInt8](repeating: 0, count: 32)
        let len = getxattr(url.path, attrName, &buf, buf.count, 0, XATTR_NOFOLLOW)
        if len >= 10 {
            let flags = (UInt16(buf[8]) << 8) | UInt16(buf[9])
            if (flags & 0x0400) != 0 {
                storeCustomIconFlag(true, for: url)
                return true
            }
        }
        storeCustomIconFlag(false, for: url)
        return false
    }

    /// 纯 CoreGraphics 线程安全离屏绘制：将源 CGImage 按标清最大边长（256 / 512 / 1024）生成等比居中带圆角的方形 CGImage（零 AppKit 调用，可安全在后台线程并发执行）
    public func renderSDIconCGImage(from sourceCG: CGImage, maxPixelSize: Int) -> CGImage? {
        let side = min(1024, max(64, maxPixelSize))
        let srcW = CGFloat(sourceCG.width)
        let srcH = CGFloat(sourceCG.height)
        guard srcW > 0, srcH > 0 else { return sourceCG }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return sourceCG
        }
        ctx.interpolationQuality = .high
        let sideF = CGFloat(side)
        ctx.clear(CGRect(x: 0, y: 0, width: sideF, height: sideF))

        let scale = min(sideF / srcW, sideF / srcH)
        let drawW = floor(srcW * scale)
        let drawH = floor(srcH * scale)
        let drawRect = CGRect(
            x: floor((sideF - drawW) * 0.5),
            y: floor((sideF - drawH) * 0.5),
            width: drawW,
            height: drawH
        )
        let radius = max(8, min(drawW, drawH) * 0.08)
        let clipPath = CGPath(roundedRect: drawRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()
        ctx.draw(sourceCG, in: drawRect)
        return ctx.makeImage() ?? sourceCG
    }

    /// 将源 NSImage 按指定最大边长生成等比居中带圆角的方形图标 NSImage（基于纯 CoreGraphics）
    public func renderSDIconImage(from source: NSImage, maxPixelSize: Int) -> NSImage {
        let side = min(1024, max(64, maxPixelSize))
        guard let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let renderedCG = renderSDIconCGImage(from: cg, maxPixelSize: side) else {
            return source
        }
        return NSImage(cgImage: renderedCG, size: NSSize(width: side, height: side))
    }

    /// 主线程安全写入自定义图标（供主线程 UI 或 @MainActor 批量提交调用）
    @MainActor
    @discardableResult
    public func applyCustomIconOnMain(_ cgImage: CGImage, to url: URL, invalidateCache: Bool = true) -> Bool {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return false }
        let side = max(cgImage.width, cgImage.height)
        let prepared = NSImage(cgImage: cgImage, size: NSSize(width: side, height: side))
        let ok = NSWorkspace.shared.setIcon(prepared, forFile: url.path, options: [])
        if ok {
            storeCustomIconFlag(true, for: url)
            if invalidateCache {
                ThumbnailCacheDB.shared.invalidateIconAndThumbnail(for: url, resetCustomIconFlag: false)
            }
        }
        return ok
    }

    /// 为指定文件或文件夹设置自定义图标（限定 @MainActor 直接调用 NSWorkspace.setIcon，消除主线程同步派发死锁风险）
    @MainActor
    @discardableResult
    public func applyCustomIcon(_ image: NSImage, to url: URL, maxPixelSize: Int = 512) -> Bool {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return false }
        let prepared = renderSDIconImage(from: image, maxPixelSize: maxPixelSize)
        let ok = NSWorkspace.shared.setIcon(prepared, forFile: url.path, options: [])
        if ok {
            storeCustomIconFlag(true, for: url)
            ThumbnailCacheDB.shared.invalidateIconAndThumbnail(for: url, resetCustomIconFlag: false)
        }
        return ok
    }

    /// 清除指定文件或文件夹的自定义图标，恢复默认系统/缩略图外观（限定 @MainActor，消除主线程同步派发死锁风险）
    @MainActor
    @discardableResult
    public func resetCustomIcon(for url: URL, invalidateCache: Bool = true) -> Bool {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return false }
        let ok = NSWorkspace.shared.setIcon(nil, forFile: url.path, options: [])
        if ok {
            storeCustomIconFlag(false, for: url)
            if invalidateCache {
                ThumbnailCacheDB.shared.invalidateIconAndThumbnail(for: url, resetCustomIconFlag: false)
            }
        }
        return ok
    }

    /// 线程安全纯 CoreGraphics 降采样解码图片文件为 CGImage（内置 CloudGuard.isDataless 守卫）
    public func decodeCGImageDownsampled(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let side = min(1024, max(64, maxPixelSize))
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// 按最大像素边长高速解码图片文件为 NSImage（内置 CloudGuard.isDataless 守卫）
    public func decodeImageDownsampled(at url: URL, maxPixelSize: Int) -> NSImage? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        if let cg = decodeCGImageDownsampled(at: url, maxPixelSize: maxPixelSize) {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return nil
    }

    /// 线程安全提取指定项目（图片 / 压缩包 / 文件夹）的第一张图作为标清 CGImage（全链路 CloudGuard 守卫）
    public func extractFirstCGImageForCover(from url: URL, deepSearch: Bool = true, maxPixelSize: Int = 512) -> CGImage? {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return nil }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }

        if !isDir.boolValue {
            let ext = url.pathExtension.lowercased()
            if Self.supportedImageExtensions.contains(ext) {
                return decodeCGImageDownsampled(at: url, maxPixelSize: maxPixelSize)
            }
            if Self.isSupportedArchive(url) {
                return extractFirstCGImagesFromArchive(url: url, count: 1, maxPixelSize: maxPixelSize).first
            }
            return nil
        }

        // 目录：优先根目录（或深度 BFS）第一张图片
        if let firstURL = findFirstImagesInDirectory(url, maxCount: 1, deepSearch: deepSearch).first {
            return decodeCGImageDownsampled(at: firstURL, maxPixelSize: maxPixelSize)
        }
        // 目录内若只有压缩包，尝试取第一个非云端占位压缩包的第一张图
        if let children = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            let archives = children
                .filter { child in
                    let vals = try? child.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                    guard vals?.isSymbolicLink != true, vals?.isDirectory != true else { return false }
                    guard !CloudGuard.isDatalessOrSymlinkTargetDataless(child) else { return false }
                    return Self.isSupportedArchive(child)
                }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for arch in archives.prefix(3) {
                if let cg = extractFirstCGImagesFromArchive(url: arch, count: 1, maxPixelSize: maxPixelSize).first {
                    return cg
                }
            }
        }
        return nil
    }

    /// 提取指定项目（图片 / 压缩包 / 文件夹）的第一张图作为封面 NSImage
    public func extractFirstImageForCover(from url: URL, deepSearch: Bool = true, maxPixelSize: Int = 512) -> NSImage? {
        guard let cg = extractFirstCGImageForCover(from: url, deepSearch: deepSearch, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// 在目录中查找前 maxCount 张本地已就绪图片；若根目录无图且 deepSearch == true，则按 BFS 递归子目录（严格跳过云盘占位、符号链接与重型工程目录）
    public func findFirstImagesInDirectory(_ folderURL: URL, maxCount: Int = 4, deepSearch: Bool = false) -> [URL] {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(folderURL) else { return [] }
        let fm = FileManager.default
        let limit = max(1, maxCount)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey]

        func scanDirectImages(in dir: URL) -> (images: [URL], subdirs: [URL]) {
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(dir) else { return ([], []) }
            guard let children = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { return ([], []) }

            var imgs: [URL] = []
            var subs: [URL] = []
            for child in children {
                let vals = try? child.resourceValues(forKeys: Set(keys))
                if vals?.isSymbolicLink == true { continue }
                if vals?.ubiquitousItemDownloadingStatus == .notDownloaded { continue }
                if CloudGuard.isDatalessOrSymlinkTargetDataless(child) { continue }
                if vals?.isDirectory == true {
                    if vals?.isPackage != true {
                        let lowerName = child.lastPathComponent.lowercased()
                        if !Self.skippedDeepSearchDirectories.contains(lowerName) {
                            subs.append(child)
                        }
                    }
                    continue
                }
                let ext = child.pathExtension.lowercased()
                if Self.supportedImageExtensions.contains(ext) {
                    imgs.append(child)
                }
            }
            imgs.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            subs.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            return (imgs, subs)
        }

        let root = scanDirectImages(in: folderURL)
        if !root.images.isEmpty || !deepSearch {
            return Array(root.images.prefix(limit))
        }

        // BFS 逐层向子目录查找（最多遍历 60 个子目录、最深 4 层）
        var collected: [URL] = []
        var queue: [(url: URL, depth: Int)] = root.subdirs.map { ($0, 1) }
        var visited = 0
        let maxVisited = 60
        let maxDepth = 4

        while !queue.isEmpty && collected.count < limit && visited < maxVisited {
            let current = queue.removeFirst()
            visited += 1
            let res = scanDirectImages(in: current.url)
            if !res.images.isEmpty {
                for img in res.images {
                    collected.append(img)
                    if collected.count >= limit { break }
                }
            }
            if current.depth < maxDepth && collected.count < limit {
                for sub in res.subdirs {
                    queue.append((sub, current.depth + 1))
                }
            }
        }
        return collected
    }

    /// 从压缩包中批量单次提取前 count 张图片（单次校验 + 单次 7z/unzip 子进程，零云盘下载，返回纯 CGImage）
    public func extractFirstCGImagesFromArchive(url: URL, count: Int, maxPixelSize: Int = 384) -> [CGImage] {
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url) else { return [] }
        let wanted = min(4, max(1, count))
        guard Self.isSupportedArchive(url) else { return [] }
        let entries = ArchiveService.listEntries(archiveURL: url)
        guard !entries.isEmpty else { return [] }

        let imageEntries = entries
            .filter { entry in
                guard !entry.isDirectory, !entry.isSymlink else { return false }
                let lower = entry.path.lowercased()
                if lower.hasPrefix("__macosx/") || lower.contains("/__macosx/") { return false }
                let name = (entry.path as NSString).lastPathComponent
                if name.hasPrefix(".") { return false }
                let ext = (name as NSString).pathExtension.lowercased()
                return Self.supportedImageExtensions.contains(ext)
            }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        guard !imageEntries.isEmpty else { return [] }

        let targets = Array(imageEntries.prefix(wanted))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism_arch_thumb_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let extractedMap = ArchiveService.extractEntriesBatch(
            archiveURL: url,
            innerPaths: targets.map(\.path),
            cacheRoot: tempDir
        )

        var results: [CGImage] = []
        for entry in targets {
            if let extracted = extractedMap[entry.path],
               let cg = decodeCGImageDownsampled(at: extracted, maxPixelSize: maxPixelSize) {
                results.append(cg)
            }
        }
        return results
    }

    /// 从压缩包中提取前 count 张图片解码为标清 NSImage
    public func extractFirstImagesFromArchive(url: URL, count: Int, maxPixelSize: Int = 384) -> [NSImage] {
        extractFirstCGImagesFromArchive(url: url, count: count, maxPixelSize: maxPixelSize).map {
            NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
        }
    }

    /// 后台线程安全预处理批量封面图标（纯 CoreGraphics 提取与标清圆角渲染，零 AppKit 调用）
    public func prepareBatchCoverIcons(
        urls: [URL],
        maxPixelSize: Int,
        deepSearch: Bool = true
    ) -> (prepared: [(url: URL, cgImage: CGImage)], skipped: Int) {
        var prepared: [(url: URL, cgImage: CGImage)] = []
        var skipped = 0
        for url in urls {
            guard !CloudGuard.isDatalessOrSymlinkTargetDataless(url),
                  let rawCG = extractFirstCGImageForCover(from: url, deepSearch: deepSearch, maxPixelSize: maxPixelSize),
                  let sdCG = renderSDIconCGImage(from: rawCG, maxPixelSize: maxPixelSize) else {
                skipped += 1
                continue
            }
            prepared.append((url, sdCG))
        }
        return (prepared, skipped)
    }

    /// 在主线程安全批量提交自定义图标，并在末尾执行单次批量缓存失效
    @MainActor
    public func applyPreparedCustomIconsOnMain(_ items: [(url: URL, cgImage: CGImage)]) -> (succeeded: Int, failed: Int) {
        var succeeded = 0
        var failed = 0
        var appliedURLs: [URL] = []
        for item in items {
            if applyCustomIconOnMain(item.cgImage, to: item.url, invalidateCache: false) {
                succeeded += 1
                appliedURLs.append(item.url)
            } else {
                failed += 1
            }
        }
        if !appliedURLs.isEmpty {
            ThumbnailCacheDB.shared.invalidateIconsAndThumbnails(for: appliedURLs, resetCustomIconFlags: false)
        }
        return (succeeded, failed)
    }

    /// 主线程便捷接口（限定 @MainActor 消除主线程同步派发死锁风险；后台批量场景请先调用 prepareBatchCoverIcons 再于主线程调用 applyPreparedCustomIconsOnMain）
    @MainActor
    public func batchApplyFirstImageAsCustomIcon(
        urls: [URL],
        maxPixelSize: Int,
        deepSearch: Bool = true
    ) -> (succeeded: Int, skipped: Int, failed: Int) {
        let prep = prepareBatchCoverIcons(urls: urls, maxPixelSize: maxPixelSize, deepSearch: deepSearch)
        if prep.prepared.isEmpty {
            return (0, prep.skipped, 0)
        }
        let res = applyPreparedCustomIconsOnMain(prep.prepared)
        return (res.succeeded, prep.skipped, res.failed)
    }
}
