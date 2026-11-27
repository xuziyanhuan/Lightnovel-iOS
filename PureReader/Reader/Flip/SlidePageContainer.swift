#if canImport(UIKit)
import UIKit

/// Horizontal linear-translation page container modeled after `QDReaderFlip.LinearTranslationAnimator`.
public final class SlidePageContainer: UIViewController, PageFlipContainer, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    public weak var flipDelegate: PageFlipContainerDelegate?

    private var pageVC: UIPageViewController!
    private var currentPage: PaginatedPage?

    public override func viewDidLoad() {
        super.viewDidLoad()
        pageVC = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal, options: nil)
        pageVC.dataSource = self
        pageVC.delegate = self

        addChild(pageVC)
        pageVC.view.frame = view.bounds
        pageVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pageVC.view)
        pageVC.didMove(toParent: self)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    public func display(page: PaginatedPage, animated: Bool) {
        guard let delegate = flipDelegate else { return }
        currentPage = page
        let vc = delegate.flipContainer(self, makePageViewControllerFor: page)
        pageVC.setViewControllers([vc], direction: .forward, animated: false, completion: nil)
    }

    public func goToNextPage(animated: Bool) {
        guard let delegate = flipDelegate, let current = currentPage else { return }
        guard let next = delegate.flipContainer(self, pageAfter: current) else {
            delegate.flipContainerDidReachBoundary(self, isStart: false)
            return
        }
        let vc = delegate.flipContainer(self, makePageViewControllerFor: next)
        pageVC.setViewControllers([vc], direction: .forward, animated: animated) { [weak self] _ in
            guard let self else { return }
            self.currentPage = next
            self.flipDelegate?.flipContainer(self, didDisplayPage: next)
        }
    }

    public func goToPreviousPage(animated: Bool) {
        guard let delegate = flipDelegate, let current = currentPage else { return }
        guard let prev = delegate.flipContainer(self, pageBefore: current) else {
            delegate.flipContainerDidReachBoundary(self, isStart: true)
            return
        }
        let vc = delegate.flipContainer(self, makePageViewControllerFor: prev)
        pageVC.setViewControllers([vc], direction: .reverse, animated: animated) { [weak self] _ in
            guard let self else { return }
            self.currentPage = prev
            self.flipDelegate?.flipContainer(self, didDisplayPage: prev)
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
        case .menu: delegate.flipContainerDidTapCenterMenu(self)
        case .previous: goToPreviousPage(animated: true)
        case .next: goToNextPage(animated: true)
        }
    }

    // MARK: - UIPageViewControllerDataSource & Delegate

    public func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let delegate = flipDelegate,
              let frontVC = viewController as? ReaderPageViewController,
              let prev = delegate.flipContainer(self, pageBefore: frontVC.page) else {
            return nil
        }
        return delegate.flipContainer(self, makePageViewControllerFor: prev)
    }

    public func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let delegate = flipDelegate,
              let frontVC = viewController as? ReaderPageViewController,
              let next = delegate.flipContainer(self, pageAfter: frontVC.page) else {
            return nil
        }
        return delegate.flipContainer(self, makePageViewControllerFor: next)
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        if completed, let frontVC = pageViewController.viewControllers?.first as? ReaderPageViewController {
            currentPage = frontVC.page
            flipDelegate?.flipContainer(self, didDisplayPage: frontVC.page)
        }
    }
}
#endif
