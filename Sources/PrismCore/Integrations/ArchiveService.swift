import Foundation
import CryptoKit

public struct ArchiveEntry: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let modificationDate: Date?
    public let isEncrypted: Bool
    public let isSymlink: Bool

    public init(path: String, name: String, isDirectory: Bool, size: Int64, modificationDate: Date?, isEncrypted: Bool = false, isSymlink: Bool = false) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modificationDate = modificationDate
        self.isEncrypted = isEncrypted
        self.isSymlink = isSymlink
    }
}

public struct ArchiveFolderListResult: Sendable {
    public let items: [FileItem]
    public let requiresPassword: Bool
    public let errorMessage: String?

    public init(items: [FileItem], requiresPassword: Bool = false, errorMessage: String? = nil) {
        self.items = items
        self.requiresPassword = requiresPassword
        self.errorMessage = errorMessage
    }
}

/// 会话级内存压缩包密码缓存（不落盘，应用退出即清空）
public final class ArchivePasswordStore: @unchecked Sendable {
    public static let shared = ArchivePasswordStore()
    private let lock = NSLock()
    private var passwords: [String: String] = [:]

    private init() {}

    public func password(for archiveURL: URL) -> String? {
        lock.lock(); defer { lock.unlock() }
        return passwords[archiveURL.standardizedFileURL.path]
    }

    public func setPassword(_ password: String?, for archiveURL: URL) {
        lock.lock(); defer { lock.unlock() }
        let key = archiveURL.standardizedFileURL.path
        if let password, !password.isEmpty {
            passwords[key] = password
        } else {
            passwords.removeValue(forKey: key)
        }
    }
}

/// 压缩包免解压虚拟浏览、漫画/媒体阅读器按页提取与干净解压服务（支持 ZIP / CBZ / 7z / RAR / TAR / GZ / XZ 及加密包密码输入）
public enum ArchiveService {
    public static let maxExtractTotalBytes: Int64 = 50_000_000_000 // 50 GB 硬上限
    public static let maxExpansionRatio: Int64 = 100
    public static let minBombCheckBytes: Int64 = 512 * 1024 * 1024 // 512 MB 以上才校验膨胀比

    public static let readerImageExtensions: Set<String> = [
        "webp", "png", "jpg", "jpeg", "gif", "apng", "heic", "heif", "bmp", "tiff", "tif", "avif"
    ]
    public static let readerVideoExtensions: Set<String> = [
        "webm", "mp4", "mov", "m4v", "mkv"
    ]
    public static var allReaderMediaExtensions: Set<String> {
        readerImageExtensions.union(readerVideoExtensions)
    }

