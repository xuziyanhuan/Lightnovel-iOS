#if canImport(UIKit)
import UIKit
import UniformTypeIdentifiers

/// Refined minimalist bookshelf inspired by Qidian & Apple Books:
/// - Default 3-column book cover grid with real EPUB covers & procedural editorial paperback covers
/// - One-tap Grid / List layout toggle (persisted)
/// - Native iOS long-press Context Menu (`继续阅读`, `上传云端`, `删除本地`, `删除云端`)
/// - Pull-to-refresh WebDAV sync, cloud download spinner overlay, and polished empty state
public final class LocalBookListViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UIDocumentPickerDelegate {

    private enum ShelfLayoutMode: String {
        case grid
        case list
    }

    private enum ShelfSourceFilter: Int {
        case all = 0
        case local = 1
        case wenku8 = 2
    }

    private let layoutModeDefaultsKey = "PureReader.ShelfLayoutMode.v1"
    private let sourceFilterDefaultsKey = "PureReader.ShelfSourceFilter.v1"

    private let store = ReadingStore.shared
    private let syncManager = WebDAVSyncManager.shared

    private var allBooks: [Book] = []
    private var books: [Book] = []
    private var wenkuCacheStatusMap: [String: Wenku8CacheStatus] = [:]
    private var busyBookStatuses: [String: String] = [:]
    private var openingBookId: String?
    private var isSyncing = false
    private var layoutMode: ShelfLayoutMode = .grid
    private var sourceFilter: ShelfSourceFilter = .all

    private let filterBarContainer = UIView()
    private let sourceSegmentedControl = UISegmentedControl(items: ["全部", "本地书", "轻小说文库"])
    private var collectionView: UICollectionView!
    private let refreshControl = UIRefreshControl()
    private let emptyStateView = UIView()
    private let emptyTitleLabel = UILabel()
    private let emptySubtitleLabel = UILabel()

