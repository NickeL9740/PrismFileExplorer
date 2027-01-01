import Foundation
import CoreGraphics
import PrismFastScan

public enum FastScanFileCategory: String, CaseIterable, Sendable, Hashable {
    case video
    case audio
    case image
    case archive
    case code
    case document
    case app
    case other

    public var localizedName: String {
        switch self {
        case .video: return L("视频", "Video")
        case .audio: return L("音频", "Audio")
        case .image: return L("图像", "Image")
        case .archive: return L("压缩包 / 镜像", "Archive / Disk Image")
        case .code: return L("代码与数据", "Code & Data")
        case .document: return L("文档", "Document")
        case .app: return L("应用与二进制", "Apps & Binaries")
        case .other: return L("其他", "Other")
        }
    }

    /// 柔和但高区分度的 Cushion Treemap 类别基色 (sRGB 0...1)
    public var rgb: (r: Double, g: Double, b: Double) {
        switch self {
        case .video:    return (0.31, 0.56, 0.88)
        case .audio:    return (0.64, 0.43, 0.86)
        case .image:    return (0.28, 0.72, 0.55)
        case .archive:  return (0.87, 0.54, 0.25)
        case .code:     return (0.24, 0.68, 0.78)
        case .document: return (0.84, 0.70, 0.27)
        case .app:      return (0.85, 0.36, 0.45)
        case .other:    return (0.50, 0.54, 0.60)
        }
    }

    public static func classify(ext: String) -> FastScanFileCategory {
        let e = ext.lowercased()
        switch e {
        case ".mp4", ".mov", ".mkv", ".avi", ".webm", ".m4v", ".mts", ".flv", ".wmv", ".m2ts":
            return .video
        case ".mp3", ".flac", ".wav", ".aac", ".m4a", ".ogg", ".opus", ".aiff", ".alac":
            return .audio
        case ".jpg", ".jpeg", ".png", ".gif", ".webp", ".heic", ".heif", ".avif", ".tiff", ".tif", ".bmp", ".psd", ".raw", ".cr2", ".nef", ".arw", ".dng", ".svg":
            return .image
        case ".zip", ".7z", ".rar", ".tar", ".gz", ".tgz", ".bz2", ".xz", ".zst", ".dmg", ".iso", ".pkg", ".xip", ".cbz", ".cbr", ".prismaddon":
            return .archive
        case ".swift", ".c", ".h", ".cpp", ".hpp", ".m", ".mm", ".py", ".js", ".ts", ".tsx", ".jsx", ".rs", ".go", ".java", ".kt", ".rb", ".sh", ".json", ".yaml", ".yml", ".toml", ".xml", ".sql", ".sqlite", ".db", ".csv", ".parquet", ".ipynb":
            return .code
        case ".pdf", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx", ".md", ".txt", ".rtf", ".pages", ".numbers", ".key", ".epub":
            return .document
        case ".app", ".dylib", ".framework", ".so", ".a", ".o", ".bin", ".exe", ".dll", ".wasm", ".gguf", ".safetensors", ".ckpt", ".pt", ".pth", ".onnx", ".mlmodel", ".blend", ".pmx", ".fbx", ".glb":
            return .app
        default:
            return .other
        }
    }
}

public struct FastScanNode: Identifiable, Sendable, Hashable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let ext: String
    public let isDirectory: Bool
    public let allocBytes: Int64
    public let logicalBytes: Int64
    public let fileCount: Int64
    public let dirCount: Int64
    public let mtime: Int64
    public let isDataless: Bool
    public let children: [FastScanNode]

    public var displayBytes: Int64 {
        allocBytes > 0 ? allocBytes : logicalBytes
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: displayBytes, countStyle: .file)
    }

    public var category: FastScanFileCategory {
        if isDirectory {
            if let dominant = children.first {
                return dominant.category
            }
            return .other
        }
        return FastScanFileCategory.classify(ext: ext)
    }

    public func node(atPath targetPath: String) -> FastScanNode? {
        if path == targetPath { return self }
        let prefix = path == "/" ? "/" : (path + "/")
        guard targetPath.hasPrefix(prefix) else { return nil }
        for child in children {
            if let hit = child.node(atPath: targetPath) { return hit }
        }
        return nil
    }

    public func removing(paths: Set<String>) -> FastScanNode? {
        if paths.contains(path) { return nil }
        guard isDirectory else { return self }
        var kept: [FastScanNode] = []
        kept.reserveCapacity(children.count)
        var newAlloc: Int64 = 0
        var newLog: Int64 = 0
        var newFiles: Int64 = 0
        var newDirs: Int64 = 0
        for child in children {
            if let updated = child.removing(paths: paths) {
                kept.append(updated)
                newAlloc += updated.allocBytes
                newLog += updated.logicalBytes
                newFiles += updated.isDirectory ? updated.fileCount : 1
                newDirs += updated.isDirectory ? (1 + updated.dirCount) : 0
            }
        }
        kept.sort { $0.displayBytes > $1.displayBytes }
        return FastScanNode(
            name: name,
            path: path,
            ext: ext,
            isDirectory: true,
            allocBytes: newAlloc,
            logicalBytes: newLog,
            fileCount: newFiles,
            dirCount: newDirs,
            mtime: mtime,
            isDataless: isDataless,
            children: kept
        )
    }
}

