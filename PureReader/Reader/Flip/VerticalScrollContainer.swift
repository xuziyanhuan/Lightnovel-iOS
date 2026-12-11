#if canImport(UIKit)
import UIKit
import CoreText

/// High-framerate (120Hz ProMotion) continuous vertical-scroll container modeled after Qidian's 上下滚动 mode:
/// - Single-pass CoreText slicing (~460pt slices -> ~1ms rasterization per cell, well within 8.3ms 120fps budget)
/// - Background asynchronous pre-building of adjacent chapters so chapter boundaries never stutter
/// - Incremental `insertRows` instead of `reloadData` when appending chapters mid-scroll
/// - Opaque solid-theme rendering & throttled lock-free chrome/progress updates (zero UserDefaults JSON mid-scroll)
/// - Exact top-line CoreText character offset tracking so returning from another app never jumps upward
public final class VerticalScrollContainer: UIViewController, PageFlipContainer, UITableViewDataSource, UITableViewDelegate {
    public weak var flipDelegate: PageFlipContainerDelegate?

    public var bookTitleProvider: (() -> String)?
    public var cacheManagerProvider: (() -> ChapterCacheManager?)?
    public var bookmarkChecker: ((Int, NSRange) -> Bool)?
    public var onBackTapped: (() -> Void)?
    public var onIllustrationTapped: ((Int, Int, [String]) -> Void)?

    private struct IllustrationInfo {
        let aid: Int?
        let imageURL: String
        let imageIndex: Int
        let totalImages: Int
        let allImageURLs: [String]
    }

    /// A tight, single-pass CoreText slice (or inline illustration row) within a chapter.
    private struct ScrollSlice {
        let chapterIndex: Int
        let chapterTitle: String
        let range: NSRange
        let totalChapterLength: Int
        let ctFrame: CTFrame?
        let frameOriginHeight: CGFloat
        let canvasHeight: CGFloat
        var exactHeight: CGFloat
        let isLastSliceOfChapter: Bool
        let illustration: IllustrationInfo?
    }

    private let tableView = UITableView(frame: .zero, style: .plain)
    private let chromeView = PageChromeView()

    private var slices: [ScrollSlice] = []
    private var loadedChapterRange: ClosedRange<Int>?
    private var currentAnchorPage: PaginatedPage?
    private var lastReportedExactAnchor: (chapterIndex: Int, characterOffset: Int)?
    private var lastReportedChapterIndex: Int?
    private var lastChromeUpdateOffsetY: CGFloat = -.greatestFiniteMagnitude
    private var lastBookmarkedSliceKey: (Int, Int)?
    private var lastBookmarkedValue: Bool = false

    private var isAdjustingChapters = false
    private var isProgrammaticTapScroll = false

    // Background chapter slice pre-builder (eliminates main-thread CoreText spikes at chapter boundaries)
    private let sliceQueue = DispatchQueue(label: "com.purereader.verticalSlices", qos: .userInitiated)
    private let sliceLock = NSLock()
    private var precomputedSlices: [Int: [ScrollSlice]] = [:]
    private var inFlightPrefetch: Set<Int> = []
    private var sliceGeneration: Int = 0
    private var lastSliceSignature: String = ""

