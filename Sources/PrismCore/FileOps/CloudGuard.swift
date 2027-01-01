import Foundation
import Darwin

/// 零下载风险云盘占位文件检测（基于 POSIX lstat SF_DATALESS，通用于 iCloud Drive 与所有 FileProvider）
public enum CloudGuard {
    private static let datalessMask: UInt32 = 0x4000_0000 // SF_DATALESS

    /// 检查路径本身或其符号链接目标是否为仅云端占位（内部统一走软链感知守卫，杜绝任意调用点绕过）
    public static func isDataless(_ url: URL) -> Bool {
        isDatalessOrSymlinkTargetDataless(url)
    }

    /// 检查路径本身或其符号链接目标是否为仅云端占位（防止通过软链绕过 lstat 触发 iCloud/FileProvider 自动下载）
    public static func isDatalessOrSymlinkTargetDataless(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        if (st.st_flags & datalessMask) != 0 { return true }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            if resolved.path != url.path {
                var targetSt = stat()
                if lstat(resolved.path, &targetSt) == 0, (targetSt.st_flags & datalessMask) != 0 {
                    return true
                }
            }
        }
        return false
    }

    /// 返回文件真实本地物理占用字节数（仅云端占位文件返回 0，不虚报本地磁盘空间）
    public static func localAllocatedBytes(for url: URL) -> Int64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return 0 }
        if (st.st_flags & datalessMask) != 0 {
            return 0
        }
        return Int64(st.st_blocks) * 512
    }

    /// 同卷优先 APFS clonefile 零拷贝克隆；跨卷或不支持时降级为 copyfile(3) 完整保留 xattr/标签/权限
    public static func smartCopyItem(from src: URL, to dst: URL) throws {
        let rc = clonefile(src.path, dst.path, UInt32(CLONE_NOFOLLOW))
        if rc == 0 {
            return
        }
        let err = errno
        // EXDEV (18) 跨卷 / ENOTSUP (45) 非 APFS：使用 Darwin copyfile(3) 保留 xattr/quarantine/macOS 系统颜色标签
        if err == EXDEV || err == ENOTSUP || err == EOPNOTSUPP {
            let state = copyfile_state_alloc()
            defer { copyfile_state_free(state) }
            let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW)
            let cfRC = copyfile(src.path, dst.path, state, flags)
            if cfRC == 0 {
                return
            }
        }
        // 最终兜底：FileManager
        try FileManager.default.copyItem(at: src, to: dst)
    }

    /// 递归检查单个文件、符号链接、包（`.app`/`.pages` 等）或目录树内是否包含任何 iCloud 仅云端占位文件（`SF_DATALESS`）
    public static func containsDatalessItem(at url: URL) -> Bool {
        if isDatalessOrSymlinkTargetDataless(url) { return true }
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: nil
        ) else { return false }
        for case let child as URL in enumerator {
            if isDatalessOrSymlinkTargetDataless(child) {
                return true
            }
        }
        return false
    }

    /// 收紧本地隐私 SQLite 数据库文件（主库 / -wal / -shm）权限为 0600；
    /// 当位于 Prism 私有缓存目录或调用方显式指定时，同步收紧父目录为 0700，防止同机多用户读取缓存与索引。
    public static func hardenPrivateSQLitePermissions(dbPath: String, hardenParentDirectory: Bool = false) {
        let parentDir = (dbPath as NSString).deletingLastPathComponent
        let defaultCaches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.nickel9740.prism", isDirectory: true).standardizedFileURL.path
        let stdParent = URL(fileURLWithPath: parentDir).standardizedFileURL.path
        if hardenParentDirectory || (defaultCaches != nil && stdParent == defaultCaches) {
            _ = Darwin.chmod(parentDir, 0o700)
        }
        for path in [dbPath, dbPath + "-wal", dbPath + "-shm", dbPath + "-journal"] {
            var st = stat()
            if lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
                let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                if fd >= 0 {
                    _ = fchmod(fd, 0o600)
                    Darwin.close(fd)
                }
            }
        }
    }
}