public struct FastScanTypeBucket: Identifiable, Sendable, Hashable {
    public var id: String { ext }
    public let ext: String
    public let category: FastScanFileCategory
    public let allocBytes: Int64
    public let logicalBytes: Int64
    public let fileCount: Int64

    public var displayBytes: Int64 { allocBytes > 0 ? allocBytes : logicalBytes }
    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: displayBytes, countStyle: .file)
    }
}

public struct FastScanFileItem: Identifiable, Sendable, Hashable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let ext: String
    public let category: FastScanFileCategory
    public let allocBytes: Int64
    public let logicalBytes: Int64
    public let mtime: Int64

    public var displayBytes: Int64 { allocBytes > 0 ? allocBytes : logicalBytes }
    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: displayBytes, countStyle: .file)
    }
}

public struct FastScanSnapshot: Sendable {
    public let rootPath: String
    public let elapsedMs: Double
    public let totalAllocBytes: Int64
    public let totalLogicalBytes: Int64
    public let totalFiles: Int64
    public let totalDirs: Int64
    public let permissionErrors: Int64
    public let cancelled: Bool
    public let root: FastScanNode
    public let extensions: [FastScanTypeBucket]
    public let topFiles: [FastScanFileItem]

    public var displayTotalBytes: Int64 {
        totalAllocBytes > 0 ? totalAllocBytes : totalLogicalBytes
    }

    public var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: displayTotalBytes, countStyle: .file)
    }

    /// 移入废纸篓后原地扣减对应节点与 Top 文件体积，无需立即重扫全盘
    public func removing(paths: Set<String>) -> FastScanSnapshot {
        guard !paths.isEmpty else { return self }
        var normalizedPaths = Set<String>()
        for p in paths {
            normalizedPaths.insert(p)
            let resolved = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
            normalizedPaths.insert(resolved)
            for candidate in [p, resolved] {
                if candidate.hasPrefix("/var/") || candidate.hasPrefix("/tmp/") || candidate.hasPrefix("/etc/") {
                    normalizedPaths.insert("/private" + candidate)
                } else if candidate.hasPrefix("/private/") {
                    normalizedPaths.insert(String(candidate.dropFirst("/private".count)))
                }
            }
        }
        let newRoot = root.removing(paths: normalizedPaths) ?? FastScanNode(
            name: root.name, path: root.path, ext: "", isDirectory: true,
            allocBytes: 0, logicalBytes: 0, fileCount: 0, dirCount: 0,
            mtime: root.mtime, isDataless: false, children: []
        )
        let newTop = topFiles.filter { item in
            if normalizedPaths.contains(item.path) { return false }
            for p in normalizedPaths {
                let prefix = p.hasSuffix("/") ? p : (p + "/")
                if item.path.hasPrefix(prefix) { return false }
            }
            return true
        }
        return FastScanSnapshot(
            rootPath: rootPath,
            elapsedMs: elapsedMs,
            totalAllocBytes: newRoot.allocBytes,
            totalLogicalBytes: newRoot.logicalBytes,
            totalFiles: newRoot.fileCount,
            totalDirs: newRoot.dirCount,
            permissionErrors: permissionErrors,
            cancelled: cancelled,
            root: newRoot,
            extensions: extensions,
            topFiles: newTop
        )
    }
}

/// 线程安全的协作式取消令牌（底层为供 C 扫描线程原子轮询的 Int32 标志）
public final class FastScanCancelToken: @unchecked Sendable {
    internal let flagPtr: UnsafeMutablePointer<Int32>

    public init() {
        flagPtr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        flagPtr.initialize(to: 0)
    }

    deinit {
        flagPtr.deinitialize(count: 1)
        flagPtr.deallocate()
    }

    public func cancel() {
        prism_fastscan_cancel(flagPtr)
    }

