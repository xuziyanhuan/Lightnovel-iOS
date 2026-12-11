import XCTest
import Foundation
import Compression
@testable import PureReaderCore

final class CoreEngineTests: XCTestCase {

    func testTXTChapterSplittingAndEncoding() throws {
        let raw = """
        序言
        这是一段简介文字，用于测试在第一章之前的内容是否会被保留。

        第一章 风起青萍
        清晨的微风拂过湖面，泛起层层涟漪。
        少年推开窗棂，望向远方云雾缭绕的山巅。

        第二章 问剑江南
        暮色四合，灯火渐起。
        渡口边停着一叶孤舟，船夫正低头整理蓑衣。
        """
        let parser = TXTBookParser(rawText: raw, title: "测试小说")
        XCTAssertEqual(parser.chapters.count, 3)
        XCTAssertEqual(parser.chapters[0].title, "序言")
        XCTAssertEqual(parser.chapters[1].title, "第一章 风起青萍")
        XCTAssertEqual(parser.chapters[2].title, "第二章 问剑江南")

        let ch1 = parser.loadChapterContent(at: 1)
        XCTAssertEqual(ch1.paragraphs.count, 2)
        XCTAssertTrue(ch1.paragraphs[0].contains("清晨的微风"))

        // Verify GB18030 decoding
        let gbCF = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gbEncoding = String.Encoding(rawValue: gbCF)
        let gbData = try XCTUnwrap("第一章 中文编码测试\n内容段落一。".data(using: gbEncoding))
        let decoded = try TXTBookParser.decodeText(from: gbData)
        XCTAssertTrue(decoded.contains("中文编码测试"))
    }

    func testLargeTXTColdAndCachedPerformanceAndEncodings() throws {
        // Build a realistic ~12MB UTF-8 novel with 2,000 chapters
        let para = "　　深秋的雨下得极细，顺着青石板街的檐角滴落下来，在灯笼昏黄的光晕里织成一层薄雾。临安城西的槐安巷素来冷清，一到亥时，整条巷子便只剩下巷尾那间旧书铺还亮着一盏豆大的油灯。\r\n"
        let bodyBlock = String(repeating: para, count: 24) // ~6KB per chapter
        let chapterCount = 2000

        var utf8Buf = Data()
        utf8Buf.reserveCapacity(13 * 1024 * 1024)
        utf8Buf.append(Data("　　这是一段简短的书籍简介文字，用于验证序言保留功能。\r\n\r\n".utf8))
        for i in 1...chapterCount {
            utf8Buf.append(Data("　　第\(i)章 风云再起\(i)\r\n".utf8))
            utf8Buf.append(Data(bodyBlock.utf8))
        }
        XCTAssertGreaterThan(utf8Buf.count, 10 * 1024 * 1024)

        let tmpUTF8 = FileManager.default.temporaryDirectory.appendingPathComponent("large_utf8_\(UUID().uuidString).txt")
        try utf8Buf.write(to: tmpUTF8)
        defer {
            TXTBookParser.removeIndexCache(for: tmpUTF8)
            try? FileManager.default.removeItem(at: tmpUTF8)
        }

        // Cold open (byte-level scan)
        let t0 = CFAbsoluteTimeGetCurrent()
        let parserCold = try TXTBookParser(fileURL: tmpUTF8, fallbackTitle: "千万字长篇")
        let coldMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        XCTAssertEqual(parserCold.chapters.count, chapterCount + 1) // prologue + 2000 chapters
        XCTAssertEqual(parserCold.chapters[0].title, "简介 / 序")
        XCTAssertEqual(parserCold.chapters[1].title, "第1章 风云再起1")
        XCTAssertEqual(parserCold.chapters[chapterCount].title, "第\(chapterCount)章 风云再起\(chapterCount)")

        let lastContent = parserCold.loadChapterContent(at: chapterCount)
        XCTAssertEqual(lastContent.paragraphs.count, 24)
        XCTAssertTrue(lastContent.paragraphs[0].hasPrefix("深秋的雨下得极细"))

        // Wait briefly for async binary index cache write, then test warm open
        Thread.sleep(forTimeInterval: 0.15)
        let t1 = CFAbsoluteTimeGetCurrent()
        let parserWarm = try TXTBookParser(fileURL: tmpUTF8, fallbackTitle: "千万字长篇")
        let warmMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0
        XCTAssertEqual(parserWarm.chapters.count, parserCold.chapters.count)
        XCTAssertEqual(parserWarm.chapters[1000].title, "第1000章 风云再起1000")
        XCTAssertEqual(parserWarm.loadChapterContent(at: 1000).paragraphs.count, 24)

        print(String(format: "[Perf] 12MB UTF-8 TXT (2000 ch): cold=%.1fms, warm(cached)=%.1fms", coldMs, warmMs))
        XCTAssertLessThan(coldMs, 1500.0, "Cold 12MB TXT parse should stay well under 1.5s even in debug mode")
        XCTAssertLessThan(warmMs, 300.0, "Cached warm 12MB TXT open should be near-instant")

        // Also test a 10MB+ GB18030 novel
        let gbCF = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gbEncoding = String.Encoding(rawValue: gbCF)
        let gbBody = try XCTUnwrap(String(repeating: para, count: 32).data(using: gbEncoding))
        var gbBuf = Data()
        gbBuf.reserveCapacity(12 * 1024 * 1024)
        for i in 1...2000 {
            gbBuf.append(try XCTUnwrap("第\(i)章 剑气纵横\r\n".data(using: gbEncoding)))
            gbBuf.append(gbBody)
        }
        XCTAssertGreaterThan(gbBuf.count, 10 * 1024 * 1024)

        let tmpGB = FileManager.default.temporaryDirectory.appendingPathComponent("large_gb_\(UUID().uuidString).txt")
        try gbBuf.write(to: tmpGB)
        defer {
            TXTBookParser.removeIndexCache(for: tmpGB)
            try? FileManager.default.removeItem(at: tmpGB)
        }

        let tGB = CFAbsoluteTimeGetCurrent()
        let gbParser = try TXTBookParser(fileURL: tmpGB)
        let gbMs = (CFAbsoluteTimeGetCurrent() - tGB) * 1000.0
        XCTAssertEqual(gbParser.chapters.count, 2000)
        XCTAssertEqual(gbParser.chapters[1999].title, "第2000章 剑气纵横")
        XCTAssertEqual(gbParser.loadChapterContent(at: 1999).paragraphs.count, 32)
        print(String(format: "[Perf] 10MB+ GB18030 TXT (2000 ch): cold=%.1fms", gbMs))

        // Verify UTF-16LE with BOM + chapterless fixed chunking + oversized single chapter safety split
        let utf16Text = "第一章 起点\n内容甲。\n第二章 终点\n内容乙。"
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append(try XCTUnwrap(utf16Text.data(using: .utf16LittleEndian)))
        let tmpU16 = FileManager.default.temporaryDirectory.appendingPathComponent("u16_\(UUID().uuidString).txt")
        try utf16Data.write(to: tmpU16)
        defer {
            TXTBookParser.removeIndexCache(for: tmpU16)
            try? FileManager.default.removeItem(at: tmpU16)
        }
        let u16Parser = try TXTBookParser(fileURL: tmpU16)
        XCTAssertEqual(u16Parser.chapters.count, 2)
        XCTAssertEqual(u16Parser.loadChapterContent(at: 1).paragraphs.first, "内容乙。")

        // Oversized single chapter (>180KB UTF-8) should auto sub-split so pagination never freezes
        let hugeChapter = "前言\n" + String(repeating: para, count: 1000)
        let hugeParser = TXTBookParser(rawText: hugeChapter, title: "超大单章")
        XCTAssertGreaterThan(hugeParser.chapters.count, 10)
        XCTAssertTrue(hugeParser.chapters[0].title.hasPrefix("前言 (1)"))
    }

    private func makeFixtureBookDataSource() -> TXTBookParser {
        let para = "深秋的雨下得极细，顺着青石板街的檐角滴落下来，在灯笼昏黄的光晕里织成一层薄雾。临安城西的槐安巷素来冷清，一到亥时，整条巷子便只剩下巷尾那间旧书铺还亮着一盏豆大的油灯。"
        let ch1Body = Array(repeating: para, count: 14).joined(separator: "\n")
        let ch2Body = Array(repeating: "翌日清晨，雨过天青，江水清澈见底，白鹭贴着水面掠过。", count: 10).joined(separator: "\n")
        return TXTBookParser(rawText: "第一章 雨夜旧书铺\n\(ch1Body)\n\n第二章 孤舟渡寒江\n\(ch2Body)", title: "测试书")
    }

