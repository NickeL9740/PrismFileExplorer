import Foundation
import CryptoKit
import Darwin

// MARK: - AddonVaultServer (Scoped Loopback AES-256-GCM Vault API for External Addons)

/// 为外部 Addon 进程（Python / Bash / Node / Swift CLI / openPanel 本地服务）提供的本机回环加密存储服务。
///
/// 安全设计：
/// 1. 仅绑定 `127.0.0.1` 随机空闲端口（绝不监听 `0.0.0.0`），严格校验 `Host` 头防 DNS Rebinding，并发连接数上限 16 防线程耗尽。
/// 2. 每次插件执行签发独立的 256-bit 随机 Bearer Token 并绑定唯一 `pluginID`；插件全程无法接触主密钥 `prism_addon_vault.key` 或 Keychain。
/// 3. 底层调用 `PrismCryptoVault`（AES-256-GCM + HKDF-SHA256 按插件隔离派生子密钥 + `PRISMENC2` 逐条 AAD 绑定），
///    目录句柄采用 `openat(..., O_NOFOLLOW | O_DIRECTORY)` + `F_GETPATH` 校验防符号链接置换，密文以 `0o600` 原子写入 `PluginData/<pluginID>/vault/<name>.prismvault`。
/// 4. 严格校验 secret `name` 仅允许 `^[A-Za-z0-9._-]{1,64}$`，单条明文上限 1 MiB，单插件上限 256 条；严格校验 HTTP 请求头长度、禁止 `Transfer-Encoding` 与重复/溢出 `Content-Length`。
public final class AddonVaultServer: @unchecked Sendable {
    public static let shared = AddonVaultServer()

    public struct VaultCredentials: Sendable, Equatable {
        public let url: String
        public let token: String

        public init(url: String, token: String) {
            self.url = url
            self.token = token
        }
    }

    private struct TokenRecord {
        let pluginID: String
        let dataDirectory: URL
        let issuedAt: Date
    }

    public static let maxSecretBytes = 1_048_576 // 1 MiB
    public static let maxSecretsPerAddon = 256
    private static let maxHeaderBytes = 32_768 // 32 KiB
    private static let maxConcurrentClients = 16
    private static let tokenTTLSeconds: TimeInterval = 24 * 3600
    private static let validNameRegex = try? NSRegularExpression(pattern: "^[A-Za-z0-9._-]{1,64}$")

