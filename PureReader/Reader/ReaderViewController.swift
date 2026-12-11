#if canImport(UIKit)
import UIKit

/// Main pure-reader orchestrator tying together:
/// - CoreText pagination & chapter prefetching (`ChapterCacheManager`)
/// - All 5 flip modes (`Curl`, `Cover`, `Slide`, `VerticalScroll`, `Instant`)
/// - Menu overlay, Typography/Theme/Brightness/Follow-System-Dark settings sheet, and Catalog/Bookmarks drawer
public final class ReaderViewController: UIViewController {
    private let book: Book
    private let dataSource: BookDataSource
    private let store: ReadingStore
    private let syncManager: WebDAVSyncManager

    private var settings: ReaderSettings
    private var cacheManager: ChapterCacheManager!
    private var currentPage: PaginatedPage?
    private var lastContentSize: CGSize = .zero
    private var hasTriggeredInitialCloudPull = false
    private var lastPersistedAnchor: (chapterIndex: Int, characterOffset: Int)?
    private var hasPendingSettingsSync = false

    // Active flip container
    private var flipContainer: PageFlipContainer?
    private weak var previousPopGestureDelegate: UIGestureRecognizerDelegate?

    // Overlays
    private let retryChapterButton = UIButton(type: .system)
    private let menuOverlay = ReaderMenuOverlayView()
    private let settingsPanel = ReaderSettingsPanelView()
    private let toastLabel = UILabel()

    // Native hardware brightness tracking (restored when leaving reader or backgrounding)
    private var savedSystemBrightness: CGFloat?
    private var hasOverriddenSystemBrightness = false
    private var isApplyingReaderBrightness = false

    private var isMenuShown = false
    private var initialLoaded = false

    public init(book: Book, dataSource: BookDataSource, store: ReadingStore = .shared, syncManager: WebDAVSyncManager = .shared) {
        self.book = book
        self.dataSource = dataSource
        self.store = store
        self.syncManager = syncManager
        self.settings = store.loadSettings()
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var prefersStatusBarHidden: Bool {
        !isMenuShown
    }

    public override var prefersHomeIndicatorAutoHidden: Bool {
        !isMenuShown
    }

    public override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
        .slide
    }

    public override var preferredStatusBarStyle: UIStatusBarStyle {
        settings.theme.isDark ? .lightContent : .darkContent
    }

