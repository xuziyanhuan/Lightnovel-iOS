#if canImport(UIKit)
import UIKit
import WebKit

/// In-app `WKWebView` browser for Wenku8 (Scheme A):
/// - Users browse, log in, and search directly on `www.wenku8.net` / `www.wenku8.cc` using the real system WebView
///   (cookies persist in `WKWebsiteDataStore.default()`).
/// - Whenever a book or chapter URL (`/book/{aid}.htm` or `/novel/{dir}/{aid}/...`) is visited, a bottom action bar
///   automatically slides in so the user can add the novel to the shelf or jump straight into `PureReader`'s native reader.
/// - Also provides a direct "书号直达" (AID / URL paste) shortcut in the navigation bar.
public final class Wenku8BrowserViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private let store: ReadingStore
    private let client: Wenku8Client
    private let initialURL: URL?

    /// Invoked after the user taps "立即阅读" and the novel manifest is saved locally.
    public var onOpenWenku8Book: ((Book) -> Void)?

    private var currentHost: String = Wenku8Client.defaultHost
    private var webView: WKWebView!
    private let progressView = UIProgressView(progressViewStyle: .bar)
    private let toolbarView = UIView()
    private let backBtn = UIButton(type: .system)
    private let forwardBtn = UIButton(type: .system)
    private let reloadBtn = UIButton(type: .system)
    private let homeBtn = UIButton(type: .system)

    // Bottom detected-book bar
    private let detectBar = UIView()
    private let detectTitleLabel = UILabel()
    private let detectSubtitleLabel = UILabel()
    private let addShelfButton = UIButton(type: .system)
    private let readNowButton = UIButton(type: .system)
    private let busySpinner = UIActivityIndicatorView(style: .medium)

    private var detectedAid: Int?
    private var detectedMetadata: Wenku8BookMetadata?
    private var detectedCatalog: [Wenku8ChapterEntry]?
    private var metadataFetchTask: Task<Void, Never>?
    private var isImportingBook = false

    private var progressObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var canGoBackObservation: NSKeyValueObservation?
    private var canGoForwardObservation: NSKeyValueObservation?

    public init(
        initialURL: URL? = nil,
        store: ReadingStore = .shared,
        client: Wenku8Client = .shared
    ) {
        self.initialURL = initialURL
        self.store = store
        self.client = client
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        metadataFetchTask?.cancel()
        progressObservation?.invalidate()
        urlObservation?.invalidate()
        canGoBackObservation?.invalidate()
        canGoForwardObservation?.invalidate()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = "轻小说文库"
        view.backgroundColor = .systemBackground
        navigationItem.largeTitleDisplayMode = .never

        setupNavigationItems()
        setupWebView()
        setupToolbar()
        setupDetectBar()
        setupObservers()

        let startURL = initialURL ?? URL(string: "https://\(currentHost)/index.php")!
        if let h = startURL.host?.lowercased(), h.contains("wenku8") {
            currentHost = h
        }
        webView.load(URLRequest(url: startURL))
        inspectURL(startURL)
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        refreshDetectBarButtons()
    }

    // MARK: - UI Setup

    private func setupNavigationItems() {
        let aidInputItem = UIBarButtonItem(
            image: UIImage(systemName: "number.circle"),
            style: .plain,
            target: self,
            action: #selector(onPromptAidInput)
        )
        aidInputItem.accessibilityLabel = "输入书号或链接"

        let hostMenu = UIMenu(title: "文库站点", children: [
            UIAction(title: "高速直连站 (www.wenku8.cc)", image: UIImage(systemName: "bolt.horizontal.circle")) { [weak self] _ in
                self?.switchHost(to: Wenku8Client.defaultHost)
            },
            UIAction(title: "备用主站 (www.wenku8.net)", image: UIImage(systemName: "globe")) { [weak self] _ in
                self?.switchHost(to: Wenku8Client.fallbackHost)
            },
            UIAction(title: "打开登录页", image: UIImage(systemName: "person.crop.circle")) { [weak self] _ in
                guard let self, let url = URL(string: "https://\(self.currentHost)/login.php") else { return }
                self.webView.load(URLRequest(url: url))
            }
        ])
        let moreItem = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: hostMenu)
        navigationItem.rightBarButtonItems = [moreItem, aidInputItem]
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true

        // Wenku8's search form uses `<form method="post" action="/so.php" target="_blank">`.
        // In WKWebView, `target="_blank"` POST submissions route through `createWebViewWith` where
        // WebKit strips `httpBody` if loaded manually, causing `/so.php` to receive an empty GET
        // and return a blank 200 white screen. Rewriting form targets to `_self` lets WebKit submit
        // the native GBK-encoded POST body intact inside the main frame and follow the 302 redirect.
        let sameTabFormScript = """
        (function() {
            function rewriteFormTarget(form) {
                if (!form || !form.getAttribute) return;
                var t = (form.getAttribute('target') || '').toLowerCase();
                if (t === '_blank' || t === '_new') {
                    form.setAttribute('target', '_self');
                }
            }
            function normalizeAll(root) {
                if (!root || !root.querySelectorAll) return;
                var forms = root.querySelectorAll('form[target]');
                for (var i = 0; i < forms.length; i++) {
                    rewriteFormTarget(forms[i]);
                }
            }
            normalizeAll(document);
            document.addEventListener('DOMContentLoaded', function() { normalizeAll(document); });
            document.addEventListener('submit', function(e) { rewriteFormTarget(e.target); }, true);
            document.addEventListener('click', function(e) {
                var el = e.target;
                while (el && el.tagName !== 'BUTTON' && el.tagName !== 'INPUT') {
                    el = el.parentElement;
                }
                if (el) {
                    var ft = (el.getAttribute('formtarget') || '').toLowerCase();
                    if (ft === '_blank' || ft === '_new') {
                        el.setAttribute('formtarget', '_self');
                    }
                    if (el.form) rewriteFormTarget(el.form);
                }
            }, true);
            if (window.HTMLFormElement && HTMLFormElement.prototype.submit) {
                var origSubmit = HTMLFormElement.prototype.submit;
                HTMLFormElement.prototype.submit = function() {
                    rewriteFormTarget(this);
                    return origSubmit.call(this);
                };
            }
        })();
        """
        let userScript = WKUserScript(source: sameTabFormScript, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        config.userContentController.addUserScript(userScript)

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)

        progressView.tintColor = UIColor(hex: "#ED424B")
        progressView.trackTintColor = .clear
        progressView.translatesAutoresizingMaskIntoConstraints = false
        progressView.isHidden = true
        view.addSubview(progressView)

        toolbarView.backgroundColor = .secondarySystemBackground
        toolbarView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toolbarView)

        let topBorder = UIView()
        topBorder.backgroundColor = .separator
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        toolbarView.addSubview(topBorder)

        NSLayoutConstraint.activate([
            progressView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progressView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progressView.heightAnchor.constraint(equalToConstant: 2),

            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: toolbarView.topAnchor),

            toolbarView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbarView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            toolbarView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            topBorder.topAnchor.constraint(equalTo: toolbarView.topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: toolbarView.leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: toolbarView.trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 0.5)
        ])
    }

    private func setupToolbar() {
        let symCfg = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        backBtn.setImage(UIImage(systemName: "chevron.left", withConfiguration: symCfg), for: .normal)
        forwardBtn.setImage(UIImage(systemName: "chevron.right", withConfiguration: symCfg), for: .normal)
        reloadBtn.setImage(UIImage(systemName: "arrow.clockwise", withConfiguration: symCfg), for: .normal)
        homeBtn.setImage(UIImage(systemName: "house", withConfiguration: symCfg), for: .normal)

        [backBtn, forwardBtn, reloadBtn, homeBtn].forEach { $0.tintColor = .label }
        backBtn.isEnabled = false
        forwardBtn.isEnabled = false

        backBtn.addTarget(self, action: #selector(onBack), for: .touchUpInside)
        forwardBtn.addTarget(self, action: #selector(onForward), for: .touchUpInside)
        reloadBtn.addTarget(self, action: #selector(onReload), for: .touchUpInside)
        homeBtn.addTarget(self, action: #selector(onHome), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [backBtn, forwardBtn, reloadBtn, homeBtn])
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        toolbarView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: toolbarView.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: toolbarView.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: toolbarView.trailingAnchor, constant: -12),
            stack.heightAnchor.constraint(equalToConstant: 42),
            stack.bottomAnchor.constraint(equalTo: toolbarView.safeAreaLayoutGuide.bottomAnchor, constant: -4)
        ])
    }

    private func setupDetectBar() {
        detectBar.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(hex: "#1E1E20") : UIColor.white
        }
        detectBar.layer.cornerRadius = 14
        detectBar.layer.shadowColor = UIColor.black.cgColor
        detectBar.layer.shadowOpacity = 0.16
        detectBar.layer.shadowRadius = 12
        detectBar.layer.shadowOffset = CGSize(width: 0, height: 4)
        detectBar.translatesAutoresizingMaskIntoConstraints = false
        detectBar.isHidden = true
        view.addSubview(detectBar)

        detectTitleLabel.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        detectTitleLabel.textColor = .label
        detectTitleLabel.numberOfLines = 1
        detectTitleLabel.lineBreakMode = .byTruncatingTail

        detectSubtitleLabel.font = UIFont.systemFont(ofSize: 12)
        detectSubtitleLabel.textColor = .secondaryLabel
        detectSubtitleLabel.numberOfLines = 1
        detectSubtitleLabel.lineBreakMode = .byTruncatingTail

        let textStack = UIStackView(arrangedSubviews: [detectTitleLabel, detectSubtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        var addConfig = UIButton.Configuration.filled()
        addConfig.title = "加入书架"
        addConfig.baseForegroundColor = .label
        addConfig.baseBackgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.12) : UIColor(white: 0, alpha: 0.06)
        }
        addConfig.cornerStyle = .capsule
        addConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        addConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
            return out
        }
        addShelfButton.configuration = addConfig
        addShelfButton.addTarget(self, action: #selector(onAddDetectedBookToShelf), for: .touchUpInside)

        var readConfig = UIButton.Configuration.filled()
        readConfig.title = "立即阅读"
        readConfig.baseForegroundColor = .white
        readConfig.baseBackgroundColor = UIColor(hex: "#ED424B")
        readConfig.cornerStyle = .capsule
        readConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        readConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
            return out
        }
        readNowButton.configuration = readConfig
        readNowButton.addTarget(self, action: #selector(onReadDetectedBookNow), for: .touchUpInside)

        busySpinner.hidesWhenStopped = true

        let btnStack = UIStackView(arrangedSubviews: [busySpinner, addShelfButton, readNowButton])
        btnStack.axis = .horizontal
        btnStack.spacing = 8
        btnStack.alignment = .center
        btnStack.translatesAutoresizingMaskIntoConstraints = false

        detectBar.addSubview(textStack)
        detectBar.addSubview(btnStack)

        NSLayoutConstraint.activate([
            detectBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            detectBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            detectBar.bottomAnchor.constraint(equalTo: toolbarView.topAnchor, constant: -10),
            detectBar.heightAnchor.constraint(equalToConstant: 62),

            addShelfButton.heightAnchor.constraint(equalToConstant: 34),
            readNowButton.heightAnchor.constraint(equalToConstant: 34),

            btnStack.trailingAnchor.constraint(equalTo: detectBar.trailingAnchor, constant: -12),
            btnStack.centerYAnchor.constraint(equalTo: detectBar.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: detectBar.leadingAnchor, constant: 14),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: btnStack.leadingAnchor, constant: -10),
            textStack.centerYAnchor.constraint(equalTo: detectBar.centerYAnchor)
        ])
    }

    private func setupObservers() {
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                let p = Float(wv.estimatedProgress)
                self.progressView.isHidden = (p >= 1.0)
                self.progressView.setProgress(p, animated: p > self.progressView.progress)
            }
        }
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self, let url = wv.url else { return }
                self.inspectURL(url)
            }
        }
        canGoBackObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async { self?.backBtn.isEnabled = wv.canGoBack }
        }
        canGoForwardObservation = webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async { self?.forwardBtn.isEnabled = wv.canGoForward }
        }
    }

    // MARK: - URL Detection & Book Import

    private func inspectURL(_ url: URL) {
        if let h = url.host?.lowercased(), h.contains("wenku8") {
            currentHost = h
        }
        guard let aid = Wenku8HTMLParser.extractAid(from: url) else {
            return
        }
        if detectedAid == aid {
            showDetectBarIfNeeded()
            refreshDetectBarButtons()
            return
        }

        detectedAid = aid
        detectedMetadata = nil
        detectedCatalog = nil
        detectTitleLabel.text = "轻小说 #\(aid)"
        detectSubtitleLabel.text = "正在识别页面信息…"
        showDetectBarIfNeeded()
        refreshDetectBarButtons()

        // Avoid redundant network requests: if the WebView is loading `/book/{aid}.htm`, we will parse
        // metadata straight out of the loaded DOM in `didFinish` (zero extra HTTP calls!).
        // Only fall back to a light network metadata fetch if the user landed directly on a `/novel/...` page.
        metadataFetchTask?.cancel()
        if !url.path.lowercased().contains("/book/\(aid).htm") {
            let host = currentHost
            metadataFetchTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let meta = try await self.client.fetchBookMetadata(aid: aid, preferredHost: host)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard self.detectedAid == aid else { return }
                        self.applyDetectedMetadata(meta)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard self.detectedAid == aid else { return }
                        self.detectSubtitleLabel.text = "AID #\(aid) · 点击右侧拉取目录"
                    }
                }
            }
        }
    }

    private func applyDetectedMetadata(_ meta: Wenku8BookMetadata) {
        detectedMetadata = meta
        detectTitleLabel.text = meta.title
        let parts = [meta.author, meta.press, meta.status].filter { !$0.isEmpty }
        detectSubtitleLabel.text = parts.isEmpty ? "AID #\(meta.aid)" : parts.joined(separator: " · ")
        refreshDetectBarButtons()
    }

    private func syncWebViewCookiesToSharedStorage() {
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            for cookie in cookies where cookie.domain.lowercased().contains("wenku8") {
                HTTPCookieStorage.shared.setCookie(cookie)
            }
        }
    }

    private func extractMetadataFromCurrentWebPageIfApplicable() {
        guard let url = webView.url,
              let aid = Wenku8HTMLParser.extractAid(from: url) else {
            return
        }
        let lowerPath = url.path.lowercased()
        let host = currentHost
        if lowerPath.contains("/book/\(aid).htm") {
            webView.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] result, _ in
                guard let self, let html = result as? String, !html.isEmpty else { return }
                let meta = Wenku8HTMLParser.parseBookDetail(html: html, aid: aid, host: host)
                DispatchQueue.main.async {
                    guard self.detectedAid == aid else { return }
                    self.applyDetectedMetadata(meta)
                }
            }
        } else if lowerPath.hasSuffix("/\(aid)/index.htm") {
            webView.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] result, _ in
                guard let self, let html = result as? String, !html.isEmpty else { return }
                let chapters = Wenku8HTMLParser.parseCatalog(html: html)
                if !chapters.isEmpty {
                    DispatchQueue.main.async {
                        guard self.detectedAid == aid else { return }
                        self.detectedCatalog = chapters
                    }
                }
            }
        }
    }

    private func showDetectBarIfNeeded() {
        guard detectBar.isHidden else { return }
        detectBar.alpha = 0
        detectBar.transform = CGAffineTransform(translationX: 0, y: 16)
        detectBar.isHidden = false
        UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut]) {
            self.detectBar.alpha = 1
            self.detectBar.transform = .identity
        }
    }

    private func refreshDetectBarButtons() {
        guard let aid = detectedAid else { return }
        let exists = store.loadBooks().contains { $0.wenkuAid == aid || $0.syncKey == "wk8_\(aid)" }
        var cfg = addShelfButton.configuration
        cfg?.title = exists ? "更新目录" : "加入书架"
        addShelfButton.configuration = cfg
        addShelfButton.isEnabled = !isImportingBook
        readNowButton.isEnabled = !isImportingBook
    }

    private func importWenku8Book(aid: Int, openImmediately: Bool) {
        guard !isImportingBook else { return }
        isImportingBook = true
        busySpinner.startAnimating()
        addShelfButton.isEnabled = false
        readNowButton.isEnabled = false
        let host = currentHost
        let existingMeta = (detectedMetadata?.aid == aid) ? detectedMetadata : nil
        let existingCatalog = (detectedAid == aid) ? detectedCatalog : nil
        syncWebViewCookiesToSharedStorage()

        Task { [weak self] in
            guard let self else { return }
            do {
                let (meta, chapters) = try await self.client.fetchBookDetailAndCatalog(
                    aid: aid,
                    preferredHost: host,
                    existingMetadata: existingMeta,
                    existingCatalog: existingCatalog
                )
                let coverData = try? await self.client.fetchImageData(
                    urlString: meta.coverURL,
                    referer: Wenku8Client.bookDetailURL(aid: aid, host: host)?.absoluteString
                )
                let savedBook = try self.store.saveWenku8Book(metadata: meta, chapters: chapters, coverData: coverData)
                BookCoverRenderer.shared.invalidateCover(for: savedBook.syncKey)

                // Fire-and-forget background full-book TXT hydration (`dl2.wenku8.com`):
                // Never blocks opening the book (even for 6MB+ multi-volume novels), and silently
                // populates local disk cache for all text chapters in 1 request while the user reads Chapter 1.
                let bookDir = self.store.wenku8Directory(forAid: aid)
                let clientRef = self.client
                Task.detached(priority: .utility) {
                    if let ds = try? Wenku8BookDataSource(aid: aid, bookDirectory: bookDir, client: clientRef) {
                        _ = await ds.hydrateFromFullBookTXTIfNeeded()
                    }
                }

                await MainActor.run {
                    self.isImportingBook = false
                    self.busySpinner.stopAnimating()
                    self.detectedAid = aid
                    self.detectedMetadata = meta
                    self.detectTitleLabel.text = meta.title
                    self.detectSubtitleLabel.text = "共 \(chapters.count) 章 · 已保存到书架"
                    self.showDetectBarIfNeeded()
                    self.refreshDetectBarButtons()

                    if openImmediately {
                        if let onOpen = self.onOpenWenku8Book {
                            onOpen(savedBook)
                        } else {
                            self.openSavedBookDirectly(savedBook)
                        }
                    } else {
                        self.showToastAlert(title: "已加入书架", message: "《\(meta.title)》（共 \(chapters.count) 章）已加入书架，正在后台静默缓存正文。")
                    }
                }
            } catch {
                await MainActor.run {
                    self.isImportingBook = false
                    self.busySpinner.stopAnimating()
                    self.refreshDetectBarButtons()
                    self.showToastAlert(title: "拉取失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func openSavedBookDirectly(_ book: Book) {
        let storeRef = self.store
        Task.detached(priority: .userInitiated) {
            do {
                let ds = try BookParserFactory.makeDataSource(for: book, store: storeRef)
                let savedProgress = storeRef.loadProgress(for: book.id, syncKey: book.syncKey)
                let startChapter = savedProgress?.chapterIndex ?? 0
                if startChapter >= 0 && startChapter < ds.chapters.count {
                    _ = ds.loadChapterContent(at: startChapter)
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    let readerVC = ReaderViewController(book: book, dataSource: ds, store: storeRef)
                    self.navigationController?.pushViewController(readerVC, animated: true)
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.showToastAlert(title: "无法打开书籍", message: error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Actions

    @objc private func onAddDetectedBookToShelf() {
        guard let aid = detectedAid else { return }
        importWenku8Book(aid: aid, openImmediately: false)
    }

    @objc private func onReadDetectedBookNow() {
        guard let aid = detectedAid else { return }
        importWenku8Book(aid: aid, openImmediately: true)
    }

    @objc private func onPromptAidInput() {
        let alert = UIAlertController(
            title: "书号 / 链接直达",
            message: "输入轻小说文库书号（如 1）或粘贴作品网址，直接拉取目录与正文。",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "例如：1 或 https://www.wenku8.net/book/1.htm"
            tf.keyboardType = .URL
            tf.clearButtonMode = .whileEditing
            if let paste = UIPasteboard.general.string, Wenku8HTMLParser.extractAid(fromUserInput: paste) != nil {
                tf.text = paste
            }
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "加入书架", style: .default) { [weak self, weak alert] _ in
            guard let self, let input = alert?.textFields?.first?.text,
                  let aid = Wenku8HTMLParser.extractAid(fromUserInput: input) else {
                self?.showToastAlert(title: "无法识别书号", message: "请输入有效的数字书号或文库作品链接。")
                return
            }
            self.importWenku8Book(aid: aid, openImmediately: false)
        })
        alert.addAction(UIAlertAction(title: "立即阅读", style: .default) { [weak self, weak alert] _ in
            guard let self, let input = alert?.textFields?.first?.text,
                  let aid = Wenku8HTMLParser.extractAid(fromUserInput: input) else {
                self?.showToastAlert(title: "无法识别书号", message: "请输入有效的数字书号或文库作品链接。")
                return
            }
            self.importWenku8Book(aid: aid, openImmediately: true)
        })
        present(alert, animated: true)
    }

    private func switchHost(to host: String) {
        currentHost = host
        if let aid = detectedAid, let url = Wenku8Client.bookDetailURL(aid: aid, host: host) {
            webView.load(URLRequest(url: url))
        } else if let url = URL(string: "https://\(host)/index.php") {
            webView.load(URLRequest(url: url))
        }
    }

    @objc private func onBack() { webView.goBack() }
    @objc private func onForward() { webView.goForward() }
    @objc private func onReload() { webView.reload() }
    @objc private func onHome() {
        if let url = URL(string: "https://\(currentHost)/index.php") {
            webView.load(URLRequest(url: url))
        }
    }

    private func showToastAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default))
        present(alert, animated: true)
    }

    // MARK: - WKNavigationDelegate & WKUIDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url {
            inspectURL(url)
        }
        decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncWebViewCookiesToSharedStorage()
        extractMetadataFromCurrentWebPageIfApplicable()
    }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Handle target="_blank" links cleanly inside the same WebView while preserving method/headers
        if navigationAction.targetFrame == nil, navigationAction.request.url != nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}
#endif
