#if canImport(UIKit)
import UIKit

/// Soft filled-pill battery indicator matching Qidian's top-right status bar style.
public final class BatteryIndicatorView: UIView {
    public var level: Float = 0.85 {
        didSet {
            if abs(level - oldValue) > 0.005 {
                setNeedsDisplay()
            }
        }
    }
    public var trackColor: UIColor = UIColor.black.withAlphaComponent(0.12) {
        didSet {
            if trackColor != oldValue {
                setNeedsDisplay()
            }
        }
    }
    public var fillColor: UIColor = UIColor.black.withAlphaComponent(0.36) {
        didSet {
            if fillColor != oldValue {
                setNeedsDisplay()
            }
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: 21, height: 10)
    }

    public override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let bodyRect = CGRect(x: 0, y: 0.5, width: bounds.width - 2.6, height: bounds.height - 1.0)
        let bodyPath = UIBezierPath(roundedRect: bodyRect, cornerRadius: 2.5)
        trackColor.setFill()
        bodyPath.fill()

        // Solid muted charge fill clipped inside body rounded rect
        let clamped = CGFloat(max(0.08, min(1.0, level < 0 ? 0.85 : level)))
        ctx.saveGState()
        bodyPath.addClip()
        let fillRect = CGRect(
            x: bodyRect.minX,
            y: bodyRect.minY,
            width: bodyRect.width * clamped,
            height: bodyRect.height
        )
        fillColor.setFill()
        ctx.fill(fillRect)
        ctx.restoreGState()

        // Tiny battery terminal cap on the right
        let capRect = CGRect(x: bodyRect.maxX + 0.9, y: (bounds.height - 3.6) / 2.0, width: 1.5, height: 3.6)
        let capPath = UIBezierPath(roundedRect: capRect, cornerRadius: 0.7)
        trackColor.setFill()
        capPath.fill()
    }
}

/// Single-top-bar reading chrome matching Qidian Reader's exact layout:
/// - Left: `<` (interactive back button) + `章节标题 · XX.XX%`
/// - Right: `HH:mm` + soft rounded pill battery indicator
/// - Bottom: completely empty (zero bottom bar!)
public final class PageChromeView: UIView {
    public var onBackTapped: (() -> Void)?

    private let headerBackgroundView = UIView()
    private let backButton = UIButton(type: .custom)
    private let titleProgressLabel = UILabel()
    private let bookmarkDotView = UIImageView()
    private let timeLabel = UILabel()
    private let batteryView = BatteryIndicatorView()

    private var lastThemeID: ReaderThemeID?
    private var lastTitleProgressText: String?
    private var lastIsBookmarked: Bool?
    private var lastStatusRefreshTime: CFAbsoluteTime = 0

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        headerBackgroundView.isUserInteractionEnabled = false
        headerBackgroundView.isHidden = true
        addSubview(headerBackgroundView)

