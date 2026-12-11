import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Cloud Sync Wire Models

public struct CloudLibraryIndex: Codable {
    public var books: [CloudBookRecord]
    public var updatedAt: Date

    public init(books: [CloudBookRecord], updatedAt: Date = Date()) {
        self.books = books
        self.updatedAt = updatedAt
    }
}

public struct CloudBookRecord: Codable, Equatable {
    public let syncKey: String
    public var title: String
    public var author: String
    public let format: Book.Format
    public var remoteFileName: String
    public var fileSize: Int64
    public var addedAt: Date
}

public struct CloudBookState: Codable, Equatable {
    public let syncKey: String
    public var progress: ReadingProgress?
    public var bookmarks: [Bookmark]
    public var deletedBookmarks: [BookmarkDeletion]
    public var updatedAt: Date

    public init(
        syncKey: String,
        progress: ReadingProgress?,
        bookmarks: [Bookmark],
        deletedBookmarks: [BookmarkDeletion] = [],
        updatedAt: Date = Date()
    ) {
        self.syncKey = syncKey
        self.progress = progress
        self.bookmarks = bookmarks
        self.deletedBookmarks = deletedBookmarks
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        syncKey = try c.decode(String.self, forKey: .syncKey)
        progress = try c.decodeIfPresent(ReadingProgress.self, forKey: .progress)
        bookmarks = try c.decodeIfPresent([Bookmark].self, forKey: .bookmarks) ?? []
        deletedBookmarks = try c.decodeIfPresent([BookmarkDeletion].self, forKey: .deletedBookmarks) ?? []
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
    }
}

public struct CloudSettingsEnvelope: Codable, Equatable {
    public var settings: ReaderSettings
    public var updatedAt: Date
}

public struct FullSyncSummary {
    public let uploadedBooks: Int
    public let discoveredCloudBooks: Int
    public let syncedStates: Int
    public let updatedSettingsFromCloud: Bool
}

public struct BookStateSyncResult {
    public let remoteProgressApplied: ReadingProgress?
    public let bookmarksMerged: Bool
}

// MARK: - WebDAV Sync Manager

/// Coordinates bidirectional WebDAV sync for:
/// 1. Book files (`<dir>/books/<syncKey>_<title>.<ext>` + `<dir>/library.json`)
/// 2. Per-book reading progress & bookmarks (`<dir>/state/<syncKey>.json`)
/// 3. Reader preferences (`<dir>/settings.json`)
public final class WebDAVSyncManager {
    public static let shared = WebDAVSyncManager()
    public static let syncStatusDidChangeNotification = Notification.Name("PureReader.WebDAVSyncStatusDidChange")

    private let store: ReadingStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// Optional custom client factory for unit testing with mock URLProtocol.
    public var clientFactory: ((WebDAVConfig, String) throws -> WebDAVClient)?

    private struct SyncedBookFingerprint: Equatable {
        let chapterIndex: Int?
        let characterOffset: Int?
        let bookmarkIds: [String]
        let deletedBookmarkIds: [String]
    }

    private let stateLock = NSLock()
    private var ensuredLayoutKey: String?
    private var lastSyncedBookStates: [String: SyncedBookFingerprint] = [:]
    private var lastSyncedSettings: ReaderSettings?

