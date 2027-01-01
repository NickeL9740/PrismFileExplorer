import CryptoKit
import Foundation

/// S3 兼容云存储厂商预设模板
public enum S3VendorPreset: String, CaseIterable, Sendable {
    case awsS3 = "aws"
    case cloudflareR2 = "r2"
    case backblazeB2 = "b2"
    case minio = "minio"
    case custom = "custom"

    public var displayName: String {
        switch self {
        case .awsS3: return "AWS S3"
        case .cloudflareR2: return "Cloudflare R2"
        case .backblazeB2: return "Backblaze B2"
        case .minio: return "MinIO"
        case .custom: return L("自定义 S3 兼容", "Custom S3-Compatible")
        }
    }

    public var defaultRegion: String {
        switch self {
        case .awsS3: return "us-east-1"
        case .cloudflareR2: return "auto"
        case .backblazeB2: return "us-west-004"
        case .minio: return "us-east-1"
        case .custom: return "us-east-1"
        }
    }

    public var endpointPlaceholder: String {
        switch self {
        case .awsS3: return "s3.us-east-1.amazonaws.com"
        case .cloudflareR2: return "<account_id>.r2.cloudflarestorage.com"
        case .backblazeB2: return "s3.us-west-004.backblazeb2.com"
        case .minio: return "127.0.0.1:9000"
        case .custom: return "s3.example.com"
        }
    }

    public var defaultUsePathStyle: Bool {
        switch self {
        case .awsS3: return false
        case .cloudflareR2, .backblazeB2, .minio, .custom: return true
        }
    }
}