    public override func viewDidLoad() {
        super.viewDidLoad()
        if let raw = UserDefaults.standard.string(forKey: layoutModeDefaultsKey),
           let saved = ShelfLayoutMode(rawValue: raw) {
            layoutMode = saved
        }
        let savedFilterRaw = UserDefaults.standard.integer(forKey: sourceFilterDefaultsKey)
        sourceFilter = ShelfSourceFilter(rawValue: savedFilterRaw) ?? .all

        title = "书架"
        view.backgroundColor = shelfBackgroundColor()

        navigationController?.navigationBar.prefersLargeTitles = true
        configureNavigationAppearance()
        updateNavigationButtons()
        setupFilterBar()
        setupCollectionView()
        setupEmptyStateView()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onLibraryDidChange),
            name: ReadingStore.libraryDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onSyncStatusDidChange),
            name: WebDAVSyncManager.syncStatusDidChangeNotification,
            object: nil
        )

        // On fresh app launch, silently flush any pending offline sync items from a prior session
        syncManager.flushPendingQueueOnLaunchIfNeeded()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func onLibraryDidChange() {
        reloadBooks()
    }

    @objc private func onSyncStatusDidChange() {
        updateNavigationButtons()
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        updateNavigationButtons()
        reloadBooks()
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        view.backgroundColor = shelfBackgroundColor()
        filterBarContainer.backgroundColor = shelfBackgroundColor()
        configureNavigationAppearance()
    }

    private func setupFilterBar() {
        filterBarContainer.backgroundColor = shelfBackgroundColor()
        filterBarContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(filterBarContainer)

        sourceSegmentedControl.selectedSegmentIndex = sourceFilter.rawValue
        sourceSegmentedControl.addTarget(self, action: #selector(onSourceFilterChanged), for: .valueChanged)
        sourceSegmentedControl.translatesAutoresizingMaskIntoConstraints = false
        filterBarContainer.addSubview(sourceSegmentedControl)

        NSLayoutConstraint.activate([
            filterBarContainer.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            filterBarContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            filterBarContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            sourceSegmentedControl.topAnchor.constraint(equalTo: filterBarContainer.topAnchor, constant: 6),
            sourceSegmentedControl.leadingAnchor.constraint(equalTo: filterBarContainer.leadingAnchor, constant: 16),
            sourceSegmentedControl.trailingAnchor.constraint(equalTo: filterBarContainer.trailingAnchor, constant: -16),
            sourceSegmentedControl.bottomAnchor.constraint(equalTo: filterBarContainer.bottomAnchor, constant: -8),
            sourceSegmentedControl.heightAnchor.constraint(equalToConstant: 32)
        ])
    }

    @objc private func onSourceFilterChanged() {
        sourceFilter = ShelfSourceFilter(rawValue: sourceSegmentedControl.selectedSegmentIndex) ?? .all
        UserDefaults.standard.set(sourceFilter.rawValue, forKey: sourceFilterDefaultsKey)
        applySourceFilterAndReload()
    }

    private func shelfBackgroundColor() -> UIColor {
        UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(hex: "#0D0D0D") : UIColor(hex: "#F6F6F6")
        }
    }

    private func configureNavigationAppearance() {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = shelfBackgroundColor()
        appearance.shadowColor = .clear
        navigationController?.navigationBar.standardAppearance = appearance
        navigationController?.navigationBar.scrollEdgeAppearance = appearance
        navigationController?.navigationBar.tintColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(hex: "#EAEAEA") : UIColor(hex: "#262626")
        }
    }

    private func setupCollectionView() {
        let flow = UICollectionViewFlowLayout()
        flow.scrollDirection = .vertical
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: flow)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.dataSource = self
        collectionView.delegate = self

        collectionView.register(ShelfGridBookCell.self, forCellWithReuseIdentifier: ShelfGridBookCell.reuseID)
        collectionView.register(ShelfListBookCell.self, forCellWithReuseIdentifier: ShelfListBookCell.reuseID)

        refreshControl.addTarget(self, action: #selector(onPullToRefresh), for: .valueChanged)
        collectionView.refreshControl = refreshControl
        view.addSubview(collectionView)

        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: filterBarContainer.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func setupEmptyStateView() {
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.isHidden = true
        view.addSubview(emptyStateView)

        let iconBg = UIView()
        iconBg.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.08) : UIColor(white: 0, alpha: 0.045)
        }
        iconBg.layer.cornerRadius = 36
        iconBg.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: UIImage(systemName: "books.vertical", withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .light)))
        icon.tintColor = .secondaryLabel
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconBg.addSubview(icon)

        emptyTitleLabel.text = "书架空空如也"
        emptyTitleLabel.font = UIFont.systemFont(ofSize: 18, weight: .semibold)
        emptyTitleLabel.textColor = .label
        emptyTitleLabel.textAlignment = .center

        emptySubtitleLabel.text = "导入本地 TXT / EPUB 电子书，\n直接浏览轻小说文库，或连接 WebDAV 同步书库"
        emptySubtitleLabel.font = UIFont.systemFont(ofSize: 13.5)
        emptySubtitleLabel.textColor = .secondaryLabel
        emptySubtitleLabel.textAlignment = .center
        emptySubtitleLabel.numberOfLines = 0

        let importBtn = UIButton(type: .system)
        importBtn.setTitle("导入本地书籍", for: .normal)
        importBtn.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        importBtn.backgroundColor = UIColor(hex: "#ED424B")
        importBtn.setTitleColor(.white, for: .normal)
        importBtn.layer.cornerRadius = 22
        importBtn.heightAnchor.constraint(equalToConstant: 44).isActive = true
        importBtn.widthAnchor.constraint(equalToConstant: 196).isActive = true
        importBtn.addTarget(self, action: #selector(onImportBook), for: .touchUpInside)

        let wenkuBtn = UIButton(type: .system)
        wenkuBtn.setTitle("浏览轻小说文库", for: .normal)
        wenkuBtn.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        wenkuBtn.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.09) : UIColor(white: 0, alpha: 0.06)
        }
        wenkuBtn.setTitleColor(.label, for: .normal)
        wenkuBtn.layer.cornerRadius = 20
        wenkuBtn.heightAnchor.constraint(equalToConstant: 40).isActive = true
        wenkuBtn.widthAnchor.constraint(equalToConstant: 196).isActive = true
        wenkuBtn.addTarget(self, action: #selector(onOpenWenku8Browser), for: .touchUpInside)

        let davBtn = UIButton(type: .system)
        davBtn.setTitle("配置 WebDAV 同步", for: .normal)
        davBtn.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        davBtn.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.09) : UIColor(white: 0, alpha: 0.06)
        }
        davBtn.setTitleColor(.label, for: .normal)
        davBtn.layer.cornerRadius = 20
        davBtn.heightAnchor.constraint(equalToConstant: 40).isActive = true
        davBtn.widthAnchor.constraint(equalToConstant: 196).isActive = true
        davBtn.addTarget(self, action: #selector(onOpenWebDAVSettings), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [iconBg, emptyTitleLabel, emptySubtitleLabel, importBtn, wenkuBtn, davBtn])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.setCustomSpacing(18, after: iconBg)
        stack.setCustomSpacing(24, after: emptySubtitleLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.addSubview(stack)

        NSLayoutConstraint.activate([
            iconBg.widthAnchor.constraint(equalToConstant: 72),
            iconBg.heightAnchor.constraint(equalToConstant: 72),
            icon.centerXAnchor.constraint(equalTo: iconBg.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBg.centerYAnchor),

            emptyStateView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -16),
            emptyStateView.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 28),
            emptyStateView.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -28),

            stack.topAnchor.constraint(equalTo: emptyStateView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: emptyStateView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: emptyStateView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: emptyStateView.trailingAnchor)
        ])
    }

    private func updateNavigationButtons() {
        let cfg = store.loadWebDAVConfig()
        let cloudReady = cfg.isEnabled && cfg.isConfigured
        let cloudSymbol = cloudReady ? "icloud.fill" : "icloud"
        let cloudBtn = UIBarButtonItem(
            image: UIImage(systemName: cloudSymbol),
            style: .plain,
            target: self,
            action: #selector(onOpenWebDAVSettings)
        )
        if cloudReady {
            cloudBtn.tintColor = UIColor(hex: "#ED424B")
        }
        navigationItem.leftBarButtonItem = cloudBtn

        let importItem = UIBarButtonItem(
            image: UIImage(systemName: "plus"),
            style: .plain,
            target: self,
            action: #selector(onImportBook)
        )

        let wenkuItem = UIBarButtonItem(
            image: UIImage(systemName: "safari"),
            style: .plain,
            target: self,
            action: #selector(onOpenWenku8Browser)
        )
        wenkuItem.accessibilityLabel = "轻小说文库"

        let layoutSymbol = (layoutMode == .grid) ? "list.bullet" : "square.grid.2x2"
        let layoutItem = UIBarButtonItem(
            image: UIImage(systemName: layoutSymbol),
            style: .plain,
            target: self,
            action: #selector(onToggleLayoutMode)
        )

        if cloudReady {
            let syncItem = makeSyncBarButtonItem(hasWarning: syncManager.isAutoSyncPausedForSession)
            syncItem.isEnabled = !isSyncing
            navigationItem.rightBarButtonItems = [importItem, wenkuItem, layoutItem, syncItem]
        } else {
            navigationItem.rightBarButtonItems = [importItem, wenkuItem, layoutItem]
        }
    }

    private func makeSyncBarButtonItem(hasWarning: Bool) -> UIBarButtonItem {
        guard hasWarning else {
            return UIBarButtonItem(
                image: UIImage(systemName: "arrow.triangle.2.circlepath"),
                style: .plain,
                target: self,
                action: #selector(onManualSync)
            )
        }

        let button = UIButton(type: .system)
        button.frame = CGRect(x: 0, y: 0, width: 32, height: 32)
        button.widthAnchor.constraint(equalToConstant: 32).isActive = true
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let iconConfig = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
        button.setImage(UIImage(systemName: "arrow.triangle.2.circlepath", withConfiguration: iconConfig), for: .normal)
        button.addTarget(self, action: #selector(onManualSync), for: .touchUpInside)
        button.accessibilityLabel = "同步失败，点击手动重试"

        // Crisp yellow circular exclamation badge pinned at top-right of sync icon
        let badgeBg = UIView(frame: CGRect(x: 17, y: 1, width: 15, height: 15))
        badgeBg.backgroundColor = shelfBackgroundColor()
        badgeBg.layer.cornerRadius = 7.5
        badgeBg.isUserInteractionEnabled = false

        let badgeConfig = UIImage.SymbolConfiguration(pointSize: 12.5, weight: .bold)
            .applying(UIImage.SymbolConfiguration(paletteColors: [UIColor(hex: "#1F1F1F"), UIColor(hex: "#FFCC00")]))
        let badgeIcon = UIImageView(image: UIImage(systemName: "exclamationmark.circle.fill", withConfiguration: badgeConfig))
        badgeIcon.frame = CGRect(x: 1, y: 1, width: 13, height: 13)
        badgeIcon.contentMode = .scaleAspectFit
        badgeIcon.isUserInteractionEnabled = false
        badgeBg.addSubview(badgeIcon)

        button.addSubview(badgeBg)
        return UIBarButtonItem(customView: button)
    }

    private func reloadBooks() {
        allBooks = store.loadBooks()
        rebuildWenkuCacheStatusMap()
        updateSegmentTitles()
        applySourceFilterAndReload()
    }

    private func rebuildWenkuCacheStatusMap() {
        var map: [String: Wenku8CacheStatus] = [:]
        let fm = FileManager.default
        for book in allBooks where book.isWenku8 {
            guard let aid = book.wenkuAid,
                  let manifest = store.loadWenku8Manifest(forAid: aid) else { continue }
            let total = manifest.chapters.count
            guard total > 0 else { continue }
            let chaptersDir = store.wenku8Directory(forAid: aid).appendingPathComponent("chapters", isDirectory: true)
            let files = Set((try? fm.contentsOfDirectory(atPath: chaptersDir.path)) ?? [])
            var cachedAll = 0
            var cachedText = 0
            var totalText = 0
            for ch in manifest.chapters {
                let isIllus = Wenku8HTMLParser.isIllustrationTitle(ch.title)
                if !isIllus { totalText += 1 }
                if files.contains("\(ch.cid).json") {
                    cachedAll += 1
                    if !isIllus { cachedText += 1 }
                }
            }
            map[book.id] = Wenku8CacheStatus(
                cached: cachedAll,
                total: total,
                cachedText: cachedText,
                totalText: totalText
            )
        }
        wenkuCacheStatusMap = map
    }

    private func updateSegmentTitles() {
        let total = allBooks.count
        let wenkuCount = allBooks.filter(\.isWenku8).count
        let localCount = total - wenkuCount
        sourceSegmentedControl.setTitle(total > 0 ? "全部 (\(total))" : "全部", forSegmentAt: 0)
        sourceSegmentedControl.setTitle(localCount > 0 ? "本地书 (\(localCount))" : "本地书", forSegmentAt: 1)
        sourceSegmentedControl.setTitle(wenkuCount > 0 ? "文库 (\(wenkuCount))" : "轻小说文库", forSegmentAt: 2)
    }

    private func applySourceFilterAndReload() {
        switch sourceFilter {
        case .all:
            books = allBooks
            emptyTitleLabel.text = "书架空空如也"
            emptySubtitleLabel.text = "导入本地 TXT / EPUB 电子书，\n直接浏览轻小说文库，或连接 WebDAV 同步书库"
        case .local:
            books = allBooks.filter { !$0.isWenku8 }
            emptyTitleLabel.text = "暂无本地书籍"
            emptySubtitleLabel.text = "点击下方导入本地 TXT / EPUB，\n或连接 WebDAV 同步你的本地书库"
        case .wenku8:
            books = allBooks.filter(\.isWenku8)
            emptyTitleLabel.text = "暂无轻小说文库书籍"
            emptySubtitleLabel.text = "点击「浏览轻小说文库」找书并加入书架，\n文库书籍独立存储，不占用 WebDAV 同步空间"
        }
        emptyStateView.isHidden = !books.isEmpty
        collectionView.reloadData()
    }

    @objc private func onToggleLayoutMode() {
        layoutMode = (layoutMode == .grid) ? .list : .grid
        UserDefaults.standard.set(layoutMode.rawValue, forKey: layoutModeDefaultsKey)
        updateNavigationButtons()
        UIView.transition(with: collectionView, duration: 0.22, options: .transitionCrossDissolve) {
            self.collectionView.reloadData()
            self.collectionView.collectionViewLayout.invalidateLayout()
        }
    }

    // MARK: - WebDAV Sync Actions

    @objc private func onOpenWebDAVSettings() {
        let vc = WebDAVSettingsViewController()
        vc.onSyncCompleted = { [weak self] in
            self?.updateNavigationButtons()
            self?.reloadBooks()
        }
        navigationController?.pushViewController(vc, animated: true)
    }

    @objc private func onPullToRefresh() {
        let cfg = store.loadWebDAVConfig()
        guard cfg.isEnabled && cfg.isConfigured else {
            refreshControl.endRefreshing()
            onOpenWebDAVSettings()
            return
        }
        triggerFullSync(fromRefreshControl: true)
    }

    @objc private func onManualSync() {
        triggerFullSync(fromRefreshControl: false)
    }

    private func triggerFullSync(fromRefreshControl: Bool) {
        guard !isSyncing else { return }
        isSyncing = true
        updateNavigationButtons()

        Task {
            do {
                let summary = try await syncManager.performFullSync()
                await MainActor.run {
                    self.isSyncing = false
                    self.refreshControl.endRefreshing()
                    self.updateNavigationButtons()
                    self.reloadBooks()
                    if !fromRefreshControl {
                        let msg = "上传 \(summary.uploadedBooks) 本 · 发现云端 \(summary.discoveredCloudBooks) 本 · 同步 \(summary.syncedStates) 份进度"
                        self.showAlert(title: "WebDAV 同步完成", message: msg)
                    }
                }
            } catch {
                await MainActor.run {
                    self.isSyncing = false
                    self.refreshControl.endRefreshing()
                    self.updateNavigationButtons()
                    self.showAlert(title: "同步失败", message: error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Wenku8 Browser & Direct Content Actions

    @objc private func onOpenWenku8Browser() {
        openWenku8Browser(initialURL: nil)
    }

    private func openWenku8Browser(initialURL: URL?) {
        let browser = Wenku8BrowserViewController(initialURL: initialURL, store: store)
        browser.onOpenWenku8Book = { [weak self] savedBook in
            guard let self else { return }
            self.reloadBooks()
            self.navigationController?.popToViewController(self, animated: false)
            self.openLocalBook(savedBook)
        }
        navigationController?.pushViewController(browser, animated: true)
    }

    private func refreshWenku8Catalog(_ book: Book) {
        guard book.isWenku8, let aid = book.wenkuAid, busyBookStatuses[book.id] == nil else { return }
        busyBookStatuses[book.id] = "刷新目录…"
        collectionView.reloadData()

        let existingHost = store.loadWenku8Manifest(forAid: aid)?.metadata.preferredHost
        Task { [weak self] in
            guard let self else { return }
            do {
                let (meta, chapters) = try await Wenku8Client.shared.fetchBookDetailAndCatalog(aid: aid, preferredHost: existingHost)
                let coverData = try? await Wenku8Client.shared.fetchImageData(
                    urlString: meta.coverURL,
                    referer: Wenku8Client.bookDetailURL(aid: aid, host: meta.preferredHost)?.absoluteString
                )
                let updated = try self.store.saveWenku8Book(metadata: meta, chapters: chapters, coverData: coverData)
                BookCoverRenderer.shared.invalidateCover(for: updated.syncKey)
                await MainActor.run {
                    self.busyBookStatuses.removeValue(forKey: book.id)
                    self.reloadBooks()
                    self.showAlert(title: "目录已更新", message: "《\(meta.title)》当前共 \(chapters.count) 章。")
                }
            } catch {
                await MainActor.run {
                    self.busyBookStatuses.removeValue(forKey: book.id)
                    self.collectionView.reloadData()
                    self.showAlert(title: "刷新失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func promptAndCacheWenku8Chapters(_ book: Book, sourceView: UIView? = nil) {
        guard book.isWenku8, book.wenkuAid != nil, busyBookStatuses[book.id] == nil else { return }
        let status = wenkuCacheStatusMap[book.id]

        // If the book has no illustration chapters or is already 100% cached, start immediately without extra prompt
        if let status, !status.hasIllustrationChapters {
            cacheAllWenku8Chapters(book, includeIllustrations: false)
            return
        }
        if let status, status.isFullyCached {
            cacheAllWenku8Chapters(book, includeIllustrations: true)
            return
        }

        let sheet = UIAlertController(
            title: "选择离线缓存方式",
            message: "仅缓存文字可极速完成且不易触发站点流控；插图在联网阅读时仍会自动加载。",
            preferredStyle: .actionSheet
        )

        if let status, status.isTextOnlyFullyCached {
            let remainIllus = status.remainingIllustrations
            sheet.addAction(UIAlertAction(title: "补缓剩余插图（\(remainIllus) 章）", style: .default) { [weak self] _ in
                self?.cacheAllWenku8Chapters(book, includeIllustrations: true)
            })
        } else {
            let textRemain = status?.remainingText ?? 0
            let allRemain = status?.remainingAll ?? 0
            let textTitle = textRemain > 0
                ? "仅缓存文字（极速 · 防流控，剩余 \(textRemain) 章）"
                : "仅缓存文字（极速 · 防流控）"
            let fullTitle = allRemain > 0
                ? "缓存文字 + 插图（完整离线，剩余 \(allRemain) 章）"
                : "缓存文字 + 插图（完整离线）"

            sheet.addAction(UIAlertAction(title: textTitle, style: .default) { [weak self] _ in
                self?.cacheAllWenku8Chapters(book, includeIllustrations: false)
            })
            sheet.addAction(UIAlertAction(title: fullTitle, style: .default) { [weak self] _ in
                self?.cacheAllWenku8Chapters(book, includeIllustrations: true)
            })
        }

        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))

        if let pop = sheet.popoverPresentationController {
            let anchor = sourceView ?? view
            pop.sourceView = anchor
            pop.sourceRect = sourceView?.bounds ?? CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }

    private func cacheAllWenku8Chapters(_ book: Book, includeIllustrations: Bool) {
        guard book.isWenku8, let aid = book.wenkuAid, busyBookStatuses[book.id] == nil else { return }
        guard let ds = try? Wenku8BookDataSource(aid: aid, bookDirectory: store.wenku8Directory(forAid: aid)) else {
            showAlert(title: "无法缓存", message: "找不到本地目录缓存，请先刷新目录。")
            return
        }
        let existingStatus = wenkuCacheStatusMap[book.id]
        if let existingStatus {
            let doneCount = includeIllustrations ? existingStatus.cached : existingStatus.cachedText
            let totalCount = includeIllustrations ? existingStatus.total : existingStatus.totalText
            if doneCount > 0 && doneCount < totalCount {
                busyBookStatuses[book.id] = "续传 \(doneCount)/\(totalCount)"
            } else if doneCount >= totalCount && totalCount > 0 {
                busyBookStatuses[book.id] = "校验缓存…"
            } else {
                busyBookStatuses[book.id] = "准备缓存…"
            }
        } else {
            busyBookStatuses[book.id] = "准备缓存…"
        }
        collectionView.reloadData()

        Task { [weak self] in
            guard let self else { return }
            let result = await ds.cacheAllUncachedChapters(includeIllustrations: includeIllustrations) { [weak self] completed, total in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.busyBookStatuses[book.id] = "缓存 \(completed)/\(total)"
                    self.collectionView.reloadData()
                }
            }
            await MainActor.run {
                self.busyBookStatuses.removeValue(forKey: book.id)
                self.reloadBooks()
                let scopeLabel = includeIllustrations ? "全本（含插图）" : "全本文字"
                let title: String
                let msg: String
                if result.isFullyCached {
                    title = includeIllustrations ? "离线缓存完成" : "文字离线缓存完成"
                    if result.downloaded == 0 {
                        msg = "《\(book.title)》\(scopeLabel)共 \(result.total) 章已全部缓存在本地，无需重复下载。如需检查最新连载章节，请先点击「刷新目录」。"
                    } else if result.skippedAlreadyCached > 0 {
                        msg = "增量缓存完成！已跳过已缓存的 \(result.skippedAlreadyCached) 章，本次新增 \(result.downloaded) 章，\(scopeLabel)共 \(result.total) 章均可离线阅读。"
                    } else if !includeIllustrations {
                        msg = "《\(book.title)》共 \(result.total) 章正文已全部缓存在本地（已跳过插图），现可极速离线阅读文字。"
                    } else {
                        msg = "《\(book.title)》共 \(result.total) 章（含插图）已全部缓存在本地，现可完全离线阅读。"
                    }
                } else {
                    title = result.stoppedEarlyDueToErrors ? "离线缓存已暂停（可断点续传）" : "部分章节缓存完成"
                    let reason = result.stoppedEarlyDueToErrors ? "因网络波动或站点流控已自动暂停，" : ""
                    msg = "累计已缓存 \(result.cachedTotal)/\(result.total) 章（跳过已缓 \(result.skippedAlreadyCached) 章，本次新增 \(result.downloaded) 章）。\(reason)剩余 \(result.remainingUncached) 章下次点击「继续缓存」将直接续传，不会从头下载。"
                }
                self.showAlert(title: title, message: msg)
            }
        }
    }

    // MARK: - Local Import & Book Actions

    @objc private func onImportBook() {
        var types: [UTType] = [.plainText]
        if let epubType = UTType(filenameExtension: "epub") {
            types.append(epubType)
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        do {
            let book = try store.importBook(from: url)
            reloadBooks()

            let cfg = store.loadWebDAVConfig()
            if cfg.isEnabled && cfg.isConfigured && cfg.autoUploadBooks && book.remoteFileName == nil && !syncManager.isAutoSyncPausedForSession {
                busyBookStatuses[book.id] = "正在上传…"
                collectionView.reloadData()
                Task {
                    do {
                        _ = try await self.syncManager.uploadBookFile(book)
                        await MainActor.run {
                            self.busyBookStatuses.removeValue(forKey: book.id)
                            self.reloadBooks()
                        }
                    } catch {
                        await MainActor.run {
                            self.busyBookStatuses.removeValue(forKey: book.id)
                            self.reloadBooks()
                            self.showAlert(title: "自动上传失败", message: error.localizedDescription)
                        }
                    }
                }
            }
        } catch {
            showAlert(title: "导入失败", message: error.localizedDescription)
        }
    }

    private func downloadAndOpenCloudBook(_ book: Book) {
        guard busyBookStatuses[book.id] == nil else { return }
        busyBookStatuses[book.id] = "正在下载…"
        collectionView.reloadData()

        Task {
            do {
                let localBook = try await syncManager.downloadBookFile(book)
                await MainActor.run {
                    self.busyBookStatuses.removeValue(forKey: book.id)
                    self.reloadBooks()
                    self.openLocalBook(localBook)
                }
            } catch {
                await MainActor.run {
                    self.busyBookStatuses.removeValue(forKey: book.id)
                    self.collectionView.reloadData()
                    self.showAlert(title: "云端下载失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func openLocalBook(_ book: Book) {
        guard openingBookId == nil, busyBookStatuses[book.id] == nil else { return }
        openingBookId = book.id
        let storeRef = self.store

        // Only display a loading overlay if parsing takes longer than 120ms, avoiding flicker on instant opens
        let spinnerWorkItem = DispatchWorkItem { [weak self] in
            guard let self, self.openingBookId == book.id else { return }
            self.busyBookStatuses[book.id] = "正在打开…"
            self.collectionView.reloadData()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: spinnerWorkItem)

        Task.detached(priority: .userInitiated) {
            do {
                let prepared = storeRef.ensureSyncKey(for: book)
                let dataSource = try BookParserFactory.makeDataSource(for: prepared, store: storeRef)
                if prepared.isWenku8, !dataSource.chapters.isEmpty {
                    let saved = storeRef.loadProgress(for: prepared.id, syncKey: prepared.syncKey)
                    let startIdx = max(0, min(saved?.chapterIndex ?? 0, dataSource.chapters.count - 1))
                    _ = dataSource.loadChapterContent(at: startIdx)
                }
                await MainActor.run { [weak self] in
                    spinnerWorkItem.cancel()
                    guard let self else { return }
                    let wasShowingSpinner = (self.busyBookStatuses.removeValue(forKey: book.id) != nil)
                    self.openingBookId = nil
                    if wasShowingSpinner {
                        self.collectionView.reloadData()
                    }
                    let readerVC = ReaderViewController(book: prepared, dataSource: dataSource, store: storeRef)
                    self.navigationController?.pushViewController(readerVC, animated: true)
                }
            } catch {
                await MainActor.run { [weak self] in
                    spinnerWorkItem.cancel()
                    guard let self else { return }
                    let wasShowingSpinner = (self.busyBookStatuses.removeValue(forKey: book.id) != nil)
                    self.openingBookId = nil
                    if wasShowingSpinner {
                        self.collectionView.reloadData()
                    }
                    self.showAlert(title: "无法打开书籍", message: error.localizedDescription)
                }
            }
        }
    }

    private func uploadBookManually(_ book: Book) {
        guard busyBookStatuses[book.id] == nil else { return }
        busyBookStatuses[book.id] = "正在上传…"
        collectionView.reloadData()
        Task {
            do {
                _ = try await syncManager.uploadBookFile(book)
                await MainActor.run {
                    self.busyBookStatuses.removeValue(forKey: book.id)
                    self.reloadBooks()
                }
            } catch {
                await MainActor.run {
                    self.busyBookStatuses.removeValue(forKey: book.id)
                    self.reloadBooks()
                    self.showAlert(title: "上传失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func confirmDeleteFromCloud(_ book: Book) {
        let alert = UIAlertController(
            title: "删除云端书籍",
            message: "确定要从 WebDAV 服务器删除《\(book.title)》的原文件、阅读进度和书签吗？\(book.isCloudOnly ? "" : "（手机本地文件会保留）")",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "删除云端", style: .destructive) { [weak self] _ in
            guard let self else { return }
            Task {
                do {
                    try await self.syncManager.deleteBookFromCloud(book)
                    await MainActor.run {
                        self.reloadBooks()
                    }
                } catch {
                    await MainActor.run {
                        self.showAlert(title: "删除云端失败", message: error.localizedDescription)
                    }
                }
            }
        })
        present(alert, animated: true)
    }

    private func showAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default))
        present(alert, animated: true)
    }

    // MARK: - UICollectionViewDataSource & DelegateFlowLayout

    public func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        books.count
    }

    public func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let book = books[indexPath.item]
        let progress = store.loadProgress(for: book.id, syncKey: book.syncKey)
        let cover = BookCoverRenderer.shared.coverImage(for: book, store: store)
        let busyStatus = busyBookStatuses[book.id]
        let cacheStatus = wenkuCacheStatusMap[book.id]

        if layoutMode == .grid {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ShelfGridBookCell.reuseID, for: indexPath) as! ShelfGridBookCell
            cell.configure(book: book, cover: cover, progress: progress, busyStatus: busyStatus, wenkuCache: cacheStatus)
            return cell
        } else {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ShelfListBookCell.reuseID, for: indexPath) as! ShelfListBookCell
            cell.configure(book: book, cover: cover, progress: progress, busyStatus: busyStatus, wenkuCache: cacheStatus)
            cell.onMoreTapped = { [weak self] sourceView in
                self?.presentActionSheet(for: book, sourceView: sourceView)
            }
            return cell
        }
    }

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        let book = books[indexPath.item]
        if book.isCloudOnly {
            downloadAndOpenCloudBook(book)
        } else {
            openLocalBook(book)
        }
    }

    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, insetForSectionAt section: Int) -> UIEdgeInsets {
        layoutMode == .grid
            ? UIEdgeInsets(top: 14, left: 18, bottom: 28, right: 18)
            : UIEdgeInsets(top: 10, left: 16, bottom: 28, right: 16)
    }

    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, minimumInteritemSpacingForSectionAt section: Int) -> CGFloat {
        layoutMode == .grid ? 16 : 0
    }

    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, minimumLineSpacingForSectionAt section: Int) -> CGFloat {
        layoutMode == .grid ? 22 : 12
    }

    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        let width = collectionView.bounds.width
        if layoutMode == .grid {
            let cols: CGFloat = width >= 680 ? 5 : 3
            let horizontalPadding: CGFloat = 36
            let spacing: CGFloat = 16 * (cols - 1)
            let itemW = floor((width - horizontalPadding - spacing) / cols)
            let coverH = round(itemW * 1.33)
            return CGSize(width: itemW, height: coverH + 56)
        } else {
            return CGSize(width: max(200, width - 32), height: 96)
        }
    }

    // MARK: - Native Long-Press Context Menu (Grid & List)

    public func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        let book = books[indexPath.item]
        let cfg = store.loadWebDAVConfig()
        let webdavReady = cfg.isEnabled && cfg.isConfigured

        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            var items: [UIMenuElement] = []

            let openTitle = book.isCloudOnly ? "下载并阅读" : "打开阅读"
            let openIcon = book.isCloudOnly ? "icloud.and.arrow.down" : "book"
            items.append(UIAction(title: openTitle, image: UIImage(systemName: openIcon)) { _ in
                if book.isCloudOnly {
                    self.downloadAndOpenCloudBook(book)
                } else {
                    self.openLocalBook(book)
                }
            })

            items.append(UIAction(title: "重命名", image: UIImage(systemName: "pencil")) { _ in
                self.presentRenameAlert(for: book)
            })

            if book.isWenku8, let aid = book.wenkuAid {
                let cacheInfo = self.wenkuCacheStatusMap[book.id]
                let cacheTitle: String
                let cacheIcon: String
                if let cacheInfo, cacheInfo.isFullyCached {
                    cacheTitle = "已全本离线缓存 (\(cacheInfo.total)章)"
                    cacheIcon = "checkmark.circle.fill"
                } else if let cacheInfo, cacheInfo.isTextOnlyFullyCached {
                    cacheTitle = "文字已缓存（可补缓 \(cacheInfo.remainingIllustrations) 章插图）"
                    cacheIcon = "checkmark.circle"
                } else if let cacheInfo, cacheInfo.hasPartialCache {
                    let remain = cacheInfo.remainingAll
                    cacheTitle = "继续缓存剩余 \(remain) 章（已缓 \(cacheInfo.cached)/\(cacheInfo.total)）"
                    cacheIcon = "arrow.down.circle"
                } else {
                    cacheTitle = "缓存全本离线阅读"
                    cacheIcon = "arrow.down.circle"
                }
                items.append(UIAction(title: cacheTitle, image: UIImage(systemName: cacheIcon)) { _ in
                    self.promptAndCacheWenku8Chapters(book)
                })
                items.append(UIAction(title: "刷新目录（检查更新）", image: UIImage(systemName: "arrow.clockwise")) { _ in
                    self.refreshWenku8Catalog(book)
                })
                items.append(UIAction(title: "在文库网页打开", image: UIImage(systemName: "safari")) { _ in
                    let host = self.store.loadWenku8Manifest(forAid: aid)?.metadata.preferredHost ?? Wenku8Client.defaultHost
                    self.openWenku8Browser(initialURL: Wenku8Client.bookDetailURL(aid: aid, host: host))
                })
            }

            if webdavReady && !book.isCloudOnly && !book.isWenku8 && book.remoteFileName == nil {
                items.append(UIAction(title: "上传到云端", image: UIImage(systemName: "icloud.and.arrow.up")) { _ in
                    self.uploadBookManually(book)
                })
            }

            var deleteItems: [UIAction] = []
            if !book.isCloudOnly {
                deleteItems.append(UIAction(title: "删除本地", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    self.store.deleteBook(book)
                    self.reloadBooks()
                })
            }
            if webdavReady && book.remoteFileName != nil {
                deleteItems.append(UIAction(title: "删除云端", image: UIImage(systemName: "icloud.slash"), attributes: .destructive) { _ in
                    self.confirmDeleteFromCloud(book)
                })
            }
            if !deleteItems.isEmpty {
                items.append(UIMenu(title: "", options: .displayInline, children: deleteItems))
            }

            return UIMenu(title: book.title, children: items)
        }
    }

    private func presentActionSheet(for book: Book, sourceView: UIView) {
        let cfg = store.loadWebDAVConfig()
        let webdavReady = cfg.isEnabled && cfg.isConfigured

        let sheet = UIAlertController(title: book.title, message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "重命名", style: .default) { [weak self] _ in
            self?.presentRenameAlert(for: book)
        })
        if book.isWenku8, let aid = book.wenkuAid {
            let cacheInfo = wenkuCacheStatusMap[book.id]
            let cacheTitle: String
            if let cacheInfo, cacheInfo.isFullyCached {
                cacheTitle = "已全本离线缓存 (\(cacheInfo.total)章)"
            } else if let cacheInfo, cacheInfo.isTextOnlyFullyCached {
                cacheTitle = "文字已缓存（可补缓 \(cacheInfo.remainingIllustrations) 章插图）"
            } else if let cacheInfo, cacheInfo.hasPartialCache {
                let remain = cacheInfo.remainingAll
                cacheTitle = "继续缓存剩余 \(remain) 章（已缓 \(cacheInfo.cached)/\(cacheInfo.total)）"
            } else {
                cacheTitle = "缓存全本离线阅读"
            }
            sheet.addAction(UIAlertAction(title: cacheTitle, style: .default) { [weak self] _ in
                self?.promptAndCacheWenku8Chapters(book, sourceView: sourceView)
            })
            sheet.addAction(UIAlertAction(title: "刷新目录（检查更新）", style: .default) { [weak self] _ in
                self?.refreshWenku8Catalog(book)
            })
            sheet.addAction(UIAlertAction(title: "在文库网页打开", style: .default) { [weak self] _ in
                guard let self else { return }
                let host = self.store.loadWenku8Manifest(forAid: aid)?.metadata.preferredHost ?? Wenku8Client.defaultHost
                self.openWenku8Browser(initialURL: Wenku8Client.bookDetailURL(aid: aid, host: host))
            })
        }
        if webdavReady && !book.isCloudOnly && !book.isWenku8 && book.remoteFileName == nil {
            sheet.addAction(UIAlertAction(title: "上传到云端", style: .default) { [weak self] _ in
                self?.uploadBookManually(book)
            })
        }
        if !book.isCloudOnly {
            sheet.addAction(UIAlertAction(title: "删除本地", style: .destructive) { [weak self] _ in
                self?.store.deleteBook(book)
                self?.reloadBooks()
            })
        }
        if webdavReady && book.remoteFileName != nil {
            sheet.addAction(UIAlertAction(title: "删除云端", style: .destructive) { [weak self] _ in
                self?.confirmDeleteFromCloud(book)
            })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))

        if let popover = sheet.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        present(sheet, animated: true)
    }

    private func presentRenameAlert(for book: Book) {
        let alert = UIAlertController(title: "重命名书籍", message: nil, preferredStyle: .alert)
        alert.addTextField { textField in
            textField.text = book.title
            textField.placeholder = "请输入新书名"
            textField.clearButtonMode = .whileEditing
            textField.returnKeyType = .done
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self, weak alert] _ in
            guard let self, let raw = alert?.textFields?.first?.text else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != book.title else { return }
            if let updated = self.store.renameBook(id: book.id, syncKey: book.syncKey, newTitle: trimmed) {
                self.reloadBooks()
                self.syncManager.syncBookMetadataIfEnabled(updated)
            }
        })
        present(alert, animated: true)
    }
}