    private static func isPasswordErrorText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("wrong password")
            || lower.contains("can not open encrypted archive")
            || lower.contains("incorrect password")
            || lower.contains("enter password")
            || lower.contains("password required")
            || lower.contains("encrypted file")
    }

    /// 密码参数构造：空密码传 `-p-` 禁交互提示；非空密码注记：macOS `unzip`/`unar`/`7zz` CLI 缺乏统一无 argv 的密码 fd 通道，
    /// 仅在确实提供非空密码时以单次子进程最小暴露窗口传递（`unar` 对 `-` 开头密码已跳过直走 `7z -p<pwd>`）
    private static func sevenZipPasswordArg(_ password: String) -> String {
        return password.isEmpty ? "-p-" : "-p\(password)"
    }

    /// 阻止 `7z` 将 `@file` 误解析为 listfile 或将 `-opt` 误解析为选项
    private static func isSafeSevenZipMemberArg(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("@") && !path.hasPrefix("-")
    }

    /// 转义 unzip 路径参数中的通配符字符，防止 `[` / `*` / `?` 触发非预期通配展开
    private static func escapeUnzipGlob(_ path: String) -> String {
        var out = ""
        out.reserveCapacity(path.count + 8)
        for ch in path {
            switch ch {
            case "[", "]", "*", "?":
                out.append("[")
                out.append(ch)
                out.append("]")
            default:
                out.append(ch)
            }
        }
        return out
    }

    /// 获取文件 inode/尺寸/修改时间指纹，用于阻断预检与解压之间的 TOCTOU 替换
    private struct FileFingerprint: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private static func fileFingerprint(for url: URL) -> FileFingerprint? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FileFingerprint(
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    private static func isMetadataNoiseEntry(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed == "__MACOSX" || trimmed.hasPrefix("__MACOSX/") { return true }
        let last = (trimmed as NSString).lastPathComponent
        return last == ".DS_Store"
    }

    public static func listEntriesDetailed(archiveURL: URL, password: String? = nil) -> (entries: [ArchiveEntry], requiresPassword: Bool, error: String?) {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(archiveURL) {
            return ([], false, L("云端占位压缩包尚未下载到本地，已跳过读取以防触发下载", "Cloud placeholder archive is not downloaded locally; skipped to avoid triggering download"))
        }
        let effectivePassword = password ?? ArchivePasswordStore.shared.password(for: archiveURL)
        let ext = archiveURL.pathExtension.lowercased()
        let isTarFamily = isTarFamilyArchive(archiveURL)
        var lastError: String? = nil

        // 对于 .tar / .tar.gz / .tgz 等归档优先用 tar 列出内层全部条目（7z 仅能看到单层 .tar）
        if isTarFamily, let tar = ToolLocator.tarPath {
            let res = listWithTarDetailed(executable: tar, archiveURL: archiveURL)
            if !res.entries.isEmpty || res.error != nil {
                return res
            }
        }
        if let sevenZ = ToolLocator.sevenZipPath {
            let res = listWith7zDetailed(executable: sevenZ, archiveURL: archiveURL, password: effectivePassword)
            if !res.entries.isEmpty || res.requiresPassword {
                return res
            }
            lastError = res.error
        }
        // 将 .prismaddon 纳入 ZIP 格式预检，且无 7z 时必须以完整元数据模式校验，失败即 fail-closed
        if ext == "zip" || ext == "cbz" || ext == "prismaddon", let unzip = ToolLocator.unzipPath {
            let res = listWithUnzipDetailed(executable: unzip, archiveURL: archiveURL)
            if !res.entries.isEmpty || res.requiresPassword || res.error != nil {
                return res
            }
            lastError = res.error ?? lastError
        }
        if ["tar", "gz", "tgz", "bz2", "xz"].contains(ext), let tar = ToolLocator.tarPath {
            let res = listWithTarDetailed(executable: tar, archiveURL: archiveURL)
            if !res.entries.isEmpty || res.error != nil {
                return res
            }
            lastError = res.error ?? lastError
        }
        return ([], false, lastError ?? L("无法读取或校验该压缩包格式（.\(ext)）", "Unable to read or verify archive format (.\(ext))"))
    }

    public static func listEntries(archiveURL: URL, password: String? = nil) -> [ArchiveEntry] {
        listEntriesDetailed(archiveURL: archiveURL, password: password).entries
    }

    /// 列出压缩包内所有适合阅读器浏览的图片/动图/视频条目（按自然数字顺序排序：1, 2, ..., 10）
    public static func listMediaEntries(archiveURL: URL, password: String? = nil) -> [ArchiveEntry] {
        let all = listEntries(archiveURL: archiveURL, password: password)
        let media = all.filter { entry in
            guard !entry.isDirectory, !entry.isSymlink, !isMetadataNoiseEntry(entry.path) else { return false }
            let ext = (entry.name as NSString).pathExtension.lowercased()
            return allReaderMediaExtensions.contains(ext)
        }
        return media.sorted { lhs, rhs in
            lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
    }

    /// 列出普通文件夹内所有适合漫画/图集阅读器浏览的图片/动图/视频条目（支持防软链环递归、云占位零下载守卫与自然排序）
    public static func listFolderMediaEntries(
        folderURL: URL,
        includeSubfolders: Bool = true,
        maxDepth: Int = 3,
        maxEntries: Int = 10_000
    ) -> [ArchiveEntry] {
        let fm = FileManager.default
        let allowed = allReaderMediaExtensions
        let basePath = folderURL.standardizedFileURL.path
        guard !CloudGuard.isDatalessOrSymlinkTargetDataless(folderURL) else { return [] }

        struct DirIdentity: Hashable {
            let dev: dev_t
            let ino: ino_t
        }
        var visitedDirs = Set<DirIdentity>()
        var rootStat = stat()
        if lstat(basePath, &rootStat) == 0 {
            visitedDirs.insert(DirIdentity(dev: rootStat.st_dev, ino: rootStat.st_ino))
        }

        var collected: [ArchiveEntry] = []

        func scan(dir: URL, relativePrefix: String, depth: Int) {
            guard collected.count < maxEntries else { return }
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            let sortedItems = items.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            var subDirs: [(URL, String)] = []

            for itemURL in sortedItems {
                if collected.count >= maxEntries { return }
                if CloudGuard.isDatalessOrSymlinkTargetDataless(itemURL) { continue }
                let vals = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                let isDir = vals?.isDirectory == true
                let isSymlink = vals?.isSymbolicLink == true
                let rel = relativePrefix.isEmpty ? itemURL.lastPathComponent : "\(relativePrefix)/\(itemURL.lastPathComponent)"
                if isDir {
                    // 仅递归真实子目录，避免符号链接目录循环或越界扫描
                    guard includeSubfolders, !isSymlink, depth < maxDepth else { continue }
                    var st = stat()
                    guard lstat(itemURL.path, &st) == 0 else { continue }
                    let ident = DirIdentity(dev: st.st_dev, ino: st.st_ino)
                    guard visitedDirs.insert(ident).inserted else { continue }
                    subDirs.append((itemURL, rel))
                    continue
                }
                let ext = itemURL.pathExtension.lowercased()
                guard allowed.contains(ext) else { continue }
                collected.append(ArchiveEntry(
                    path: rel,
                    name: itemURL.lastPathComponent,
                    isDirectory: false,
                    size: Int64(vals?.fileSize ?? 0),
                    modificationDate: vals?.contentModificationDate
                ))
            }

            for (subURL, subRel) in subDirs {
                if collected.count >= maxEntries { return }
                scan(dir: subURL, relativePrefix: subRel, depth: depth + 1)
            }
        }

        scan(dir: folderURL, relativePrefix: "", depth: 0)
        return collected.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// 严格校验相对路径是否落在指定根目录内（阻断 Zip Slip `../`、绝对路径、反斜杠及空字节穿越）
    public static func validatedContainedURL(base: URL, relativePath: String) -> URL? {
        guard !relativePath.isEmpty, !relativePath.contains("\0") else { return nil }
        let normalized = relativePath.replacingOccurrences(of: "\\", with: "/")
        if normalized.hasPrefix("/") { return nil }
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: false)
        for seg in segments {
            if seg == ".." { return nil }
        }
        let baseStd = base.standardizedFileURL
        let basePrefix = baseStd.path.hasSuffix("/") ? baseStd.path : baseStd.path + "/"
        let candidate = baseStd.appendingPathComponent(normalized).standardizedFileURL
        guard candidate.path == baseStd.path || candidate.path.hasPrefix(basePrefix) else {
            return nil
        }
        return candidate
    }

    /// 解压前预检压缩包内所有条目路径、符号链接与解压膨胀上限
    /// 复用已列出的条目列表执行 Zip Slip / 软链 / 50GB 上限 / 膨胀比安全校验（避免重复启动外部列目录进程）
    public static func validateArchiveEntriesContainNoTraversal(entries: [ArchiveEntry], archiveURL: URL) -> (safe: Bool, offendingPath: String?) {
        let virtualRoot = URL(fileURLWithPath: "/prism-archive-root", isDirectory: true)
        var totalSize: Int64 = 0
        for entry in entries {
            if entry.isSymlink {
                return (false, L("包含符号链接或特殊条目：\(entry.path)", "Contains symlink or special entry: \(entry.path)"))
            }
            if validatedContainedURL(base: virtualRoot, relativePath: entry.path) == nil {
                return (false, entry.path)
            }
            if entry.size > 0 {
                let (sum, overflow) = totalSize.addingReportingOverflow(entry.size)
                if overflow || sum > maxExtractTotalBytes {
                    return (false, L("解压总体积超过 50 GB 安全上限", "Extracted total size exceeds 50 GB safety limit"))
                }
                totalSize = sum
            }
        }
        if totalSize > minBombCheckBytes,
           let attrs = try? FileManager.default.attributesOfItem(atPath: archiveURL.path),
           let archiveBytes = (attrs[.size] as? NSNumber)?.int64Value,
           archiveBytes > 0,
           totalSize / archiveBytes > maxExpansionRatio {
            return (false, L("检测到异常解压膨胀比（>\(maxExpansionRatio):1），已安全拦截", "Abnormal expansion ratio (>\(maxExpansionRatio):1) blocked"))
        }
        return (true, nil)
    }

    private struct ArchivePrecheckCacheKey: Hashable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let fileSize: Int64
        let passwordDigest: String
    }

    private struct ArchivePrecheckCacheValue {
        let safe: Bool
        let offendingPath: String?
        let cachedAt: Date
    }

    private static let precheckCacheLock = NSLock()
    private static var precheckCache: [ArchivePrecheckCacheKey: ArchivePrecheckCacheValue] = [:]

    public static func clearPrecheckCache() {
        precheckCacheLock.lock()
        precheckCache.removeAll()
        precheckCacheLock.unlock()
    }

    /// 基于 POSIX `(path, st_dev, st_ino, tv_sec, tv_nsec, st_size, passwordDigest)` 无损指纹缓存安全预检，杜绝纳秒截断与同尺寸/同秒替换绕过
    public static func validateArchiveEntriesContainNoTraversalCached(
        archiveURL: URL,
        password: String? = nil
    ) -> (safe: Bool, offendingPath: String?, cacheHit: Bool) {
        let stdPath = archiveURL.standardizedFileURL.path
        let fp = fileFingerprint(for: archiveURL)
        let pwdDigest: String
        if let password, !password.isEmpty {
            let digest = SHA256.hash(data: Data(password.utf8))
            pwdDigest = digest.map { String(format: "%02x", $0) }.joined()
        } else {
            pwdDigest = ""
        }
        let cacheKey: ArchivePrecheckCacheKey? = fp.map {
            ArchivePrecheckCacheKey(
                path: stdPath,
                dev: $0.dev,
                ino: $0.ino,
                mtimeSec: $0.mtimeSec,
                mtimeNsec: $0.mtimeNsec,
                fileSize: Int64($0.size),
                passwordDigest: pwdDigest
            )
        }

        if let key = cacheKey {
            precheckCacheLock.lock()
            let cached = precheckCache[key]
            precheckCacheLock.unlock()
            if let cached {
                return (cached.safe, cached.offendingPath, true)
            }
        }

        let res = validateArchiveEntriesContainNoTraversal(archiveURL: archiveURL, password: password)
        if let key = cacheKey {
            precheckCacheLock.lock()
            if precheckCache.count >= 64 {
                if let oldestKey = precheckCache.min(by: { $0.value.cachedAt < $1.value.cachedAt })?.key {
                    precheckCache.removeValue(forKey: oldestKey)
                }
            }
            precheckCache[key] = ArchivePrecheckCacheValue(safe: res.safe, offendingPath: res.offendingPath, cachedAt: Date())
            precheckCacheLock.unlock()
        }
        return (res.safe, res.offendingPath, false)
    }

    public static func validateArchiveEntriesContainNoTraversal(archiveURL: URL, password: String? = nil) -> (safe: Bool, offendingPath: String?) {
        let detailed = listEntriesDetailed(archiveURL: archiveURL, password: password)
        if detailed.requiresPassword {
            return (false, L("需要正确密码后方可校验压缩包条目", "Password required before validating archive entries"))
        }
        if let err = detailed.error {
            return (false, L("压缩包安全预检失败：\(err)", "Archive precheck failed: \(err)"))
        }
        if (password ?? "").isEmpty && detailed.entries.contains(where: \.isEncrypted) {
            return (false, L("压缩包包含加密条目，需要提供密码后方可校验", "Archive contains encrypted entries; password required before validation"))
        }
        return validateArchiveEntriesContainNoTraversal(entries: detailed.entries, archiveURL: archiveURL)
    }

    /// 清理落盘后指向目标目录之外的符号链接（使用 lstat + readlink，同时捕获悬空逃逸软链）
    public static func stripEscapingSymlinks(in root: URL) {
        let fm = FileManager.default
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else { return }
        var toRemove: [URL] = []
        for case let itemURL as URL in enumerator {
            var st = stat()
            guard lstat(itemURL.path, &st) == 0 else { continue }
            if (st.st_mode & S_IFMT) == S_IFLNK {
                // 使用 readlink 读取原始目标，避免 resolvingSymlinksInPath 对悬空软链失效
                var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let len = readlink(itemURL.path, &buf, Int(PATH_MAX))
                if len <= 0 {
                    toRemove.append(itemURL)
                    continue
                }
                let rawTarget = String(cString: buf)
                let parentDir = itemURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                let candidateURL: URL
                if rawTarget.hasPrefix("/") {
                    candidateURL = URL(fileURLWithPath: rawTarget).standardizedFileURL
                } else {
                    candidateURL = parentDir.appendingPathComponent(rawTarget).standardizedFileURL
                }
                let resolvedTarget = candidateURL.resolvingSymlinksInPath().standardizedFileURL
                let candidateInside = candidateURL.path == resolvedRoot.path || candidateURL.path.hasPrefix(rootPrefix)
                let resolvedInside = resolvedTarget.path == resolvedRoot.path || resolvedTarget.path.hasPrefix(rootPrefix)
                if !candidateInside || !resolvedInside {
                    toRemove.append(itemURL)
                }
            }
        }
        for bad in toRemove {
            try? fm.removeItem(at: bad)
        }
    }

    /// 按需提取单页到阅读器专属滑动窗口缓存目录（已存在则零开销复用）
    public static func extractEntryForReader(archiveURL: URL, innerPath: String, cacheRoot: URL, password: String? = nil, cancelToken: ToolLocator.ProcessCancelToken? = nil) -> URL? {
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        guard let expected = validatedContainedURL(base: cacheRoot, relativePath: innerPath) else {
            return nil
        }
        let resolvedRoot = cacheRoot.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        func isSafeOnDisk(_ url: URL) -> Bool {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            return resolved.path == resolvedRoot.path || resolved.path.hasPrefix(rootPrefix)
        }

        if isSafeOnDisk(expected) {
            return expected
        }
        let pwd = password ?? ArchivePasswordStore.shared.password(for: archiveURL) ?? ""
        let precheck = validateArchiveEntriesContainNoTraversalCached(archiveURL: archiveURL, password: pwd)
        guard precheck.safe else { return nil }

        if let sevenZ = ToolLocator.sevenZipPath, isSafeSevenZipMemberArg(innerPath) {
            let res = ToolLocator.run(
                executable: sevenZ,
                arguments: ["x", "-y", "-spd", sevenZipPasswordArg(pwd), "-o\(cacheRoot.path)", "--", archiveURL.path, innerPath],
                timeoutSeconds: 20.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: cacheRoot)
                if isSafeOnDisk(expected) { return expected }
            }
        }

        if let unzip = ToolLocator.unzipPath {
            var args = ["-o", "-q"]
            if !pwd.isEmpty { args += ["-P", pwd] }
            args += ["-d", cacheRoot.path, "--", archiveURL.path, escapeUnzipGlob(innerPath)]
            let res = ToolLocator.run(
                executable: unzip,
                arguments: args,
                timeoutSeconds: 20.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: cacheRoot)
                if isSafeOnDisk(expected) { return expected }
            }
        }

        if let tar = ToolLocator.tarPath {
            let res = ToolLocator.run(
                executable: tar,
                arguments: ["--no-same-owner", "-xf", archiveURL.path, "-C", cacheRoot.path, "--", innerPath],
                timeoutSeconds: 20.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: cacheRoot)
                if isSafeOnDisk(expected) { return expected }
            }
        }
        return nil
    }

    /// 批量单次提取多个条目到指定缓存目录（单次路径穿越校验 + 单次 7z/unzip 子进程调用，杜绝缩略图子进程风暴）
    public static func extractEntriesBatch(
        archiveURL: URL,
        innerPaths: [String],
        cacheRoot: URL,
        password: String? = nil,
        cancelToken: ToolLocator.ProcessCancelToken? = nil
    ) -> [String: URL] {
        guard !innerPaths.isEmpty, !CloudGuard.isDatalessOrSymlinkTargetDataless(archiveURL) else { return [:] }
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        let resolvedRoot = cacheRoot.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"

        func isSafeOnDisk(_ url: URL) -> Bool {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            return resolved.path == resolvedRoot.path || resolved.path.hasPrefix(rootPrefix)
        }

        var expectedMap: [String: URL] = [:]
        var result: [String: URL] = [:]
        var missingPaths: [String] = []
        for path in innerPaths {
            guard let expected = validatedContainedURL(base: cacheRoot, relativePath: path) else { continue }
            expectedMap[path] = expected
            if isSafeOnDisk(expected) {
                result[path] = expected
            } else {
                missingPaths.append(path)
            }
        }
        if missingPaths.isEmpty { return result }

        let pwd = password ?? ArchivePasswordStore.shared.password(for: archiveURL) ?? ""
        let precheck = validateArchiveEntriesContainNoTraversalCached(archiveURL: archiveURL, password: pwd)
        guard precheck.safe else { return [:] }

        var extractedAny = false
        if let sevenZ = ToolLocator.sevenZipPath, missingPaths.allSatisfy(isSafeSevenZipMemberArg) {
            var args = ["x", "-y", "-spd", sevenZipPasswordArg(pwd), "-o\(cacheRoot.path)", "--", archiveURL.path]
            args.append(contentsOf: missingPaths)
            let res = ToolLocator.run(
                executable: sevenZ,
                arguments: args,
                timeoutSeconds: 20.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: cacheRoot)
                extractedAny = true
            }
        }
        if !extractedAny, let unzip = ToolLocator.unzipPath {
            var args = ["-o", "-q"]
            if !pwd.isEmpty { args += ["-P", pwd] }
            args += ["-d", cacheRoot.path, "--", archiveURL.path]
            args.append(contentsOf: missingPaths.map { escapeUnzipGlob($0) })
            let res = ToolLocator.run(
                executable: unzip,
                arguments: args,
                timeoutSeconds: 20.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: cacheRoot)
                extractedAny = true
            }
        }
        if !extractedAny, let tar = ToolLocator.tarPath {
            var args = ["--no-same-owner", "-xf", archiveURL.path, "-C", cacheRoot.path, "--"]
            args.append(contentsOf: missingPaths)
            let res = ToolLocator.run(
                executable: tar,
                arguments: args,
                timeoutSeconds: 20.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: cacheRoot)
            }
        }

        for path in missingPaths {
            if let expected = expectedMap[path], isSafeOnDisk(expected) {
                result[path] = expected
            }
        }
        return result
    }

    /// 判断是否为 tar 或双层压缩 tar 归档（.tar / .tgz / .tar.gz / .tar.bz2 / .tbz2 / .tar.xz / .txz / .tar.zst）
    private static func isTarFamilyArchive(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        let lowerName = url.lastPathComponent.lowercased()
        return ["tar", "tgz", "tbz2", "txz"].contains(ext)
            || lowerName.hasSuffix(".tar.gz")
            || lowerName.hasSuffix(".tar.bz2")
            || lowerName.hasSuffix(".tar.xz")
            || lowerName.hasSuffix(".tar.zst")
    }

    /// 一次性将压缩包后台解压到会话临时目录（供虚拟目录全量缩略图预加载与阅读器零闪烁共享缓存）
    public static func extractAllForSession(archiveURL: URL, to destinationDir: URL, password: String? = nil, cancelToken: ToolLocator.ProcessCancelToken? = nil) -> Bool {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(archiveURL) { return false }
        try? FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let ext = archiveURL.pathExtension.lowercased()
        let isTarFamily = isTarFamilyArchive(archiveURL)
        let pwd = password ?? ArchivePasswordStore.shared.password(for: archiveURL) ?? ""
        let fpBefore = fileFingerprint(for: archiveURL)
        let precheck = validateArchiveEntriesContainNoTraversal(archiveURL: archiveURL, password: pwd)
        guard precheck.safe else { return false }
        guard fpBefore != nil && fileFingerprint(for: archiveURL) == fpBefore else { return false }

        // 对于 .tar / .tar.gz / .tgz / .tar.bz2 / .tar.xz 优先直走系统 tar 一次性解出内层文件，避免 7z 仅剥外层壳
        if isTarFamily, let tar = ToolLocator.tarPath {
            let res = ToolLocator.run(
                executable: tar,
                arguments: ["--no-same-owner", "-xf", archiveURL.path, "-C", destinationDir.path],
                timeoutSeconds: 180.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: destinationDir)
                return true
            }
            resetStagingDirectory(destinationDir)
        }

        if !isTarFamily, let sevenZ = ToolLocator.sevenZipPath {
            let res = ToolLocator.run(
                executable: sevenZ,
                arguments: ["x", "-y", sevenZipPasswordArg(pwd), "-xr!__MACOSX", "-xr!.DS_Store", "-o\(destinationDir.path)", "--", archiveURL.path],
                timeoutSeconds: 180.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: destinationDir)
                return true
            }
            resetStagingDirectory(destinationDir)
            if isPasswordErrorText(res.stderr) || isPasswordErrorText(res.stdout) {
                return false
            }
        }

        if (ext == "zip" || ext == "cbz"), let unzip = ToolLocator.unzipPath {
            var args = ["-o", "-q"]
            if !pwd.isEmpty { args += ["-P", pwd] }
            args += ["-d", destinationDir.path, "--", archiveURL.path, "-x", "__MACOSX/*", "*/.DS_Store"]
            let res = ToolLocator.run(
                executable: unzip,
                arguments: args,
                timeoutSeconds: 180.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: destinationDir)
                return true
            }
            resetStagingDirectory(destinationDir)
        }

        if !isTarFamily, ["tar", "gz", "tgz", "bz2", "xz"].contains(ext), let tar = ToolLocator.tarPath {
            let res = ToolLocator.run(
                executable: tar,
                arguments: ["--no-same-owner", "-xf", archiveURL.path, "-C", destinationDir.path],
                timeoutSeconds: 180.0,
                cancelToken: cancelToken
            )
            if res.succeeded {
                stripEscapingSymlinks(in: destinationDir)
                return true
            }
            resetStagingDirectory(destinationDir)
        }
        return false
    }

    public static func cleanReaderCache(cacheRoot: URL) {
        try? FileManager.default.removeItem(at: cacheRoot)
    }

    public static func cleanAllPreviewCaches() {
        let previewRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismArchivePreview", isDirectory: true)
        try? FileManager.default.removeItem(at: previewRoot)
    }

    private static func pruneOldPreviewCaches(keepLatest: Int = 20) {
        let fm = FileManager.default
        let previewRoot = fm.temporaryDirectory.appendingPathComponent("PrismArchivePreview", isDirectory: true)
        guard let children = try? fm.contentsOfDirectory(
            at: previewRoot,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), children.count > keepLatest else { return }
        let sorted = children.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for stale in sorted.dropFirst(keepLatest) {
            try? fm.removeItem(at: stale)
        }
    }

    public static func listFolderDetailed(archiveURL: URL, innerDirectory: String, password: String? = nil) -> ArchiveFolderListResult {
        let detailed = listEntriesDetailed(archiveURL: archiveURL, password: password)
        if detailed.requiresPassword {
            return ArchiveFolderListResult(items: [], requiresPassword: true, errorMessage: detailed.error ?? L("该压缩包已加密，请输入解压密码", "This archive is encrypted. Please enter the password."))
        }
        let all = detailed.entries.filter { !isMetadataNoiseEntry($0.path) }
        let prefix = innerDirectory.isEmpty ? "" : (innerDirectory.hasSuffix("/") ? innerDirectory : innerDirectory + "/")
        var seenDirs: Set<String> = []
        var items: [FileItem] = []

        for entry in all {
            guard entry.path.hasPrefix(prefix) else { continue }
            let remainder = String(entry.path.dropFirst(prefix.count))
            guard !remainder.isEmpty else { continue }

            let comps = remainder.split(separator: "/", omittingEmptySubsequences: true)
            guard let first = comps.first else { continue }
            let childName = String(first)

            if comps.count > 1 || entry.isDirectory {
                if !seenDirs.contains(childName) {
                    seenDirs.insert(childName)
                    let vPath = ArchiveVirtualPath(archiveURL: archiveURL, innerPath: prefix + childName)
                    items.append(FileItem(
                        url: archiveURL.appendingPathComponent(childName),
                        name: childName,
                        fileExtension: "",
                        isDirectory: true,
                        size: 0,
                        modificationDate: entry.modificationDate,
                        kindDescription: L("压缩包文件夹", "Archive Folder"),
                        archivePath: vPath
                    ))
                }
            } else {
                let ext = (childName as NSString).pathExtension
                let vPath = ArchiveVirtualPath(archiveURL: archiveURL, innerPath: entry.path)
                items.append(FileItem(
                    url: archiveURL.appendingPathComponent(childName),
                    name: childName,
                    fileExtension: ext,
                    isDirectory: false,
                    size: entry.size,
                    modificationDate: entry.modificationDate,
                    kindDescription: ext.isEmpty ? L("压缩包内文件", "Archived File") : L("\(ext.uppercased()) (压缩包内)", "\(ext.uppercased()) (In Archive)"),
                    archivePath: vPath
                ))
            }
        }
        let hasEncryptedEntries = all.contains(where: \.isEncrypted) && ArchivePasswordStore.shared.password(for: archiveURL) == nil
        return ArchiveFolderListResult(items: items, requiresPassword: hasEncryptedEntries && items.isEmpty, errorMessage: detailed.error)
    }

    public static func listFolder(archiveURL: URL, innerDirectory: String, password: String? = nil) -> [FileItem] {
        listFolderDetailed(archiveURL: archiveURL, innerDirectory: innerDirectory, password: password).items
    }

    /// 仅解压单个文件至临时预览目录（供空格键 QuickLook 即时预览）
    public static func extractSingleForPreview(archiveURL: URL, innerPath: String, password: String? = nil) -> URL? {
        pruneOldPreviewCaches()
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismArchivePreview", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return extractEntryForReader(archiveURL: archiveURL, innerPath: innerPath, cacheRoot: tmpRoot, password: password)
    }

    /// 计算压缩包去后缀后的干净目录名（兼容 .tar.gz / .tar.bz2 / .tar.xz / .tar.zst 双扩展名）
    public static func archiveStem(for archiveURL: URL) -> String {
        let name = archiveURL.lastPathComponent
        let lower = name.lowercased()
        for compound in [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst"] {
            if lower.hasSuffix(compound), name.count > compound.count {
                return String(name.dropLast(compound.count))
            }
        }
        let stem = archiveURL.deletingPathExtension().lastPathComponent
        return stem.isEmpty ? L("已解压", "Extracted") : stem
    }

    /// 判断压缩包解压到当前目录时是否应自动新建同名子目录防散落（>= 2 个顶层条目时自动套壳，单顶层目录时直接展开不套娃）
    public static func shouldCreateSubfolderForCleanExtract(entries: [ArchiveEntry]) -> (needsSubfolder: Bool, singleTopLevelName: String?) {
        var topLevelRoots: Set<String> = []
        for entry in entries {
            let trimmed = entry.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !trimmed.isEmpty else { continue }
            let first = String(trimmed.split(separator: "/").first ?? "")
            if first.isEmpty || first == "__MACOSX" || first == ".DS_Store" { continue }
            topLevelRoots.insert(first)
        }
        if topLevelRoots.count == 1, let only = topLevelRoots.first {
            return (false, only)
        }
        return (true, nil)
    }

    /// 仅在隔离暂存目录内递归清理 `__MACOSX` 与 `.DS_Store` 元数据垃圾（绝不触碰宿主父目录）
    private static func removeMetadataArtifacts(in stagingRoot: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: stagingRoot, includingPropertiesForKeys: nil, options: []) else { return }
        var garbage: [URL] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if name == "__MACOSX" || name == ".DS_Store" {
                garbage.append(url)
                if name == "__MACOSX" { enumerator.skipDescendants() }
            }
        }
        for g in garbage {
            try? fm.removeItem(at: g)
        }
    }

    /// 清空隔离暂存目录内容，防止失败后端回退时残留半成品
    private static func resetStagingDirectory(_ stagingDir: URL) {
        let fm = FileManager.default
        if let children = try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil) {
            for c in children { try? fm.removeItem(at: c) }
        }
    }

    /// 仅向全新的隔离暂存目录解压，并在暂存目录内完成元数据清理与逃逸软链剥离（绝不扫描或修改宿主父目录）
    private static func extractIntoIsolatedStaging(
        archiveURL: URL,
        stagingDir: URL,
        password pwd: String
    ) -> (Bool, String) {
        let ext = archiveURL.pathExtension.lowercased()
        let isTarFamily = isTarFamilyArchive(archiveURL)
        var lastError: String? = nil

        // 双层 tar 归档优先直走系统 tar 一次性解出内层真实文件，避免 7z 仅剥出外层 .tar
        if isTarFamily, let tar = ToolLocator.tarPath {
            let res = ToolLocator.run(
                executable: tar,
                arguments: ["--no-same-owner", "-xf", archiveURL.path, "-C", stagingDir.path],
                timeoutSeconds: 180.0
            )
            if res.succeeded {
                removeMetadataArtifacts(in: stagingDir)
                stripEscapingSymlinks(in: stagingDir)
                return (true, L("解压完成", "Extraction complete"))
            }
            resetStagingDirectory(stagingDir)
            if !res.stderr.isEmpty { lastError = res.stderr }
        }

        // unar 通道：自动识别中/日/韩旧编码防乱码；若密码以 `-` 开头则跳过 unar 直走 `7z -p<pwd>` 防选项注入
        if ["zip", "cbz", "rar", "cbr", "7z"].contains(ext), !pwd.hasPrefix("-"), let unar = ToolLocator.unarPath {
            var args = ["-force-overwrite", "-no-directory", "-output-directory", stagingDir.path]
            if !pwd.isEmpty { args += ["-password", pwd] }
            args += ["--", archiveURL.path]
            let res = ToolLocator.run(
                executable: unar,
                arguments: args,
                timeoutSeconds: 180.0
            )
            if res.succeeded {
                removeMetadataArtifacts(in: stagingDir)
                stripEscapingSymlinks(in: stagingDir)
                return (true, L("解压完成", "Extraction complete"))
            }
            resetStagingDirectory(stagingDir)
            if isPasswordErrorText(res.stderr) || isPasswordErrorText(res.stdout) {
                return (false, L("压缩包密码错误或需要密码", "Incorrect archive password or password required"))
            }
            if !res.stderr.isEmpty { lastError = res.stderr }
        }
        if !isTarFamily, let sevenZ = ToolLocator.sevenZipPath {
            let res = ToolLocator.run(
                executable: sevenZ,
                arguments: ["x", "-y", sevenZipPasswordArg(pwd), "-xr!__MACOSX", "-xr!.DS_Store", "-o\(stagingDir.path)", "--", archiveURL.path],
                timeoutSeconds: 180.0
            )
            if res.succeeded {
                removeMetadataArtifacts(in: stagingDir)
                stripEscapingSymlinks(in: stagingDir)
                return (true, L("解压完成", "Extraction complete"))
            }
            resetStagingDirectory(stagingDir)
            if isPasswordErrorText(res.stderr) || isPasswordErrorText(res.stdout) {
                return (false, L("压缩包密码错误或需要密码", "Incorrect archive password or password required"))
            }
            if !res.stderr.isEmpty { lastError = res.stderr }
        }
        if ["zip", "cbz", "prismaddon"].contains(ext), let unzip = ToolLocator.unzipPath {
            var args = ["-o", "-q"]
            if !pwd.isEmpty { args += ["-P", pwd] }
            args += ["-d", stagingDir.path, "--", archiveURL.path, "-x", "__MACOSX/*", "*/.DS_Store"]
            let res = ToolLocator.run(
                executable: unzip,
                arguments: args,
                timeoutSeconds: 180.0
            )
            if res.succeeded {
                removeMetadataArtifacts(in: stagingDir)
                stripEscapingSymlinks(in: stagingDir)
                return (true, L("解压完成", "Extraction complete"))
            }
            resetStagingDirectory(stagingDir)
            if isPasswordErrorText(res.stderr) || isPasswordErrorText(res.stdout) {
                return (false, L("压缩包密码错误或需要密码", "Incorrect archive password or password required"))
            }
            if !res.stderr.isEmpty { lastError = res.stderr }
        }
        if !isTarFamily, ["tar", "gz", "tgz", "bz2", "xz"].contains(ext), let tar = ToolLocator.tarPath {
            let res = ToolLocator.run(
                executable: tar,
                arguments: ["--no-same-owner", "-xf", archiveURL.path, "-C", stagingDir.path],
                timeoutSeconds: 180.0
            )
            if res.succeeded {
                removeMetadataArtifacts(in: stagingDir)
                stripEscapingSymlinks(in: stagingDir)
                return (true, L("解压完成", "Extraction complete"))
            }
            resetStagingDirectory(stagingDir)
            if !res.stderr.isEmpty { lastError = res.stderr }
        }
        return (false, lastError ?? L("未找到可用的解压工具", "No extraction tool available"))
    }

    /// 干净解压至独立目标目录（内置隔离暂存、Zip Slip、软链与膨胀比拦截，不扫描外部父目录）
    public static func extractClean(archiveURL: URL, to destinationDir: URL, password: String? = nil) -> (Bool, String) {
        if CloudGuard.isDatalessOrSymlinkTargetDataless(archiveURL) {
            return (false, L("云端占位压缩包尚未下载到本地，请先下载到本地后再解压", "Cloud placeholder archive is not downloaded locally; download it first"))
        }
        let pwd = password ?? ArchivePasswordStore.shared.password(for: archiveURL) ?? ""
        let fpBefore = fileFingerprint(for: archiveURL)
        let precheck = validateArchiveEntriesContainNoTraversal(archiveURL: archiveURL, password: pwd)
        if !precheck.safe {
            return (false, L("安全拦截：\(precheck.offendingPath ?? "压缩包包含非法路径或符号链接")，已拒绝解压", "Security block: \(precheck.offendingPath ?? "archive contains unsafe path or symlink"). Extraction refused."))
        }
        guard fpBefore != nil && fileFingerprint(for: archiveURL) == fpBefore else {
            return (false, L("安全拦截：压缩包在预检后发生变化，已中止解压", "Security block: archive changed on disk after precheck; extraction aborted."))
        }
        let fm = FileManager.default
        let parentOfDest = destinationDir.deletingLastPathComponent()
        try? fm.createDirectory(at: parentOfDest, withIntermediateDirectories: true)
        let stagingDir = parentOfDest.appendingPathComponent(".prism-extract-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            return (false, L("无法创建解压暂存目录：\(error.localizedDescription)", "Failed to create staging directory: \(error.localizedDescription)"))
        }
        defer { try? fm.removeItem(at: stagingDir) }

        let (ok, msg) = extractIntoIsolatedStaging(archiveURL: archiveURL, stagingDir: stagingDir, password: pwd)
        guard ok else { return (false, msg) }

        do {
            if !fm.fileExists(atPath: destinationDir.path) {
                try fm.moveItem(at: stagingDir, to: destinationDir)
            } else {
                let items = try fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil)
                for item in items {
                    let target = FolderMergeEngine.uniqueDestinationURL(for: destinationDir.appendingPathComponent(item.lastPathComponent))
                    try fm.moveItem(at: item, to: target)
                }
            }
            return (true, L("解压完成", "Extraction complete"))
        } catch {
            return (false, L("移入目标目录失败：\(error.localizedDescription)", "Failed to move extracted files: \(error.localizedDescription)"))
        }
    }

    /// 智能干净解压（全链路同卷隐藏暂存目录隔离 + 零父目录软链误删 + 零静默覆写 + 单次列目录）：
    /// - 自动拦截未下载的 iCloud 云端占位压缩包（含符号链接目标）
    /// - `forceSubfolder == true` 时始终解压到唯一同名子文件夹
    /// - `forceSubfolder == false` 时依据暂存区真实落盘顶层项决定：仅 1 个顶层项则经 `uniqueDestinationURL` 安全避让后原子移入父目录（防套娃且零覆写），多个散落项则整体移入唯一同名目录（防散落）
    public static func extractCleanSmart(
        archiveURL: URL,
        to parentDir: URL,
        forceSubfolder: Bool,
        password: String? = nil
    ) -> (ok: Bool, message: String, outputURL: URL?) {
        let resolvedArchive = archiveURL.resolvingSymlinksInPath()
        if CloudGuard.isDatalessOrSymlinkTargetDataless(archiveURL) || CloudGuard.isDatalessOrSymlinkTargetDataless(resolvedArchive) {
            return (false, L("「\(archiveURL.lastPathComponent)」是尚未下载到本地的 iCloud 云端占位文件，请先下载到本地后再解压", "\"\(archiveURL.lastPathComponent)\" is a cloud placeholder not downloaded locally; download it first."), nil)
        }
        let pwd = password ?? ArchivePasswordStore.shared.password(for: archiveURL) ?? ""
        let fpBefore = fileFingerprint(for: archiveURL)
        let listed = listEntriesDetailed(archiveURL: archiveURL, password: pwd)
        if listed.requiresPassword {
            return (false, L("压缩包密码错误或需要密码", "Incorrect archive password or password required"), nil)
        }
        if let err = listed.error {
            return (false, L("压缩包安全预检失败：\(err)", "Archive precheck failed: \(err)"), nil)
        }
        let precheck = validateArchiveEntriesContainNoTraversal(entries: listed.entries, archiveURL: archiveURL)
        if !precheck.safe {
            return (false, L("安全拦截：\(precheck.offendingPath ?? "压缩包包含非法路径或符号链接")，已拒绝解压", "Security block: \(precheck.offendingPath ?? "archive contains unsafe path or symlink"). Extraction refused."), nil)
        }
        guard fpBefore != nil && fileFingerprint(for: archiveURL) == fpBefore else {
            return (false, L("安全拦截：压缩包在预检后发生变化，已中止解压", "Security block: archive changed on disk after precheck; extraction aborted."), nil)
        }

        let fm = FileManager.default
        let stagingDir = parentDir.appendingPathComponent(".prism-extract-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            return (false, L("无法创建解压暂存目录：\(error.localizedDescription)", "Failed to create staging directory: \(error.localizedDescription)"), nil)
        }
        defer { try? fm.removeItem(at: stagingDir) }

        let (ok, msg) = extractIntoIsolatedStaging(archiveURL: archiveURL, stagingDir: stagingDir, password: pwd)
        guard ok else { return (false, msg, nil) }

        do {
            let extractedTopLevel = try fm.contentsOfDirectory(
                at: stagingDir,
                includingPropertiesForKeys: nil,
                options: []
            ).filter { $0.lastPathComponent != "__MACOSX" && $0.lastPathComponent != ".DS_Store" }

            if !forceSubfolder, extractedTopLevel.count == 1, let singleItem = extractedTopLevel.first {
                let safeDest = FolderMergeEngine.uniqueDestinationURL(
                    for: parentDir.appendingPathComponent(singleItem.lastPathComponent)
                )
                try fm.moveItem(at: singleItem, to: safeDest)
                return (true, L("解压完成", "Extraction complete"), safeDest)
            } else {
                let uniqueFolder = FolderMergeEngine.uniqueDestinationURL(
                    for: parentDir.appendingPathComponent(archiveStem(for: archiveURL))
                )
                try fm.moveItem(at: stagingDir, to: uniqueFolder)
                return (true, L("解压完成", "Extraction complete"), uniqueFolder)
            }
        } catch {
            return (false, L("移入解压结果失败：\(error.localizedDescription)", "Failed to move extracted result: \(error.localizedDescription)"), nil)
        }
    }

    private static func listWith7zDetailed(executable: String, archiveURL: URL, password: String?) -> (entries: [ArchiveEntry], requiresPassword: Bool, error: String?) {
        let pwd = password ?? ""
        let res = ToolLocator.run(executable: executable, arguments: ["l", "-slt", sevenZipPasswordArg(pwd), "--", archiveURL.path], timeoutSeconds: 15.0)
        if !res.succeeded {
            if isPasswordErrorText(res.stderr) || isPasswordErrorText(res.stdout) {
                return ([], true, pwd.isEmpty ? L("该压缩包已加密，请输入密码", "This archive is encrypted. Please enter the password.") : L("密码不正确，请重试", "Incorrect password, please try again."))
            }
            return ([], false, res.stderr)
        }
        var entries: [ArchiveEntry] = []
        var curPath: String?
        var curHasSeenPath = false
        var curSize: Int64 = 0
        var curIsDir = false
        var curEncrypted = false
        var curIsSymlink = false
        var inEntries = false

        func flushEntry() {
            // 严禁在遍历穿越校验前过滤 __MACOSX / .DS_Store，防止利用过滤前缀或后缀绕过 Zip Slip / 软链预检
            if let p = curPath {
                let clean = p.hasSuffix("/") ? String(p.dropLast()) : p
                let name = (clean as NSString).lastPathComponent
                entries.append(ArchiveEntry(path: clean, name: name, isDirectory: curIsDir, size: curSize, modificationDate: nil, isEncrypted: curEncrypted, isSymlink: curIsSymlink))
            }
            curPath = nil; curHasSeenPath = false; curSize = 0; curIsDir = false; curEncrypted = false; curIsSymlink = false
        }

        for line in res.stdout.components(separatedBy: .newlines) {
            if line.hasPrefix("----------") {
                inEntries = true
                continue
            }
            guard inEntries else { continue }
            if line.isEmpty {
                flushEntry()
            } else if line.hasPrefix("Path = ") {
                if curHasSeenPath {
                    return ([], false, L("7z 条目包含重复 Path 字段，已安全拒绝", "7z entry contains duplicate Path field; refused for safety"))
                }
                curHasSeenPath = true
                curPath = String(line.dropFirst(7))
            } else if line.hasPrefix("Size = ") {
                curSize = Int64(line.dropFirst(7)) ?? 0
            } else if line.hasPrefix("Folder = ") {
                curIsDir = line.dropFirst(9) == "+"
            } else if line.hasPrefix("Encrypted = ") {
                curEncrypted = line.dropFirst(12) == "+"
            } else if line.hasPrefix("Attributes = ") {
                let attrs = String(line.dropFirst(13))
                if attrs.contains("l") || attrs.contains("L") {
                    curIsSymlink = true
                }
            } else if line.hasPrefix("Mode = ") {
                let mode = String(line.dropFirst(7))
                if mode.hasPrefix("l") || mode.hasPrefix("c") || mode.hasPrefix("b") || mode.hasPrefix("p") || mode.hasPrefix("s") {
                    curIsSymlink = true
                }
            } else if line.hasPrefix("Symbolic Link = ") {
                if !line.dropFirst(16).isEmpty {
                    curIsSymlink = true
                }
            } else if line.hasPrefix("Hard Link = ") {
                if !line.dropFirst(12).isEmpty {
                    curIsSymlink = true
                }
            }
        }
        flushEntry()
        return (entries, false, nil)
    }

    private static let unzipSummaryRegex = try? NSRegularExpression(
        pattern: #"^\d+\s+files?,\s+\d+\s+bytes\s+uncompressed,\s+\d+\s+bytes\s+compressed:\s+[-+]?\d+(?:\.\d+)?%$"#
    )

    private static func listWithUnzipDetailed(executable: String, archiveURL: URL) -> (entries: [ArchiveEntry], requiresPassword: Bool, error: String?) {
        let res = ToolLocator.run(executable: executable, arguments: ["-Z", "-l", "--", archiveURL.path], timeoutSeconds: 10.0)
        if !res.succeeded {
            if isPasswordErrorText(res.stderr) || isPasswordErrorText(res.stdout) {
                return ([], true, L("该压缩包已加密，请输入密码", "This archive is encrypted. Please enter the password."))
            }
            return ([], false, res.stderr.isEmpty ? L("unzip 无法解析 ZIP 元数据", "unzip failed to parse ZIP metadata") : res.stderr)
        }
        var entries: [ArchiveEntry] = []
        var sawFirstEntry = false
        var sawSummary = false
        for line in res.stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if sawSummary {
                return ([], false, L("ZIP 条目元数据在摘要行后仍有异常内容，已安全拒绝", "Unexpected trailing content after ZIP summary line; refused for safety"))
            }
            if !sawFirstEntry && (trimmed.hasPrefix("Archive:") || trimmed.hasPrefix("Zip file size:")) {
                continue
            }
            if sawFirstEntry, let rx = unzipSummaryRegex {
                let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
                if rx.firstMatch(in: trimmed, options: [], range: nsRange) != nil {
                    sawSummary = true
                    continue
                }
            }
            let parts = trimmed.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            // fail-closed：拒绝无法解析的条目行，避免含换行/畸形元数据逃逸
            guard parts.count >= 9 else {
                return ([], false, L("ZIP 条目元数据格式异常，已安全拒绝", "Malformed ZIP entry metadata; refused for safety"))
            }
            let mode = String(parts[0])
            let size = Int64(parts[3]) ?? 0
            let flags = String(parts[4])
            let rawPath = String(parts[8])
            guard !rawPath.isEmpty else { continue }
            sawFirstEntry = true
            let isDir = rawPath.hasSuffix("/") || mode.hasPrefix("d")
            let isSymlink = mode.hasPrefix("l") || mode.hasPrefix("c") || mode.hasPrefix("b") || mode.hasPrefix("p") || mode.hasPrefix("s")
            let isEncrypted = flags.first?.isUppercase == true
            let clean = rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
            entries.append(ArchiveEntry(path: clean, name: (clean as NSString).lastPathComponent, isDirectory: isDir, size: size, modificationDate: nil, isEncrypted: isEncrypted, isSymlink: isSymlink))
        }
        if entries.isEmpty {
            return ([], false, L("ZIP 压缩包为空或缺少可验证条目元数据", "ZIP archive is empty or lacks verifiable entry metadata"))
        }
        return (entries, false, nil)
    }

    private static func listWithTarDetailed(executable: String, archiveURL: URL) -> (entries: [ArchiveEntry], requiresPassword: Bool, error: String?) {
        let res = ToolLocator.run(executable: executable, arguments: ["-tvf", archiveURL.path], timeoutSeconds: 10.0)
        guard res.succeeded else {
            return ([], false, res.stderr.isEmpty ? L("tar 无法解析归档元数据", "tar failed to parse archive metadata") : res.stderr)
        }
        var entries: [ArchiveEntry] = []
        for line in res.stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // 同时拦截软链 (l)、硬链 (h) 与特殊设备/FIFO 节点 (c/b/p)
            let firstChar = trimmed.first ?? " "
            let isSpecialOrLink = firstChar == "l" || firstChar == "h" || firstChar == "c" || firstChar == "b" || firstChar == "p"
            let isDir = firstChar == "d"
            let parts = trimmed.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            // fail-closed：拒绝无法解析的行
            guard parts.count >= 9 else {
                return ([], false, L("TAR 归档条目格式异常，已安全拒绝", "Malformed TAR entry metadata; refused for safety"))
            }
            let size = Int64(parts[4]) ?? 0
            var rawPath = String(parts[8])
            if isSpecialOrLink {
                if let arrow = rawPath.range(of: " -> ") {
                    rawPath = String(rawPath[..<arrow.lowerBound])
                } else if let linkTo = rawPath.range(of: " link to ") {
                    rawPath = String(rawPath[..<linkTo.lowerBound])
                }
            }
            let clean = rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
            guard !clean.isEmpty else { continue }
            entries.append(ArchiveEntry(path: clean, name: (clean as NSString).lastPathComponent, isDirectory: isDir, size: size, modificationDate: nil, isSymlink: isSpecialOrLink))
        }
        if entries.isEmpty {
            return ([], false, L("TAR 归档为空或缺少可验证条目元数据", "TAR archive is empty or lacks verifiable entry metadata"))
        }
        return (entries, false, nil)
    }
}