/// 纯 Swift CryptoKit AWS Signature V4 签名器（零第三方依赖）
public enum AWSSigV4Signer {
    public static let emptyPayloadSHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    public static let unsignedPayload = "UNSIGNED-PAYLOAD"

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func hmacSHA256(key: Data, data: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: symKey)
        return Data(mac)
    }

    /// AWS SigV4 RFC 3986 严格百分号编码
    public static func awsURIEncode(_ input: String, encodeSlash: Bool = true) -> String {
        var out = ""
        out.reserveCapacity(input.utf8.count * 2)
        for byte in input.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x7E // - _ . ~
            if isUnreserved || (!encodeSlash && byte == 0x2F) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    public static func sign(
        request: inout URLRequest,
        accessKeyID: String,
        secretAccessKey: String,
        region: String,
        service: String = "s3",
        payloadHash: String,
        date: Date = Date()
    ) {
        guard let url = request.url, let host = url.host else { return }
        let hostHeader = url.port.map { "\(host):\($0)" } ?? host

        let amzDateFmt = DateFormatter()
        amzDateFmt.locale = Locale(identifier: "en_US_POSIX")
        amzDateFmt.timeZone = TimeZone(secondsFromGMT: 0)
        amzDateFmt.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = amzDateFmt.string(from: date)
        let dateStamp = String(amzDate.prefix(8))

        request.setValue(hostHeader, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")

        let method = (request.httpMethod ?? "GET").uppercased()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        // 必须从 percentEncodedPath 取路径以严格保留末尾 `/`（Foundation 的 url.path 会吃掉末尾 `/` 导致目录操作 403）
        let rawEncodedPath = comps?.percentEncodedPath ?? ""
        let canonicalURI = canonicalizePercentEncodedPath(rawEncodedPath)

        // Canonical Query String
        let rawQueryItems: [URLQueryItem] = comps?.queryItems ?? []
        var encodedPairs: [(String, String)] = []
        encodedPairs.reserveCapacity(rawQueryItems.count)
        for item in rawQueryItems {
            encodedPairs.append((awsURIEncode(item.name, encodeSlash: true), awsURIEncode(item.value ?? "", encodeSlash: true)))
        }
        encodedPairs.sort { lhs, rhs in
            lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0
        }
        let canonicalQuery = encodedPairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")

        // Canonical & Signed Headers
        var lowerHeaders: [String: String] = [:]
        for (k, v) in request.allHTTPHeaderFields ?? [:] {
            let lk = k.lowercased()
            if lk == "host" || lk.hasPrefix("x-amz-") || lk == "content-type" {
                lowerHeaders[lk] = v.trimmingCharacters(in: .whitespaces)
            }
        }
        lowerHeaders["host"] = hostHeader
        lowerHeaders["x-amz-date"] = amzDate
        lowerHeaders["x-amz-content-sha256"] = payloadHash

        let sortedHeaderKeys = lowerHeaders.keys.sorted()
        let canonicalHeaders = sortedHeaderKeys.map { "\($0):\(lowerHeaders[$0] ?? "")\n" }.joined()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")

        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadHash
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            sha256Hex(Data(canonicalRequest.utf8))
        ].joined(separator: "\n")

        let kDate = hmacSHA256(key: Data(("AWS4" + secretAccessKey).utf8), data: Data(dateStamp.utf8))
        let kRegion = hmacSHA256(key: kDate, data: Data(region.utf8))
        let kService = hmacSHA256(key: kRegion, data: Data(service.utf8))
        let kSigning = hmacSHA256(key: kService, data: Data("aws4_request".utf8))
        let signature = hmacSHA256(key: kSigning, data: Data(stringToSign.utf8))
            .map { String(format: "%02x", $0) }.joined()

        let authHeader = "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
    }

    /// 规范化 percentEncodedPath：保留已合法编码的 `%XX` 与末尾 `/`，对未编码的特殊字符（如 `+`/`(`/`)`/`@`）按 SigV4 规则补齐编码
    private static func canonicalizePercentEncodedPath(_ encodedPath: String) -> String {
        guard !encodedPath.isEmpty else { return "/" }
        let bytes = Array(encodedPath.utf8)
        var out = ""
        out.reserveCapacity(bytes.count * 2)
        var i = 0
        func isHex(_ b: UInt8) -> Bool {
            (b >= 48 && b <= 57) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
        }
        while i < bytes.count {
            let b = bytes[i]
            if b == 37, i + 2 < bytes.count, isHex(bytes[i + 1]), isHex(bytes[i + 2]) {
                out.append(Character(UnicodeScalar(b)))
                out.append(Character(UnicodeScalar(bytes[i + 1])).uppercased())
                out.append(Character(UnicodeScalar(bytes[i + 2])).uppercased())
                i += 3
                continue
            }
            let isUnreserved = (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
                || b == 45 || b == 95 || b == 46 || b == 126 || b == 47
            if isUnreserved {
                out.append(Character(UnicodeScalar(b)))
            } else {
                out.append(String(format: "%%%02X", b))
            }
            i += 1
        }
        return out
    }
}

/// 纯 Swift S3 兼容云存储 Provider（支持 AWS S3 / Cloudflare R2 / Backblaze B2 / MinIO / 自定义端点）
/// 支持 ListBuckets、ListObjectsV2、GET、PUT、>=50MB 自动 Multipart Upload 与异常 AbortMultipartUpload 清理。
public final class S3Provider: RemoteVFSProvider, @unchecked Sendable {
    public static let multipartThresholdBytes: Int64 = 50 * 1024 * 1024
    public static let multipartPartSizeBytes: Int = 8 * 1024 * 1024

    public let bookmark: ServerBookmark
    private let accessKeyID: String
    private let secretAccessKey: String
    private let region: String
    private let endpointHost: String
    private let endpointPort: Int?
    private let useTLS: Bool
    private let usePathStyle: Bool
    private let defaultBucket: String
    private let session: URLSession
    private let ownsSession: Bool

    /// 清洗 S3 Endpoint：自动去除 scheme 前缀与路径，并拆分 host:port
    public static func sanitizeEndpoint(
        _ raw: String,
        defaultUseTLS: Bool,
        defaultPort: Int?
    ) throws -> (host: String, port: Int?, useTLS: Bool) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedTLS = defaultUseTLS
        var resolvedPort = defaultPort

        let lower = trimmed.lowercased()
        let httpsPrefix = "https" + "://"
        let httpPrefix = "http" + "://"
        if lower.hasPrefix(httpsPrefix) {
            resolvedTLS = true
            trimmed = String(trimmed.dropFirst(httpsPrefix.count))
        } else if lower.hasPrefix(httpPrefix) {
            resolvedTLS = false
            trimmed = String(trimmed.dropFirst(httpPrefix.count))
        }
        if let slashIdx = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slashIdx])
        }
        if let colonIdx = trimmed.lastIndex(of: ":"), !trimmed.contains("]") {
            let hostPart = String(trimmed[..<colonIdx])
            let portPart = String(trimmed[trimmed.index(after: colonIdx)...])
            if let parsedPort = Int(portPart) {
                resolvedPort = try RemoteInputValidator.validatePort(parsedPort)
                trimmed = hostPart
            }
        }
        let validHost = try RemoteInputValidator.validateHost(trimmed)
        if let p = resolvedPort {
            resolvedPort = try RemoteInputValidator.validatePort(p)
        }
        return (validHost, resolvedPort, resolvedTLS)
    }

    public init(bookmark: ServerBookmark, secretAccessKey: String?, session: URLSession? = nil) throws {
        let rawEndpoint = (bookmark.s3Endpoint?.isEmpty == false ? bookmark.s3Endpoint! : bookmark.host)
        let parsed = try Self.sanitizeEndpoint(rawEndpoint, defaultUseTLS: bookmark.useTLS, defaultPort: bookmark.port)
        self.bookmark = bookmark
        self.accessKeyID = bookmark.username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.secretAccessKey = secretAccessKey ?? ""
        self.region = (bookmark.s3Region?.isEmpty == false ? bookmark.s3Region! : "us-east-1")
        self.endpointHost = parsed.host
        self.endpointPort = parsed.port
        self.useTLS = parsed.useTLS
        self.usePathStyle = bookmark.s3UsePathStyle
        self.defaultBucket = bookmark.s3Bucket?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) ?? ""

        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 600
            if bookmark.allowInsecureTLS {
                self.session = URLSession(configuration: cfg, delegate: S3InsecureTLSDelegate(), delegateQueue: nil)
            } else {
                self.session = URLSession(configuration: cfg)
            }
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    public func connect() async throws {
        _ = try await listDirectory(at: RemoteInputValidator.normalizeRemotePath(bookmark.initialPath))
    }

    public func disconnect() async {
        session.invalidateAndCancel()
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteItem] {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let (bucket, prefix) = resolveBucketAndKey(for: normPath)

        // 当未指定 bucket 且位于根目录 "/" 时列出全部 Bucket
        if bucket.isEmpty {
            let url = try buildS3URL(bucket: nil, key: nil, queryItems: [])
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            AWSSigV4Signer.sign(request: &req, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.emptyPayloadSHA256)
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, allowed: [200], path: normPath)
            return Self.parseListBucketsXML(data)
        }

        let cleanPrefix = prefix.isEmpty ? "" : (prefix.hasSuffix("/") ? prefix : prefix + "/")
        var allItems: [RemoteItem] = []
        var seenPaths = Set<String>()
        var continuationToken: String? = nil
        let maxPages = 20 // 最高支持 20 页 = 20,000 对象

        for _ in 0..<maxPages {
            var query = [
                URLQueryItem(name: "list-type", value: "2"),
                URLQueryItem(name: "delimiter", value: "/")
            ]
            if !cleanPrefix.isEmpty {
                query.append(URLQueryItem(name: "prefix", value: cleanPrefix))
            }
            if let token = continuationToken, !token.isEmpty {
                query.append(URLQueryItem(name: "continuation-token", value: token))
            }
            let url = try buildS3URL(bucket: bucket, key: nil, queryItems: query)
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            AWSSigV4Signer.sign(request: &req, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.emptyPayloadSHA256)
            let (data, resp) = try await session.data(for: req)
            try validateHTTP(resp, allowed: [200], path: normPath)
            let page = Self.parseListObjectsV2Page(data, bucket: bucket, includeBucketInPath: defaultBucket.isEmpty, requestedPrefix: cleanPrefix)
            for item in page.items where seenPaths.insert(item.path).inserted {
                allItems.append(item)
            }
            if page.isTruncated, let next = page.nextContinuationToken, !next.isEmpty {
                continuationToken = next
            } else {
                break
            }
        }
        return allItems
    }

    public func download(remotePath: String, to localURL: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let (bucket, key) = resolveBucketAndKey(for: normPath)
        guard !bucket.isEmpty, !key.isEmpty else {
            throw RemoteVFSError.invalidInput(L("S3 下载路径必须包含有效的 Bucket 与对象键。", "S3 download path must contain a valid bucket and object key."))
        }
        let url = try buildS3URL(bucket: bucket, key: key, queryItems: [])
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        AWSSigV4Signer.sign(request: &req, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.emptyPayloadSHA256)
        let (tempURL, resp) = try await session.download(for: req)
        try validateHTTP(resp, allowed: [200], path: normPath)
        let finalURL = try RemoteAtomicDownloadMover.commitDownloadedFile(from: tempURL, to: localURL)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path),
           let sz = (attrs[.size] as? NSNumber)?.int64Value {
            progress?(sz, sz)
        }
    }

    public func upload(localURL: URL, to remotePath: String, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let (bucket, key) = resolveBucketAndKey(for: normPath)
        guard !bucket.isEmpty, !key.isEmpty else {
            throw RemoteVFSError.invalidInput(L("S3 上传路径必须包含有效的 Bucket 与对象键。", "S3 upload path must contain a valid bucket and object key."))
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        if fileSize >= Self.multipartThresholdBytes {
            try await multipartUpload(localURL: localURL, fileSize: fileSize, bucket: bucket, key: key, progress: progress)
            return
        }

        let url = try buildS3URL(bucket: bucket, key: key, queryItems: [])
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        AWSSigV4Signer.sign(request: &req, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.unsignedPayload)
        let (_, resp) = try await session.upload(for: req, fromFile: localURL)
        try validateHTTP(resp, allowed: [200, 201, 204], path: normPath)
        progress?(fileSize, fileSize)
    }

    /// 大文件（>= 50 MB）分片上传，任意分片失败时自动调用 AbortMultipartUpload 清理碎片
    private func multipartUpload(
        localURL: URL,
        fileSize: Int64,
        bucket: String,
        key: String,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws {
        let initURL = try buildS3URL(bucket: bucket, key: key, queryItems: [URLQueryItem(name: "uploads", value: "")])
        var initReq = URLRequest(url: initURL)
        initReq.httpMethod = "POST"
        AWSSigV4Signer.sign(request: &initReq, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.emptyPayloadSHA256)
        let (initData, initResp) = try await session.data(for: initReq)
        try validateHTTP(initResp, allowed: [200], path: key)
        guard let uploadID = Self.extractXMLTag("UploadId", from: initData), !uploadID.isEmpty else {
            throw RemoteVFSError.networkError(L("S3 分片上传初始化未返回 UploadId。", "S3 InitiateMultipartUpload did not return an UploadId."))
        }

        var completedParts: [(partNumber: Int, etag: String)] = []
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }

        do {
            var partNumber = 1
            var uploadedBytes: Int64 = 0
            while true {
                let chunk = try handle.read(upToCount: Self.multipartPartSizeBytes) ?? Data()
                if chunk.isEmpty { break }

                let partURL = try buildS3URL(bucket: bucket, key: key, queryItems: [
                    URLQueryItem(name: "partNumber", value: "\(partNumber)"),
                    URLQueryItem(name: "uploadId", value: uploadID)
                ])
                var partReq = URLRequest(url: partURL)
                partReq.httpMethod = "PUT"
                let chunkHash = AWSSigV4Signer.sha256Hex(chunk)
                AWSSigV4Signer.sign(request: &partReq, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: chunkHash)
                let (_, partResp) = try await session.upload(for: partReq, from: chunk)
                try validateHTTP(partResp, allowed: [200], path: key)
                let etag = (partResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag") ?? "\"\""
                completedParts.append((partNumber, etag))
                uploadedBytes += Int64(chunk.count)
                progress?(uploadedBytes, fileSize)
                partNumber += 1
            }

            // CompleteMultipartUpload
            let partsXML = completedParts.map { "<Part><PartNumber>\($0.partNumber)</PartNumber><ETag>\($0.etag)</ETag></Part>" }.joined()
            let completeBody = Data("<CompleteMultipartUpload>\(partsXML)</CompleteMultipartUpload>".utf8)
            let completeURL = try buildS3URL(bucket: bucket, key: key, queryItems: [URLQueryItem(name: "uploadId", value: uploadID)])
            var completeReq = URLRequest(url: completeURL)
            completeReq.httpMethod = "POST"
            completeReq.setValue("application/xml", forHTTPHeaderField: "Content-Type")
            completeReq.httpBody = completeBody
            AWSSigV4Signer.sign(request: &completeReq, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.sha256Hex(completeBody))
            let (_, completeResp) = try await session.data(for: completeReq)
            try validateHTTP(completeResp, allowed: [200], path: key)
        } catch {
            // 任何异常立即中止分片上传，防止云端遗留未提交计费碎片
            if let abortURL = try? buildS3URL(bucket: bucket, key: key, queryItems: [URLQueryItem(name: "uploadId", value: uploadID)]) {
                var abortReq = URLRequest(url: abortURL)
                abortReq.httpMethod = "DELETE"
                AWSSigV4Signer.sign(request: &abortReq, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.emptyPayloadSHA256)
                _ = try? await session.data(for: abortReq)
            }
            throw error
        }
    }

    public func createDirectory(at remotePath: String) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let (bucket, key) = resolveBucketAndKey(for: normPath)
        guard !bucket.isEmpty, !key.isEmpty else {
            throw RemoteVFSError.invalidInput(L("S3 创建目录需要有效的 Bucket 与前缀名。", "Creating an S3 folder requires a valid bucket and prefix."))
        }
        let dirKey = key.hasSuffix("/") ? key : key + "/"
        let url = try buildS3URL(bucket: bucket, key: dirKey, queryItems: [])
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        AWSSigV4Signer.sign(request: &req, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.emptyPayloadSHA256)
        let (_, resp) = try await session.data(for: req)
        try validateHTTP(resp, allowed: [200, 201, 204], path: normPath)
    }

    public func delete(remotePath: String, isDirectory: Bool) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let (bucket, key) = resolveBucketAndKey(for: normPath)
        guard !bucket.isEmpty, !key.isEmpty else {
            throw RemoteVFSError.invalidInput(L("S3 删除对象需要有效的 Bucket 与对象键。", "Deleting an S3 object requires a valid bucket and key."))
        }
        if !isDirectory {
            try await deleteSingleObject(bucket: bucket, key: key, displayPath: normPath)
            return
        }

        // 非空 S3 目录删除：分页枚举该前缀下的全部对象键并逐批删除（含目录占位对象）
        let dirPrefix = key.hasSuffix("/") ? key : key + "/"
        var keysToDelete: [String] = []
        var continuationToken: String? = nil
        for _ in 0..<20 {
            var query = [
                URLQueryItem(name: "list-type", value: "2"),
                URLQueryItem(name: "prefix", value: dirPrefix)
            ]
            if let token = continuationToken, !token.isEmpty {
                query.append(URLQueryItem(name: "continuation-token", value: token))
            }
            let listURL = try buildS3URL(bucket: bucket, key: nil, queryItems: query)
            var listReq = URLRequest(url: listURL)
            listReq.httpMethod = "GET"
            AWSSigV4Signer.sign(request: &listReq, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.emptyPayloadSHA256)
            let (data, resp) = try await session.data(for: listReq)
            try validateHTTP(resp, allowed: [200], path: normPath)
            let page = Self.parseRawKeysPage(data)
            keysToDelete.append(contentsOf: page.keys)
            if page.isTruncated, let next = page.nextContinuationToken, !next.isEmpty {
                continuationToken = next
            } else {
                break
            }
        }
        if !keysToDelete.contains(dirPrefix) {
            keysToDelete.append(dirPrefix)
        }
        for targetKey in keysToDelete {
            try await deleteSingleObject(bucket: bucket, key: targetKey, displayPath: normPath)
        }
    }

    private func deleteSingleObject(bucket: String, key: String, displayPath: String) async throws {
        let url = try buildS3URL(bucket: bucket, key: key, queryItems: [])
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        AWSSigV4Signer.sign(request: &req, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.emptyPayloadSHA256)
        let (_, resp) = try await session.data(for: req)
        try validateHTTP(resp, allowed: [200, 202, 204], path: displayPath)
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        let (oldBucket, oldKey) = resolveBucketAndKey(for: RemoteInputValidator.normalizeRemotePath(oldPath))
        let (newBucket, newKey) = resolveBucketAndKey(for: RemoteInputValidator.normalizeRemotePath(newPath))
        guard !oldBucket.isEmpty, !oldKey.isEmpty, !newBucket.isEmpty, !newKey.isEmpty else {
            throw RemoteVFSError.invalidInput(L("S3 重命名路径无效。", "Invalid S3 rename paths."))
        }
        let dstURL = try buildS3URL(bucket: newBucket, key: newKey, queryItems: [])
        var copyReq = URLRequest(url: dstURL)
        copyReq.httpMethod = "PUT"
        let encodedSource = "/\(oldBucket)/\(AWSSigV4Signer.awsURIEncode(oldKey, encodeSlash: false))"
        copyReq.setValue(encodedSource, forHTTPHeaderField: "x-amz-copy-source")
        AWSSigV4Signer.sign(request: &copyReq, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, region: region, payloadHash: AWSSigV4Signer.emptyPayloadSHA256)
        let (_, copyResp) = try await session.data(for: copyReq)
        try validateHTTP(copyResp, allowed: [200], path: newPath)
        try await delete(remotePath: oldPath, isDirectory: false)
    }

    // MARK: - URL & Bucket/Key Resolution

    private func resolveBucketAndKey(for normalizedPath: String) -> (bucket: String, key: String) {
        let stripped = normalizedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !defaultBucket.isEmpty {
            return (defaultBucket, stripped)
        }
        if stripped.isEmpty { return ("", "") }
        let parts = stripped.split(separator: "/", maxSplits: 1).map(String.init)
        let bucket = parts[0]
        let key = parts.count > 1 ? parts[1] : ""
        return (bucket, key)
    }

    /// 使用 AWS SigV4 严格编码构造 Query 字符串，确保 `+`/`/`/`=` 等字符与签名完全一致（防止第 2 页 continuation-token 403）
    public static func encodeS3QueryItems(_ queryItems: [URLQueryItem]) -> String {
        queryItems.map { item in
            let k = AWSSigV4Signer.awsURIEncode(item.name, encodeSlash: true)
            let v = AWSSigV4Signer.awsURIEncode(item.value ?? "", encodeSlash: true)
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    public func buildS3URL(bucket: String?, key: String?, queryItems: [URLQueryItem]) throws -> URL {
        var comps = URLComponents()
        comps.scheme = useTLS ? "https" : "http"
        let rawPath: String
        if let bucket, !bucket.isEmpty, !usePathStyle {
            comps.host = "\(bucket).\(endpointHost)"
            rawPath = key.map { $0.hasPrefix("/") ? $0 : "/\($0)" } ?? "/"
        } else {
            comps.host = endpointHost
            if let bucket, !bucket.isEmpty {
                if let key, !key.isEmpty {
                    rawPath = "/\(bucket)/\(key)"
                } else {
                    rawPath = "/\(bucket)"
                }
            } else {
                rawPath = "/"
            }
        }
        comps.percentEncodedPath = AWSSigV4Signer.awsURIEncode(rawPath, encodeSlash: false)
        if let endpointPort {
            comps.port = endpointPort
        }
        if !queryItems.isEmpty {
            comps.percentEncodedQuery = Self.encodeS3QueryItems(queryItems)
        }
        guard let url = comps.url else {
            throw RemoteVFSError.invalidInput(L("无法构建 S3 请求地址。", "Failed to construct S3 request URL."))
        }
        return url
    }

    private func validateHTTP(_ response: URLResponse, allowed: Set<Int>, path: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw RemoteVFSError.networkError(L("无效的 S3 HTTP 响应。", "Invalid S3 HTTP response."))
        }
        if allowed.contains(http.statusCode) { return }
        switch http.statusCode {
        case 401, 403: throw RemoteVFSError.authenticationFailed("S3 HTTP \(http.statusCode)")
        case 404: throw RemoteVFSError.notFound(path)
        default: throw RemoteVFSError.networkError("S3 HTTP \(http.statusCode)")
        }
    }

    // MARK: - Pure Swift S3 XML Parsers

    public struct ListObjectsV2Page: Sendable {
        public let items: [RemoteItem]
        public let isTruncated: Bool
        public let nextContinuationToken: String?
    }

    public static func parseListBucketsXML(_ data: Data) -> [RemoteItem] {
        let delegate = S3ListBucketsXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.items
    }

    public static func parseListObjectsV2Page(
        _ data: Data,
        bucket: String,
        includeBucketInPath: Bool,
        requestedPrefix: String
    ) -> ListObjectsV2Page {
        let delegate = S3ListObjectsV2XMLDelegate(
            bucket: bucket,
            includeBucketInPath: includeBucketInPath,
            requestedPrefix: requestedPrefix
        )
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return ListObjectsV2Page(
            items: delegate.items,
            isTruncated: delegate.isTruncated,
            nextContinuationToken: delegate.nextContinuationToken
        )
    }

    public static func parseListObjectsV2XML(
        _ data: Data,
        bucket: String,
        includeBucketInPath: Bool,
        requestedPrefix: String
    ) -> [RemoteItem] {
        parseListObjectsV2Page(data, bucket: bucket, includeBucketInPath: includeBucketInPath, requestedPrefix: requestedPrefix).items
    }

    private static func parseRawKeysPage(_ data: Data) -> (keys: [String], isTruncated: Bool, nextContinuationToken: String?) {
        let delegate = S3RawKeysXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return (delegate.keys, delegate.isTruncated, delegate.nextContinuationToken)
    }

    public static func extractXMLTag(_ tagName: String, from data: Data) -> String? {
        let delegate = SingleTagXMLDelegate(targetTag: tagName)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.value
    }
}

