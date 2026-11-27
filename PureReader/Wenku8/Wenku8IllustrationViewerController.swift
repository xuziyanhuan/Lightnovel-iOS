#if canImport(UIKit)
import UIKit
import CryptoKit

/// Shared memory + permanent disk image loader for Wenku8 light novel illustrations.
/// Used by inline reader views (`VerticalScrollContainer`, `ReaderPageViewController`) and
/// the fullscreen Artbook gallery (`Wenku8IllustrationViewerController`) so images are never fetched twice.
public final class Wenku8IllustrationLoader {
    public static let shared = Wenku8IllustrationLoader()

    private let memoryCache = NSCache<NSString, UIImage>()

    private init() {
        memoryCache.countLimit = 40
        memoryCache.totalCostLimit = 64 * 1024 * 1024
    }

    public func cacheFileURL(aid: Int, urlString: String, store: ReadingStore = .shared) -> URL {
        let dir = store.wenku8Directory(forAid: aid).appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data(urlString.utf8))
        let name = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(name).jpg")
    }

    /// Synchronous fast path: returns memory-cached or disk-cached image immediately if available.
    public func cachedImage(aid: Int?, urlString: String, store: ReadingStore = .shared) -> UIImage? {
        let key = cacheKey(aid: aid, urlString: urlString)
        if let mem = memoryCache.object(forKey: key) {
            return mem
        }
        if let aid {
            let fileURL = cacheFileURL(aid: aid, urlString: urlString, store: store)
            if let data = try? Data(contentsOf: fileURL), let img = UIImage(data: data) {
                storeInMemory(img, forKey: key)
                return img
            }
        }
        return nil
    }

    /// Loads an illustration (memory -> permanent disk cache -> direct HTTP fetch + disk save).
    public func loadImage(
        aid: Int?,
        urlString: String,
        store: ReadingStore = .shared,
        client: Wenku8Client = .shared
    ) async throws -> UIImage {
        if let cached = cachedImage(aid: aid, urlString: urlString, store: store) {
            return cached
        }

        let referer = aid.flatMap { Wenku8Client.catalogIndexURL(aid: $0)?.absoluteString }
        let data = try await client.fetchImageData(urlString: urlString, referer: referer)
        guard let image = UIImage(data: data) else {
            throw Wenku8Error.networkFailure("图片解码失败")
        }

        if let aid {
            let fileURL = cacheFileURL(aid: aid, urlString: urlString, store: store)
            try? data.write(to: fileURL, options: .atomic)
        }
        storeInMemory(image, forKey: cacheKey(aid: aid, urlString: urlString))
        return image
    }

    private func cacheKey(aid: Int?, urlString: String) -> NSString {
        "\(aid ?? 0)|\(urlString)" as NSString
    }

    private func storeInMemory(_ image: UIImage, forKey key: NSString) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memoryCache.setObject(image, forKey: key, cost: max(1, cost))
    }
}

