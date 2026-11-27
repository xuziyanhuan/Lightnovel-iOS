import Foundation
import CryptoKit

/// Offline-first `BookDataSource` for Wenku8 light novels:
/// - Reads TOC from `PureReaderBooks/wenku8/{aid}/manifest.json`
/// - Serves chapters instantly from `chapters/{cid}.json` when cached
/// - On cache miss, fetches directly from Wenku8 static HTML via `Wenku8Client` and atomically caches to disk
/// - Works seamlessly with `ChapterCacheManager`'s background neighbor prefetching so turning to the next chapter is instant
public final class Wenku8BookDataSource: BookDataSource {
    public let aid: Int
    public let bookDirectory: URL
    public private(set) var manifest: Wenku8BookManifest
    public private(set) var chapters: [ChapterMeta]

    private let client: Wenku8Client
    private let fileManager: FileManager
    private let chaptersDirectory: URL
    private let memoryLock = NSLock()
    private var memoryChapters: [Int: Wenku8ParsedChapter] = [:]

    public var bookTitle: String? { manifest.metadata.title }
    public var bookAuthor: String? { manifest.metadata.author }
    public var prefersLazyPrefetch: Bool { true }

    public init(
        aid: Int,
        bookDirectory: URL,
        client: Wenku8Client = .shared,
        fileManager: FileManager = .default
    ) throws {
        self.aid = aid
        self.bookDirectory = bookDirectory
        self.client = client
        self.fileManager = fileManager
        self.chaptersDirectory = bookDirectory.appendingPathComponent("chapters", isDirectory: true)
        try? fileManager.createDirectory(at: chaptersDirectory, withIntermediateDirectories: true)

        let manifestURL = bookDirectory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL) else {
            throw Wenku8Error.missingManifest
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = try decoder.decode(Wenku8BookManifest.self, from: data)
        self.manifest = loaded
        self.chapters = Self.buildChapterMetas(from: loaded.chapters)
    }

    public static func buildChapterMetas(from entries: [Wenku8ChapterEntry]) -> [ChapterMeta] {
        entries.enumerated().map { idx, entry in
            ChapterMeta(
                index: idx,
                title: entry.displayTitle,
                sourceRef: String(entry.cid),
                estimatedLength: 3200
            )
        }
    }

    public func chapterEntry(at index: Int) -> Wenku8ChapterEntry? {
        guard index >= 0, index < manifest.chapters.count else { return nil }
        return manifest.chapters[index]
    }

    public func chapterCacheURL(cid: Int) -> URL {
        chaptersDirectory.appendingPathComponent("\(cid).json")
    }

    public func isChapterCached(cid: Int) -> Bool {
        fileManager.fileExists(atPath: chapterCacheURL(cid: cid).path)
    }

    public func isChapterCachedLocally(at index: Int) -> Bool {
        guard let entry = chapterEntry(at: index) else { return false }
        return isChapterCached(cid: entry.cid)
    }

    public var cachedChapterCount: Int {
        manifest.chapters.reduce(0) { count, ch in
            count + (isChapterCached(cid: ch.cid) ? 1 : 0)
        }
    }

    /// Returns cached illustration URLs for a chapter if already loaded/cached.
    public func illustrationURLs(at chapterIndex: Int) -> [String] {
        guard let entry = chapterEntry(at: chapterIndex) else { return [] }
        memoryLock.lock()
        if let cached = memoryChapters[entry.cid] {
            memoryLock.unlock()
            return cached.imageURLs
        }
        memoryLock.unlock()

        if let disk = loadCachedChapterFromDisk(cid: entry.cid) {
            memoryLock.lock()
            memoryChapters[entry.cid] = disk
            memoryLock.unlock()
            return disk.imageURLs
        }
        return []
    }

    // MARK: - BookDataSource

