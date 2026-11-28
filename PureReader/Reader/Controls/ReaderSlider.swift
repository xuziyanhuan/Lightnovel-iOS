#if canImport(UIKit)
import UIKit

/// Calm, low-distraction monochrome capsule slider used across all 4 reader controls:
/// - Chapter progress scrubber (`ReaderMenuOverlayView`)
/// - Screen brightness slider (`ReaderSettingsPanelView`)
/// - Discrete line-spacing & margin stepped sliders (`ReaderSettingsPanelView`)
///
/// Visual design:
/// - Full-height 20pt recessed matte capsule trough with subtle tonal fill (no loud accent colors)
/// - Flush 20pt matte circular thumb nestled directly inside the capsule
/// - Tap-anywhere-on-track support, generous 44pt vertical hit area, and light haptic feedback
public final class ReaderSlider: UIControl {
    public var minimumValue: Float = 0 {
        didSet {
            if maximumValue < minimumValue { maximumValue = minimumValue }
            clampAndLayout(animated: false)
        }
    }

    public var maximumValue: Float = 1 {
        didSet {
            if maximumValue < minimumValue { maximumValue = minimumValue }
            clampAndLayout(animated: false)
        }
    }

    public var value: Float = 0 {
        didSet {
            let clamped = clampedValue(value)
            if clamped != value {
                value = clamped
                return
            }
            updateGeometry(animated: false)
        }
    }

    /// When non-nil, snaps to `0...(steps - 1)` and renders subtle tick dots inside the capsule.
    public let numberOfSteps: Int?

    /// Optional haptic detent interval for continuous sliders (e.g., `1.0` for integer chapter scrubbing).
    public var hapticInterval: Float?

    public var onValueChanged: ((Float) -> Void)?
    public var onEditingEnded: ((Float) -> Void)?

    public private(set) var isDraggingSlider = false

    // MARK: - Subviews

    private let capsuleView = UIView()
    private let activeTrackView = UIView()
    private var tickViews: [UIView] = []
    private let thumbView = UIView()

    // MARK: - Styling State

    private var activeTickColor: UIColor = UIColor.white.withAlphaComponent(0.18)
    private var inactiveTickColor: UIColor = UIColor.white.withAlphaComponent(0.12)
    private var idleThumbColor: UIColor = UIColor(white: 0.45, alpha: 1.0)
    private var draggingThumbColor: UIColor = UIColor(white: 0.52, alpha: 1.0)

    private let trackHeight: CGFloat = 20.0
    private let thumbDiameter: CGFloat = 20.0

    private let selectionFeedback = UISelectionFeedbackGenerator()
    private var lastHapticBucket: Int?

    // MARK: - Init

    public init(numberOfSteps: Int? = nil) {
        if let steps = numberOfSteps {
            self.numberOfSteps = max(2, steps)
        } else {
            self.numberOfSteps = nil
        }
        super.init(frame: .zero)
        if let steps = self.numberOfSteps {
            self.minimumValue = 0
            self.maximumValue = Float(steps - 1)
        }
        setupViews()
    }

    required init?(coder: NSCoder) {
        self.numberOfSteps = nil
        super.init(coder: coder)
        setupViews()
    }

    private func setupViews() {
        backgroundColor = .clear
        isExclusiveTouch = true

        capsuleView.isUserInteractionEnabled = false
        capsuleView.clipsToBounds = true
        capsuleView.layer.cornerRadius = trackHeight / 2
        addSubview(capsuleView)

        activeTrackView.isUserInteractionEnabled = false
        capsuleView.addSubview(activeTrackView)

        if let steps = numberOfSteps {
            for _ in 0..<steps {
                let dot = UIView()
                dot.isUserInteractionEnabled = false
                dot.layer.cornerRadius = 1.5
                capsuleView.addSubview(dot)
                tickViews.append(dot)
            }
        }

        thumbView.isUserInteractionEnabled = false
        thumbView.bounds = CGRect(x: 0, y: 0, width: thumbDiameter, height: thumbDiameter)
        thumbView.layer.cornerRadius = thumbDiameter / 2
        addSubview(thumbView)
    }

