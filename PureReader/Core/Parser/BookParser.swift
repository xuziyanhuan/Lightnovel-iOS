import Foundation

public enum BookParserError: LocalizedError {
    case fileNotFound
    case unsupportedFormat(String)
    case encodingDetectionFailed
    case invalidArchive(String)
    case invalidEPUBStructure(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound:
            return "找不到本地书籍文件。"
        case .unsupportedFormat(let ext):
            return "暂不支持该文件格式（.\(ext)），目前支持 TXT 和 EPUB。"
        case .encodingDetectionFailed:
            return "无法识别该文本文件的字符编码。"
        case .invalidArchive(let detail):
            return "EPUB 压缩包解析失败：\(detail)"
        case .invalidEPUBStructure(let detail):
            return "EPUB 目录结构无效：\(detail)"
        }
    }
}

/// Abstract data source for any opened local book (TXT, EPUB, or Wenku8 online/cached book).
public protocol BookDataSource: AnyObject {
    var bookTitle: String? { get }
    var bookAuthor: String? { get }
    var chapters: [ChapterMeta] { get }
    /// When `true`, `ChapterCacheManager` avoids aggressive immediate neighbor network prefetching.
    var prefersLazyPrefetch: Bool { get }

    func loadChapterContent(at index: Int) -> ChapterContent
    func isChapterCachedLocally(at index: Int) -> Bool
}

public extension BookDataSource {
    var prefersLazyPrefetch: Bool { false }
    func isChapterCachedLocally(at index: Int) -> Bool { true }
}

public enum BookParserFactory {
    public static func makeDataSource(for book: Book, store: ReadingStore = .shared) throws -> BookDataSource {
        switch book.format {
        case .txt:
            guard let url = store.fileURL(for: book), FileManager.default.fileExists(atPath: url.path) else {
                throw BookParserError.fileNotFound
            }
            return try TXTBookParser(fileURL: url, fallbackTitle: book.title)
        case .epub:
            guard let url = store.fileURL(for: book), FileManager.default.fileExists(atPath: url.path) else {
                throw BookParserError.fileNotFound
            }
            return try EPUBBookParser(fileURL: url)
        case .wenku8:
            guard let aid = book.wenkuAid, aid > 0 else {
                throw Wenku8Error.invalidAid
            }
            let dir = store.wenku8Directory(forAid: aid)
            return try Wenku8BookDataSource(aid: aid, bookDirectory: dir)
        }
    }
}
