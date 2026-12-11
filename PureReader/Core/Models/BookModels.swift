import Foundation

/// A book loaded into the reader (local TXT/EPUB or Wenku8 direct source).
public struct Book: Codable, Identifiable, Equatable {
    public enum Format: String, Codable {
        case txt
        case epub
        case wenku8
    }

    public let id: String
    /// Stable cross-device fingerprint (SHA-256 prefix of book file bytes, or "wk8_<aid>" for Wenku8).
    public var syncKey: String
    public var title: String
    public var author: String
    public let format: Format
    /// Relative filename inside the app's Books storage directory, or nil for cloud-only / Wenku8 books.
    public var relativePath: String?
    /// Remote filename stored under WebDAV `<dir>/books/`, if synced to cloud.
    public var remoteFileName: String?
    /// Wenku8 article ID (`aid`) when `format == .wenku8`.
    public var wenkuAid: Int?
    public var fileSize: Int64?
    public var addedAt: Date
    public var lastReadAt: Date?

    public init(
        id: String,
        syncKey: String? = nil,
        title: String,
        author: String = "本地书籍",
        format: Format,
        relativePath: String? = nil,
        remoteFileName: String? = nil,
        wenkuAid: Int? = nil,
        fileSize: Int64? = nil,
        addedAt: Date = Date(),
        lastReadAt: Date? = nil
    ) {
        self.id = id
        self.syncKey = syncKey ?? id
        self.title = title
        self.author = author
        self.format = format
        self.relativePath = relativePath
        self.remoteFileName = remoteFileName
        self.wenkuAid = wenkuAid
        self.fileSize = fileSize
        self.addedAt = addedAt
        self.lastReadAt = lastReadAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, syncKey, title, author, format, relativePath, remoteFileName, wenkuAid, fileSize, addedAt, lastReadAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        self.id = id
        self.syncKey = try c.decodeIfPresent(String.self, forKey: .syncKey) ?? id
        self.title = try c.decode(String.self, forKey: .title)
        self.author = try c.decodeIfPresent(String.self, forKey: .author) ?? "本地书籍"
        self.format = try c.decode(Format.self, forKey: .format)
        self.relativePath = try c.decodeIfPresent(String.self, forKey: .relativePath)
        self.remoteFileName = try c.decodeIfPresent(String.self, forKey: .remoteFileName)
        self.wenkuAid = try c.decodeIfPresent(Int.self, forKey: .wenkuAid)
        self.fileSize = try c.decodeIfPresent(Int64.self, forKey: .fileSize)
        self.addedAt = try c.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        self.lastReadAt = try c.decodeIfPresent(Date.self, forKey: .lastReadAt)
    }

    /// True if this book exists only on WebDAV and has not been downloaded locally yet.
    public var isCloudOnly: Bool {
        format != .wenku8 && relativePath == nil && remoteFileName != nil
    }

    public var isWenku8: Bool {
        format == .wenku8 && (wenkuAid ?? 0) > 0
    }
}

/// Lightweight chapter metadata used for TOC and lazy content loading.
public struct ChapterMeta: Codable, Identifiable, Equatable {
    public let index: Int
    public let title: String
    /// Byte/UTF-16 range or internal EPUB href depending on parser.
    public let sourceRef: String
    /// Estimated UTF-16 character length for overall book progress computation.
    public let estimatedLength: Int

    public var id: Int { index }

    public init(index: Int, title: String, sourceRef: String, estimatedLength: Int) {
        self.index = index
        self.title = title
        self.sourceRef = sourceRef
        self.estimatedLength = estimatedLength
    }
}

/// Loaded chapter text content ready for CoreText typesetting.
public struct ChapterContent: Equatable {
    public let index: Int
    public let title: String
    /// Cleaned paragraphs (without leading/trailing blank lines).
    public let paragraphs: [String]
    /// Optional high-res illustration URLs attached to this chapter (e.g. Wenku8 light novel plates).
    public let imageURLs: [String]
    /// True when this chapter payload is a transient load-failure notice and must NOT be cached.
    public let isLoadError: Bool

    public init(
        index: Int,
        title: String,
        paragraphs: [String],
        imageURLs: [String] = [],
        isLoadError: Bool = false
    ) {
        self.index = index
        self.title = title
        self.paragraphs = paragraphs
        self.imageURLs = imageURLs
        self.isLoadError = isLoadError
    }

    public var isEmpty: Bool {
        paragraphs.isEmpty && title.isEmpty && imageURLs.isEmpty
    }
}

/// Reading location anchor modeled after Qidian's `QDPageIndex`.
/// Storing `characterOffset` guarantees stable re-pagination when font/spacing changes.
public struct PageIndex: Codable, Equatable, Hashable {
    public let chapterIndex: Int
    public let pageIndex: Int
    /// UTF-16 offset within the chapter's rendered NSAttributedString.
    public let characterOffset: Int

    public init(chapterIndex: Int, pageIndex: Int, characterOffset: Int = 0) {
        self.chapterIndex = chapterIndex
        self.pageIndex = pageIndex
        self.characterOffset = characterOffset
    }
}

/// Persisted reading progress for a book.
public struct ReadingProgress: Codable, Equatable {
    public let bookId: String
    public var chapterIndex: Int
    public var characterOffset: Int
    public var overallProgress: Double // 0.0 ... 1.0
    public var updatedAt: Date

    public init(
        bookId: String,
        chapterIndex: Int,
        characterOffset: Int,
        overallProgress: Double,
        updatedAt: Date = Date()
    ) {
        self.bookId = bookId
        self.chapterIndex = chapterIndex
        self.characterOffset = characterOffset
        self.overallProgress = overallProgress
        self.updatedAt = updatedAt
    }
}

/// User bookmark within a book.
public struct Bookmark: Codable, Identifiable, Equatable {
    public let id: String
    public let bookId: String
    public let chapterIndex: Int
    public let chapterTitle: String
    public let characterOffset: Int
    public let snippet: String
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        bookId: String,
        chapterIndex: Int,
        chapterTitle: String,
        characterOffset: Int,
        snippet: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.bookId = bookId
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.characterOffset = characterOffset
        self.snippet = snippet
        self.createdAt = createdAt
    }
}

/// Tombstone recording a deleted bookmark so WebDAV bidirectional sync propagates
/// deletions to the cloud and across devices instead of resurrecting deleted bookmarks.
public struct BookmarkDeletion: Codable, Equatable {
    public let id: String
    public let chapterIndex: Int?
    public let characterOffset: Int?
    public let deletedAt: Date

    public init(
        id: String,
        chapterIndex: Int? = nil,
        characterOffset: Int? = nil,
        deletedAt: Date = Date()
    ) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.characterOffset = characterOffset
        self.deletedAt = deletedAt
    }
}
