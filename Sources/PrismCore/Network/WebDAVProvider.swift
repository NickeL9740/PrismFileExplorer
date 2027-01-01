import Foundation

/// 纯 Swift WebDAV Provider（基于原生 URLSession + XMLParser，零第三方依赖）
public final class WebDAVProvider: RemoteVFSProvider, @unchecked Sendable {
    public let bookmark: ServerBookmark
    private let password: String?
    private let baseURL: URL
    private let session: URLSession
    private let ownsSession: Bool

    public init(bookmark: ServerBookmark, password: String?, session: URLSession? = nil) throws {
        let validHost = try RemoteInputValidator.validateHost(bookmark.host)
        let validPort = try RemoteInputValidator.validatePort(bookmark.effectivePort)
        _ = try RemoteInputValidator.validateUsername(bookmark.username)

        let scheme = bookmark.useTLS ? "https" : "http"
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = validHost
        if (bookmark.useTLS && validPort != 443) || (!bookmark.useTLS && validPort != 80) {
            comps.port = validPort
        }
        guard let url = comps.url else {
            throw RemoteVFSError.invalidInput(L("无法构建 WebDAV 服务器地址。", "Failed to build WebDAV server URL."))
        }
        self.bookmark = bookmark
        self.password = password
        self.baseURL = url
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 300
            if bookmark.allowInsecureTLS {
                self.session = URLSession(configuration: cfg, delegate: WebDAVInsecureTLSDelegate(), delegateQueue: nil)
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
        let initial = RemoteInputValidator.normalizeRemotePath(bookmark.initialPath)
        _ = try await listDirectory(at: initial)
    }

    public func disconnect() async {
        session.invalidateAndCancel()
    }

    public func listDirectory(at remotePath: String) async throws -> [RemoteItem] {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        let reqURL = makeRemoteURL(for: normPath, trailingSlash: true)
        var req = URLRequest(url: reqURL)
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &req)
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:displayname/>
            <D:resourcetype/>
            <D:getcontentlength/>
            <D:getlastmodified/>
            <D:getcontenttype/>
            <D:getetag/>
          </D:prop>
        </D:propfind>
        """.utf8)

        let (data, resp) = try await session.data(for: req)
        try validateHTTPResponse(resp, allowed: [200, 207], path: normPath)
        return Self.parseMultistatusXML(data, requestedDirectoryPath: normPath)
    }

    public func download(remotePath: String, to localURL: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        var req = URLRequest(url: makeRemoteURL(for: normPath, trailingSlash: false))
        req.httpMethod = "GET"
        applyAuth(to: &req)

        let (tempURL, resp) = try await session.download(for: req)
        try validateHTTPResponse(resp, allowed: [200], path: normPath)
        let finalURL = try RemoteAtomicDownloadMover.commitDownloadedFile(from: tempURL, to: localURL)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path),
           let sz = (attrs[.size] as? NSNumber)?.int64Value {
            progress?(sz, sz)
        }
    }

    public func upload(localURL: URL, to remotePath: String, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        var req = URLRequest(url: makeRemoteURL(for: normPath, trailingSlash: false))
        req.httpMethod = "PUT"
        applyAuth(to: &req)

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let (_, resp) = try await session.upload(for: req, fromFile: localURL)
        try validateHTTPResponse(resp, allowed: [200, 201, 204], path: normPath)
        progress?(fileSize, fileSize)
    }

    public func createDirectory(at remotePath: String) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        var req = URLRequest(url: makeRemoteURL(for: normPath, trailingSlash: true))
        req.httpMethod = "MKCOL"
        applyAuth(to: &req)
        let (_, resp) = try await session.data(for: req)
        try validateHTTPResponse(resp, allowed: [200, 201, 204], path: normPath)
    }

    public func delete(remotePath: String, isDirectory: Bool) async throws {
        let normPath = RemoteInputValidator.normalizeRemotePath(remotePath)
        var req = URLRequest(url: makeRemoteURL(for: normPath, trailingSlash: isDirectory))
        req.httpMethod = "DELETE"
        applyAuth(to: &req)
        let (_, resp) = try await session.data(for: req)
        try validateHTTPResponse(resp, allowed: [200, 202, 204], path: normPath)
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        let normOld = RemoteInputValidator.normalizeRemotePath(oldPath)
        let normNew = RemoteInputValidator.normalizeRemotePath(newPath)
        var req = URLRequest(url: makeRemoteURL(for: normOld, trailingSlash: false))
        req.httpMethod = "MOVE"
        req.setValue(makeRemoteURL(for: normNew, trailingSlash: false).absoluteString, forHTTPHeaderField: "Destination")
        req.setValue("T", forHTTPHeaderField: "Overwrite")
        applyAuth(to: &req)
        let (_, resp) = try await session.data(for: req)
        try validateHTTPResponse(resp, allowed: [200, 201, 204], path: normOld)
    }

    // MARK: - Helpers

    private func makeRemoteURL(for normalizedPath: String, trailingSlash: Bool) -> URL {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        var path = normalizedPath
        if trailingSlash && !path.hasSuffix("/") {
            path += "/"
        }
        comps.path = path
        return comps.url ?? baseURL
    }

    private func applyAuth(to request: inout URLRequest) {
        guard !bookmark.username.isEmpty || !(password ?? "").isEmpty else { return }
        let cred = "\(bookmark.username):\(password ?? "")"
        let b64 = Data(cred.utf8).base64EncodedString()
        request.setValue("Basic \(b64)", forHTTPHeaderField: "Authorization")
    }

    private func validateHTTPResponse(_ response: URLResponse, allowed: Set<Int>, path: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw RemoteVFSError.networkError(L("无效的 WebDAV 响应。", "Invalid WebDAV HTTP response."))
        }
        if allowed.contains(http.statusCode) { return }
        switch http.statusCode {
        case 401, 403:
            throw RemoteVFSError.authenticationFailed("HTTP \(http.statusCode)")
        case 404:
            throw RemoteVFSError.notFound(path)
        default:
            throw RemoteVFSError.networkError("WebDAV HTTP \(http.statusCode)")
        }
    }

    // MARK: - Pure Swift WebDAV Multi-Status XML Parser

    public static func parseMultistatusXML(_ data: Data, requestedDirectoryPath: String) -> [RemoteItem] {
        let delegate = WebDAVXMLDelegate(requestedDirectoryPath: RemoteInputValidator.normalizeRemotePath(requestedDirectoryPath))
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.parse()
        return delegate.items
    }
}

private final class WebDAVInsecureTLSDelegate: NSObject, URLSessionDelegate, Sendable {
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

private final class WebDAVXMLDelegate: NSObject, XMLParserDelegate {
    let requestedDirectoryPath: String
    var items: [RemoteItem] = []

    private let rfc1123Formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()
    private let isoFormatter = ISO8601DateFormatter()

    private var inResponse = false
    private var currentElement = ""
    private var currentText = ""

    private var href = ""
    private var displayName = ""
    private var isCollection = false
    private var contentLength: Int64 = 0
    private var lastModified: Date?
    private var contentType: String?
    private var etag: String?

    init(requestedDirectoryPath: String) {
        self.requestedDirectoryPath = requestedDirectoryPath
    }

    private static func localName(of elementName: String) -> String {
        if let idx = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: idx)...]).lowercased()
        }
        return elementName.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = Self.localName(of: elementName)
        currentElement = local
        currentText = ""
        if local == "response" {
            inResponse = true
            href = ""
            displayName = ""
            isCollection = false
            contentLength = 0
            lastModified = nil
            contentType = nil
            etag = nil
        } else if inResponse && local == "collection" {
            isCollection = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inResponse else { return }
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = Self.localName(of: elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if inResponse {
            switch local {
            case "href":
                href = trimmed
            case "displayname":
                displayName = trimmed
            case "getcontentlength":
                contentLength = Int64(trimmed) ?? 0
            case "getlastmodified":
                lastModified = parseHTTPDate(trimmed)
            case "getcontenttype":
                if !trimmed.isEmpty { contentType = trimmed }
            case "getetag":
                if !trimmed.isEmpty { etag = trimmed }
            case "response":
                finalizeResponse()
                inResponse = false
            default:
                break
            }
        }
        currentText = ""
    }

    private func finalizeResponse() {
        let rawPath: String
        if let url = URL(string: href), url.scheme != nil {
            rawPath = url.path
        } else {
            rawPath = href.removingPercentEncoding ?? href
        }
        let normPath = RemoteInputValidator.normalizeRemotePath(rawPath)
        // 跳过当前请求目录自身
        if normPath == requestedDirectoryPath { return }
        let fallbackName = (normPath as NSString).lastPathComponent
        let finalName = displayName.isEmpty ? fallbackName : displayName
        guard !finalName.isEmpty, finalName != "/" else { return }
        items.append(RemoteItem(
            path: normPath,
            name: finalName,
            isDirectory: isCollection,
            size: isCollection ? 0 : contentLength,
            modificationDate: lastModified,
            permissions: isCollection ? "drwxr-xr-x" : "-rw-r--r--",
            contentType: contentType,
            etag: etag
        ))
    }

    private func parseHTTPDate(_ str: String) -> Date? {
        if let d = rfc1123Formatter.date(from: str) { return d }
        return isoFormatter.date(from: str)
    }
}
