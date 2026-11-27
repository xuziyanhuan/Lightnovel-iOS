import Foundation

/// WebDAV server configuration (stored in app-sandbox UserDefaults so uninstalling clears everything).
public struct WebDAVConfig: Codable, Equatable {
    public var serverURL: String
    public var remoteDirectory: String
    public var username: String
    public var isEnabled: Bool
    public var autoSyncProgress: Bool
    public var autoSyncSettings: Bool
    public var autoUploadBooks: Bool
    public var lastSyncDate: Date?

    public static let `default` = WebDAVConfig(
        serverURL: "",
        remoteDirectory: "PureReader",
        username: "",
        isEnabled: false,
        autoSyncProgress: true,
        autoSyncSettings: true,
        autoUploadBooks: true,
        lastSyncDate: nil
    )

    public var isConfigured: Bool {
        !normalizedServerURLString.isEmpty && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var normalizedServerURLString: String {
        var trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    public var normalizedRemoteDirectory: String {
        let parts = remoteDirectory
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        return parts.isEmpty ? "PureReader" : parts.joined(separator: "/")
    }
}

public enum WebDAVError: LocalizedError {
    case notConfigured
    case invalidURL(String)
    case unauthorized
    case notFound
    case serverError(Int, String)
    case networkError(Error)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未配置 WebDAV 服务器信息。"
        case .invalidURL(let url):
            return "服务器地址无效：\(url)"
        case .unauthorized:
            return "鉴权失败（401/403），请检查用户名或密码。"
        case .notFound:
            return "云端路径不存在（404）。"
        case .serverError(let code, let msg):
            return "服务器返回错误 \(code)：\(msg)"
        case .networkError(let err):
            return "网络连接失败：\(err.localizedDescription)"
        }
    }
}

/// A single entry returned by WebDAV `PROPFIND`.
public struct WebDAVResource: Equatable {
    public let href: String
    public let name: String
    public let isDirectory: Bool
    public let contentLength: Int64
    public let lastModified: Date?
}

/// Lightweight, zero-dependency WebDAV HTTP/XML client compatible with
/// Alist, Nextcloud, Synology NAS, Caddy, Nginx WebDAV, Jianguoyun, etc.
public final class WebDAVClient {
    public let baseURL: URL
    public let username: String
    public let password: String
    private let session: URLSession

