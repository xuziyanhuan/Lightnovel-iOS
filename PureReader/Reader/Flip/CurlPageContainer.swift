#if canImport(UIKit)
import UIKit

/// Back-side mirrored page view controller modeled after `QDReaderFlip.QDCurlBackSideViewController`.
/// Gives `UIPageViewController(.pageCurl)` a realistic slightly translucent reverse side instead of harsh white.
final class CurlBackSideViewController: UIViewController {
    private let imageView = UIImageView()
    private let tintOverlay = UIView()
    private let backgroundColorValue: UIColor

    init(snapshot: UIImage, theme: ReaderTheme) {
        self.backgroundColorValue = theme.makeBackgroundPatternColor()
        super.init(nibName: nil, bundle: nil)
        imageView.image = snapshot
        // Mirror horizontally so the curled back shows reversed text like thin book paper
        imageView.transform = CGAffineTransform(scaleX: -1, y: 1)
        imageView.alpha = theme.isDark ? 0.16 : 0.24
        tintOverlay.backgroundColor = theme.backgroundColor.withAlphaComponent(theme.isDark ? 0.65 : 0.45)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = backgroundColorValue
        imageView.contentMode = .scaleToFill
        view.addSubview(imageView)
        view.addSubview(tintOverlay)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        imageView.frame = view.bounds
        tintOverlay.frame = view.bounds
    }
}

