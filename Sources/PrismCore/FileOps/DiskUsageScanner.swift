import Foundation

public struct DiskUsageNode: Identifiable, Sendable {
    public var id: String { url.path }
    public let url: URL
    public let name: String
    public let isDirectory: Bool
    public let totalBytes: Int64
    public let fileCount: Int
    public let children: [DiskUsageNode]

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

public enum DiskUsageScanner {
    /// 扫描目录树本地物理体积分布，按占用字节数降序排列（优先走原生 C 8 线程 getattrlistbulk 引擎；仅云端 SF_DATALESS 文件计为 0 字节且不触发下载）
    public static func scan(url: URL, maxDepth: Int = 3) -> DiskUsageNode {
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
           let snapshot = FastDiskScanner.scan(url: url, staySameVolume: true) {
            return convertFastNode(snapshot.root, currentDepth: 0, maxDepth: maxDepth)
        }
        return scanNode(url: url, currentDepth: 0, maxDepth: maxDepth)
    }

    private static func convertFastNode(_ node: FastScanNode, currentDepth: Int, maxDepth: Int) -> DiskUsageNode {
        let childNodes: [DiskUsageNode]
        if node.isDirectory && currentDepth < maxDepth {
            childNodes = node.children.map { convertFastNode($0, currentDepth: currentDepth + 1, maxDepth: maxDepth) }
        } else {
            childNodes = []
        }
        return DiskUsageNode(
            url: URL(fileURLWithPath: node.path, isDirectory: node.isDirectory),
            name: node.name,
            isDirectory: node.isDirectory,
            totalBytes: node.displayBytes,
            fileCount: Int(clamping: node.isDirectory ? node.fileCount : 1),
            children: childNodes
        )
    }

    private static func scanNode(url: URL, currentDepth: Int, maxDepth: Int) -> DiskUsageNode {
        if Task.isCancelled {
            return DiskUsageNode(url: url, name: url.lastPathComponent, isDirectory: false, totalBytes: 0, fileCount: 0, children: [])
        }
        let fm = FileManager.default
        let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey, .totalFileAllocatedSizeKey])
        let isDir = (vals?.isDirectory ?? false) && !(vals?.isPackage ?? false)

        if !isDir {
            let sz: Int64
            if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
                sz = 0
            } else {
                sz = Int64(vals?.totalFileAllocatedSize ?? vals?.fileSize ?? 0)
            }
            return DiskUsageNode(url: url, name: url.lastPathComponent, isDirectory: false, totalBytes: sz, fileCount: 1, children: [])
        }

        if currentDepth >= maxDepth {
            let (bytes, count) = fastDirectorySize(url: url)
            return DiskUsageNode(url: url, name: url.lastPathComponent, isDirectory: true, totalBytes: bytes, fileCount: count, children: [])
        }

        let contents = (try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey, .totalFileAllocatedSizeKey],
            options: []
        )) ?? []

        var childNodes: [DiskUsageNode] = []
        childNodes.reserveCapacity(contents.count)
        var totalBytes: Int64 = 0
        var totalFiles = 0

        for child in contents {
            if Task.isCancelled { break }
            let node: DiskUsageNode = autoreleasepool {
                scanNode(url: child, currentDepth: currentDepth + 1, maxDepth: maxDepth)
            }
            childNodes.append(node)
            totalBytes += node.totalBytes
            totalFiles += node.fileCount
        }

        childNodes.sort { $0.totalBytes > $1.totalBytes }
        return DiskUsageNode(
            url: url,
            name: url.lastPathComponent,
            isDirectory: true,
            totalBytes: totalBytes,
            fileCount: totalFiles,
            children: childNodes
        )
    }

    public static func fastDirectorySize(url: URL) -> (bytes: Int64, fileCount: Int) {
        if Task.isCancelled { return (0, 0) }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: []
        ) else {
            return (0, 0)
        }
        var total: Int64 = 0
        var count = 0
        while let nextObj = autoreleasepool(invoking: { enumerator.nextObject() }) {
            if Task.isCancelled { break }
            guard let fileURL = nextObj as? URL else { continue }
            autoreleasepool {
                if CloudGuard.isDatalessOrSymlinkTargetDataless(fileURL) {
                    count += 1
                    return
                }
                guard let v = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                      v.isRegularFile == true else { return }
                total += Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
                count += 1
            }
        }
        return (total, count)
    }
}