    public override var isEnabled: Bool {
        didSet {
            alpha = isEnabled ? 1.0 : 0.38
        }
    }

    // MARK: - Theme

    public func applyTheme(_ theme: ReaderTheme) {
        if theme.isDark {
            capsuleView.backgroundColor = UIColor.white.withAlphaComponent(0.055)
            activeTrackView.backgroundColor = UIColor.white.withAlphaComponent(0.055)
            if theme.id == .darkGreen {
                idleThumbColor = Self.blendedColor(base: theme.panelBackgroundColor, overlay: theme.textColor, ratio: 0.58)
                draggingThumbColor = Self.blendedColor(base: theme.panelBackgroundColor, overlay: theme.textColor, ratio: 0.70)
            } else {
                idleThumbColor = Self.blendedColor(base: theme.panelBackgroundColor, overlay: .white, ratio: 0.36)
                draggingThumbColor = Self.blendedColor(base: theme.panelBackgroundColor, overlay: .white, ratio: 0.44)
            }
            activeTickColor = UIColor.white.withAlphaComponent(0.18)
            inactiveTickColor = UIColor.white.withAlphaComponent(0.13)
        } else {
            capsuleView.backgroundColor = theme.textColor.withAlphaComponent(0.075)
            activeTrackView.backgroundColor = theme.textColor.withAlphaComponent(0.085)
            idleThumbColor = Self.blendedColor(base: theme.panelBackgroundColor, overlay: theme.textColor, ratio: 0.36)
            draggingThumbColor = Self.blendedColor(base: theme.panelBackgroundColor, overlay: theme.textColor, ratio: 0.46)
            activeTickColor = theme.textColor.withAlphaComponent(0.18)
            inactiveTickColor = theme.textColor.withAlphaComponent(0.12)
        }

        thumbView.backgroundColor = isDraggingSlider ? draggingThumbColor : idleThumbColor
        updateTickColors()
    }

    public func setValue(_ newValue: Float, animated: Bool) {
        let clamped = clampedValue(newValue)
        value = clamped
        updateGeometry(animated: animated)
    }

    // MARK: - Layout

    public override func layoutSubviews() {
        super.layoutSubviews()
        updateGeometry(animated: false)
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let minHitHeight: CGFloat = 44
        let extraY = max(0, (minHitHeight - bounds.height) / 2)
        let expanded = bounds.insetBy(dx: -8, dy: -extraY)
        return expanded.contains(point)
    }

    private var normalizedValue: CGFloat {
        let span = maximumValue - minimumValue
        guard span > 0 else { return 0 }
        return CGFloat(max(0, min(1, (value - minimumValue) / span)))
    }

    private func clampedValue(_ raw: Float) -> Float {
        let clamped = min(max(raw, minimumValue), maximumValue)
        if let steps = numberOfSteps {
            let idx = min(max(0, Int(round(clamped))), steps - 1)
            return Float(idx)
        }
        return clamped
    }

    private func clampAndLayout(animated: Bool) {
        value = clampedValue(value)
        updateGeometry(animated: animated)
    }

