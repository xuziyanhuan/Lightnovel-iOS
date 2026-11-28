#if canImport(UIKit)
import UIKit

public protocol ReaderMenuOverlayDelegate: AnyObject {
    func menuDidTapBack(_ menu: ReaderMenuOverlayView)
    func menuDidTapToggleBookmark(_ menu: ReaderMenuOverlayView)
    func menuDidTapPreviousChapter(_ menu: ReaderMenuOverlayView)
    func menuDidTapNextChapter(_ menu: ReaderMenuOverlayView)
    func menu(_ menu: ReaderMenuOverlayView, didCommitChapterIndex index: Int)
    func menuDidTapCatalog(_ menu: ReaderMenuOverlayView)
    func menuDidTapToggleNightMode(_ menu: ReaderMenuOverlayView)
    func menuDidTapSettings(_ menu: ReaderMenuOverlayView)
    func menuDidRequestDismiss(_ menu: ReaderMenuOverlayView)
}

/// Pure top/bottom reader toolbar overlay modeled after `QDReaderSettingViewController`,
/// `QDReaderSettingToolsTopBar`, `QDReaderSettingToolsBar`, and `QDReaderChapterPrgoressView`.
public final class ReaderMenuOverlayView: UIView {
    public weak var delegate: ReaderMenuOverlayDelegate?

    private let dimView = UIView()
    private let topBar = UIView()
    private let bottomBar = UIView()
    private let topSeparator = UIView()
    private let bottomSeparator = UIView()

    // Top bar items (Qidian-style minimal bar: back + bookmark, no book title)
    private let backButton = UIButton(type: .system)
    private let bookmarkButton = UIButton(type: .system)

    // Chapter progress preview bubble (shown while scrubbing slider)
    private let previewBubble = UIView()
    private let previewTitleLabel = UILabel()
    private let previewPercentLabel = UILabel()

    // Bottom bar chapter slider row
    private let prevChapterButton = UIButton(type: .system)
    private let chapterSlider = ReaderSlider()
    private let nextChapterButton = UIButton(type: .system)

    // Bottom bar 3-tab pure action row: 目录 / 夜间(日间) / 设置
    private let tabStack = UIStackView()
    private var catalogBtn: UIButton!
    private var nightBtn: UIButton!
    private var settingsBtn: UIButton!

    private var chapters: [ChapterMeta] = []
    private var currentTheme: ReaderTheme = ReaderTheme.theme(for: .white)
    public private(set) var isMenuVisible = false

