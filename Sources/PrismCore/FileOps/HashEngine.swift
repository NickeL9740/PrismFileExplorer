import Foundation
import CryptoKit

public struct DuplicateGroup: Identifiable, Sendable {
    public let id: String
    public let sha256: String
    public let fileSize: Int64
    public let urls: [URL]

    public var wastedBytes: Int64 {
        Int64(max(0, urls.count - 1)) * fileSize
    }
}

public enum HashEngine {
    public static let defaultChunkSize = 1024 * 1024 // 1MB 流式分块

    /// 硬件加速流式 SHA-256（大文件内存占用恒定 ~1MB；支持分块中途取消，严格向上抛出任何 I/O 错误并拦截未落盘云文件）
    public static func sha256Stream(
        url: URL,
        chunkSize: Int = defaultChunkSize,
        isCancelled: (() -> Bool)? = nil
    ) throws -> String {
        if isCancelled?() == true {
            throw CancellationError()
        }
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
            throw NSError(
                domain: "com.nickel9740.prism.hash",
                code: 423,
                userInfo: [NSLocalizedDescriptionKey: L("「\(url.lastPathComponent)」为仅云端占位文件，已拒绝隐式下载校验。", "\"\(url.lastPathComponent)\" is a cloud-only placeholder; implicit download for hashing was blocked.")]
            )
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: L("无法打开文件进行哈希校验", "Failed to open file for hashing")])
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw NSError(domain: "com.nickel9740.prism.hash", code: 400, userInfo: [NSLocalizedDescriptionKey: L("拒绝哈希非常规文件或符号链接", "Refused to hash non-regular file or symlink")])
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if isCancelled?() == true {
                throw CancellationError()
            }
            let shouldContinue: Bool = try autoreleasepool {
                guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else {
                    return false
                }
                hasher.update(data: data)
                return true
            }
            if !shouldContinue { break }
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 快速首尾采样指纹：先读头 64KB + 尾 64KB + 文件大小，避免对无碰撞大文件全量读盘
    public static func quickFingerprint(url: URL, fileSize: Int64) throws -> String {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(url) {
            throw NSError(domain: "PrismHashEngine", code: 12, userInfo: [NSLocalizedDescriptionKey: L("跳过尚未下载到本地的 iCloud 占位文件：\(url.lastPathComponent)", "Skipped cloud-only iCloud placeholder file: \(url.lastPathComponent)")])
        }
        let sampleSize = 64 * 1024
        if fileSize <= Int64(sampleSize * 2) {
            return try sha256Stream(url: url, chunkSize: sampleSize)
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: L("无法打开文件进行哈希校验", "Failed to open file for hashing")])
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw NSError(domain: "com.nickel9740.prism.hash", code: 400, userInfo: [NSLocalizedDescriptionKey: L("拒绝哈希非常规文件或符号链接", "Refused to hash non-regular file or symlink")])
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var hasher = SHA256()
        var sizeLE = fileSize.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }

        if let head = try handle.read(upToCount: sampleSize) {
            hasher.update(data: head)
        }
        try handle.seek(toOffset: UInt64(fileSize - Int64(sampleSize)))
        if let tail = try handle.read(upToCount: sampleSize) {
            hasher.update(data: tail)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 扫描指定目录下的重复文件（三级过滤：size -> quickFingerprint -> 完整 SHA-256）
    public static func findDuplicates(
        in rootURL: URL,
        minimumSize: Int64 = 1,
        progress: ((Int) -> Void)? = nil
    ) -> [DuplicateGroup] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else {
            return []
        }

        var bySize: [Int64: [URL]] = [:]
        var scanned = 0
        for case let fileURL as URL in enumerator {
            // 严禁读取仅云端占位文件（SF_DATALESS），防止去重扫描把几十 GB 云盘拖回本地
            if CloudGuard.isDatalessOrSymlinkTargetDataless(fileURL) { continue }
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  Int64(size) >= minimumSize else { continue }
            bySize[Int64(size), default: []].append(fileURL)
            scanned += 1
            if scanned % 200 == 0 { progress?(scanned) }
        }

        var duplicateGroups: [DuplicateGroup] = []
        for (size, urls) in bySize where urls.count > 1 {
            var byQuick: [String: [URL]] = [:]
            for url in urls {
                if let fp = try? quickFingerprint(url: url, fileSize: size) {
                    byQuick[fp, default: []].append(url)
                }
            }
            for (_, candidates) in byQuick where candidates.count > 1 {
                var byFullHash: [String: [URL]] = [:]
                for url in candidates {
                    if let full = try? sha256Stream(url: url) {
                        byFullHash[full, default: []].append(url)
                    }
                }
                for (sha, dupes) in byFullHash where dupes.count > 1 {
                    duplicateGroups.append(DuplicateGroup(
                        id: sha,
                        sha256: sha,
                        fileSize: size,
                        urls: dupes.sorted { $0.path < $1.path }
                    ))
                }
            }
        }

        return duplicateGroups.sorted { $0.wastedBytes > $1.wastedBytes }
    }
}
