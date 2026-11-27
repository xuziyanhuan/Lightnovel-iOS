import Foundation

/// Direct (no-proxy, no-relay) HTTP client for Wenku8 static web content:
/// - Book detail: `https://{host}/book/{aid}.htm`
/// - Catalog index: `https://{host}/novel/{aid/1000}/{aid}/index.htm`
/// - Chapter HTML & illustrations: `https://{host}/novel/{aid/1000}/{aid}/{cid}.htm`
/// - Cover & illustration images: direct HTTPS GET
///
/// Anti-429 engineering:
/// 1. Prefers `www.wenku8.cc` (direct nginx origin, no Cloudflare 1015 rate-limit) for static content,
///    with automatic fallback to `www.wenku8.net`.
/// 2. Enforces per-host polite spacing (never fires concurrent bursts at Cloudflare).
/// 3. On HTTP 429, places that host into a short cooldown and immediately fails over to the alternate host,
///    with bounded backoff retry if all hosts report 429.
/// 4. Shares `HTTPCookieStorage.shared` so cookies from the user's in-app `WKWebView` login are automatically sent.
public final class Wenku8Client {
    public static let shared = Wenku8Client()

    /// Direct nginx static origin (fast, no Cloudflare 1015 burst limit).
    public static let defaultHost = "www.wenku8.cc"
    /// Secondary Cloudflare-fronted origin.
    public static let fallbackHost = "www.wenku8.net"
    public static let availableHosts = [defaultHost, fallbackHost]

    private let session: URLSession
    private let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    private let throttleEnabled: Bool

    private let stateLock = NSLock()
    private var lastRequestTimeByHost: [String: TimeInterval] = [:]
    private var rateLimitCooldownUntilByHost: [String: TimeInterval] = [:]

    public init(session: URLSession? = nil, enablePoliteThrottling: Bool? = nil) {
        if let session {
            self.session = session
            // Default to no artificial sleep in custom/mock test sessions unless explicitly requested
            self.throttleEnabled = enablePoliteThrottling ?? false
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 20
            cfg.timeoutIntervalForResource = 90
            cfg.httpMaximumConnectionsPerHost = 2
            cfg.httpCookieStorage = .shared
            cfg.httpShouldSetCookies = true
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
            self.throttleEnabled = enablePoliteThrottling ?? true
        }
    }

    // MARK: - URL Builders

    public static func bookDetailURL(aid: Int, host: String = defaultHost) -> URL? {
        URL(string: "https://\(host)/book/\(aid).htm")
    }

    public static func catalogIndexURL(aid: Int, host: String = defaultHost) -> URL? {
        URL(string: "https://\(host)/novel/\(aid / 1000)/\(aid)/index.htm")
    }

    public static func chapterURL(aid: Int, cid: Int, host: String = defaultHost) -> URL? {
        URL(string: "https://\(host)/novel/\(aid / 1000)/\(aid)/\(cid).htm")
    }

    public static func fullBookTextURL(aid: Int) -> URL? {
        URL(string: "https://dl2.wenku8.com/txtutf8/\(aid / 1000)/\(aid).txt")
    }

    // MARK: - High-Level Async APIs