private final class S3InsecureTLSDelegate: NSObject, URLSessionDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

private final class SingleTagXMLDelegate: NSObject, XMLParserDelegate {
    let targetTag: String
    var value: String?
    private var capturing = false
    private var buffer = ""
    init(targetTag: String) { self.targetTag = targetTag }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == targetTag { capturing = true; buffer = "" }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturing { buffer += string }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == targetTag {
            value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            capturing = false
        }
    }
}

private final class S3RawKeysXMLDelegate: NSObject, XMLParserDelegate {
    var keys: [String] = []
    var isTruncated = false
    var nextContinuationToken: String?
    private var inContents = false
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
        if elementName == "Contents" { inContents = true }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if inContents && elementName == "Key" && !trimmed.isEmpty {
            keys.append(trimmed)
        } else if elementName == "Contents" {
            inContents = false
        } else if elementName == "IsTruncated" {
            isTruncated = (trimmed.lowercased() == "true")
        } else if elementName == "NextContinuationToken" && !trimmed.isEmpty {
            nextContinuationToken = trimmed
        }
        currentText = ""
    }
}

private final class S3ListBucketsXMLDelegate: NSObject, XMLParserDelegate {
    var items: [RemoteItem] = []
    private let isoFormatter = ISO8601DateFormatter()
    private var inBucket = false
    private var currentText = ""
    private var name = ""
    private var creationDate: Date?

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
        if elementName == "Bucket" { inBucket = true; name = ""; creationDate = nil }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inBucket { currentText += string }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if inBucket {
            if elementName == "Name" { name = trimmed }
            else if elementName == "CreationDate" { creationDate = isoFormatter.date(from: trimmed) }
            else if elementName == "Bucket" {
                if !name.isEmpty {
                    items.append(RemoteItem(path: "/\(name)", name: name, isDirectory: true, size: 0, modificationDate: creationDate))
                }
                inBucket = false
            }
        }
        currentText = ""
    }
}

