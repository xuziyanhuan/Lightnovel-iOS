#if canImport(UIKit)
import UIKit

/// Cover-style interactive drag page container modeled after `QDReaderFlip.LeftRightDragAnimator`.
/// Dragging left pulls the current page away with a crisp right shadow to reveal the next page beneath;
/// dragging right pulls the previous page in from the left edge over the current page.
public final class CoverPageContainer: UIViewController, PageFlipContainer, UIGestureRecognizerDelegate {
    public weak var flipDelegate: PageFlipContainerDelegate?

    private var currentVC: ReaderPageViewController?
    private var incomingVC: ReaderPageViewController?

    private enum DragDirection {
        case none
        case next
        case previous
    }

    private var dragDirection: DragDirection = .none
    private var isAnimating = false

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.clipsToBounds = true

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        tap.require(toFail: pan)
        view.addGestureRecognizer(tap)
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if dragDirection == .none && !isAnimating {
            currentVC?.view.frame = view.bounds
        }
    }

    public func display(page: PaginatedPage, animated: Bool) {
        guard let delegate = flipDelegate else { return }
        cleanupIncoming()
        removeChildVC(currentVC)
        let vc = delegate.flipContainer(self, makePageViewControllerFor: page)
        addChildVC(vc, frame: view.bounds)
        currentVC = vc
    }

    public func goToNextPage(animated: Bool) {
        guard !isAnimating, let delegate = flipDelegate, let current = currentVC else { return }
        guard let nextPage = delegate.flipContainer(self, pageAfter: current.page) else {
            delegate.flipContainerDidReachBoundary(self, isStart: false)
            return
        }
        let nextVC = delegate.flipContainer(self, makePageViewControllerFor: nextPage)
        if !animated {
            display(page: nextPage, animated: false)
            delegate.flipContainer(self, didDisplayPage: nextPage)
            return
        }

        isAnimating = true
        addChild(nextVC)
        nextVC.view.frame = view.bounds
        nextVC.view.transform = .identity
        view.insertSubview(nextVC.view, belowSubview: current.view)
        nextVC.didMove(toParent: self)
        applyShadow(to: current.view, enabled: true)

        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            current.view.transform = CGAffineTransform(translationX: -self.view.bounds.width, y: 0)
        } completion: { [weak self] _ in
            guard let self else { return }
            self.applyShadow(to: current.view, enabled: false)
            current.view.transform = .identity
            self.removeChildVC(current)
            self.currentVC = nextVC
            self.isAnimating = false
            self.flipDelegate?.flipContainer(self, didDisplayPage: nextPage)
        }
    }

    public func goToPreviousPage(animated: Bool) {
        guard !isAnimating, let delegate = flipDelegate, let current = currentVC else { return }
        guard let prevPage = delegate.flipContainer(self, pageBefore: current.page) else {
            delegate.flipContainerDidReachBoundary(self, isStart: true)
            return
        }
        let prevVC = delegate.flipContainer(self, makePageViewControllerFor: prevPage)
        if !animated {
            display(page: prevPage, animated: false)
            delegate.flipContainer(self, didDisplayPage: prevPage)
            return
        }

        isAnimating = true
        addChild(prevVC)
        prevVC.view.frame = view.bounds
        prevVC.view.transform = CGAffineTransform(translationX: -view.bounds.width, y: 0)
        view.addSubview(prevVC.view)
        prevVC.didMove(toParent: self)
        applyShadow(to: prevVC.view, enabled: true)

        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            prevVC.view.transform = .identity
        } completion: { [weak self] _ in
            guard let self else { return }
            self.applyShadow(to: prevVC.view, enabled: false)
            self.removeChildVC(current)
            self.currentVC = prevVC
            self.isAnimating = false
            self.flipDelegate?.flipContainer(self, didDisplayPage: prevPage)
        }
    }

    public func reloadCurrentAppearance() {
        if let page = currentVC?.page {
            display(page: page, animated: false)
        }
    }

    // MARK: - Gestures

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

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard !isAnimating, let delegate = flipDelegate, let current = currentVC else { return }
        let translation = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)
        let width = view.bounds.width

        switch gesture.state {
        case .changed:
            if dragDirection == .none {
                if translation.x < -6 {
                    guard let nextPage = delegate.flipContainer(self, pageAfter: current.page) else {
                        delegate.flipContainerDidReachBoundary(self, isStart: false)
                        gesture.isEnabled = false
                        gesture.isEnabled = true
                        return
                    }
                    dragDirection = .next
                    let nextVC = delegate.flipContainer(self, makePageViewControllerFor: nextPage)
                    addChild(nextVC)
                    nextVC.view.frame = view.bounds
                    view.insertSubview(nextVC.view, belowSubview: current.view)
                    nextVC.didMove(toParent: self)
                    incomingVC = nextVC
                    applyShadow(to: current.view, enabled: true)
                } else if translation.x > 6 {
                    guard let prevPage = delegate.flipContainer(self, pageBefore: current.page) else {
                        delegate.flipContainerDidReachBoundary(self, isStart: true)
                        gesture.isEnabled = false
                        gesture.isEnabled = true
                        return
                    }
                    dragDirection = .previous
                    let prevVC = delegate.flipContainer(self, makePageViewControllerFor: prevPage)
                    addChild(prevVC)
                    prevVC.view.frame = view.bounds
                    prevVC.view.transform = CGAffineTransform(translationX: -width, y: 0)
                    view.addSubview(prevVC.view)
                    prevVC.didMove(toParent: self)
                    incomingVC = prevVC
                    applyShadow(to: prevVC.view, enabled: true)
                }
            }

            // Use GPU layer transform during drag so viewDidLayoutSubviews never fires on each 120Hz touch sample
            if dragDirection == .next {
                let offsetX = min(0, max(-width, translation.x))
                current.view.transform = CGAffineTransform(translationX: offsetX, y: 0)
            } else if dragDirection == .previous, let prev = incomingVC {
                let offsetX = min(0, max(-width, -width + translation.x))
                prev.view.transform = CGAffineTransform(translationX: offsetX, y: 0)
            }

        case .ended, .cancelled:
            guard dragDirection != .none, let incoming = incomingVC else {
                dragDirection = .none
                return
            }
            let dir = dragDirection
            dragDirection = .none
            isAnimating = true

            if dir == .next {
                let shouldCommit = (-translation.x > width * 0.25) || (velocity.x < -400)
                let targetTransform = shouldCommit ? CGAffineTransform(translationX: -width, y: 0) : .identity
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                    current.view.transform = targetTransform
                } completion: { [weak self] _ in
                    guard let self else { return }
                    self.applyShadow(to: current.view, enabled: false)
                    current.view.transform = .identity
                    if shouldCommit {
                        self.removeChildVC(current)
                        self.currentVC = incoming
                        self.incomingVC = nil
                        self.isAnimating = false
                        self.flipDelegate?.flipContainer(self, didDisplayPage: incoming.page)
                    } else {
                        self.cleanupIncoming()
                        self.isAnimating = false
                    }
                }
            } else {
                let shouldCommit = (translation.x > width * 0.25) || (velocity.x > 400)
                let targetTransform = shouldCommit ? .identity : CGAffineTransform(translationX: -width, y: 0)
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                    incoming.view.transform = targetTransform
                } completion: { [weak self] _ in
                    guard let self else { return }
                    self.applyShadow(to: incoming.view, enabled: false)
                    if shouldCommit {
                        incoming.view.transform = .identity
                        self.removeChildVC(current)
                        self.currentVC = incoming
                        self.incomingVC = nil
                        self.isAnimating = false
                        self.flipDelegate?.flipContainer(self, didDisplayPage: incoming.page)
                    } else {
                        self.cleanupIncoming()
                        self.isAnimating = false
                    }
                }
            }

        default:
            break
        }
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer is UITapGestureRecognizer, touch.view is UIControl {
            return false
        }
        return true
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let v = pan.velocity(in: view)
            let startX = pan.location(in: view).x
            // Yield left-edge rightward swipe to navigationController's interactive pop gesture
            if startX < 28 && v.x > 0 {
                return false
            }
            return abs(v.x) > abs(v.y)
        }
        return true
    }

    // MARK: - Helpers

    private func addChildVC(_ vc: ReaderPageViewController, frame: CGRect) {
        addChild(vc)
        vc.view.frame = frame
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(vc.view)
        vc.didMove(toParent: self)
    }

    private func removeChildVC(_ vc: UIViewController?) {
        guard let vc else { return }
        vc.willMove(toParent: nil)
        vc.view.removeFromSuperview()
        vc.removeFromParent()
    }

    private func cleanupIncoming() {
        removeChildVC(incomingVC)
        incomingVC = nil
    }

    private func applyShadow(to targetView: UIView, enabled: Bool) {
        if enabled {
            targetView.layer.shadowColor = UIColor.black.cgColor
            targetView.layer.shadowOpacity = 0.28
            targetView.layer.shadowRadius = 10
            targetView.layer.shadowOffset = CGSize(width: 4, height: 0)
            targetView.layer.shadowPath = UIBezierPath(rect: targetView.bounds).cgPath
        } else {
            targetView.layer.shadowOpacity = 0
            targetView.layer.shadowPath = nil
        }
    }
}
#endif