    /// Downloads the entire book's UTF-8 TXT in a single HTTP request (`dl2.wenku8.com/txtutf8/{dir}/{aid}.txt`).
    /// This turns 100-300 individual chapter requests into 1 request, preventing rate limits during reading.
    public func fetchFullBookUTF8Text(aid: Int) async throws -> String {
        guard aid > 0, let url = Self.fullBookTextURL(aid: aid) else { throw Wenku8Error.invalidAid }
        let host = "dl2.wenku8.com"
        let now = Date().timeIntervalSince1970
        let cooledUntil: TimeInterval = stateLock.withLock { rateLimitCooldownUntilByHost[host] ?? 0 }
        if cooledUntil > now {
            throw Wenku8Error.httpStatus(429)
        }
        let data = try await getBytesOnce(url: url, host: host, referer: "https://\(Self.defaultHost)/")
        guard data.count >= 64 else {
            throw Wenku8Error.networkFailure("整本正文内容为空")
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return Wenku8HTMLParser.decodeHTML(data)
    }

    /// Fetches book metadata (or reuses `existingMetadata` captured from WKWebView to save a request)
    /// and the full volume/chapter catalog sequentially (never bursts concurrent requests).
    public func fetchBookDetailAndCatalog(
        aid: Int,
        preferredHost: String? = nil,
        existingMetadata: Wenku8BookMetadata? = nil,
        existingCatalog: [Wenku8ChapterEntry]? = nil
    ) async throws -> (Wenku8BookMetadata, [Wenku8ChapterEntry]) {
        guard aid > 0 else { throw Wenku8Error.invalidAid }

        if let reusedMeta = existingMetadata,
           reusedMeta.aid == aid,
           !reusedMeta.title.isEmpty,
           let reusedCatalog = existingCatalog,
           !reusedCatalog.isEmpty {
            return (reusedMeta, reusedCatalog)
        }

        let hosts = orderedContentHosts(preferred: preferredHost)
        var lastError: Error = Wenku8Error.networkFailure("无法连接轻小说文库")

        for host in hosts {
            guard let detailURL = Self.bookDetailURL(aid: aid, host: host),
                  let indexURL = Self.catalogIndexURL(aid: aid, host: host) else {
                continue
            }
            do {
                let meta: Wenku8BookMetadata
                if var reused = existingMetadata, reused.aid == aid, !reused.title.isEmpty {
                    reused.preferredHost = host
                    meta = reused
                } else {
                    let dBytes = try await getBytesWithRetry(url: detailURL, host: host, referer: "https://\(host)/")
                    let detailHTML = Wenku8HTMLParser.decodeHTML(dBytes)
                    meta = Wenku8HTMLParser.parseBookDetail(html: detailHTML, aid: aid, host: host)
                }

                let chapters: [Wenku8ChapterEntry]
                if let reusedCatalog = existingCatalog, !reusedCatalog.isEmpty {
                    chapters = reusedCatalog
                } else {
                    let iBytes = try await getBytesWithRetry(url: indexURL, host: host, referer: detailURL.absoluteString)
                    let indexHTML = Wenku8HTMLParser.decodeHTML(iBytes)
                    chapters = Wenku8HTMLParser.parseCatalog(html: indexHTML)
                }
                guard !chapters.isEmpty else {
                    lastError = Wenku8Error.emptyCatalog
                    continue
                }
                return (meta, chapters)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Lightweight metadata-only fetch (used when importing by AID directly without an open book page).
    public func fetchBookMetadata(aid: Int, preferredHost: String? = nil) async throws -> Wenku8BookMetadata {
        guard aid > 0 else { throw Wenku8Error.invalidAid }
        let hosts = orderedContentHosts(preferred: preferredHost)
        var lastError: Error = Wenku8Error.networkFailure("无法获取作品信息")

        for host in hosts {
            guard let detailURL = Self.bookDetailURL(aid: aid, host: host) else { continue }
            do {
                let data = try await getBytesWithRetry(url: detailURL, host: host, referer: "https://\(host)/")
                let html = Wenku8HTMLParser.decodeHTML(data)
                return Wenku8HTMLParser.parseBookDetail(html: html, aid: aid, host: host)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Fetches and parses a single chapter (text paragraphs + illustration URLs),
    /// with automatic failover + single bounded backoff retry if all hosts report 429.
    public func fetchChapter(aid: Int, cid: Int, preferredHost: String? = nil) async throws -> Wenku8ParsedChapter {
        guard aid > 0, cid > 0 else { throw Wenku8Error.invalidAid }
        let hosts = orderedContentHosts(preferred: preferredHost)
        var lastError: Error = Wenku8Error.networkFailure("章节加载失败")

        for attempt in 0..<2 {
            var saw429 = false
            for host in hosts {
                guard let url = Self.chapterURL(aid: aid, cid: cid, host: host) else { continue }
                let referer = Self.catalogIndexURL(aid: aid, host: host)?.absoluteString
                do {
                    let data = try await getBytesWithRetry(url: url, host: host, referer: referer)
                    let html = Wenku8HTMLParser.decodeHTML(data)
                    return Wenku8HTMLParser.parseChapterContent(html: html)
                } catch Wenku8Error.httpStatus(429) {
                    saw429 = true
                    lastError = Wenku8Error.httpStatus(429)
                } catch {
                    lastError = error
                }
            }
            if saw429 && attempt == 0 && throttleEnabled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            break
        }
        throw lastError
    }

    /// Synchronous wrapper for `BookDataSource.loadChapterContent(at:)` with 429 backoff retry.
    public func fetchChapterSync(aid: Int, cid: Int, preferredHost: String? = nil) throws -> Wenku8ParsedChapter {
        guard aid > 0, cid > 0 else { throw Wenku8Error.invalidAid }
        let hosts = orderedContentHosts(preferred: preferredHost)
        var lastError: Error = Wenku8Error.networkFailure("章节加载失败")

        for attempt in 0..<2 {
            var saw429 = false
            for host in hosts {
                guard let url = Self.chapterURL(aid: aid, cid: cid, host: host) else { continue }
                let referer = Self.catalogIndexURL(aid: aid, host: host)?.absoluteString
                do {
                    let data = try getBytesSyncWithRetry(url: url, host: host, referer: referer)
                    let html = Wenku8HTMLParser.decodeHTML(data)
                    return Wenku8HTMLParser.parseChapterContent(html: html)
                } catch Wenku8Error.httpStatus(429) {
                    saw429 = true
                    lastError = Wenku8Error.httpStatus(429)
                } catch {
                    lastError = error
                }
            }
            if saw429 && attempt == 0 && throttleEnabled {
                Thread.sleep(forTimeInterval: 2.0)
                continue
            }
            break
        }
        throw lastError
    }

    /// Downloads cover or chapter illustration image bytes directly.
    public func fetchImageData(urlString: String, referer: String? = nil) async throws -> Data {
        var normalized = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("//") {
            normalized = "https:" + normalized
        }
        guard let url = URL(string: normalized) else { throw Wenku8Error.invalidURL }
        let host = url.host?.lowercased() ?? "img.wenku8.com"
        return try await getBytesWithRetry(url: url, host: host, referer: referer)
    }

    // MARK: - Host Priority & Cooldown Management

    /// Orders static content hosts with `www.wenku8.cc` first (direct nginx, immune to Cloudflare 1015)
    /// unless a host is currently in 429 cooldown, in which case non-cooled hosts are tried first.
    internal func orderedContentHosts(preferred: String?) -> [String] {
        var base: [String] = [Self.defaultHost, Self.fallbackHost]
        if let p = preferred?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           p.contains("wenku8"),
           !base.contains(p) {
            base.append(p)
        }
        let now = Date().timeIntervalSince1970
        let cooled: Set<String> = stateLock.withLock {
            Set(rateLimitCooldownUntilByHost.compactMap { $0.value > now ? $0.key : nil })
        }
        let healthy = base.filter { !cooled.contains($0) }
        let inCooldown = base.filter { cooled.contains($0) }
        return healthy + inCooldown
    }

    private func markRateLimited(host: String, retryAfterSeconds: TimeInterval?) {
        let cooldown = max(20.0, min(retryAfterSeconds ?? 30.0, 120.0))
        let until = Date().timeIntervalSince1970 + cooldown
        stateLock.withLock {
            rateLimitCooldownUntilByHost[host] = until
        }
    }

    private func minimumSpacingSeconds(for host: String) -> TimeInterval {
        if host.contains("wenku8.net") {
            return 1.2
        }
        if host.contains("dl2.wenku8.com") || host.contains("dl.wenku8.com") {
            return 1.5
        }
        return 0.45
    }

    private func reservePoliteDelaySeconds(for host: String) -> TimeInterval {
        guard throttleEnabled else { return 0 }
        let minGap = minimumSpacingSeconds(for: host)
        return stateLock.withLock {
            let now = Date().timeIntervalSince1970
            let last = lastRequestTimeByHost[host] ?? 0
            let nextAllowed = max(now, last + minGap)
            lastRequestTimeByHost[host] = nextAllowed
            return max(0, nextAllowed - now)
        }
    }

    // MARK: - Low-Level HTTP with 429 Failover / Backoff

    private func makeRequest(url: URL, referer: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let referer {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        return req
    }

    private func getBytesWithRetry(url: URL, host: String, referer: String?) async throws -> Data {
        let waitSec = reservePoliteDelaySeconds(for: host)
        if waitSec > 0.005 {
            try? await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
        }

        do {
            return try await getBytesOnce(url: url, host: host, referer: referer)
        } catch Wenku8Error.httpStatus(429) {
            // If this host hit 429, immediately let the caller fail over to the alternate host
            // rather than hammering the rate-limited host again; only retry in place for non-alternate image hosts.
            if !Self.availableHosts.contains(host) {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                return try await getBytesOnce(url: url, host: host, referer: referer)
            }
            throw Wenku8Error.httpStatus(429)
        }
    }

    private func getBytesOnce(url: URL, host: String, referer: String?) async throws -> Data {
        let req = makeRequest(url: url, referer: referer)
        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                if http.statusCode == 429 {
                    let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                    markRateLimited(host: host, retryAfterSeconds: retryAfter)
                }
                throw Wenku8Error.httpStatus(http.statusCode)
            }
            return data
        } catch let err as Wenku8Error {
            throw err
        } catch {
            throw Wenku8Error.networkFailure(error.localizedDescription)
        }
    }

    private func getBytesSyncWithRetry(url: URL, host: String, referer: String?) throws -> Data {
        let waitSec = reservePoliteDelaySeconds(for: host)
        if waitSec > 0.005 {
            Thread.sleep(forTimeInterval: waitSec)
        }
        return try getBytesSyncOnce(url: url, host: host, referer: referer)
    }

    private func getBytesSyncOnce(url: URL, host: String, referer: String?) throws -> Data {
        let req = makeRequest(url: url, referer: referer)
        let sem = DispatchSemaphore(value: 0)
        var resultData: Data?
        var resultError: Error?

        let task = session.dataTask(with: req) { [weak self] data, response, error in
            defer { sem.signal() }
            if let error {
                resultError = Wenku8Error.networkFailure(error.localizedDescription)
                return
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                if http.statusCode == 429 {
                    let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                    self?.markRateLimited(host: host, retryAfterSeconds: retryAfter)
                }
                resultError = Wenku8Error.httpStatus(http.statusCode)
                return
            }
            resultData = data ?? Data()
        }
        task.resume()

        let waitResult = sem.wait(timeout: .now() + 20)
        if waitResult == .timedOut {
            task.cancel()
            throw Wenku8Error.networkFailure("请求超时")
        }
        if let err = resultError {
            throw err
        }
        return resultData ?? Data()
    }
}