private final class S3ListObjectsV2XMLDelegate: NSObject, XMLParserDelegate {
    let bucket: String
    let includeBucketInPath: Bool
    let requestedPrefix: String
    var items: [RemoteItem] = []
    var isTruncated = false
    var nextContinuationToken: String?

    private let isoFormatter = ISO8601DateFormatter()
    private var inContents = false
    private var inCommonPrefixes = false
    private var currentText = ""
    private var key = ""
    private var size: Int64 = 0
    private var lastModified: Date?
    private var etag: String?

    init(bucket: String, includeBucketInPath: Bool, requestedPrefix: String) {
        self.bucket = bucket
        self.includeBucketInPath = includeBucketInPath
        self.requestedPrefix = requestedPrefix
    }

    private func makePath(for objKey: String) -> String {
        let clean = objKey.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if includeBucketInPath {
            return clean.isEmpty ? "/\(bucket)" : "/\(bucket)/\(clean)"
        }
        return clean.isEmpty ? "/" : "/\(clean)"
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
        if elementName == "Contents" {
            inContents = true; key = ""; size = 0; lastModified = nil; etag = nil
        } else if elementName == "CommonPrefixes" {
            inCommonPrefixes = true; key = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !inContents && !inCommonPrefixes {
            if elementName == "IsTruncated" {
                isTruncated = (trimmed.lowercased() == "true")
            } else if elementName == "NextContinuationToken" && !trimmed.isEmpty {
                nextContinuationToken = trimmed
            }
        } else if inContents {
            switch elementName {
            case "Key": key = trimmed
            case "Size": size = Int64(trimmed) ?? 0
            case "LastModified": lastModified = isoFormatter.date(from: trimmed)
            case "ETag": etag = trimmed
            case "Contents":
                if !key.isEmpty && key != requestedPrefix {
                    let isFolderMarker = key.hasSuffix("/") && size == 0
                    let relative = key.hasPrefix(requestedPrefix) ? String(key.dropFirst(requestedPrefix.count)) : key
                    let display = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if !display.isEmpty {
                        items.append(RemoteItem(
                            path: makePath(for: key),
                            name: display,
                            isDirectory: isFolderMarker,
                            size: isFolderMarker ? 0 : size,
                            modificationDate: lastModified,
                            etag: etag
                        ))
                    }
                }
                inContents = false
            default: break
            }
        } else if inCommonPrefixes {
            if elementName == "Prefix" { key = trimmed }
            else if elementName == "CommonPrefixes" {
                let relative = key.hasPrefix(requestedPrefix) ? String(key.dropFirst(requestedPrefix.count)) : key
                let display = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !display.isEmpty {
                    items.append(RemoteItem(
                        path: makePath(for: key),
                        name: display,
                        isDirectory: true,
                        size: 0
                    ))
                }
                inCommonPrefixes = false
            }
        }
        currentText = ""
    }
}
