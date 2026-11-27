#if canImport(UIKit)
import UIKit

/// Single-page reading view controller combining background texture, CoreText canvas (or inline illustration), and Qidian-style top chrome.
public final class ReaderPageViewController: UIViewController {
    public let page: PaginatedPage
    public let bookTitle: String
    public let overallProgress: Double
    public let isBookmarked: Bool
    public let settings: ReaderSettings
    public let wenkuAid: Int?
    public var onBackTapped: (() -> Void)?
    public var onIllustrationTapped: ((Int, [String]) -> Void)?

    private let canvasView = CoreTextPageCanvasView()
    private let chromeView = PageChromeView()

    // Inline illustration subviews (only shown when `page.illustrationURL != nil`)
    private let illustrationContainer = UIView()
    private let illustrationImageView = UIImageView()
    private let illustrationSpinner = UIActivityIndicatorView(style: .medium)
    private let illustrationRetryButton = UIButton(type: .system)
    private let illustrationZoomButton = UIButton(type: .system)

    public init(
        page: PaginatedPage,
        bookTitle: String,
        overallProgress: Double,
        isBookmarked: Bool,
        settings: ReaderSettings,
        wenkuAid: Int? = nil
    ) {
        self.page = page
        self.bookTitle = bookTitle
        self.overallProgress = overallProgress
        self.isBookmarked = isBookmarked
        self.settings = settings
        self.wenkuAid = wenkuAid
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = settings.theme.makeBackgroundPatternColor()
        canvasView.configure(ctFrame: page.ctFrame, theme: settings.theme)
        view.addSubview(canvasView)

        if let urlString = page.illustrationURL {
            canvasView.isHidden = true
            setupInlineIllustrationViews()
            loadInlineIllustration(urlString: urlString)
        }

        view.addSubview(chromeView)

        chromeView.onBackTapped = { [weak self] in
            self?.onBackTapped?()
        }
        chromeView.configure(
            bookTitle: bookTitle,
            page: page,
            overallProgress: overallProgress,
            isBookmarked: isBookmarked,
            theme: settings.theme
        )
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        chromeView.frame = view.bounds
        chromeView.updateLayout(
            horizontalMargin: settings.margin.horizontalInset,
            safeAreaInsets: view.safeAreaInsets
        )
        let contentFrame = ReaderLayoutMetrics.contentFrame(
            in: view.bounds,
            safeAreaInsets: view.safeAreaInsets,
            settings: settings
        )
        canvasView.frame = contentFrame
        if illustrationContainer.superview != nil {
            illustrationContainer.frame = contentFrame
            layoutInlineIllustrationViews()
        }
    }

    // MARK: - Inline Illustration

    private func setupInlineIllustrationViews() {
        illustrationContainer.backgroundColor = .clear
        view.addSubview(illustrationContainer)

        illustrationImageView.contentMode = .scaleAspectFit
        illustrationImageView.clipsToBounds = true
        illustrationImageView.layer.cornerRadius = 8
        illustrationContainer.addSubview(illustrationImageView)

        illustrationSpinner.color = settings.theme.secondaryTextColor
        illustrationSpinner.hidesWhenStopped = true
        illustrationContainer.addSubview(illustrationSpinner)

        var retryCfg = UIButton.Configuration.tinted()
        retryCfg.title = "插图加载失败，点击重试"
        retryCfg.image = UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        retryCfg.imagePadding = 6
        retryCfg.cornerStyle = .capsule
        retryCfg.baseForegroundColor = settings.theme.textColor
        retryCfg.baseBackgroundColor = settings.theme.secondaryTextColor.withAlphaComponent(0.18)
        illustrationRetryButton.configuration = retryCfg
        illustrationRetryButton.isHidden = true
        illustrationRetryButton.addTarget(self, action: #selector(onRetryInlineIllustration), for: .touchUpInside)
        illustrationContainer.addSubview(illustrationRetryButton)

        var zoomCfg = UIButton.Configuration.tinted()
        zoomCfg.title = "插图 \(page.illustrationIndex + 1) / \(max(1, page.illustrationCount)) · 全屏缩放"
        zoomCfg.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        zoomCfg.imagePadding = 5
        zoomCfg.cornerStyle = .capsule
        zoomCfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        zoomCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12, weight: .medium)
            return out
        }
        zoomCfg.baseForegroundColor = settings.theme.secondaryTextColor
        zoomCfg.baseBackgroundColor = settings.theme.secondaryTextColor.withAlphaComponent(0.14)
        illustrationZoomButton.configuration = zoomCfg
        illustrationZoomButton.addTarget(self, action: #selector(onZoomIllustrationTapped), for: .touchUpInside)
        illustrationContainer.addSubview(illustrationZoomButton)
    }

    private func layoutInlineIllustrationViews() {
        let bounds = illustrationContainer.bounds
        let footerH: CGFloat = 34
        let imageAreaH = max(80, bounds.height - footerH - 8)
        illustrationImageView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: imageAreaH)
        illustrationSpinner.center = illustrationImageView.center

        illustrationRetryButton.sizeToFit()
        let rw = min(bounds.width - 16, illustrationRetryButton.bounds.width)
        let rh = max(36, illustrationRetryButton.bounds.height)
        illustrationRetryButton.frame = CGRect(
            x: (bounds.width - rw) / 2,
            y: imageAreaH / 2 - rh / 2,
            width: rw,
            height: rh
        )

        illustrationZoomButton.sizeToFit()
        let zw = min(bounds.width, illustrationZoomButton.bounds.width)
        let zh = min(footerH, max(28, illustrationZoomButton.bounds.height))
        illustrationZoomButton.frame = CGRect(
            x: (bounds.width - zw) / 2,
            y: bounds.height - zh,
            width: zw,
            height: zh
        )
    }

    private func loadInlineIllustration(urlString: String) {
        if let cached = Wenku8IllustrationLoader.shared.cachedImage(aid: wenkuAid, urlString: urlString) {
            illustrationSpinner.stopAnimating()
            illustrationRetryButton.isHidden = true
            illustrationImageView.image = cached
            return
        }

        illustrationImageView.image = nil
        illustrationRetryButton.isHidden = true
        illustrationSpinner.startAnimating()
        let aidVal = wenkuAid
        Task { [weak self] in
            do {
                let image = try await Wenku8IllustrationLoader.shared.loadImage(aid: aidVal, urlString: urlString)
                await MainActor.run {
                    guard let self, self.page.illustrationURL == urlString else { return }
                    self.illustrationSpinner.stopAnimating()
                    self.illustrationRetryButton.isHidden = true
                    self.illustrationImageView.image = image
                }
            } catch {
                await MainActor.run {
                    guard let self, self.page.illustrationURL == urlString else { return }
                    self.illustrationSpinner.stopAnimating()
                    self.illustrationRetryButton.isHidden = false
                }
            }
        }
    }

    @objc private func onRetryInlineIllustration() {
        guard let urlString = page.illustrationURL else { return }
        loadInlineIllustration(urlString: urlString)
    }

    @objc private func onZoomIllustrationTapped() {
        let urls = page.allIllustrationURLs.isEmpty ? (page.illustrationURL.map { [$0] } ?? []) : page.allIllustrationURLs
        guard !urls.isEmpty else { return }
        onIllustrationTapped?(page.illustrationIndex, urls)
    }

    /// Renders a lightweight 1x opaque snapshot of this page (used by curl backside at low opacity).
    public func renderSnapshotImage() -> UIImage {
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds, format: format)
        return renderer.image { ctx in
            view.layer.render(in: ctx.cgContext)
        }
    }
}
#endif
