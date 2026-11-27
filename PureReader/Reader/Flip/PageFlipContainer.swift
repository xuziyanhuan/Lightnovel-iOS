#if canImport(UIKit)
import UIKit

/// Data & interaction bridge between `ReaderViewController` and any concrete flip container.
public protocol PageFlipContainerDelegate: AnyObject {
    func flipContainerCurrentPage(_ container: PageFlipContainer) -> PaginatedPage?
    func flipContainer(_ container: PageFlipContainer, pageBefore page: PaginatedPage) -> PaginatedPage?
    func flipContainer(_ container: PageFlipContainer, pageAfter page: PaginatedPage) -> PaginatedPage?
    func flipContainer(_ container: PageFlipContainer, makePageViewControllerFor page: PaginatedPage) -> ReaderPageViewController
    func flipContainer(_ container: PageFlipContainer, didDisplayPage page: PaginatedPage)
    func flipContainerDidTapCenterMenu(_ container: PageFlipContainer)
    func flipContainerDidReachBoundary(_ container: PageFlipContainer, isStart: Bool)
    func flipContainerCurrentSettings(_ container: PageFlipContainer) -> ReaderSettings
}

/// Unified abstraction modeled after Qidian's `QDReaderFlip` animators.
public protocol PageFlipContainer: UIViewController {
    var flipDelegate: PageFlipContainerDelegate? { get set }

    func display(page: PaginatedPage, animated: Bool)
    func goToNextPage(animated: Bool)
    func goToPreviousPage(animated: Bool)
    func reloadCurrentAppearance()
}

/// Standard 3-zone reader tap classification (Left = Prev, Center = Menu, Right = Next),
/// respecting both `tapToTurnPage` (master tap-to-turn switch) and `singleHandMode` (left tap also goes next).
public enum ReaderTapZone {
    case previous
    case menu
    case next

    public static func classify(point: CGPoint, in bounds: CGRect, settings: ReaderSettings) -> ReaderTapZone {
        guard settings.tapToTurnPage else {
            return .menu
        }
        let ratio = point.x / max(1, bounds.width)
        let yRatio = point.y / max(1, bounds.height)
        // Center box (middle 34% horizontally, middle 56% vertically) toggles menu
        if ratio >= 0.33 && ratio <= 0.67 && yRatio >= 0.22 && yRatio <= 0.78 {
            return .menu
        }
        if ratio < 0.33 {
            return settings.singleHandMode ? .next : .previous
        }
        return .next
    }
}
#endif