    public init(serverURL: String, username: String, password: String, session: URLSession? = nil) throws {
        var cleaned = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") { cleaned.removeLast() }
        guard let url = URL(string: cleaned), let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https") else {
            throw WebDAVError.invalidURL(serverURL)
        }
        self.baseURL = url
        self.username = username
        self.password = password

        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 8
            cfg.timeoutIntervalForResource = 180
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
        }
    }

    private var authorizationHeader: String {
        let raw = "\(username):\(password)"
        let encoded = Data(raw.utf8).base64EncodedString()
        return "Basic \(encoded)"
    }

    /// Builds a properly percent-encoded URL for a relative path like `PureReader/books/abc_书名.epub`.
    public func makeURL(relativePath: String, isDirectory: Bool = false) -> URL {
        var url = baseURL
        let components = relativePath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        for (idx, comp) in components.enumerated() {
            let isDirComp = isDirectory || (idx < components.count - 1)
            url.appendPathComponent(comp, isDirectory: isDirComp)
        }
        return url
    }

    private func makeRequest(
        method: String,
        relativePath: String,
        isDirectory: Bool = false,
        timeoutInterval: TimeInterval = 8
    ) -> URLRequest {
        var req = URLRequest(url: makeURL(relativePath: relativePath, isDirectory: isDirectory))
        req.httpMethod = method
        req.timeoutInterval = timeoutInterval
        req.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        return req
    }

    // MARK: - Core WebDAV Operations

    /// Tests server connectivity & credentials via `PROPFIND` (Depth: 0) on the root URL.
    public func testConnection() async throws {
        var req = makeRequest(method: "PROPFIND", relativePath: "", isDirectory: true)
        req.setValue("0", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/></D:prop></D:propfind>
        """.utf8)

        let (_, http) = try await perform(req)
        if http.statusCode == 401 || http.statusCode == 403 {
            throw WebDAVError.unauthorized
        }
        // Accept 200, 207 Multi-Status, or 204
        guard (200...299).contains(http.statusCode) else {
            throw WebDAVError.serverError(http.statusCode, HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
    }

    /// Creates a remote directory (and any missing parent directories).
    public func ensureDirectory(relativePath: String) async throws {
        let segments = relativePath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        var current = ""
        for seg in segments {
            current = current.isEmpty ? seg : "\(current)/\(seg)"
            try await ensureSingleDirectory(relativePath: current)
        }
    }

    /// Creates a single remote directory level assuming its parent already exists.
    public func ensureSingleDirectory(relativePath: String) async throws {
        let req = makeRequest(method: "MKCOL", relativePath: relativePath, isDirectory: true)
        let (_, http) = try await perform(req)
        if http.statusCode == 401 || http.statusCode == 403 {
            throw WebDAVError.unauthorized
        }
        // 201 Created, 200 OK, 405 Method Not Allowed (already exists), 301/302 (exists) are all fine
        if (200...299).contains(http.statusCode) || http.statusCode == 405 || http.statusCode == 301 || http.statusCode == 302 {
            return
        }
        // Some servers return 409/403 if exists; double-check via PROPFIND Depth 0
        var probe = makeRequest(method: "PROPFIND", relativePath: relativePath, isDirectory: true)
        probe.setValue("0", forHTTPHeaderField: "Depth")
        let (_, probeHTTP) = try await perform(probe)
        if !(200...299).contains(probeHTTP.statusCode) {
            throw WebDAVError.serverError(http.statusCode, "创建目录 /\(relativePath) 失败")
        }
    }

    /// Lists files and subdirectories inside a remote directory (`PROPFIND` Depth: 1).
    public func listDirectory(relativePath: String) async throws -> [WebDAVResource] {
        var req = makeRequest(method: "PROPFIND", relativePath: relativePath, isDirectory: true)
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:resourcetype/>
            <D:getcontentlength/>
            <D:getlastmodified/>
          </D:prop>
        </D:propfind>
        """.utf8)

        let (data, http) = try await perform(req)
        if http.statusCode == 401 || http.statusCode == 403 { throw WebDAVError.unauthorized }
        if http.statusCode == 404 { return [] }
        guard (200...299).contains(http.statusCode) else {
            throw WebDAVError.serverError(http.statusCode, "目录列表获取失败")
        }

        let targetURLPath = makeURL(relativePath: relativePath, isDirectory: true).path
        let all = WebDAVPropfindXMLParser.parse(data: data)
        // Filter out the directory self-entry returned as the first <response>
        return all.filter { res in
            let resPath = (res.href.removingPercentEncoding ?? res.href).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let selfPath = targetURLPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return resPath != selfPath && !res.name.isEmpty
        }
    }

    /// Downloads raw data from a remote file. Returns `nil` if the file does not exist (404).
    public func downloadData(relativePath: String, isLargeTransfer: Bool = false) async throws -> Data? {
        let req = makeRequest(method: "GET", relativePath: relativePath, isDirectory: false, timeoutInterval: isLargeTransfer ? 35 : 8)
        let (data, http) = try await perform(req)
        if http.statusCode == 401 || http.statusCode == 403 { throw WebDAVError.unauthorized }
        if http.statusCode == 404 { return nil }
        guard (200...299).contains(http.statusCode) else {
            throw WebDAVError.serverError(http.statusCode, "下载失败")
        }
        return data
    }

    /// Uploads raw data to a remote file (`PUT`).
    public func uploadData(_ data: Data, relativePath: String, contentType: String = "application/octet-stream", isLargeTransfer: Bool = false) async throws {
        var req = makeRequest(method: "PUT", relativePath: relativePath, isDirectory: false, timeoutInterval: isLargeTransfer ? 45 : 8)
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        let (_, http) = try await perform(req)
        if http.statusCode == 401 || http.statusCode == 403 { throw WebDAVError.unauthorized }
        guard (200...299).contains(http.statusCode) else {
            throw WebDAVError.serverError(http.statusCode, "上传失败")
        }
    }

    /// Deletes a remote file if present (`DELETE`).
    public func deleteFile(relativePath: String) async throws {
        let req = makeRequest(method: "DELETE", relativePath: relativePath, isDirectory: false)
        let (_, http) = try await perform(req)
        if http.statusCode == 401 || http.statusCode == 403 { throw WebDAVError.unauthorized }
        if http.statusCode == 404 || (200...299).contains(http.statusCode) { return }
        throw WebDAVError.serverError(http.statusCode, "删除失败")
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw WebDAVError.serverError(0, "无效的 HTTP 响应")
            }
            return (data, http)
        } catch let err as WebDAVError {
            throw err
        } catch {
            throw WebDAVError.networkError(error)
        }
    }
}

// MARK: - Namespace-Agnostic WebDAV PROPFIND XML Parser

public final class WebDAVPropfindXMLParser: NSObject, XMLParserDelegate {
    private var resources: [WebDAVResource] = []
    private var inResponse = false
    private var currentElement = ""
    private var buffer = ""

    private var href = ""
    private var isCollection = false
    private var contentLength: Int64 = 0
    private var lastModified: Date?

    private static let rfc1123Formatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return df
    }()

    public static func parse(data: Data) -> [WebDAVResource] {
        let handler = WebDAVPropfindXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        return handler.resources
    }

    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        currentElement = local
        buffer = ""
        if local == "response" {
            inResponse = true
            href = ""
            isCollection = false
            contentLength = 0
            lastModified = nil
        } else if local == "collection", inResponse {
            isCollection = true
        }
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inResponse { buffer += string }
    }

    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)

        if inResponse {
            switch local {
            case "href":
                if href.isEmpty { href = trimmed }
            case "getcontentlength":
                if let val = Int64(trimmed) { contentLength = val }
            case "getlastmodified":
                lastModified = Self.rfc1123Formatter.date(from: trimmed)
            case "response":
                let decodedHref = href.removingPercentEncoding ?? href
                let clean = decodedHref.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let name = clean.components(separatedBy: "/").last ?? ""
                let dirFlag = isCollection || decodedHref.hasSuffix("/")
                resources.append(WebDAVResource(
                    href: decodedHref,
                    name: name,
                    isDirectory: dirFlag,
                    contentLength: contentLength,
                    lastModified: lastModified
                ))
                inResponse = false
            default:
                break
            }
        }
        currentElement = ""
        buffer = ""
    }
}
