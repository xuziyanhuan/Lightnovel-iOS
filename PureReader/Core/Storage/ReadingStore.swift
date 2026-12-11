import Foundation
import CryptoKit

/// Persists reader settings, imported local books, reading progress, bookmarks, and WebDAV sync config.
public final class ReadingStore {
    public static let shared = ReadingStore()
    public static let libraryDidChangeNotification = Notification.Name("PureReader.LibraryDidChange")

    private let defaults: UserDefaults
    private let fileManager: FileManager
    private let baseDirectory: URL
    private let booksDirectory: URL
    private let lock = NSRecursiveLock()
    private var cachedProgressMap: [String: ReadingProgress]?
    private var cachedBookmarksMap: [String: [Bookmark]]?
    private var cachedDeletedBookmarksMap: [String: [BookmarkDeletion]]?

    private enum Keys {
        static let settings = "PureReader.Settings.v4"
        static let settingsUpdatedAt = "PureReader.SettingsUpdatedAt.v1"
        static let library = "PureReader.Library.v1"
        static let progressMap = "PureReader.ProgressMap.v1"
        static let bookmarksMap = "PureReader.BookmarksMap.v1"
        static let deletedBookmarksMap = "PureReader.DeletedBookmarksMap.v1"
        static let webdavConfig = "PureReader.WebDAVConfig.v1"
        static let webdavPassword = "PureReader.WebDAVPassword.v1"
        static let pendingSyncQueue = "PureReader.PendingSyncQueue.v1"
    }

    public struct PendingSyncQueue: Codable, Equatable {
        public var dirtyBookSyncKeys: Set<String>
        public var dirtySettings: Bool
        public var dirtyMetadataSyncKeys: Set<String>

        public var isEmpty: Bool {
            dirtyBookSyncKeys.isEmpty && !dirtySettings && dirtyMetadataSyncKeys.isEmpty
        }

        public init(
            dirtyBookSyncKeys: Set<String> = [],
            dirtySettings: Bool = false,
            dirtyMetadataSyncKeys: Set<String> = []
        ) {
            self.dirtyBookSyncKeys = dirtyBookSyncKeys
            self.dirtySettings = dirtySettings
            self.dirtyMetadataSyncKeys = dirtyMetadataSyncKeys
        }
    }

    public init(defaults: UserDefaults = .standard, baseDirectory: URL? = nil) {
        self.defaults = defaults
        self.fileManager = .default
        let docs = baseDirectory ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.baseDirectory = docs
        self.booksDirectory = docs.appendingPathComponent("PureReaderBooks", isDirectory: true)
        try? fileManager.createDirectory(at: booksDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Hashing Utility

    /// Computes a stable 16-hex-character SHA-256 fingerprint for cross-device book matching.
    public static func computeSyncKey(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public func ensureSyncKey(for book: Book) -> Book {
        if book.format == .wenku8 {
            if let latest = loadBooks().first(where: { $0.id == book.id || $0.syncKey == book.syncKey }) {
                return latest
            }
            return book
        }
        let hasValidHexKey = book.syncKey.count == 16 && book.syncKey.allSatisfy(\.isHexDigit)
        if hasValidHexKey {
            // Return the freshest copy from store so callers always see the latest remoteFileName/fileSize
            if let latest = loadBooks().first(where: { $0.syncKey == book.syncKey || $0.id == book.id }) {
                return latest
            }
            return book
        }
        guard let url = fileURL(for: book), let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return book
        }
        var updated = book
        updated.syncKey = Self.computeSyncKey(for: data)
        updated.fileSize = Int64(data.count)
        updateBook(updated)
        return updated
    }

    // MARK: - Settings

    public func loadSettings() -> ReaderSettings {
        guard let data = defaults.data(forKey: Keys.settings),
              let settings = try? JSONDecoder().decode(ReaderSettings.self, from: data) else {
            return .default
        }
        return settings
    }

    public func loadSettingsUpdatedAt() -> Date {
        if let ts = defaults.object(forKey: Keys.settingsUpdatedAt) as? TimeInterval {
            return Date(timeIntervalSince1970: ts)
        }
        return .distantPast
    }

    public func saveSettings(_ settings: ReaderSettings, updatedAt: Date = Date()) {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Keys.settings)
            defaults.set(updatedAt.timeIntervalSince1970, forKey: Keys.settingsUpdatedAt)
        }
    }