    private var _isAutoSyncPausedForSession: Bool = false
    private var _lastFailureMessage: String?
    private var _isNetworkReachable: Bool = true
    private var hasFlushedOnLaunch: Bool = false

    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "com.purereader.netMonitor", qos: .utility)

    private var pendingProgressTasks: [String: Task<Void, Never>] = [:]
    private var pendingSettingsTask: Task<Void, Never>?

    /// Coalescing interval for periodic reading-progress pushes during continuous reading (default 30 min).
    public var progressCoalesceIntervalSeconds: TimeInterval = 1800.0
    /// Coalescing interval for standalone settings toggles.
    public var settingsCoalesceIntervalSeconds: TimeInterval = 5.0

    /// `true` once any sync fails to reach the server during the current app session.
    /// While `true`, ALL automatic sync attempts stop (0 requests) until the user manually refreshes
    /// or kills & relaunches the app.
    public var isAutoSyncPausedForSession: Bool {
        stateLock.withLock { _isAutoSyncPausedForSession }
    }

    public var lastFailureMessage: String? {
        stateLock.withLock { _lastFailureMessage }
    }

    public init(store: ReadingStore = .shared) {
        self.store = store
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601

        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.stateLock.withLock {
                self._isNetworkReachable = (path.status == .satisfied)
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    deinit {
        pathMonitor.cancel()
    }

    private func canAttemptAutoSync() -> Bool {
        if isAutoSyncPausedForSession { return false }
        // In unit tests (injected mock clientFactory), bypass live OS NWPathMonitor
        if clientFactory == nil {
            let reachable = stateLock.withLock { _isNetworkReachable }
            if !reachable {
                markAutoSyncPaused(message: "当前无网络连接")
                return false
            }
        }
        return true
    }

    private func markAutoSyncPaused(error: Error) {
        markAutoSyncPaused(message: error.localizedDescription)
    }

    private func markAutoSyncPaused(message: String) {
        var didChange = false
        stateLock.withLock {
            if !_isAutoSyncPausedForSession || _lastFailureMessage != message {
                _isAutoSyncPausedForSession = true
                _lastFailureMessage = message
                didChange = true
            }
            ensuredLayoutKey = nil
            for (_, task) in pendingProgressTasks { task.cancel() }
            pendingProgressTasks.removeAll()
            pendingSettingsTask?.cancel()
            pendingSettingsTask = nil
        }
        if didChange {
            notifySyncStatusChanged()
        }
    }

    private func markSyncHealthy() {
        var didChange = false
        stateLock.withLock {
            if _isAutoSyncPausedForSession || _lastFailureMessage != nil {
                _isAutoSyncPausedForSession = false
                _lastFailureMessage = nil
                didChange = true
            }
        }
        if didChange {
            notifySyncStatusChanged()
        }
    }

    /// Resets session pause state (e.g. after updating WebDAV server settings).
    public func resetSessionFailureState() {
        invalidateLayoutCache()
        markSyncHealthy()
    }

    private func notifySyncStatusChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.syncStatusDidChangeNotification, object: self)
        }
    }

    private func makeClient(config: WebDAVConfig? = nil, password: String? = nil) throws -> (WebDAVClient, WebDAVConfig) {
        let cfg = config ?? store.loadWebDAVConfig()
        guard cfg.isConfigured else { throw WebDAVError.notConfigured }
        let pwd = password ?? store.loadWebDAVPassword()
        let client: WebDAVClient
        if let factory = clientFactory {
            client = try factory(cfg, pwd)
        } else {
            client = try WebDAVClient(serverURL: cfg.normalizedServerURLString, username: cfg.username, password: pwd)
        }
        return (client, cfg)
    }

    private func rootPath(_ cfg: WebDAVConfig) -> String { cfg.normalizedRemoteDirectory }
    private func booksDir(_ cfg: WebDAVConfig) -> String { "\(rootPath(cfg))/books" }
    private func stateDir(_ cfg: WebDAVConfig) -> String { "\(rootPath(cfg))/state" }
    private func libraryIndexPath(_ cfg: WebDAVConfig) -> String { "\(rootPath(cfg))/library.json" }
    private func settingsPath(_ cfg: WebDAVConfig) -> String { "\(rootPath(cfg))/settings.json" }
    private func bookStatePath(_ cfg: WebDAVConfig, syncKey: String) -> String { "\(stateDir(cfg))/\(syncKey).json" }

    // MARK: - Connection Test

    public func testConnection(config: WebDAVConfig, password: String) async throws {
        do {
            let (client, cfg) = try makeClient(config: config, password: password)
            try await client.testConnection()
            invalidateLayoutCache()
            try await ensureRemoteLayout(client: client, cfg: cfg, force: true)
            markSyncHealthy()
        } catch {
            markAutoSyncPaused(error: error)
            throw error
        }
    }

    private func layoutCacheKey(for cfg: WebDAVConfig) -> String {
        "\(cfg.normalizedServerURLString)|\(cfg.normalizedRemoteDirectory)|\(cfg.username)"
    }

    private func invalidateLayoutCache() {
        stateLock.lock()
        ensuredLayoutKey = nil
        stateLock.unlock()
    }

    private func ensureRemoteLayout(client: WebDAVClient, cfg: WebDAVConfig, force: Bool = false) async throws {
        let key = layoutCacheKey(for: cfg)
        if !force {
            let alreadyEnsured = stateLock.withLock { ensuredLayoutKey == key }
            if alreadyEnsured { return }
        }
        try await client.ensureDirectory(relativePath: rootPath(cfg))
        try await client.ensureSingleDirectory(relativePath: booksDir(cfg))
        try await client.ensureSingleDirectory(relativePath: stateDir(cfg))
        stateLock.withLock { ensuredLayoutKey = key }
    }

    private func currentBookFingerprint(for book: Book) -> SyncedBookFingerprint {
        let progress = store.loadProgress(for: book.id, syncKey: book.syncKey)
        let bookmarks = store.loadBookmarks(for: book.id, syncKey: book.syncKey)
        let deletions = store.loadDeletedBookmarks(for: book.id, syncKey: book.syncKey)
        return SyncedBookFingerprint(
            chapterIndex: progress?.chapterIndex,
            characterOffset: progress?.characterOffset,
            bookmarkIds: bookmarks.map(\.id).sorted(),
            deletedBookmarkIds: deletions.map(\.id).sorted()
        )
    }

    private func isBookStateDirty(_ book: Book) -> Bool {
        let current = currentBookFingerprint(for: book)
        stateLock.lock()
        let last = lastSyncedBookStates[book.syncKey]
        stateLock.unlock()
        return last != current
    }

    private func recordSyncedBookState(
        syncKey: String,
        progress: ReadingProgress?,
        bookmarks: [Bookmark],
        deletedBookmarks: [BookmarkDeletion]
    ) {
        let fp = SyncedBookFingerprint(
            chapterIndex: progress?.chapterIndex,
            characterOffset: progress?.characterOffset,
            bookmarkIds: bookmarks.map(\.id).sorted(),
            deletedBookmarkIds: deletedBookmarks.map(\.id).sorted()
        )
        stateLock.lock()
        lastSyncedBookStates[syncKey] = fp
        stateLock.unlock()
    }

    private func isSettingsDirty() -> Bool {
        let current = store.loadSettings()
        stateLock.lock()
        let last = lastSyncedSettings
        stateLock.unlock()
        return last != current
    }

    private func recordSyncedSettings(_ settings: ReaderSettings) {
        stateLock.lock()
        lastSyncedSettings = settings
        stateLock.unlock()
    }

    // MARK: - Full Bidirectional Sync (Manual / Pull-to-Refresh)

    @discardableResult
    public func performFullSync() async throws -> FullSyncSummary {
        do {
            let (client, cfg) = try makeClient()
            guard cfg.isEnabled else { throw WebDAVError.notConfigured }

            try await ensureRemoteLayout(client: client, cfg: cfg)

            // 1. Sync Reader Settings
            let settingsPulled = try await syncSettings(client: client, cfg: cfg)

            // 2. Sync Library & Book Files
            let (uploadedCount, discoveredCount) = try await syncLibraryAndBooks(client: client, cfg: cfg)

            // 3. Sync Progress & Bookmarks for all WebDAV-eligible local/cloud books (exclude online Wenku8 books)
            var syncedStates = 0
            let allBooks = store.loadBooks().filter { $0.format != .wenku8 }
            for book in allBooks {
                _ = try await syncBookStateInternal(book: book, client: client, cfg: cfg)
                syncedStates += 1
            }

            // Record last sync timestamp & clear offline queue + session pause
            var updatedCfg = store.loadWebDAVConfig()
            updatedCfg.lastSyncDate = Date()
            store.saveWebDAVConfig(updatedCfg)
            store.clearPendingSyncQueue()
            markSyncHealthy()

            return FullSyncSummary(
                uploadedBooks: uploadedCount,
                discoveredCloudBooks: discoveredCount,
                syncedStates: syncedStates,
                updatedSettingsFromCloud: settingsPulled
            )
        } catch {
            markAutoSyncPaused(error: error)
            throw error
        }
    }

    /// Runs once on fresh app launch to flush any persisted offline changes from a prior session.
    /// If the server is unreachable, pauses all auto-sync for the session and surfaces the yellow warning badge.
    public func flushPendingQueueOnLaunchIfNeeded() {
        let cfg = store.loadWebDAVConfig()
        guard cfg.isEnabled, cfg.isConfigured else { return }

        let shouldRun = stateLock.withLock { () -> Bool in
            guard !hasFlushedOnLaunch else { return false }
            hasFlushedOnLaunch = true
            return true
        }
        guard shouldRun else { return }

        let queue = store.loadPendingSyncQueue()
        guard !queue.isEmpty else { return }
        guard canAttemptAutoSync() else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                let (client, activeCfg) = try self.makeClient(config: cfg)
                try await self.ensureRemoteLayout(client: client, cfg: activeCfg)

                if queue.dirtySettings && activeCfg.autoSyncSettings {
                    _ = try await self.syncSettings(client: client, cfg: activeCfg)
                    self.store.mutatePendingSyncQueue { $0.dirtySettings = false }
                }

                let allBooks = self.store.loadBooks()
                if activeCfg.autoSyncProgress {
                    for syncKey in queue.dirtyBookSyncKeys {
                        guard let book = allBooks.first(where: { $0.syncKey == syncKey }), book.format != .wenku8 else {
                            self.store.mutatePendingSyncQueue { $0.dirtyBookSyncKeys.remove(syncKey) }
                            continue
                        }
                        _ = try await self.syncBookStateInternal(book: book, client: client, cfg: activeCfg)
                        self.store.mutatePendingSyncQueue { $0.dirtyBookSyncKeys.remove(syncKey) }
                    }
                }

                for syncKey in queue.dirtyMetadataSyncKeys {
                    guard let book = allBooks.first(where: { $0.syncKey == syncKey }),
                          book.format != .wenku8,
                          book.remoteFileName != nil else {
                        self.store.mutatePendingSyncQueue { $0.dirtyMetadataSyncKeys.remove(syncKey) }
                        continue
                    }
                    try await self.pushBookMetadataInternal(book, client: client, cfg: activeCfg)
                    self.store.mutatePendingSyncQueue { $0.dirtyMetadataSyncKeys.remove(syncKey) }
                }

                self.markSyncHealthy()
            } catch {
                self.markAutoSyncPaused(error: error)
            }
        }
    }

    // MARK: - Single Book Upload & Download

    /// Uploads a newly imported local book file and updates cloud `library.json`.
    public func uploadBookIfAutoEnabled(_ book: Book) {
        guard book.format != .wenku8 else { return }
        let cfg = store.loadWebDAVConfig()
        guard cfg.isEnabled, cfg.isConfigured, cfg.autoUploadBooks else { return }
        guard canAttemptAutoSync() else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            _ = try? await self.uploadBookFile(book)
        }
    }

    @discardableResult
    public func uploadBookFile(_ book: Book) async throws -> Book {
        guard book.format != .wenku8 else { return book }
        let prepared = store.ensureSyncKey(for: book)
        guard let localURL = store.fileURL(for: prepared),
              let data = try? Data(contentsOf: localURL) else {
            throw BookParserError.fileNotFound
        }

        do {
            let (client, cfg) = try makeClient()
            try await ensureRemoteLayout(client: client, cfg: cfg)

            let remoteName = prepared.remoteFileName ?? Self.makeSafeRemoteFileName(for: prepared)
            let remotePath = "\(booksDir(cfg))/\(remoteName)"
            try await client.uploadData(data, relativePath: remotePath, isLargeTransfer: true)

            var updated = prepared
            updated.remoteFileName = remoteName
            updated.fileSize = Int64(data.count)
            store.markBookUploaded(syncKey: updated.syncKey, remoteFileName: remoteName, fileSize: Int64(data.count))

            try await pushBookMetadataInternal(updated, client: client, cfg: cfg)
            markSyncHealthy()
            return updated
        } catch {
            markAutoSyncPaused(error: error)
            throw error
        }
    }

    /// Downloads a cloud-only book's original TXT/EPUB file from WebDAV to local storage.
    @discardableResult
    public func downloadBookFile(_ book: Book) async throws -> Book {
        guard let remoteName = book.remoteFileName else {
            throw WebDAVError.notFound
        }
        do {
            let (client, cfg) = try makeClient()
            let remotePath = "\(booksDir(cfg))/\(remoteName)"
            guard let data = try await client.downloadData(relativePath: remotePath, isLargeTransfer: true) else {
                throw WebDAVError.notFound
            }
            let saved = try store.saveDownloadedBookData(data, for: book)
            // Also pull its latest progress/bookmarks right away
            _ = try? await syncBookStateInternal(book: saved, client: client, cfg: cfg)
            markSyncHealthy()
            return saved
        } catch {
            markAutoSyncPaused(error: error)
            throw error
        }
    }

    /// Permanently removes a book's remote file, remote reading state/bookmarks, and `library.json` entry from WebDAV.
    /// Keeps the local copy intact if it exists locally (clearing its cloud link), or removes the row if cloud-only.
    public func deleteBookFromCloud(_ book: Book) async throws {
        guard book.format != .wenku8 else { return }
        let prepared = store.ensureSyncKey(for: book)
        do {
            let (client, cfg) = try makeClient()

            let remoteIndex = await fetchRemoteLibraryIndex(client: client, cfg: cfg)
            let resolvedRemoteName = prepared.remoteFileName
                ?? remoteIndex?.books.first(where: { $0.syncKey == prepared.syncKey })?.remoteFileName

            if let remoteName = resolvedRemoteName {
                try await client.deleteFile(relativePath: "\(booksDir(cfg))/\(remoteName)")
            }
            try await client.deleteFile(relativePath: bookStatePath(cfg, syncKey: prepared.syncKey))

            if var index = remoteIndex {
                index.books.removeAll {
                    $0.syncKey == prepared.syncKey || (resolvedRemoteName != nil && $0.remoteFileName == resolvedRemoteName)
                }
                index.updatedAt = Date()
                if let data = try? encoder.encode(index) {
                    try await client.uploadData(data, relativePath: libraryIndexPath(cfg), contentType: "application/json")
                }
            }

            if prepared.isCloudOnly {
                store.deleteBook(prepared)
            } else {
                store.clearBookCloudLink(syncKey: prepared.syncKey)
            }
            store.mutatePendingSyncQueue {
                $0.dirtyBookSyncKeys.remove(prepared.syncKey)
                $0.dirtyMetadataSyncKeys.remove(prepared.syncKey)
            }
            markSyncHealthy()
        } catch {
            markAutoSyncPaused(error: error)
            throw error
        }
    }

    /// Silently updates a renamed book's title in WebDAV `library.json` without re-uploading the book file.
    public func syncBookMetadataIfEnabled(_ book: Book) {
        guard book.format != .wenku8 else { return }
        let cfg = store.loadWebDAVConfig()
        guard cfg.isEnabled, cfg.isConfigured, book.remoteFileName != nil else { return }

        store.mutatePendingSyncQueue { $0.dirtyMetadataSyncKeys.insert(book.syncKey) }
        guard canAttemptAutoSync() else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                let (client, activeCfg) = try self.makeClient(config: cfg)
                try await self.pushBookMetadataInternal(book, client: client, cfg: activeCfg)
                self.store.mutatePendingSyncQueue { $0.dirtyMetadataSyncKeys.remove(book.syncKey) }
                self.markSyncHealthy()
            } catch {
                self.markAutoSyncPaused(error: error)
            }
        }
    }

    private func pushBookMetadataInternal(_ book: Book, client: WebDAVClient, cfg: WebDAVConfig) async throws {
        guard let remoteName = book.remoteFileName else { return }
        var index: CloudLibraryIndex
        if let existingData = try await client.downloadData(relativePath: libraryIndexPath(cfg)),
           let decoded = try? decoder.decode(CloudLibraryIndex.self, from: existingData) {
            index = decoded
        } else {
            index = CloudLibraryIndex(books: [])
        }
        let record = CloudBookRecord(
            syncKey: book.syncKey,
            title: book.title,
            author: book.author,
            format: book.format,
            remoteFileName: remoteName,
            fileSize: book.fileSize ?? 0,
            addedAt: book.addedAt
        )
        if let i = index.books.firstIndex(where: { $0.syncKey == book.syncKey }) {
            index.books[i] = record
        } else {
            index.books.append(record)
        }
        index.updatedAt = Date()
        if let data = try? encoder.encode(index) {
            try await client.uploadData(data, relativePath: libraryIndexPath(cfg), contentType: "application/json")
        }
    }

    // MARK: - Silent Auto-Sync for Reading Progress, Bookmarks & Settings

    /// Pulls and merges remote progress & bookmarks when opening a book.
    public func pullBookStateIfEnabled(for book: Book) async -> BookStateSyncResult? {
        guard book.format != .wenku8 else { return nil }
        let cfg = store.loadWebDAVConfig()
        guard cfg.isEnabled, cfg.isConfigured, cfg.autoSyncProgress else { return nil }
        guard canAttemptAutoSync() else { return nil }
        do {
            let (client, activeCfg) = try makeClient(config: cfg)
            let result = try await syncBookStateInternal(book: book, client: client, cfg: activeCfg)
            store.mutatePendingSyncQueue { $0.dirtyBookSyncKeys.remove(book.syncKey) }
            markSyncHealthy()
            return result
        } catch {
            markAutoSyncPaused(error: error)
            return nil
        }
    }

    /// Apple Books–style coalesced push of reading progress & bookmarks:
    /// - Skips completely (0 HTTP requests) if progress & bookmarks have not changed since last sync.
    /// - Always persists dirty book keys into the offline pending queue until confirmed synced.
    /// - Immediately stops attempting auto-sync if the session is paused due to server failure.
    /// - When `immediate == false` (continuous reading), coalesces into at most one upload per `progressCoalesceIntervalSeconds` (default 30 min).
    /// - When `immediate == true` (exiting book, entering background, bookmark change), flushes dirty state immediately.
    public func schedulePushBookState(for book: Book, immediate: Bool = false) {
        guard book.format != .wenku8 else { return }
        let cfg = store.loadWebDAVConfig()
        guard cfg.isEnabled, cfg.isConfigured, cfg.autoSyncProgress else { return }
        guard isBookStateDirty(book) else { return }

        let key = book.syncKey
        store.mutatePendingSyncQueue { $0.dirtyBookSyncKeys.insert(key) }
        guard canAttemptAutoSync() else { return }

        if !immediate {
            let alreadyScheduled = stateLock.withLock { pendingProgressTasks[key] != nil }
            if alreadyScheduled { return }
        } else {
            stateLock.withLock {
                pendingProgressTasks[key]?.cancel()
                pendingProgressTasks.removeValue(forKey: key)
            }
        }

        let delaySeconds = immediate ? 0 : progressCoalesceIntervalSeconds
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                if Task.isCancelled { return }
            }
            defer {
                self.stateLock.withLock {
                    _ = self.pendingProgressTasks.removeValue(forKey: key)
                }
            }
            guard self.isBookStateDirty(book), self.canAttemptAutoSync() else { return }
            await self.runWithBackgroundTask(name: "PureReaderSyncState") {
                do {
                    let (client, activeCfg) = try self.makeClient()
                    try await self.ensureRemoteLayout(client: client, cfg: activeCfg)
                    _ = try await self.syncBookStateInternal(book: book, client: client, cfg: activeCfg)
                    self.store.mutatePendingSyncQueue { $0.dirtyBookSyncKeys.remove(key) }
                    self.markSyncHealthy()
                } catch {
                    self.markAutoSyncPaused(error: error)
                }
            }
        }
        stateLock.withLock {
            pendingProgressTasks[key] = task
        }
    }

    /// Apple Books–style coalesced push of reader preferences:
    /// - Skips (0 HTTP requests) if settings have not changed since last sync.
    /// - Persists dirty flag offline if auto-sync is paused for the session.
    /// - `immediate == true` flushes right away (e.g. when closing the settings sheet or entering background).
    public func schedulePushSettings(immediate: Bool = false) {
        let cfg = store.loadWebDAVConfig()
        guard cfg.isEnabled, cfg.isConfigured, cfg.autoSyncSettings else { return }
        guard isSettingsDirty() else { return }

        store.mutatePendingSyncQueue { $0.dirtySettings = true }
        guard canAttemptAutoSync() else { return }

        stateLock.withLock {
            pendingSettingsTask?.cancel()
            pendingSettingsTask = nil
        }

        let delaySeconds = immediate ? 0 : settingsCoalesceIntervalSeconds
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                if Task.isCancelled { return }
            }
            defer {
                self.stateLock.withLock {
                    self.pendingSettingsTask = nil
                }
            }
            guard self.isSettingsDirty(), self.canAttemptAutoSync() else { return }
            await self.runWithBackgroundTask(name: "PureReaderSyncSettings") {
                do {
                    let (client, activeCfg) = try self.makeClient()
                    try await self.ensureRemoteLayout(client: client, cfg: activeCfg)
                    _ = try await self.syncSettings(client: client, cfg: activeCfg)
                    self.store.mutatePendingSyncQueue { $0.dirtySettings = false }
                    self.markSyncHealthy()
                } catch {
                    self.markAutoSyncPaused(error: error)
                }
            }
        }
        stateLock.withLock {
            pendingSettingsTask = task
        }
    }

    private func runWithBackgroundTask(name: String, operation: @escaping () async -> Void) async {
        #if canImport(UIKit)
        let bgId: UIBackgroundTaskIdentifier = await MainActor.run {
            var identifier: UIBackgroundTaskIdentifier = .invalid
            identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
                if identifier != .invalid {
                    UIApplication.shared.endBackgroundTask(identifier)
                    identifier = .invalid
                }
            }
            return identifier
        }
        await operation()
        if bgId != .invalid {
            await MainActor.run {
                UIApplication.shared.endBackgroundTask(bgId)
            }
        }
        #else
        await operation()
        #endif
    }

    // MARK: - Internal Merge Engines

    private func syncSettings(client: WebDAVClient, cfg: WebDAVConfig) async throws -> Bool {
        guard cfg.autoSyncSettings else { return false }
        let localSettings = store.loadSettings()
        let localUpdatedAt = store.loadSettingsUpdatedAt()

        let path = settingsPath(cfg)
        if let remoteData = try await client.downloadData(relativePath: path),
           let remoteEnv = try? decoder.decode(CloudSettingsEnvelope.self, from: remoteData) {
            if remoteEnv.settings == localSettings {
                recordSyncedSettings(localSettings)
                return false
            }
            if remoteEnv.updatedAt > localUpdatedAt.addingTimeInterval(1.0) {
                store.saveSettings(remoteEnv.settings, updatedAt: remoteEnv.updatedAt)
                recordSyncedSettings(remoteEnv.settings)
                return true
            } else if localUpdatedAt > remoteEnv.updatedAt.addingTimeInterval(1.0) {
                let env = CloudSettingsEnvelope(settings: localSettings, updatedAt: localUpdatedAt)
                if let out = try? encoder.encode(env) {
                    try await client.uploadData(out, relativePath: path, contentType: "application/json")
                }
                recordSyncedSettings(localSettings)
            } else {
                recordSyncedSettings(localSettings)
            }
            return false
        } else {
            let env = CloudSettingsEnvelope(
                settings: localSettings,
                updatedAt: localUpdatedAt == .distantPast ? Date() : localUpdatedAt
            )
            if let out = try? encoder.encode(env) {
                try await client.uploadData(out, relativePath: path, contentType: "application/json")
            }
            recordSyncedSettings(localSettings)
            return false
        }
    }

    private func syncLibraryAndBooks(client: WebDAVClient, cfg: WebDAVConfig) async throws -> (uploaded: Int, discovered: Int) {
        var uploaded = 0
        var discovered = 0

        // Ensure all local books have SHA-256 syncKeys
        var localBooks = store.loadBooks().map { store.ensureSyncKey(for: $0) }
        var remoteIndex = await fetchRemoteLibraryIndex(client: client, cfg: cfg) ?? CloudLibraryIndex(books: [])

        // Also scan remote `books/` directory directly so users can drop TXT/EPUB files straight into WebDAV!
        let remoteDirEntries = (try? await client.listDirectory(relativePath: booksDir(cfg))) ?? []
        var remoteFileNames = Set(remoteDirEntries.filter { !$0.isDirectory }.map(\.name))

        // Register any manually placed TXT/EPUB files in remote `books/` that aren't in library.json yet
        for entry in remoteDirEntries where !entry.isDirectory {
            let ext = (entry.name as NSString).pathExtension.lowercased()
            guard ext == "txt" || ext == "epub" else { continue }
            if !remoteIndex.books.contains(where: { $0.remoteFileName == entry.name }) {
                let rawName = (entry.name as NSString).deletingPathExtension
                let key = Self.computeDeterministicKey(fromName: entry.name)
                remoteIndex.books.append(CloudBookRecord(
                    syncKey: key,
                    title: rawName,
                    author: ext == "epub" ? "云端 EPUB" : "云端 TXT",
                    format: ext == "epub" ? .epub : .txt,
                    remoteFileName: entry.name,
                    fileSize: entry.contentLength,
                    addedAt: entry.lastModified ?? Date()
                ))
            }
        }

        // 1. Discover cloud-only books not present locally
        for record in remoteIndex.books {
            if let idx = localBooks.firstIndex(where: { $0.syncKey == record.syncKey || $0.remoteFileName == record.remoteFileName }) {
                if localBooks[idx].remoteFileName == nil {
                    localBooks[idx].remoteFileName = record.remoteFileName
                }
            } else if remoteFileNames.contains(record.remoteFileName) {
                let cloudBook = Book(
                    id: record.syncKey,
                    syncKey: record.syncKey,
                    title: record.title,
                    author: record.author,
                    format: record.format,
                    relativePath: nil,
                    remoteFileName: record.remoteFileName,
                    fileSize: record.fileSize,
                    addedAt: record.addedAt
                )
                localBooks.append(cloudBook)
                discovered += 1
            }
        }

        // 2. Upload local books that are missing from WebDAV `books/`
        var indexDirty = false
        for i in localBooks.indices {
            let book = localBooks[i]
            guard book.format != .wenku8, let localURL = store.fileURL(for: book) else { continue }
            let targetRemoteName = book.remoteFileName ?? Self.makeSafeRemoteFileName(for: book)

            if !remoteFileNames.contains(targetRemoteName),
               let fileData = try? Data(contentsOf: localURL, options: .mappedIfSafe) {
                try await client.uploadData(fileData, relativePath: "\(booksDir(cfg))/\(targetRemoteName)", isLargeTransfer: true)
                remoteFileNames.insert(targetRemoteName)
                localBooks[i].remoteFileName = targetRemoteName
                localBooks[i].fileSize = Int64(fileData.count)
                uploaded += 1
                indexDirty = true
            } else if localBooks[i].remoteFileName == nil {
                localBooks[i].remoteFileName = targetRemoteName
            }

            let rec = CloudBookRecord(
                syncKey: localBooks[i].syncKey,
                title: localBooks[i].title,
                author: localBooks[i].author,
                format: localBooks[i].format,
                remoteFileName: targetRemoteName,
                fileSize: localBooks[i].fileSize ?? 0,
                addedAt: localBooks[i].addedAt
            )
            if let rIdx = remoteIndex.books.firstIndex(where: { $0.syncKey == rec.syncKey }) {
                if remoteIndex.books[rIdx] != rec {
                    remoteIndex.books[rIdx] = rec
                    indexDirty = true
                }
            } else {
                remoteIndex.books.append(rec)
                indexDirty = true
            }
        }

        store.saveBooks(localBooks)

        if indexDirty || discovered > 0 {
            remoteIndex.updatedAt = Date()
            if let out = try? encoder.encode(remoteIndex) {
                try await client.uploadData(out, relativePath: libraryIndexPath(cfg), contentType: "application/json")
            }
        }

        return (uploaded, discovered)
    }

    @discardableResult
    private func syncBookStateInternal(book: Book, client: WebDAVClient, cfg: WebDAVConfig) async throws -> BookStateSyncResult {
        let prepared = store.ensureSyncKey(for: book)
        let localProgress = store.loadProgress(for: prepared.id, syncKey: prepared.syncKey)
        let localBookmarks = store.loadBookmarks(for: prepared.id, syncKey: prepared.syncKey)
        let localDeletions = store.loadDeletedBookmarks(for: prepared.id, syncKey: prepared.syncKey)
        let path = bookStatePath(cfg, syncKey: prepared.syncKey)

        var remoteState: CloudBookState?
        if let remoteData = try await client.downloadData(relativePath: path) {
            remoteState = try? decoder.decode(CloudBookState.self, from: remoteData)
        }

        // Resolve reading progress (Latest-Write-Wins by timestamp)
        var appliedRemoteProgress: ReadingProgress?
        let mergedProgress: ReadingProgress?
        switch (localProgress, remoteState?.progress) {
        case (let lp?, let rp?):
            if rp.updatedAt > lp.updatedAt.addingTimeInterval(1.0) {
                // Normalize bookId to local book's id while keeping exact chapter & offset
                let normalized = ReadingProgress(
                    bookId: prepared.id,
                    chapterIndex: rp.chapterIndex,
                    characterOffset: rp.characterOffset,
                    overallProgress: rp.overallProgress,
                    updatedAt: rp.updatedAt
                )
                store.saveProgress(normalized, syncKey: prepared.syncKey)
                mergedProgress = normalized
                if lp.chapterIndex != rp.chapterIndex || abs(lp.characterOffset - rp.characterOffset) > 10 {
                    appliedRemoteProgress = normalized
                }
            } else {
                mergedProgress = lp
            }
        case (nil, let rp?):
            let normalized = ReadingProgress(
                bookId: prepared.id,
                chapterIndex: rp.chapterIndex,
                characterOffset: rp.characterOffset,
                overallProgress: rp.overallProgress,
                updatedAt: rp.updatedAt
            )
            store.saveProgress(normalized, syncKey: prepared.syncKey)
            mergedProgress = normalized
            appliedRemoteProgress = normalized
        case (let lp?, nil):
            mergedProgress = lp
        case (nil, nil):
            mergedProgress = nil
        }

        // Merge bookmark deletion tombstones (union by id, keep latest deletedAt, bounded to recent 180d / 500 entries)
        let remoteBookmarks = remoteState?.bookmarks ?? []
        let remoteDeletions = remoteState?.deletedBookmarks ?? []
        let mergedDeletions = Self.mergeBookmarkDeletions(local: localDeletions, remote: remoteDeletions)
        let deletionsChanged = Set(mergedDeletions.map(\.id)) != Set(localDeletions.map(\.id))
            || mergedDeletions.count != localDeletions.count
        if deletionsChanged {
            store.replaceDeletedBookmarks(mergedDeletions, for: prepared.id, syncKey: prepared.syncKey)
        }

        // Merge active bookmarks (union of local + remote, minus any tombstoned bookmarks, deduped by id & chapter/offset)
        let mergedBookmarks = Self.mergeBookmarks(
            local: localBookmarks,
            remote: remoteBookmarks,
            deletions: mergedDeletions,
            normalizedBookId: prepared.id
        )
        let bookmarksChanged = Set(mergedBookmarks.map(\.id)) != Set(localBookmarks.map(\.id))
            || mergedBookmarks.count != localBookmarks.count
        if bookmarksChanged {
            store.replaceBookmarks(mergedBookmarks, for: prepared.id, syncKey: prepared.syncKey)
        }

        // Push merged state back to WebDAV if progress is newer, or active bookmarks / deletion tombstones differ from cloud
        let shouldUpload: Bool
        if let remote = remoteState {
            let positionChanged = mergedProgress?.chapterIndex != remote.progress?.chapterIndex
                || mergedProgress?.characterOffset != remote.progress?.characterOffset
            let localIsNewer = positionChanged
                && (mergedProgress?.updatedAt ?? .distantPast) > (remote.progress?.updatedAt ?? .distantPast).addingTimeInterval(1.0)
            let localBookmarkIds = Set(mergedBookmarks.map(\.id))
            let remoteBookmarkIds = Set(remote.bookmarks.map(\.id))
            let localDeletionIds = Set(mergedDeletions.map(\.id))
            let remoteDeletionIds = Set(remote.deletedBookmarks.map(\.id))
            shouldUpload = localIsNewer || localBookmarkIds != remoteBookmarkIds || localDeletionIds != remoteDeletionIds
        } else {
            shouldUpload = (mergedProgress != nil || !mergedBookmarks.isEmpty || !mergedDeletions.isEmpty)
        }

        if shouldUpload {
            let outState = CloudBookState(
                syncKey: prepared.syncKey,
                progress: mergedProgress,
                bookmarks: mergedBookmarks,
                deletedBookmarks: mergedDeletions,
                updatedAt: max(mergedProgress?.updatedAt ?? Date(), Date())
            )
            if let data = try? encoder.encode(outState) {
                try await client.uploadData(data, relativePath: path, contentType: "application/json")
            }
        }

        recordSyncedBookState(
            syncKey: prepared.syncKey,
            progress: mergedProgress,
            bookmarks: mergedBookmarks,
            deletedBookmarks: mergedDeletions
        )
        return BookStateSyncResult(remoteProgressApplied: appliedRemoteProgress, bookmarksMerged: bookmarksChanged)
    }

    private static func mergeBookmarkDeletions(
        local: [BookmarkDeletion],
        remote: [BookmarkDeletion],
        now: Date = Date()
    ) -> [BookmarkDeletion] {
        let cutoff = now.addingTimeInterval(-180 * 24 * 3600)
        var byId: [String: BookmarkDeletion] = [:]
        for item in local + remote {
            guard item.deletedAt >= cutoff else { continue }
            if let existing = byId[item.id] {
                if item.deletedAt > existing.deletedAt {
                    byId[item.id] = item
                }
            } else {
                byId[item.id] = item
            }
        }
        let sorted = byId.values.sorted { $0.deletedAt > $1.deletedAt }
        return sorted.count > 500 ? Array(sorted.prefix(500)) : sorted
    }

    private static func isBookmarkSuppressed(_ bm: Bookmark, by deletions: [BookmarkDeletion]) -> Bool {
        for del in deletions {
            if del.id == bm.id {
                return true
            }
            if let ch = del.chapterIndex,
               let off = del.characterOffset,
               ch == bm.chapterIndex,
               abs(off - bm.characterOffset) < 20,
               del.deletedAt >= bm.createdAt {
                return true
            }
        }
        return false
    }

    private static func mergeBookmarks(
        local: [Bookmark],
        remote: [Bookmark],
        deletions: [BookmarkDeletion],
        normalizedBookId: String
    ) -> [Bookmark] {
        let candidates = (local + remote)
            .filter { !isBookmarkSuppressed($0, by: deletions) }
            .sorted { $0.createdAt > $1.createdAt }

        var result: [Bookmark] = []
        for bm in candidates {
            let exists = result.contains {
                $0.id == bm.id || ($0.chapterIndex == bm.chapterIndex && abs($0.characterOffset - bm.characterOffset) < 20)
            }
            if !exists {
                result.append(Bookmark(
                    id: bm.id,
                    bookId: normalizedBookId,
                    chapterIndex: bm.chapterIndex,
                    chapterTitle: bm.chapterTitle,
                    characterOffset: bm.characterOffset,
                    snippet: bm.snippet,
                    createdAt: bm.createdAt
                ))
            }
        }
        return result
    }

    private func fetchRemoteLibraryIndex(client: WebDAVClient, cfg: WebDAVConfig) async -> CloudLibraryIndex? {
        guard let data = try? await client.downloadData(relativePath: libraryIndexPath(cfg)) else { return nil }
        return try? decoder.decode(CloudLibraryIndex.self, from: data)
    }

    // MARK: - Helpers

    private static func makeSafeRemoteFileName(for book: Book) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let safeTitle = book.title
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .prefix(40)
        return "\(book.syncKey)_\(safeTitle).\(book.format.rawValue)"
    }

    private static func computeDeterministicKey(fromName name: String) -> String {
        // If filename already starts with a 16-hex syncKey prefix (`<16hex>_title.ext`), reuse it!
        let parts = name.split(separator: "_", maxSplits: 1)
        if parts.count == 2, parts[0].count == 16, parts[0].allSatisfy({ $0.isHexDigit }) {
            return String(parts[0])
        }
        return ReadingStore.computeSyncKey(for: Data(name.utf8))
    }
}