/// 纯函数漫画双页跨页分页算法（位于 PrismCore，供 ArchiveReaderWindowController 与 PrismTestRunner 共享并验证严格对称性）
public enum ArchiveSpreadLayout {
    public static func nextDualSpreadStart(
        from currentIndex: Int,
        totalCount: Int,
        firstPageIsCover: Bool,
        isSoloPage: (Int) -> Bool
    ) -> Int {
        guard totalCount > 0 else { return 0 }
        let last = totalCount - 1
        guard currentIndex < last else { return last }
        if (firstPageIsCover && currentIndex == 0) || isSoloPage(currentIndex) {
            return min(last, currentIndex + 1)
        }
        if currentIndex + 1 < totalCount && !isSoloPage(currentIndex + 1) {
            return min(last, currentIndex + 2)
        }
        return min(last, currentIndex + 1)
    }

    public static func previousDualSpreadStart(
        from currentIndex: Int,
        firstPageIsCover: Bool,
        isSoloPage: (Int) -> Bool
    ) -> Int {
        guard currentIndex > 0 else { return 0 }
        var pos = 0
        var lastStart = 0
        while pos < currentIndex {
            lastStart = pos
            let step: Int
            if (firstPageIsCover && pos == 0) || isSoloPage(pos) {
                step = 1
            } else if pos + 1 < currentIndex && !isSoloPage(pos + 1) {
                step = 2
            } else {
                step = 1
            }
            pos += step
        }
        return lastStart
    }
}