    public override func viewDidLoad() {
        super.viewDidLoad()

        // Apply system dark mode immediately on open if enabled in settings
        if settings.applySystemDarkMode(isSystemDark: traitCollection.userInterfaceStyle == .dark) {
            store.saveSettings(settings)
        }

        view.backgroundColor = settings.theme.makeBackgroundPatternColor()
        store.markBookOpened(book.id)

        // Floating retry button shown only when the active online chapter failed to load (e.g. transient 429)
        var retryConfig = UIButton.Configuration.filled()
        retryConfig.title = "重新加载本章"
        retryConfig.baseBackgroundColor = UIColor(hex: "#ED424B")
        retryConfig.baseForegroundColor = .white
        retryConfig.image = UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        retryConfig.imagePadding = 6
        retryConfig.cornerStyle = .capsule
        retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 18, bottom: 10, trailing: 18)
        retryChapterButton.configuration = retryConfig
        retryChapterButton.layer.shadowColor = UIColor.black.cgColor
        retryChapterButton.layer.shadowOpacity = 0.22
        retryChapterButton.layer.shadowRadius = 8
        retryChapterButton.layer.shadowOffset = CGSize(width: 0, height: 3)
        retryChapterButton.isHidden = true
        retryChapterButton.addTarget(self, action: #selector(onRetryCurrentChapter), for: .touchUpInside)
        view.addSubview(retryChapterButton)

        // Controls
        menuOverlay.delegate = self
        view.addSubview(menuOverlay)

        settingsPanel.delegate = self
        view.addSubview(settingsPanel)

        // Toast label
        toastLabel.font = UIFont.systemFont(ofSize: 13, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        toastLabel.textAlignment = .center
        toastLabel.layer.cornerRadius = 16
        toastLabel.clipsToBounds = true
        toastLabel.alpha = 0
        toastLabel.isUserInteractionEnabled = false
        view.addSubview(toastLabel)

        applyBrightness()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onAppWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onScreenBrightnessDidChange),
            name: UIScreen.brightnessDidChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private var activeScreen: UIScreen {
        view.window?.windowScene?.screen ?? UIScreen.main
    }

    @objc private func onAppWillResignActive() {
        // Save locally only (pulling down Notification/Control Center or Face ID prompts should not hit WebDAV)
        persistCurrentProgress(pushToCloud: false)
        restoreSystemBrightnessIfNeeded()
    }

    @objc private func onAppDidEnterBackground() {
        // Flush dirty progress & settings only when truly backgrounded (Apple Books cadence)
        persistCurrentProgress(pushToCloud: true, immediate: true)
        flushPendingSettingsSyncIfNeeded()
        restoreSystemBrightnessIfNeeded()
    }

    @objc private func onAppDidBecomeActive() {
        syncThemeWithSystemAppearanceIfNeeded()
        savedSystemBrightness = activeScreen.brightness
        applyBrightness()
        if settingsPanel.isPanelVisible {
            settingsPanel.configure(with: settings)
        }
    }

    @objc private func onScreenBrightnessDidChange() {
        guard !isApplyingReaderBrightness else { return }
        if settings.followSystemBrightness {
            savedSystemBrightness = activeScreen.brightness
            if settingsPanel.isPanelVisible {
                settingsPanel.configure(with: settings)
            }
        }
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: animated)
        if let popGesture = navigationController?.interactivePopGestureRecognizer {
            if previousPopGestureDelegate == nil && popGesture.delegate !== self {
                previousPopGestureDelegate = popGesture.delegate
            }
            popGesture.delegate = self
            popGesture.isEnabled = true
        }
        if !hasOverriddenSystemBrightness {
            savedSystemBrightness = activeScreen.brightness
        }
        applyBrightness()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        restoreSystemBrightnessIfNeeded()
        persistCurrentProgress(pushToCloud: true, immediate: true)
        flushPendingSettingsSyncIfNeeded()
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if let popGesture = navigationController?.interactivePopGestureRecognizer,
           popGesture.delegate === self,
           isMovingFromParent || navigationController?.topViewController !== self {
            popGesture.delegate = previousPopGestureDelegate
        }
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // Ignore transient Light/Dark snapshots that iOS triggers while the app is in the background
        guard UIApplication.shared.applicationState != .background else { return }
        guard previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle else { return }
        syncThemeWithSystemAppearanceIfNeeded()
    }

