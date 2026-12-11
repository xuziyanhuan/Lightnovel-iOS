#if canImport(UIKit)
import UIKit

public protocol ReaderSettingsPanelDelegate: AnyObject {
    func settingsPanel(_ panel: ReaderSettingsPanelView, didUpdate settings: ReaderSettings, requiresRepagination: Bool)
    func settingsPanel(_ panel: ReaderSettingsPanelView, didChangeFlipMode flipMode: FlipMode)
    func settingsPanelDidRequestDismiss(_ panel: ReaderSettingsPanelView)
}

/// Qidian 5.9-inspired reader settings sheet replicating:
/// - Main compact 4-row sheet (`QDReaderSettingStyleSettingView`):
///   1. Brightness slider + `跟随系统` pill
///   2. Unified `A- | 19 | A+` pill + `系统黑体 ›` font button
///   3. Horizontal rounded-rect theme cards (`QDReaderSettingThemeItemCell`)
///   4. 3 pill action buttons (`翻页·XX`, `排版·XX`, `更多设置`)
/// - In-place sliding sub-panels:
///   - Font & Typography (`QDReaderSettingFontSettingView`)
///   - Flip Mode (`QDReaderSettingFlipSettingView`)
///   - More Settings (`QDNewReaderSettingsMoreViewController`: follow system dark mode, tap to turn, one-hand, indent)
public final class ReaderSettingsPanelView: UIView {
    public weak var delegate: ReaderSettingsPanelDelegate?

    private enum Page {
        case main
        case fontAndLayout
        case flipMode
        case more
    }

    private var currentPage: Page = .main
    private var settings: ReaderSettings = .default
    public private(set) var isPanelVisible = false

