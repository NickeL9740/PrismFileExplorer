import Foundation
import Darwin
import os

/// 网络挂载卷防护策略（用于避免 SMB/NFS/AFP/WebDAV 挂载点触发 Finder 式彩虹球卡顿与 Error -36）
public struct NetworkVolumePolicy: Sendable, Equatable {
    public var skipDeepThumbnails: Bool
    public var skipXattrAndSpotlightComments: Bool
    public var skipGitStatusScan: Bool
    public var skipAutoFolderSize: Bool
    public var stripAppleDoubleOnTransfer: Bool
    public var operationTimeoutSeconds: TimeInterval

    public init(
        skipDeepThumbnails: Bool = true,
        skipXattrAndSpotlightComments: Bool = true,
        skipGitStatusScan: Bool = true,
        skipAutoFolderSize: Bool = true,
        stripAppleDoubleOnTransfer: Bool = true,
        operationTimeoutSeconds: TimeInterval = 12.0
    ) {
        self.skipDeepThumbnails = skipDeepThumbnails
        self.skipXattrAndSpotlightComments = skipXattrAndSpotlightComments
        self.skipGitStatusScan = skipGitStatusScan
        self.skipAutoFolderSize = skipAutoFolderSize
        self.stripAppleDoubleOnTransfer = stripAppleDoubleOnTransfer
        self.operationTimeoutSeconds = operationTimeoutSeconds
    }

    public static let defaultFastPath = NetworkVolumePolicy()
    public static let localFullFeatures = NetworkVolumePolicy(
        skipDeepThumbnails: false,
        skipXattrAndSpotlightComments: false,
        skipGitStatusScan: false,
        skipAutoFolderSize: false,
        stripAppleDoubleOnTransfer: false,
        operationTimeoutSeconds: 30.0
    )
}

/// 单个路径对应的卷类型探测结果
public struct NetworkVolumeInfo: Sendable, Equatable {
    public let isNetworkVolume: Bool
    public let fsTypeName: String
    public let mountPoint: String

    public init(isNetworkVolume: Bool, fsTypeName: String, mountPoint: String) {
        self.isNetworkVolume = isNetworkVolume
        self.fsTypeName = fsTypeName
        self.mountPoint = mountPoint
    }
}

/// 基于 POSIX `statfs` + 30 秒 TTL 缓存的网络卷零卡死守卫（热路径 0 系统调用开销）
public final class NetworkVolumeGuard: @unchecked Sendable {
    public static let shared = NetworkVolumeGuard()

    private static let networkFSTypes: Set<String> = [
        "smbfs", "nfs", "webdav", "afpfs", "osxfuse", "macfuse", "cifs", "ftp"
    ]

    private struct CacheEntry {
        let info: NetworkVolumeInfo
        let expiresAt: TimeInterval
    }

    private struct State {
        var cacheByPrefix: [String: CacheEntry] = [:]
        var allowPreviewMounts: Set<String> = []
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let ttlSeconds: TimeInterval

    public init(ttlSeconds: TimeInterval = 30.0) {
        self.ttlSeconds = ttlSeconds
    }

    /// 探测路径是否位于网络卷（带 30s TTL 挂载点前缀缓存）
    public func inspect(_ url: URL) -> NetworkVolumeInfo {
        let path = url.standardizedFileURL.path
        let now = Date.timeIntervalSinceReferenceDate

        // 先查挂载点前缀缓存（按最长前缀命中，热路径 0 syscall）
        let cached: NetworkVolumeInfo? = stateLock.withLock { state in
            var bestMatch: (len: Int, entry: CacheEntry)?
            for (mountKey, entry) in state.cacheByPrefix {
                guard entry.expiresAt > now else { continue }
                if mountKey == "/" {
                    if bestMatch == nil { bestMatch = (1, entry) }
                } else if path == mountKey || path.hasPrefix(mountKey + "/") {
                    if mountKey.count > (bestMatch?.len ?? 0) {
                        bestMatch = (mountKey.count, entry)
                    }
                }
            }
            return bestMatch?.entry.info
        }
        if let cached {
            return cached
        }

        let probed = Self.probeStatFS(path: path)
        let cacheKey = probed.mountPoint.isEmpty ? path : probed.mountPoint
        stateLock.withLock { state in
            if state.cacheByPrefix.count > 128 {
                state.cacheByPrefix = state.cacheByPrefix.filter { $0.value.expiresAt > now }
            }
            state.cacheByPrefix[cacheKey] = CacheEntry(info: probed, expiresAt: now + ttlSeconds)
        }
        return probed
    }

    /// 快捷判断是否为网络挂载卷
    public func isNetworkVolume(_ url: URL) -> Bool {
        inspect(url).isNetworkVolume
    }

    /// 获取该路径生效的策略（考虑用户是否针对该挂载点临时允许预览）
    public func policy(for url: URL) -> NetworkVolumePolicy {
        let info = inspect(url)
        guard info.isNetworkVolume else { return .localFullFeatures }
        var p = NetworkVolumePolicy.defaultFastPath
        let allowPreview = stateLock.withLock { $0.allowPreviewMounts.contains(info.mountPoint) }
        if allowPreview {
            p.skipDeepThumbnails = false
        }
        return p
    }

