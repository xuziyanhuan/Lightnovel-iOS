import Foundation
import Compression

/// Zero-dependency pure-Swift EPUB parser (EPUB 2 & EPUB 3).
/// Extracts entries directly from the ZIP archive using Apple's native `Compression` framework,
/// parses `container.xml`, OPF manifest/spine, NCX/NAV titles, and converts XHTML chapters to clean paragraphs.
public final class EPUBBookParser: BookDataSource {
    public private(set) var bookTitle: String?
    public private(set) var bookAuthor: String?
    public private(set) var coverImageData: Data?
    public private(set) var chapters: [ChapterMeta] = []

    private let zipArchive: SimpleZipArchive
    private let opfDirectory: String
    private var spinePaths: [String] = []

    public init(fileURL: URL) throws {
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        self.zipArchive = try SimpleZipArchive(data: data)

        // 1. Parse META-INF/container.xml to locate the .opf rootfile
        guard let containerData = zipArchive.extractEntry(named: "META-INF/container.xml") else {
            throw BookParserError.invalidEPUBStructure("缺少 META-INF/container.xml")
        }
        guard let opfPath = Self.parseContainerOPFPath(from: containerData) else {
            throw BookParserError.invalidEPUBStructure("无法定位 OPF rootfile")
        }

        if let slashIdx = opfPath.lastIndex(of: "/") {
            self.opfDirectory = String(opfPath[...slashIdx])
        } else {
            self.opfDirectory = ""
        }

        // 2. Parse OPF metadata, manifest, and spine
        guard let opfData = zipArchive.extractEntry(named: opfPath) else {
            throw BookParserError.invalidEPUBStructure("找不到 OPF 文件：\(opfPath)")
        }
        let opf = OPFParser.parse(data: opfData)
        self.bookTitle = opf.title
        self.bookAuthor = opf.author

        if let coverHref = opf.coverImageHref {
            let coverPath = Self.resolvePath(baseDir: opfDirectory, relative: coverHref)
            self.coverImageData = zipArchive.extractEntry(named: coverPath)
        }

        // 3. Parse TOC titles from NCX (EPUB 2) or NAV (EPUB 3)
        var hrefToTitle: [String: String] = [:]
        if let ncxHref = opf.ncxHref {
            let ncxFullPath = Self.resolvePath(baseDir: opfDirectory, relative: ncxHref)
            if let ncxData = zipArchive.extractEntry(named: ncxFullPath) {
                let ncxDir = Self.directory(of: ncxFullPath)
                let entries = NCXParser.parse(data: ncxData)
                for (src, label) in entries {
                    let cleanSrc = src.components(separatedBy: "#").first ?? src
                    let resolved = Self.resolvePath(baseDir: ncxDir, relative: cleanSrc)
                    if hrefToTitle[resolved] == nil {
                        hrefToTitle[resolved] = label
                    }
                }
            }
        }
        if hrefToTitle.isEmpty, let navHref = opf.navHref {
            let navFullPath = Self.resolvePath(baseDir: opfDirectory, relative: navHref)
            if let navData = zipArchive.extractEntry(named: navFullPath) {
                let navDir = Self.directory(of: navFullPath)
                let entries = NavXHTMLParser.parse(data: navData)
                for (src, label) in entries {
                    let cleanSrc = src.components(separatedBy: "#").first ?? src
                    let resolved = Self.resolvePath(baseDir: navDir, relative: cleanSrc)
                    if hrefToTitle[resolved] == nil {
                        hrefToTitle[resolved] = label
                    }
                }
            }
        }

        // 4. Build ChapterMeta list from spine
        var metas: [ChapterMeta] = []
        var paths: [String] = []
        for idref in opf.spineItemRefs {
            guard let href = opf.manifest[idref] else { continue }
            let fullPath = Self.resolvePath(baseDir: opfDirectory, relative: href)
            guard let entryInfo = zipArchive.entryInfo(named: fullPath) else { continue }

            let fallbackTitle = "第 \(metas.count + 1) 章"
            let title = hrefToTitle[fullPath]?.trimmingCharacters(in: .whitespacesAndNewlines)
            metas.append(ChapterMeta(
                index: metas.count,
                title: (title?.isEmpty == false) ? title! : fallbackTitle,
                sourceRef: fullPath,
                estimatedLength: max(200, Int(entryInfo.uncompressedSize) / 2)
            ))
            paths.append(fullPath)
        }

        if metas.isEmpty {
            throw BookParserError.invalidEPUBStructure("未找到任何可读章节")
        }

        self.chapters = metas
        self.spinePaths = paths
    }

