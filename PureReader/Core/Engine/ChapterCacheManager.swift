import Foundation
import CoreGraphics

/// Thread-safe chapter & pagination cache modeled after `QDReaderDatacenter`.
/// Maintains a sliding window of paginated chapters and pre-paginates neighbors off the main thread.
public final class ChapterCacheManager {
    public let dataSource: BookDataSource

    private var settings: ReaderSettings
    private var contentSize: CGSize
    private var cache: [Int: PaginatedChapter] = [:]
    private let lock = NSLock()
    private let prefetchQueue = DispatchQueue(label: "com.purereader.chapterPrefetch", qos: .userInitiated)
    private var generation: Int = 0

    /// Prefix sum of estimated chapter lengths for accurate O(1) overall book progress.
    private let cumulativeLengths: [Int]
    private let totalEstimatedLength: Int

    public init(dataSource: BookDataSource, settings: ReaderSettings, contentSize: CGSize) {
        self.dataSource = dataSource
        self.settings = settings
        self.contentSize = contentSize

        var sums: [Int] = []
        sums.reserveCapacity(dataSource.chapters.count + 1)
        var running = 0
        sums.append(0)
        for ch in dataSource.chapters {
            running += max(1, ch.estimatedLength)
            sums.append(running)
        }
        self.cumulativeLengths = sums
        self.totalEstimatedLength = max(1, running)
    }

    public var chapterCount: Int { dataSource.chapters.count }

    /// Updates layout configuration; invalidates cached pages only if layout or theme changed.
    public func updateLayout(settings newSettings: ReaderSettings, contentSize newSize: CGSize) {
        lock.lock()
        let sizeChanged = abs(contentSize.width - newSize.width) > 0.5 || abs(contentSize.height - newSize.height) > 0.5
        let styleChanged = settings.layoutSignature != newSettings.layoutSignature || settings.themeID != newSettings.themeID
        self.settings = newSettings
        self.contentSize = newSize
        if sizeChanged || styleChanged {
            cache.removeAll()
            generation += 1
        }
        lock.unlock()
    }

    /// Synchronously retrieves (or paginates) a chapter and triggers background prefetching of adjacent chapters.
    public func paginatedChapter(at index: Int, prefetchNeighbors: Bool = true) -> PaginatedChapter? {
        guard index >= 0, index < chapterCount else { return nil }

        lock.lock()
        if let existing = cache[index] {
            lock.unlock()
            if prefetchNeighbors { prefetchAround(index) }
            return existing
        }
        let currentSettings = settings
        let currentSize = contentSize
        let currentGen = generation
        lock.unlock()

        let content = dataSource.loadChapterContent(at: index)
        let paginated = CoreTextLayouter.paginate(chapter: content, settings: currentSettings, contentSize: currentSize)

        // Never cache transient load-error chapters so retrying or re-entering immediately fetches fresh content.
        if !content.isLoadError {
            lock.lock()
            if generation == currentGen {
                cache[index] = paginated
                trimCacheIfNeeded(keepingAround: index)
            }
            lock.unlock()
        }

        if prefetchNeighbors && !content.isLoadError {
            prefetchAround(index)
        }
        return paginated
    }

    /// Explicitly evicts a single chapter from the in-memory pagination cache (used before manual retry).
    public func invalidateChapter(at index: Int) {
        lock.lock()
        cache.removeValue(forKey: index)
        lock.unlock()
    }

    public func page(at index: PageIndex) -> PaginatedPage? {
        guard let chapter = paginatedChapter(at: index.chapterIndex) else { return nil }
        guard !chapter.pages.isEmpty else { return nil }
        let safeIdx = max(0, min(index.pageIndex, chapter.pages.count - 1))
        return chapter.pages[safeIdx]
    }

    /// Resolves a `(chapterIndex, characterOffset)` anchor to a valid `PaginatedPage` after re-layout.
    public func page(chapterIndex: Int, characterOffset: Int) -> PaginatedPage? {
        let safeChapter = max(0, min(chapterIndex, chapterCount - 1))
        guard let chapter = paginatedChapter(at: safeChapter) else { return nil }
        let pageIdx = chapter.pageIndex(forCharacterOffset: characterOffset)
        return chapter.pages[pageIdx]
    }