    private func syncThemeWithSystemAppearanceIfNeeded() {
        let isSystemDark = traitCollection.userInterfaceStyle == .dark
        guard settings.applySystemDarkMode(isSystemDark: isSystemDark) else { return }
        store.saveSettings(settings)
        if initialLoaded {
            repaginatePreservingPosition()
            refreshMenuIfVisible()
            if settingsPanel.isPanelVisible {
                settingsPanel.configure(with: settings)
            }
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        menuOverlay.frame = view.bounds
        settingsPanel.frame = view.bounds
        layoutRetryButton()

        let contentSize = ReaderLayoutMetrics.contentFrame(
            in: view.bounds,
            safeAreaInsets: view.safeAreaInsets,
            settings: settings
        ).size

        guard contentSize.width >= 80, contentSize.height >= 80 else { return }

        if !initialLoaded {
            initialLoaded = true
            lastContentSize = contentSize
            cacheManager = ChapterCacheManager(dataSource: dataSource, settings: settings, contentSize: contentSize)

            let saved = store.loadProgress(for: book.id, syncKey: book.syncKey)
            let startChapter = saved?.chapterIndex ?? 0
            let startOffset = saved?.characterOffset ?? 0
            lastPersistedAnchor = saved.map { ($0.chapterIndex, $0.characterOffset) }
            currentPage = cacheManager.page(chapterIndex: startChapter, characterOffset: startOffset)

            installFlipContainer(for: settings.flipMode)
            if let vertical = flipContainer as? VerticalScrollContainer {
                vertical.display(chapterIndex: startChapter, characterOffset: startOffset, animated: false)
            } else if let page = currentPage {
                flipContainer?.display(page: page, animated: false)
            }
            updateRetryButtonForCurrentChapter()
            triggerSilentCloudPullOnOpen()
        } else if UIApplication.shared.applicationState == .active {
            let widthChanged = abs(lastContentSize.width - contentSize.width) > 1
            let heightChanged = abs(lastContentSize.height - contentSize.height) > 1
            // In continuous vertical scroll mode, minor height fluctuations (e.g. Dynamic Island / status bar animation
            // when returning from another app) do not affect line wrapping and must not reset the scroll position.
            let needsRepagination = (settings.flipMode == .scroll) ? widthChanged : (widthChanged || heightChanged)
            if needsRepagination {
                lastContentSize = contentSize
                repaginatePreservingPosition()
            } else if heightChanged {
                lastContentSize = contentSize
            }
        }
    }

    // MARK: - Flip Container Management

    private func installFlipContainer(for mode: FlipMode) {
        if let existing = flipContainer {
            existing.willMove(toParent: nil)
            existing.view.removeFromSuperview()
            existing.removeFromParent()
        }

        let container: PageFlipContainer
        switch mode {
        case .curl:
            container = CurlPageContainer()
        case .cover:
            container = CoverPageContainer()
        case .slide:
            container = SlidePageContainer()
        case .scroll:
            let vertical = VerticalScrollContainer()
            vertical.bookTitleProvider = { [weak self] in self?.book.title ?? "" }
            vertical.cacheManagerProvider = { [weak self] in self?.cacheManager }
            vertical.bookmarkChecker = { [weak self] chapterIndex, range in
                guard let self else { return false }
                return self.store.findBookmark(bookId: self.book.id, syncKey: self.book.syncKey, chapterIndex: chapterIndex, range: range) != nil
            }
            vertical.onBackTapped = { [weak self] in
                guard let self else { return }
                self.persistCurrentProgress()
                self.navigationController?.popViewController(animated: true)
            }
            vertical.onIllustrationTapped = { [weak self] chapterIdx, imageIdx, urls in
                self?.presentIllustrationGallery(chapterIndex: chapterIdx, initialIndex: imageIdx, imageURLs: urls)
            }
            container = vertical
        case .none:
            container = InstantPageContainer()
        }

        container.flipDelegate = self
        addChild(container)
        container.view.frame = view.bounds
        container.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(container.view, at: 0)
        container.didMove(toParent: self)
        flipContainer = container
    }

    private func repaginatePreservingPosition() {
        let anchorChapter: Int
        let anchorOffset: Int
        if let vertical = flipContainer as? VerticalScrollContainer,
           let exact = vertical.currentExactAnchor() {
            anchorChapter = exact.chapterIndex
            anchorOffset = exact.characterOffset
        } else {
            anchorChapter = currentPage?.chapterIndex ?? 0
            anchorOffset = currentPage?.range.location ?? 0
        }

        let contentSize = ReaderLayoutMetrics.contentFrame(
            in: view.bounds,
            safeAreaInsets: view.safeAreaInsets,
            settings: settings
        ).size
        lastContentSize = contentSize

        cacheManager.updateLayout(settings: settings, contentSize: contentSize)
        view.backgroundColor = settings.theme.makeBackgroundPatternColor()
        setNeedsStatusBarAppearanceUpdate()

        if let newPage = cacheManager.page(chapterIndex: anchorChapter, characterOffset: anchorOffset) {
            currentPage = newPage
            if let vertical = flipContainer as? VerticalScrollContainer {
                vertical.display(chapterIndex: anchorChapter, characterOffset: anchorOffset, animated: false)
            } else {
                flipContainer?.display(page: newPage, animated: false)
            }
            persistCurrentProgress()
        }
    }

    private func jumpTo(chapterIndex: Int, characterOffset: Int = 0, pushToCloud: Bool = true) {
        if let wk8 = dataSource as? Wenku8BookDataSource,
           let entry = wk8.chapterEntry(at: chapterIndex),
           !wk8.isChapterCached(cid: entry.cid) {
            showToast("正在加载章节…")
            let cacheRef = self.cacheManager
            Task.detached(priority: .userInitiated) {
                let target = cacheRef?.page(chapterIndex: chapterIndex, characterOffset: characterOffset)
                await MainActor.run { [weak self] in
                    guard let self, let target else { return }
                    self.applyJumpTarget(target, chapterIndex: chapterIndex, characterOffset: characterOffset, pushToCloud: pushToCloud)
                }
            }
            return
        }
        guard let target = cacheManager.page(chapterIndex: chapterIndex, characterOffset: characterOffset) else { return }
        applyJumpTarget(target, chapterIndex: chapterIndex, characterOffset: characterOffset, pushToCloud: pushToCloud)
    }

    private func applyJumpTarget(_ target: PaginatedPage, chapterIndex: Int, characterOffset: Int, pushToCloud: Bool) {
        currentPage = target
        if let vertical = flipContainer as? VerticalScrollContainer {
            vertical.display(chapterIndex: chapterIndex, characterOffset: characterOffset, animated: false)
        } else {
            flipContainer?.display(page: target, animated: false)
        }
        persistCurrentProgress(pushToCloud: pushToCloud)
        refreshMenuIfVisible()
        updateRetryButtonForCurrentChapter()
    }

    private func layoutRetryButton() {
        let bottomMargin = max(24, view.safeAreaInsets.bottom + 24)
        if !retryChapterButton.isHidden {
            retryChapterButton.sizeToFit()
            let rw = retryChapterButton.bounds.width
            let rh = max(40, retryChapterButton.bounds.height)
            retryChapterButton.frame = CGRect(
                x: (view.bounds.width - rw) / 2,
                y: view.bounds.height - rh - bottomMargin - 28,
                width: rw,
                height: rh
            )
        }
    }

    private func updateRetryButtonForCurrentChapter() {
        let isErrorPage = currentPage?.isLoadError ?? false
        retryChapterButton.isHidden = !isErrorPage
        layoutRetryButton()
    }

    @objc private func onRetryCurrentChapter() {
        guard let chapterIdx = currentPage?.chapterIndex else { return }
        retryChapterButton.isEnabled = false
        showToast("正在重新加载本章…")
        cacheManager.invalidateChapter(at: chapterIdx)
        let cacheRef = self.cacheManager
        Task.detached(priority: .userInitiated) {
            let reloaded = cacheRef?.page(chapterIndex: chapterIdx, characterOffset: 0)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.retryChapterButton.isEnabled = true
                if let reloaded {
                    self.applyJumpTarget(reloaded, chapterIndex: chapterIdx, characterOffset: 0, pushToCloud: false)
                }
            }
        }
    }