/// Realistic 3D page-curl container modeled after `QDReaderFlip.CurlAnimator`.
public final class CurlPageContainer: UIViewController, PageFlipContainer, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
    public weak var flipDelegate: PageFlipContainerDelegate?

    private var pageVC: UIPageViewController!
    private var currentPage: PaginatedPage?
    private var isTransitioning = false

    public override func viewDidLoad() {
        super.viewDidLoad()
        setupPageViewController()
        setupTapGesture()
    }

    private func setupPageViewController() {
        pageVC = UIPageViewController(
            transitionStyle: .pageCurl,
            navigationOrientation: .horizontal,
            options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue]
        )
        pageVC.isDoubleSided = true
        pageVC.dataSource = self
        pageVC.delegate = self

        addChild(pageVC)
        pageVC.view.frame = view.bounds
        pageVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pageVC.view)
        pageVC.didMove(toParent: self)

        // Disable UIPageViewController's built-in tap recognizer so our 3-zone tap handler has full control
        for gesture in pageVC.gestureRecognizers where gesture is UITapGestureRecognizer {
            gesture.isEnabled = false
        }
    }

    private func setupTapGesture() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !(touch.view is UIControl)
    }

    public func display(page: PaginatedPage, animated: Bool) {
        guard let delegate = flipDelegate else { return }
        currentPage = page
        let vc = delegate.flipContainer(self, makePageViewControllerFor: page)
        isTransitioning = false
        pageVC.setViewControllers([vc], direction: .forward, animated: false, completion: nil)
    }

    public func goToNextPage(animated: Bool) {
        guard !isTransitioning, let delegate = flipDelegate, let current = currentPage else { return }
        guard let next = delegate.flipContainer(self, pageAfter: current) else {
            delegate.flipContainerDidReachBoundary(self, isStart: false)
            return
        }
        let nextVC = delegate.flipContainer(self, makePageViewControllerFor: next)
        if animated, let currentVC = pageVC.viewControllers?.first as? ReaderPageViewController {
            isTransitioning = true
            let backVC = makeBackSide(from: currentVC)
            pageVC.setViewControllers([nextVC, backVC], direction: .forward, animated: true) { [weak self] finished in
                guard let self else { return }
                self.isTransitioning = false
                if finished {
                    self.currentPage = next
                    self.flipDelegate?.flipContainer(self, didDisplayPage: next)
                }
            }
        } else {
            currentPage = next
            pageVC.setViewControllers([nextVC], direction: .forward, animated: false, completion: nil)
            delegate.flipContainer(self, didDisplayPage: next)
        }
    }

    public func goToPreviousPage(animated: Bool) {
        guard !isTransitioning, let delegate = flipDelegate, let current = currentPage else { return }
        guard let prev = delegate.flipContainer(self, pageBefore: current) else {
            delegate.flipContainerDidReachBoundary(self, isStart: true)
            return
        }
        let prevVC = delegate.flipContainer(self, makePageViewControllerFor: prev)
        if animated {
            isTransitioning = true
            // Ensure prevVC has laid out before taking snapshot for its backside
            prevVC.view.frame = view.bounds
            let backVC = makeBackSide(from: prevVC)
            pageVC.setViewControllers([prevVC, backVC], direction: .reverse, animated: true) { [weak self] finished in
                guard let self else { return }
                self.isTransitioning = false
                if finished {
                    self.currentPage = prev
                    self.flipDelegate?.flipContainer(self, didDisplayPage: prev)
                }
            }
        } else {
            currentPage = prev
            pageVC.setViewControllers([prevVC], direction: .reverse, animated: false, completion: nil)
            delegate.flipContainer(self, didDisplayPage: prev)
        }
    }

    public func reloadCurrentAppearance() {
        if let page = currentPage {
            display(page: page, animated: false)
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard let delegate = flipDelegate else { return }
        let point = gesture.location(in: view)
        if view.hitTest(point, with: nil) is UIControl { return }
        let headerBottom = ReaderLayoutMetrics.topBarY(in: view.bounds, safeAreaInsets: view.safeAreaInsets) + ReaderLayoutMetrics.topBarHeight + 8
        if point.y < headerBottom && point.x < 64 { return }
        let settings = delegate.flipContainerCurrentSettings(self)
        switch ReaderTapZone.classify(point: point, in: view.bounds, settings: settings) {
        case .menu:
            delegate.flipContainerDidTapCenterMenu(self)
        case .previous:
            goToPreviousPage(animated: true)
        case .next:
            goToNextPage(animated: true)
        }
    }

    private func makeBackSide(from pageVC: ReaderPageViewController) -> CurlBackSideViewController {
        let theme = flipDelegate?.flipContainerCurrentSettings(self).theme ?? ReaderTheme.theme(for: .white)
        let snapshot = pageVC.renderSnapshotImage()
        return CurlBackSideViewController(snapshot: snapshot, theme: theme)
    }

    // MARK: - UIPageViewControllerDataSource

    public func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let delegate = flipDelegate else { return nil }
        if let frontVC = viewController as? ReaderPageViewController {
            guard let prevPage = delegate.flipContainer(self, pageBefore: frontVC.page) else {
                delegate.flipContainerDidReachBoundary(self, isStart: true)
                return nil
            }
            let prevVC = delegate.flipContainer(self, makePageViewControllerFor: prevPage)
            prevVC.view.frame = view.bounds
            return makeBackSide(from: prevVC)
        } else if let current = currentPage,
                  let prevPage = delegate.flipContainer(self, pageBefore: current) {
            return delegate.flipContainer(self, makePageViewControllerFor: prevPage)
        }
        return nil
    }

    public func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let delegate = flipDelegate else { return nil }
        if let frontVC = viewController as? ReaderPageViewController {
            guard delegate.flipContainer(self, pageAfter: frontVC.page) != nil else {
                delegate.flipContainerDidReachBoundary(self, isStart: false)
                return nil
            }
            return makeBackSide(from: frontVC)
        } else if let current = currentPage,
                  let nextPage = delegate.flipContainer(self, pageAfter: current) {
            return delegate.flipContainer(self, makePageViewControllerFor: nextPage)
        }
        return nil
    }

    // MARK: - UIPageViewControllerDelegate

    public func pageViewController(_ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
        isTransitioning = true
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        isTransitioning = false
        if completed, let frontVC = pageViewController.viewControllers?.first as? ReaderPageViewController {
            currentPage = frontVC.page
            flipDelegate?.flipContainer(self, didDisplayPage: frontVC.page)
        }
    }
}
#endif