    /// Returns the page immediately preceding `current`, crossing chapter boundary seamlessly.
    public func previousPage(before current: PaginatedPage) -> PaginatedPage? {
        if current.pageIndex > 0 {
            return paginatedChapter(at: current.chapterIndex)?.pages[current.pageIndex - 1]
        }
        guard current.chapterIndex > 0,
              let prevChapter = paginatedChapter(at: current.chapterIndex - 1) else {
            return nil
        }
        return prevChapter.pages.last
    }

    /// Returns the page immediately following `current`, crossing chapter boundary seamlessly.
    public func nextPage(after current: PaginatedPage) -> PaginatedPage? {
        if current.pageIndex + 1 < current.totalPagesInChapter {
            return paginatedChapter(at: current.chapterIndex)?.pages[current.pageIndex + 1]
        }
        guard current.chapterIndex + 1 < chapterCount,
              let nextChapter = paginatedChapter(at: current.chapterIndex + 1) else {
            return nil
        }
        return nextChapter.pages.first
    }

    /// Computes overall reading progress in [0.0, 1.0].
    public func overallProgress(for page: PaginatedPage) -> Double {
        guard chapterCount > 0, page.chapterIndex >= 0, page.chapterIndex < chapterCount else { return 0 }
        let baseChars = Double(cumulativeLengths[page.chapterIndex])
        let chapterChars = Double(max(1, dataSource.chapters[page.chapterIndex].estimatedLength))
        let inChapterRatio = Double(page.pageIndex + 1) / Double(max(1, page.totalPagesInChapter))
        return min(1.0, max(0.0, (baseChars + chapterChars * inChapterRatio) / Double(totalEstimatedLength)))
    }

    /// Lock-free O(1) overall reading progress estimation from a chapter character offset (ideal for 120Hz scroll chrome).
    public func overallProgress(chapterIndex: Int, characterOffset: Int, chapterLength: Int) -> Double {
        guard chapterCount > 0, chapterIndex >= 0, chapterIndex < chapterCount else { return 0 }
        let baseChars = Double(cumulativeLengths[chapterIndex])
        let chapterChars = Double(max(1, dataSource.chapters[chapterIndex].estimatedLength))
        let ratio = min(1.0, max(0.0, Double(characterOffset) / Double(max(1, chapterLength))))
        return min(1.0, max(0.0, (baseChars + chapterChars * ratio) / Double(totalEstimatedLength)))
    }

    // MARK: - Background Prefetch

    private func prefetchAround(_ centerIndex: Int) {
        let lazy = dataSource.prefersLazyPrefetch
        let rawTargets = lazy ? [centerIndex + 1] : [centerIndex + 1, centerIndex - 1]
        let targets = rawTargets.filter { $0 >= 0 && $0 < chapterCount }
        guard !targets.isEmpty else { return }

        lock.lock()
        let currentGen = generation
        let currentSettings = settings
        let currentSize = contentSize
        let missing = targets.filter { cache[$0] == nil }
        lock.unlock()

        guard !missing.isEmpty else { return }

        let work: () -> Void = { [weak self] in
            guard let self else { return }
            for idx in missing {
                self.lock.lock()
                let stillValid = (self.generation == currentGen && self.cache[idx] == nil)
                self.lock.unlock()
                if !stillValid { continue }

                let content = self.dataSource.loadChapterContent(at: idx)
                guard !content.isLoadError else { continue }
                let paginated = CoreTextLayouter.paginate(chapter: content, settings: currentSettings, contentSize: currentSize)

                self.lock.lock()
                if self.generation == currentGen {
                    self.cache[idx] = paginated
                }
                self.lock.unlock()
            }
        }

        // For online sources where the neighbor chapter is NOT yet on local disk, delay prefetch by 2.0s
        // so opening a newly-added book never fires an instant burst that trips upstream rate limits.
        let needsRemoteDelay = lazy && missing.contains(where: { !dataSource.isChapterCachedLocally(at: $0) })
        if needsRemoteDelay {
            prefetchQueue.asyncAfter(deadline: .now() + 2.0, execute: work)
        } else {
            prefetchQueue.async(execute: work)
        }
    }

    private func trimCacheIfNeeded(keepingAround center: Int) {
        guard cache.count > 9 else { return }
        for key in Array(cache.keys) where abs(key - center) > 3 {
            cache.removeValue(forKey: key)
        }
    }
}