    public override func viewDidLoad() {
        super.viewDidLoad()
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.showsVerticalScrollIndicator = false
        tableView.estimatedRowHeight = 0
        tableView.estimatedSectionHeaderHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.contentInsetAdjustmentBehavior = .never
        tableView.dataSource = self
        tableView.delegate = self
        tableView.scrollsToTop = false
        tableView.register(VerticalSliceCell.self, forCellReuseIdentifier: VerticalSliceCell.reuseID)
        tableView.register(VerticalIllustrationCell.self, forCellReuseIdentifier: VerticalIllustrationCell.reuseID)
        view.addSubview(tableView)

        chromeView.onBackTapped = { [weak self] in
            self?.onBackTapped?()
        }
        view.addSubview(chromeView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let delegate = flipDelegate else { return }
        let settings = delegate.flipContainerCurrentSettings(self)
        let bgColor = settings.theme.makeBackgroundPatternColor()
        view.backgroundColor = bgColor

        let contentRect = ReaderLayoutMetrics.contentFrame(
            in: view.bounds,
            safeAreaInsets: view.safeAreaInsets,
            settings: settings
        )
        let targetTableFrame = CGRect(
            x: 0,
            y: contentRect.minY,
            width: view.bounds.width,
            height: max(80, view.bounds.height - contentRect.minY)
        )
        let targetInset = UIEdgeInsets(
            top: 0,
            left: 0,
            bottom: ReaderLayoutMetrics.bottomContentMargin(safeAreaInsets: view.safeAreaInsets),
            right: 0
        )

        // Only update tableView geometry when it genuinely changed; preserve exact contentOffset
        // so returning from another app never nudges or resets scroll position.
        let frameChanged = abs(tableView.frame.origin.y - targetTableFrame.origin.y) > 0.5
            || abs(tableView.frame.width - targetTableFrame.width) > 0.5
            || abs(tableView.frame.height - targetTableFrame.height) > 0.5
        let insetChanged = abs(tableView.contentInset.bottom - targetInset.bottom) > 0.5

        if frameChanged || insetChanged {
            let preservedOffset = tableView.contentOffset
            isAdjustingChapters = true
            if frameChanged {
                tableView.frame = targetTableFrame
            }
            if insetChanged {
                tableView.contentInset = targetInset
            }
            if !slices.isEmpty && preservedOffset.y > 0 {
                let maxY = max(0, tableView.contentSize.height + tableView.contentInset.bottom - tableView.bounds.height)
                tableView.setContentOffset(CGPoint(x: 0, y: min(maxY, preservedOffset.y)), animated: false)
            }
            isAdjustingChapters = false
        }

        chromeView.frame = view.bounds
        chromeView.setOpaqueHeaderBackground(true, color: bgColor)
        chromeView.updateLayout(
            horizontalMargin: settings.margin.horizontalInset,
            safeAreaInsets: view.safeAreaInsets
        )
    }

    /// Returns the exact `(chapterIndex, characterOffset)` of the topmost visible line on screen.
    public func currentExactAnchor() -> (chapterIndex: Int, characterOffset: Int)? {
        guard !slices.isEmpty else { return lastReportedExactAnchor }
        let probeY = max(0, tableView.contentOffset.y + 4)
        let probePoint = CGPoint(x: tableView.bounds.midX, y: probeY)
        guard let idxPath = tableView.indexPathForRow(at: probePoint), idxPath.row < slices.count else {
            return lastReportedExactAnchor
        }
        let slice = slices[idxPath.row]
        let rowRect = tableView.rectForRow(at: idxPath)
        let localY = max(0, probeY - rowRect.minY)
        let exactOffset = characterOffset(in: slice, atLocalY: localY)
        let anchor = (slice.chapterIndex, exactOffset)
        lastReportedExactAnchor = anchor
        return anchor
    }

    public func display(page: PaginatedPage, animated: Bool) {
        display(chapterIndex: page.chapterIndex, characterOffset: page.range.location, animated: animated)
    }

    /// Positions the vertical scroll view to the exact line containing `(chapterIndex, characterOffset)`.
    public func display(chapterIndex: Int, characterOffset: Int, animated: Bool) {
        guard let delegate = flipDelegate, let cache = cacheManagerProvider?() else { return }
        guard cache.chapterCount > 0 else { return }
        let settings = delegate.flipContainerCurrentSettings(self)
        let bgColor = settings.theme.makeBackgroundPatternColor()
        view.backgroundColor = bgColor
        chromeView.setOpaqueHeaderBackground(true, color: bgColor)
        view.layoutIfNeeded()

        let contentWidth = max(80, floor(view.bounds.width - settings.margin.horizontalInset * 2))
        invalidatePrecomputedSlicesIfNeeded(contentWidth: contentWidth, settings: settings)

        let safeChapter = max(0, min(chapterIndex, cache.chapterCount - 1))
        currentAnchorPage = cache.page(chapterIndex: safeChapter, characterOffset: characterOffset)
        lastReportedExactAnchor = (safeChapter, characterOffset)
        lastReportedChapterIndex = safeChapter
        lastChromeUpdateOffsetY = -.greatestFiniteMagnitude
        lastBookmarkedSliceKey = nil

        let startCh = max(0, safeChapter - 1)
        let endCh = min(cache.chapterCount - 1, safeChapter + 1)

        var rebuilt: [ScrollSlice] = []
        var targetSliceIndex = 0
        var targetLocalY: CGFloat = 0

        for chIdx in startCh...endCh {
            let chSlices = obtainSlices(forChapter: chIdx, cache: cache, settings: settings, contentWidth: contentWidth)
            if chIdx == safeChapter {
                var localIdx = 0
                for (i, sl) in chSlices.enumerated() {
                    if characterOffset >= sl.range.location && characterOffset < sl.range.location + max(1, sl.range.length) {
                        localIdx = i
                        break
                    }
                    if i == chSlices.count - 1 && characterOffset >= sl.range.location {
                        localIdx = i
                    }
                }
                targetSliceIndex = rebuilt.count + localIdx
                if localIdx < chSlices.count {
                    targetLocalY = localY(in: chSlices[localIdx], forCharacterOffset: characterOffset)
                }
            }
            rebuilt.append(contentsOf: chSlices)
        }

        isAdjustingChapters = true
        slices = rebuilt
        loadedChapterRange = startCh...endCh
        tableView.reloadData()
        tableView.layoutIfNeeded()

        if targetSliceIndex < slices.count {
            let rowRect = tableView.rectForRow(at: IndexPath(row: targetSliceIndex, section: 0))
            let maxY = max(0, tableView.contentSize.height + tableView.contentInset.bottom - tableView.bounds.height)
            let desiredY = max(0, min(maxY, rowRect.minY + targetLocalY))
            tableView.setContentOffset(CGPoint(x: 0, y: desiredY), animated: animated)
        }
        isAdjustingChapters = false

        if targetSliceIndex < slices.count {
            refreshChrome(for: slices[targetSliceIndex], exactOffset: characterOffset, settings: settings)
        }

        // Pre-build next/previous boundary chapters off the main thread immediately
        prefetchAdjacentChapters(around: startCh...endCh, cache: cache, settings: settings, contentWidth: contentWidth)
    }

    public func goToNextPage(animated: Bool) {
        let maxY = max(0, tableView.contentSize.height + tableView.contentInset.bottom - tableView.bounds.height)
        let targetY = min(maxY, tableView.contentOffset.y + tableView.bounds.height * 0.85)
        isProgrammaticTapScroll = true
        tableView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
        if !animated {
            isProgrammaticTapScroll = false
            commitSettledPosition()
        }
    }

    public func goToPreviousPage(animated: Bool) {
        let targetY = max(0, tableView.contentOffset.y - tableView.bounds.height * 0.85)
        isProgrammaticTapScroll = true
        tableView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
        if !animated {
            isProgrammaticTapScroll = false
            commitSettledPosition()
        }
    }

    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        false
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        isProgrammaticTapScroll = false
        commitSettledPosition()
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        commitSettledPosition()
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            commitSettledPosition()
        }
    }

    public func reloadCurrentAppearance() {
        lastBookmarkedSliceKey = nil
        if let exact = currentExactAnchor() {
            display(chapterIndex: exact.chapterIndex, characterOffset: exact.characterOffset, animated: false)
        } else if let page = currentAnchorPage {
            display(page: page, animated: false)
        }
    }

    // MARK: - Line-Exact CoreText Coordinate Mapping

    private func characterOffset(in slice: ScrollSlice, atLocalY localY: CGFloat) -> Int {
        guard let ctFrame = slice.ctFrame else { return slice.range.location }
        let lines = CTFrameGetLines(ctFrame) as! [CTLine]
        guard !lines.isEmpty else { return slice.range.location }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(ctFrame, CFRange(location: 0, length: lines.count), &origins)

        for i in 0..<lines.count {
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            CTLineGetTypographicBounds(lines[i], &ascent, &descent, &leading)
            let lineBottomUIKit = slice.frameOriginHeight - (origins[i].y - descent)
            if lineBottomUIKit >= localY + 2 {
                return CTLineGetStringRange(lines[i]).location
            }
        }
        return CTLineGetStringRange(lines.last!).location
    }

    private func localY(in slice: ScrollSlice, forCharacterOffset targetOffset: Int) -> CGFloat {
        guard targetOffset > slice.range.location, let ctFrame = slice.ctFrame else { return 0 }
        let lines = CTFrameGetLines(ctFrame) as! [CTLine]
        guard !lines.isEmpty else { return 0 }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(ctFrame, CFRange(location: 0, length: lines.count), &origins)

        for i in 0..<lines.count {
            let lineRange = CTLineGetStringRange(lines[i])
            if targetOffset >= lineRange.location && targetOffset < lineRange.location + max(1, lineRange.length) {
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                CTLineGetTypographicBounds(lines[i], &ascent, &descent, &leading)
                let lineTopUIKit = slice.frameOriginHeight - (origins[i].y + ascent)
                return max(0, floor(lineTopUIKit))
            }
        }
        return 0
    }

    // MARK: - Single-Pass CoreText Slicing & Background Prefetch

    private func invalidatePrecomputedSlicesIfNeeded(contentWidth: CGFloat, settings: ReaderSettings) {
        let sig = "\(Int(contentWidth.rounded()))|\(settings.layoutSignature)|\(settings.themeID.rawValue)"
        if sig != lastSliceSignature {
            lastSliceSignature = sig
            sliceLock.lock()
            sliceGeneration += 1
            precomputedSlices.removeAll()
            inFlightPrefetch.removeAll()
            sliceLock.unlock()
        }
    }

    private func obtainSlices(
        forChapter chapterIndex: Int,
        cache: ChapterCacheManager,
        settings: ReaderSettings,
        contentWidth: CGFloat
    ) -> [ScrollSlice] {
        sliceLock.lock()
        if let cached = precomputedSlices[chapterIndex] {
            sliceLock.unlock()
            return cached
        }
        let gen = sliceGeneration
        sliceLock.unlock()

        let built = Self.buildSlicesStatic(
            forChapter: chapterIndex,
            dataSource: cache.dataSource,
            settings: settings,
            contentWidth: contentWidth
        )

        sliceLock.lock()
        if sliceGeneration == gen {
            precomputedSlices[chapterIndex] = built
        }
        sliceLock.unlock()
        return built
    }

    private func prefetchAdjacentChapters(
        around range: ClosedRange<Int>,
        cache: ChapterCacheManager,
        settings: ReaderSettings,
        contentWidth: CGFloat
    ) {
        let candidates = [range.upperBound + 1, range.upperBound + 2, range.lowerBound - 1]
            .filter { $0 >= 0 && $0 < cache.chapterCount }
        guard !candidates.isEmpty else { return }

        sliceLock.lock()
        let gen = sliceGeneration
        let toBuild = candidates.filter { precomputedSlices[$0] == nil && !inFlightPrefetch.contains($0) }
        for idx in toBuild { inFlightPrefetch.insert(idx) }
        // Trim distant precomputed chapters to keep memory tight
        if precomputedSlices.count > 10 {
            for key in Array(precomputedSlices.keys) where key < range.lowerBound - 2 || key > range.upperBound + 3 {
                precomputedSlices.removeValue(forKey: key)
            }
        }
        sliceLock.unlock()

        guard !toBuild.isEmpty else { return }
        let dataSource = cache.dataSource

        sliceQueue.async { [weak self] in
            guard let self else { return }
            for chIdx in toBuild {
                self.sliceLock.lock()
                let valid = (self.sliceGeneration == gen && self.precomputedSlices[chIdx] == nil)
                self.sliceLock.unlock()
                if !valid { continue }

                let built = Self.buildSlicesStatic(
                    forChapter: chIdx,
                    dataSource: dataSource,
                    settings: settings,
                    contentWidth: contentWidth
                )

                self.sliceLock.lock()
                self.inFlightPrefetch.remove(chIdx)
                if self.sliceGeneration == gen {
                    self.precomputedSlices[chIdx] = built
                }
                self.sliceLock.unlock()
            }
        }
    }

    /// Thread-safe, single-pass CoreText slicer (1 `CTFramesetterCreateFrame` per slice instead of 3).
    /// Produces ~460pt slices so each cell entering the viewport rasterizes in ~1ms (120fps-friendly).
    private static func buildSlicesStatic(
        forChapter chapterIndex: Int,
        dataSource: BookDataSource,
        settings: ReaderSettings,
        contentWidth: CGFloat
    ) -> [ScrollSlice] {
        guard chapterIndex >= 0, chapterIndex < dataSource.chapters.count else { return [] }
        let content = dataSource.loadChapterContent(at: chapterIndex)
        let attributed = CoreTextLayouter.buildAttributedString(for: content, settings: settings)
        let totalLen = attributed.length
        let hasIllustrations = !content.imageURLs.isEmpty
        guard totalLen > 0 || hasIllustrations else { return [] }
        let effectiveChapterLen = max(1, totalLen + content.imageURLs.count)
        let wenkuAid = (dataSource as? Wenku8BookDataSource)?.aid

        let nsText = attributed.string as NSString
        let maxSliceHeight: CGFloat = 460
        let framePath = CGPath(rect: CGRect(x: 0, y: 0, width: contentWidth, height: maxSliceHeight), transform: nil)
        let bridgeHeight = max(180, settings.fontSize * 8)
        let bridgePath = CGPath(rect: CGRect(x: 0, y: 0, width: contentWidth, height: bridgeHeight), transform: nil)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let paragraphSpacing = settings.fontSize * settings.lineSpacing.paragraphSpacingFactor
        let defaultLinePitch = settings.fontSize * settings.lineSpacing.lineHeightMultiple

        struct RawSlice {
            let range: NSRange
            let ctFrame: CTFrame
            let firstBaselineUIKit: CGFloat
            let lastBaselineUIKit: CGFloat
            let lastLineLocation: Int
            let lastDescent: CGFloat
            let endsWithNewline: Bool
        }

        var rawSlices: [RawSlice] = []
        rawSlices.reserveCapacity(max(4, totalLen / 350))
        var offset = 0

        while offset < totalLen {
            let ctFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: offset, length: 0), framePath, nil)
            let visible = CTFrameGetVisibleStringRange(ctFrame)
            if visible.length <= 0 { break }

            let lines = CTFrameGetLines(ctFrame) as! [CTLine]
            guard !lines.isEmpty else { break }

            var origins = [CGPoint](repeating: .zero, count: lines.count)
            CTFrameGetLineOrigins(ctFrame, CFRange(location: 0, length: lines.count), &origins)

            let lastLine = lines[lines.count - 1]
            var lastAscent: CGFloat = 0
            var lastDescent: CGFloat = 0
            var lastLeading: CGFloat = 0
            CTLineGetTypographicBounds(lastLine, &lastAscent, &lastDescent, &lastLeading)

            let firstBaselineUIKit = maxSliceHeight - origins[0].y
            let lastBaselineUIKit = maxSliceHeight - origins[lines.count - 1].y
            let lastLineLocation = CTLineGetStringRange(lastLine).location
            let nextOffset = visible.location + visible.length
            let endsWithNewline = (nextOffset > 0 && nsText.character(at: nextOffset - 1) == 0x0A)

            rawSlices.append(RawSlice(
                range: NSRange(location: visible.location, length: visible.length),
                ctFrame: ctFrame,
                firstBaselineUIKit: firstBaselineUIKit,
                lastBaselineUIKit: lastBaselineUIKit,
                lastLineLocation: lastLineLocation,
                lastDescent: lastDescent,
                endsWithNewline: endsWithNewline
            ))
            offset = nextOffset
        }

        var result: [ScrollSlice] = []
        result.reserveCapacity(rawSlices.count + content.imageURLs.count)

        for i in 0..<rawSlices.count {
            let raw = rawSlices[i]
            let isLastTextSlice = (i == rawSlices.count - 1)
            let isLastInChapter = isLastTextSlice && !hasIllustrations
            let defaultCanvasHeight = min(maxSliceHeight, ceil(raw.lastBaselineUIKit + raw.lastDescent) + 2)

            let exactHeight: CGFloat
            let canvasHeight: CGFloat

            if isLastTextSlice {
                canvasHeight = defaultCanvasHeight
                exactHeight = hasIllustrations ? (canvasHeight + 12) : (canvasHeight + settings.fontSize * 1.8)
            } else {
                // Measure CoreText's exact baseline-to-baseline delta across the boundary between
                // slice[i]'s last line and slice[i+1]'s first line. This avoids both:
                // 1) polluting line pitch with a preceding paragraph gap when slice[i] ends on line 1 of a paragraph
                // 2) underestimating slice[i+1]'s first-line top leading from `lineHeightMultiple`.
                let next = rawSlices[i + 1]
                let bridgeFrame = CTFramesetterCreateFrame(
                    framesetter,
                    CFRange(location: raw.lastLineLocation, length: 0),
                    bridgePath,
                    nil
                )
                let bridgeLines = CTFrameGetLines(bridgeFrame) as! [CTLine]
                let exactTargetDelta: CGFloat
                if bridgeLines.count >= 2 {
                    var bridgeOrigins = [CGPoint](repeating: .zero, count: 2)
                    CTFrameGetLineOrigins(bridgeFrame, CFRange(location: 0, length: 2), &bridgeOrigins)
                    exactTargetDelta = max(1, bridgeOrigins[0].y - bridgeOrigins[1].y)
                } else {
                    exactTargetDelta = defaultLinePitch + (raw.endsWithNewline ? paragraphSpacing : 0)
                }

                let idealHeight = raw.lastBaselineUIKit + exactTargetDelta - next.firstBaselineUIKit
                exactHeight = max(1, (idealHeight * 2).rounded() / 2)
                canvasHeight = min(maxSliceHeight, min(exactHeight, defaultCanvasHeight))
            }

            result.append(ScrollSlice(
                chapterIndex: chapterIndex,
                chapterTitle: content.title,
                range: raw.range,
                totalChapterLength: effectiveChapterLen,
                ctFrame: raw.ctFrame,
                frameOriginHeight: maxSliceHeight,
                canvasHeight: canvasHeight,
                exactHeight: exactHeight,
                isLastSliceOfChapter: isLastInChapter,
                illustration: nil
            ))
        }

        if hasIllustrations {
            let totalImages = content.imageURLs.count
            for (imgIdx, urlString) in content.imageURLs.enumerated() {
                let isLastRow = (imgIdx == totalImages - 1)
                let cachedSize = Wenku8IllustrationLoader.shared.cachedImage(aid: wenkuAid, urlString: urlString)?.size
                let rowHeight = Self.illustrationRowHeight(
                    forImageSize: cachedSize,
                    contentWidth: contentWidth,
                    isLastInChapter: isLastRow,
                    fontSize: settings.fontSize
                )
                let info = IllustrationInfo(
                    aid: wenkuAid,
                    imageURL: urlString,
                    imageIndex: imgIdx,
                    totalImages: totalImages,
                    allImageURLs: content.imageURLs
                )
                result.append(ScrollSlice(
                    chapterIndex: chapterIndex,
                    chapterTitle: content.title,
                    range: NSRange(location: totalLen + imgIdx, length: 1),
                    totalChapterLength: effectiveChapterLen,
                    ctFrame: nil,
                    frameOriginHeight: 0,
                    canvasHeight: rowHeight,
                    exactHeight: rowHeight,
                    isLastSliceOfChapter: isLastRow,
                    illustration: info
                ))
            }
        }
        return result
    }

    private static func illustrationRowHeight(
        forImageSize size: CGSize?,
        contentWidth: CGFloat,
        isLastInChapter: Bool,
        fontSize: CGFloat
    ) -> CGFloat {
        let imageHeight: CGFloat
        if let size, size.width > 1, size.height > 1 {
            let natural = contentWidth * (size.height / size.width)
            imageHeight = max(140, min(contentWidth * 2.2, ceil(natural)))
        } else {
            imageHeight = min(460, ceil(contentWidth * 1.32))
        }
        let footerAndPadding: CGFloat = 46 // 8pt top + 6pt gap + 24pt caption/button + 8pt bottom
        let chapterTail: CGFloat = isLastInChapter ? (fontSize * 1.4) : 4
        return imageHeight + footerAndPadding + chapterTail
    }

    // MARK: - Gestures

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard let delegate = flipDelegate else { return }
        let point = gesture.location(in: view)
        if point.y < tableView.frame.minY { return }
        if view.hitTest(point, with: nil) is UIControl { return }

        let settings = delegate.flipContainerCurrentSettings(self)
        switch ReaderTapZone.classify(point: point, in: view.bounds, settings: settings) {
        case .menu: delegate.flipContainerDidTapCenterMenu(self)
        case .previous: goToPreviousPage(animated: true)
        case .next: goToNextPage(animated: true)
        }
    }

    // MARK: - UITableViewDataSource & Delegate

    public func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        slices.count
    }

    public func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        slices[indexPath.row].exactHeight
    }

    public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let slice = slices[indexPath.row]
        let settings = flipDelegate?.flipContainerCurrentSettings(self) ?? .default

        if let illus = slice.illustration {
            let cell = tableView.dequeueReusableCell(withIdentifier: VerticalIllustrationCell.reuseID, for: indexPath) as! VerticalIllustrationCell
            cell.configure(
                aid: illus.aid,
                urlString: illus.imageURL,
                imageIndex: illus.imageIndex,
                totalImages: illus.totalImages,
                horizontalMargin: settings.margin.horizontalInset,
                isLastInChapter: slice.isLastSliceOfChapter,
                fontSize: settings.fontSize,
                theme: settings.theme,
                onZoomTapped: { [weak self] in
                    self?.onIllustrationTapped?(slice.chapterIndex, illus.imageIndex, illus.allImageURLs)
                },
                onImageLoaded: { [weak self] loadedURL, imageSize in
                    self?.updateIllustrationHeightIfNeeded(
                        chapterIndex: slice.chapterIndex,
                        urlString: loadedURL,
                        imageSize: imageSize
                    )
                }
            )
            return cell
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: VerticalSliceCell.reuseID, for: indexPath) as! VerticalSliceCell
        cell.configure(
            ctFrame: slice.ctFrame,
            frameOriginHeight: slice.frameOriginHeight,
            canvasHeight: slice.canvasHeight,
            horizontalMargin: settings.margin.horizontalInset,
            theme: settings.theme
        )
        return cell
    }

    private func updateIllustrationHeightIfNeeded(chapterIndex: Int, urlString: String, imageSize: CGSize) {
        guard let delegate = flipDelegate else { return }
        let settings = delegate.flipContainerCurrentSettings(self)
        let contentWidth = max(80, floor(view.bounds.width - settings.margin.horizontalInset * 2))

        // Update precomputed cache so scrolling back later already uses the exact height
        sliceLock.lock()
        if var cached = precomputedSlices[chapterIndex] {
            for idx in 0..<cached.count where cached[idx].illustration?.imageURL == urlString {
                let newH = Self.illustrationRowHeight(
                    forImageSize: imageSize,
                    contentWidth: contentWidth,
                    isLastInChapter: cached[idx].isLastSliceOfChapter,
                    fontSize: settings.fontSize
                )
                cached[idx].exactHeight = newH
            }
            precomputedSlices[chapterIndex] = cached
        }
        sliceLock.unlock()

        guard let row = slices.firstIndex(where: { $0.chapterIndex == chapterIndex && $0.illustration?.imageURL == urlString }) else {
            return
        }
        let newHeight = Self.illustrationRowHeight(
            forImageSize: imageSize,
            contentWidth: contentWidth,
            isLastInChapter: slices[row].isLastSliceOfChapter,
            fontSize: settings.fontSize
        )
        let oldHeight = slices[row].exactHeight
        let delta = newHeight - oldHeight
        guard abs(delta) > 1.0 else { return }

        let rowRect = tableView.rectForRow(at: IndexPath(row: row, section: 0))
        let isAboveViewport = rowRect.maxY <= tableView.contentOffset.y + 4

        isAdjustingChapters = true
        slices[row].exactHeight = newHeight
        UIView.performWithoutAnimation {
            tableView.beginUpdates()
            tableView.endUpdates()
            if isAboveViewport {
                let adjustedY = max(0, tableView.contentOffset.y + delta)
                tableView.setContentOffset(CGPoint(x: 0, y: adjustedY), animated: false)
            }
        }
        isAdjustingChapters = false
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isAdjustingChapters, !slices.isEmpty, let cache = cacheManagerProvider?() else { return }
        let settings = flipDelegate?.flipContainerCurrentSettings(self) ?? .default

        // Throttle chrome/line-offset updates to once per ~18pt of scroll movement (keeps 120Hz scroll feather-light)
        let offsetY = scrollView.contentOffset.y
        if abs(offsetY - lastChromeUpdateOffsetY) >= 18 {
            lastChromeUpdateOffsetY = offsetY
            let probeY = max(0, offsetY + 4)
            let probePoint = CGPoint(x: tableView.bounds.midX, y: probeY)
            if let idxPath = tableView.indexPathForRow(at: probePoint), idxPath.row < slices.count {
                let slice = slices[idxPath.row]
                let rowRect = tableView.rectForRow(at: idxPath)
                let exactOffset = characterOffset(in: slice, atLocalY: max(0, probeY - rowRect.minY))
                lastReportedExactAnchor = (slice.chapterIndex, exactOffset)
                refreshChrome(for: slice, exactOffset: exactOffset, settings: settings)

                // Notify delegate immediately only on chapter boundary crossing; fine progress is persisted when scroll settles
                if lastReportedChapterIndex != slice.chapterIndex {
                    lastReportedChapterIndex = slice.chapterIndex
                    if let mappedPage = cache.page(chapterIndex: slice.chapterIndex, characterOffset: exactOffset) {
                        currentAnchorPage = mappedPage
                        flipDelegate?.flipContainer(self, didDisplayPage: mappedPage)
                    }
                }
            }
        }

        // Only expand adjacent chapters during active foreground user/tap scrolling (never during background/resume layout jitter)
        guard UIApplication.shared.applicationState == .active,
              (scrollView.isDragging || scrollView.isDecelerating || scrollView.isTracking || isProgrammaticTapScroll) else { return }
        guard let range = loadedChapterRange else { return }

        let contentWidth = max(80, floor(view.bounds.width - settings.margin.horizontalInset * 2))

        // Append next chapter seamlessly WITHOUT reloadData() (zero visible-cell teardown!)
        let distanceToBottom = scrollView.contentSize.height - (offsetY + scrollView.bounds.height)
        if distanceToBottom < scrollView.bounds.height * 1.4, range.upperBound + 1 < cache.chapterCount {
            let nextCh = range.upperBound + 1
            let more = obtainSlices(forChapter: nextCh, cache: cache, settings: settings, contentWidth: contentWidth)
            if !more.isEmpty {
                isAdjustingChapters = true
                let startRow = slices.count
                slices.append(contentsOf: more)
                let newRange = range.lowerBound...nextCh
                loadedChapterRange = newRange
                let indexPaths = (startRow..<(startRow + more.count)).map { IndexPath(row: $0, section: 0) }
                UIView.performWithoutAnimation {
                    tableView.insertRows(at: indexPaths, with: .none)
                }
                isAdjustingChapters = false
                prefetchAdjacentChapters(around: newRange, cache: cache, settings: settings, contentWidth: contentWidth)
            }
        }

        // Prepend previous chapter seamlessly without jumping scroll offset
        if offsetY < scrollView.bounds.height * 0.7, range.lowerBound > 0 {
            let prevCh = range.lowerBound - 1
            let prevSlices = obtainSlices(forChapter: prevCh, cache: cache, settings: settings, contentWidth: contentWidth)
            if !prevSlices.isEmpty {
                isAdjustingChapters = true
                let addedHeight = prevSlices.reduce(CGFloat(0)) { $0 + $1.exactHeight }
                slices.insert(contentsOf: prevSlices, at: 0)
                let newRange = prevCh...range.upperBound
                loadedChapterRange = newRange
                let oldOffset = tableView.contentOffset
                tableView.reloadData()
                tableView.setContentOffset(CGPoint(x: oldOffset.x, y: oldOffset.y + addedHeight), animated: false)
                isAdjustingChapters = false
                prefetchAdjacentChapters(around: newRange, cache: cache, settings: settings, contentWidth: contentWidth)
            }
        }
    }

    private func commitSettledPosition() {
        guard !isAdjustingChapters, !slices.isEmpty, let cache = cacheManagerProvider?() else { return }
        let settings = flipDelegate?.flipContainerCurrentSettings(self) ?? .default
        let probeY = max(0, tableView.contentOffset.y + 4)
        let probePoint = CGPoint(x: tableView.bounds.midX, y: probeY)
        guard let idxPath = tableView.indexPathForRow(at: probePoint), idxPath.row < slices.count else { return }

        let slice = slices[idxPath.row]
        let rowRect = tableView.rectForRow(at: idxPath)
        let exactOffset = characterOffset(in: slice, atLocalY: max(0, probeY - rowRect.minY))
        lastReportedExactAnchor = (slice.chapterIndex, exactOffset)
        lastReportedChapterIndex = slice.chapterIndex
        lastChromeUpdateOffsetY = tableView.contentOffset.y
        refreshChrome(for: slice, exactOffset: exactOffset, settings: settings)

        if let mappedPage = cache.page(chapterIndex: slice.chapterIndex, characterOffset: exactOffset) {
            currentAnchorPage = mappedPage
            flipDelegate?.flipContainer(self, didDisplayPage: mappedPage)
        }
    }

    private func refreshChrome(for slice: ScrollSlice, exactOffset: Int, settings: ReaderSettings) {
        guard let cache = cacheManagerProvider?() else { return }
        // Lock-free O(1) progress calculation (never triggers chapter pagination during scroll!)
        let overall = cache.overallProgress(
            chapterIndex: slice.chapterIndex,
            characterOffset: exactOffset,
            chapterLength: slice.totalChapterLength
        )

        let sliceKey = (slice.chapterIndex, slice.range.location)
        let bookmarked: Bool
        if let lastKey = lastBookmarkedSliceKey, lastKey.0 == sliceKey.0, lastKey.1 == sliceKey.1 {
            bookmarked = lastBookmarkedValue
        } else {
            bookmarked = bookmarkChecker?(slice.chapterIndex, slice.range) ?? false
            lastBookmarkedSliceKey = sliceKey
            lastBookmarkedValue = bookmarked
        }

        chromeView.configure(
            bookTitle: bookTitleProvider?() ?? "",
            chapterTitle: slice.chapterTitle,
            isFirstPageOfChapter: exactOffset == 0,
            overallProgress: overall,
            isBookmarked: bookmarked,
            theme: settings.theme
        )
    }
}

