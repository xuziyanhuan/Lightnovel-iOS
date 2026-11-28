import Foundation
import CoreText
import CoreGraphics

/// A single paginated page ready to draw via CoreText.
public final class PaginatedPage {
    public let chapterIndex: Int
    public let chapterTitle: String
    public let pageIndex: Int
    public let totalPagesInChapter: Int
    /// UTF-16 range inside the chapter's attributed string.
    public let range: NSRange
    public let ctFrame: CTFrame
    public let contentSize: CGSize
    /// First ~40 characters on this page, used for bookmark snippets.
    public let previewSnippet: String
    /// True if this page displays a transient network load error (eligible for one-tap retry).
    public let isLoadError: Bool
    /// Non-nil when this page renders an inline chapter illustration instead of CoreText lines.
    public let illustrationURL: String?
    /// Zero-based index within the chapter's illustration list.
    public let illustrationIndex: Int
    /// Total illustration count in this chapter.
    public let illustrationCount: Int
    /// All illustration URLs in this chapter (for jumping directly to the fullscreen gallery).
    public let allIllustrationURLs: [String]

    public init(
        chapterIndex: Int,
        chapterTitle: String,
        pageIndex: Int,
        totalPagesInChapter: Int,
        range: NSRange,
        ctFrame: CTFrame,
        contentSize: CGSize,
        previewSnippet: String,
        isLoadError: Bool = false,
        illustrationURL: String? = nil,
        illustrationIndex: Int = 0,
        illustrationCount: Int = 0,
        allIllustrationURLs: [String] = []
    ) {
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.pageIndex = pageIndex
        self.totalPagesInChapter = totalPagesInChapter
        self.range = range
        self.ctFrame = ctFrame
        self.contentSize = contentSize
        self.previewSnippet = previewSnippet
        self.isLoadError = isLoadError
        self.illustrationURL = illustrationURL
        self.illustrationIndex = illustrationIndex
        self.illustrationCount = illustrationCount
        self.allIllustrationURLs = allIllustrationURLs
    }

    public var pageAnchor: PageIndex {
        PageIndex(chapterIndex: chapterIndex, pageIndex: pageIndex, characterOffset: range.location)
    }

    public var isFirstPageOfChapter: Bool { pageIndex == 0 }
    public var isLastPageOfChapter: Bool { pageIndex >= totalPagesInChapter - 1 }
}

/// Complete paginated representation of a single chapter.
public final class PaginatedChapter {
    public let chapterIndex: Int
    public let title: String
    public let attributedString: NSAttributedString
    public let pages: [PaginatedPage]
    public let contentSize: CGSize
    public let isLoadError: Bool

    public init(
        chapterIndex: Int,
        title: String,
        attributedString: NSAttributedString,
        pages: [PaginatedPage],
        contentSize: CGSize,
        isLoadError: Bool = false
    ) {
        self.chapterIndex = chapterIndex
        self.title = title
        self.attributedString = attributedString
        self.pages = pages
        self.contentSize = contentSize
        self.isLoadError = isLoadError
    }

    public var pageCount: Int { pages.count }

    /// Finds the exact page containing `characterOffset` (used to preserve reading position after re-layout).
    public func pageIndex(forCharacterOffset offset: Int) -> Int {
        guard !pages.isEmpty else { return 0 }
        let clamped = max(0, offset)
        for (idx, page) in pages.enumerated() {
            let start = page.range.location
            let end = start + page.range.length
            if clamped >= start && clamped < end {
                return idx
            }
        }
        return clamped >= (pages.last?.range.location ?? 0) ? pages.count - 1 : 0
    }
}

/// Pure CoreText typesetting and pagination engine modeled after Qidian's
/// `QDReaderLocalDTCoreTextLayouter` + `QDReaderLocalPageCutter`.
public enum CoreTextLayouter {

