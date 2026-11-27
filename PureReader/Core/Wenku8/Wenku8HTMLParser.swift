import Foundation

/// Pure, fault-tolerant HTML parser for Wenku8 static web pages:
/// - `/book/{aid}.htm` (metadata & cover)
/// - `/novel/{aid/1000}/{aid}/index.htm` (volumes & chapters)
/// - `/novel/{aid/1000}/{aid}/{cid}.htm` (chapter text & inline illustrations)
public enum Wenku8HTMLParser {

    // MARK: - Encoding

    /// Decodes Wenku8 HTML bytes (typically GBK / GB18030, occasionally UTF-8).
    public static func decodeHTML(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        let headerSlice = data.prefix(1024)
        let headerASCII = String(decoding: headerSlice, as: UTF8.self).lowercased()

        let gbCF = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        let gbEncoding = String.Encoding(rawValue: gbCF)

        if headerASCII.contains("charset=utf-8") || headerASCII.contains("charset=\"utf-8\"") {
            if let s = String(data: data, encoding: .utf8) { return s }
        }
        if headerASCII.contains("charset=gbk") || headerASCII.contains("charset=gb2312") || headerASCII.contains("charset=gb18030") {
            if let s = String(data: data, encoding: gbEncoding) { return s }
        }

        // Default heuristic: Wenku8 static HTML is almost always GB18030; fall back to UTF-8.
        if let s = String(data: data, encoding: gbEncoding) {
            return s
        }
        if let s = String(data: data, encoding: .utf8) {
            return s
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - AID Extraction

    /// Extracts Wenku8 `aid` from a wenku8 URL (`/book/1234.htm` or `/novel/1/1234/...`).
    public static func extractAid(from url: URL) -> Int? {
        guard let host = url.host?.lowercased(),
              host.contains("wenku8") else {
            return nil
        }
        return extractAid(fromPathOrString: url.path)
    }

    /// Extracts Wenku8 `aid` from a raw user input (plain integer `1234`, full URL, or path).
    public static func extractAid(fromUserInput rawInput: String) -> Int? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = Int(trimmed), direct > 0 {
            return direct
        }
        if let url = URL(string: trimmed), let aid = extractAid(from: url) {
            return aid
        }
        return extractAid(fromPathOrString: trimmed)
    }

    private static func extractAid(fromPathOrString text: String) -> Int? {
        // 1. /book/1234.htm
        if let match = firstRegexCapture(#"/book/(\d+)\.htm"#, in: text),
           let aid = Int(match), aid > 0 {
            return aid
        }
        // 2. /novel/1/1234/index.htm or /novel/1/1234/56789.htm
        if let match = firstRegexCapture(#"/novel/\d+/(\d+)(?:/|$)"#, in: text),
           let aid = Int(match), aid > 0 {
            return aid
        }
        // 3. aid=1234 or id=1234 query param
        if let match = firstRegexCapture(#"[?&](?:aid|id)=(\d+)"#, in: text),
           let aid = Int(match), aid > 0 {
            return aid
        }
        return nil
    }

    // MARK: - Book Detail (`/book/{aid}.htm`)

    public static func parseBookDetail(html: String, aid: Int, host: String = Wenku8Client.defaultHost) -> Wenku8BookMetadata {
        // 1. Title
        var title = ""
        if let spanTitle = firstRegexCapture(#"<span[^>]*font-size:\s*16px[^>]*>\s*<b>(.*?)</b>"#, in: html) {
            title = cleanInlineText(spanTitle)
        }
        if title.isEmpty, let pageTitle = firstRegexCapture(#"<title>(.*?)</title>"#, in: html) {
            let parts = decodeEntities(pageTitle).components(separatedBy: " - ")
            if let first = parts.first {
                title = first.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if title.isEmpty {
            title = "轻小说 #\(aid)"
        }

        // 2. Author, Press, Status, LastUpdate
        let author = cleanInlineText(firstRegexCapture(#"小说作者：([^<\r\n]+)"#, in: html) ?? "")
        let press = cleanInlineText(firstRegexCapture(#"文库分类：([^<\r\n]+)"#, in: html) ?? "")
        let status = cleanInlineText(firstRegexCapture(#"文章状态：([^<\r\n]+)"#, in: html) ?? "")
        let lastUpdate = cleanInlineText(firstRegexCapture(#"最后更新：([^<\r\n]+)"#, in: html) ?? "")

        // 3. Cover URL (normalize to https)
        var coverURL = firstRegexCapture(#"<img[^>]+src=["'](https?://img\.wenku8\.[^"']+)["']"#, in: html) ?? ""
        if coverURL.hasPrefix("http://") {
            coverURL = "https://" + coverURL.dropFirst("http://".count)
        }
        if coverURL.isEmpty {
            coverURL = Wenku8BookMetadata.defaultCoverURL(aid: aid)
        }

        // 4. Intro
        var intro = ""
        if let rawIntro = firstRegexCapture(#"内容简介：</span>\s*<br\s*/?>\s*<span[^>]*>(.*?)</span>"#, in: html) {
            intro = cleanBlockText(rawIntro)
        }

        return Wenku8BookMetadata(
            aid: aid,
            title: title,
            author: author.isEmpty ? (press.isEmpty ? "轻小说文库" : press) : author,
            press: press,
            status: status,
            lastUpdate: lastUpdate,
            intro: intro,
            coverURL: coverURL,
            preferredHost: host
        )
    }

    // MARK: - Catalog (`/novel/{dir}/{aid}/index.htm`)

    public static func parseCatalog(html: String) -> [Wenku8ChapterEntry] {
        guard let cellRegex = try? NSRegularExpression(
            pattern: #"<td\s+class=["'](vcss|ccss)["'][^>]*>(.*?)</td>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return []
        }

        let nsHTML = html as NSString
        let matches = cellRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))

        var currentVolume = ""
        var entries: [Wenku8ChapterEntry] = []
        var seenCids: Set<Int> = []

        for m in matches {
            guard m.numberOfRanges >= 3 else { continue }
            let cls = nsHTML.substring(with: m.range(at: 1)).lowercased()
            let inner = nsHTML.substring(with: m.range(at: 2))

            if cls == "vcss" {
                let vol = cleanInlineText(inner)
                if !vol.isEmpty {
                    currentVolume = vol
                }
            } else if cls == "ccss" {
                guard let hrefMatch = firstRegexCaptures(
                    #"<a[^>]+href=["'](\d+)\.htm["'][^>]*>(.*?)</a>"#,
                    in: inner
                ),
                      hrefMatch.count >= 2,
                      let cid = Int(hrefMatch[0]),
                      cid > 0 else {
                    continue
                }
                guard !seenCids.contains(cid) else { continue }
                seenCids.insert(cid)

                let chTitle = cleanInlineText(hrefMatch[1])
                entries.append(
                    Wenku8ChapterEntry(
                        cid: cid,
                        volumeTitle: currentVolume,
                        title: chTitle.isEmpty ? "第 \(entries.count + 1) 章" : chTitle
                    )
                )
            }
        }

        return entries
    }

    // MARK: - Chapter Content (`/novel/{dir}/{aid}/{cid}.htm`)

    public static func parseChapterContent(html: String) -> Wenku8ParsedChapter {
        let contentHTML = extractBalancedDivContent(id: "content", from: html) ?? html

        // 1. Extract all illustration image URLs (typically inside <div class="divimage"><a ...><img src="...">)
        var imageURLs: [String] = []
        var seenImages: Set<String> = []
        if let imgRegex = try? NSRegularExpression(
            pattern: #"<img[^>]+src=["']([^"']+)["']"#,
            options: [.caseInsensitive]
        ) {
            let ns = contentHTML as NSString
            let matches = imgRegex.matches(in: contentHTML, range: NSRange(location: 0, length: ns.length))
            for m in matches where m.numberOfRanges >= 2 {
                var src = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if src.hasPrefix("//") {
                    src = "https:" + src
                }
                guard src.hasPrefix("http://") || src.hasPrefix("https://") else { continue }
                // Skip tiny site icons/ads if any
                let lower = src.lowercased()
                if lower.contains("/images/") && !lower.contains("pictures") { continue }
                if !seenImages.contains(src) {
                    seenImages.insert(src)
                    imageURLs.append(src)
                }
            }
        }

        // 2. Strip Wenku8 watermark lists (<ul id="contentdp">...</ul>) and image container divs
        var cleaned = contentHTML
        cleaned = replaceRegex(#"<ul[^>]*id=["']contentdp["'][^>]*>.*?</ul>"#, in: cleaned, with: "")
        cleaned = replaceRegex(#"<div[^>]*class=["']divimage["'][^>]*>.*?</div>"#, in: cleaned, with: "\n")
        cleaned = replaceRegex(#"<script[^>]*>.*?</script>"#, in: cleaned, with: "")
        cleaned = replaceRegex(#"<style[^>]*>.*?</style>"#, in: cleaned, with: "")

        // Convert line break tags to newlines before stripping remaining tags
        cleaned = replaceRegex(#"<br\s*/?>"#, in: cleaned, with: "\n")
        cleaned = replaceRegex(#"</(?:p|div|li|h[1-6])>"#, in: cleaned, with: "\n")
        cleaned = replaceRegex(#"<[^>]+>"#, in: cleaned, with: "")
        cleaned = decodeEntities(cleaned)

        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}\u{00A0}\u{FEFF}"))
        var paragraphs: [String] = []
        for rawLine in cleaned.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: trimSet)
            guard !trimmed.isEmpty else { continue }
            // Extra safeguard against stray Wenku8 banner lines
            if trimmed.hasPrefix("本文来自 轻小说文库") || trimmed.hasPrefix("最新最全的日本动漫轻小说") {
                continue
            }
            paragraphs.append(trimmed)
        }

        return Wenku8ParsedChapter(paragraphs: paragraphs, imageURLs: imageURLs)
    }

    /// Detects legacy placeholder hint lines from earlier cached JSON chapters so they are
    /// transparently stripped now that illustrations render directly inline in the reader.
    public static func isLegacyIllustrationHint(_ paragraph: String) -> Bool {
        let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("本章节共包含 ") && trimmed.hasSuffix(" 张高清轻小说插图。") {
            return true
        }
        if trimmed == "点击屏幕右上角「查看插图」按钮即可全屏缩放浏览与保存全部插图。" {
            return true
        }
        if trimmed.hasPrefix("（本章另含 ") && trimmed.hasSuffix(" 张插图，点击右上角「查看插图」可全屏浏览）") {
            return true
        }
        return false
    }

    // MARK: - Full-Book UTF-8 TXT Splitter (`dl2.wenku8.com/txtutf8/{dir}/{aid}.txt`)

    /// Splits a single downloaded Wenku8 full-book UTF-8 TXT into per-`cid` paragraph arrays aligned
    /// with `chapters` from `index.htm`. Illustration chapters are intentionally skipped so they
    /// load their real high-resolution image URLs on demand from HTML.
    public static func splitFullBookText(
        _ fullText: String,
        matching chapters: [Wenku8ChapterEntry]
    ) -> [Int: [String]] {
        guard !fullText.isEmpty, !chapters.isEmpty else { return [:] }

        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}\u{00A0}\u{FEFF}"))
        let rawLines = fullText.components(separatedBy: .newlines)
        let compactLines: [String] = rawLines.map { normalizeHeadingForMatch($0) }

        // 1. Locate each chapter's heading line index monotonically in the full TXT
        var anchors: [(chapterIndex: Int, cid: Int, lineIndex: Int, isIllustration: Bool)] = []
        var searchCursor = 0

        for (idx, entry) in chapters.enumerated() {
            let isIllus = isIllustrationTitle(entry.title)
            let volNorm = normalizeHeadingForMatch(entry.volumeTitle)
            let titleNorm = normalizeHeadingForMatch(entry.title)
            var candidates: Set<String> = []
            if !volNorm.isEmpty && !titleNorm.isEmpty {
                candidates.insert(volNorm + titleNorm)
            }
            if !titleNorm.isEmpty {
                candidates.insert(titleNorm)
            }
            guard !candidates.isEmpty else { continue }

            // Bound forward scan window for robustness when one chapter is missing from TXT,
            // while still allowing full scan for the very first anchor.
            var foundLine: Int?
            for lineIdx in searchCursor..<compactLines.count {
                let compact = compactLines[lineIdx]
                if compact.isEmpty { continue }
                if candidates.contains(compact) {
                    foundLine = lineIdx
                    break
                }
            }
            if let lineIdx = foundLine {
                anchors.append((chapterIndex: idx, cid: entry.cid, lineIndex: lineIdx, isIllustration: isIllus))
                searchCursor = lineIdx + 1
            }
        }

        guard !anchors.isEmpty else { return [:] }

        // 2. Slice paragraphs between consecutive matched chapter anchors
        var result: [Int: [String]] = [:]
        for i in 0..<anchors.count {
            let current = anchors[i]
            if current.isIllustration { continue }

            let startLine = current.lineIndex + 1
            let endLine = (i + 1 < anchors.count) ? anchors[i + 1].lineIndex : rawLines.count
            guard startLine < endLine else { continue }

            var paragraphs: [String] = []
            for lineIdx in startLine..<endLine {
                let cleaned = rawLines[lineIdx].trimmingCharacters(in: trimSet)
                guard !cleaned.isEmpty else { continue }
                if cleaned.hasPrefix("★☆★☆") || cleaned.hasPrefix("本文来自 轻小说文库") || cleaned.hasPrefix("最新最全的日本动漫轻小说") {
                    continue
                }
                paragraphs.append(cleaned)
            }
            if !paragraphs.isEmpty {
                result[current.cid] = paragraphs
            }
        }

        return result
    }

    public static func isIllustrationTitle(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t == "插图" || t == "插圖" || t.hasSuffix(" 插图") || t.hasSuffix(" 插圖")
    }

    private static func normalizeHeadingForMatch(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "\u{3000}" || scalar == "\u{00A0}" || scalar == "\u{FEFF}" {
                continue
            }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    // MARK: - Balanced `<div>` Extractor

    /// Extracts inner HTML of `<div id="\(id)" ...>...</div>`, properly counting nested `<div>` tags
    /// so illustration chapters containing `<div class="divimage">...</div>` are never truncated early.
    internal static func extractBalancedDivContent(id: String, from html: String) -> String? {
        guard let openRegex = try? NSRegularExpression(
            pattern: #"<div\b[^>]*\bid=["']"# + NSRegularExpression.escapedPattern(for: id) + #"["'][^>]*>"#,
            options: [.caseInsensitive]
        ) else {
            return nil
        }

        let ns = html as NSString
        guard let startMatch = openRegex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }

        let contentStart = startMatch.range.location + startMatch.range.length
        guard let tagRegex = try? NSRegularExpression(pattern: #"</?div\b[^>]*>"#, options: [.caseInsensitive]) else {
            return nil
        }

        var depth = 1
        var cursor = contentStart
        let totalLen = ns.length

        while cursor < totalLen {
            let searchRange = NSRange(location: cursor, length: totalLen - cursor)
            guard let match = tagRegex.firstMatch(in: html, range: searchRange) else {
                break
            }
            let tag = ns.substring(with: match.range).lowercased()
            if tag.hasPrefix("</div") {
                depth -= 1
                if depth == 0 {
                    return ns.substring(with: NSRange(location: contentStart, length: match.range.location - contentStart))
                }
            } else if !tag.hasSuffix("/>") {
                depth += 1
            }
            cursor = match.range.location + match.range.length
        }

        // Fallback if closing tag was malformed in upstream HTML
        let tail = ns.substring(from: contentStart)
        if let footRange = tail.range(of: "id=\"footlink\"", options: .caseInsensitive) {
            return String(tail[..<footRange.lowerBound])
        }
        return tail
    }

    // MARK: - HTML Entity & Regex Helpers

    private static func cleanInlineText(_ raw: String) -> String {
        let noTags = replaceRegex(#"<[^>]+>"#, in: raw, with: "")
        let decoded = decodeEntities(noTags)
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}\u{00A0}\u{FEFF}"))
        return decoded.trimmingCharacters(in: trimSet)
    }

    private static func cleanBlockText(_ raw: String) -> String {
        var s = replaceRegex(#"<br\s*/?>"#, in: raw, with: "\n")
        s = replaceRegex(#"<[^>]+>"#, in: s, with: "")
        s = decodeEntities(s)
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}\u{00A0}\u{FEFF}"))
        return s.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: trimSet) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    public static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var s = text
        let named: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&apos;", "'"),
            ("&#39;", "'"),
            ("&mdash;", "—"),
            ("&hellip;", "…"),
            ("&ldquo;", "“"),
            ("&rdquo;", "”"),
            ("&lsquo;", "‘"),
            ("&rsquo;", "’")
        ]
        for (k, v) in named {
            if s.contains(k) {
                s = s.replacingOccurrences(of: k, with: v)
            }
        }

        // Numeric entities &#1234; and &#x1F600;
        if s.contains("&#"),
           let numRegex = try? NSRegularExpression(pattern: #"&#(x[0-9a-fA-F]+|\d+);"#) {
            let ns = s as NSString
            let matches = numRegex.matches(in: s, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var result = s
                for m in matches.reversed() {
                    guard m.numberOfRanges >= 2 else { continue }
                    let codeStr = ns.substring(with: m.range(at: 1))
                    let value: UInt32?
                    if codeStr.lowercased().hasPrefix("x") {
                        value = UInt32(codeStr.dropFirst(), radix: 16)
                    } else {
                        value = UInt32(codeStr, radix: 10)
                    }
                    if let v = value, let scalar = UnicodeScalar(v), let swiftRange = Range(m.range, in: result) {
                        result.replaceSubrange(swiftRange, with: String(Character(scalar)))
                    }
                }
                s = result
            }
        }
        return s
    }

    private static func firstRegexCapture(_ pattern: String, in text: String) -> String? {
        firstRegexCaptures(pattern, in: text)?.first
    }

    private static func firstRegexCaptures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return nil
        }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else {
            return nil
        }
        var captures: [String] = []
        for idx in 1..<match.numberOfRanges {
            let r = match.range(at: idx)
            if r.location != NSNotFound {
                captures.append(ns.substring(with: r))
            } else {
                captures.append("")
            }
        }
        return captures
    }

    private static func replaceRegex(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return text
        }
        let ns = text as NSString
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: template
        )
    }
}
