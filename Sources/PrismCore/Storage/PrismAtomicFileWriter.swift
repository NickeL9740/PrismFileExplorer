import Foundation
import Darwin

/// 统一原子安全落盘工具（`O_CREAT | O_EXCL | O_NOFOLLOW` + `fchmod(0o600)` + `fsync` + `rename`）
/// 供 `~/Library/Application Support/Prism/` 下全部本地 JSON 存储共用，防止符号链接劫持、半写损坏与 `0o644` 隐私路径暴露。
public enum PrismAtomicFileWriter {
    public static func write0600(_ data: Data, to targetURL: URL) throws {
        let dir = targetURL.deletingLastPathComponent()
        var dirSt = stat()
        if lstat(dir.path, &dirSt) == 0 && (dirSt.st_mode & S_IFMT) == S_IFLNK {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(ELOOP),
                userInfo: [NSLocalizedDescriptionKey: "Refused atomic write into symlink directory: \(dir.lastPathComponent)"]
            )
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmpName = ".\(targetURL.lastPathComponent).tmp.\(UUID().uuidString)"
        let tmpURL = dir.appendingPathComponent(tmpName)

        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: L("无法创建临时文件 \(tmpURL.lastPathComponent) (errno=\(errno))", "Failed to create temporary file \(tmpURL.lastPathComponent) (errno=\(errno))")]
            )
        }

        var closed = false
        defer {
            if !closed {
                close(fd)
            }
        }

        _ = fchmod(fd, 0o600)

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    let err = Int(errno)
                    _ = unlink(tmpURL.path)
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: err,
                        userInfo: [NSLocalizedDescriptionKey: L("写入临时文件失败 (errno=\(err))", "Failed to write temporary file (errno=\(err))")]
                    )
                }
                remaining -= written
                offset += written
            }
        }

        _ = fsync(fd)
        close(fd)
        closed = true

        var dstSt = stat()
        if lstat(targetURL.path, &dstSt) == 0 && (dstSt.st_mode & S_IFMT) == S_IFLNK {
            _ = unlink(tmpURL.path)
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(ELOOP),
                userInfo: [NSLocalizedDescriptionKey: "Refused atomic overwrite of symlink target: \(targetURL.lastPathComponent)"]
            )
        }
        if Darwin.rename(tmpURL.path, targetURL.path) != 0 {
            let err = Int(errno)
            _ = unlink(tmpURL.path)
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: err,
                userInfo: [NSLocalizedDescriptionKey: L("原子替换目标文件失败 (errno=\(err))", "Failed to atomically replace target file (errno=\(err))")]
            )
        }
    }

    /// 无 TOCTOU 收紧已有常规文件权限为 `0o600`（`O_RDONLY | O_NOFOLLOW` + `fchmod`）
    public static func tightenPermissionsNoFollow(at fileURL: URL, mode: mode_t = 0o600) {
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return }
        var st = stat()
        if fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
            _ = fchmod(fd, mode)
        }
        close(fd)
    }
}