    private let topBarContentHeight: CGFloat = 46
    private let bottomBarContentHeight: CGFloat = 112

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        dimView.backgroundColor = .clear
        dimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleBackdropTap)))
        addSubview(dimView)

        // Top Bar
        addSubview(topBar)
        topBar.addSubview(topSeparator)

        backButton.setImage(UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)), for: .normal)
        backButton.addTarget(self, action: #selector(onBack), for: .touchUpInside)
        topBar.addSubview(backButton)

        bookmarkButton.setImage(UIImage(systemName: "bookmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), for: .normal)
        bookmarkButton.addTarget(self, action: #selector(onBookmark), for: .touchUpInside)
        topBar.addSubview(bookmarkButton)

        // Preview Bubble
        previewBubble.layer.cornerRadius = 10
        previewBubble.layer.shadowColor = UIColor.black.cgColor
        previewBubble.layer.shadowOpacity = 0.14
        previewBubble.layer.shadowRadius = 8
        previewBubble.layer.shadowOffset = CGSize(width: 0, height: 3)
        previewBubble.alpha = 0
        addSubview(previewBubble)

        previewTitleLabel.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        previewTitleLabel.textAlignment = .center
        previewTitleLabel.lineBreakMode = .byTruncatingTail
        previewBubble.addSubview(previewTitleLabel)

        previewPercentLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        previewPercentLabel.textAlignment = .center
        previewBubble.addSubview(previewPercentLabel)

        // Bottom Bar
        addSubview(bottomBar)
        bottomBar.addSubview(bottomSeparator)

        let chevronConfig = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        var prevCfg = UIButton.Configuration.plain()
        prevCfg.title = "上一章"
        prevCfg.image = UIImage(systemName: "chevron.left", withConfiguration: chevronConfig)
        prevCfg.imagePlacement = .leading
        prevCfg.imagePadding = 3
        prevCfg.contentInsets = .zero
        prevCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 13)
            return out
        }
        prevChapterButton.configuration = prevCfg
        prevChapterButton.addTarget(self, action: #selector(onPrevChapter), for: .touchUpInside)

        var nextCfg = UIButton.Configuration.plain()
        nextCfg.title = "下一章"
        nextCfg.image = UIImage(systemName: "chevron.right", withConfiguration: chevronConfig)
        nextCfg.imagePlacement = .trailing
        nextCfg.imagePadding = 3
        nextCfg.contentInsets = .zero
        nextCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 13)
            return out
        }
        nextChapterButton.configuration = nextCfg
        nextChapterButton.addTarget(self, action: #selector(onNextChapter), for: .touchUpInside)

        chapterSlider.hapticInterval = 1.0
        chapterSlider.onValueChanged = { [weak self] _ in
            self?.onSliderChanged()
        }
        chapterSlider.onEditingEnded = { [weak self] _ in
            self?.onSliderFinished()
        }

        bottomBar.addSubview(prevChapterButton)
        bottomBar.addSubview(chapterSlider)
        bottomBar.addSubview(nextChapterButton)

        tabStack.axis = .horizontal
        tabStack.distribution = .fillEqually
        catalogBtn = makeTabButton(title: "目录", symbol: "list.bullet", action: #selector(onCatalog))
        nightBtn = makeTabButton(title: "夜间", symbol: "moon", action: #selector(onToggleNight))
        settingsBtn = makeTabButton(title: "设置", symbol: "textformat.size", action: #selector(onSettings))
        [catalogBtn, nightBtn, settingsBtn].forEach { tabStack.addArrangedSubview($0) }
        bottomBar.addSubview(tabStack)
    }

    private func makeTabButton(title: String, symbol: String, action: Selector) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
        config.title = title
        config.imagePlacement = .top
        config.imagePadding = 5
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 11, weight: .regular)
            return out
        }
        let btn = UIButton(configuration: config)
        btn.addTarget(self, action: action, for: .touchUpInside)
        return btn
    }

    public func configure(
        bookTitle: String,
        chapters: [ChapterMeta],
        currentChapterIndex: Int,
        isBookmarked: Bool,
        theme: ReaderTheme
    ) {
        _ = bookTitle
        self.chapters = chapters
        self.currentTheme = theme

        let bookmarkSymbol = isBookmarked ? "bookmark.fill" : "bookmark"
        bookmarkButton.setImage(UIImage(systemName: bookmarkSymbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17)), for: .normal)
        bookmarkButton.tintColor = isBookmarked ? theme.highlightColor : theme.textColor

        let maxIdx = max(0, chapters.count - 1)
        chapterSlider.minimumValue = 0
        chapterSlider.maximumValue = Float(maxIdx)
        chapterSlider.value = Float(min(max(0, currentChapterIndex), maxIdx))
        chapterSlider.isEnabled = chapters.count > 1

        prevChapterButton.isEnabled = currentChapterIndex > 0
        nextChapterButton.isEnabled = currentChapterIndex < maxIdx

        applyTheme(theme)
    }

    public func applyTheme(_ theme: ReaderTheme) {
        currentTheme = theme
        topBar.backgroundColor = theme.panelBackgroundColor
        bottomBar.backgroundColor = theme.panelBackgroundColor
        topSeparator.backgroundColor = theme.separatorColor
        bottomSeparator.backgroundColor = theme.separatorColor

        backButton.tintColor = theme.textColor

        prevChapterButton.tintColor = theme.textColor
        nextChapterButton.tintColor = theme.textColor
        prevChapterButton.configurationUpdateHandler = { [weak self] btn in
            guard let self else { return }
            btn.configuration?.baseForegroundColor = btn.isEnabled
                ? self.currentTheme.textColor
                : self.currentTheme.secondaryTextColor.withAlphaComponent(0.45)
        }
        nextChapterButton.configurationUpdateHandler = { [weak self] btn in
            guard let self else { return }
            btn.configuration?.baseForegroundColor = btn.isEnabled
                ? self.currentTheme.textColor
                : self.currentTheme.secondaryTextColor.withAlphaComponent(0.45)
        }
        prevChapterButton.setNeedsUpdateConfiguration()
        nextChapterButton.setNeedsUpdateConfiguration()

        chapterSlider.applyTheme(theme)

        previewBubble.backgroundColor = theme.panelBackgroundColor
        previewBubble.layer.borderWidth = 0.5
        previewBubble.layer.borderColor = theme.separatorColor.cgColor
        previewTitleLabel.textColor = theme.textColor
        previewPercentLabel.textColor = theme.secondaryTextColor

        [catalogBtn, nightBtn, settingsBtn].forEach { $0?.tintColor = theme.textColor }
        var nightConfig = nightBtn.configuration
        nightConfig?.title = theme.isDark ? "日间" : "夜间"
        nightConfig?.image = UIImage(
            systemName: theme.isDark ? "sun.max" : "moon",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        )
        nightBtn.configuration = nightConfig
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        dimView.frame = bounds
        layoutBars(visible: isMenuVisible)
    }

    private func layoutBars(visible: Bool) {
        let topSafe = safeAreaInsets.top
        let bottomSafe = safeAreaInsets.bottom
        let topHeight = topSafe + topBarContentHeight
        let bottomHeight = bottomSafe + bottomBarContentHeight

        topBar.frame = CGRect(
            x: 0,
            y: visible ? 0 : -topHeight,
            width: bounds.width,
            height: topHeight
        )
        topSeparator.frame = CGRect(x: 0, y: topHeight - 0.5, width: bounds.width, height: 0.5)
        backButton.frame = CGRect(x: 8, y: topSafe + 3, width: 40, height: 40)
        bookmarkButton.frame = CGRect(x: bounds.width - 48, y: topSafe + 3, width: 40, height: 40)

        bottomBar.frame = CGRect(
            x: 0,
            y: visible ? (bounds.height - bottomHeight) : bounds.height,
            width: bounds.width,
            height: bottomHeight
        )
        bottomSeparator.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0.5)

        let sliderRowY: CGFloat = 12
        prevChapterButton.frame = CGRect(x: 12, y: sliderRowY, width: 64, height: 34)
        nextChapterButton.frame = CGRect(x: bounds.width - 76, y: sliderRowY, width: 64, height: 34)
        chapterSlider.frame = CGRect(x: 84, y: sliderRowY, width: bounds.width - 168, height: 34)

        tabStack.frame = CGRect(x: 16, y: 54, width: bounds.width - 32, height: 52)

        let bubbleWidth = min(bounds.width - 48, 280)
        previewBubble.frame = CGRect(
            x: (bounds.width - bubbleWidth) / 2,
            y: bounds.height - bottomHeight - 68,
            width: bubbleWidth,
            height: 56
        )
        previewTitleLabel.frame = CGRect(x: 14, y: 8, width: bubbleWidth - 28, height: 20)
        previewPercentLabel.frame = CGRect(x: 14, y: 30, width: bubbleWidth - 28, height: 18)
    }

    public func show(animated: Bool = true) {
        isHidden = false
        UIView.performWithoutAnimation {
            self.isMenuVisible = false
            self.layoutBars(visible: false)
            self.dimView.alpha = 0
            self.layoutIfNeeded()
        }

        isMenuVisible = true
        let animations = {
            self.dimView.alpha = 1
            self.layoutBars(visible: true)
        }
        if animated {
            // Mirrors QDReaderSettingViewController.qd_show: 0.30s easeOut
            UIView.animate(
                withDuration: 0.30,
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState],
                animations: animations
            )
        } else {
            animations()
        }
    }

    public func hide(animated: Bool = true, duration: TimeInterval = 0.40, completion: (() -> Void)? = nil) {
        isMenuVisible = false
        previewBubble.alpha = 0
        let animations = {
            self.dimView.alpha = 0
            self.layoutBars(visible: false)
        }
        if animated {
            // Mirrors QDReaderSettingViewController.qd_hideWithCompletion: 0.40s easeInOut
            UIView.animate(
                withDuration: duration,
                delay: 0,
                options: [.curveEaseInOut, .beginFromCurrentState],
                animations: animations
            ) { _ in
                if !self.isMenuVisible {
                    self.isHidden = true
                }
                completion?()
            }
        } else {
            animations()
            isHidden = true
            completion?()
        }
    }

    // MARK: - Actions

    @objc private func handleBackdropTap() { delegate?.menuDidRequestDismiss(self) }
    @objc private func onBack() { delegate?.menuDidTapBack(self) }
    @objc private func onBookmark() { delegate?.menuDidTapToggleBookmark(self) }
    @objc private func onPrevChapter() { delegate?.menuDidTapPreviousChapter(self) }
    @objc private func onNextChapter() { delegate?.menuDidTapNextChapter(self) }
    @objc private func onCatalog() { delegate?.menuDidTapCatalog(self) }
    @objc private func onToggleNight() { delegate?.menuDidTapToggleNightMode(self) }
    @objc private func onSettings() { delegate?.menuDidTapSettings(self) }

    @objc private func onSliderChanged() {
        guard !chapters.isEmpty else { return }
        let idx = min(max(0, Int(round(chapterSlider.value))), chapters.count - 1)
        previewTitleLabel.text = chapters[idx].title
        let pct = chapters.count > 1 ? (Double(idx) / Double(chapters.count - 1)) * 100.0 : 100.0
        previewPercentLabel.text = String(format: "第 %d / %d 章 · %.1f%%", idx + 1, chapters.count, pct)
        if previewBubble.alpha < 1 {
            UIView.animate(withDuration: 0.15) { self.previewBubble.alpha = 1 }
        }
    }

    @objc private func onSliderFinished() {
        UIView.animate(withDuration: 0.15) { self.previewBubble.alpha = 0 }
        guard !chapters.isEmpty else { return }
        let idx = min(max(0, Int(round(chapterSlider.value))), chapters.count - 1)
        chapterSlider.value = Float(idx)
        delegate?.menu(self, didCommitChapterIndex: idx)
    }
}
#endif