    public func loadChapterContent(at index: Int) -> ChapterContent {
        guard let entry = chapterEntry(at: index) else {
            return ChapterContent(index: index, title: "", paragraphs: [])
        }
        let cid = entry.cid

        // 1. Memory cache
        memoryLock.lock()
        if let mem = memoryChapters[cid] {
            memoryLock.unlock()
            let cleanParagraphs = mem.imageURLs.isEmpty
                ? mem.paragraphs
                : mem.paragraphs.filter { !Wenku8HTMLParser.isLegacyIllustrationHint($0) }
            return ChapterContent(index: index, title: entry.displayTitle, paragraphs: cleanParagraphs, imageURLs: mem.imageURLs)
        }
        memoryLock.unlock()

        // 2. Permanent local disk cache
        if let disk = loadCachedChapterFromDisk(cid: cid) {
            let cleanParagraphs = disk.imageURLs.isEmpty
                ? disk.paragraphs
                : disk.paragraphs.filter { !Wenku8HTMLParser.isLegacyIllustrationHint($0) }
            let normalized = Wenku8ParsedChapter(paragraphs: cleanParagraphs, imageURLs: disk.imageURLs)
            memoryLock.lock()
            memoryChapters[cid] = normalized
            memoryLock.unlock()
            return ChapterContent(index: index, title: entry.displayTitle, paragraphs: normalized.paragraphs, imageURLs: normalized.imageURLs)
        }

        // 3. Direct static HTML fetch + atomic cache write
        do {
            let parsed = try client.fetchChapterSync(
                aid: aid,
                cid: cid,
                preferredHost: manifest.metadata.preferredHost
            )
            saveChapterToDisk(parsed, cid: cid)
            memoryLock.lock()
            memoryChapters[cid] = parsed
            memoryLock.unlock()
            return ChapterContent(index: index, title: entry.displayTitle, paragraphs: parsed.paragraphs, imageURLs: parsed.imageURLs)
        } catch {
            return ChapterContent(
                index: index,
                title: entry.displayTitle,
                paragraphs: [
                    "本章加载失败：\(error.localizedDescription)",
                    "如遇站点短暂流控，请稍等 2 秒后点击下方「重新加载本章」重试。"
                ],
                imageURLs: [],
                isLoadError: true
            )
        }
    }

    // MARK: - Single-Request Full-Book Hydration (`dl2.wenku8.com`) & Incremental Resumable Caching

    /// Result summary of an incremental full-book offline cache run.
    public struct BatchCacheResult: Sendable, Equatable {
        public let downloaded: Int
        public let skippedAlreadyCached: Int
        public let failed: Int
        public let remainingUncached: Int
        public let total: Int
        public let stoppedEarlyDueToErrors: Bool

        public var cachedTotal: Int { max(0, total - remainingUncached) }
        public var isFullyCached: Bool { total > 0 && remainingUncached == 0 }
    }

    /// Attempts a single HTTP GET to `dl2.wenku8.com/txtutf8/{dir}/{aid}.txt` and splits all matched
    /// uncached text chapters straight into local disk cache (`chapters/{cid}.json`), never overwriting
    /// chapters already present on disk.
    /// Returns the number of newly cached chapters (`0` on rate-limit or unavailable TXT, never throws).
    @discardableResult
    public func hydrateFromFullBookTXTIfNeeded(minimumUncachedTextChapters: Int = 1) async -> Int {
        let uncachedTextChapters = manifest.chapters.filter {
            !Wenku8HTMLParser.isIllustrationTitle($0.title) && !isChapterCached(cid: $0.cid)
        }
        guard uncachedTextChapters.count >= minimumUncachedTextChapters else { return 0 }

        guard let fullText = try? await client.fetchFullBookUTF8Text(aid: aid) else {
            return 0
        }
        let splitMap = Wenku8HTMLParser.splitFullBookText(fullText, matching: manifest.chapters)
        guard !splitMap.isEmpty else { return 0 }

        var newlySaved = 0
        for (cid, paragraphs) in splitMap {
            if isChapterCached(cid: cid) { continue }
            let parsed = Wenku8ParsedChapter(paragraphs: paragraphs, imageURLs: [])
            saveChapterToDisk(parsed, cid: cid)
            memoryLock.withLock {
                memoryChapters[cid] = parsed
            }
            newlySaved += 1
        }
        return newlySaved
    }