    // MARK: - WebDAV Config

    public func loadWebDAVConfig() -> WebDAVConfig {
        guard let data = defaults.data(forKey: Keys.webdavConfig),
              let cfg = try? JSONDecoder().decode(WebDAVConfig.self, from: data) else {
            return .default
        }
        return cfg
    }

    public func saveWebDAVConfig(_ config: WebDAVConfig) {
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: Keys.webdavConfig)
        }
    }

    public func loadWebDAVPassword() -> String {
        defaults.string(forKey: Keys.webdavPassword) ?? ""
    }

    public func saveWebDAVPassword(_ password: String) {
        if password.isEmpty {
            defaults.removeObject(forKey: Keys.webdavPassword)
        } else {
            defaults.set(password, forKey: Keys.webdavPassword)
        }
    }

    // MARK: - Persistent Offline Pending Sync Queue

    public func loadPendingSyncQueue() -> PendingSyncQueue {
        lock.lock()
        defer { lock.unlock() }
        guard let data = defaults.data(forKey: Keys.pendingSyncQueue),
              let q = try? JSONDecoder().decode(PendingSyncQueue.self, from: data) else {
            return PendingSyncQueue()
        }
        return q
    }

    public func mutatePendingSyncQueue(_ body: (inout PendingSyncQueue) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var q: PendingSyncQueue
        if let data = defaults.data(forKey: Keys.pendingSyncQueue),
           let decoded = try? JSONDecoder().decode(PendingSyncQueue.self, from: data) {
            q = decoded
        } else {
            q = PendingSyncQueue()
        }
        body(&q)
        if let encoded = try? JSONEncoder().encode(q) {
            defaults.set(encoded, forKey: Keys.pendingSyncQueue)
        }
    }

    public func clearPendingSyncQueue() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: Keys.pendingSyncQueue)
    }

    // MARK: - Library

    public func loadBooks() -> [Book] {
        lock.lock()
        defer { lock.unlock() }
        var books: [Book] = []
        if let data = defaults.data(forKey: Keys.library),
           let saved = try? JSONDecoder().decode([Book].self, from: data) {
            books = saved
        } else if let data = defaults.data(forKey: Keys.library),
                  let rawArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            // Gracefully strip any legacy "sample" book entries from prior app installs
            let filtered = rawArray.filter { ($0["format"] as? String) != "sample" }
            if let cleanData = try? JSONSerialization.data(withJSONObject: filtered),
               let recovered = try? JSONDecoder().decode([Book].self, from: cleanData) {
                books = recovered
                saveBooks(books)
            }
        }
        return books.sorted { lhs, rhs in
            let lDate = lhs.lastReadAt ?? lhs.addedAt
            let rDate = rhs.lastReadAt ?? rhs.addedAt
            return lDate > rDate
        }
    }

    public func saveBooks(_ books: [Book]) {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(books) {
            defaults.set(data, forKey: Keys.library)
        }
    }

    public func updateBook(_ book: Book) {
        lock.lock()
        var books = loadBooks()
        if let idx = books.firstIndex(where: { $0.id == book.id || $0.syncKey == book.syncKey }) {
            var merged = book
            // Preserve newer lastReadAt and existing remoteFileName so stale copies never wipe cloud link
            if let existingRead = books[idx].lastReadAt {
                if let incomingRead = merged.lastReadAt {
                    merged.lastReadAt = max(existingRead, incomingRead)
                } else {
                    merged.lastReadAt = existingRead
                }
            }
            if merged.remoteFileName == nil, let existingRemote = books[idx].remoteFileName {
                merged.remoteFileName = existingRemote
            }
            books[idx] = merged
        } else {
            books.insert(book, at: 0)
        }
        saveBooks(books)
        lock.unlock()
        notifyLibraryDidChange()
    }

    /// Explicitly clears the cloud link after a confirmed cloud deletion.
    public func clearBookCloudLink(syncKey: String) {
        lock.lock()
        var books = loadBooks()
        if let idx = books.firstIndex(where: { $0.syncKey == syncKey || $0.id == syncKey }) {
            books[idx].remoteFileName = nil
            saveBooks(books)
        }
        lock.unlock()
        notifyLibraryDidChange()
    }

    /// Renames a book locally and notifies observers.
    @discardableResult
    public func renameBook(id: String, syncKey: String, newTitle: String) -> Book? {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        var books = loadBooks()
        var updatedBook: Book?
        if let idx = books.firstIndex(where: { $0.id == id || $0.syncKey == syncKey }) {
            books[idx].title = trimmed
            updatedBook = books[idx]
            saveBooks(books)
        }
        lock.unlock()
        if updatedBook != nil {
            notifyLibraryDidChange()
        }
        return updatedBook
    }

    /// Atomically marks a book as uploaded to WebDAV without clobbering concurrent metadata updates.
    public func markBookUploaded(syncKey: String, remoteFileName: String, fileSize: Int64) {
        lock.lock()
        var books = loadBooks()
        if let idx = books.firstIndex(where: { $0.syncKey == syncKey || $0.id == syncKey }) {
            books[idx].remoteFileName = remoteFileName
            books[idx].fileSize = fileSize
            saveBooks(books)
        }
        lock.unlock()
        notifyLibraryDidChange()
    }

    private func notifyLibraryDidChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.libraryDidChangeNotification, object: self)
        }
    }

    public func fileURL(for book: Book) -> URL? {
        guard let relativePath = book.relativePath else { return nil }
        return booksDirectory.appendingPathComponent(relativePath)
    }

    // MARK: - Wenku8 Storage

    public func wenku8Directory(forAid aid: Int) -> URL {
        let dir = booksDirectory
            .appendingPathComponent("wenku8", isDirectory: true)
            .appendingPathComponent(String(aid), isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func wenku8CoverURL(forAid aid: Int) -> URL {
        wenku8Directory(forAid: aid).appendingPathComponent("cover.jpg")
    }

    public func loadWenku8Manifest(forAid aid: Int) -> Wenku8BookManifest? {
        let manifestURL = wenku8Directory(forAid: aid).appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Wenku8BookManifest.self, from: data)
    }

    /// Saves or refreshes a Wenku8 book's manifest, optional cover image, and shelf entry.
    @discardableResult
    public func saveWenku8Book(
        metadata: Wenku8BookMetadata,
        chapters: [Wenku8ChapterEntry],
        coverData: Data? = nil
    ) throws -> Book {
        let dir = wenku8Directory(forAid: metadata.aid)
        let manifest = Wenku8BookManifest(metadata: metadata, chapters: chapters, updatedAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)

        if let coverData, !coverData.isEmpty {
            try? coverData.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
        }

        let syncKey = "wk8_\(metadata.aid)"
        let existing = loadBooks().first(where: { $0.id == syncKey || $0.syncKey == syncKey || $0.wenkuAid == metadata.aid })
        let book = Book(
            id: existing?.id ?? syncKey,
            syncKey: syncKey,
            title: metadata.title,
            author: metadata.author.isEmpty ? "轻小说文库" : metadata.author,
            format: .wenku8,
            relativePath: nil,
            remoteFileName: existing?.remoteFileName,
            wenkuAid: metadata.aid,
            fileSize: nil,
            addedAt: existing?.addedAt ?? Date(),
            lastReadAt: existing?.lastReadAt
        )
        updateBook(book)
        return book
    }

    /// Saves downloaded cloud book data into local storage and attaches `relativePath`.
    @discardableResult
    public func saveDownloadedBookData(_ data: Data, for book: Book) throws -> Book {
        let ext = book.format.rawValue
        let fileName = "\(book.syncKey).\(ext)"
        let dest = booksDirectory.appendingPathComponent(fileName)
        try data.write(to: dest, options: .atomic)

        var updated = book
        updated.relativePath = fileName
        updated.fileSize = Int64(data.count)
        if book.format == .epub, let epub = try? EPUBBookParser(fileURL: dest) {
            if let t = epub.bookTitle, !t.isEmpty { updated.title = t }
            if let a = epub.bookAuthor, !a.isEmpty { updated.author = a }
        }
        updateBook(updated)
        return updated
    }

    /// Imports an external `.txt` or `.epub` file into app-managed storage.
    @discardableResult
    public func importBook(from sourceURL: URL) throws -> Book {
        let ext = sourceURL.pathExtension.lowercased()
        let format: Book.Format
        switch ext {
        case "txt": format = .txt
        case "epub": format = .epub
        default:
            throw BookParserError.unsupportedFormat(ext)
        }

        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }

        let fileData = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        let syncKey = Self.computeSyncKey(for: fileData)

        // If the exact same book already exists locally, return/update it instead of duplicating
        let existingBooks = loadBooks()
        if var existing = existingBooks.first(where: { $0.syncKey == syncKey }) {
            if existing.relativePath == nil {
                existing = try saveDownloadedBookData(fileData, for: existing)
            }
            return existing
        }

        let id = syncKey
        let fileName = "\(syncKey).\(ext)"
        let destinationURL = booksDirectory.appendingPathComponent(fileName)
        try fileData.write(to: destinationURL, options: .atomic)

        let rawTitle = sourceURL.deletingPathExtension().lastPathComponent
        var book = Book(
            id: id,
            syncKey: syncKey,
            title: rawTitle.isEmpty ? "未命名书籍" : rawTitle,
            author: format == .epub ? "EPUB 书籍" : "本地 TXT",
            format: format,
            relativePath: fileName,
            remoteFileName: nil,
            fileSize: Int64(fileData.count),
            addedAt: Date()
        )

        if format == .epub, let epub = try? EPUBBookParser(fileURL: destinationURL) {
            if let metaTitle = epub.bookTitle, !metaTitle.isEmpty { book.title = metaTitle }
            if let metaAuthor = epub.bookAuthor, !metaAuthor.isEmpty { book.author = metaAuthor }
        }

        var books = existingBooks
        books.insert(book, at: 0)
        saveBooks(books)
        return book
    }

    public func deleteBook(_ book: Book) {
        if let url = fileURL(for: book) {
            TXTBookParser.removeIndexCache(for: url)
            try? fileManager.removeItem(at: url)
        }
        if book.format == .wenku8, let aid = book.wenkuAid, aid > 0 {
            let dir = booksDirectory
                .appendingPathComponent("wenku8", isDirectory: true)
                .appendingPathComponent(String(aid), isDirectory: true)
            try? fileManager.removeItem(at: dir)
        }
        let books = loadBooks().filter { $0.id != book.id }
        saveBooks(books)
        var progressMap = loadProgressMap()
        progressMap.removeValue(forKey: book.id)
        progressMap.removeValue(forKey: book.syncKey)
        saveProgressMap(progressMap)
        var bookmarksMap = loadBookmarksMap()
        bookmarksMap.removeValue(forKey: book.id)
        bookmarksMap.removeValue(forKey: book.syncKey)
        saveBookmarksMap(bookmarksMap)
        var deletedMap = loadDeletedBookmarksMap()
        deletedMap.removeValue(forKey: book.id)
        deletedMap.removeValue(forKey: book.syncKey)
        saveDeletedBookmarksMap(deletedMap)
    }

    public func markBookOpened(_ bookId: String) {
        lock.lock()
        var books = loadBooks()
        if let idx = books.firstIndex(where: { $0.id == bookId }) {
            books[idx].lastReadAt = Date()
            saveBooks(books)
        }
        lock.unlock()
    }

    // MARK: - Reading Progress

    public func loadProgress(for bookId: String, syncKey: String? = nil) -> ReadingProgress? {
        let map = loadProgressMap()
        if let p = map[bookId] { return p }
        if let key = syncKey, let p = map[key] { return p }
        return nil
    }

    public func saveProgress(_ progress: ReadingProgress, syncKey: String? = nil) {
        var map = loadProgressMap()
        map[progress.bookId] = progress
        if let key = syncKey, key != progress.bookId {
            map[key] = progress
        }
        saveProgressMap(map)
    }

    private func loadProgressMap() -> [String: ReadingProgress] {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedProgressMap { return cached }
        guard let data = defaults.data(forKey: Keys.progressMap),
              let map = try? JSONDecoder().decode([String: ReadingProgress].self, from: data) else {
            cachedProgressMap = [:]
            return [:]
        }
        cachedProgressMap = map
        return map
    }

    private func saveProgressMap(_ map: [String: ReadingProgress]) {
        lock.lock()
        cachedProgressMap = map
        lock.unlock()
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: Keys.progressMap)
        }
    }

    // MARK: - Bookmarks

    public func loadBookmarks(for bookId: String, syncKey: String? = nil) -> [Bookmark] {
        let map = loadBookmarksMap()
        let list = map[bookId] ?? (syncKey.flatMap { map[$0] } ?? [])
        return list.sorted { $0.createdAt > $1.createdAt }
    }

    public func replaceBookmarks(_ bookmarks: [Bookmark], for bookId: String, syncKey: String? = nil) {
        var map = loadBookmarksMap()
        map[bookId] = bookmarks
        if let key = syncKey, key != bookId {
            map[key] = bookmarks
        }
        saveBookmarksMap(map)
    }

    public func addBookmark(_ bookmark: Bookmark, syncKey: String? = nil) {
        var map = loadBookmarksMap()
        var list = map[bookmark.bookId] ?? (syncKey.flatMap { map[$0] } ?? [])
        let replaced = list.filter {
            $0.id != bookmark.id && $0.chapterIndex == bookmark.chapterIndex && abs($0.characterOffset - bookmark.characterOffset) < 20
        }
        list.removeAll { $0.id == bookmark.id || ($0.chapterIndex == bookmark.chapterIndex && abs($0.characterOffset - bookmark.characterOffset) < 20) }
        list.insert(bookmark, at: 0)
        map[bookmark.bookId] = list
        if let key = syncKey, key != bookmark.bookId {
            map[key] = list
        }
        saveBookmarksMap(map)

        if !replaced.isEmpty {
            let replacedAt = bookmark.createdAt.addingTimeInterval(-0.001)
            for old in replaced {
                recordBookmarkDeletion(
                    BookmarkDeletion(
                        id: old.id,
                        chapterIndex: old.chapterIndex,
                        characterOffset: old.characterOffset,
                        deletedAt: replacedAt
                    ),
                    bookId: bookmark.bookId,
                    syncKey: syncKey
                )
            }
        }
    }

    public func removeBookmark(id: String, bookId: String, syncKey: String? = nil, deletedAt: Date = Date()) {
        var map = loadBookmarksMap()
        var list = map[bookId] ?? (syncKey.flatMap { map[$0] } ?? [])
        let removed = list.first { $0.id == id }
        list.removeAll { $0.id == id }
        map[bookId] = list
        if let key = syncKey, key != bookId {
            map[key] = list
        }
        saveBookmarksMap(map)

        let effectiveDeletedAt: Date
        if let removed, deletedAt <= removed.createdAt {
            effectiveDeletedAt = removed.createdAt.addingTimeInterval(0.001)
        } else {
            effectiveDeletedAt = deletedAt
        }
        recordBookmarkDeletion(
            BookmarkDeletion(
                id: id,
                chapterIndex: removed?.chapterIndex,
                characterOffset: removed?.characterOffset,
                deletedAt: effectiveDeletedAt
            ),
            bookId: bookId,
            syncKey: syncKey
        )
    }

    public func loadDeletedBookmarks(for bookId: String, syncKey: String? = nil) -> [BookmarkDeletion] {
        let map = loadDeletedBookmarksMap()
        let primary = map[bookId] ?? []
        if let key = syncKey, key != bookId, let secondary = map[key], !secondary.isEmpty {
            var byId: [String: BookmarkDeletion] = [:]
            for item in primary + secondary {
                if let existing = byId[item.id] {
                    if item.deletedAt > existing.deletedAt { byId[item.id] = item }
                } else {
                    byId[item.id] = item
                }
            }
            return Array(byId.values).sorted { $0.deletedAt > $1.deletedAt }
        }
        return primary.sorted { $0.deletedAt > $1.deletedAt }
    }

    public func replaceDeletedBookmarks(_ deletions: [BookmarkDeletion], for bookId: String, syncKey: String? = nil) {
        var map = loadDeletedBookmarksMap()
        map[bookId] = deletions
        if let key = syncKey, key != bookId {
            map[key] = deletions
        }
        saveDeletedBookmarksMap(map)
    }

    private func recordBookmarkDeletion(_ deletion: BookmarkDeletion, bookId: String, syncKey: String? = nil) {
        var map = loadDeletedBookmarksMap()
        var list = map[bookId] ?? (syncKey.flatMap { map[$0] } ?? [])
        list.removeAll { $0.id == deletion.id }
        list.insert(deletion, at: 0)
        if list.count > 500 {
            list = Array(list.prefix(500))
        }
        map[bookId] = list
        if let key = syncKey, key != bookId {
            map[key] = list
        }
        saveDeletedBookmarksMap(map)
    }

    public func findBookmark(bookId: String, syncKey: String? = nil, chapterIndex: Int, range: NSRange) -> Bookmark? {
        loadBookmarks(for: bookId, syncKey: syncKey).first { bm in
            bm.chapterIndex == chapterIndex &&
            bm.characterOffset >= range.location &&
            bm.characterOffset < range.location + max(1, range.length)
        }
    }

    private func loadBookmarksMap() -> [String: [Bookmark]] {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedBookmarksMap { return cached }
        guard let data = defaults.data(forKey: Keys.bookmarksMap),
              let map = try? JSONDecoder().decode([String: [Bookmark]].self, from: data) else {
            cachedBookmarksMap = [:]
            return [:]
        }
        cachedBookmarksMap = map
        return map
    }

    private func saveBookmarksMap(_ map: [String: [Bookmark]]) {
        lock.lock()
        cachedBookmarksMap = map
        lock.unlock()
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: Keys.bookmarksMap)
        }
    }

    private func loadDeletedBookmarksMap() -> [String: [BookmarkDeletion]] {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedDeletedBookmarksMap { return cached }
        guard let data = defaults.data(forKey: Keys.deletedBookmarksMap),
              let map = try? JSONDecoder().decode([String: [BookmarkDeletion]].self, from: data) else {
            cachedDeletedBookmarksMap = [:]
            return [:]
        }
        cachedDeletedBookmarksMap = map
        return map
    }

    private func saveDeletedBookmarksMap(_ map: [String: [BookmarkDeletion]]) {
        lock.lock()
        cachedDeletedBookmarksMap = map
        lock.unlock()
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: Keys.deletedBookmarksMap)
        }
    }
}
