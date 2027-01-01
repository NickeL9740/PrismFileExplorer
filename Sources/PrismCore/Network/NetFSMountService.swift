import Foundation
import AppKit
import NetFS

/// 基于苹果原生 NetFS.framework 的全异步 SMB / NFS / AFP 挂载服务（零主线程阻塞）
public enum NetFSMountError: LocalizedError, Sendable {
    case unsupportedProtocol(RemoteProtocol)
    case invalidURL(String)
    case mountFailed(Int32)
    case timeout(TimeInterval)
    case noMountPointReturned

    public var errorDescription: String? {
        switch self {
        case .unsupportedProtocol(let p):
            return L("NetFS 不支持直接挂载协议：\(p.displayName)", "NetFS does not support mounting protocol: \(p.displayName)")
        case .invalidURL(let raw):
            return L("无效的服务器地址：\(raw)", "Invalid server address: \(raw)")
        case .mountFailed(let status):
            return L("挂载服务器失败（错误码 \(status)），请检查主机地址、凭据与共享名称", "Failed to mount server (status \(status)). Please verify host, credentials, and share name.")
        case .timeout(let sec):
            return L("连接服务器超时（\(Int(sec)) 秒），目标主机可能离线或处于休眠状态", "Server mount timed out after \(Int(sec))s; host may be unreachable or asleep.")
        case .noMountPointReturned:
            return L("系统未返回挂载点路径", "System did not return a mount point path.")
        }
    }
}

public final class NetFSMountService: @unchecked Sendable {
    public static let shared = NetFSMountService()
    private let callbackQueue = DispatchQueue(label: "com.nickel9740.prism.netfs", qos: .userInitiated)

    public init() {}

    /// 构造标准 NetFS 挂载 URL（不包含明文密码，凭据通过独立参数传递给 NetFSMountURLAsync）
    public static func buildMountURL(for bookmark: ServerBookmark) -> URL? {
        guard bookmark.proto.isNativeMountProtocol else { return nil }
        let cleanHost = bookmark.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty,
              !cleanHost.hasPrefix("-"),
              !cleanHost.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            return nil
        }

        var comps = URLComponents()
        comps.scheme = bookmark.proto.rawValue
        comps.host = cleanHost
        if let port = bookmark.port, port > 0 && port != bookmark.proto.defaultPort {
            comps.port = port
        }
        let path = bookmark.initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !path.isEmpty && path != "/" {
            comps.path = path.hasPrefix("/") ? path : "/\(path)"
        }
        return comps.url
    }

    /// 全异步非阻塞挂载 SMB / NFS / AFP，返回本地挂载点 URL
    public func mount(
        bookmark: ServerBookmark,
        password: String?,
        timeoutSeconds: TimeInterval = 15.0
    ) async throws -> URL {
        guard bookmark.proto.isNativeMountProtocol else {
            throw NetFSMountError.unsupportedProtocol(bookmark.proto)
        }
        guard let url = Self.buildMountURL(for: bookmark) else {
            throw NetFSMountError.invalidURL(bookmark.host)
        }

        let userCF: CFString? = bookmark.username.isEmpty ? nil : (bookmark.username as CFString)
        let passCF: CFString? = (password?.isEmpty == false) ? (password! as CFString) : nil

        let mountOptions: [String: Any] = [
            kNetFSAllowSubMountsKey as String: true,
            kNetFSSoftMountKey as String: true
        ]
        let openOptions: [String: Any] = [
            kNAUIOptionKey as String: kNAUIOptionNoUI
        ]

        return try await withCheckedThrowingContinuation { continuation in
            final class ResumeOnce: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func resume(_ cont: CheckedContinuation<URL, Error>, with result: Result<URL, Error>) {
                    lock.lock()
                    let should = !resumed
                    resumed = true
                    lock.unlock()
                    if should { cont.resume(with: result) }
                }
                func tryClaimTimeout() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return false }
                    resumed = true
                    return true
                }
            }
            let once = ResumeOnce()
            var reqID: AsyncRequestID?

            let status = NetFSMountURLAsync(
                url as CFURL,
                nil,
                userCF,
                passCF,
                NSMutableDictionary(dictionary: openOptions) as CFMutableDictionary,
                NSMutableDictionary(dictionary: mountOptions) as CFMutableDictionary,
                &reqID,
                callbackQueue
            ) { resultStatus, _, mountpoints in
                NetworkVolumeGuard.shared.invalidateCache()
                if resultStatus != 0 {
                    once.resume(continuation, with: .failure(NetFSMountError.mountFailed(resultStatus)))
                    return
                }
                if let array = mountpoints as? [String], let first = array.first, !first.isEmpty {
                    once.resume(continuation, with: .success(URL(fileURLWithPath: first, isDirectory: true)))
                } else {
                    once.resume(continuation, with: .failure(NetFSMountError.noMountPointReturned))
                }
            }

            if status != 0 {
                once.resume(continuation, with: .failure(NetFSMountError.mountFailed(status)))
                return
            }

            let reqAddr = reqID.map { UInt(bitPattern: $0) }
            callbackQueue.asyncAfter(deadline: .now() + timeoutSeconds) {
                // 仅当原子抢占超时权成功（挂载回调尚未完成）时，才取消未释放的 AsyncRequestID，根治 UAF
                guard once.tryClaimTimeout() else { return }
                if let addr = reqAddr, let ptr = UnsafeMutableRawPointer(bitPattern: addr) {
                    _ = NetFSMountURLCancel(ptr)
                }
                continuation.resume(throwing: NetFSMountError.timeout(timeoutSeconds))
            }
        }
    }

    /// 安全卸载网络卷
    public func unmount(volumeURL: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            try NSWorkspace.shared.unmountAndEjectDevice(at: volumeURL)
            NetworkVolumeGuard.shared.invalidateCache()
        }.value
    }
}