    /// Incrementally caches ONLY chapters that are not yet stored on disk (`chapters/{cid}.json`).
    /// - When `includeIllustrations` is `false`, skips illustration chapters and all image downloads for
    ///   near-instant, rate-limit-safe text-only offline caching.
    /// - Never re-downloads already cached chapters (resumes cleanly after failures or catalog updates).
    /// - Only pulls the single-request full-book TXT when many uncached text chapters remain (>= 12),
    ///   so incremental updates or small failure retries fetch strictly the missing chapters.
    /// - Persists every chapter atomically to disk immediately upon download and stops early after
    ///   3 consecutive failures so partial progress is preserved for the next resume.
    public func cacheAllUncachedChapters(
        includeIllustrations: Bool = true,
        politeDelayNanoseconds: UInt64 = 500_000_000,
        onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) -> Void
    ) async -> BatchCacheResult {
        let entries = includeIllustrations
            ? manifest.chapters
            : manifest.chapters.filter { !Wenku8HTMLParser.isIllustrationTitle($0.title) }
        let total = entries.count
        guard total > 0 else {
            return BatchCacheResult(
                downloaded: 0,
                skippedAlreadyCached: 0,
                failed: 0,
                remainingUncached: 0,
                total: 0,
                stoppedEarlyDueToErrors: false
            )
        }

        let initialMissing = entries.filter { !isChapterCached(cid: $0.cid) }
        let initiallyCached = total - initialMissing.count

        // Fast path: everything in the requested scope is already cached locally — zero chapter network requests!
        if initialMissing.isEmpty {
            if includeIllustrations {
                await cacheMissingIllustrationImagesIfNeeded(for: entries)
            }
            onProgress(total, total)
            return BatchCacheResult(
                downloaded: 0,
                skippedAlreadyCached: total,
                failed: 0,
                remainingUncached: 0,
                total: total,
                stoppedEarlyDueToErrors: false
            )
        }

        // Report starting baseline immediately so UI never resets back to 0/N on resume
        onProgress(initiallyCached, total)

        var downloaded = 0
        let uncachedTextCount = initialMissing.filter { !Wenku8HTMLParser.isIllustrationTitle($0.title) }.count
        // Only use full-book TXT bulk hydration when a substantial chunk of text chapters is missing
        if uncachedTextCount >= 12 {
            let bulkCount = await hydrateFromFullBookTXTIfNeeded(minimumUncachedTextChapters: 12)
            downloaded += bulkCount
        }

        let remainingAfterBulk = entries.filter { !isChapterCached(cid: $0.cid) }
        var completed = total - remainingAfterBulk.count
        onProgress(completed, total)

        var failed = 0
        var consecutiveFailures = 0
        var stoppedEarly = false

        for entry in remainingAfterBulk {
            if Task.isCancelled { break }
            if isChapterCached(cid: entry.cid) {
                completed += 1
                onProgress(completed, total)
                continue
            }

            var fetched: Wenku8ParsedChapter?
            for attempt in 0..<2 {
                if Task.isCancelled { break }
                do {
                    fetched = try await client.fetchChapter(
                        aid: aid,
                        cid: entry.cid,
                        preferredHost: manifest.metadata.preferredHost
                    )
                    break
                } catch {
                    if attempt == 0, politeDelayNanoseconds > 0 {
                        try? await Task.sleep(nanoseconds: politeDelayNanoseconds * 2)
                    }
                }
            }

            if let parsed = fetched {
                saveChapterToDisk(parsed, cid: entry.cid)
                memoryLock.withLock {
                    memoryChapters[entry.cid] = parsed
                }
                if includeIllustrations && !parsed.imageURLs.isEmpty {
                    await cacheMissingIllustrationImages(urls: parsed.imageURLs)
                }
                downloaded += 1
                completed += 1
                consecutiveFailures = 0
                onProgress(completed, total)
            } else {
                failed += 1
                consecutiveFailures += 1
                if consecutiveFailures >= 3 {
                    stoppedEarly = true
                    break
                }
            }

            if politeDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: politeDelayNanoseconds)
            }
        }

        // Only cache missing illustration image files when user opted to include illustrations
        if includeIllustrations && !stoppedEarly && !Task.isCancelled {
            await cacheMissingIllustrationImagesIfNeeded(for: entries)
        }

        let finalRemaining = entries.filter { !isChapterCached(cid: $0.cid) }.count
        return BatchCacheResult(
            downloaded: downloaded,
            skippedAlreadyCached: initiallyCached,
            failed: failed,
            remainingUncached: finalRemaining,
            total: total,
            stoppedEarlyDueToErrors: stoppedEarly
        )
    }

    /// Best-effort incremental caching of missing illustration `.jpg` files into `images/{sha256_prefix12}.jpg`.
    private func cacheMissingIllustrationImagesIfNeeded(for entries: [Wenku8ChapterEntry]) async {
        for entry in entries {
            if Task.isCancelled { break }
            guard let cached = loadCachedChapterFromDisk(cid: entry.cid), !cached.imageURLs.isEmpty else { continue }
            await cacheMissingIllustrationImages(urls: cached.imageURLs)
        }
    }

    private func cacheMissingIllustrationImages(urls: [String]) async {
        let imagesDir = bookDirectory.appendingPathComponent("images", isDirectory: true)
        try? fileManager.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        let referer = Wenku8Client.catalogIndexURL(aid: aid)?.absoluteString

        for urlString in urls {
            if Task.isCancelled { break }
            let digest = SHA256.hash(data: Data(urlString.utf8))
            let name = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
            let fileURL = imagesDir.appendingPathComponent("\(name).jpg")
            if fileManager.fileExists(atPath: fileURL.path) { continue }
            if let data = try? await client.fetchImageData(urlString: urlString, referer: referer), !data.isEmpty {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    // MARK: - Disk Persistence Helpers

    private func loadCachedChapterFromDisk(cid: Int) -> Wenku8ParsedChapter? {
        let url = chapterCacheURL(cid: cid)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Wenku8ParsedChapter.self, from: data)
    }

    private func saveChapterToDisk(_ chapter: Wenku8ParsedChapter, cid: Int) {
        guard !chapter.paragraphs.isEmpty || !chapter.imageURLs.isEmpty else { return }
        let url = chapterCacheURL(cid: cid)
        if let data = try? JSONEncoder().encode(chapter) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