// MARK: - Wenku8 Offline Cache Status

private struct Wenku8CacheStatus {
    let cached: Int
    let total: Int
    let cachedText: Int
    let totalText: Int

    var hasIllustrationChapters: Bool { total > totalText }
    var isFullyCached: Bool { total > 0 && cached >= total }
    var isTextOnlyFullyCached: Bool { totalText > 0 && cachedText >= totalText && cached < total }
    var hasPartialCache: Bool { cached > 0 && !isFullyCached && !isTextOnlyFullyCached }
    var remainingAll: Int { max(0, total - cached) }
    var remainingText: Int { max(0, totalText - cachedText) }
    var remainingIllustrations: Int { max(0, (total - totalText) - (cached - cachedText)) }
}

// MARK: - 3-Column Editorial Grid Cell

private final class ShelfGridBookCell: UICollectionViewCell {
    static let reuseID = "ShelfGridBookCell"

    private let coverShadowView = UIView()
    private let coverImageView = UIImageView()
    private let sourceBadgeLabel = UILabel()
    private let offlineBadgeLabel = UILabel()
    private let cloudBadgeBg = UIView()
    private let cloudBadgeIcon = UIImageView()
    private let progressTrack = UIView()
    private let progressFill = UIView()
    private let downloadingOverlay = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let metaLabel = UILabel()