    /// Builds the full styled `NSAttributedString` for a chapter (title + body paragraphs).
    public static func buildAttributedString(
        for chapter: ChapterContent,
        settings: ReaderSettings
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let theme = settings.theme
        let textCGColor = cgColor(fromHex: theme.textHex)

        let bodyFont = resolveCTFont(name: settings.fontFamily.postScriptRegular, size: settings.fontSize, isBold: false)
        let titleFont = resolveCTFont(name: settings.fontFamily.postScriptBold, size: round(settings.fontSize * 1.32), isBold: true)

        // 1. Chapter title block (styled cleanly at the top of page 0)
        let trimmedTitle = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            let titleParaStyle = makeParagraphStyle(
                alignment: .left,
                lineHeightMultiple: 1.25,
                paragraphSpacing: settings.fontSize * 1.15,
                paragraphSpacingBefore: settings.fontSize * 0.45,
                firstLineIndent: 0
            )
            let titleAttrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): titleFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): textCGColor,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): titleParaStyle
            ]
            result.append(NSAttributedString(string: trimmedTitle + "\n", attributes: titleAttrs))
        }

        // 2. Body paragraphs using Qidian's exact `lineHeightMultiple` (1.10 .. 2.00) & 2-em first-line indent
        let lineHeightMultiple = settings.lineSpacing.lineHeightMultiple
        let paragraphSpacing = settings.fontSize * settings.lineSpacing.paragraphSpacingFactor
        let firstLineIndent: CGFloat = settings.firstLineIndent ? (settings.fontSize * 2.0) : 0

        let bodyParaStyle = makeParagraphStyle(
            alignment: .justified,
            lineHeightMultiple: lineHeightMultiple,
            paragraphSpacing: paragraphSpacing,
            paragraphSpacingBefore: 0,
            firstLineIndent: firstLineIndent
        )
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): bodyFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): textCGColor,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): bodyParaStyle
        ]

        if chapter.paragraphs.isEmpty {
            if chapter.imageURLs.isEmpty {
                result.append(NSAttributedString(string: "（本章暂无正文内容）", attributes: bodyAttrs))
            }
        } else {
            let bodyText = chapter.paragraphs.joined(separator: "\n")
            result.append(NSAttributedString(string: bodyText, attributes: bodyAttrs))
        }

        return result
    }

    /// Paginates a chapter into exact CoreText frames sized to `contentSize`.
    /// Chapters containing illustrations produce dedicated full-page illustration pages directly inline.
    public static func paginate(
        chapter: ChapterContent,
        settings: ReaderSettings,
        contentSize: CGSize
    ) -> PaginatedChapter {
        let safeWidth = max(80, floor(contentSize.width))
        let safeHeight = max(80, floor(contentSize.height))
        let targetSize = CGSize(width: safeWidth, height: safeHeight)

        let attributed = buildAttributedString(for: chapter, settings: settings)
        let totalLength = attributed.length
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let pageRect = CGRect(origin: .zero, size: targetSize)
        let path = CGPath(rect: pageRect, transform: nil)

        let isPureIllustrationChapter = chapter.paragraphs.isEmpty && !chapter.imageURLs.isEmpty
        var rawFrames: [(range: NSRange, frame: CTFrame)] = []

        if !isPureIllustrationChapter {
            var currentOffset = 0
            while currentOffset < totalLength {
                let cfRange = CFRange(location: currentOffset, length: 0)
                let frame = CTFramesetterCreateFrame(framesetter, cfRange, path, nil)
                let visible = CTFrameGetVisibleStringRange(frame)
                if visible.length <= 0 {
                    break
                }
                let nsRange = NSRange(location: visible.location, length: visible.length)
                rawFrames.append((range: nsRange, frame: frame))
                currentOffset = visible.location + visible.length
            }

            // Guarantee at least 1 page even for an empty chapter without images
            if rawFrames.isEmpty && chapter.imageURLs.isEmpty {
                let emptyFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
                rawFrames.append((range: NSRange(location: 0, length: 0), frame: emptyFrame))
            }
        }

        let nsFullString = attributed.string as NSString
        let imageCount = chapter.imageURLs.count
        let totalPages = rawFrames.count + imageCount

        var pages: [PaginatedPage] = rawFrames.enumerated().map { idx, item in
            let snippet = extractSnippet(from: nsFullString, range: item.range)
            return PaginatedPage(
                chapterIndex: chapter.index,
                chapterTitle: chapter.title,
                pageIndex: idx,
                totalPagesInChapter: totalPages,
                range: item.range,
                ctFrame: item.frame,
                contentSize: targetSize,
                previewSnippet: snippet,
                isLoadError: chapter.isLoadError
            )
        }

        if imageCount > 0 {
            let emptyFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            for (imgIdx, urlString) in chapter.imageURLs.enumerated() {
                let pIdx = rawFrames.count + imgIdx
                let anchorLoc = isPureIllustrationChapter ? imgIdx : (totalLength + imgIdx)
                pages.append(PaginatedPage(
                    chapterIndex: chapter.index,
                    chapterTitle: chapter.title,
                    pageIndex: pIdx,
                    totalPagesInChapter: totalPages,
                    range: NSRange(location: anchorLoc, length: 1),
                    ctFrame: emptyFrame,
                    contentSize: targetSize,
                    previewSnippet: "插图 \(imgIdx + 1)/\(imageCount)",
                    isLoadError: false,
                    illustrationURL: urlString,
                    illustrationIndex: imgIdx,
                    illustrationCount: imageCount,
                    allIllustrationURLs: chapter.imageURLs
                ))
            }
        }

        return PaginatedChapter(
            chapterIndex: chapter.index,
            title: chapter.title,
            attributedString: attributed,
            pages: pages,
            contentSize: targetSize,
            isLoadError: chapter.isLoadError
        )
    }

    /// Computes exact rendered height of a single page's `CTFrame` (useful for vertical continuous scroll mode).
    public static func suggestedHeight(for attributedString: NSAttributedString, width: CGFloat) -> CGFloat {
        let framesetter = CTFramesetterCreateWithAttributedString(attributedString as CFAttributedString)
        let constraints = CGSize(width: max(80, width), height: .greatestFiniteMagnitude)
        let fitSize = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: attributedString.length),
            nil,
            constraints,
            nil
        )
        return ceil(fitSize.height)
    }

    // MARK: - Helpers

    private static func resolveCTFont(name: String, size: CGFloat, isBold: Bool) -> CTFont {
        let candidate = CTFontCreateWithName(name as CFString, size, nil)
        let resolvedName = CTFontCopyPostScriptName(candidate) as String
        // If requested font is available, use it; otherwise fallback to PingFang or system font
        if resolvedName.caseInsensitiveCompare(name) == .orderedSame || !resolvedName.isEmpty {
            return candidate
        }
        let fallbackName = isBold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
        return CTFontCreateWithName(fallbackName as CFString, size, nil)
    }

    private static func makeParagraphStyle(
        alignment: CTTextAlignment,
        lineHeightMultiple: CGFloat,
        paragraphSpacing: CGFloat,
        paragraphSpacingBefore: CGFloat,
        firstLineIndent: CGFloat
    ) -> CTParagraphStyle {
        var align = alignment
        var lineMultiple = lineHeightMultiple
        var paraSpace = paragraphSpacing
        var paraBefore = paragraphSpacingBefore
        var headIndent = firstLineIndent
        var lineBreak = CTLineBreakMode.byWordWrapping

        return withUnsafePointer(to: &align) { alignPtr in
            withUnsafePointer(to: &lineMultiple) { lineMultiplePtr in
                withUnsafePointer(to: &paraSpace) { paraSpacePtr in
                    withUnsafePointer(to: &paraBefore) { paraBeforePtr in
                        withUnsafePointer(to: &headIndent) { headIndentPtr in
                            withUnsafePointer(to: &lineBreak) { lineBreakPtr in
                                let settings: [CTParagraphStyleSetting] = [
                                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignPtr),
                                    CTParagraphStyleSetting(spec: .lineHeightMultiple, valueSize: MemoryLayout<CGFloat>.size, value: lineMultiplePtr),
                                    CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: MemoryLayout<CGFloat>.size, value: paraSpacePtr),
                                    CTParagraphStyleSetting(spec: .paragraphSpacingBefore, valueSize: MemoryLayout<CGFloat>.size, value: paraBeforePtr),
                                    CTParagraphStyleSetting(spec: .firstLineHeadIndent, valueSize: MemoryLayout<CGFloat>.size, value: headIndentPtr),
                                    CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: lineBreakPtr)
                                ]
                                return CTParagraphStyleCreate(settings, settings.count)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func cgColor(fromHex hex: String) -> CGColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGColor(colorSpace: space, components: [r, g, b, 1.0])!
    }

    private static func extractSnippet(from text: NSString, range: NSRange) -> String {
        guard range.length > 0, range.location < text.length else { return "" }
        let safeLen = min(range.length, text.length - range.location, 60)
        let raw = text.substring(with: NSRange(location: range.location, length: safeLen))
        let flattened = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if flattened.count > 36 {
            return String(flattened.prefix(36)) + "…"
        }
        return flattened
    }
}