    // Containers
    private let dimView = UIView()
    private let sheetView = UIView()
    private let mainPageView = UIView()
    private let subPageContainer = UIView()
    private lazy var sheetPanGesture: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSheetPan(_:)))
        pan.delegate = self
        return pan
    }()

    // Sub-page navigation header
    private let subHeaderView = UIView()
    private let subBackButton = UIButton(type: .system)
    private let subTitleLabel = UILabel()
    private let subCloseButton = UIButton(type: .system)
    private let subHeaderSeparator = UIView()
    private let subContentScrollView = UIScrollView()

    // MARK: - Main Page Controls (QDReaderSettingStyleSettingView)

    // Row 1: Brightness
    private let brightnessLabel = UILabel()
    private let sunLowIcon = UIImageView()
    private let brightnessSlider = ReaderSlider()
    private let sunHighIcon = UIImageView()
    private let systemBrightnessPill = UIButton(type: .system)

    // Row 2: Font Size & Font Picker Entry
    private let fontSizeLabel = UILabel()
    private let fontSizePillBox = UIView()
    private let fontMinusButton = UIButton(type: .system)
    private let fontValueLabel = UILabel()
    private let fontPlusButton = UIButton(type: .system)
    private let fontEntryButton = UIButton(type: .system)

    // Row 3: Theme Cards
    private let themeLabel = UILabel()
    private let themeScrollView = UIScrollView()
    private let themeStack = UIStackView()
    private var themeCards: [ReaderThemeID: QidianThemeCard] = [:]

    // Row 4: Function Entry Pills (Flip / Layout / More)
    private let funcStack = UIStackView()
    private let flipEntryButton = UIButton(type: .system)
    private let layoutEntryButton = UIButton(type: .system)
    private let moreEntryButton = UIButton(type: .system)

    // MARK: - Sub-Page Controls

    // Font & Layout sub-page (replicates QDReaderSettingFontSettingView: lineSpacingSlider + marginSlider + fontCollectionView)
    private let fontSubView = UIStackView()
    private var fontCardButtons: [ReaderFontFamily: QidianFontCard] = [:]
    private let lineSpacingSliderRow = QidianSteppedSliderRow(
        title: "行距",
        stepNames: LineSpacingPreset.allCases.map(\.displayName)
    )
    private let marginSliderRow = QidianSteppedSliderRow(
        title: "边距",
        stepNames: PageMarginPreset.allCases.map(\.displayName)
    )
    private var fontSubSectionLabels: [UILabel] = []

    // Flip sub-page
    private let flipSubView = UIStackView()
    private var flipCardButtons: [FlipMode: UIButton] = [:]
    private var flipSubSectionLabels: [UILabel] = []
    private let flipTapRow = QidianSwitchRow(title: "点击翻页", subtitle: "轻触屏幕左右区域翻页，关闭后仅滑动翻页")
    private let flipOneHandRow = QidianSwitchRow(title: "左手点翻下页", subtitle: "点击屏幕左侧区域也翻到下一页")

    // More Settings sub-page
    private let moreSubView = UIStackView()
    private let moreDarkFollowRow = QidianSwitchRow(title: "深色模式跟随系统", subtitle: "随 iOS 外观自动切换浅色与深色主题")
    private let moreTapRow = QidianSwitchRow(title: "点击翻页", subtitle: "关闭后点击任意正文区域仅呼出菜单")
    private let moreOneHandRow = QidianSwitchRow(title: "左手点翻下页", subtitle: "单手握持时点击左侧也可翻下一页")
    private let moreIndentRow = QidianSwitchRow(title: "段首缩进两格", subtitle: "中文自然段首行自动空两格")

    private let mainSheetHeight: CGFloat = 246
    private let subSheetHeight: CGFloat = 396

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Setup

    private func setupViews() {
        dimView.backgroundColor = .clear
        dimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(onDismiss)))
        addSubview(dimView)

        sheetView.layer.cornerRadius = 16
        sheetView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        sheetView.layer.shadowColor = UIColor.black.cgColor
        sheetView.layer.shadowOpacity = 0.14
        sheetView.layer.shadowRadius = 14
        sheetView.layer.shadowOffset = CGSize(width: 0, height: -2)
        sheetView.clipsToBounds = false
        sheetView.addGestureRecognizer(sheetPanGesture)
        addSubview(sheetView)

        // Inner clip mask so rounded corners clip child views cleanly while outer shadow stays intact
        mainPageView.clipsToBounds = true
        mainPageView.layer.cornerRadius = 16
        mainPageView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        sheetView.addSubview(mainPageView)

        subPageContainer.clipsToBounds = true
        subPageContainer.layer.cornerRadius = 16
        subPageContainer.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        subPageContainer.isHidden = true
        sheetView.addSubview(subPageContainer)

        setupMainPage()
        setupSubPageShell()
        setupFontSubPage()
        setupFlipSubPage()
        setupMoreSubPage()
    }

    private func setupMainPage() {
        // Row 1: Brightness
        brightnessLabel.text = "亮度"
        brightnessLabel.font = UIFont.systemFont(ofSize: 13, weight: .regular)

        sunLowIcon.image = UIImage(systemName: "sun.min", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))
        sunLowIcon.contentMode = .scaleAspectFit

        brightnessSlider.minimumValue = 0.0
        brightnessSlider.maximumValue = 1.0
        brightnessSlider.onValueChanged = { [weak self] _ in
            self?.onBrightnessChanged()
        }

        sunHighIcon.image = UIImage(systemName: "sun.max", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15))
        sunHighIcon.contentMode = .scaleAspectFit

        systemBrightnessPill.setTitle("系统", for: .normal)
        systemBrightnessPill.titleLabel?.font = UIFont.systemFont(ofSize: 12, weight: .medium)
        systemBrightnessPill.layer.cornerRadius = 14
        systemBrightnessPill.addTarget(self, action: #selector(onToggleSystemBrightness), for: .touchUpInside)

        [brightnessLabel, sunLowIcon, brightnessSlider, sunHighIcon, systemBrightnessPill].forEach {
            mainPageView.addSubview($0)
        }

        // Row 2: Font Size & Font Entry
        fontSizeLabel.text = "字号"
        fontSizeLabel.font = UIFont.systemFont(ofSize: 13, weight: .regular)
        mainPageView.addSubview(fontSizeLabel)

        fontSizePillBox.layer.cornerRadius = 17
        mainPageView.addSubview(fontSizePillBox)

        fontMinusButton.setTitle("A-", for: .normal)
        fontMinusButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        fontMinusButton.addTarget(self, action: #selector(onDecreaseFont), for: .touchUpInside)

        fontValueLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        fontValueLabel.textAlignment = .center

        fontPlusButton.setTitle("A+", for: .normal)
        fontPlusButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        fontPlusButton.addTarget(self, action: #selector(onIncreaseFont), for: .touchUpInside)

        [fontMinusButton, fontValueLabel, fontPlusButton].forEach { fontSizePillBox.addSubview($0) }

        fontEntryButton.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .regular)
        fontEntryButton.layer.cornerRadius = 17
        fontEntryButton.addTarget(self, action: #selector(onOpenFontSubPage), for: .touchUpInside)
        mainPageView.addSubview(fontEntryButton)

        // Row 3: Theme Cards
        themeLabel.text = "背景"
        themeLabel.font = UIFont.systemFont(ofSize: 13, weight: .regular)
        mainPageView.addSubview(themeLabel)

        themeScrollView.showsHorizontalScrollIndicator = false
        themeScrollView.scrollsToTop = false
        mainPageView.addSubview(themeScrollView)

        themeStack.axis = .horizontal
        themeStack.alignment = .center
        themeStack.spacing = 10
        themeStack.translatesAutoresizingMaskIntoConstraints = false
        themeScrollView.addSubview(themeStack)

        NSLayoutConstraint.activate([
            themeStack.topAnchor.constraint(equalTo: themeScrollView.contentLayoutGuide.topAnchor),
            themeStack.leadingAnchor.constraint(equalTo: themeScrollView.contentLayoutGuide.leadingAnchor),
            themeStack.trailingAnchor.constraint(equalTo: themeScrollView.contentLayoutGuide.trailingAnchor),
            themeStack.bottomAnchor.constraint(equalTo: themeScrollView.contentLayoutGuide.bottomAnchor),
            themeStack.heightAnchor.constraint(equalTo: themeScrollView.frameLayoutGuide.heightAnchor)
        ])

        for (idx, theme) in ReaderTheme.allThemes.enumerated() {
            let card = QidianThemeCard(theme: theme)
            card.tag = idx
            card.addTarget(self, action: #selector(onSelectTheme(_:)), for: .touchUpInside)
            themeCards[theme.id] = card
            themeStack.addArrangedSubview(card)
        }

        // Row 4: Function Entry Pills (QDReaderSettingStyleSettingView.functionColumnView)
        funcStack.axis = .horizontal
        funcStack.distribution = .fillEqually
        funcStack.spacing = 10
        mainPageView.addSubview(funcStack)

        [
            (flipEntryButton, #selector(onOpenFlipSubPage)),
            (layoutEntryButton, #selector(onOpenFontSubPage)),
            (moreEntryButton, #selector(onOpenMoreSubPage))
        ].forEach { btn, action in
            btn.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .regular)
            btn.layer.cornerRadius = 17
            btn.addTarget(self, action: action, for: .touchUpInside)
            funcStack.addArrangedSubview(btn)
        }
    }

    private func setupSubPageShell() {
        subPageContainer.addSubview(subHeaderView)
        subHeaderView.addSubview(subHeaderSeparator)

        let backImg = UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        subBackButton.setImage(backImg, for: .normal)
        subBackButton.addTarget(self, action: #selector(onSubBack), for: .touchUpInside)
        subHeaderView.addSubview(subBackButton)

        subTitleLabel.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        subTitleLabel.textAlignment = .center
        subHeaderView.addSubview(subTitleLabel)

        let closeImg = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        subCloseButton.setImage(closeImg, for: .normal)
        subCloseButton.addTarget(self, action: #selector(onDismiss), for: .touchUpInside)
        subHeaderView.addSubview(subCloseButton)

        subContentScrollView.showsVerticalScrollIndicator = false
        subContentScrollView.delaysContentTouches = false
        subContentScrollView.scrollsToTop = false
        subPageContainer.addSubview(subContentScrollView)
    }

    private func setupFontSubPage() {
        fontSubView.axis = .vertical
        fontSubView.spacing = 14
        subContentScrollView.addSubview(fontSubView)

        // 7-gear Qidian Line Spacing Slider (超极密 .. 超级疏)
        lineSpacingSliderRow.onStepChanged = { [weak self] index in
            guard let self, let preset = LineSpacingPreset(rawValue: index) else { return }
            self.settings.lineSpacing = preset
            self.configure(with: self.settings)
            self.delegate?.settingsPanel(self, didUpdate: self.settings, requiresRepagination: true)
        }
        fontSubView.addArrangedSubview(lineSpacingSliderRow)

        // 5-gear Qidian Margin Slider (极密 .. 极疏)
        marginSliderRow.onStepChanged = { [weak self] index in
            guard let self, let margin = PageMarginPreset(rawValue: index) else { return }
            self.settings.margin = margin
            self.configure(with: self.settings)
            self.delegate?.settingsPanel(self, didUpdate: self.settings, requiresRepagination: true)
        }
        fontSubView.addArrangedSubview(marginSliderRow)

        // Font Family 2x2 Grid
        let fontTitle = makeSubSectionLabel("正文字体")
        fontSubSectionLabels.append(fontTitle)
        fontSubView.addArrangedSubview(fontTitle)

        let families = ReaderFontFamily.allCases
        let gridStack = UIStackView()
        gridStack.axis = .vertical
        gridStack.spacing = 10
        for rowIdx in stride(from: 0, to: families.count, by: 2) {
            let hStack = UIStackView()
            hStack.axis = .horizontal
            hStack.distribution = .fillEqually
            hStack.spacing = 10
            for col in 0..<2 where rowIdx + col < families.count {
                let family = families[rowIdx + col]
                let card = QidianFontCard(family: family)
                card.tag = rowIdx + col
                card.addTarget(self, action: #selector(onSelectFontFamily(_:)), for: .touchUpInside)
                fontCardButtons[family] = card
                hStack.addArrangedSubview(card)
            }
            gridStack.addArrangedSubview(hStack)
        }
        fontSubView.addArrangedSubview(gridStack)
    }

    private func setupFlipSubPage() {
        flipSubView.axis = .vertical
        flipSubView.spacing = 14
        subContentScrollView.addSubview(flipSubView)

        let modeTitle = makeSubSectionLabel("翻页动画")
        flipSubSectionLabels.append(modeTitle)
        flipSubView.addArrangedSubview(modeTitle)

        let row = UIStackView()
        row.axis = .horizontal
        row.distribution = .fillEqually
        row.spacing = 8
        for (idx, mode) in FlipMode.allCases.enumerated() {
            let btn = makeChoiceButton(title: mode.displayName, tag: idx, action: #selector(onSelectFlipMode(_:)))
            flipCardButtons[mode] = btn
            row.addArrangedSubview(btn)
        }
        flipSubView.addArrangedSubview(row)

        let tapTitle = makeSubSectionLabel("点击交互")
        flipSubSectionLabels.append(tapTitle)
        flipSubView.addArrangedSubview(tapTitle)

        flipTapRow.onValueChanged = { [weak self] isOn in
            self?.updateTapToTurn(isOn)
        }
        flipOneHandRow.onValueChanged = { [weak self] isOn in
            self?.updateSingleHand(isOn)
        }
        flipSubView.addArrangedSubview(flipTapRow)
        flipSubView.addArrangedSubview(flipOneHandRow)
    }

    private func setupMoreSubPage() {
        moreSubView.axis = .vertical
        moreSubView.spacing = 10
        subContentScrollView.addSubview(moreSubView)

        moreDarkFollowRow.onValueChanged = { [weak self] isOn in
            self?.updateFollowSystemDark(isOn)
        }
        moreTapRow.onValueChanged = { [weak self] isOn in
            self?.updateTapToTurn(isOn)
        }
        moreOneHandRow.onValueChanged = { [weak self] isOn in
            self?.updateSingleHand(isOn)
        }
        moreIndentRow.onValueChanged = { [weak self] isOn in
            self?.updateFirstLineIndent(isOn)
        }

        [moreDarkFollowRow, moreTapRow, moreOneHandRow, moreIndentRow].forEach {
            moreSubView.addArrangedSubview($0)
        }
    }

    private func makeSubSectionLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = UIFont.systemFont(ofSize: 12, weight: .medium)
        return label
    }

    private func makeChoiceButton(title: String, tag: Int, action: Selector) -> UIButton {
        let btn = UIButton(type: .system)
        btn.setTitle(title, for: .normal)
        btn.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .regular)
        btn.layer.cornerRadius = 10
        btn.heightAnchor.constraint(equalToConstant: 36).isActive = true
        btn.tag = tag
        btn.addTarget(self, action: action, for: .touchUpInside)
        return btn
    }

    // MARK: - Configure & Theme Styling

    public func configure(with settings: ReaderSettings) {
        self.settings = settings
        let theme = settings.theme
        let surfaceBg = theme.isDark ? UIColor(white: 1.0, alpha: 0.08) : UIColor(white: 0.0, alpha: 0.045)

        sheetView.backgroundColor = theme.panelBackgroundColor
        mainPageView.backgroundColor = theme.panelBackgroundColor
        subPageContainer.backgroundColor = theme.panelBackgroundColor
        subHeaderSeparator.backgroundColor = theme.separatorColor

        subBackButton.tintColor = theme.textColor
        subTitleLabel.textColor = theme.textColor
        subCloseButton.tintColor = theme.secondaryTextColor

        // Row 1: Brightness
        brightnessLabel.textColor = theme.secondaryTextColor
        sunLowIcon.tintColor = theme.secondaryTextColor
        sunHighIcon.tintColor = theme.secondaryTextColor
        if !brightnessSlider.isDraggingSlider {
            let liveScreenBrightness = window?.windowScene?.screen.brightness ?? UIScreen.main.brightness
            brightnessSlider.value = Float(settings.followSystemBrightness ? liveScreenBrightness : settings.brightness)
        }
        brightnessSlider.applyTheme(theme)
        styleSurfaceButton(systemBrightnessPill, selected: settings.followSystemBrightness, surfaceBg: surfaceBg, theme: theme)

        // Row 2: Font Size & Font Entry
        fontSizeLabel.textColor = theme.secondaryTextColor
        fontSizePillBox.backgroundColor = surfaceBg
        fontMinusButton.setTitleColor(theme.textColor, for: .normal)
        fontMinusButton.setTitleColor(theme.secondaryTextColor.withAlphaComponent(0.35), for: .disabled)
        fontMinusButton.isEnabled = settings.fontSize > ReaderSettings.minFontSize
        fontValueLabel.text = "\(Int(settings.fontSize))"
        fontValueLabel.textColor = theme.textColor
        fontPlusButton.setTitleColor(theme.textColor, for: .normal)
        fontPlusButton.setTitleColor(theme.secondaryTextColor.withAlphaComponent(0.35), for: .disabled)
        fontPlusButton.isEnabled = settings.fontSize < ReaderSettings.maxFontSize

        fontEntryButton.setTitle("\(settings.fontFamily.displayName) ›", for: .normal)
        styleSurfaceButton(fontEntryButton, selected: false, surfaceBg: surfaceBg, theme: theme)

        // Row 3: Themes
        themeLabel.textColor = theme.secondaryTextColor
        for (id, card) in themeCards {
            card.setSelected(id == settings.themeID, activeTheme: theme)
        }

        // Row 4: Function Entry Pills
        flipEntryButton.setTitle("翻页·\(settings.flipMode.displayName) ›", for: .normal)
        layoutEntryButton.setTitle("间距·\(settings.lineSpacing.displayName) ›", for: .normal)
        moreEntryButton.setTitle("更多设置 ›", for: .normal)
        [flipEntryButton, layoutEntryButton, moreEntryButton].forEach {
            styleSurfaceButton($0, selected: false, surfaceBg: surfaceBg, theme: theme)
        }

        // Sub-pages styling
        (fontSubSectionLabels + flipSubSectionLabels).forEach { $0.textColor = theme.secondaryTextColor }
        lineSpacingSliderRow.configure(selectedIndex: settings.lineSpacing.rawValue, surfaceBg: surfaceBg, theme: theme)
        marginSliderRow.configure(selectedIndex: settings.margin.rawValue, surfaceBg: surfaceBg, theme: theme)
        for (family, card) in fontCardButtons {
            card.applyStyle(selected: family == settings.fontFamily, surfaceBg: surfaceBg, theme: theme)
        }
        for (mode, btn) in flipCardButtons {
            styleSurfaceButton(btn, selected: mode == settings.flipMode, surfaceBg: surfaceBg, theme: theme)
        }

        flipTapRow.configure(isOn: settings.tapToTurnPage, isEnabled: true, surfaceBg: surfaceBg, theme: theme)
        flipOneHandRow.configure(isOn: settings.singleHandMode, isEnabled: settings.tapToTurnPage, surfaceBg: surfaceBg, theme: theme)

        moreDarkFollowRow.configure(isOn: settings.followSystemDarkMode, isEnabled: true, surfaceBg: surfaceBg, theme: theme)
        moreTapRow.configure(isOn: settings.tapToTurnPage, isEnabled: true, surfaceBg: surfaceBg, theme: theme)
        moreOneHandRow.configure(isOn: settings.singleHandMode, isEnabled: settings.tapToTurnPage, surfaceBg: surfaceBg, theme: theme)
        moreIndentRow.configure(isOn: settings.firstLineIndent, isEnabled: true, surfaceBg: surfaceBg, theme: theme)
    }

    private func styleSurfaceButton(_ button: UIButton, selected: Bool, surfaceBg: UIColor, theme: ReaderTheme) {
        if selected {
            button.backgroundColor = theme.highlightColor.withAlphaComponent(0.14)
            button.layer.borderWidth = 1
            button.layer.borderColor = theme.highlightColor.cgColor
            button.setTitleColor(theme.highlightColor, for: .normal)
        } else {
            button.backgroundColor = surfaceBg
            button.layer.borderWidth = 0
            button.layer.borderColor = UIColor.clear.cgColor
            button.setTitleColor(theme.textColor, for: .normal)
        }
    }

    // MARK: - Layout

    public override func layoutSubviews() {
        super.layoutSubviews()
        dimView.frame = bounds
        layoutSheetGeometry()
        if !isPanelVisible, sheetView.layer.animationKeys() == nil {
            sheetView.transform = CGAffineTransform(translationX: 0, y: activeSheetHeight())
        }
    }

    private func activeSheetHeight() -> CGFloat {
        let base = (currentPage == .main) ? mainSheetHeight : subSheetHeight
        return min(bounds.height * 0.72, base + safeAreaInsets.bottom)
    }

    /// Uses `bounds` + `center` so `sheetView.transform` animations (mirroring `QDNewReaderSettingViewController`)
    /// never fight frame layout or cause snapping.
    private func layoutSheetGeometry() {
        let h = activeSheetHeight()
        sheetView.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: h)
        sheetView.center = CGPoint(x: bounds.width / 2, y: bounds.height - h / 2)
        mainPageView.frame = sheetView.bounds
        subPageContainer.frame = sheetView.bounds

        layoutMainPageContents()
        layoutSubPageContents()
    }

    private func layoutMainPageContents() {
        let w = mainPageView.bounds.width
        let pad: CGFloat = 18
        let labelW: CGFloat = 34
        let contentX = pad + labelW + 10
        let rightLimit = w - pad

        // Row 1: Brightness (y = 22)
        let r1Y: CGFloat = 22
        let r1H: CGFloat = 30
        brightnessLabel.frame = CGRect(x: pad, y: r1Y, width: labelW, height: r1H)
        let sysBtnW: CGFloat = 54
        systemBrightnessPill.frame = CGRect(x: rightLimit - sysBtnW, y: r1Y + 1, width: sysBtnW, height: 28)
        sunLowIcon.frame = CGRect(x: contentX, y: r1Y + 7, width: 16, height: 16)
        sunHighIcon.frame = CGRect(x: systemBrightnessPill.frame.minX - 12 - 18, y: r1Y + 6, width: 18, height: 18)
        let sliderX = sunLowIcon.frame.maxX + 8
        brightnessSlider.frame = CGRect(x: sliderX, y: r1Y - 2, width: max(40, sunHighIcon.frame.minX - 8 - sliderX), height: r1H + 4)

        // Row 2: Font Size & Font Entry (y = 68)
        let r2Y: CGFloat = 68
        let r2H: CGFloat = 34
        fontSizeLabel.frame = CGRect(x: pad, y: r2Y, width: labelW, height: r2H)
        let entryW: CGFloat = min(116, (rightLimit - contentX) * 0.36)
        fontEntryButton.frame = CGRect(x: rightLimit - entryW, y: r2Y, width: entryW, height: r2H)
        let pillW = max(120, fontEntryButton.frame.minX - 10 - contentX)
        fontSizePillBox.frame = CGRect(x: contentX, y: r2Y, width: pillW, height: r2H)
        let segW = pillW / 3
        fontMinusButton.frame = CGRect(x: 0, y: 0, width: segW, height: r2H)
        fontValueLabel.frame = CGRect(x: segW, y: 0, width: segW, height: r2H)
        fontPlusButton.frame = CGRect(x: segW * 2, y: 0, width: segW, height: r2H)

        // Row 3: Theme Cards (y = 118)
        let r3Y: CGFloat = 118
        let r3H: CGFloat = 46
        themeLabel.frame = CGRect(x: pad, y: r3Y, width: labelW, height: r3H)
        themeScrollView.frame = CGRect(x: contentX, y: r3Y, width: rightLimit - contentX, height: r3H)

        // Row 4: Function Entry Pills (y = 182)
        let r4Y: CGFloat = 182
        let r4H: CGFloat = 34
        funcStack.frame = CGRect(x: pad, y: r4Y, width: w - pad * 2, height: r4H)
    }

    private func layoutSubPageContents(targetSheetHeight: CGFloat? = nil) {
        let w = bounds.width > 0 ? bounds.width : subPageContainer.bounds.width
        let h = targetSheetHeight ?? subPageContainer.bounds.height
        let headerH: CGFloat = 48
        subHeaderView.frame = CGRect(x: 0, y: 0, width: w, height: headerH)
        subBackButton.frame = CGRect(x: 8, y: 4, width: 40, height: 40)
        subCloseButton.frame = CGRect(x: w - 48, y: 4, width: 40, height: 40)
        subTitleLabel.frame = CGRect(x: 52, y: 4, width: w - 104, height: 40)
        subHeaderSeparator.frame = CGRect(x: 0, y: headerH - 0.5, width: w, height: 0.5)

        let scrollY = headerH
        let scrollH = max(40, h - scrollY - safeAreaInsets.bottom)
        subContentScrollView.frame = CGRect(x: 0, y: scrollY, width: w, height: scrollH)

        let pad: CGFloat = 18
        let contentW = max(40, w - pad * 2)
        let activeStack: UIStackView
        switch currentPage {
        case .fontAndLayout: activeStack = fontSubView
        case .flipMode: activeStack = flipSubView
        case .more: activeStack = moreSubView
        case .main: return
        }

        let targetSize = activeStack.systemLayoutSizeFitting(
            CGSize(width: contentW, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        activeStack.frame = CGRect(x: pad, y: 14, width: contentW, height: targetSize.height)
        subContentScrollView.contentSize = CGSize(width: w, height: targetSize.height + 28)
    }

    // MARK: - Show / Hide / Sub-Page Navigation

    public func show(animated: Bool = true) {
        currentPage = .main
        mainPageView.isHidden = false
        mainPageView.alpha = 1
        mainPageView.transform = .identity
        subPageContainer.isHidden = true
        subPageContainer.alpha = 1
        subPageContainer.transform = .identity
        isHidden = false

        UIView.performWithoutAnimation {
            self.isPanelVisible = false
            self.layoutSheetGeometry()
            self.sheetView.transform = CGAffineTransform(translationX: 0, y: self.activeSheetHeight())
            self.dimView.alpha = 0
            self.layoutIfNeeded()
        }

        isPanelVisible = true
        let animations = {
            self.dimView.alpha = 1
            self.sheetView.transform = .identity
        }
        if animated {
            // Mirrors QDNewReaderSettingViewController: 0.30s easeInOut transform slide-up
            UIView.animate(
                withDuration: 0.30,
                delay: 0,
                options: [.curveEaseInOut, .beginFromCurrentState],
                animations: animations
            )
        } else {
            animations()
        }
    }

    public func hide(animated: Bool = true, completion: (() -> Void)? = nil) {
        isPanelVisible = false
        let targetY = activeSheetHeight()
        let animations = {
            self.dimView.alpha = 0
            self.sheetView.transform = CGAffineTransform(translationX: 0, y: targetY)
        }
        if animated {
            // Mirrors QDNewReaderSettingViewController: 0.30s easeInOut transform slide-down
            UIView.animate(
                withDuration: 0.30,
                delay: 0,
                options: [.curveEaseInOut, .beginFromCurrentState],
                animations: animations
            ) { _ in
                if !self.isPanelVisible {
                    self.isHidden = true
                    self.currentPage = .main
                }
                completion?()
            }
        } else {
            animations()
            isHidden = true
            currentPage = .main
            completion?()
        }
    }

    private func switchToPage(_ page: Page) {
        currentPage = page
        let isMain = (page == .main)

        fontSubView.isHidden = (page != .fontAndLayout)
        flipSubView.isHidden = (page != .flipMode)
        moreSubView.isHidden = (page != .more)

        switch page {
        case .fontAndLayout: subTitleLabel.text = "字体与排版"
        case .flipMode: subTitleLabel.text = "翻页方式"
        case .more: subTitleLabel.text = "更多设置"
        case .main: break
        }

        mainPageView.isHidden = false
        subPageContainer.isHidden = false
        subContentScrollView.contentOffset = .zero

        if isMain {
            mainPageView.alpha = 0
            UIView.animate(withDuration: 0.30, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: {
                self.layoutSheetGeometry()
                self.mainPageView.alpha = 1
                self.subPageContainer.alpha = 0
            }) { _ in
                self.subPageContainer.isHidden = true
                self.subPageContainer.alpha = 1
            }
        } else {
            // Pre-layout incoming sub-page & its Auto Layout stack outside the animation block
            // so first-time entry never animates child views from `.zero` horizontally across the sheet.
            UIView.performWithoutAnimation {
                self.layoutSubPageContents(targetSheetHeight: self.activeSheetHeight())
                self.subPageContainer.layoutIfNeeded()
                self.subPageContainer.alpha = 0
            }
            UIView.animate(withDuration: 0.30, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: {
                self.layoutSheetGeometry()
                self.mainPageView.alpha = 0
                self.subPageContainer.alpha = 1
            }) { _ in
                self.mainPageView.isHidden = true
                self.mainPageView.alpha = 1
            }
        }
    }

    // MARK: - Interactive Pan-to-Dismiss (`QDReaderSettingBaseSettingView.panSelf:`)

    @objc private func handleSheetPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        let velocity = gesture.velocity(in: self)
        let sheetH = activeSheetHeight()

        switch gesture.state {
        case .changed:
            let dy = max(0, translation.y)
            sheetView.transform = CGAffineTransform(translationX: 0, y: dy)
        case .ended, .cancelled:
            if translation.y > sheetH * 0.28 || velocity.y > 500 {
                delegate?.settingsPanelDidRequestDismiss(self)
            } else {
                UIView.animate(
                    withDuration: 0.26,
                    delay: 0,
                    usingSpringWithDamping: 0.86,
                    initialSpringVelocity: 0.4,
                    options: [.beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.sheetView.transform = .identity
                }
            }
        default:
            break
        }
    }

    // MARK: - Actions

    @objc private func onDismiss() { delegate?.settingsPanelDidRequestDismiss(self) }
    @objc private func onSubBack() { switchToPage(.main) }
    @objc private func onOpenFontSubPage() { switchToPage(.fontAndLayout) }
    @objc private func onOpenFlipSubPage() { switchToPage(.flipMode) }
    @objc private func onOpenMoreSubPage() { switchToPage(.more) }

    @objc private func onBrightnessChanged() {
        settings.followSystemBrightness = false
        settings.brightness = CGFloat(brightnessSlider.value)
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: false)
    }

    @objc private func onToggleSystemBrightness() {
        settings.followSystemBrightness.toggle()
        if !settings.followSystemBrightness {
            settings.brightness = CGFloat(brightnessSlider.value)
        }
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: false)
    }

    @objc private func onDecreaseFont() {
        guard settings.fontSize > ReaderSettings.minFontSize else { return }
        settings.fontSize = max(ReaderSettings.minFontSize, settings.fontSize - 1)
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: true)
    }

    @objc private func onIncreaseFont() {
        guard settings.fontSize < ReaderSettings.maxFontSize else { return }
        settings.fontSize = min(ReaderSettings.maxFontSize, settings.fontSize + 1)
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: true)
    }

    @objc private func onSelectTheme(_ sender: UIButton) {
        let all = ReaderTheme.allThemes
        guard sender.tag >= 0, sender.tag < all.count else { return }
        settings.selectTheme(all[sender.tag].id)
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: true)
    }

    @objc private func onSelectFontFamily(_ sender: UIControl) {
        let all = ReaderFontFamily.allCases
        guard sender.tag >= 0, sender.tag < all.count else { return }
        settings.fontFamily = all[sender.tag]
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: true)
    }

    @objc private func onSelectFlipMode(_ sender: UIButton) {
        let all = FlipMode.allCases
        guard sender.tag >= 0, sender.tag < all.count else { return }
        let mode = all[sender.tag]
        settings.flipMode = mode
        configure(with: settings)
        delegate?.settingsPanel(self, didChangeFlipMode: mode)
    }

    private func updateFollowSystemDark(_ isOn: Bool) {
        settings.followSystemDarkMode = isOn
        let isSystemDark = traitCollection.userInterfaceStyle == .dark
        let changed = settings.applySystemDarkMode(isSystemDark: isSystemDark)
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: changed)
    }

    private func updateTapToTurn(_ isOn: Bool) {
        settings.tapToTurnPage = isOn
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: false)
    }

    private func updateSingleHand(_ isOn: Bool) {
        settings.singleHandMode = isOn
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: false)
    }

    private func updateFirstLineIndent(_ isOn: Bool) {
        settings.firstLineIndent = isOn
        configure(with: settings)
        delegate?.settingsPanel(self, didUpdate: settings, requiresRepagination: true)
    }
}