    public func loadChapterContent(at index: Int) -> ChapterContent {
        guard index >= 0, index < spinePaths.count else {
            return ChapterContent(index: index, title: "", paragraphs: [])
        }
        let path = spinePaths[index]
        let meta = chapters[index]
        guard let htmlData = zipArchive.extractEntry(named: path),
              let html = String(data: htmlData, encoding: .utf8) ?? String(data: htmlData, encoding: .utf16) else {
            return ChapterContent(index: index, title: meta.title, paragraphs: ["（章节内容读取失败）"])
        }

        let extracted = Self.extractTextFromXHTML(html)
        var title = meta.title
        var paragraphs = extracted.paragraphs

        if let heading = extracted.heading, !heading.isEmpty {
            if title.hasPrefix("第 ") && title.hasSuffix(" 章") {
                title = heading
            }
            if paragraphs.first == heading || paragraphs.first == title {
                paragraphs.removeFirst()
            }
        } else if paragraphs.first == title {
            paragraphs.removeFirst()
        }

        return ChapterContent(index: index, title: title, paragraphs: paragraphs)
    }

    // MARK: - Path Utilities

    private static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[...slash])
    }

    private static func resolvePath(baseDir: String, relative: String) -> String {
        let decoded = relative.removingPercentEncoding ?? relative
        let combined = baseDir + decoded
        var stack: [String] = []
        for component in combined.split(separator: "/") {
            if component == "." || component.isEmpty { continue }
            if component == ".." {
                if !stack.isEmpty { stack.removeLast() }
            } else {
                stack.append(String(component))
            }
        }
        return stack.joined(separator: "/")
    }

    // MARK: - XHTML to Clean Paragraphs

    private static func extractTextFromXHTML(_ html: String) -> (heading: String?, paragraphs: [String]) {
        // Extract body if present
        var body = html
        if let bodyStart = html.range(of: "<body[^>]*>", options: [.regularExpression, .caseInsensitive]),
           let bodyEnd = html.range(of: "</body>", options: [.caseInsensitive], range: bodyStart.upperBound..<html.endIndex) {
            body = String(html[bodyStart.upperBound..<bodyEnd.lowerBound])
        }

        // Remove scripts and styles
        body = body.replacingOccurrences(of: "<script[\\s\\S]*?</script>", with: "", options: [.regularExpression, .caseInsensitive])
        body = body.replacingOccurrences(of: "<style[\\s\\S]*?</style>", with: "", options: [.regularExpression, .caseInsensitive])

        // Capture first h1/h2/h3 heading if available
        var heading: String?
        if let hRange = body.range(of: "<h[1-3][^>]*>([\\s\\S]*?)</h[1-3]>", options: [.regularExpression, .caseInsensitive]) {
            let rawH = String(body[hRange])
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            let cleanedH = decodeHTMLEntities(rawH).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanedH.isEmpty { heading = cleanedH }
        }

        // Normalize block tags into newline breaks
        body = body.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
        body = body.replacingOccurrences(of: "</(p|div|h[1-6]|li|blockquote|section|article|tr)>", with: "\n", options: [.regularExpression, .caseInsensitive])
        body = body.replacingOccurrences(of: "<(p|div|h[1-6]|li|blockquote)[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])

        // Strip remaining tags
        body = body.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        body = decodeHTMLEntities(body)

        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}\u{00A0}"))
        let paragraphs = body
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: trimSet) }
            .filter { !$0.isEmpty }

        return (heading, paragraphs)
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        var s = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")

        // Numeric entities &#1234; or &#x1F4A;
        if let regex = try? NSRegularExpression(pattern: "&#(x?[0-9A-Fa-f]+);", options: []) {
            let ns = s as NSString
            let matches = regex.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let codeStr = ns.substring(with: match.range(at: 1))
                let scalarVal: UInt32?
                if codeStr.hasPrefix("x") || codeStr.hasPrefix("X") {
                    scalarVal = UInt32(codeStr.dropFirst(), radix: 16)
                } else {
                    scalarVal = UInt32(codeStr, radix: 10)
                }
                if let val = scalarVal, let scalar = UnicodeScalar(val),
                   let swiftRange = Range(match.range, in: s) {
                    s.replaceSubrange(swiftRange, with: String(scalar))
                }
            }
        }
        return s
    }

    // MARK: - Container XML

    private static func parseContainerOPFPath(from data: Data) -> String? {
        final class Delegate: NSObject, XMLParserDelegate {
            var fullPath: String?
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
                if elementName.lowercased().hasSuffix("rootfile"), let path = attributeDict["full-path"] {
                    fullPath = path
                    parser.abortParsing()
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.fullPath
    }
}

// MARK: - OPF / NCX / NAV XML Parsers

private final class OPFParser: NSObject, XMLParserDelegate {
    var title: String?
    var author: String?
    var manifest: [String: String] = [:]
    var spineItemRefs: [String] = []
    var ncxHref: String?
    var navHref: String?
    var coverImageHref: String?

    private var currentElement = ""
    private var buffer = ""
    private var spineTocId: String?
    private var metaCoverId: String?
    private var imageItems: [(id: String, href: String)] = []

    static func parse(data: Data) -> OPFParser {
        let handler = OPFParser()
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        if let tocId = handler.spineTocId, let href = handler.manifest[tocId] {
            handler.ncxHref = href
        }
        if handler.coverImageHref == nil, let cid = handler.metaCoverId, let href = handler.manifest[cid] {
            handler.coverImageHref = href
        }
        if handler.coverImageHref == nil {
            handler.coverImageHref = handler.imageItems.first(where: {
                $0.id.lowercased().contains("cover") || $0.href.lowercased().contains("cover")
            })?.href
        }
        return handler
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        currentElement = local
        buffer = ""

        if local == "meta", attributeDict["name"]?.lowercased() == "cover", let content = attributeDict["content"] {
            metaCoverId = content
        } else if local == "item", let id = attributeDict["id"], let href = attributeDict["href"] {
            manifest[id] = href
            let mediaType = attributeDict["media-type"]?.lowercased() ?? ""
            let props = attributeDict["properties"]?.lowercased() ?? ""
            if mediaType == "application/x-dtbncx+xml" && ncxHref == nil {
                ncxHref = href
            }
            if props.contains("nav") && navHref == nil {
                navHref = href
            }
            if props.contains("cover-image") && coverImageHref == nil {
                coverImageHref = href
            }
            if mediaType.hasPrefix("image/") {
                imageItems.append((id: id, href: href))
            }
        } else if local == "spine", let toc = attributeDict["toc"] {
            spineTocId = toc
        } else if local == "itemref", let idref = attributeDict["idref"] {
            if attributeDict["linear"]?.lowercased() != "no" {
                spineItemRefs.append(idref)
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentElement == "title" || currentElement == "creator" {
            buffer += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if local == "title", !trimmed.isEmpty, title == nil {
            title = trimmed
        } else if local == "creator", !trimmed.isEmpty, author == nil {
            author = trimmed
        }
        currentElement = ""
        buffer = ""
    }
}

private final class NCXParser: NSObject, XMLParserDelegate {
    var entries: [(src: String, label: String)] = []
    private var inNavLabel = false
    private var inText = false
    private var currentLabel = ""

    static func parse(data: Data) -> [(src: String, label: String)] {
        let handler = NCXParser()
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        return handler.entries
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        if local == "navlabel" {
            inNavLabel = true
            currentLabel = ""
        } else if local == "text", inNavLabel {
            inText = true
        } else if local == "content", let src = attributeDict["src"] {
            let trimmed = currentLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                entries.append((src: src, label: trimmed))
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { currentLabel += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        if local == "text" { inText = false }
        if local == "navlabel" { inNavLabel = false }
    }
}

private final class NavXHTMLParser: NSObject, XMLParserDelegate {
    var entries: [(src: String, label: String)] = []
    private var currentHref: String?
    private var currentText = ""

    static func parse(data: Data) -> [(src: String, label: String)] {
        let handler = NavXHTMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        return handler.entries
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        if elementName.lowercased() == "a", let href = attributeDict["href"] {
            currentHref = href
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentHref != nil { currentText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName.lowercased() == "a", let href = currentHref {
            let label = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty {
                entries.append((src: href, label: label))
            }
            currentHref = nil
            currentText = ""
        }
    }
}

// MARK: - Minimal Zero-Dependency ZIP Reader

public final class SimpleZipArchive {
    public struct EntryInfo {
        public let name: String
        public let compressionMethod: UInt16
        public let compressedSize: UInt32
        public let uncompressedSize: UInt32
        public let localHeaderOffset: UInt32
    }

    private let data: Data
    private var entries: [String: EntryInfo] = [:]

    public init(data: Data) throws {
        self.data = data
        try parseCentralDirectory()
    }

    public func entryInfo(named name: String) -> EntryInfo? {
        entries[name]
    }

    public func extractEntry(named name: String) -> Data? {
        guard let info = entries[name] else { return nil }
        let localOffset = Int(info.localHeaderOffset)
        guard localOffset + 30 <= data.count else { return nil }
        guard readUInt32(at: localOffset) == 0x04034B50 else { return nil }

        let nameLen = Int(readUInt16(at: localOffset + 26))
        let extraLen = Int(readUInt16(at: localOffset + 28))
        let dataStart = localOffset + 30 + nameLen + extraLen
        let dataEnd = dataStart + Int(info.compressedSize)
        guard dataEnd <= data.count else { return nil }

        let compressedSlice = data[dataStart..<dataEnd]
        if info.compressionMethod == 0 {
            return Data(compressedSlice)
        } else if info.compressionMethod == 8 {
            return decompressRawDeflate(Data(compressedSlice), expectedSize: Int(info.uncompressedSize))
        }
        return nil
    }

    private func parseCentralDirectory() throws {
        // Locate End of Central Directory (EOCD) signature 0x06054B50 from the tail
        let minEOCDSize = 22
        guard data.count >= minEOCDSize else {
            throw BookParserError.invalidArchive("文件过小")
        }
        let maxSearchStart = max(0, data.count - 65557)
        var eocdOffset: Int?
        var cursor = data.count - minEOCDSize
        while cursor >= maxSearchStart {
            if readUInt32(at: cursor) == 0x06054B50 {
                eocdOffset = cursor
                break
            }
            cursor -= 1
        }
        guard let eocd = eocdOffset else {
            throw BookParserError.invalidArchive("未找到 ZIP 中央目录结束标记")
        }

        let entryCount = Int(readUInt16(at: eocd + 10))
        let cdOffset = Int(readUInt32(at: eocd + 16))
        var offset = cdOffset

        for _ in 0..<entryCount {
            guard offset + 46 <= data.count, readUInt32(at: offset) == 0x02014B50 else { break }
            let method = readUInt16(at: offset + 10)
            let compressedSize = readUInt32(at: offset + 20)
            let uncompressedSize = readUInt32(at: offset + 24)
            let nameLen = Int(readUInt16(at: offset + 28))
            let extraLen = Int(readUInt16(at: offset + 30))
            let commentLen = Int(readUInt16(at: offset + 32))
            let localHeaderOffset = readUInt32(at: offset + 42)

            let nameStart = offset + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= data.count else { break }

            if let name = String(data: data[nameStart..<nameEnd], encoding: .utf8) {
                entries[name] = EntryInfo(
                    name: name,
                    compressionMethod: method,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    localHeaderOffset: localHeaderOffset
                )
            }
            offset = nameEnd + extraLen + commentLen
        }
    }

    private func decompressRawDeflate(_ compressed: Data, expectedSize: Int) -> Data? {
        let bufferCapacity = max(expectedSize, compressed.count * 4, 4096)
        var dst = Data(count: bufferCapacity)
        let decodedCount = dst.withUnsafeMutableBytes { dstPtr in
            compressed.withUnsafeBytes { srcPtr in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstBase, bufferCapacity,
                    srcBase, compressed.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedCount > 0 else { return nil }
        dst.count = decodedCount
        return dst
    }

    private func readUInt16(at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32(at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
