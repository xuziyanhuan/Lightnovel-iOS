import Foundation

/// Parsed metadata for a Wenku8 light novel (`/book/{aid}.htm`).
public struct Wenku8BookMetadata: Codable, Equatable {
    public let aid: Int
    public var title: String
    public var author: String
    public var press: String
    public var status: String
    public var lastUpdate: String
    public var intro: String
    public var coverURL: String
    public var preferredHost: String

    public init(
        aid: Int,
        title: String,
        author: String = "",
        press: String = "",
        status: String = "",
        lastUpdate: String = "",
        intro: String = "",
        coverURL: String = "",
        preferredHost: String = Wenku8Client.defaultHost
    ) {
        self.aid = aid
        self.title = title
        self.author = author
        self.press = press
        self.status = status
        self.lastUpdate = lastUpdate
        self.intro = intro
        self.coverURL = coverURL
        self.preferredHost = preferredHost
    }

    public static func defaultCoverURL(aid: Int) -> String {
        "https://img.wenku8.com/image/\(aid / 1000)/\(aid)/\(aid)s.jpg"
    }
}

/// Single chapter entry parsed from `/novel/{aid/1000}/{aid}/index.htm`.
public struct Wenku8ChapterEntry: Codable, Equatable, Identifiable {
    public let cid: Int
    public let volumeTitle: String
    public let title: String

    public var id: Int { cid }

    public init(cid: Int, volumeTitle: String, title: String) {
        self.cid = cid
        self.volumeTitle = volumeTitle
        self.title = title
    }

    /// Display title combining volume context when helpful.
    public var displayTitle: String {
        let vol = volumeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let ch = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if vol.isEmpty { return ch }
        if ch.hasPrefix(vol) { return ch }
        return "\(vol) · \(ch)"
    }
}

/// Persisted on-disk manifest for a Wenku8 book stored under `PureReaderBooks/wenku8/{aid}/manifest.json`.
public struct Wenku8BookManifest: Codable, Equatable {
    public var metadata: Wenku8BookMetadata
    public var chapters: [Wenku8ChapterEntry]
    public var updatedAt: Date

    public init(
        metadata: Wenku8BookMetadata,
        chapters: [Wenku8ChapterEntry],
        updatedAt: Date = Date()
    ) {
        self.metadata = metadata
        self.chapters = chapters
        self.updatedAt = updatedAt
    }
}

/// Parsed chapter payload cached per-chapter as JSON (`chapters/{cid}.json`).
public struct Wenku8ParsedChapter: Codable, Equatable {
    public let paragraphs: [String]
    public let imageURLs: [String]

    public init(paragraphs: [String], imageURLs: [String] = []) {
        self.paragraphs = paragraphs
        self.imageURLs = imageURLs
    }
}

public enum Wenku8Error: LocalizedError {
    case invalidAid
    case invalidURL
    case httpStatus(Int)
    case emptyCatalog
    case networkFailure(String)
    case missingManifest

    public var errorDescription: String? {
        switch self {
        case .invalidAid:
            return "无效的轻小说文库书号（AID）。"
        case .invalidURL:
            return "无法构造轻小说文库请求地址。"
        case .httpStatus(let code):
            return "轻小说文库返回异常状态码（HTTP \(code)）。"
        case .emptyCatalog:
            return "未能解析到该作品的章节目录，请稍后重试。"
        case .networkFailure(let detail):
            return "网络连接失败：\(detail)"
        case .missingManifest:
            return "找不到该文库书籍的本地目录缓存，请尝试刷新目录。"
        }
    }
}