private final class VerticalSliceCell: UITableViewCell {
    static let reuseID = "VerticalSliceCell"

    private let canvasView = CoreTextPageCanvasView()
    private var horizontalMargin: CGFloat = 20
    private var canvasHeight: CGFloat = 0
    private var appliedThemeID: ReaderThemeID?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        contentView.addSubview(canvasView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        ctFrame: CTFrame?,
        frameOriginHeight: CGFloat,
        canvasHeight: CGFloat,
        horizontalMargin: CGFloat,
        theme: ReaderTheme
    ) {
        self.horizontalMargin = horizontalMargin
        self.canvasHeight = canvasHeight

        if appliedThemeID != theme.id {
            appliedThemeID = theme.id
            if theme.texture == .none {
                let bg = theme.backgroundColor
                isOpaque = true
                backgroundColor = bg
                contentView.isOpaque = true
                contentView.backgroundColor = bg
            } else {
                isOpaque = false
                backgroundColor = .clear
                contentView.isOpaque = false
                contentView.backgroundColor = .clear
            }
        }

        canvasView.configure(ctFrame: ctFrame, frameOriginHeight: frameOriginHeight, theme: theme)

        let width = contentView.bounds.width
        if width > 0 {
            let targetFrame = CGRect(
                x: horizontalMargin,
                y: 0,
                width: max(80, width - horizontalMargin * 2),
                height: canvasHeight
            )
            if canvasView.frame != targetFrame {
                canvasView.frame = targetFrame
            }
        } else {
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let targetFrame = CGRect(
            x: horizontalMargin,
            y: 0,
            width: max(80, contentView.bounds.width - horizontalMargin * 2),
            height: canvasHeight
        )
        if canvasView.frame != targetFrame {
            canvasView.frame = targetFrame
        }
    }
}

private final class VerticalIllustrationCell: UITableViewCell {
    static let reuseID = "VerticalIllustrationCell"