    private let lock = NSLock()
    private let vault: PrismCryptoVault
    private let acceptQueue = DispatchQueue(label: "com.nickel9740.prism.addonVault.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "com.nickel9740.prism.addonVault.worker", qos: .userInitiated, attributes: .concurrent)
    private let workerSlots = DispatchSemaphore(value: maxConcurrentClients)

    private var listenFD: Int32 = -1
    private var listenPort: UInt16 = 0
    private var isRunning = false
    private var tokens: [String: TokenRecord] = [:]

    public init(vault: PrismCryptoVault = .shared) {
        self.vault = vault
    }

    deinit {
        stop()
    }

    /// 懒启动回环服务并签发绑定到指定插件与专属 `PluginData/<id>` 目录的短期 Bearer Token
    public func issueCredentials(forPluginID pluginID: String, dataDirectory: URL) -> VaultCredentials? {
        guard ensureStarted() else { return nil }
        let token = Self.generateRandomHexToken(byteCount: 32)
        let now = Date()
        lock.lock()
        // 清理过期 Token，避免长驻会话积累
        tokens = tokens.filter { now.timeIntervalSince($0.value.issuedAt) < Self.tokenTTLSeconds }
        tokens[token] = TokenRecord(pluginID: pluginID, dataDirectory: dataDirectory, issuedAt: now)
        let port = listenPort
        lock.unlock()
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(port)
        guard let baseURL = comps.string else { return nil }
        return VaultCredentials(url: baseURL, token: token)
    }

    /// 卸载或停用插件时立即吊销其全部 Vault Token
    public func revokeTokens(forPluginID pluginID: String) {
        lock.lock()
        tokens = tokens.filter { $0.value.pluginID != pluginID }
        lock.unlock()
    }

    /// 停止监听并释放端口（测试收尾或应用退出时调用）
    public func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        listenPort = 0
        isRunning = false
        tokens.removeAll()
        lock.unlock()
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }
    }

    // MARK: - Socket Lifecycle

    private func ensureStarted() -> Bool {
        lock.lock()
        if isRunning && listenFD >= 0 && listenPort > 0 {
            lock.unlock()
            return true
        }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            lock.unlock()
            return false
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // OS assigns ephemeral port
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 32) == 0 else {
            _ = Darwin.close(fd)
            lock.unlock()
            return false
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &boundLen)
            }
        }
        guard nameRes == 0 else {
            _ = Darwin.close(fd)
            lock.unlock()
            return false
        }
        let assignedPort = UInt16(bigEndian: boundAddr.sin_port)
        guard assignedPort > 0 else {
            _ = Darwin.close(fd)
            lock.unlock()
            return false
        }

        self.listenFD = fd
        self.listenPort = assignedPort
        self.isRunning = true
        lock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(serverFD: fd)
        }
        return true
    }

    private func acceptLoop(serverFD: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(serverFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            // 有界并发信号量：避免并发慢连接耗尽 GCD 线程池
            guard workerSlots.wait(timeout: .now()) == .success else {
                _ = Darwin.close(clientFD)
                continue
            }
            let slots = self.workerSlots
            workerQueue.async { [weak self] in
                defer { slots.signal() }
                guard let self else {
                    _ = Darwin.close(clientFD)
                    return
                }
                self.handleClient(fd: clientFD)
            }
        }
    }

    // MARK: - Verified Vault Directory & File Helpers (Symlink / TOCTOU Hardened)

    private enum VaultDirOpenResult {
        case success((fd: Int32, url: URL))
        case failure(Int32)
    }

    private func openVerifiedVaultDirectory(for record: TokenRecord, createIfMissing: Bool) -> VaultDirOpenResult {
        let dataFD = Darwin.open(record.dataDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dataFD >= 0 else {
            return .failure(errno)
        }
        defer { _ = Darwin.close(dataFD) }

        // 使用内核 F_GETPATH 获取 dataFD 的真实规范路径（自动兼容 /var -> /private/var 等系统符号链接前缀）
        var dataPathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard Darwin.fcntl(dataFD, F_GETPATH, &dataPathBuf) == 0 else {
            return .failure(errno)
        }
        let actualDataPath = String(cString: dataPathBuf)

        if createIfMissing {
            if Darwin.mkdirat(dataFD, "vault", 0o700) != 0 && errno != EEXIST {
                return .failure(errno)
            }
        }

        let vaultFD = Darwin.openat(dataFD, "vault", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard vaultFD >= 0 else {
            return .failure(errno)
        }

        var st = stat()
        guard Darwin.fstat(vaultFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            let err = errno == 0 ? ELOOP : errno
            _ = Darwin.close(vaultFD)
            return .failure(err)
        }
        _ = Darwin.fchmod(vaultFD, 0o700)

        var vaultPathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard Darwin.fcntl(vaultFD, F_GETPATH, &vaultPathBuf) == 0 else {
            let err = errno
            _ = Darwin.close(vaultFD)
            return .failure(err)
        }
        let actualVaultPath = String(cString: vaultPathBuf)
        let expectedVaultPath = actualDataPath.hasSuffix("/") ? (actualDataPath + "vault") : (actualDataPath + "/vault")
        guard actualVaultPath == expectedVaultPath else {
            _ = Darwin.close(vaultFD)
            return .failure(ELOOP)
        }

        return .success((fd: vaultFD, url: URL(fileURLWithPath: actualVaultPath, isDirectory: true)))
    }

    private func listRegularVaultSecretNames(vaultFD: Int32) -> [String] {
        let dupFD = Darwin.dup(vaultFD)
        guard dupFD >= 0, let dir = Darwin.fdopendir(dupFD) else {
            if dupFD >= 0 { _ = Darwin.close(dupFD) }
            return []
        }
        defer { _ = Darwin.closedir(dir) }

        var names: [String] = []
        while let ent = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: ent.pointee.d_name) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            guard name.hasSuffix(".prismvault") else { continue }
            let base = String(name.dropLast(".prismvault".count))
            guard Self.validatedSecretName(base) != nil else { continue }
            var st = stat()
            if Darwin.fstatat(vaultFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
               (st.st_mode & S_IFMT) == S_IFREG {
                names.append(base)
            }
        }
        return names.sorted()
    }

    // MARK: - HTTP/1.1 Request Handling

    private func handleClient(fd: Int32) {
        defer { _ = Darwin.close(fd) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let requestData = readHTTPRequest(fd: fd, maxTotalBytes: Self.maxSecretBytes + 262_144) else {
            sendJSON(fd: fd, status: 400, payload: ["ok": false, "error": "Malformed or oversized HTTP request"])
            return
        }

        let separator = Data("\r\n\r\n".utf8)
        guard let headerEndRange = requestData.range(of: separator),
              let headerStr = String(data: requestData.subdata(in: 0..<headerEndRange.lowerBound), encoding: .utf8) else {
            sendJSON(fd: fd, status: 400, payload: ["ok": false, "error": "Invalid HTTP headers"])
            return
        }
        let bodyData = requestData.subdata(in: headerEndRange.upperBound..<requestData.count)
        let headerLines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = headerLines.first else {
            sendJSON(fd: fd, status: 400, payload: ["ok": false, "error": "Empty request line"])
            return
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else {
            sendJSON(fd: fd, status: 400, payload: ["ok": false, "error": "Invalid request line"])
            return
        }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1]).split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""

        var headers: [String: String] = [:]
        for line in headerLines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        // 防 DNS Rebinding：严格要求 Host 头指向当前回环端口
        lock.lock()
        let expectedPort = listenPort
        lock.unlock()
        let allowedHosts: Set<String> = [
            "127.0.0.1:\(expectedPort)",
            "localhost:\(expectedPort)",
            "[::1]:\(expectedPort)"
        ]
        guard let hostHeader = headers["host"]?.lowercased(),
              allowedHosts.contains(hostHeader) else {
            sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Invalid Host header"])
            return
        }

        guard let auth = headers["authorization"],
              auth.lowercased().hasPrefix("bearer ") else {
            sendJSON(fd: fd, status: 401, payload: ["ok": false, "error": "Missing Bearer token"])
            return
        }
        let providedToken = String(auth.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
        guard let record = authenticate(token: providedToken) else {
            sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Invalid or expired vault token"])
            return
        }

        switch (method, rawPath) {
        case ("GET", "/v1/vault/list"):
            handleList(fd: fd, record: record)
        case ("POST", "/v1/vault/seal"):
            handleSeal(fd: fd, record: record, body: bodyData)
        case ("POST", "/v1/vault/unseal"):
            handleUnseal(fd: fd, record: record, body: bodyData)
        case ("POST", "/v1/vault/delete"):
            handleDelete(fd: fd, record: record, body: bodyData)
        default:
            sendJSON(fd: fd, status: 404, payload: ["ok": false, "error": "Unknown vault endpoint"])
        }
    }

    private func handleList(fd: Int32, record: TokenRecord) {
        switch openVerifiedVaultDirectory(for: record, createIfMissing: false) {
        case .failure(let err):
            if err == ENOENT {
                sendJSON(fd: fd, status: 200, payload: ["ok": true, "names": [String]()])
            } else {
                sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Refusing to access untrusted vault directory"])
            }
        case .success(let opened):
            defer { _ = Darwin.close(opened.fd) }
            let names = listRegularVaultSecretNames(vaultFD: opened.fd)
            sendJSON(fd: fd, status: 200, payload: ["ok": true, "names": names])
        }
    }

    private func handleSeal(fd: Int32, record: TokenRecord, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let rawName = obj["name"] as? String,
              let safeName = Self.validatedSecretName(rawName) else {
            sendJSON(fd: fd, status: 400, payload: ["ok": false, "error": "Invalid secret name (allowed: A-Za-z0-9._-, 1-64 chars)"])
            return
        }
        let plaintext: Data
        if let b64 = obj["base64"] as? String, let decoded = Data(base64Encoded: b64) {
            plaintext = decoded
        } else if let text = obj["plaintext"] as? String {
            plaintext = Data(text.utf8)
        } else {
            sendJSON(fd: fd, status: 400, payload: ["ok": false, "error": "Provide either 'plaintext' (UTF-8 string) or 'base64'"])
            return
        }
        guard plaintext.count <= Self.maxSecretBytes else {
            sendJSON(fd: fd, status: 413, payload: ["ok": false, "error": "Secret exceeds 1 MiB limit"])
            return
        }

        switch openVerifiedVaultDirectory(for: record, createIfMissing: true) {
        case .failure:
            sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Refusing to write to untrusted vault directory"])
            return
        case .success(let opened):
            defer { _ = Darwin.close(opened.fd) }
            do {
                let existing = listRegularVaultSecretNames(vaultFD: opened.fd)
                if !existing.contains(safeName) && existing.count >= Self.maxSecretsPerAddon {
                    sendJSON(fd: fd, status: 429, payload: ["ok": false, "error": "Exceeded maximum secrets per addon (\(Self.maxSecretsPerAddon))"])
                    return
                }
                let aad = "addon-vault:\(safeName)"
                let encrypted = try vault.encrypt(plaintext, addonID: record.pluginID, aadContext: aad)
                let finalName = "\(safeName).prismvault"
                let tmpName = ".\(finalName).tmp.\(UUID().uuidString)"
                let tmpFD = Darwin.openat(opened.fd, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard tmpFD >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var tmpClosed = false
                var writeOK = false
                defer {
                    if !tmpClosed { _ = Darwin.close(tmpFD) }
                    if !writeOK { _ = Darwin.unlinkat(opened.fd, tmpName, 0) }
                }
                _ = Darwin.fchmod(tmpFD, 0o600)
                try encrypted.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    var written = 0
                    while written < encrypted.count {
                        let n = Darwin.write(tmpFD, base.advanced(by: written), encrypted.count - written)
                        if n < 0 {
                            if errno == EINTR { continue }
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                        }
                        written += n
                    }
                }
                _ = Darwin.fsync(tmpFD)
                _ = Darwin.close(tmpFD)
                tmpClosed = true
                guard Darwin.renameat(opened.fd, tmpName, opened.fd, finalName) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                writeOK = true
                sendJSON(fd: fd, status: 200, payload: ["ok": true, "name": safeName, "bytes": plaintext.count])
            } catch {
                sendJSON(fd: fd, status: 500, payload: ["ok": false, "error": error.localizedDescription])
            }
        }
    }

    private func handleUnseal(fd: Int32, record: TokenRecord, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let rawName = obj["name"] as? String,
              let safeName = Self.validatedSecretName(rawName) else {
            sendJSON(fd: fd, status: 400, payload: ["ok": false, "error": "Invalid secret name"])
            return
        }

        switch openVerifiedVaultDirectory(for: record, createIfMissing: false) {
        case .failure(let err):
            if err == ENOENT {
                sendJSON(fd: fd, status: 404, payload: ["ok": false, "error": "Secret not found"])
            } else {
                sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Refusing to access untrusted vault directory"])
            }
            return
        case .success(let opened):
            defer { _ = Darwin.close(opened.fd) }
            let fileName = "\(safeName).prismvault"
            let fileFD = Darwin.openat(opened.fd, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fileFD >= 0 else {
                if errno == ENOENT {
                    sendJSON(fd: fd, status: 404, payload: ["ok": false, "error": "Secret not found"])
                } else {
                    sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Refusing to read non-regular or symlinked vault file"])
                }
                return
            }
            defer { _ = Darwin.close(fileFD) }

            var st = stat()
            let maxCipherBytes = Self.maxSecretBytes + 4096
            guard Darwin.fstat(fileFD, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size >= 0,
                  st.st_size <= Int64(maxCipherBytes) else {
                sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Refusing to read non-regular or oversized vault file"])
                return
            }

            var ciphertext = Data()
            var buf = [UInt8](repeating: 0, count: 16_384)
            while ciphertext.count <= maxCipherBytes {
                let n = Darwin.read(fileFD, &buf, buf.count)
                if n > 0 {
                    ciphertext.append(buf, count: n)
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    sendJSON(fd: fd, status: 500, payload: ["ok": false, "error": "Failed to read vault file"])
                    return
                }
            }
            guard ciphertext.count <= maxCipherBytes else {
                sendJSON(fd: fd, status: 413, payload: ["ok": false, "error": "Vault ciphertext exceeds limit"])
                return
            }

            do {
                let aad = "addon-vault:\(safeName)"
                let plaintext = try vault.decrypt(ciphertext, addonID: record.pluginID, aadContext: aad, allowLegacyV1: false)
                var resp: [String: Any] = [
                    "ok": true,
                    "name": safeName,
                    "base64": plaintext.base64EncodedString()
                ]
                if let text = String(data: plaintext, encoding: .utf8) {
                    resp["plaintext"] = text
                }
                sendJSON(fd: fd, status: 200, payload: resp)
            } catch {
                sendJSON(fd: fd, status: 422, payload: ["ok": false, "error": error.localizedDescription])
            }
        }
    }

    private func handleDelete(fd: Int32, record: TokenRecord, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let rawName = obj["name"] as? String,
              let safeName = Self.validatedSecretName(rawName) else {
            sendJSON(fd: fd, status: 400, payload: ["ok": false, "error": "Invalid secret name"])
            return
        }

        switch openVerifiedVaultDirectory(for: record, createIfMissing: false) {
        case .failure(let err):
            if err == ENOENT {
                sendJSON(fd: fd, status: 200, payload: ["ok": true, "name": safeName, "deleted": false])
            } else {
                sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Refusing to modify untrusted vault directory"])
            }
            return
        case .success(let opened):
            defer { _ = Darwin.close(opened.fd) }
            let fileName = "\(safeName).prismvault"
            var st = stat()
            if Darwin.fstatat(opened.fd, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT {
                    sendJSON(fd: fd, status: 200, payload: ["ok": true, "name": safeName, "deleted": false])
                } else {
                    sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Unable to stat vault entry"])
                }
                return
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Refusing to delete non-regular vault entry"])
                return
            }
            if Darwin.unlinkat(opened.fd, fileName, 0) == 0 {
                sendJSON(fd: fd, status: 200, payload: ["ok": true, "name": safeName, "deleted": true])
            } else {
                sendJSON(fd: fd, status: 500, payload: ["ok": false, "error": String(cString: strerror(errno))])
            }
        }
    }

    // MARK: - Helpers

    public static func validatedSecretName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("..") else { return nil }
        guard let regex = validNameRegex else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard regex.firstMatch(in: trimmed, options: [], range: range) != nil else { return nil }
        return trimmed
    }

    private func authenticate(token: String) -> TokenRecord? {
        guard !token.isEmpty else { return nil }
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        var matched: TokenRecord?
        for (stored, rec) in tokens {
            if Self.constantTimeEquals(stored, token) && now.timeIntervalSince(rec.issuedAt) < Self.tokenTTLSeconds {
                matched = rec
            }
        }
        return matched
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    private static func generateRandomHexToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func readHTTPRequest(fd: Int32, maxTotalBytes: Int) -> Data? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let sep = Data("\r\n\r\n".utf8)
        var expectedTotal: Int? = nil

        while data.count < maxTotalBytes {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(buf, count: n)
            if expectedTotal == nil {
                if let range = data.range(of: sep) {
                    guard range.lowerBound <= Self.maxHeaderBytes else { return nil }
                    let headerEnd = range.upperBound
                    let headerData = data.subdata(in: 0..<range.lowerBound)
                    guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }
                    var contentLength = 0
                    var seenContentLength = false
                    for line in headerStr.components(separatedBy: "\r\n").dropFirst() {
                        let lower = line.lowercased()
                        if lower.hasPrefix("transfer-encoding:") {
                            return nil
                        }
                        if lower.hasPrefix("content-length:") {
                            guard !seenContentLength else { return nil }
                            seenContentLength = true
                            let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                            guard !val.isEmpty, val.allSatisfy({ $0.isASCII && $0.isNumber }),
                                  let parsed = Int(val),
                                  parsed >= 0,
                                  parsed <= maxTotalBytes,
                                  headerEnd <= maxTotalBytes - parsed else {
                                return nil
                            }
                            contentLength = parsed
                        }
                    }
                    expectedTotal = headerEnd + contentLength
                } else if data.count > Self.maxHeaderBytes {
                    return nil
                }
            }
            if let expected = expectedTotal, data.count >= expected {
                return data.subdata(in: 0..<expected)
            }
        }
        guard let expected = expectedTotal, data.count >= expected else { return nil }
        return data.subdata(in: 0..<expected)
    }

    private func sendJSON(fd: Int32, status: Int, payload: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 413: reason = "Payload Too Large"
        case 422: reason = "Unprocessable Entity"
        case 429: reason = "Too Many Requests"
        default: reason = "Internal Server Error"
        }
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var packet = Data(header.utf8)
        packet.append(body)
        packet.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < packet.count {
                let n = Darwin.send(fd, base.advanced(by: sent), packet.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