    private func updateGeometry(animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        let midY = bounds.midY
        let halfThumb = thumbDiameter / 2
        let usableW = max(1, bounds.width - thumbDiameter)
        let norm = normalizedValue
        let thumbX = halfThumb + usableW * norm

        let applyLayout = {
            self.capsuleView.frame = CGRect(
                x: 0,
                y: midY - self.trackHeight / 2,
                width: self.bounds.width,
                height: self.trackHeight
            )
            self.capsuleView.layer.cornerRadius = self.trackHeight / 2

            // Ends cleanly at thumb center so circular thumb masks the right edge seamlessly.
            self.activeTrackView.frame = CGRect(
                x: 0,
                y: 0,
                width: norm <= 0.0001 ? 0 : thumbX,
                height: self.trackHeight
            )

            self.thumbView.center = CGPoint(x: thumbX, y: midY)

            if let steps = self.numberOfSteps, steps >= 2 {
                let dotSize: CGFloat = 3.0
                for (i, dot) in self.tickViews.enumerated() {
                    let ratio = CGFloat(i) / CGFloat(steps - 1)
                    let cx = halfThumb + usableW * ratio
                    dot.frame = CGRect(
                        x: cx - dotSize / 2,
                        y: (self.trackHeight - dotSize) / 2,
                        width: dotSize,
                        height: dotSize
                    )
                }
            }
        }

        updateTickColors()

        if animated {
            UIView.animate(
                withDuration: 0.16,
                delay: 0,
                usingSpringWithDamping: 0.85,
                initialSpringVelocity: 0.3,
                options: [.beginFromCurrentState, .allowUserInteraction],
                animations: applyLayout
            )
        } else {
            applyLayout()
        }
    }

    private func updateTickColors() {
        guard let steps = numberOfSteps, steps >= 2 else { return }
        let selectedIdx = Int(round(value))
        for (i, dot) in tickViews.enumerated() {
            dot.backgroundColor = (i <= selectedIdx) ? activeTickColor : inactiveTickColor
            dot.isHidden = (i == selectedIdx)
        }
    }

    private func setDraggingVisualState(_ dragging: Bool) {
        guard isDraggingSlider != dragging else { return }
        isDraggingSlider = dragging
        UIView.animate(
            withDuration: 0.16,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]
        ) {
            self.thumbView.backgroundColor = dragging ? self.draggingThumbColor : self.idleThumbColor
        }
    }

    // MARK: - Touch Tracking

    public override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled else { return false }
        selectionFeedback.prepare()
        lastHapticBucket = currentHapticBucket(for: value)
        setDraggingVisualState(true)
        updateValue(for: touch.location(in: self), animateStepSnap: numberOfSteps != nil)
        return true
    }

    public override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled else { return false }
        updateValue(for: touch.location(in: self), animateStepSnap: numberOfSteps != nil)
        return true
    }

    public override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch {
            updateValue(for: touch.location(in: self), animateStepSnap: numberOfSteps != nil)
        }
        setDraggingVisualState(false)
        onEditingEnded?(value)
    }

    public override func cancelTracking(with event: UIEvent?) {
        setDraggingVisualState(false)
        onEditingEnded?(value)
    }

    private func updateValue(for point: CGPoint, animateStepSnap: Bool) {
        let halfThumb = thumbDiameter / 2
        let usableW = max(1, bounds.width - thumbDiameter)
        let norm = max(0, min(1, (point.x - halfThumb) / usableW))
        let raw = minimumValue + Float(norm) * (maximumValue - minimumValue)
        let nextValue = clampedValue(raw)

        let changed = abs(nextValue - value) > 0.0001
        if changed {
            value = nextValue
            updateGeometry(animated: animateStepSnap)

            let bucket = currentHapticBucket(for: nextValue)
            if let bucket, bucket != lastHapticBucket {
                lastHapticBucket = bucket
                selectionFeedback.selectionChanged()
                selectionFeedback.prepare()
            }

            onValueChanged?(value)
            sendActions(for: .valueChanged)
        }
    }

    private func currentHapticBucket(for val: Float) -> Int? {
        if numberOfSteps != nil {
            return Int(round(val))
        }
        if let interval = hapticInterval, interval > 0 {
            return Int(round(val / interval))
        }
        return nil
    }

    private static func blendedColor(base: UIColor, overlay: UIColor, ratio: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        base.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        overlay.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        let t = max(0, min(1, ratio))
        return UIColor(
            red: r1 + (r2 - r1) * t,
            green: g1 + (g2 - g1) * t,
            blue: b1 + (b2 - b1) * t,
            alpha: a1 + (a2 - a1) * t
        )
    }
}
#endif