        let chevronConfig = UIImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)
        backButton.setImage(UIImage(systemName: "chevron.left", withConfiguration: chevronConfig), for: .normal)
        backButton.contentHorizontalAlignment = .left
        backButton.addTarget(self, action: #selector(handleBack), for: .touchUpInside)
        addSubview(backButton)

        titleProgressLabel.font = UIFont.systemFont(ofSize: 12.5, weight: .regular)
        titleProgressLabel.lineBreakMode = .byTruncatingTail
        titleProgressLabel.isUserInteractionEnabled = false
        addSubview(titleProgressLabel)

        bookmarkDotView.image = UIImage(systemName: "bookmark.fill")
        bookmarkDotView.contentMode = .scaleAspectFit
        bookmarkDotView.isHidden = true
        bookmarkDotView.isUserInteractionEnabled = false
        addSubview(bookmarkDotView)

        timeLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timeLabel.textAlignment = .right
        timeLabel.isUserInteractionEnabled = false
        addSubview(timeLabel)

        batteryView.isUserInteractionEnabled = false
        addSubview(batteryView)
    }

    /// Pass all touches through EXCEPT taps on the top-left `<` back button.
    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let expandedBackFrame = backButton.frame.insetBy(dx: -12, dy: -10)
        if !isHidden && expandedBackFrame.contains(point) {
            return backButton
        }
        return nil
    }

    /// Enables an opaque background strip behind the top header (used in vertical scroll mode so scrolling text never bleeds under the header).
    public func setOpaqueHeaderBackground(_ enabled: Bool, color: UIColor) {
        headerBackgroundView.isHidden = !enabled
        headerBackgroundView.backgroundColor = color
    }

    public func configure(
        bookTitle: String,
        chapterTitle: String,
        isFirstPageOfChapter: Bool,
        overallProgress: Double,
        isBookmarked: Bool,
        theme: ReaderTheme
    ) {
        let displayTitle = chapterTitle.isEmpty ? bookTitle : chapterTitle
        let percentText = String(format: "%.2f%%", overallProgress * 100.0)
        let combinedTitle = "\(displayTitle) · \(percentText)"

        if lastTitleProgressText != combinedTitle {
            lastTitleProgressText = combinedTitle
            titleProgressLabel.text = combinedTitle
        }

        if lastIsBookmarked != isBookmarked {
            lastIsBookmarked = isBookmarked
            bookmarkDotView.isHidden = !isBookmarked
        }

        if lastThemeID != theme.id {
            lastThemeID = theme.id
            let mutedColor = theme.textColor.withAlphaComponent(theme.isDark ? 0.40 : 0.42)
            backButton.tintColor = mutedColor
            titleProgressLabel.textColor = mutedColor
            timeLabel.textColor = mutedColor
            bookmarkDotView.tintColor = theme.highlightColor.withAlphaComponent(0.75)
            batteryView.trackColor = theme.textColor.withAlphaComponent(theme.isDark ? 0.16 : 0.14)
            batteryView.fillColor = theme.textColor.withAlphaComponent(theme.isDark ? 0.40 : 0.36)
        }

        // Battery level & HH:mm clock only need refreshing periodically, never 120 times/sec during scrolling
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastStatusRefreshTime >= 15.0 {
            lastStatusRefreshTime = now
            if !UIDevice.current.isBatteryMonitoringEnabled {
                UIDevice.current.isBatteryMonitoringEnabled = true
            }
            batteryView.level = UIDevice.current.batteryLevel
            let newTime = Self.timeFormatter.string(from: Date())
            if timeLabel.text != newTime {
                timeLabel.text = newTime
            }
        }
    }

    public func configure(
        bookTitle: String,
        page: PaginatedPage,
        overallProgress: Double,
        isBookmarked: Bool,
        theme: ReaderTheme
    ) {
        configure(
            bookTitle: bookTitle,
            chapterTitle: page.chapterTitle,
            isFirstPageOfChapter: page.isFirstPageOfChapter,
            overallProgress: overallProgress,
            isBookmarked: isBookmarked,
            theme: theme
        )
    }

    public func updateLayout(horizontalMargin: CGFloat, safeAreaInsets: UIEdgeInsets) {
        let topY = ReaderLayoutMetrics.topBarY(in: bounds, safeAreaInsets: safeAreaInsets)
        let topH = ReaderLayoutMetrics.topBarHeight

        headerBackgroundView.frame = CGRect(
            x: 0,
            y: 0,
            width: bounds.width,
            height: topY + topH + ReaderLayoutMetrics.topContentGap
        )

        let leftMargin = max(14, horizontalMargin - 2)
        let rightLimit = bounds.width - leftMargin

        // Right cluster: [HH:mm] [battery] (matching Qidian screenshot!)
        let batSize = batteryView.intrinsicContentSize
        batteryView.frame = CGRect(
            x: rightLimit - batSize.width,
            y: topY + (topH - batSize.height) / 2,
            width: batSize.width,
            height: batSize.height
        )
        let timeW: CGFloat = 38
        timeLabel.frame = CGRect(
            x: batteryView.frame.minX - 5 - timeW,
            y: topY,
            width: timeW,
            height: topH
        )

        var titleRightBound = timeLabel.frame.minX - 8
        let bmSize: CGFloat = 11
        bookmarkDotView.frame = CGRect(
            x: titleRightBound - bmSize,
            y: topY + (topH - bmSize) / 2,
            width: bmSize,
            height: bmSize
        )
        if !bookmarkDotView.isHidden {
            titleRightBound = bookmarkDotView.frame.minX - 6
        }

        // Left cluster: [<] [chapterTitle · XX.XX%]
        let backW: CGFloat = 14
        backButton.frame = CGRect(x: leftMargin, y: topY, width: backW, height: topH)

        let titleX = backButton.frame.maxX + 2
        titleProgressLabel.frame = CGRect(
            x: titleX,
            y: topY,
            width: max(40, titleRightBound - titleX),
            height: topH
        )
    }

    @objc private func handleBack() {
        onBackTapped?()
    }
}
#endif