    public var isCancelled: Bool {
        flagPtr.pointee != 0
    }
}

private final class ProgressCallbackBox {
    let handler: @Sendable (UInt64, UInt64, String) -> Void
    init(_ handler: @escaping @Sendable (UInt64, UInt64, String) -> Void) {
        self.handler = handler
    }
}

private let fastScanProgressTrampoline: prism_fastscan_progress_cb = { files, bytes, pathPtr, userCtx in
    guard let userCtx else { return }
    let box = Unmanaged<ProgressCallbackBox>.fromOpaque(userCtx).takeUnretainedValue()
    let pathStr = pathPtr.map { String(cString: $0) } ?? ""
    box.handler(files, bytes, pathStr)
}

/// 原生 8 线程 C `getattrlistbulk` 高性能磁盘透视引擎（零全局状态、零外部进程、前置 CloudGuard 与硬链接去重）
public enum FastDiskScanner {
    public static func scan(
        url: URL,
        staySameVolume: Bool = true,
        cancelToken: FastScanCancelToken? = nil,
        onProgress: (@Sendable (UInt64, UInt64, String) -> Void)? = nil
    ) -> FastScanSnapshot? {
        let stdURL = url.resolvingSymlinksInPath().standardizedFileURL
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(stdURL) else { return nil }

        var errCode: Int32 = 0
        let progressBox = onProgress.map { ProgressCallbackBox($0) }
        let progressOpaque: UnsafeMutableRawPointer? = progressBox.map { Unmanaged.passUnretained($0).toOpaque() }
        let cb: prism_fastscan_progress_cb? = progressBox != nil ? fastScanProgressTrampoline : nil

        let rawPtr: UnsafeMutablePointer<prism_fastscan_result_t>? = stdURL.path.withCString { cPath in
            prism_fastscan_run(
                cPath,
                staySameVolume,
                cancelToken?.flagPtr,
                cb,
                progressOpaque,
                &errCode
            )
        }
        guard let resPtr = rawPtr else { return nil }
        defer { prism_fastscan_free(resPtr) }

        let res = resPtr.pointee
        let rootPath = stripPrivatePrefix(res.root_path.map { String(cString: $0) } ?? stdURL.path)
        let rootNode: FastScanNode
        if let rootDirPtr = res.root {
            rootNode = convertDir(rootDirPtr.pointee, depth: 0, maxDepth: 32)
        } else {
            rootNode = FastScanNode(
                name: stdURL.lastPathComponent, path: rootPath, ext: "", isDirectory: true,
                allocBytes: 0, logicalBytes: 0, fileCount: 0, dirCount: 0,
                mtime: 0, isDataless: false, children: []
            )
        }

        var extBuckets: [FastScanTypeBucket] = []
        if let extsPtr = res.extensions, res.extensions_len > 0 {
            let count = min(res.extensions_len, 256)
            extBuckets.reserveCapacity(count)
            for i in 0..<count {
                let e = extsPtr[i]
                let extStr = e.ext.map { String(cString: $0) } ?? "(other)"
                extBuckets.append(FastScanTypeBucket(
                    ext: extStr,
                    category: FastScanFileCategory.classify(ext: extStr),
                    allocBytes: Int64(clamping: e.alloc_size),
                    logicalBytes: Int64(clamping: e.logical_size),
                    fileCount: Int64(clamping: e.count)
                ))
            }
        }

        var topItems: [FastScanFileItem] = []
        if let topPtr = res.top_files, res.top_files_len > 0 {
            let count = min(res.top_files_len, 2000)
            topItems.reserveCapacity(count)
            for i in 0..<count {
                let t = topPtr[i]
                let pStr = stripPrivatePrefix(t.path.map { String(cString: $0) } ?? "")
                let nStr = t.name.map { String(cString: $0) } ?? ""
                let eStr = t.ext.map { String(cString: $0) } ?? "(other)"
                topItems.append(FastScanFileItem(
                    path: pStr,
                    name: nStr,
                    ext: eStr,
                    category: FastScanFileCategory.classify(ext: eStr),
                    allocBytes: Int64(clamping: t.alloc_size),
                    logicalBytes: Int64(clamping: t.logical_size),
                    mtime: t.mtime
                ))
            }
        }

        let snapshot = FastScanSnapshot(
            rootPath: rootPath,
            elapsedMs: res.elapsed_ms,
            totalAllocBytes: Int64(clamping: res.total_alloc),
            totalLogicalBytes: Int64(clamping: res.total_logical),
            totalFiles: Int64(clamping: res.total_files),
            totalDirs: Int64(clamping: res.total_dirs),
            permissionErrors: Int64(clamping: res.permission_errors),
            cancelled: res.cancelled,
            root: rootNode,
            extensions: extBuckets,
            topFiles: topItems
        )

        if !res.cancelled {
            let flatFiles: [DiskAnalysisCachedFile]?
            if let rootDirPtr = res.root, res.total_files <= UInt64(DiskAnalysisScanCache.defaultMaxFlatFileCount) {
                var collected: [DiskAnalysisCachedFile] = []
                collected.reserveCapacity(Int(clamping: res.total_files))
                collectFlatFiles(rootDirPtr.pointee, into: &collected, cap: DiskAnalysisScanCache.defaultMaxFlatFileCount)
                flatFiles = collected.count <= DiskAnalysisScanCache.defaultMaxFlatFileCount ? collected : nil
            } else {
                flatFiles = nil
            }
            DiskAnalysisScanCache.shared.store(snapshot: snapshot, flatFiles: flatFiles)
        }

        return snapshot
    }

