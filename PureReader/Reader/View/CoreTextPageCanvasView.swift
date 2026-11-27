#if canImport(UIKit)
import UIKit
import CoreText

/// Shared geometry helper copied directly from Qidian's `QDReaderPageChromeView` (`0x1014178cc` & `0x1014175a0`):
/// - `topStatusView.height = 32.0`
/// - Portrait full-screen iPhone: `topStatusView.y = safeAreaInsets.top - 10.0` (e.g. 59 - 10 = 49pt -> bar spans 49..81pt, center 65pt)
/// - Portrait non-notched iPhone: `topStatusView.y = 20.0`
/// - Landscape: `topStatusView.y = 12.0`
/// - Zero bottom status bar.
public enum ReaderLayoutMetrics {
    public static let topBarHeight: CGFloat = 32
    public static let topContentGap: CGFloat = 10

    /// Exact Y-origin of Qidian's `QDTopStatusView` inside `QDReaderPageChromeView`.
    public static func topBarY(in bounds: CGRect, safeAreaInsets: UIEdgeInsets) -> CGFloat {
        // Landscape (height < width): Qidian uses 12.0
        if bounds.height < bounds.width {
            return 12
        }
        // Full-screen Face ID / Notch / Dynamic Island iPhone: Qidian uses safeAreaInsets.top - 10.0
        if safeAreaInsets.top > 20 {
            return safeAreaInsets.top - 10
        }
        return 20
    }

    /// Clean empty bottom margin (no bottom bar at all, matching Qidian).
    public static func bottomContentMargin(safeAreaInsets: UIEdgeInsets) -> CGFloat {
        safeAreaInsets.bottom >= 20 ? 28 : 18
    }

    public static func contentFrame(
        in bounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        settings: ReaderSettings
    ) -> CGRect {
        let horizontal = settings.margin.horizontalInset
        let topY = topBarY(in: bounds, safeAreaInsets: safeAreaInsets) + topBarHeight + topContentGap
        let bottomY = bounds.height - bottomContentMargin(safeAreaInsets: safeAreaInsets)

        let width = max(80, bounds.width - horizontal * 2)
        let height = max(80, bottomY - topY)
        return CGRect(x: horizontal, y: topY, width: width, height: height)
    }
}

/// High-DPI CoreText rendering surface.
public final class CoreTextPageCanvasView: UIView {
    public var ctFrame: CTFrame? {
        didSet {
            if ctFrame !== oldValue {
                setNeedsDisplay()
            }
        }
    }

    /// Optional explicit CoreText coordinate height (when a single-pass CTFrame was laid out in a taller
    /// bounding box than `bounds.height`, e.g., seamless vertical scroll slices).
    public var frameOriginHeight: CGFloat? {
        didSet {
            if frameOriginHeight != oldValue {
                setNeedsDisplay()
            }
        }
    }

    private var appliedThemeID: ReaderThemeID?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Configures CoreText content and opaque solid background (avoiding GPU alpha blending on non-textured themes).
    public func configure(ctFrame: CTFrame?, frameOriginHeight: CGFloat? = nil, theme: ReaderTheme) {
        var needsRedraw = false

        if appliedThemeID != theme.id {
            appliedThemeID = theme.id
            if theme.texture == .none {
                isOpaque = true
                backgroundColor = theme.backgroundColor
            } else {
                isOpaque = false
                backgroundColor = .clear
            }
            needsRedraw = true
        }

        if self.frameOriginHeight != frameOriginHeight {
            self.frameOriginHeight = frameOriginHeight
            needsRedraw = true
        }

        if self.ctFrame !== ctFrame {
            self.ctFrame = ctFrame
            needsRedraw = true
        }

        if needsRedraw {
            setNeedsDisplay()
        }
    }

    public override func draw(_ rect: CGRect) {
        guard let ctFrame, let ctx = UIGraphicsGetCurrentContext() else { return }
        if isOpaque, let bg = backgroundColor {
            bg.setFill()
            ctx.fill(rect)
        }
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: frameOriginHeight ?? bounds.height)
        ctx.scaleBy(x: 1.0, y: -1.0)
        CTFrameDraw(ctFrame, ctx)
        ctx.restoreGState()
    }
}
#endif
