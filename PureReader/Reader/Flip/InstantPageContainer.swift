#if canImport(UIKit)
import UIKit

/// Instant zero-animation page container modeled after `QDReaderFlip.InstantSwitchAnimator`.
public final class InstantPageContainer: UIViewController, PageFlipContainer {
    public weak var flipDelegate: PageFlipContainerDelegate?

    private var currentVC: ReaderPageViewController?

    public override func viewDidLoad() {
        super.viewDidLoad()
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    public func display(page: PaginatedPage, animated: Bool) {
        guard let delegate = flipDelegate else { return }
        if let old = currentVC {
            old.willMove(toParent: nil)
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        let vc = delegate.flipContainer(self, makePageViewControllerFor: page)
        addChild(vc)
        vc.view.frame = view.bounds
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(vc.view)
        vc.didMove(toParent: self)
        currentVC = vc
    }

    public func goToNextPage(animated: Bool) {
        guard let delegate = flipDelegate, let current = currentVC?.page else { return }
        guard let next = delegate.flipContainer(self, pageAfter: current) else {
            delegate.flipContainerDidReachBoundary(self, isStart: false)
            return
        }
        display(page: next, animated: false)
        delegate.flipContainer(self, didDisplayPage: next)
    }

    public func goToPreviousPage(animated: Bool) {
        guard let delegate = flipDelegate, let current = currentVC?.page else { return }
        guard let prev = delegate.flipContainer(self, pageBefore: current) else {
            delegate.flipContainerDidReachBoundary(self, isStart: true)
            return
        }
        display(page: prev, animated: false)
        delegate.flipContainer(self, didDisplayPage: prev)
    }

    public func reloadCurrentAppearance() {
        if let page = currentVC?.page {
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
        case .previous: goToPreviousPage(animated: false)
        case .next: goToNextPage(animated: false)
        }
    }
}
#endif