extension ReaderSettingsPanelView: UIGestureRecognizerDelegate {
    public override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === sheetPanGesture else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let velocity = sheetPanGesture.velocity(in: self)
        guard abs(velocity.y) > abs(velocity.x), velocity.y > 0 else {
            return false
        }
        if currentPage != .main, subContentScrollView.contentOffset.y > 1 {
            return false
        }
        return true
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === sheetPanGesture else { return true }
        var view: UIView? = touch.view
        while let current = view, current !== sheetView {
            if current is ReaderSlider || current is UISwitch {
                return false
            }
            view = current.superview
        }
        return true
    }
}

// MARK: - Qidian-Style Theme Swatch Card (`QDReaderSettingThemeItemCell`)

private final class QidianThemeCard: UIButton {
    private let checkBadge = UIImageView()
    private let nameLabel = UILabel()
    private let itemTheme: ReaderTheme

    init(theme: ReaderTheme) {
        self.itemTheme = theme
        super.init(frame: .zero)
        widthAnchor.constraint(equalToConstant: 56).isActive = true
        heightAnchor.constraint(equalToConstant: 36).isActive = true

        backgroundColor = theme.makeBackgroundPatternColor()
        layer.cornerRadius = 10
        clipsToBounds = true

        nameLabel.text = theme.displayName
        nameLabel.font = UIFont.systemFont(ofSize: 11, weight: .regular)
        nameLabel.textColor = theme.textColor.withAlphaComponent(0.78)
        nameLabel.textAlignment = .center
        nameLabel.isUserInteractionEnabled = false
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameLabel)