    func testCoreTextPaginationAndOffsetPreservation() {
        let sample = makeFixtureBookDataSource()
        let ch0 = sample.loadChapterContent(at: 0)
        let pageSize = CGSize(width: 340, height: 560)

        var settings = ReaderSettings.default
        settings.fontSize = 18
        let paginatedSmall = CoreTextLayouter.paginate(chapter: ch0, settings: settings, contentSize: pageSize)
        XCTAssertGreaterThan(paginatedSmall.pageCount, 1)

        // Verify ranges cover entire attributed string contiguously with no gaps or overlaps
        var expectedLoc = 0
        for page in paginatedSmall.pages {
            XCTAssertEqual(page.range.location, expectedLoc)
            XCTAssertGreaterThan(page.range.length, 0)
            expectedLoc += page.range.length
        }
        XCTAssertEqual(expectedLoc, paginatedSmall.attributedString.length)

        // Increase font size -> should produce more pages, and offset anchor should resolve cleanly
        let anchorOffset = paginatedSmall.pages[1].range.location
        settings.fontSize = 26
        let paginatedLarge = CoreTextLayouter.paginate(chapter: ch0, settings: settings, contentSize: pageSize)
        XCTAssertGreaterThan(paginatedLarge.pageCount, paginatedSmall.pageCount)

        let resolvedPageIndex = paginatedLarge.pageIndex(forCharacterOffset: anchorOffset)
        let resolvedPage = paginatedLarge.pages[resolvedPageIndex]
        XCTAssertTrue(anchorOffset >= resolvedPage.range.location && anchorOffset < resolvedPage.range.location + resolvedPage.range.length)
    }

    func testChapterCacheCrossChapterNavigation() {
        let sample = makeFixtureBookDataSource()
        let cache = ChapterCacheManager(
            dataSource: sample,
            settings: .default,
            contentSize: CGSize(width: 340, height: 580)
        )
        let firstPage = try! XCTUnwrap(cache.page(chapterIndex: 0, characterOffset: 0))
        XCTAssertNil(cache.previousPage(before: firstPage))

        // Walk forward across chapter 0 into chapter 1
        var cursor = firstPage
        var steps = 0
        while cursor.chapterIndex == 0 && steps < 50 {
            cursor = try! XCTUnwrap(cache.nextPage(after: cursor))
            steps += 1
        }
        XCTAssertEqual(cursor.chapterIndex, 1)
        XCTAssertEqual(cursor.pageIndex, 0)

        // Stepping back from chapter 1 page 0 lands on chapter 0's last page
        let back = try! XCTUnwrap(cache.previousPage(before: cursor))
        XCTAssertEqual(back.chapterIndex, 0)
        XCTAssertTrue(back.isLastPageOfChapter)
    }

    func testEPUBParserWithMinimalArchive() throws {
        // Build a valid minimal EPUB ZIP in /tmp (testing both stored and deflate entries!)
        let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        let opfXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>测试EPUB书</dc:title>
            <dc:creator>测试作者</dc:creator>
          </metadata>
          <manifest>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine toc="ncx">
            <itemref idref="ch1"/>
            <itemref idref="ch2"/>
          </spine>
        </package>
        """
        let ncxXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
          <navMap>
            <navPoint id="p1" playOrder="1"><navLabel><text>第一回 初始</text></navLabel><content src="ch1.xhtml"/></navPoint>
            <navPoint id="p2" playOrder="2"><navLabel><text>第二回 归途</text></navLabel><content src="ch2.xhtml"/></navPoint>
          </navMap>
        </ncx>
        """
        let ch1HTML = """
        <html><body><h1>第一回 初始</h1><p>春风得意马蹄疾。</p><p>一日看尽长安花&amp;烟雨。</p></body></html>
        """
        let ch2HTML = """
        <html><body><h1>第二回 归途</h1><p>山重水复疑无路，柳暗花明又一村。</p></body></html>
        """

        let epubData = buildTestZip(entries: [
            ("META-INF/container.xml", Data(containerXML.utf8), false),
            ("OEBPS/content.opf", Data(opfXML.utf8), true),
            ("OEBPS/toc.ncx", Data(ncxXML.utf8), true),
            ("OEBPS/ch1.xhtml", Data(ch1HTML.utf8), true),
            ("OEBPS/ch2.xhtml", Data(ch2HTML.utf8), false)
        ])

        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_reader_\(UUID().uuidString).epub")
        try epubData.write(to: tmpURL)
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let parser = try EPUBBookParser(fileURL: tmpURL)
        XCTAssertEqual(parser.bookTitle, "测试EPUB书")
        XCTAssertEqual(parser.bookAuthor, "测试作者")
        XCTAssertEqual(parser.chapters.count, 2)
        XCTAssertEqual(parser.chapters[0].title, "第一回 初始")

        let c1 = parser.loadChapterContent(at: 0)
        XCTAssertEqual(c1.paragraphs.count, 2)
        XCTAssertEqual(c1.paragraphs[1], "一日看尽长安花&烟雨。")

        let c2 = parser.loadChapterContent(at: 1)
        XCTAssertEqual(c2.paragraphs.first, "山重水复疑无路，柳暗花明又一村。")
    }

    func testThemePalettesAndNightToggle() {
        XCTAssertEqual(ReaderTheme.allThemes.count, 10)
        XCTAssertEqual(
            ReaderTheme.allThemes.map(\.displayName),
            ["雅白", "夜间", "雅黑", "青瓷", "木纹", "牛皮纸", "梅子", "亚麻", "纯白", "墨绿"]
        )
        // Default theme must be 雅白 (#F6F6F6 / #262626)
        var settings = ReaderSettings.default
        XCTAssertEqual(settings.themeID, .white)
        XCTAssertEqual(settings.theme.backgroundHex, "#F6F6F6")
        XCTAssertEqual(settings.theme.textHex, "#262626")
        XCTAssertFalse(settings.followSystemDarkMode)

        // Verify exact Qidian 7-gear line spacing & 5-gear margin presets
        XCTAssertEqual(LineSpacingPreset.allCases.map(\.lineHeightMultiple), [1.10, 1.25, 1.40, 1.55, 1.70, 1.85, 2.00])
        XCTAssertEqual(LineSpacingPreset.standard.displayName, "合适")
        XCTAssertEqual(PageMarginPreset.allCases.map(\.phoneHorizontalInset), [16, 20, 24, 28, 36])
        XCTAssertEqual(PageMarginPreset.allCases.map(\.padHorizontalInset), [24, 30, 36, 42, 54])
        XCTAssertEqual(PageMarginPreset.standard.displayName, "合适")

        // Follow system dark mode switches cleanly between last dark theme (default 夜间 #1A1A1A) and last light theme
        settings.selectTheme(.jade)
        settings.followSystemDarkMode = true
        XCTAssertTrue(settings.applySystemDarkMode(isSystemDark: true))
        XCTAssertEqual(settings.themeID, .night)
        XCTAssertEqual(settings.theme.backgroundHex, "#1A1A1A")
        XCTAssertEqual(settings.theme.panelBackgroundHex, "#262626")
        XCTAssertEqual(settings.theme.textHex, "#B2B2B2")
        XCTAssertEqual(settings.theme.secondaryTextHex, "#7F7F7F")
        XCTAssertTrue(settings.applySystemDarkMode(isSystemDark: false))
        XCTAssertEqual(settings.themeID, .jade)

        // Manual night toggle remembers chosen dark theme (e.g., 雅黑) and last light theme
        settings.selectTheme(.dark)
        XCTAssertEqual(settings.theme.backgroundHex, "#000000")
        settings.toggleNightMode()
        XCTAssertFalse(settings.followSystemDarkMode)
        XCTAssertEqual(settings.themeID, .jade)
        settings.toggleNightMode()
        XCTAssertEqual(settings.themeID, .dark)
        XCTAssertTrue(settings.theme.isDark)
    }