    private func presentIllustrationGallery(chapterIndex: Int, initialIndex: Int, imageURLs: [String]) {
        guard let wk8 = dataSource as? Wenku8BookDataSource, !imageURLs.isEmpty else { return }
        let chTitle = wk8.chapterEntry(at: chapterIndex)?.displayTitle ?? book.title
        let viewer = Wenku8IllustrationViewerController(
            aid: wk8.aid,
            chapterTitle: chTitle,
            imageURLs: imageURLs,
            initialIndex: initialIndex,
            store: store
        )
        present(viewer, animated: true)
    }

    // MARK: - Brightness & Persistence

    private func applyBrightness() {
        if settings.followSystemBrightness {
            restoreSystemBrightnessIfNeeded()
        } else {
            if !hasOverriddenSystemBrightness {
                savedSystemBrightness = activeScreen.brightness
            }
            let clamped = max(0.0, min(1.0, settings.brightness))
            isApplyingReaderBrightness = true
            activeScreen.brightness = clamped
            isApplyingReaderBrightness = false
            hasOverriddenSystemBrightness = true
        }
    }

    private func restoreSystemBrightnessIfNeeded() {
        guard hasOverriddenSystemBrightness else { return }
        if let saved = savedSystemBrightness {
            isApplyingReaderBrightness = true
            activeScreen.brightness = saved
            isApplyingReaderBrightness = false
        }
        hasOverriddenSystemBrightness = false
    }