        checkBadge.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12))
        checkBadge.isHidden = true
        checkBadge.isUserInteractionEnabled = false
        checkBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(checkBadge)

        NSLayoutConstraint.activate([
            nameLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            checkBadge.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            checkBadge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelected(_ selected: Bool, activeTheme: ReaderTheme) {
        if selected {
            layer.borderWidth = 1.8
            layer.borderColor = activeTheme.highlightColor.cgColor
            checkBadge.tintColor = activeTheme.highlightColor
            checkBadge.isHidden = false
        } else {
            layer.borderWidth = 0.8
            layer.borderColor = activeTheme.separatorColor.cgColor
            checkBadge.isHidden = true
        }
    }
}

// MARK: - Qidian-Style Font Card (`QDReaderSettingFontItemCell`)

private final class QidianFontCard: UIControl {
    private let previewLabel = UILabel()
    private let checkIcon = UIImageView()
    private let family: ReaderFontFamily

    init(family: ReaderFontFamily) {
        self.family = family
        super.init(frame: .zero)
        heightAnchor.constraint(equalToConstant: 44).isActive = true
        layer.cornerRadius = 10

        previewLabel.text = family.displayName
        previewLabel.font = UIFont(name: family.postScriptRegular, size: 15) ?? UIFont.systemFont(ofSize: 15)
        previewLabel.isUserInteractionEnabled = false
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(previewLabel)

        checkIcon.image = UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        checkIcon.isHidden = true
        checkIcon.isUserInteractionEnabled = false
        checkIcon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(checkIcon)

        NSLayoutConstraint.activate([
            previewLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            previewLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            checkIcon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            checkIcon.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyStyle(selected: Bool, surfaceBg: UIColor, theme: ReaderTheme) {
        if selected {
            backgroundColor = theme.highlightColor.withAlphaComponent(0.14)
            layer.borderWidth = 1
            layer.borderColor = theme.highlightColor.cgColor
            previewLabel.textColor = theme.highlightColor
            checkIcon.tintColor = theme.highlightColor
            checkIcon.isHidden = false
        } else {
            backgroundColor = surfaceBg
            layer.borderWidth = 0
            layer.borderColor = UIColor.clear.cgColor
            previewLabel.textColor = theme.textColor
            checkIcon.isHidden = true
        }
    }
}

// MARK: - Qidian-Style Settings Switch Row (`QDNewReaderSettingsMoreViewController`)

private final class QidianSwitchRow: UIView {
    var onValueChanged: ((Bool) -> Void)?

    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let toggleSwitch = UISwitch()

    init(title: String, subtitle: String) {
        super.init(frame: .zero)
        layer.cornerRadius = 12
        heightAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true

        titleLabel.text = title
        titleLabel.font = UIFont.systemFont(ofSize: 14, weight: .medium)

        subtitleLabel.text = subtitle
        subtitleLabel.font = UIFont.systemFont(ofSize: 11.5)
        subtitleLabel.numberOfLines = 2

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textStack)

        toggleSwitch.transform = CGAffineTransform(scaleX: 0.85, y: 0.85)
        toggleSwitch.addTarget(self, action: #selector(onSwitchChanged), for: .valueChanged)
        toggleSwitch.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toggleSwitch)

        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            textStack.trailingAnchor.constraint(equalTo: toggleSwitch.leadingAnchor, constant: -10),
            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),

            toggleSwitch.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            toggleSwitch.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(isOn: Bool, isEnabled: Bool, surfaceBg: UIColor, theme: ReaderTheme) {
        backgroundColor = surfaceBg
        titleLabel.textColor = theme.textColor
        subtitleLabel.textColor = theme.secondaryTextColor
        toggleSwitch.isOn = isOn
        toggleSwitch.isEnabled = isEnabled
        toggleSwitch.onTintColor = theme.highlightColor
        alpha = isEnabled ? 1.0 : 0.48
    }

    @objc private func onSwitchChanged() {
        onValueChanged?(toggleSwitch.isOn)
    }
}

// MARK: - Qidian-Style Discrete Stepped Slider (`marginSlider` & `lineSpacingSlider`)

private final class QidianSteppedSliderRow: UIView {
    var onStepChanged: ((Int) -> Void)?

    private let stepNames: [String]
    private let titleLabel = UILabel()
    private let valueLabel = UILabel()
    private let minEndLabel = UILabel()
    private let maxEndLabel = UILabel()
    private let sliderControl: ReaderSlider

    init(title: String, stepNames: [String]) {
        self.stepNames = stepNames
        self.sliderControl = ReaderSlider(numberOfSteps: stepNames.count)
        super.init(frame: .zero)

        layer.cornerRadius = 12
        heightAnchor.constraint(equalToConstant: 78).isActive = true

        titleLabel.text = title
        titleLabel.font = UIFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        valueLabel.font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
        valueLabel.textAlignment = .right
        valueLabel.translatesAutoresizingMaskIntoConstraints = false

        minEndLabel.text = stepNames.first
        minEndLabel.font = UIFont.systemFont(ofSize: 11)
        minEndLabel.translatesAutoresizingMaskIntoConstraints = false

        maxEndLabel.text = stepNames.last
        maxEndLabel.font = UIFont.systemFont(ofSize: 11)
        maxEndLabel.textAlignment = .right
        maxEndLabel.translatesAutoresizingMaskIntoConstraints = false

        sliderControl.translatesAutoresizingMaskIntoConstraints = false
        sliderControl.onValueChanged = { [weak self] value in
            guard let self else { return }
            let idx = min(max(0, Int(round(value))), self.stepNames.count - 1)
            self.valueLabel.text = self.stepNames[idx]
            self.onStepChanged?(idx)
        }

        [titleLabel, valueLabel, minEndLabel, sliderControl, maxEndLabel].forEach { addSubview($0) }

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),

            valueLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),

            minEndLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13),
            minEndLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            minEndLabel.widthAnchor.constraint(equalToConstant: 38),

            maxEndLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13),
            maxEndLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            maxEndLabel.widthAnchor.constraint(equalToConstant: 38),

            sliderControl.centerYAnchor.constraint(equalTo: minEndLabel.centerYAnchor),
            sliderControl.leadingAnchor.constraint(equalTo: minEndLabel.trailingAnchor, constant: 6),
            sliderControl.trailingAnchor.constraint(equalTo: maxEndLabel.leadingAnchor, constant: -6),
            sliderControl.heightAnchor.constraint(equalToConstant: 34)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(selectedIndex: Int, surfaceBg: UIColor, theme: ReaderTheme) {
        backgroundColor = surfaceBg
        titleLabel.textColor = theme.textColor
        valueLabel.textColor = theme.highlightColor
        minEndLabel.textColor = theme.secondaryTextColor
        maxEndLabel.textColor = theme.secondaryTextColor
        if selectedIndex >= 0, selectedIndex < stepNames.count {
            valueLabel.text = stepNames[selectedIndex]
        }
        if !sliderControl.isDraggingSlider {
            sliderControl.value = Float(selectedIndex)
        }
        sliderControl.applyTheme(theme)
    }
}
#endif