/// Fullscreen pinch-to-zoom Artbook gallery for Wenku8 light novel chapter illustrations.
/// Automatically caches downloaded high-resolution images under `PureReaderBooks/wenku8/{aid}/images/`.
public final class Wenku8IllustrationViewerController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    private let aid: Int
    private let chapterTitle: String
    private let imageURLs: [String]
    private let store: ReadingStore
    private let client: Wenku8Client

    private var collectionView: UICollectionView!
    private let topBar = UIView()
    private let closeButton = UIButton(type: .system)
    private let pageLabel = UILabel()
    private let shareButton = UIButton(type: .system)
    private var currentIndex: Int = 0
    private var didScrollToInitialIndex = false
    private var loadedImages: [Int: UIImage] = [:]

    public init(
        aid: Int,
        chapterTitle: String,
        imageURLs: [String],
        initialIndex: Int = 0,
        store: ReadingStore = .shared,
        client: Wenku8Client = .shared
    ) {
        self.aid = aid
        self.chapterTitle = chapterTitle
        self.imageURLs = imageURLs
        self.currentIndex = max(0, min(initialIndex, max(0, imageURLs.count - 1)))
        self.store = store
        self.client = client
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .black
        collectionView.isPagingEnabled = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(ZoomableIllustrationCell.self, forCellWithReuseIdentifier: ZoomableIllustrationCell.reuseID)
        view.addSubview(collectionView)

        setupTopBar()
        updatePageIndicator()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        collectionView.collectionViewLayout.invalidateLayout()
        if !didScrollToInitialIndex, currentIndex > 0, currentIndex < imageURLs.count, collectionView.bounds.width > 0 {
            didScrollToInitialIndex = true
            let x = CGFloat(currentIndex) * collectionView.bounds.width
            collectionView.setContentOffset(CGPoint(x: x, y: 0), animated: false)
        }
    }

    private func setupTopBar() {
        topBar.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topBar)

        closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        closeButton.tintColor = .white
        closeButton.addTarget(self, action: #selector(onClose), for: .touchUpInside)
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        pageLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        pageLabel.textColor = .white
        pageLabel.textAlignment = .center
        pageLabel.translatesAutoresizingMaskIntoConstraints = false

        shareButton.setImage(UIImage(systemName: "square.and.arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)), for: .normal)
        shareButton.tintColor = .white
        shareButton.addTarget(self, action: #selector(onShareCurrentImage), for: .touchUpInside)
        shareButton.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(closeButton)
        topBar.addSubview(pageLabel)
        topBar.addSubview(shareButton)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            closeButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            closeButton.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 12),
            closeButton.widthAnchor.constraint(equalToConstant: 40),
            closeButton.heightAnchor.constraint(equalToConstant: 40),
            closeButton.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -6),

            shareButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            shareButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -12),
            shareButton.widthAnchor.constraint(equalToConstant: 40),
            shareButton.heightAnchor.constraint(equalToConstant: 40),

            pageLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            pageLabel.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 8),
            pageLabel.trailingAnchor.constraint(equalTo: shareButton.leadingAnchor, constant: -8)
        ])
    }

    private func updatePageIndicator() {
        guard !imageURLs.isEmpty else {
            pageLabel.text = chapterTitle
            return
        }
        pageLabel.text = "\(currentIndex + 1) / \(imageURLs.count)"
    }

    @objc private func onClose() {
        dismiss(animated: true)
    }

    @objc private func onShareCurrentImage() {
        guard let image = loadedImages[currentIndex] else { return }
        let activity = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        if let pop = activity.popoverPresentationController {
            pop.sourceView = shareButton
            pop.sourceRect = shareButton.bounds
        }
        present(activity, animated: true)
    }

    // MARK: - UICollectionViewDataSource & DelegateFlowLayout

    public func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        imageURLs.count
    }

    public func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ZoomableIllustrationCell.reuseID, for: indexPath) as! ZoomableIllustrationCell
        let urlString = imageURLs[indexPath.item]

        if let mem = loadedImages[indexPath.item] {
            cell.showImage(mem)
        } else if let cached = Wenku8IllustrationLoader.shared.cachedImage(aid: aid, urlString: urlString, store: store) {
            loadedImages[indexPath.item] = cached
            cell.showImage(cached)
        } else {
            cell.showLoading(urlString: urlString)
            let aidVal = self.aid
            let storeRef = self.store
            let clientRef = self.client
            let itemIdx = indexPath.item
            Task { [weak self, weak cell] in
                do {
                    let img = try await Wenku8IllustrationLoader.shared.loadImage(
                        aid: aidVal,
                        urlString: urlString,
                        store: storeRef,
                        client: clientRef
                    )
                    await MainActor.run {
                        self?.loadedImages[itemIdx] = img
                        if cell?.boundURLString == urlString {
                            cell?.showImage(img)
                        }
                    }
                } catch {
                    await MainActor.run {
                        if cell?.boundURLString == urlString {
                            cell?.showError("插图加载失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
        }
        return cell
    }

    public func collectionView(
        _ collectionView: UICollectionView,
        layout collectionViewLayout: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        collectionView.bounds.size
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        let w = max(1, scrollView.bounds.width)
        currentIndex = max(0, min(imageURLs.count - 1, Int(round(scrollView.contentOffset.x / w))))
        updatePageIndicator()
    }
}

private final class ZoomableIllustrationCell: UICollectionViewCell, UIScrollViewDelegate {
    static let reuseID = "ZoomableIllustrationCell"

    var boundURLString: String?

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let errorLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        scrollView.frame = contentView.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 3.5
        scrollView.delegate = self
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        contentView.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.frame = scrollView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.addSubview(imageView)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(spinner)

        errorLabel.font = UIFont.systemFont(ofSize: 13)
        errorLabel.textColor = .lightGray
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(errorLabel)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            errorLabel.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            errorLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 24),
            errorLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -24)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        boundURLString = nil
        scrollView.zoomScale = 1.0
        imageView.image = nil
        errorLabel.isHidden = true
        spinner.stopAnimating()
    }

    func showLoading(urlString: String) {
        boundURLString = urlString
        scrollView.zoomScale = 1.0
        imageView.image = nil
        errorLabel.isHidden = true
        spinner.startAnimating()
    }

    func showImage(_ image: UIImage) {
        spinner.stopAnimating()
        errorLabel.isHidden = true
        scrollView.zoomScale = 1.0
        imageView.image = image
    }

    func showError(_ text: String) {
        spinner.stopAnimating()
        imageView.image = nil
        errorLabel.text = text
        errorLabel.isHidden = false
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let targetScale: CGFloat = 2.5
            let w = scrollView.bounds.width / targetScale
            let h = scrollView.bounds.height / targetScale
            scrollView.zoom(to: CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h), animated: true)
        }
    }
}
#endif