    /// 切换某个网络挂载点当前会话是否允许按需缩略图预览
    public func setAllowPreview(_ allow: Bool, forMountPoint mountPoint: String) {
        stateLock.withLock { state in
            if allow {
                state.allowPreviewMounts.insert(mountPoint)
            } else {
                state.allowPreviewMounts.remove(mountPoint)
            }
        }
    }

    public func isPreviewAllowed(forMountPoint mountPoint: String) -> Bool {
        stateLock.withLock { $0.allowPreviewMounts.contains(mountPoint) }
    }

    /// 清空 TTL 缓存（挂载/卸载卷后可调用）
    public func invalidateCache() {
        stateLock.withLock { $0.cacheByPrefix.removeAll() }
    }

    /// 注入模拟卷信息（仅供自动化单测验证 TTL 缓存与策略推导）
    public func injectForTesting(mountPoint: String, fsTypeName: String, isNetworkVolume: Bool) {
        let info = NetworkVolumeInfo(isNetworkVolume: isNetworkVolume, fsTypeName: fsTypeName, mountPoint: mountPoint)
        let exp = Date.timeIntervalSinceReferenceDate + ttlSeconds
        stateLock.withLock { $0.cacheByPrefix[mountPoint] = CacheEntry(info: info, expiresAt: exp) }
    }

    /// 判断文件名是否属于易在 SMB/NFS 上引发污染或 Error -36 的 macOS AppleDouble / 垃圾文件
    public static func isAppleDoubleOrMacJunkName(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._")
    }

    /// 纯数据清洁拷贝到网络卷：跳过 .DS_Store 与 ._*，且使用 COPYFILE_DATA 避免 xattr 写入触发 EOPNOTSUPP / Error -36
    public static func cleanCopyToNetworkVolume(from source: URL, to destination: URL) throws {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(source) {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN), userInfo: [
                NSLocalizedDescriptionKey: L(
                    "「\(source.lastPathComponent)」是仅在云端的 iCloud 占位文件，已拦截以防自动下载，请先在本地下载后再传输到网络卷。",
                    "\"\(source.lastPathComponent)\" is a cloud-only iCloud placeholder. Download it locally before copying to a network volume."
                )
            ])
        }
        let fm = FileManager.default
        var st = stat()
        guard lstat(source.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: L("无法访问源文件：\(source.lastPathComponent)", "Cannot access source file: \(source.lastPathComponent)")
            ])
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            let linkDest = try fm.destinationOfSymbolicLink(atPath: source.path)
            try fm.createSymbolicLink(atPath: destination.path, withDestinationPath: linkDest)
            return
        }

        if fileType == S_IFDIR {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            let entries = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: [])
            for child in entries {
                let name = child.lastPathComponent
                if isAppleDoubleOrMacJunkName(name) { continue }
                try cleanCopyToNetworkVolume(from: child, to: destination.appendingPathComponent(name))
            }
            return
        }

        // 常规文件：仅拷贝纯文件内容与基本时间/权限（刻意跳过 COPYFILE_XATTR，根治 NAS Error -36）
        let rc = copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_STAT))
        if rc != 0 {
            let errCode = errno
            // 回退至纯字节流写入（兼容部分不允许 utimes/chmod 的 SMB 共享）
            let inHandle = try FileHandle(forReadingFrom: source)
            defer { try? inHandle.close() }
            if !fm.createFile(atPath: destination.path, contents: nil) {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errCode), userInfo: [
                    NSLocalizedDescriptionKey: L("无法在网络卷创建目标文件：\(destination.lastPathComponent)", "Cannot create destination file on network volume: \(destination.lastPathComponent)")
                ])
            }
            let outHandle = try FileHandle(forWritingTo: destination)
            defer { try? outHandle.close() }
            while true {
                let chunk = try inHandle.read(upToCount: 512 * 1024) ?? Data()
                if chunk.isEmpty { break }
                try outHandle.write(contentsOf: chunk)
            }
        }
    }

    private static func probeStatFS(path: String) -> NetworkVolumeInfo {
        var buf = statfs()
        // 若目标路径尚不存在（例如即将写入的新文件），向上回退到存在的父目录
        var probePath = path
        if statfs(probePath, &buf) != 0 {
            var parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
            while parent.count > 1 && statfs(parent, &buf) != 0 {
                let next = URL(fileURLWithPath: parent).deletingLastPathComponent().path
                if next == parent { break }
                parent = next
            }
            if statfs(parent, &buf) != 0 {
                return NetworkVolumeInfo(isNetworkVolume: false, fsTypeName: "", mountPoint: "")
            }
            probePath = parent
        }
        _ = probePath

        let fsType = withUnsafePointer(to: &buf.f_fstypename) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) {
                String(cString: $0).lowercased()
            }
        }
        let mountPoint = withUnsafePointer(to: &buf.f_mntonname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        let isNonLocal = (buf.f_flags & UInt32(MNT_LOCAL)) == 0
        let isNetFS = networkFSTypes.contains(fsType)
        return NetworkVolumeInfo(
            isNetworkVolume: isNonLocal || isNetFS,
            fsTypeName: fsType,
            mountPoint: mountPoint
        )
    }
}