    func testWebDAVPropfindXMLParsingAndSyncKey() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/PureReader/books/</D:href>
            <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/PureReader/books/a1b2c3d4e5f60718_%E9%9D%92%E5%86%A5%E9%97%AE%E9%81%93.txt</D:href>
            <D:propstat><D:prop>
              <D:resourcetype/>
              <D:getcontentlength>123456</D:getcontentlength>
              <D:getlastmodified>Tue, 24 Nov 2026 06:30:00 GMT</D:getlastmodified>
            </D:prop></D:propstat>
          </D:response>
        </D:multistatus>
        """
        let items = WebDAVPropfindXMLParser.parse(data: Data(xml.utf8))
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isDirectory)
        XCTAssertFalse(items[1].isDirectory)
        XCTAssertEqual(items[1].name, "a1b2c3d4e5f60718_青冥问道.txt")
        XCTAssertEqual(items[1].contentLength, 123456)

        // Verify deterministic SHA-256 syncKey
        let k1 = ReadingStore.computeSyncKey(for: Data("第一章 测试内容".utf8))
        let k2 = ReadingStore.computeSyncKey(for: Data("第一章 测试内容".utf8))
        XCTAssertEqual(k1.count, 16)
        XCTAssertEqual(k1, k2)
    }

    func testWebDAVBidirectionalSyncAcrossTwoDevices() async throws {
        MockWebDAVURLProtocol.reset()
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [MockWebDAVURLProtocol.self]
        let mockSession = URLSession(configuration: sessionCfg)

        // Device A store
        let suiteA = "PureReaderTestA.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let dirA = FileManager.default.temporaryDirectory.appendingPathComponent("devA_\(UUID().uuidString)")
        let storeA = ReadingStore(defaults: defaultsA, baseDirectory: dirA)
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            try? FileManager.default.removeItem(at: dirA)
        }

        // Import a TXT book on Device A + set progress, bookmark, and custom settings
        let sampleTXTURL = dirA.appendingPathComponent("剑来测试.txt")
        try "第一章 惊蛰\n春雷乍响，少年推开篱笆门。\n\n第二章 远行\n长路漫漫。".write(to: sampleTXTURL, atomically: true, encoding: .utf8)
        let bookA = try storeA.importBook(from: sampleTXTURL)
        storeA.saveProgress(ReadingProgress(bookId: bookA.id, chapterIndex: 1, characterOffset: 12, overallProgress: 0.65, updatedAt: Date()), syncKey: bookA.syncKey)
        storeA.addBookmark(Bookmark(bookId: bookA.id, chapterIndex: 1, chapterTitle: "第二章 远行", characterOffset: 12, snippet: "长路漫漫。"), syncKey: bookA.syncKey)
        var settingsA = ReaderSettings.default
        settingsA.fontSize = 23
        settingsA.lineSpacing = .relaxed
        storeA.saveSettings(settingsA, updatedAt: Date())

        var davCfg = WebDAVConfig.default
        davCfg.serverURL = "https://mock-dav.local/dav"
        davCfg.remoteDirectory = "PureReader"
        davCfg.username = "reader"
        davCfg.isEnabled = true
        storeA.saveWebDAVConfig(davCfg)

        let syncA = WebDAVSyncManager(store: storeA)
        syncA.clientFactory = { cfg, _ in
            try WebDAVClient(serverURL: cfg.normalizedServerURLString, username: cfg.username, password: "secret", session: mockSession)
        }

        let summaryA = try await syncA.performFullSync()
        XCTAssertEqual(summaryA.uploadedBooks, 1)

        // Verify Apple Books-style low-chatter sync:
        // 1) No-op pushes when nothing changed must send 0 HTTP requests
        let countBeforeNoOp = MockWebDAVURLProtocol.totalRequestCount()
        syncA.schedulePushBookState(for: bookA, immediate: true)
        syncA.schedulePushSettings(immediate: true)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(MockWebDAVURLProtocol.totalRequestCount(), countBeforeNoOp, "Unchanged state/settings must send 0 WebDAV requests")

        // 2) Dirty progress push must send 0 redundant MKCOL requests (layout already cached!)
        let mkcolBeforeDirty = MockWebDAVURLProtocol.methodCount("MKCOL")
        storeA.saveProgress(ReadingProgress(bookId: bookA.id, chapterIndex: 1, characterOffset: 12, overallProgress: 0.65, updatedAt: Date().addingTimeInterval(5)), syncKey: bookA.syncKey)
        // Same position (chapter 1, offset 12) still considered clean -> 0 requests!
        syncA.schedulePushBookState(for: bookA, immediate: true)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(MockWebDAVURLProtocol.totalRequestCount(), countBeforeNoOp, "Same reading position must not re-upload")

        // Real position change (offset 12 -> 42) uploads cleanly with 0 MKCOLs
        storeA.saveProgress(ReadingProgress(bookId: bookA.id, chapterIndex: 1, characterOffset: 42, overallProgress: 0.72, updatedAt: Date().addingTimeInterval(10)), syncKey: bookA.syncKey)
        syncA.schedulePushBookState(for: bookA, immediate: true)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(MockWebDAVURLProtocol.methodCount("MKCOL"), mkcolBeforeDirty, "Cached remote layout must not re-send MKCOL")
        XCTAssertGreaterThan(MockWebDAVURLProtocol.totalRequestCount(), countBeforeNoOp)

        // Restore offset 12 for subsequent Device B assertions
        storeA.saveProgress(ReadingProgress(bookId: bookA.id, chapterIndex: 1, characterOffset: 12, overallProgress: 0.65, updatedAt: Date().addingTimeInterval(20)), syncKey: bookA.syncKey)
        syncA.schedulePushBookState(for: bookA, immediate: true)
        try await Task.sleep(nanoseconds: 250_000_000)

        // Regression test: passing stale pre-upload `bookA` (remoteFileName == nil) into ensureSyncKey/pullBookState must NEVER wipe remoteFileName!
        XCTAssertNil(bookA.remoteFileName)
        let afterStaleSync = storeA.ensureSyncKey(for: bookA)
        XCTAssertNotNil(afterStaleSync.remoteFileName)
        _ = await syncA.pullBookStateIfEnabled(for: bookA)
        let persistedA = try XCTUnwrap(storeA.loadBooks().first(where: { $0.syncKey == bookA.syncKey }))
        XCTAssertNotNil(persistedA.remoteFileName)

        // Verify local rename preserves remoteFileName and ignores blank names
        XCTAssertNil(storeA.renameBook(id: persistedA.id, syncKey: persistedA.syncKey, newTitle: "   "))
        let renamedA = try XCTUnwrap(storeA.renameBook(id: persistedA.id, syncKey: persistedA.syncKey, newTitle: "剑来（精校版）"))
        XCTAssertEqual(renamedA.title, "剑来（精校版）")
        XCTAssertEqual(renamedA.remoteFileName, persistedA.remoteFileName)
        XCTAssertEqual(storeA.loadBooks().first(where: { $0.syncKey == bookA.syncKey })?.title, "剑来（精校版）")

        // Device B store (fresh device!)
        let suiteB = "PureReaderTestB.\(UUID().uuidString)"
        let defaultsB = UserDefaults(suiteName: suiteB)!
        let dirB = FileManager.default.temporaryDirectory.appendingPathComponent("devB_\(UUID().uuidString)")
        let storeB = ReadingStore(defaults: defaultsB, baseDirectory: dirB)
        defer {
            defaultsB.removePersistentDomain(forName: suiteB)
            try? FileManager.default.removeItem(at: dirB)
        }
        storeB.saveWebDAVConfig(davCfg)

        let syncB = WebDAVSyncManager(store: storeB)
        syncB.clientFactory = { cfg, _ in
            try WebDAVClient(serverURL: cfg.normalizedServerURLString, username: cfg.username, password: "secret", session: mockSession)
        }

        let summaryB = try await syncB.performFullSync()
        XCTAssertEqual(summaryB.discoveredCloudBooks, 1)
        XCTAssertTrue(summaryB.updatedSettingsFromCloud)

        // Verify settings synced to Device B
        let settingsB = storeB.loadSettings()
        XCTAssertEqual(settingsB.fontSize, 23)
        XCTAssertEqual(settingsB.lineSpacing, .relaxed)

        // Verify cloud book discovered on Device B & downloadable with intact progress + bookmark
        let cloudBook = try XCTUnwrap(storeB.loadBooks().first(where: { $0.syncKey == bookA.syncKey }))
        XCTAssertTrue(cloudBook.isCloudOnly)
        let downloadedBook = try await syncB.downloadBookFile(cloudBook)
        XCTAssertFalse(downloadedBook.isCloudOnly)

        let progressB = try XCTUnwrap(storeB.loadProgress(for: downloadedBook.id, syncKey: downloadedBook.syncKey))
        XCTAssertEqual(progressB.chapterIndex, 1)
        XCTAssertEqual(progressB.characterOffset, 12)

        let bookmarksB = storeB.loadBookmarks(for: downloadedBook.id, syncKey: downloadedBook.syncKey)
        XCTAssertEqual(bookmarksB.count, 1)
        XCTAssertEqual(bookmarksB.first?.chapterTitle, "第二章 远行")

        // Delete from cloud on Device B -> keeps local copy on Device B (remoteFileName cleared), and removes from WebDAV
        try await syncB.deleteBookFromCloud(downloadedBook)
        let afterCloudDelete = try XCTUnwrap(storeB.loadBooks().first(where: { $0.syncKey == downloadedBook.syncKey }))
        XCTAssertNil(afterCloudDelete.remoteFileName)
        XCTAssertFalse(afterCloudDelete.isCloudOnly)

        // Fresh Device C syncing now should discover 0 cloud books
        let suiteC = "PureReaderTestC.\(UUID().uuidString)"
        let defaultsC = UserDefaults(suiteName: suiteC)!
        let dirC = FileManager.default.temporaryDirectory.appendingPathComponent("devC_\(UUID().uuidString)")
        let storeC = ReadingStore(defaults: defaultsC, baseDirectory: dirC)
        defer {
            defaultsC.removePersistentDomain(forName: suiteC)
            try? FileManager.default.removeItem(at: dirC)
        }
        storeC.saveWebDAVConfig(davCfg)
        let syncC = WebDAVSyncManager(store: storeC)
        syncC.clientFactory = { cfg, _ in
            try WebDAVClient(serverURL: cfg.normalizedServerURLString, username: cfg.username, password: "secret", session: mockSession)
        }
        let summaryC = try await syncC.performFullSync()
        XCTAssertEqual(summaryC.discoveredCloudBooks, 0)
        XCTAssertTrue(storeC.loadBooks().isEmpty)
    }

    func testWebDAVBookmarkDeletionPropagationAndReAdd() async throws {
        MockWebDAVURLProtocol.reset()
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [MockWebDAVURLProtocol.self]
        let mockSession = URLSession(configuration: sessionCfg)

        let davCfg = WebDAVConfig(
            serverURL: "https://dav.example.com/dav",
            remoteDirectory: "/PureReader",
            username: "reader",
            isEnabled: true,
            autoSyncProgress: true,
            autoSyncSettings: true,
            autoUploadBooks: true,
            lastSyncDate: nil
        )

        // Setup Device A & Device B sharing the same mock WebDAV server
        let suiteA = "PureReaderBMDelA.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let dirA = FileManager.default.temporaryDirectory.appendingPathComponent("bmDelA_\(UUID().uuidString)")
        let storeA = ReadingStore(defaults: defaultsA, baseDirectory: dirA)
        let suiteB = "PureReaderBMDelB.\(UUID().uuidString)"
        let defaultsB = UserDefaults(suiteName: suiteB)!
        let dirB = FileManager.default.temporaryDirectory.appendingPathComponent("bmDelB_\(UUID().uuidString)")
        let storeB = ReadingStore(defaults: defaultsB, baseDirectory: dirB)
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        storeA.saveWebDAVConfig(davCfg)
        storeB.saveWebDAVConfig(davCfg)

        let syncA = WebDAVSyncManager(store: storeA)
        syncA.clientFactory = { cfg, _ in
            try WebDAVClient(serverURL: cfg.normalizedServerURLString, username: cfg.username, password: "secret", session: mockSession)
        }
        let syncB = WebDAVSyncManager(store: storeB)
        syncB.clientFactory = { cfg, _ in
            try WebDAVClient(serverURL: cfg.normalizedServerURLString, username: cfg.username, password: "secret", session: mockSession)
        }

        // Import book on Device A and add two bookmarks
        let srcURL = dirA.appendingPathComponent("bm_test.txt")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try "第一章 起点\n内容一。\n\n第二章 续章\n内容二。".data(using: .utf8)!.write(to: srcURL)
        let bookA = try storeA.importBook(from: srcURL)

        let t0 = Date(timeIntervalSinceNow: -120)
        let bm1 = Bookmark(id: "bm-1", bookId: bookA.id, chapterIndex: 0, chapterTitle: "第一章 起点", characterOffset: 10, snippet: "内容一", createdAt: t0)
        let bm2 = Bookmark(id: "bm-2", bookId: bookA.id, chapterIndex: 1, chapterTitle: "第二章 续章", characterOffset: 12, snippet: "内容二", createdAt: t0.addingTimeInterval(5))
        storeA.addBookmark(bm1, syncKey: bookA.syncKey)
        storeA.addBookmark(bm2, syncKey: bookA.syncKey)

        // Sync A -> Cloud -> B
        _ = try await syncA.performFullSync()
        _ = try await syncB.performFullSync()
        let bookB = try XCTUnwrap(storeB.loadBooks().first(where: { $0.syncKey == bookA.syncKey }))
        XCTAssertEqual(Set(storeB.loadBookmarks(for: bookB.id, syncKey: bookB.syncKey).map(\.id)), ["bm-1", "bm-2"])

        // 1. Delete bm-1 on Device A and sync -> cloud must remove bm-1 and NOT resurrect it on Device A
        storeA.removeBookmark(id: "bm-1", bookId: bookA.id, syncKey: bookA.syncKey, deletedAt: t0.addingTimeInterval(30))
        _ = try await syncA.performFullSync()
        XCTAssertEqual(storeA.loadBookmarks(for: bookA.id, syncKey: bookA.syncKey).map(\.id), ["bm-2"])

        // Pull again on Device A -> still deleted!
        let pullAgainA = await syncA.pullBookStateIfEnabled(for: bookA)
        XCTAssertEqual(pullAgainA?.bookmarksMerged, false)
        XCTAssertEqual(storeA.loadBookmarks(for: bookA.id, syncKey: bookA.syncKey).map(\.id), ["bm-2"])

        // 2. Device B pulls -> bm-1 must be deleted on Device B too!
        let pullB = await syncB.pullBookStateIfEnabled(for: bookB)
        XCTAssertEqual(pullB?.bookmarksMerged, true)
        XCTAssertEqual(storeB.loadBookmarks(for: bookB.id, syncKey: bookB.syncKey).map(\.id), ["bm-2"])

        // 3. Verify legacy CloudBookState JSON (without `deletedBookmarks` field) decodes cleanly
        let legacyJSON = """
        {"syncKey":"\(bookA.syncKey)","bookmarks":[{"id":"bm-legacy","bookId":"\(bookA.id)","chapterIndex":0,"chapterTitle":"第一章","characterOffset":0,"snippet":"旧书签","createdAt":"2026-01-01T00:00:00Z"}],"updatedAt":"2026-01-01T00:00:00Z"}
        """.data(using: .utf8)!
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decodedLegacy = try dec.decode(CloudBookState.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.bookmarks.map(\.id), ["bm-legacy"])
        XCTAssertTrue(decodedLegacy.deletedBookmarks.isEmpty)

        // 4. Re-add a brand new bookmark at the EXACT same position as deleted bm-1 (newer timestamp)
        let bm1Readded = Bookmark(
            id: "bm-1-new",
            bookId: bookB.id,
            chapterIndex: 0,
            chapterTitle: "第一章 起点",
            characterOffset: 10,
            snippet: "内容一",
            createdAt: t0.addingTimeInterval(60)
        )
        storeB.addBookmark(bm1Readded, syncKey: bookB.syncKey)
        _ = try await syncB.performFullSync()
        _ = try await syncA.performFullSync()
        XCTAssertEqual(Set(storeA.loadBookmarks(for: bookA.id, syncKey: bookA.syncKey).map(\.id)), ["bm-1-new", "bm-2"])
        XCTAssertEqual(Set(storeB.loadBookmarks(for: bookB.id, syncKey: bookB.syncKey).map(\.id)), ["bm-1-new", "bm-2"])
    }

    func testWebDAVFailurePausesAutoSyncUntilManualOrRelaunch() async throws {
        MockWebDAVURLProtocol.reset()
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [MockWebDAVURLProtocol.self]
        let mockSession = URLSession(configuration: sessionCfg)

        let suite = "PureReaderOfflineTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("offline_\(UUID().uuidString)")
        let store = ReadingStore(defaults: defaults, baseDirectory: dir)
        defer {
            MockWebDAVURLProtocol.simulateOffline = false
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let txtURL = dir.appendingPathComponent("离线测试.txt")
        try "第一章 断网测试\n正文内容。".write(to: txtURL, atomically: true, encoding: .utf8)
        let book = try store.importBook(from: txtURL)

        var cfg = WebDAVConfig.default
        cfg.serverURL = "https://mock-dav.local/dav"
        cfg.remoteDirectory = "PureReader"
        cfg.username = "reader"
        cfg.isEnabled = true
        store.saveWebDAVConfig(cfg)

        let sync = WebDAVSyncManager(store: store)
        sync.clientFactory = { c, _ in
            try WebDAVClient(serverURL: c.normalizedServerURLString, username: c.username, password: "secret", session: mockSession)
        }

        // First upload succeeds cleanly
        _ = try await sync.performFullSync()
        XCTAssertFalse(sync.isAutoSyncPausedForSession)

        // Now server becomes unreachable -> auto pull fails and pauses ALL auto-sync for this session
        MockWebDAVURLProtocol.simulateOffline = true
        let pullRes = await sync.pullBookStateIfEnabled(for: book)
        XCTAssertNil(pullRes)
        XCTAssertTrue(sync.isAutoSyncPausedForSession)

        // While paused, subsequent auto-sync calls must make ZERO HTTP requests, but persist dirty items offline
        let countAfterPause = MockWebDAVURLProtocol.totalRequestCount()
        store.saveProgress(ReadingProgress(bookId: book.id, chapterIndex: 0, characterOffset: 55, overallProgress: 0.4, updatedAt: Date().addingTimeInterval(15)), syncKey: book.syncKey)
        var newSettings = store.loadSettings()
        newSettings.fontSize = 24
        store.saveSettings(newSettings, updatedAt: Date().addingTimeInterval(15))

        sync.schedulePushBookState(for: book, immediate: true)
        sync.schedulePushSettings(immediate: true)
        _ = await sync.pullBookStateIfEnabled(for: book)
        try await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(MockWebDAVURLProtocol.totalRequestCount(), countAfterPause, "Paused session must make 0 automatic requests")
        let pending = store.loadPendingSyncQueue()
        XCTAssertTrue(pending.dirtyBookSyncKeys.contains(book.syncKey))
        XCTAssertTrue(pending.dirtySettings)

        // Simulate killing and relaunching the app (fresh WebDAVSyncManager on same persisted store) once server is back
        MockWebDAVURLProtocol.simulateOffline = false
        let relaunchedSync = WebDAVSyncManager(store: store)
        relaunchedSync.clientFactory = sync.clientFactory
        XCTAssertFalse(relaunchedSync.isAutoSyncPausedForSession)

        relaunchedSync.flushPendingQueueOnLaunchIfNeeded()
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertFalse(relaunchedSync.isAutoSyncPausedForSession)
        XCTAssertTrue(store.loadPendingSyncQueue().isEmpty, "Relaunch flush should drain persisted offline queue")

        // Verify manual recovery clears pause on original instance too
        _ = try await sync.performFullSync()
        XCTAssertFalse(sync.isAutoSyncPausedForSession)
    }

    func testWenku8HTMLParsingAndOfflineFirstDataSource() async throws {
        // 1. AID extraction from URLs & raw inputs
        XCTAssertEqual(Wenku8HTMLParser.extractAid(from: URL(string: "https://www.wenku8.net/book/1.htm")!), 1)
        XCTAssertEqual(Wenku8HTMLParser.extractAid(from: URL(string: "https://www.wenku8.cc/novel/1/1305/index.htm")!), 1305)
        XCTAssertEqual(Wenku8HTMLParser.extractAid(from: URL(string: "https://www.wenku8.net/novel/0/1/24315.htm")!), 1)
        XCTAssertNil(Wenku8HTMLParser.extractAid(from: URL(string: "https://example.com/book/1.htm")!))
        XCTAssertEqual(Wenku8HTMLParser.extractAid(fromUserInput: "2987"), 2987)
        XCTAssertEqual(Wenku8HTMLParser.extractAid(fromUserInput: "https://www.wenku8.net/book/2987.htm"), 2987)

        // 2. Book detail parsing (including GB18030 decoding & http->https cover normalization)
        let detailHTML = """
        <html><head><meta http-equiv="Content-Type" content="text/html; charset=gbk" />
        <title>文学少女 - 野村美月 - Fami通文库 - 轻小说文库</title></head><body>
        <span style="font-size:16px; font-weight: bold;"><b>文学少女</b></span>
        <td>文库分类：Fami通文库</td><td>小说作者：野村美月 </td><td>文章状态：已完结</td><td>最后更新：2022-02-27</td>
        <img src="http://img.wenku8.com/image/0/1/1s.jpg" />
        <span>内容简介：</span><br /><span style="font-size:14px;">井上心叶与天野远子的故事。<br />第二行简介。</span>
        </body></html>
        """
        let gbCF = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gbEncoding = String.Encoding(rawValue: gbCF)
        let detailGBData = try XCTUnwrap(detailHTML.data(using: gbEncoding))
        let decodedDetail = Wenku8HTMLParser.decodeHTML(detailGBData)
        let meta = Wenku8HTMLParser.parseBookDetail(html: decodedDetail, aid: 1, host: "www.wenku8.net")
        XCTAssertEqual(meta.title, "文学少女")
        XCTAssertEqual(meta.author, "野村美月")
        XCTAssertEqual(meta.press, "Fami通文库")
        XCTAssertEqual(meta.status, "已完结")
        XCTAssertEqual(meta.coverURL, "https://img.wenku8.com/image/0/1/1s.jpg")
        XCTAssertTrue(meta.intro.contains("天野远子"))

        // 3. Catalog parsing with volumes & blank cells
        let indexHTML = """
        <table>
        <tr><td class="vcss" colspan="4">第一卷 渴望死亡的小丑</td></tr>
        <tr>
          <td class="ccss"><a href="2.htm">序章</a></td>
          <td class="ccss"><a href="24315.htm">插图</a></td>
          <td class="ccss">&nbsp;</td>
        </tr>
        <tr><td class="vcss" colspan="4">第二卷 渴求真爱的幽灵</td></tr>
        <tr><td class="ccss"><a href="12.htm">第一章 &amp; 邂逅</a></td></tr>
        </table>
        """
        let catalog = Wenku8HTMLParser.parseCatalog(html: indexHTML)
        XCTAssertEqual(catalog.count, 3)
        XCTAssertEqual(catalog[0].cid, 2)
        XCTAssertEqual(catalog[0].volumeTitle, "第一卷 渴望死亡的小丑")
        XCTAssertEqual(catalog[1].cid, 24315)
        XCTAssertEqual(catalog[2].title, "第一章 & 邂逅")
        XCTAssertEqual(catalog[2].volumeTitle, "第二卷 渴求真爱的幽灵")

        // 4. Text chapter parsing (strips contentdp watermark & decodes nbsp)
        let chapterHTML = """
        <html><body><div id="content">
        <ul id="contentdp">本文来自 轻小说文库(http://www.wenku8.com)</ul>
        &nbsp;&nbsp;&nbsp;&nbsp;第一段正文内容。<br /><br />
        &nbsp;&nbsp;&nbsp;&nbsp;第二段&ldquo;对话&rdquo;。<br />
        <ul id="contentdp">最新最全的日本动漫轻小说</ul>
        </div><div id="footlink"></div></body></html>
        """
        let parsedText = Wenku8HTMLParser.parseChapterContent(html: chapterHTML)
        XCTAssertEqual(parsedText.imageURLs, [])
        XCTAssertEqual(parsedText.paragraphs, ["第一段正文内容。", "第二段“对话”。"])

        // 5. Illustration chapter with nested <div class="divimage"> must NOT truncate early
        let illusHTML = """
        <html><body><div id="content">
        <ul id="contentdp">本文来自 轻小说文库(http://www.wenku8.com)</ul>
        <div class="divimage"><a href="https://pic.777743.xyz/0/1/24315/209296.jpg"><img src="https://pic.777743.xyz/0/1/24315/209296.jpg" class="imagecontent"></a></div>
        <div class="divimage"><a href="https://pic.777743.xyz/0/1/24315/209297.jpg"><img src="https://pic.777743.xyz/0/1/24315/209297.jpg" class="imagecontent"></a></div>
        </div><div id="footlink"></div></body></html>
        """
        let parsedIllus = Wenku8HTMLParser.parseChapterContent(html: illusHTML)
        XCTAssertEqual(parsedIllus.imageURLs, [
            "https://pic.777743.xyz/0/1/24315/209296.jpg",
            "https://pic.777743.xyz/0/1/24315/209297.jpg"
        ])
        XCTAssertTrue(parsedIllus.paragraphs.isEmpty, "Pure illustration chapters should render images directly without placeholder hint paragraphs")
        XCTAssertTrue(Wenku8HTMLParser.isLegacyIllustrationHint("本章节共包含 2 张高清轻小说插图。"))
        XCTAssertTrue(Wenku8HTMLParser.isLegacyIllustrationHint("点击屏幕右上角「查看插图」按钮即可全屏缩放浏览与保存全部插图。"))

        // Verify CoreTextLayouter creates dedicated inline illustration pages for both pure & mixed illustration chapters
        let pureIllusChapter = ChapterContent(index: 1, title: "第一卷 插图", paragraphs: [], imageURLs: parsedIllus.imageURLs)
        let paginatedIllus = CoreTextLayouter.paginate(chapter: pureIllusChapter, settings: .default, contentSize: CGSize(width: 340, height: 560))
        XCTAssertEqual(paginatedIllus.pages.count, 2)
        XCTAssertEqual(paginatedIllus.pages[0].illustrationURL, parsedIllus.imageURLs[0])
        XCTAssertEqual(paginatedIllus.pages[1].illustrationURL, parsedIllus.imageURLs[1])
        XCTAssertEqual(paginatedIllus.pages[1].illustrationIndex, 1)
        XCTAssertEqual(paginatedIllus.pages[1].illustrationCount, 2)

        let mixedChapter = ChapterContent(index: 2, title: "第一章", paragraphs: ["正文第一段。"], imageURLs: [parsedIllus.imageURLs[0]])
        let paginatedMixed = CoreTextLayouter.paginate(chapter: mixedChapter, settings: .default, contentSize: CGSize(width: 340, height: 560))
        XCTAssertEqual(paginatedMixed.pages.count, 2)
        XCTAssertNil(paginatedMixed.pages[0].illustrationURL)
        XCTAssertEqual(paginatedMixed.pages[1].illustrationURL, parsedIllus.imageURLs[0])

        // 6. End-to-end Wenku8BookDataSource + ReadingStore persistence + disk cache hit + 429 host failover
        MockWenku8URLProtocol.responses = [
            "https://www.wenku8.cc/novel/0/1/2.htm": (429, Data("error code: 1015".utf8)),
            "https://www.wenku8.net/novel/0/1/2.htm": (200, try XCTUnwrap(chapterHTML.data(using: gbEncoding))),
            "https://www.wenku8.net/novel/0/1/24315.htm": (200, try XCTUnwrap(illusHTML.data(using: gbEncoding)))
        ]
        MockWenku8URLProtocol.hitCount = 0
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockWenku8URLProtocol.self]
        let mockClient = Wenku8Client(session: URLSession(configuration: cfg))

        let suite = "PureReaderWenku8Test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wk8_\(UUID().uuidString)")
        let store = ReadingStore(defaults: defaults, baseDirectory: tmpDir)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tmpDir)
        }

        let book = try store.saveWenku8Book(metadata: meta, chapters: catalog, coverData: Data([0xFF, 0xD8, 0xFF]))
        XCTAssertEqual(book.format, .wenku8)
        XCTAssertEqual(book.wenkuAid, 1)
        XCTAssertTrue(book.isWenku8)
        XCTAssertFalse(book.isCloudOnly)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.wenku8CoverURL(forAid: 1).path))

        let ds = try Wenku8BookDataSource(aid: 1, bookDirectory: store.wenku8Directory(forAid: 1), client: mockClient)
        XCTAssertEqual(ds.chapters.count, 3)

        // First load hits 429 on .cc -> immediately cools down .cc and fails over to .net -> succeeds & caches!
        let ch0 = ds.loadChapterContent(at: 0)
        XCTAssertEqual(ch0.paragraphs, ["第一段正文内容。", "第二段“对话”。"])
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 2)
        XCTAssertTrue(ds.isChapterCached(cid: 2))

        // Fresh DataSource instance reads directly from disk cache with 0 network requests
        let ds2 = try Wenku8BookDataSource(aid: 1, bookDirectory: store.wenku8Directory(forAid: 1), client: mockClient)
        let ch0Cached = ds2.loadChapterContent(at: 0)
        XCTAssertEqual(ch0Cached.paragraphs, ch0.paragraphs)
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 2)

        // Illustration chapter goes straight to healthy .net (skipping cooled-down .cc -> only +1 request!)
        let ch1 = ds2.loadChapterContent(at: 1)
        XCTAssertEqual(ch1.imageURLs.count, 2)
        XCTAssertEqual(ds2.illustrationURLs(at: 1).count, 2)
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 3)

        // Delete removes book & Wenku8 cache directory cleanly
        let wkDir = store.wenku8Directory(forAid: 1)
        store.deleteBook(book)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wkDir.path))
    }

    func testWenku8FullTextHydrationAndNonStickyErrorCache() async throws {
        let chapters = [
            Wenku8ChapterEntry(cid: 10, volumeTitle: "第一卷 序幕", title: "序章"),
            Wenku8ChapterEntry(cid: 11, volumeTitle: "第一卷 序幕", title: "插图"),
            Wenku8ChapterEntry(cid: 12, volumeTitle: "第一卷 序幕", title: "第一章 相遇")
        ]
        let fullTXT = """
        ★☆★☆★☆轻小说文库(Www.WenKu8.Com)☆★☆★☆★

        <测试轻小说>

        第一卷 序幕 序章
            序章正文第一段。
            序章正文第二段。

        第一卷 序幕 插图
            (占位)

        第一卷 序幕 第一章 相遇
            相遇正文第一段。
        """

        // 1. Verify full-book TXT splitter aligns chapters and intentionally skips illustration chapters
        let split = Wenku8HTMLParser.splitFullBookText(fullTXT, matching: chapters)
        XCTAssertEqual(split[10], ["序章正文第一段。", "序章正文第二段。"])
        XCTAssertNil(split[11], "Illustration chapters must remain uncached by TXT splitter so HTML images load on demand")
        XCTAssertEqual(split[12], ["相遇正文第一段。"])

        // 2. Verify single-request full-book hydration caches text chapters locally
        MockWenku8URLProtocol.responses = [
            "https://dl2.wenku8.com/txtutf8/0/99.txt": (200, Data(fullTXT.utf8))
        ]
        MockWenku8URLProtocol.hitCount = 0
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockWenku8URLProtocol.self]
        let mockClient = Wenku8Client(session: URLSession(configuration: cfg))

        let suite = "PureReaderHydrateTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wk8_hyd_\(UUID().uuidString)")
        let store = ReadingStore(defaults: defaults, baseDirectory: tmpDir)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tmpDir)
        }

        let meta = Wenku8BookMetadata(aid: 99, title: "测试轻小说", author: "作者")
        _ = try store.saveWenku8Book(metadata: meta, chapters: chapters)
        let ds = try Wenku8BookDataSource(aid: 99, bookDirectory: store.wenku8Directory(forAid: 99), client: mockClient)

        let hydrated = await ds.hydrateFromFullBookTXTIfNeeded()
        XCTAssertEqual(hydrated, 2)
        XCTAssertTrue(ds.isChapterCached(cid: 10))
        XCTAssertFalse(ds.isChapterCached(cid: 11))
        XCTAssertTrue(ds.isChapterCached(cid: 12))
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 1)

        // Reading chapters 0 and 2 now requires ZERO network requests
        XCTAssertEqual(ds.loadChapterContent(at: 0).paragraphs, ["序章正文第一段。", "序章正文第二段。"])
        XCTAssertEqual(ds.loadChapterContent(at: 2).paragraphs, ["相遇正文第一段。"])
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 1)

        // 3. Verify ChapterCacheManager does NOT stick a transient 429 error chapter in cache
        MockWenku8URLProtocol.responses["https://www.wenku8.cc/novel/0/99/11.htm"] = (429, Data("1015".utf8))
        MockWenku8URLProtocol.responses["https://www.wenku8.net/novel/0/99/11.htm"] = (429, Data("1015".utf8))
        let cache = ChapterCacheManager(dataSource: ds, settings: .default, contentSize: CGSize(width: 340, height: 580))
        let errChapter = try XCTUnwrap(cache.paginatedChapter(at: 1, prefetchNeighbors: false))
        XCTAssertTrue(errChapter.isLoadError)
        XCTAssertTrue(errChapter.pages.first?.isLoadError == true)

        // Once the server recovers, re-requesting chapter 1 succeeds immediately without being stuck on the 429 page!
        let okIllus = """
        <div id="content"><div class="divimage"><img src="https://pic.777743.xyz/0/99/11/1.jpg"></div></div>
        """
        MockWenku8URLProtocol.responses["https://www.wenku8.cc/novel/0/99/11.htm"] = (200, Data(okIllus.utf8))
        MockWenku8URLProtocol.responses["https://www.wenku8.net/novel/0/99/11.htm"] = (200, Data(okIllus.utf8))
        let recovered = try XCTUnwrap(cache.paginatedChapter(at: 1, prefetchNeighbors: false))
        XCTAssertFalse(recovered.isLoadError)
        XCTAssertEqual(ds.illustrationURLs(at: 1), ["https://pic.777743.xyz/0/99/11/1.jpg"])
    }

    func testWenku8IncrementalAndResumableBatchCaching() async throws {
        let chapters = [
            Wenku8ChapterEntry(cid: 101, volumeTitle: "第一卷", title: "第一章"),
            Wenku8ChapterEntry(cid: 102, volumeTitle: "第一卷", title: "第二章"),
            Wenku8ChapterEntry(cid: 103, volumeTitle: "第一卷", title: "第三章"),
            Wenku8ChapterEntry(cid: 104, volumeTitle: "第一卷", title: "第四章"),
            Wenku8ChapterEntry(cid: 105, volumeTitle: "第一卷", title: "第五章")
        ]

        let pageHTML: (Int) -> Data = { cid in
            Data("<div id=\"content\">第\(cid)章正文内容。</div>".utf8)
        }

        // Run 1: chapters 101 & 102 succeed; 103, 104, 105 fail with 503 -> stops early after 3 consecutive failures
        MockWenku8URLProtocol.responses = [
            "https://www.wenku8.cc/novel/0/88/101.htm": (200, pageHTML(101)),
            "https://www.wenku8.cc/novel/0/88/102.htm": (200, pageHTML(102)),
            "https://www.wenku8.cc/novel/0/88/103.htm": (503, Data()),
            "https://www.wenku8.net/novel/0/88/103.htm": (503, Data()),
            "https://www.wenku8.cc/novel/0/88/104.htm": (503, Data()),
            "https://www.wenku8.net/novel/0/88/104.htm": (503, Data()),
            "https://www.wenku8.cc/novel/0/88/105.htm": (503, Data()),
            "https://www.wenku8.net/novel/0/88/105.htm": (503, Data())
        ]
        MockWenku8URLProtocol.hitCount = 0

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockWenku8URLProtocol.self]
        let mockClient = Wenku8Client(session: URLSession(configuration: cfg))

        let suite = "PureReaderIncrementalCache.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wk8_inc_\(UUID().uuidString)")
        let store = ReadingStore(defaults: defaults, baseDirectory: tmpDir)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tmpDir)
        }

        let meta = Wenku8BookMetadata(aid: 88, title: "断点续传测试", author: "作者")
        _ = try store.saveWenku8Book(metadata: meta, chapters: chapters)
        let ds = try Wenku8BookDataSource(aid: 88, bookDirectory: store.wenku8Directory(forAid: 88), client: mockClient)

        let firstRun = await ds.cacheAllUncachedChapters(politeDelayNanoseconds: 0) { _, _ in }
        XCTAssertEqual(firstRun.downloaded, 2)
        XCTAssertEqual(firstRun.skippedAlreadyCached, 0)
        XCTAssertEqual(firstRun.cachedTotal, 2)
        XCTAssertEqual(firstRun.remainingUncached, 3)
        XCTAssertTrue(firstRun.stoppedEarlyDueToErrors)
        XCTAssertFalse(firstRun.isFullyCached)
        XCTAssertTrue(ds.isChapterCached(cid: 101))
        XCTAssertTrue(ds.isChapterCached(cid: 102))
        XCTAssertFalse(ds.isChapterCached(cid: 103))

        // Run 2 (Resume after failure): remove 101/102 from server (to prove they are NEVER re-requested!)
        // and restore 103, 104, 105. Progress MUST start at 2/5, never 0/5 or 1/5!
        MockWenku8URLProtocol.responses = [
            "https://www.wenku8.cc/novel/0/88/103.htm": (200, pageHTML(103)),
            "https://www.wenku8.cc/novel/0/88/104.htm": (200, pageHTML(104)),
            "https://www.wenku8.cc/novel/0/88/105.htm": (200, pageHTML(105))
        ]
        MockWenku8URLProtocol.hitCount = 0

        final class ProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Int] = []
            func append(_ v: Int) { lock.withLock { values.append(v) } }
            var first: Int? { lock.withLock { values.first } }
        }
        let progressBox = ProgressBox()
        let secondRun = await ds.cacheAllUncachedChapters(politeDelayNanoseconds: 0) { completed, _ in
            progressBox.append(completed)
        }
        XCTAssertEqual(secondRun.skippedAlreadyCached, 2)
        XCTAssertEqual(secondRun.downloaded, 3)
        XCTAssertEqual(secondRun.remainingUncached, 0)
        XCTAssertTrue(secondRun.isFullyCached)
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 3, "Resume must request ONLY the 3 remaining chapters")
        XCTAssertEqual(progressBox.first, 2, "Resume progress must start from already-cached count (2), not 0")

        // Run 3 (Already fully cached): ZERO HTTP requests!
        MockWenku8URLProtocol.hitCount = 0
        let thirdRun = await ds.cacheAllUncachedChapters(politeDelayNanoseconds: 0) { _, _ in }
        XCTAssertEqual(thirdRun.downloaded, 0)
        XCTAssertEqual(thirdRun.skippedAlreadyCached, 5)
        XCTAssertTrue(thirdRun.isFullyCached)
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 0)

        // Run 4 (Incremental update after catalog refresh adds chapter 106): requests ONLY chapter 106!
        let expandedChapters = chapters + [Wenku8ChapterEntry(cid: 106, volumeTitle: "第一卷", title: "第六章")]
        _ = try store.saveWenku8Book(metadata: meta, chapters: expandedChapters)
        let dsUpdated = try Wenku8BookDataSource(aid: 88, bookDirectory: store.wenku8Directory(forAid: 88), client: mockClient)
        MockWenku8URLProtocol.responses = [
            "https://www.wenku8.cc/novel/0/88/106.htm": (200, pageHTML(106))
        ]
        MockWenku8URLProtocol.hitCount = 0

        let fourthRun = await dsUpdated.cacheAllUncachedChapters(politeDelayNanoseconds: 0) { _, _ in }
        XCTAssertEqual(fourthRun.skippedAlreadyCached, 5)
        XCTAssertEqual(fourthRun.downloaded, 1)
        XCTAssertTrue(fourthRun.isFullyCached)
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 1, "Incremental update must fetch ONLY the newly added chapter")

        // Run 5 (Text-only mode): add a text chapter (107) AND an illustration chapter (108)
        // With `includeIllustrations: false`, ONLY chapter 107 is fetched; 108 and its images are skipped!
        let chaptersWithIllus = expandedChapters + [
            Wenku8ChapterEntry(cid: 107, volumeTitle: "第二卷", title: "第七章"),
            Wenku8ChapterEntry(cid: 108, volumeTitle: "第二卷", title: "插图")
        ]
        _ = try store.saveWenku8Book(metadata: meta, chapters: chaptersWithIllus)
        let dsWithIllus = try Wenku8BookDataSource(aid: 88, bookDirectory: store.wenku8Directory(forAid: 88), client: mockClient)
        MockWenku8URLProtocol.responses = [
            "https://www.wenku8.cc/novel/0/88/107.htm": (200, pageHTML(107)),
            "https://www.wenku8.cc/novel/0/88/108.htm": (200, Data("<div id=\"content\"><div class=\"divimage\"><img src=\"https://pic.777743.xyz/0/88/108/1.jpg\"></div></div>".utf8)),
            "https://pic.777743.xyz/0/88/108/1.jpg": (200, Data([0xFF, 0xD8, 0xFF, 0xD9]))
        ]
        MockWenku8URLProtocol.hitCount = 0

        let textOnlyRun = await dsWithIllus.cacheAllUncachedChapters(includeIllustrations: false, politeDelayNanoseconds: 0) { _, _ in }
        XCTAssertEqual(textOnlyRun.total, 7)
        XCTAssertEqual(textOnlyRun.skippedAlreadyCached, 6)
        XCTAssertEqual(textOnlyRun.downloaded, 1)
        XCTAssertTrue(textOnlyRun.isFullyCached)
        XCTAssertTrue(dsWithIllus.isChapterCached(cid: 107))
        XCTAssertFalse(dsWithIllus.isChapterCached(cid: 108), "Text-only mode must skip illustration chapters")
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 1, "Text-only mode must not fetch illustration HTML or image bytes")

        // Run 6 (Later opting in to full cache with illustrations): skips all 7 text chapters and fetches ONLY cid 108 + its image!
        MockWenku8URLProtocol.hitCount = 0
        let fillIllusRun = await dsWithIllus.cacheAllUncachedChapters(includeIllustrations: true, politeDelayNanoseconds: 0) { _, _ in }
        XCTAssertEqual(fillIllusRun.total, 8)
        XCTAssertEqual(fillIllusRun.skippedAlreadyCached, 7)
        XCTAssertEqual(fillIllusRun.downloaded, 1)
        XCTAssertTrue(fillIllusRun.isFullyCached)
        XCTAssertTrue(dsWithIllus.isChapterCached(cid: 108))
        XCTAssertEqual(MockWenku8URLProtocol.hitCount, 2, "Should fetch only the 1 illustration HTML + 1 image")
    }

    func testWebDAVCompletelyIgnoresWenku8Books() async throws {
        MockWebDAVURLProtocol.reset()
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [MockWebDAVURLProtocol.self]
        let mockSession = URLSession(configuration: sessionCfg)

        let suite = "PureReaderWenku8WebDAVIsolation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wk8_dav_\(UUID().uuidString)")
        let store = ReadingStore(defaults: defaults, baseDirectory: dir)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        // Save a Wenku8 book + progress + bookmark
        let meta = Wenku8BookMetadata(aid: 777, title: "文库独立测试", author: "作者")
        let chapters = [Wenku8ChapterEntry(cid: 1001, volumeTitle: "第一卷", title: "序章")]
        let wkBook = try store.saveWenku8Book(metadata: meta, chapters: chapters)
        store.saveProgress(
            ReadingProgress(bookId: wkBook.id, chapterIndex: 0, characterOffset: 25, overallProgress: 0.5),
            syncKey: wkBook.syncKey
        )
        store.addBookmark(
            Bookmark(bookId: wkBook.id, chapterIndex: 0, chapterTitle: "序章", characterOffset: 25, snippet: "书签"),
            syncKey: wkBook.syncKey
        )

        var cfg = WebDAVConfig.default
        cfg.serverURL = "https://mock-dav.local/dav"
        cfg.remoteDirectory = "PureReader"
        cfg.username = "reader"
        cfg.isEnabled = true
        store.saveWebDAVConfig(cfg)
        store.saveWebDAVPassword("sandbox_pwd")
        XCTAssertEqual(store.loadWebDAVPassword(), "sandbox_pwd")

        let sync = WebDAVSyncManager(store: store)
        sync.clientFactory = { c, pwd in
            XCTAssertEqual(pwd, "sandbox_pwd")
            return try WebDAVClient(serverURL: c.normalizedServerURLString, username: c.username, password: pwd, session: mockSession)
        }

        // Auto pull/push/metadata for Wenku8 book must make 0 HTTP requests and queue 0 dirty keys
        let before = MockWebDAVURLProtocol.totalRequestCount()
        let pull = await sync.pullBookStateIfEnabled(for: wkBook)
        XCTAssertNil(pull)
        sync.schedulePushBookState(for: wkBook, immediate: true)
        sync.syncBookMetadataIfEnabled(wkBook)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(MockWebDAVURLProtocol.totalRequestCount(), before)
        XCTAssertTrue(store.loadPendingSyncQueue().isEmpty)

        // Full sync must upload 0 books and sync 0 book states for Wenku8-only shelf
        let summary = try await sync.performFullSync()
        XCTAssertEqual(summary.uploadedBooks, 0)
        XCTAssertEqual(summary.syncedStates, 0)
    }

    // MARK: - Minimal ZIP Builder Helper for EPUB Test

    private func buildTestZip(entries: [(name: String, data: Data, deflate: Bool)]) -> Data {
        var out = Data()
        var centralDir = Data()

        func appendUInt16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8(v & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF))
        }
        func appendUInt32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8(v & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF))
            d.append(UInt8((v >> 16) & 0xFF))
            d.append(UInt8((v >> 24) & 0xFF))
        }

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let localOffset = UInt32(out.count)
            var payload = entry.data
            var method: UInt16 = 0
            if entry.deflate {
                let bufCount = max(entry.data.count * 2, 1024)
                var buf = Data(count: bufCount)
                let encoded = buf.withUnsafeMutableBytes { dstPtr in
                    entry.data.withUnsafeBytes { srcPtr in
                        compression_encode_buffer(
                            dstPtr.bindMemory(to: UInt8.self).baseAddress!, bufCount,
                            srcPtr.bindMemory(to: UInt8.self).baseAddress!, entry.data.count,
                            nil, COMPRESSION_ZLIB
                        )
                    }
                }
                if encoded > 0 {
                    buf.count = encoded
                    payload = buf
                    method = 8
                }
            }

            // Local file header
            appendUInt32(&out, 0x04034B50)
            appendUInt16(&out, 20)
            appendUInt16(&out, 0)
            appendUInt16(&out, method)
            appendUInt16(&out, 0)
            appendUInt16(&out, 0)
            appendUInt32(&out, 0) // crc ignored by reader
            appendUInt32(&out, UInt32(payload.count))
            appendUInt32(&out, UInt32(entry.data.count))
            appendUInt16(&out, UInt16(nameData.count))
            appendUInt16(&out, 0)
            out.append(nameData)
            out.append(payload)

            // Central directory entry
            appendUInt32(&centralDir, 0x02014B50)
            appendUInt16(&centralDir, 20)
            appendUInt16(&centralDir, 20)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, method)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt32(&centralDir, 0)
            appendUInt32(&centralDir, UInt32(payload.count))
            appendUInt32(&centralDir, UInt32(entry.data.count))
            appendUInt16(&centralDir, UInt16(nameData.count))
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt32(&centralDir, 0)
            appendUInt32(&centralDir, localOffset)
            centralDir.append(nameData)
        }

        let cdOffset = UInt32(out.count)
        out.append(centralDir)

        // EOCD
        appendUInt32(&out, 0x06054B50)
        appendUInt16(&out, 0)
        appendUInt16(&out, 0)
        appendUInt16(&out, UInt16(entries.count))
        appendUInt16(&out, UInt16(entries.count))
        appendUInt32(&out, UInt32(centralDir.count))
        appendUInt32(&out, cdOffset)
        appendUInt16(&out, 0)
        return out
    }
}

/// In-memory mock WebDAV server over URLProtocol for offline end-to-end sync verification.
private final class MockWebDAVURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var files: [String: Data] = [:]
    private static var dirs: Set<String> = ["/dav"]
    private static var requestCounts: [String: Int] = [:]
    private static var _simulateOffline: Bool = false

    static var simulateOffline: Bool {
        get { lock.withLock { _simulateOffline } }
        set { lock.withLock { _simulateOffline = newValue } }
    }

    static func reset() {
        lock.lock()
        files.removeAll()
        dirs = ["/dav"]
        requestCounts.removeAll()
        _simulateOffline = false
        lock.unlock()
    }

    static func totalRequestCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return requestCounts.values.reduce(0, +)
    }

    static func methodCount(_ method: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return requestCounts[method] ?? 0
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let method = request.httpMethod ?? "GET"
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }

        var bodyData = request.httpBody ?? Data()
        if bodyData.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            defer { buf.deallocate(); stream.close() }
            while stream.hasBytesAvailable {
                let n = stream.read(buf, maxLength: 4096)
                if n > 0 { bodyData.append(buf, count: n) } else { break }
            }
        }

        Self.lock.lock()
        defer { Self.lock.unlock() }
        Self.requestCounts[method, default: 0] += 1
        if Self._simulateOffline {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        var statusCode = 200
        var responseData = Data()

        switch method {
        case "MKCOL":
            if Self.dirs.contains(path) {
                statusCode = 405
            } else {
                Self.dirs.insert(path)
                statusCode = 201
            }
        case "PUT":
            Self.files[path] = bodyData
            statusCode = 201
        case "GET":
            if let d = Self.files[path] {
                statusCode = 200
                responseData = d
            } else {
                statusCode = 404
            }
        case "DELETE":
            Self.files.removeValue(forKey: path)
            statusCode = 204
        case "PROPFIND":
            let prefix = path + "/"
            var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
            xml += "<D:response><D:href>\(path)/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat></D:response>"
            for (fp, data) in Self.files where fp.hasPrefix(prefix) {
                let rest = String(fp.dropFirst(prefix.count))
                if !rest.contains("/") {
                    let encoded = fp.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fp
                    xml += "<D:response><D:href>\(encoded)</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(data.count)</D:getcontentlength></D:prop></D:propstat></D:response>"
                }
            }
            xml += "</D:multistatus>"
            statusCode = 207
            responseData = Data(xml.utf8)
        default:
            statusCode = 405
        }

        let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        if !responseData.isEmpty {
            client?.urlProtocol(self, didLoad: responseData)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class MockWenku8URLProtocol: URLProtocol {
    static var responses: [String: (Int, Data)] = [:]
    static var hitCount: Int = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.hitCount += 1
        let entry = Self.responses[url.absoluteString]
        let status = entry?.0 ?? 404
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        if let data = entry?.1 {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