    private static func stripPrivatePrefix(_ path: String) -> String {
        if path.hasPrefix("/private/var/") || path == "/private/var"
            || path.hasPrefix("/private/tmp/") || path == "/private/tmp"
            || path.hasPrefix("/private/etc/") || path == "/private/etc" {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    private static func collectFlatFiles(
        _ dir: prism_fs_dir_t,
        into out: inout [DiskAnalysisCachedFile],
        cap: Int
    ) {
        if out.count > cap { return }
        let fullPath = stripPrivatePrefix(dir.full_path.map { String(cString: $0) } ?? "")
        let pathPrefix = fullPath == "/" ? "/" : (fullPath + "/")
        if let filesPtr = dir.files {
            for i in 0..<dir.files_len {
                if out.count > cap { return }
                let f = filesPtr[i]
                let fname = f.name.map { String(cString: $0) } ?? ""
                let rawExt = f.ext.map { String(cString: $0) } ?? ""
                let normExt: String
                if rawExt.hasPrefix(".") {
                    normExt = String(rawExt.dropFirst()).lowercased()
                } else if rawExt == "(none)" || rawExt == "(other)" {
                    normExt = ""
                } else {
                    normExt = rawExt.lowercased()
                }
                out.append(DiskAnalysisCachedFile(
                    path: pathPrefix + fname,
                    name: fname,
                    parentPath: fullPath,
                    ext: normExt,
                    allocBytes: Int64(clamping: f.alloc_size),
                    logicalBytes: Int64(clamping: f.logical_size),
                    mtime: f.mtime,
                    isDataless: f.dataless,
                    isSymlink: f.is_symlink
                ))
            }
        }
        if let dirsPtr = dir.dirs {
            for i in 0..<dir.dirs_len {
                if out.count > cap { return }
                if let subPtr = dirsPtr[i] {
                    collectFlatFiles(subPtr.pointee, into: &out, cap: cap)
                }
            }
        }
    }

    private static func convertDir(_ dir: prism_fs_dir_t, depth: Int, maxDepth: Int) -> FastScanNode {
        let name = dir.name.map { String(cString: $0) } ?? ""
        let fullPath = stripPrivatePrefix(dir.full_path.map { String(cString: $0) } ?? "")
        var children: [FastScanNode] = []

        if depth < maxDepth {
            let maxDirectFiles = 250
            let filesLimit = min(dir.files_len, maxDirectFiles)
            children.reserveCapacity(dir.dirs_len + filesLimit)

            if let dirsPtr = dir.dirs {
                for i in 0..<dir.dirs_len {
                    if let subPtr = dirsPtr[i] {
                        children.append(convertDir(subPtr.pointee, depth: depth + 1, maxDepth: maxDepth))
                    }
                }
            }
            if let filesPtr = dir.files {
                let pathPrefix = fullPath == "/" ? "/" : (fullPath + "/")
                for i in 0..<filesLimit {
                    let f = filesPtr[i]
                    let fname = f.name.map { String(cString: $0) } ?? ""
                    let fext = f.ext.map { String(cString: $0) } ?? "(none)"
                    children.append(FastScanNode(
                        name: fname,
                        path: pathPrefix + fname,
                        ext: fext,
                        isDirectory: false,
                        allocBytes: Int64(clamping: f.alloc_size),
                        logicalBytes: Int64(clamping: f.logical_size),
                        fileCount: 1,
                        dirCount: 0,
                        mtime: f.mtime,
                        isDataless: f.dataless,
                        children: []
                    ))
                }
            }
            children.sort { lhs, rhs in
                if lhs.displayBytes != rhs.displayBytes { return lhs.displayBytes > rhs.displayBytes }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }

        return FastScanNode(
            name: name,
            path: fullPath,
            ext: "",
            isDirectory: true,
            allocBytes: Int64(clamping: dir.total_alloc),
            logicalBytes: Int64(clamping: dir.total_logical),
            fileCount: Int64(clamping: dir.total_files),
            dirCount: Int64(clamping: dir.total_dirs),
            mtime: dir.mtime,
            isDataless: false,
            children: children
        )
    }
}

public struct TreemapLayoutRect: Sendable {
    public let id: String
    public let rect: CGRect

    public init(id: String, rect: CGRect) {
        self.id = id
        self.rect = rect
    }
}

/// Bruls–Huizing–van Wijk Squarified Treemap 纯几何布局算法（位于 PrismCore，供 UI 视图与自动化回归测试共用）
public enum SquarifiedTreemapLayout {
    public static func compute(
        items: [(id: String, weight: Double)],
        in bounds: CGRect
    ) -> [TreemapLayoutRect] {
        guard bounds.width > 0.5, bounds.height > 0.5 else { return [] }
        let positive = items.filter { $0.weight > 0 }.sorted { $0.weight > $1.weight }
        guard !positive.isEmpty else { return [] }
        let totalWeight = positive.reduce(0.0) { $0 + $1.weight }
        guard totalWeight > 0 else { return [] }

        let totalArea = Double(bounds.width * bounds.height)
        let scaled: [(id: String, area: Double)] = positive.map { ($0.id, $0.weight / totalWeight * totalArea) }

        var output: [TreemapLayoutRect] = []
        output.reserveCapacity(scaled.count)

        var remaining = bounds
        var index = 0

        func worstAspect(row: [(id: String, area: Double)], side: Double) -> Double {
            guard !row.isEmpty, side > 0 else { return .infinity }
            let sum = row.reduce(0.0) { $0 + $1.area }
            guard sum > 0 else { return .infinity }
            let s2 = side * side
            var worst = 0.0
            for item in row {
                let a = max(item.area, 1e-6)
                let r1 = (s2 * a) / (sum * sum)
                let r2 = (sum * sum) / (s2 * a)
                worst = max(worst, max(r1, r2))
            }
            return worst
        }

        while index < scaled.count {
            let shortSide = Double(min(remaining.width, remaining.height))
            if shortSide <= 0.1 { break }

            var row: [(id: String, area: Double)] = [scaled[index]]
            index += 1
            var currentWorst = worstAspect(row: row, side: shortSide)

            while index < scaled.count {
                let candidate = row + [scaled[index]]
                let nextWorst = worstAspect(row: candidate, side: shortSide)
                if nextWorst <= currentWorst {
                    row = candidate
                    currentWorst = nextWorst
                    index += 1
                } else {
                    break
                }
            }

            let rowArea = row.reduce(0.0) { $0 + $1.area }
            let horizontal = remaining.width >= remaining.height

            if horizontal {
                let rowWidth = CGFloat(rowArea / Double(remaining.height))
                var y = remaining.minY
                for (i, entry) in row.enumerated() {
                    let h = (i == row.count - 1)
                        ? max(0, remaining.maxY - y)
                        : CGFloat(entry.area / max(Double(rowWidth), 1e-6))
                    output.append(TreemapLayoutRect(
                        id: entry.id,
                        rect: CGRect(x: remaining.minX, y: y, width: min(rowWidth, remaining.maxX - remaining.minX), height: h)
                    ))
                    y += h
                }
                let advance = min(rowWidth, remaining.width)
                remaining = CGRect(x: remaining.minX + advance, y: remaining.minY, width: max(0, remaining.width - advance), height: remaining.height)
            } else {
                let rowHeight = CGFloat(rowArea / Double(remaining.width))
                var x = remaining.minX
                for (i, entry) in row.enumerated() {
                    let w = (i == row.count - 1)
                        ? max(0, remaining.maxX - x)
                        : CGFloat(entry.area / max(Double(rowHeight), 1e-6))
                    output.append(TreemapLayoutRect(
                        id: entry.id,
                        rect: CGRect(x: x, y: remaining.minY, width: w, height: min(rowHeight, remaining.maxY - remaining.minY))
                    ))
                    x += w
                }
                let advance = min(rowHeight, remaining.height)
                remaining = CGRect(x: remaining.minX, y: remaining.minY + advance, width: remaining.width, height: max(0, remaining.height - advance))
            }
        }

        return output
    }
}