    private let cardView = UIView()
    private let illustrationView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let statusLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private let captionLabel = UILabel()
    private let zoomButton = UIButton(type: .system)

    private var horizontalMargin: CGFloat = 20
    private var isLastInChapter: Bool = false
    private var fontSize: CGFloat = 19
    private var appliedThemeID: ReaderThemeID?

    private var boundURLString: String?
    private var boundAid: Int?
    private var onZoomTapped: (() -> Void)?
    private var onImageLoaded: ((String, CGSize) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        contentView.backgroundColor = .clear

        cardView.layer.cornerRadius = 8
        cardView.clipsToBounds = true
        contentView.addSubview(cardView)

        illustrationView.contentMode = .scaleAspectFit
        illustrationView.clipsToBounds = true
        cardView.addSubview(illustrationView)

        spinner.hidesWhenStopped = true
        cardView.addSubview(spinner)

        statusLabel.font = UIFont.systemFont(ofSize: 12, weight: .regular)
        statusLabel.textAlignment = .center
        statusLabel.isHidden = true
        cardView.addSubview(statusLabel)

        var retryCfg = UIButton.Configuration.tinted()
        retryCfg.title = "插图加载失败，点击重试"
        retryCfg.image = UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        retryCfg.imagePadding = 5
        retryCfg.cornerStyle = .capsule
        retryButton.configuration = retryCfg
        retryButton.isHidden = true
        retryButton.addTarget(self, action: #selector(handleRetry), for: .touchUpInside)
        cardView.addSubview(retryButton)

        captionLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        contentView.addSubview(captionLabel)

        var zoomCfg = UIButton.Configuration.plain()
        zoomCfg.title = "全屏 / 保存"
        zoomCfg.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        zoomCfg.imagePadding = 4
        zoomCfg.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 4)
        zoomCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12, weight: .medium)
            return out
        }
        zoomButton.configuration = zoomCfg
        zoomButton.addTarget(self, action: #selector(handleZoom), for: .touchUpInside)
        contentView.addSubview(zoomButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        boundURLString = nil
        boundAid = nil
        onZoomTapped = nil
        onImageLoaded = nil
        illustrationView.image = nil
        spinner.stopAnimating()
        statusLabel.isHidden = true
        retryButton.isHidden = true
    }

    func configure(
        aid: Int?,
        urlString: String,
        imageIndex: Int,
        totalImages: Int,
        horizontalMargin: CGFloat,
        isLastInChapter: Bool,
        fontSize: CGFloat,
        theme: ReaderTheme,
        onZoomTapped: @escaping () -> Void,
        onImageLoaded: @escaping (String, CGSize) -> Void
    ) {
        self.horizontalMargin = horizontalMargin
        self.isLastInChapter = isLastInChapter
        self.fontSize = fontSize
        self.boundAid = aid
        self.onZoomTapped = onZoomTapped
        self.onImageLoaded = onImageLoaded

        if appliedThemeID != theme.id {
            appliedThemeID = theme.id
            if theme.texture == .none {
                let bg = theme.backgroundColor
                isOpaque = true
                backgroundColor = bg
                contentView.isOpaque = true
                contentView.backgroundColor = bg
            } else {
                isOpaque = false
                backgroundColor = .clear
                contentView.isOpaque = false
                contentView.backgroundColor = .clear
            }
            cardView.backgroundColor = theme.secondaryTextColor.withAlphaComponent(0.08)
            spinner.color = theme.secondaryTextColor
            statusLabel.textColor = theme.secondaryTextColor
            captionLabel.textColor = theme.secondaryTextColor
            var zoomCfg = zoomButton.configuration
            zoomCfg?.baseForegroundColor = theme.secondaryTextColor
            zoomButton.configuration = zoomCfg
            var retryCfg = retryButton.configuration
            retryCfg?.baseForegroundColor = theme.textColor
            retryCfg?.baseBackgroundColor = theme.secondaryTextColor.withAlphaComponent(0.18)
            retryButton.configuration = retryCfg
        }

        captionLabel.text = "插图 \(imageIndex + 1) / \(totalImages)"
        statusLabel.text = "正在加载插图 \(imageIndex + 1) / \(totalImages)…"

        if boundURLString != urlString || illustrationView.image == nil {
            boundURLString = urlString
            loadImage(aid: aid, urlString: urlString)
        }
        setNeedsLayout()
    }

    private func loadImage(aid: Int?, urlString: String) {
        if let cached = Wenku8IllustrationLoader.shared.cachedImage(aid: aid, urlString: urlString) {
            spinner.stopAnimating()
            statusLabel.isHidden = true
            retryButton.isHidden = true
            illustrationView.image = cached
            cardView.backgroundColor = .clear
            return
        }

        illustrationView.image = nil
        retryButton.isHidden = true
        statusLabel.isHidden = false
        spinner.startAnimating()

        Task { [weak self] in
            do {
                let image = try await Wenku8IllustrationLoader.shared.loadImage(aid: aid, urlString: urlString)
                await MainActor.run {
                    guard let self, self.boundURLString == urlString else { return }
                    self.spinner.stopAnimating()
                    self.statusLabel.isHidden = true
                    self.retryButton.isHidden = true
                    self.cardView.backgroundColor = .clear
                    self.illustrationView.image = image
                    self.onImageLoaded?(urlString, image.size)
                }
            } catch {
                await MainActor.run {
                    guard let self, self.boundURLString == urlString else { return }
                    self.spinner.stopAnimating()
                    self.statusLabel.isHidden = true
                    self.retryButton.isHidden = false
                }
            }
        }
    }

    @objc private func handleRetry() {
        guard let urlString = boundURLString else { return }
        loadImage(aid: boundAid, urlString: urlString)
    }

    @objc private func handleZoom() {
        onZoomTapped?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let totalW = contentView.bounds.width
        let totalH = contentView.bounds.height
        let contentW = max(80, totalW - horizontalMargin * 2)
        let chapterTail: CGFloat = isLastInChapter ? (fontSize * 1.4) : 4
        let footerH: CGFloat = 24
        let topPad: CGFloat = 8
        let gap: CGFloat = 6
        let bottomPad: CGFloat = 8
        let cardH = max(80, totalH - topPad - gap - footerH - bottomPad - chapterTail)

        cardView.frame = CGRect(x: horizontalMargin, y: topPad, width: contentW, height: cardH)
        illustrationView.frame = cardView.bounds
        spinner.center = CGPoint(x: cardView.bounds.midX, y: cardView.bounds.midY - 12)
        statusLabel.frame = CGRect(x: 16, y: spinner.frame.maxY + 8, width: max(40, cardView.bounds.width - 32), height: 18)

        retryButton.sizeToFit()
        let rw = min(cardView.bounds.width - 16, retryButton.bounds.width)
        let rh = max(36, retryButton.bounds.height)
        retryButton.frame = CGRect(
            x: (cardView.bounds.width - rw) / 2,
            y: (cardView.bounds.height - rh) / 2,
            width: rw,
            height: rh
        )

        let footerY = cardView.frame.maxY + gap
        zoomButton.sizeToFit()
        let zw = min(contentW * 0.6, zoomButton.bounds.width)
        zoomButton.frame = CGRect(x: horizontalMargin + contentW - zw, y: footerY, width: zw, height: footerH)
        captionLabel.frame = CGRect(x: horizontalMargin, y: footerY, width: max(40, contentW - zw - 8), height: footerH)
    }
}
#endif