    private func persistCurrentProgress(pushToCloud: Bool = false, immediate: Bool = false) {
        guard let page = currentPage else { return }
        let savedChapter: Int
        let savedOffset: Int
        if let vertical = flipContainer as? VerticalScrollContainer,
           let exact = vertical.currentExactAnchor() {
            savedChapter = exact.chapterIndex
            savedOffset = exact.characterOffset
        } else {
            savedChapter = page.chapterIndex
            savedOffset = page.range.location
        }

        let positionChanged = lastPersistedAnchor == nil
            || lastPersistedAnchor!.chapterIndex != savedChapter
            || lastPersistedAnchor!.characterOffset != savedOffset

        if positionChanged {
            lastPersistedAnchor = (savedChapter, savedOffset)
            let progress = ReadingProgress(
                bookId: book.id,
                chapterIndex: savedChapter,
                characterOffset: savedOffset,
                overallProgress: cacheManager.overallProgress(for: page),
                updatedAt: Date()
            )
            store.saveProgress(progress, syncKey: book.syncKey)
        }

        if pushToCloud {
            syncManager.schedulePushBookState(for: book, immediate: immediate)
        }
    }

    private func flushPendingSettingsSyncIfNeeded() {
        guard hasPendingSettingsSync else { return }
        hasPendingSettingsSync = false
        syncManager.schedulePushSettings(immediate: true)
    }

    private func triggerSilentCloudPullOnOpen() {
        guard !hasTriggeredInitialCloudPull else { return }
        hasTriggeredInitialCloudPull = true

        Task { [weak self] in
            guard let self else { return }
            guard let result = await self.syncManager.pullBookStateIfEnabled(for: self.book) else { return }
            await MainActor.run {
                if let remote = result.remoteProgressApplied {
                    self.jumpTo(chapterIndex: remote.chapterIndex, characterOffset: remote.characterOffset, pushToCloud: false)
                    let chName = (remote.chapterIndex < self.dataSource.chapters.count)
                        ? self.dataSource.chapters[remote.chapterIndex].title
                        : "第 \(remote.chapterIndex + 1) 章"
                    self.showToast("已同步云端进度 · \(chName)")
                } else if result.bookmarksMerged {
                    self.flipContainer?.reloadCurrentAppearance()
                    self.refreshMenuIfVisible()
                }
            }
        }
    }

    private func isPageBookmarked(_ page: PaginatedPage) -> Bool {
        store.findBookmark(bookId: book.id, syncKey: book.syncKey, chapterIndex: page.chapterIndex, range: page.range) != nil
    }

    // MARK: - Menu Coordination

    private func toggleMenu() {
        if isMenuShown {
            hideMenu()
        } else {
            showMenu()
        }
    }

    private func showMenu() {
        isMenuShown = true
        UIView.animate(withDuration: 0.30, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.setNeedsStatusBarAppearanceUpdate()
        }
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        refreshMenuIfVisible()
        menuOverlay.show(animated: true)
    }

    private func hideMenu(duration: TimeInterval = 0.40, completion: (() -> Void)? = nil) {
        isMenuShown = false
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.setNeedsStatusBarAppearanceUpdate()
        }
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        menuOverlay.hide(animated: true, duration: duration, completion: completion)
    }

    private func refreshMenuIfVisible() {
        guard let page = currentPage else { return }
        menuOverlay.configure(
            bookTitle: book.title,
            chapters: dataSource.chapters,
            currentChapterIndex: page.chapterIndex,
            isBookmarked: isPageBookmarked(page),
            theme: settings.theme
        )
    }

    private func showToast(_ message: String) {
        toastLabel.text = "  \(message)  "
        toastLabel.sizeToFit()
        let width = min(view.bounds.width - 48, toastLabel.bounds.width + 28)
        toastLabel.frame = CGRect(
            x: (view.bounds.width - width) / 2,
            y: view.safeAreaInsets.top + 56,
            width: width,
            height: 32
        )
        toastLabel.layer.removeAllAnimations()
        UIView.animate(withDuration: 0.18) {
            self.toastLabel.alpha = 1
        } completion: { _ in
            UIView.animate(withDuration: 0.25, delay: 1.4, options: []) {
                self.toastLabel.alpha = 0
            }
        }
    }
}