    private var currentProgress: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)

        coverShadowView.layer.shadowColor = UIColor.black.cgColor
        coverShadowView.layer.shadowOpacity = 0.16
        coverShadowView.layer.shadowRadius = 7
        coverShadowView.layer.shadowOffset = CGSize(width: 0, height: 4)
        contentView.addSubview(coverShadowView)

        coverImageView.contentMode = .scaleAspectFill
        coverImageView.layer.cornerRadius = 7
        coverImageView.clipsToBounds = true
        coverShadowView.addSubview(coverImageView)

        // Distinct source badge at top-left of cover (blue "文库" vs neutral "TXT"/"EPUB")
        sourceBadgeLabel.font = UIFont.systemFont(ofSize: 9.5, weight: .bold)
        sourceBadgeLabel.textColor = .white
        sourceBadgeLabel.textAlignment = .center
        sourceBadgeLabel.layer.cornerRadius = 5
        sourceBadgeLabel.clipsToBounds = true
        coverImageView.addSubview(sourceBadgeLabel)

        // Vivid green "已缓存" badge at top-right of cover for fully cached Wenku8 books
        offlineBadgeLabel.font = UIFont.systemFont(ofSize: 9.5, weight: .bold)
        offlineBadgeLabel.textColor = .white
        offlineBadgeLabel.textAlignment = .center
        offlineBadgeLabel.backgroundColor = UIColor(hex: "#16A34A").withAlphaComponent(0.94)
        offlineBadgeLabel.text = "已缓存"
        offlineBadgeLabel.layer.cornerRadius = 5
        offlineBadgeLabel.clipsToBounds = true
        offlineBadgeLabel.isHidden = true
        coverImageView.addSubview(offlineBadgeLabel)

        // Subtle frosted cloud badge at top-right of cover (local WebDAV books only)
        cloudBadgeBg.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        cloudBadgeBg.layer.cornerRadius = 10
        cloudBadgeBg.clipsToBounds = true
        coverImageView.addSubview(cloudBadgeBg)

        cloudBadgeIcon.contentMode = .scaleAspectFit
        cloudBadgeIcon.tintColor = .white
        cloudBadgeBg.addSubview(cloudBadgeIcon)

        // Sleek reading progress bar along bottom edge of cover
        progressTrack.backgroundColor = UIColor.black.withAlphaComponent(0.18)
        progressFill.backgroundColor = UIColor(hex: "#ED424B")
        coverImageView.addSubview(progressTrack)
        progressTrack.addSubview(progressFill)

        // Download overlay
        downloadingOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        downloadingOverlay.isHidden = true
        spinner.color = .white
        downloadingOverlay.addSubview(spinner)
        coverImageView.addSubview(downloadingOverlay)

        titleLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)

        metaLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        metaLabel.textColor = .secondaryLabel
        contentView.addSubview(metaLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(withDuration: 0.16) {
                self.coverShadowView.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.96, y: 0.96) : .identity
            }
        }
    }

    func configure(book: Book, cover: UIImage, progress: ReadingProgress?, busyStatus: String?, wenkuCache: Wenku8CacheStatus?) {
        coverImageView.image = cover
        titleLabel.text = book.title

        let pct = CGFloat(progress?.overallProgress ?? 0)
        currentProgress = pct
        progressTrack.isHidden = (pct <= 0.001)

        if let busyStatus {
            metaLabel.text = busyStatus
            downloadingOverlay.isHidden = false
            spinner.startAnimating()
        } else {
            downloadingOverlay.isHidden = true
            spinner.stopAnimating()
            if book.isCloudOnly {
                metaLabel.text = "云端 · 点击下载"
            } else if let p = progress, p.overallProgress > 0.001 {
                metaLabel.text = String(format: "已读 %.1f%%", p.overallProgress * 100.0)
            } else {
                metaLabel.text = "未读"
            }
        }

        if book.isWenku8 {
            sourceBadgeLabel.text = "文库"
            sourceBadgeLabel.backgroundColor = UIColor(hex: "#2563EB").withAlphaComponent(0.92)
            if let wenkuCache, wenkuCache.isFullyCached {
                offlineBadgeLabel.isHidden = false
                offlineBadgeLabel.text = "已缓存"
                offlineBadgeLabel.backgroundColor = UIColor(hex: "#16A34A").withAlphaComponent(0.94)
            } else if let wenkuCache, wenkuCache.isTextOnlyFullyCached {
                offlineBadgeLabel.isHidden = false
                offlineBadgeLabel.text = "文字已缓"
                offlineBadgeLabel.backgroundColor = UIColor(hex: "#0D9488").withAlphaComponent(0.94)
            } else if let wenkuCache, wenkuCache.hasPartialCache {
                offlineBadgeLabel.isHidden = false
                offlineBadgeLabel.text = "\(wenkuCache.cached)/\(wenkuCache.total)"
                offlineBadgeLabel.backgroundColor = UIColor(hex: "#D97706").withAlphaComponent(0.92)
            } else {
                offlineBadgeLabel.isHidden = true
            }
        } else {
            sourceBadgeLabel.text = (book.format == .epub) ? "EPUB" : "TXT"
            sourceBadgeLabel.backgroundColor = UIColor.black.withAlphaComponent(0.58)
            offlineBadgeLabel.isHidden = true
        }

        if book.isWenku8 {
            cloudBadgeBg.isHidden = true
        } else if book.isCloudOnly {
            cloudBadgeBg.isHidden = false
            cloudBadgeIcon.image = UIImage(systemName: "icloud.and.arrow.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        } else if book.remoteFileName != nil {
            cloudBadgeBg.isHidden = false
            cloudBadgeIcon.image = UIImage(systemName: "checkmark.icloud", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        } else {
            cloudBadgeBg.isHidden = true
        }

        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        let coverH = round(w * 1.33)

        coverShadowView.frame = CGRect(x: 0, y: 0, width: w, height: coverH)
        coverShadowView.layer.shadowPath = UIBezierPath(roundedRect: coverShadowView.bounds, cornerRadius: 7).cgPath
        coverImageView.frame = coverShadowView.bounds

        let badgeW: CGFloat = (sourceBadgeLabel.text == "EPUB") ? 36 : 30
        sourceBadgeLabel.frame = CGRect(x: 6, y: 6, width: badgeW, height: 17)
        if !offlineBadgeLabel.isHidden {
            offlineBadgeLabel.sizeToFit()
            let offW = max(38, min(w - badgeW - 18, ceil(offlineBadgeLabel.bounds.width) + 10))
            offlineBadgeLabel.frame = CGRect(x: w - offW - 6, y: 6, width: offW, height: 17)
        }

        cloudBadgeBg.frame = CGRect(x: w - 25, y: 6, width: 20, height: 20)
        cloudBadgeIcon.frame = CGRect(x: 3.5, y: 3.5, width: 13, height: 13)

        progressTrack.frame = CGRect(x: 0, y: coverH - 3, width: w, height: 3)
        progressFill.frame = CGRect(x: 0, y: 0, width: w * max(0, min(1, currentProgress)), height: 3)

        downloadingOverlay.frame = coverImageView.bounds
        spinner.center = CGPoint(x: coverImageView.bounds.midX, y: coverImageView.bounds.midY)

        let titleTop = coverH + 7
        let titleMaxSize = CGSize(width: w, height: 34)
        let titleMeasured = titleLabel.sizeThatFits(titleMaxSize)
        titleLabel.frame = CGRect(x: 1, y: titleTop, width: w - 2, height: min(34, ceil(titleMeasured.height)))
        metaLabel.frame = CGRect(x: 1, y: titleLabel.frame.maxY + 3, width: w - 2, height: 14)
    }
}

// MARK: - Spacious Editorial List Card Cell

private final class ShelfListBookCell: UICollectionViewCell {
    static let reuseID = "ShelfListBookCell"
    var onMoreTapped: ((UIView) -> Void)?

    private let cardView = UIView()
    private let coverShadowView = UIView()
    private let coverImageView = UIImageView()
    private let titleLabel = UILabel()
    private let sourceTagLabel = UILabel()
    private let offlineTagLabel = UILabel()
    private let authorLabel = UILabel()
    private let progressTrack = UIView()
    private let progressFill = UIView()
    private let statusLabel = UILabel()
    private let cloudIcon = UIImageView()
    private let moreButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var currentProgress: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)

        cardView.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(hex: "#1A1A1A") : .white
        }
        cardView.layer.cornerRadius = 14
        cardView.layer.shadowColor = UIColor.black.cgColor
        cardView.layer.shadowOpacity = 0.05
        cardView.layer.shadowRadius = 8
        cardView.layer.shadowOffset = CGSize(width: 0, height: 2)
        contentView.addSubview(cardView)

        coverShadowView.layer.shadowColor = UIColor.black.cgColor
        coverShadowView.layer.shadowOpacity = 0.14
        coverShadowView.layer.shadowRadius = 5
        coverShadowView.layer.shadowOffset = CGSize(width: 0, height: 2)
        cardView.addSubview(coverShadowView)

        coverImageView.contentMode = .scaleAspectFill
        coverImageView.layer.cornerRadius = 5
        coverImageView.clipsToBounds = true
        coverShadowView.addSubview(coverImageView)

        titleLabel.font = UIFont.systemFont(ofSize: 15.5, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        cardView.addSubview(titleLabel)

        sourceTagLabel.font = UIFont.systemFont(ofSize: 10.5, weight: .semibold)
        sourceTagLabel.textAlignment = .center
        sourceTagLabel.layer.cornerRadius = 4.5
        sourceTagLabel.clipsToBounds = true
        cardView.addSubview(sourceTagLabel)

        offlineTagLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        offlineTagLabel.textAlignment = .center
        offlineTagLabel.layer.cornerRadius = 4.5
        offlineTagLabel.clipsToBounds = true
        offlineTagLabel.isHidden = true
        cardView.addSubview(offlineTagLabel)

        authorLabel.font = UIFont.systemFont(ofSize: 12.5)
        authorLabel.textColor = .secondaryLabel
        cardView.addSubview(authorLabel)

        progressTrack.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.10) : UIColor(white: 0, alpha: 0.07)
        }
        progressTrack.layer.cornerRadius = 1.5
        progressTrack.clipsToBounds = true
        progressFill.backgroundColor = UIColor(hex: "#ED424B")
        progressTrack.addSubview(progressFill)
        cardView.addSubview(progressTrack)

        statusLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        statusLabel.textColor = .secondaryLabel
        cardView.addSubview(statusLabel)

        cloudIcon.contentMode = .scaleAspectFit
        cardView.addSubview(cloudIcon)

        moreButton.setImage(UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)), for: .normal)
        moreButton.tintColor = .tertiaryLabel
        moreButton.addTarget(self, action: #selector(handleMore), for: .touchUpInside)
        cardView.addSubview(moreButton)

        spinner.hidesWhenStopped = true
        cardView.addSubview(spinner)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(book: Book, cover: UIImage, progress: ReadingProgress?, busyStatus: String?, wenkuCache: Wenku8CacheStatus?) {
        coverImageView.image = cover
        titleLabel.text = book.title
        authorLabel.text = book.author

        if book.isWenku8 {
            sourceTagLabel.text = "轻小说文库"
            sourceTagLabel.textColor = UIColor { trait in
                trait.userInterfaceStyle == .dark ? UIColor(hex: "#60A5FA") : UIColor(hex: "#1D4ED8")
            }
            sourceTagLabel.backgroundColor = UIColor { trait in
                trait.userInterfaceStyle == .dark ? UIColor(hex: "#1E3A5F") : UIColor(hex: "#E8F0FE")
            }
            if let wenkuCache, wenkuCache.isFullyCached {
                offlineTagLabel.isHidden = false
                offlineTagLabel.text = "已缓存"
                offlineTagLabel.textColor = UIColor { trait in
                    trait.userInterfaceStyle == .dark ? UIColor(hex: "#4ADE80") : UIColor(hex: "#15803D")
                }
                offlineTagLabel.backgroundColor = UIColor { trait in
                    trait.userInterfaceStyle == .dark ? UIColor(hex: "#14532D") : UIColor(hex: "#DCFCE7")
                }
            } else if let wenkuCache, wenkuCache.isTextOnlyFullyCached {
                offlineTagLabel.isHidden = false
                offlineTagLabel.text = "文字已缓存"
                offlineTagLabel.textColor = UIColor { trait in
                    trait.userInterfaceStyle == .dark ? UIColor(hex: "#2DD4BF") : UIColor(hex: "#0F766E")
                }
                offlineTagLabel.backgroundColor = UIColor { trait in
                    trait.userInterfaceStyle == .dark ? UIColor(hex: "#134E4A") : UIColor(hex: "#CCFBF1")
                }
            } else if let wenkuCache, wenkuCache.hasPartialCache {
                offlineTagLabel.isHidden = false
                offlineTagLabel.text = "已缓 \(wenkuCache.cached)/\(wenkuCache.total)"
                offlineTagLabel.textColor = .secondaryLabel
                offlineTagLabel.backgroundColor = UIColor { trait in
                    trait.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.10) : UIColor(white: 0, alpha: 0.06)
                }
            } else {
                offlineTagLabel.isHidden = true
            }
        } else {
            sourceTagLabel.text = (book.format == .epub) ? "本地 EPUB" : "本地 TXT"
            sourceTagLabel.textColor = .secondaryLabel
            sourceTagLabel.backgroundColor = UIColor { trait in
                trait.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.10) : UIColor(white: 0, alpha: 0.06)
            }
            offlineTagLabel.isHidden = true
        }

        let pct = CGFloat(progress?.overallProgress ?? 0)
        currentProgress = pct

        if let busyStatus {
            statusLabel.text = busyStatus
            spinner.startAnimating()
            moreButton.isHidden = true
            cloudIcon.isHidden = true
        } else {
            spinner.stopAnimating()
            moreButton.isHidden = false
            if book.isCloudOnly {
                statusLabel.text = "云端书籍 · 点击下载"
                cloudIcon.isHidden = false
                cloudIcon.image = UIImage(systemName: "icloud.and.arrow.down")
                cloudIcon.tintColor = .systemBlue
            } else {
                if let p = progress, p.overallProgress > 0.001 {
                    statusLabel.text = String(format: "已读 %.1f%%", p.overallProgress * 100.0)
                } else {
                    statusLabel.text = "未开始阅读"
                }
                if !book.isWenku8 && book.remoteFileName != nil {
                    cloudIcon.isHidden = false
                    cloudIcon.image = UIImage(systemName: "checkmark.icloud")
                    cloudIcon.tintColor = .systemGreen
                } else {
                    cloudIcon.isHidden = true
                }
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cardView.frame = contentView.bounds
        let w = cardView.bounds.width
        let h = cardView.bounds.height

        let coverH: CGFloat = h - 22
        let coverW: CGFloat = round(coverH * 0.74)
        coverShadowView.frame = CGRect(x: 14, y: 11, width: coverW, height: coverH)
        coverShadowView.layer.shadowPath = UIBezierPath(roundedRect: coverShadowView.bounds, cornerRadius: 5).cgPath
        coverImageView.frame = coverShadowView.bounds

        moreButton.frame = CGRect(x: w - 42, y: (h - 36) / 2, width: 34, height: 36)
        spinner.center = moreButton.center

        let textX = coverShadowView.frame.maxX + 14
        let textW = moreButton.frame.minX - textX - 6

        titleLabel.frame = CGRect(x: textX, y: 13, width: textW, height: 21)

        sourceTagLabel.sizeToFit()
        let tagW = ceil(sourceTagLabel.bounds.width) + 12
        let tagY = titleLabel.frame.maxY + 4
        sourceTagLabel.frame = CGRect(x: textX, y: tagY, width: tagW, height: 17)
        var authorX = sourceTagLabel.frame.maxX + 7
        if !offlineTagLabel.isHidden {
            offlineTagLabel.sizeToFit()
            let offW = ceil(offlineTagLabel.bounds.width) + 12
            offlineTagLabel.frame = CGRect(x: sourceTagLabel.frame.maxX + 5, y: tagY, width: offW, height: 17)
            authorX = offlineTagLabel.frame.maxX + 7
        }
        authorLabel.frame = CGRect(x: authorX, y: tagY, width: max(20, textX + textW - authorX), height: 17)

        progressTrack.frame = CGRect(x: textX, y: sourceTagLabel.frame.maxY + 11, width: textW - 12, height: 3)
        progressFill.frame = CGRect(x: 0, y: 0, width: progressTrack.bounds.width * max(0, min(1, currentProgress)), height: 3)

        var statusX = textX
        if !cloudIcon.isHidden {
            cloudIcon.frame = CGRect(x: textX, y: progressTrack.frame.maxY + 6, width: 15, height: 14)
            statusX = cloudIcon.frame.maxX + 5
        }
        statusLabel.frame = CGRect(x: statusX, y: progressTrack.frame.maxY + 6, width: max(40, textW - (statusX - textX)), height: 15)
    }

    @objc private func handleMore() {
        onMoreTapped?(moreButton)
    }
}
#endif
