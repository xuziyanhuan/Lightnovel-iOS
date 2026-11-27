import Foundation
import CoreFoundation
import CryptoKit

/// High-performance local TXT book parser engineered for large (10MB–50MB+) novels:
/// - Memory-mapped raw file backing (`mappedIfSafe`) so opening never copies/decodes the whole file into RAM
/// - Fast multi-window encoding detection (UTF-8 / UTF-8 BOM / GB18030 / Big5 / UTF-16LE / UTF-16BE)
/// - C-speed SIMD `memchr` byte-level line scanner that only decodes candidate heading lines (<0.5% of lines)
/// - Persistent compact binary chapter index cache in `Caches/PureReaderTXTIndex` for near-instant repeat opens
/// - On-demand single-chapter decoding (100% thread-safe, immutable backing state)
public final class TXTBookParser: BookDataSource {
    public let bookTitle: String?
    public let bookAuthor: String? = "本地 TXT"
    public private(set) var chapters: [ChapterMeta] = []

    private enum DetectedEncoding: UInt32 {
        case utf8 = 1
        case gb18030 = 2
        case big5 = 3
        case utf16LE = 4
        case utf16BE = 5

        var stringEncoding: String.Encoding {
            switch self {
            case .utf8:
                return .utf8
            case .gb18030:
                let cf = CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
                return String.Encoding(rawValue: cf)
            case .big5:
                let cf = CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.big5.rawValue)
                )
                return String.Encoding(rawValue: cf)
            case .utf16LE:
                return .utf16LittleEndian
            case .utf16BE:
                return .utf16BigEndian
            }
        }

        var avgBytesPerChineseChar: Int {
            switch self {
            case .utf8: return 3
            case .gb18030, .big5, .utf16LE, .utf16BE: return 2
            }
        }
    }

    private struct ByteRange {
        let start: Int
        let length: Int
    }

    private static let cacheMagic: UInt32 = 0x49545250 // "PRTI"
    private static let cacheFormatVersion: UInt32 = 1
    private static let cacheWriteQueue = DispatchQueue(label: "com.purereader.txtIndexCache", qos: .utility)

    private static let trimCharacterSet = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{3000}\r"))
    private static let chapterKeywords = ["楔子", "序章", "序言", "前言", "引子", "尾声", "终章", "后记", "番外"]
    private static let chapterUnitScalars: Set<Unicode.Scalar> = Set("章节回卷集部篇幕".unicodeScalars)
    private static let chineseNumeralScalars: Set<Unicode.Scalar> = Set("零一二三四五六七八九十百千万亿两〇廿卅".unicodeScalars)

    private let rawData: Data
    private let encoding: DetectedEncoding
    private let contentStartOffset: Int
    private var chapterByteRanges: [ByteRange] = []

    // MARK: - Initializers

    public convenience init(fileURL: URL, fallbackTitle: String? = nil) throws {
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let title = fallbackTitle ?? fileURL.deletingPathExtension().lastPathComponent
        let mtimeMs = Self.fileModificationTimeMs(for: fileURL)

        if let cached = Self.loadIndexCache(for: fileURL, fileSize: data.count, mtimeMs: mtimeMs) {
            self.init(
                rawData: data,
                title: title,
                encoding: cached.encoding,
                contentStartOffset: cached.contentStartOffset,
                chapters: cached.chapters,
                byteRanges: cached.ranges
            )
            return
        }

        let (detected, startOffset) = try Self.detectEncoding(from: data)
        self.init(rawData: data, title: title, encoding: detected, contentStartOffset: startOffset)

        // Persist chapter index asynchronously so first-open latency pays zero disk-write cost
        let chaptersSnapshot = self.chapters
        let rangesSnapshot = self.chapterByteRanges
        let encSnapshot = self.encoding
        let startSnapshot = self.contentStartOffset
        let sizeSnapshot = data.count
        Self.cacheWriteQueue.async {
            Self.saveIndexCache(
                for: fileURL,
                fileSize: sizeSnapshot,
                mtimeMs: mtimeMs,
                encoding: encSnapshot,
                contentStartOffset: startSnapshot,
                chapters: chaptersSnapshot,
                ranges: rangesSnapshot
            )
        }
    }

    public convenience init(rawText: String, title: String? = nil) {
        let utf8Data = Data(rawText.utf8)
        self.init(rawData: utf8Data, title: title, encoding: .utf8, contentStartOffset: 0)
    }

    private init(
        rawData: Data,
        title: String?,
        encoding: DetectedEncoding,
        contentStartOffset: Int,
        chapters: [ChapterMeta],
        byteRanges: [ByteRange]
    ) {
        self.rawData = rawData
        self.bookTitle = title
        self.encoding = encoding
        self.contentStartOffset = contentStartOffset
        self.chapters = chapters
        self.chapterByteRanges = byteRanges
    }

    private init(rawData: Data, title: String?, encoding: DetectedEncoding, contentStartOffset: Int) {
        self.rawData = rawData
        self.bookTitle = title
        self.encoding = encoding
        self.contentStartOffset = contentStartOffset
        self.scanChapters()
    }

    // MARK: - On-Demand Chapter Loading (Thread-Safe)

    public func loadChapterContent(at index: Int) -> ChapterContent {
        guard index >= 0, index < chapters.count else {
            return ChapterContent(index: index, title: "", paragraphs: [])
        }
        let meta = chapters[index]
        let range = chapterByteRanges[index]
        guard range.length > 0, range.start >= 0, range.start + range.length <= rawData.count else {
            return ChapterContent(index: index, title: meta.title, paragraphs: [])
        }

        let slice = rawData.subdata(in: range.start..<(range.start + range.length))
        let rawChunk = Self.decodeSlice(slice, encoding: encoding)

        // Split on all newline grapheme clusters (\n, \r\n, \r) in a single zero-copy Substring pass
        var lines = rawChunk.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)

        // Drop the first line if it duplicates the chapter heading
        if let first = lines.first {
            let trimmedFirst = first.trimmingCharacters(in: Self.trimCharacterSet)
            if trimmedFirst == meta.title {
                lines.removeFirst()
            }
        }

        var paragraphs: [String] = []
        paragraphs.reserveCapacity(min(lines.count, 256))
        for line in lines {
            let trimmed = line.trimmingCharacters(in: Self.trimCharacterSet)
            if !trimmed.isEmpty {
                paragraphs.append(trimmed)
            }
        }

        return ChapterContent(index: index, title: meta.title, paragraphs: paragraphs)
    }

    // MARK: - Public Decoding Utility

    public static func decodeText(from data: Data) throws -> String {
        if data.isEmpty { return "" }
        let (detected, startOffset) = try detectEncoding(from: data)
        let payload = startOffset > 0 ? data.subdata(in: startOffset..<data.count) : data
        if let s = String(data: payload, encoding: detected.stringEncoding) {
            return s
        }
        // Fallback through supported encodings if full file has edge anomalies
        for fallback: DetectedEncoding in [.utf8, .gb18030, .big5, .utf16LE, .utf16BE] {
            if let s = String(data: payload, encoding: fallback.stringEncoding) {
                return s
            }
        }
        throw BookParserError.encodingDetectionFailed
    }

    // MARK: - Fast Multi-Window Encoding Detection

    private static func detectEncoding(from data: Data) throws -> (DetectedEncoding, Int) {
        let count = data.count
        if count == 0 { return (.utf8, 0) }

        // 1. Check explicit BOMs
        if count >= 3 {
            let b0 = data[data.startIndex]
            let b1 = data[data.startIndex + 1]
            let b2 = data[data.startIndex + 2]
            if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF {
                return (.utf8, 3)
            }
        }
        if count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.startIndex + 1]
            if b0 == 0xFF && b1 == 0xFE {
                return (.utf16LE, 2)
            }
            if b0 == 0xFE && b1 == 0xFF {
                return (.utf16BE, 2)
            }
        }

        return try data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return (.utf8, 0)
            }

            // 2. Check for BOM-less UTF-16 (distinctive null-byte alternation on even/odd indices)
            if count >= 4 && (count % 2 == 0) {
                let probe = min(count, 2048) & ~1
                var evenZeros = 0
                var oddZeros = 0
                var i = 0
                while i < probe {
                    if ptr[i] == 0 { evenZeros += 1 }
                    if ptr[i + 1] == 0 { oddZeros += 1 }
                    i += 2
                }
                let pairs = probe / 2
                if oddZeros > pairs / 5 && evenZeros < pairs / 20 {
                    return (.utf16LE, 0)
                }
                if evenZeros > pairs / 5 && oddZeros < pairs / 20 {
                    return (.utf16BE, 0)
                }
            }

            // 3. Fast UTF-8 validation across up to 3 windows (start, middle, tail)
            let windows = sampleWindows(ptr: ptr, count: count)
            var allUTF8 = true
            for (wStart, wEnd) in windows {
                if !isValidUTF8(ptr: ptr, start: wStart, end: wEnd, allowTrailingIncomplete: wEnd < count) {
                    allUTF8 = false
                    break
                }
            }
            if allUTF8 {
                return (.utf8, 0)
            }

            // 4. Try GB18030 (superset of GBK / GB2312 — standard for Chinese TXT novels)
            let firstSample = windows[0]
            if canDecodeSample(ptr: ptr, start: firstSample.0, end: firstSample.1, totalCount: count, encoding: .gb18030) {
                return (.gb18030, 0)
            }

            // 5. Fallback Big5 / UTF-16
            if canDecodeSample(ptr: ptr, start: firstSample.0, end: firstSample.1, totalCount: count, encoding: .big5) {
                return (.big5, 0)
            }
            if canDecodeSample(ptr: ptr, start: firstSample.0, end: firstSample.1, totalCount: count, encoding: .utf16LE) {
                return (.utf16LE, 0)
            }
            if canDecodeSample(ptr: ptr, start: firstSample.0, end: firstSample.1, totalCount: count, encoding: .utf16BE) {
                return (.utf16BE, 0)
            }

            throw BookParserError.encodingDetectionFailed
        }
    }

    private static func sampleWindows(ptr: UnsafePointer<UInt8>, count: Int) -> [(Int, Int)] {
        let fullThreshold = 192 * 1024
        if count <= fullThreshold {
            return [(0, count)]
        }
        let winSize = 64 * 1024
        var windows: [(Int, Int)] = []

        // Window 1: start of file (trim end to last newline if found near end)
        let firstEnd = alignWindowEndToNewline(ptr: ptr, start: 0, desiredEnd: min(count, winSize))
        windows.append((0, firstEnd))

        // Window 2 & 3: middle & 3/4 positions, aligned to newline boundaries
        for frac in [2, 3] {
            let approxStart = (count * frac) / 4
            if let nlPtr = memchr(ptr.advanced(by: approxStart), 0x0A, min(4096, count - approxStart)) {
                let s = (UnsafePointer(nlPtr.assumingMemoryBound(to: UInt8.self)) - ptr) + 1
                if s < count {
                    let desiredEnd = min(count, s + winSize)
                    let e = alignWindowEndToNewline(ptr: ptr, start: s, desiredEnd: desiredEnd)
                    if e > s {
                        windows.append((s, e))
                    }
                }
            }
        }
        return windows
    }

    private static func alignWindowEndToNewline(ptr: UnsafePointer<UInt8>, start: Int, desiredEnd: Int) -> Int {
        var idx = desiredEnd - 1
        let minIdx = max(start + 1024, desiredEnd - 2048)
        while idx >= minIdx {
            if ptr[idx] == 0x0A {
                return idx + 1
            }
            idx -= 1
        }
        return desiredEnd
    }

    /// Pure byte-level strict UTF-8 validator (zero allocation).
    private static func isValidUTF8(
        ptr: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        allowTrailingIncomplete: Bool
    ) -> Bool {
        var i = start
        while i < end {
            let b0 = ptr[i]
            if b0 < 0x80 {
                i += 1
            } else if b0 >= 0xC2 && b0 <= 0xDF {
                if i + 1 >= end { return allowTrailingIncomplete }
                if (ptr[i + 1] & 0xC0) != 0x80 { return false }
                i += 2
            } else if b0 >= 0xE0 && b0 <= 0xEF {
                if i + 2 >= end {
                    if !allowTrailingIncomplete { return false }
                    if i + 1 < end && (ptr[i + 1] & 0xC0) != 0x80 { return false }
                    return true
                }
                let b1 = ptr[i + 1]
                let b2 = ptr[i + 2]
                if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 { return false }
                if b0 == 0xE0 && b1 < 0xA0 { return false } // overlong
                if b0 == 0xED && b1 >= 0xA0 { return false } // UTF-16 surrogate
                i += 3
            } else if b0 >= 0xF0 && b0 <= 0xF4 {
                if i + 3 >= end {
                    if !allowTrailingIncomplete { return false }
                    for k in 1..<(end - i) where (ptr[i + k] & 0xC0) != 0x80 { return false }
                    return true
                }
                let b1 = ptr[i + 1]
                let b2 = ptr[i + 2]
                let b3 = ptr[i + 3]
                if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80 { return false }
                if b0 == 0xF0 && b1 < 0x90 { return false }
                if b0 == 0xF4 && b1 >= 0x90 { return false }
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    private static func canDecodeSample(
        ptr: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        totalCount: Int,
        encoding: DetectedEncoding
    ) -> Bool {
        let maxTrim = (end < totalCount) ? 3 : 0
        for trim in 0...maxTrim {
            let len = end - start - trim
            guard len > 0 else { break }
            let slice = Data(
                bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr.advanced(by: start)),
                count: len,
                deallocator: .none
            )
            if String(data: slice, encoding: encoding.stringEncoding) != nil {
                return true
            }
        }
        return false
    }

    private static func decodeSlice(_ slice: Data, encoding: DetectedEncoding) -> String {
        if let s = String(data: slice, encoding: encoding.stringEncoding) {
            return s
        }
        if encoding == .utf8 {
            return String(decoding: slice, as: UTF8.self)
        }
        if let gb = String(data: slice, encoding: DetectedEncoding.gb18030.stringEncoding) {
            return gb
        }
        return String(decoding: slice, as: UTF8.self)
    }

    // MARK: - Byte-Level Chapter Scanning

    private func scanChapters() {
        let totalCount = rawData.count
        guard totalCount > contentStartOffset else {
            chapters = [ChapterMeta(index: 0, title: bookTitle ?? "正文", sourceRef: "0:0", estimatedLength: 0)]
            chapterByteRanges = [ByteRange(start: contentStartOffset, length: 0)]
            return
        }

        let validMatches: [(title: String, byteOffset: Int)]
        switch encoding {
        case .utf8, .gb18030, .big5:
            validMatches = scanASCIICompatibleChapters()
        case .utf16LE, .utf16BE:
            validMatches = scanUTF16Chapters(littleEndian: encoding == .utf16LE)
        }

        if validMatches.isEmpty {
            splitIntoFixedChunks()
            return
        }

        var rawSegments: [(title: String, start: Int, length: Int)] = []
        rawSegments.reserveCapacity(validMatches.count + 1)

        // Preserve prologue text before the first detected chapter heading
        let introThreshold = 30 * (encoding == .utf16LE || encoding == .utf16BE ? 2 : 1)
        if validMatches[0].byteOffset > contentStartOffset + introThreshold {
            let introLen = validMatches[0].byteOffset - contentStartOffset
            if hasNonWhitespaceContent(start: contentStartOffset, length: introLen) {
                rawSegments.append((title: "简介 / 序", start: contentStartOffset, length: introLen))
            }
        }

        for i in 0..<validMatches.count {
            let start = validMatches[i].byteOffset
            let end = (i + 1 < validMatches.count) ? validMatches[i + 1].byteOffset : totalCount
            let length = max(0, end - start)
            rawSegments.append((title: validMatches[i].title, start: start, length: length))
        }

        // Guard against abnormally huge chapters (e.g. a 15MB book that only matched "序言" at the start)
        // Normal chapters (even very long ones up to ~60k Chinese chars) are never touched.
        let maxSingleChapterBytes = encoding == .utf8 ? 180_000 : 120_000
        let subChunkTargetBytes = encoding == .utf8 ? 13_500 : 9_000

        var resultMetas: [ChapterMeta] = []
        var resultRanges: [ByteRange] = []
        resultMetas.reserveCapacity(rawSegments.count)
        resultRanges.reserveCapacity(rawSegments.count)

        let bytesPerChar = encoding.avgBytesPerChineseChar

        for seg in rawSegments {
            if seg.length <= maxSingleChapterBytes {
                let idx = resultMetas.count
                let estChars = max(1, seg.length / bytesPerChar)
                resultMetas.append(ChapterMeta(
                    index: idx,
                    title: seg.title,
                    sourceRef: "\(seg.start):\(seg.length)",
                    estimatedLength: estChars
                ))
                resultRanges.append(ByteRange(start: seg.start, length: seg.length))
            } else {
                let subRanges = splitByteRangeIntoChunks(
                    start: seg.start,
                    end: seg.start + seg.length,
                    targetByteSize: subChunkTargetBytes
                )
                for (partIdx, sub) in subRanges.enumerated() {
                    let idx = resultMetas.count
                    let partTitle = subRanges.count > 1 ? "\(seg.title) (\(partIdx + 1))" : seg.title
                    let estChars = max(1, sub.length / bytesPerChar)
                    resultMetas.append(ChapterMeta(
                        index: idx,
                        title: partTitle,
                        sourceRef: "\(sub.start):\(sub.length)",
                        estimatedLength: estChars
                    ))
                    resultRanges.append(sub)
                }
            }
        }

        self.chapters = resultMetas
        self.chapterByteRanges = resultRanges
    }

    private func scanASCIICompatibleChapters() -> [(title: String, byteOffset: Int)] {
        let strEncoding = encoding.stringEncoding

        // Pre-encode full-width space and all valid heading first characters once
        let fwBytes = Array("\u{3000}".data(using: strEncoding) ?? Data())
        let fwLen = fwBytes.count
        let fw0: UInt8 = fwLen > 0 ? fwBytes[0] : 0
        let fw1: UInt8 = fwLen > 1 ? fwBytes[1] : 0
        let fw2: UInt8 = fwLen > 2 ? fwBytes[2] : 0

        let diBytes = Array("第".data(using: strEncoding) ?? Data())
        let diLen = diBytes.count
        let di0: UInt8 = diLen > 0 ? diBytes[0] : 0
        let di1: UInt8 = diLen > 1 ? diBytes[1] : 0
        let di2: UInt8 = diLen > 2 ? diBytes[2] : 0

        let otherPrefixes: [[UInt8]] = ["楔", "序", "前", "引", "尾", "终", "后", "番"].compactMap { ch in
            guard let d = ch.data(using: strEncoding), !d.isEmpty else { return nil }
            return Array(d)
        }

        var firstByteMask = [Bool](repeating: false, count: 256)
        if diLen > 0 { firstByteMask[Int(di0)] = true }
        for p in otherPrefixes { firstByteMask[Int(p[0])] = true }
        firstByteMask[0x43] = true // 'C'
        firstByteMask[0x63] = true // 'c'

        let maxCandidateBytes = (encoding == .utf8) ? 168 : 112

        var matches: [(title: String, byteOffset: Int)] = []
        matches.reserveCapacity(max(32, rawData.count / 8192))

        rawData.withUnsafeBytes { rawBuf in
            guard let baseAddr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let totalCount = rawBuf.count

            // Detect classic CR-only line endings
            let probeLen = min(totalCount - contentStartOffset, 8192)
            let sepByte: Int32
            if probeLen > 0,
               memchr(baseAddr.advanced(by: contentStartOffset), 0x0A, probeLen) == nil,
               memchr(baseAddr.advanced(by: contentStartOffset), 0x0D, probeLen) != nil {
                sepByte = 0x0D
            } else {
                sepByte = 0x0A
            }

            var cursor = contentStartOffset
            while cursor < totalCount {
                let remaining = totalCount - cursor
                let lineEnd: Int
                if let nlPtr = memchr(baseAddr.advanced(by: cursor), sepByte, remaining) {
                    lineEnd = UnsafePointer(nlPtr.assumingMemoryBound(to: UInt8.self)) - baseAddr
                } else {
                    lineEnd = totalCount
                }
                let nextCursor = (lineEnd < totalCount) ? (lineEnd + 1) : totalCount

                // Strip trailing \r, space, tab
                var trimEnd = lineEnd
                while trimEnd > cursor {
                    let b = baseAddr[trimEnd - 1]
                    if b == 0x0D || b == 0x20 || b == 0x09 {
                        trimEnd -= 1
                    } else {
                        break
                    }
                }

                // Strip leading space, tab, full-width space (\u{3000})
                var trimStart = cursor
                while trimStart < trimEnd {
                    let b = baseAddr[trimStart]
                    if b == 0x20 || b == 0x09 {
                        trimStart += 1
                    } else if fwLen == 3 && trimStart + 3 <= trimEnd &&
                                b == fw0 && baseAddr[trimStart + 1] == fw1 && baseAddr[trimStart + 2] == fw2 {
                        trimStart += 3
                    } else if fwLen == 2 && trimStart + 2 <= trimEnd &&
                                b == fw0 && baseAddr[trimStart + 1] == fw1 {
                        trimStart += 2
                    } else {
                        break
                    }
                }

                let trimmedLen = trimEnd - trimStart
                if trimmedLen > 0 && trimmedLen <= maxCandidateBytes {
                    let b0 = baseAddr[trimStart]
                    if firstByteMask[Int(b0)] {
                        var isCandidate = false

                        // Hot path: starts with "第"
                        if diLen == 3 && trimmedLen >= 6 &&
                           b0 == di0 && baseAddr[trimStart + 1] == di1 && baseAddr[trimStart + 2] == di2 {
                            isCandidate = true
                        } else if diLen == 2 && trimmedLen >= 4 &&
                                  b0 == di0 && baseAddr[trimStart + 1] == di1 {
                            isCandidate = true
                        } else if (b0 == 0x43 || b0 == 0x63) && trimmedLen >= 9 {
                            // Fast check for "Chapter"
                            let b1 = baseAddr[trimStart + 1]
                            let b2 = baseAddr[trimStart + 2]
                            if (b1 == 0x48 || b1 == 0x68) && (b2 == 0x41 || b2 == 0x61) {
                                isCandidate = true
                            }
                        } else {
                            // Check other 2-char keywords' first character prefix
                            for p in otherPrefixes {
                                let pLen = p.count
                                if trimmedLen >= pLen * 2 && b0 == p[0] {
                                    if pLen == 3 && baseAddr[trimStart + 1] == p[1] && baseAddr[trimStart + 2] == p[2] {
                                        isCandidate = true
                                        break
                                    } else if pLen == 2 && baseAddr[trimStart + 1] == p[1] {
                                        isCandidate = true
                                        break
                                    }
                                }
                            }
                        }

                        if isCandidate {
                            let lineData = Data(
                                bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddr.advanced(by: trimStart)),
                                count: trimmedLen,
                                deallocator: .none
                            )
                            if let lineStr = String(data: lineData, encoding: strEncoding),
                               let title = Self.matchChapterTitle(lineStr) {
                                matches.append((title: title, byteOffset: cursor))
                            }
                        }
                    }
                }

                cursor = nextCursor
            }
        }

        return matches
    }

    private func scanUTF16Chapters(littleEndian: Bool) -> [(title: String, byteOffset: Int)] {
        let strEncoding: String.Encoding = littleEndian ? .utf16LittleEndian : .utf16BigEndian
        let validFirstUnits: Set<UInt16> = [
            0x7B2C, // 第
            0x6954, // 楔
            0x5E8F, // 序
            0x524D, // 前
            0x5F15, // 引
            0x5C3E, // 尾
            0x7EC8, // 终
            0x540E, // 后
            0x756A, // 番
            0x0043, // C
            0x0063  // c
        ]

        var matches: [(title: String, byteOffset: Int)] = []
        rawData.withUnsafeBytes { rawBuf in
            guard let baseAddr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let totalBytes = rawBuf.count

            @inline(__always)
            func readUnit(_ byteOffset: Int) -> UInt16 {
                let lo = UInt16(baseAddr[byteOffset])
                let hi = UInt16(baseAddr[byteOffset + 1])
                return littleEndian ? (lo | (hi << 8)) : ((lo << 8) | hi)
            }

            var cursor = contentStartOffset
            while cursor + 1 < totalBytes {
                var lineEnd = cursor
                while lineEnd + 1 < totalBytes && readUnit(lineEnd) != 0x000A {
                    lineEnd += 2
                }
                let nextCursor = (lineEnd + 1 < totalBytes) ? (lineEnd + 2) : totalBytes

                var trimEnd = lineEnd
                while trimEnd - 2 >= cursor {
                    let u = readUnit(trimEnd - 2)
                    if u == 0x000D || u == 0x0020 || u == 0x0009 {
                        trimEnd -= 2
                    } else {
                        break
                    }
                }

                var trimStart = cursor
                while trimStart + 1 < trimEnd {
                    let u = readUnit(trimStart)
                    if u == 0x0020 || u == 0x0009 || u == 0x3000 {
                        trimStart += 2
                    } else {
                        break
                    }
                }

                let trimmedBytes = trimEnd - trimStart
                if trimmedBytes >= 4 && trimmedBytes <= 112 {
                    let firstUnit = readUnit(trimStart)
                    if validFirstUnits.contains(firstUnit) {
                        let lineData = Data(
                            bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddr.advanced(by: trimStart)),
                            count: trimmedBytes,
                            deallocator: .none
                        )
                        if let lineStr = String(data: lineData, encoding: strEncoding),
                           let title = Self.matchChapterTitle(lineStr) {
                            matches.append((title: title, byteOffset: cursor))
                        }
                    }
                }

                cursor = nextCursor
            }
        }
        return matches
    }

    /// Pure-Swift heading matcher equivalent to the Chinese/English novel chapter regex, with zero regex overhead.
    private static func matchChapterTitle(_ trimmedLine: String) -> String? {
        let title = trimmedLine.trimmingCharacters(in: trimCharacterSet)
        guard !title.isEmpty, title.count <= 48 else { return nil }

        let scalars = title.unicodeScalars
        guard let first = scalars.first else { return nil }

        // Branch 1: 第[0-9零一二三四五六七八九十百千万两〇]+[章节回卷集部篇幕][^\n]{0,40}
        if first == "第" {
            var idx = scalars.index(after: scalars.startIndex)
            if idx < scalars.endIndex && (scalars[idx] == " " || scalars[idx] == "\t") {
                idx = scalars.index(after: idx)
            }
            let numStart = idx
            while idx < scalars.endIndex {
                let sc = scalars[idx]
                let isASCIIDigit = sc.value >= 0x30 && sc.value <= 0x39
                let isFullWidthDigit = sc.value >= 0xFF10 && sc.value <= 0xFF19
                if isASCIIDigit || isFullWidthDigit || chineseNumeralScalars.contains(sc) {
                    idx = scalars.index(after: idx)
                } else {
                    break
                }
            }
            guard idx > numStart, idx < scalars.endIndex else { return nil }
            if scalars[idx] == " " || scalars[idx] == "\t" {
                idx = scalars.index(after: idx)
                guard idx < scalars.endIndex else { return nil }
            }
            guard chapterUnitScalars.contains(scalars[idx]) else { return nil }
            idx = scalars.index(after: idx)
            let tailCount = scalars.distance(from: idx, to: scalars.endIndex)
            return tailCount <= 40 ? title : nil
        }

        // Branch 2: Chapter\s+\d+[^\n]{0,40}
        if first == "C" || first == "c" {
            guard title.count >= 9 else { return nil }
            let prefixEnd = title.index(title.startIndex, offsetBy: 7)
            guard title[..<prefixEnd].lowercased() == "chapter" else { return nil }
            var idx = prefixEnd
            let wsStart = idx
            while idx < title.endIndex && (title[idx] == " " || title[idx] == "\t" || title[idx] == "\u{3000}") {
                idx = title.index(after: idx)
            }
            guard idx > wsStart else { return nil }
            let digStart = idx
            while idx < title.endIndex, let ascii = title[idx].asciiValue, ascii >= 0x30 && ascii <= 0x39 {
                idx = title.index(after: idx)
            }
            guard idx > digStart else { return nil }
            let tailCount = title.distance(from: idx, to: title.endIndex)
            return tailCount <= 40 ? title : nil
        }

        // Branch 3: (楔子|序章|序言|前言|引子|尾声|终章|后记|番外)[^\n]{0,30}
        for kw in chapterKeywords where title.hasPrefix(kw) {
            let tailCount = title.count - kw.count
            return tailCount <= 30 ? title : nil
        }

        return nil
    }

    private func hasNonWhitespaceContent(start: Int, length: Int) -> Bool {
        let end = min(rawData.count, start + length)
        guard end > start else { return false }
        if encoding == .utf16LE || encoding == .utf16BE {
            let slice = rawData.subdata(in: start..<min(end, start + 4096))
            return !Self.decodeSlice(slice, encoding: encoding).trimmingCharacters(in: Self.trimCharacterSet).isEmpty
        }
        let fwBytes = Array("\u{3000}".data(using: encoding.stringEncoding) ?? Data())
        let fwLen = fwBytes.count
        return rawData.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            var i = start
            while i < end {
                let b = ptr[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    i += 1
                } else if fwLen == 3 && i + 3 <= end &&
                            b == fwBytes[0] && ptr[i + 1] == fwBytes[1] && ptr[i + 2] == fwBytes[2] {
                    i += 3
                } else if fwLen == 2 && i + 2 <= end &&
                            b == fwBytes[0] && ptr[i + 1] == fwBytes[1] {
                    i += 2
                } else {
                    return true
                }
            }
            return false
        }
    }

    // MARK: - Fixed Chunk Splitting (Chapterless / Oversized Segments)

    private func splitIntoFixedChunks() {
        let targetByteSize = encoding == .utf8 ? 13_500 : 9_000
        let ranges = splitByteRangeIntoChunks(
            start: contentStartOffset,
            end: rawData.count,
            targetByteSize: targetByteSize
        )
        let bytesPerChar = encoding.avgBytesPerChineseChar
        var metas: [ChapterMeta] = []
        metas.reserveCapacity(ranges.count)
        for (idx, r) in ranges.enumerated() {
            metas.append(ChapterMeta(
                index: idx,
                title: "第 \(idx + 1) 节",
                sourceRef: "\(r.start):\(r.length)",
                estimatedLength: max(1, r.length / bytesPerChar)
            ))
        }
        self.chapters = metas
        self.chapterByteRanges = ranges
    }

    private func splitByteRangeIntoChunks(start rangeStart: Int, end rangeEnd: Int, targetByteSize: Int) -> [ByteRange] {
        var result: [ByteRange] = []
        guard rangeEnd > rangeStart else { return result }

        rawData.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let isUTF16 = (encoding == .utf16LE || encoding == .utf16BE)
            var cursor = rangeStart

            while cursor < rangeEnd {
                var end = min(rangeEnd, cursor + targetByteSize)
                if isUTF16 && ((end - cursor) % 2 != 0) && end < rangeEnd {
                    end += 1
                }

                if end < rangeEnd {
                    if !isUTF16 {
                        let searchLen = min(2048, rangeEnd - end)
                        if let nlPtr = memchr(ptr.advanced(by: end), 0x0A, searchLen) {
                            end = (UnsafePointer(nlPtr.assumingMemoryBound(to: UInt8.self)) - ptr) + 1
                        } else if encoding == .utf8 {
                            // Never split inside a multi-byte UTF-8 sequence
                            while end > cursor && (ptr[end] & 0xC0) == 0x80 {
                                end -= 1
                            }
                            if end == cursor {
                                end = min(rangeEnd, cursor + targetByteSize)
                            }
                        }
                    } else {
                        // Search forward for UTF-16 newline
                        let maxSearch = min(rangeEnd - 1, end + 2048)
                        var scan = end
                        let loTarget: UInt8 = (encoding == .utf16LE) ? 0x0A : 0x00
                        let hiTarget: UInt8 = (encoding == .utf16LE) ? 0x00 : 0x0A
                        while scan + 1 < maxSearch {
                            if ptr[scan] == loTarget && ptr[scan + 1] == hiTarget {
                                end = scan + 2
                                break
                            }
                            scan += 2
                        }
                    }
                }

                let len = max(1, end - cursor)
                result.append(ByteRange(start: cursor, length: len))
                cursor += len
            }
        }
        return result
    }

    // MARK: - Persistent Binary Chapter Index Cache

    private static var cacheDirectoryURL: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches.appendingPathComponent("PureReaderTXTIndex", isDirectory: true)
    }

    private static func indexCacheURL(for fileURL: URL) -> URL? {
        guard let dir = cacheDirectoryURL else { return nil }
        let pathData = Data(fileURL.standardizedFileURL.path.utf8)
        let hash = SHA256.hash(data: pathData).prefix(8).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hash).prti")
    }

    public static func removeIndexCache(for fileURL: URL) {
        if let cacheURL = indexCacheURL(for: fileURL) {
            try? FileManager.default.removeItem(at: cacheURL)
        }
    }

    private static func fileModificationTimeMs(for fileURL: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let date = attrs[.modificationDate] as? Date else {
            return 0
        }
        return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }

    private struct CachedIndex {
        let encoding: DetectedEncoding
        let contentStartOffset: Int
        let chapters: [ChapterMeta]
        let ranges: [ByteRange]
    }

    private static func loadIndexCache(for fileURL: URL, fileSize: Int, mtimeMs: Int64) -> CachedIndex? {
        guard let cacheURL = indexCacheURL(for: fileURL),
              let data = try? Data(contentsOf: cacheURL),
              data.count >= 40 else {
            return nil
        }

        return data.withUnsafeBytes { rawBuf -> CachedIndex? in
            guard let base = rawBuf.baseAddress else { return nil }
            let total = rawBuf.count
            var offset = 0

            func readUInt32() -> UInt32? {
                guard offset + 4 <= total else { return nil }
                var v: UInt32 = 0
                memcpy(&v, base.advanced(by: offset), 4)
                offset += 4
                return UInt32(littleEndian: v)
            }
            func readUInt64() -> UInt64? {
                guard offset + 8 <= total else { return nil }
                var v: UInt64 = 0
                memcpy(&v, base.advanced(by: offset), 8)
                offset += 8
                return UInt64(littleEndian: v)
            }
            func readInt64() -> Int64? {
                guard offset + 8 <= total else { return nil }
                var v: Int64 = 0
                memcpy(&v, base.advanced(by: offset), 8)
                offset += 8
                return Int64(littleEndian: v)
            }
            func readUInt16() -> UInt16? {
                guard offset + 2 <= total else { return nil }
                var v: UInt16 = 0
                memcpy(&v, base.advanced(by: offset), 2)
                offset += 2
                return UInt16(littleEndian: v)
            }

            guard readUInt32() == cacheMagic,
                  readUInt32() == cacheFormatVersion,
                  let cachedSize = readUInt64(), Int(cachedSize) == fileSize,
                  let cachedMtime = readInt64(), cachedMtime == mtimeMs,
                  let encRaw = readUInt32(), let enc = DetectedEncoding(rawValue: encRaw),
                  let startOff = readUInt64(), Int(startOff) <= fileSize,
                  let count = readUInt32(), count > 0,
                  readUInt32() == 0 else {
                return nil
            }

            var chapters: [ChapterMeta] = []
            var ranges: [ByteRange] = []
            chapters.reserveCapacity(Int(count))
            ranges.reserveCapacity(Int(count))

            for idx in 0..<Int(count) {
                guard let bStart = readUInt64(),
                      let bLen = readUInt32(),
                      let estLen = readUInt32(),
                      let titleLen = readUInt16(),
                      offset + Int(titleLen) <= total else {
                    return nil
                }
                let startInt = Int(bStart)
                let lenInt = Int(bLen)
                guard startInt >= 0, startInt + lenInt <= fileSize else { return nil }

                let titleData = Data(
                    bytesNoCopy: UnsafeMutableRawPointer(mutating: base.advanced(by: offset)),
                    count: Int(titleLen),
                    deallocator: .none
                )
                offset += Int(titleLen)
                let title = String(data: titleData, encoding: .utf8) ?? "第 \(idx + 1) 章"

                chapters.append(ChapterMeta(
                    index: idx,
                    title: title,
                    sourceRef: "\(startInt):\(lenInt)",
                    estimatedLength: Int(estLen)
                ))
                ranges.append(ByteRange(start: startInt, length: lenInt))
            }

            return CachedIndex(
                encoding: enc,
                contentStartOffset: Int(startOff),
                chapters: chapters,
                ranges: ranges
            )
        }
    }

    private static func saveIndexCache(
        for fileURL: URL,
        fileSize: Int,
        mtimeMs: Int64,
        encoding: DetectedEncoding,
        contentStartOffset: Int,
        chapters: [ChapterMeta],
        ranges: [ByteRange]
    ) {
        guard let dir = cacheDirectoryURL, let cacheURL = indexCacheURL(for: fileURL) else { return }
        guard chapters.count == ranges.count, !chapters.isEmpty else { return }

        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var out = Data()
        out.reserveCapacity(40 + chapters.count * 44)

        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }

        appendLE(cacheMagic)
        appendLE(cacheFormatVersion)
        appendLE(UInt64(fileSize))
        appendLE(mtimeMs)
        appendLE(encoding.rawValue)
        appendLE(UInt64(contentStartOffset))
        appendLE(UInt32(chapters.count))
        appendLE(UInt32(0))

        for i in 0..<chapters.count {
            let meta = chapters[i]
            let r = ranges[i]
            let titleUTF8 = Data(meta.title.utf8)
            let clampedTitle = titleUTF8.prefix(Int(UInt16.max))

            appendLE(UInt64(r.start))
            appendLE(UInt32(min(r.length, Int(UInt32.max))))
            appendLE(UInt32(min(meta.estimatedLength, Int(UInt32.max))))
            appendLE(UInt16(clampedTitle.count))
            out.append(clampedTitle)
        }

        try? out.write(to: cacheURL, options: .atomic)
    }
}