// MARK: - UIGestureRecognizerDelegate (Left-Edge Interactive Swipe Back)

extension ReaderViewController: UIGestureRecognizerDelegate {
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === navigationController?.interactivePopGestureRecognizer else { return true }
        if isMenuShown || settingsPanel.isPanelVisible { return false }
        return (navigationController?.viewControllers.count ?? 0) > 1
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer === navigationController?.interactivePopGestureRecognizer
    }
}

// MARK: - PageFlipContainerDelegate

extension ReaderViewController: PageFlipContainerDelegate {
    public func flipContainerCurrentPage(_ container: PageFlipContainer) -> PaginatedPage? {
        currentPage
    }

    public func flipContainer(_ container: PageFlipContainer, pageBefore page: PaginatedPage) -> PaginatedPage? {
        cacheManager.previousPage(before: page)
    }

    public func flipContainer(_ container: PageFlipContainer, pageAfter page: PaginatedPage) -> PaginatedPage? {
        cacheManager.nextPage(after: page)
    }

    public func flipContainer(_ container: PageFlipContainer, makePageViewControllerFor page: PaginatedPage) -> ReaderPageViewController {
        let vc = ReaderPageViewController(
            page: page,
            bookTitle: book.title,
            overallProgress: cacheManager.overallProgress(for: page),
            isBookmarked: isPageBookmarked(page),
            settings: settings,
            wenkuAid: book.wenkuAid
        )
        vc.onBackTapped = { [weak self] in
            guard let self else { return }
            self.persistCurrentProgress()
            self.navigationController?.popViewController(animated: true)
        }
        vc.onIllustrationTapped = { [weak self] imageIdx, urls in
            self?.presentIllustrationGallery(chapterIndex: page.chapterIndex, initialIndex: imageIdx, imageURLs: urls)
        }
        return vc
    }

    public func flipContainer(_ container: PageFlipContainer, didDisplayPage page: PaginatedPage) {
        currentPage = page
        updateRetryButtonForCurrentChapter()
        // Coalesced low-frequency push (at most once per 30 min while reading; immediate flush happens on exit/background)
        persistCurrentProgress(pushToCloud: true, immediate: false)
    }

    public func flipContainerDidTapCenterMenu(_ container: PageFlipContainer) {
        toggleMenu()
    }

    public func flipContainerDidReachBoundary(_ container: PageFlipContainer, isStart: Bool) {
        showToast(isStart ? "已经是第一页了" : "已经是最后一页了")
    }

    public func flipContainerCurrentSettings(_ container: PageFlipContainer) -> ReaderSettings {
        settings
    }
}

// MARK: - ReaderMenuOverlayDelegate

extension ReaderViewController: ReaderMenuOverlayDelegate {
    public func menuDidTapBack(_ menu: ReaderMenuOverlayView) {
        persistCurrentProgress()
        navigationController?.popViewController(animated: true)
    }

    public func menuDidTapToggleBookmark(_ menu: ReaderMenuOverlayView) {
        guard let page = currentPage else { return }
        if let existing = store.findBookmark(bookId: book.id, syncKey: book.syncKey, chapterIndex: page.chapterIndex, range: page.range) {
            store.removeBookmark(id: existing.id, bookId: book.id, syncKey: book.syncKey)
            showToast("已取消书签")
        } else {
            let bm = Bookmark(
                bookId: book.id,
                chapterIndex: page.chapterIndex,
                chapterTitle: page.chapterTitle,
                characterOffset: page.range.location,
                snippet: page.previewSnippet.isEmpty ? page.chapterTitle : page.previewSnippet
            )
            store.addBookmark(bm, syncKey: book.syncKey)
            showToast("已添加书签")
        }
        syncManager.schedulePushBookState(for: book, immediate: true)
        flipContainer?.reloadCurrentAppearance()
        refreshMenuIfVisible()
    }

    public func menuDidTapPreviousChapter(_ menu: ReaderMenuOverlayView) {
        guard let page = currentPage, page.chapterIndex > 0 else {
            showToast("已经是第一章了")
            return
        }
        jumpTo(chapterIndex: page.chapterIndex - 1)
    }

    public func menuDidTapNextChapter(_ menu: ReaderMenuOverlayView) {
        guard let page = currentPage, page.chapterIndex + 1 < dataSource.chapters.count else {
            showToast("已经是最后一章了")
            return
        }
        jumpTo(chapterIndex: page.chapterIndex + 1)
    }

    public func menu(_ menu: ReaderMenuOverlayView, didCommitChapterIndex index: Int) {
        jumpTo(chapterIndex: index)
    }

    public func menuDidTapCatalog(_ menu: ReaderMenuOverlayView) {
        hideMenu { [weak self] in
            guard let self else { return }
            let drawer = CatalogDrawerViewController(
                bookTitle: self.book.title,
                chapters: self.dataSource.chapters,
                bookmarks: self.store.loadBookmarks(for: self.book.id, syncKey: self.book.syncKey),
                currentChapterIndex: self.currentPage?.chapterIndex ?? 0,
                theme: self.settings.theme
            )
            drawer.delegate = self
            self.present(drawer, animated: false)
        }
    }

    public func menuDidTapToggleNightMode(_ menu: ReaderMenuOverlayView) {
        settings.toggleNightMode()
        store.saveSettings(settings)
        syncManager.schedulePushSettings()
        repaginatePreservingPosition()
        refreshMenuIfVisible()
    }

    public func menuDidTapSettings(_ menu: ReaderMenuOverlayView) {
        // Mirrors QDNewReaderSettingViewController: dismiss bars and slide settings sheet up simultaneously in 0.30s
        hideMenu(duration: 0.30)
        settingsPanel.configure(with: settings)
        settingsPanel.show(animated: true)
    }

    public func menuDidRequestDismiss(_ menu: ReaderMenuOverlayView) {
        hideMenu()
    }
}

// MARK: - ReaderSettingsPanelDelegate

extension ReaderViewController: ReaderSettingsPanelDelegate {
    public func settingsPanel(_ panel: ReaderSettingsPanelView, didUpdate newSettings: ReaderSettings, requiresRepagination: Bool) {
        settings = newSettings
        store.saveSettings(settings)
        hasPendingSettingsSync = true
        applyBrightness()
        if newSettings.followSystemBrightness {
            panel.configure(with: settings)
        }
        if requiresRepagination {
            repaginatePreservingPosition()
        }
    }

    public func settingsPanel(_ panel: ReaderSettingsPanelView, didChangeFlipMode flipMode: FlipMode) {
        settings.flipMode = flipMode
        store.saveSettings(settings)
        hasPendingSettingsSync = true
        installFlipContainer(for: flipMode)
        if let page = currentPage {
            flipContainer?.display(page: page, animated: false)
        }
    }

    public func settingsPanelDidRequestDismiss(_ panel: ReaderSettingsPanelView) {
        panel.hide(animated: true)
        flushPendingSettingsSyncIfNeeded()
    }
}

// MARK: - CatalogDrawerDelegate

extension ReaderViewController: CatalogDrawerDelegate {
    public func catalogDrawer(_ drawer: CatalogDrawerViewController, didSelectChapterIndex index: Int) {
        jumpTo(chapterIndex: index, characterOffset: 0)
    }

    public func catalogDrawer(_ drawer: CatalogDrawerViewController, didSelectBookmark bookmark: Bookmark) {
        jumpTo(chapterIndex: bookmark.chapterIndex, characterOffset: bookmark.characterOffset)
    }

    public func catalogDrawer(_ drawer: CatalogDrawerViewController, didDeleteBookmark bookmark: Bookmark) {
        store.removeBookmark(id: bookmark.id, bookId: book.id, syncKey: book.syncKey)
        syncManager.schedulePushBookState(for: book, immediate: true)
        flipContainer?.reloadCurrentAppearance()
        refreshMenuIfVisible()
    }
}
#endif
