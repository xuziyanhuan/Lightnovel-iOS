import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Flip animation modes mirroring Qidian's `QDReaderFlip` module.
public enum FlipMode: String, Codable, CaseIterable {
    case curl       // 仿真翻页 (CurlAnimator + QDCurlBackSideViewController)
    case cover      // 覆盖翻页 (LeftRightDragAnimator)
    case slide      // 平移翻页 (LinearTranslationAnimator)
    case scroll     // 上下滚动 (UpDownDragAnimator)
    case none       // 无动画   (InstantSwitchAnimator)

    public var displayName: String {
        switch self {
        case .curl: return "仿真"
        case .cover: return "覆盖"
        case .slide: return "平移"
        case .scroll: return "上下"
        case .none: return "无"
        }
    }
}

/// Exact 7-gear line spacing presets copied directly from Qidian's `QDReaderLinegapRepertory`:
/// Names:  ["超极密", "极密", "稍密", "合适", "稍疏", "极疏", "超级疏"]
/// Values: [1.10,    1.25,  1.40,  1.55,  1.70,  1.85,  2.00]
public enum LineSpacingPreset: Int, Codable, CaseIterable {
    case ultraCompact = 0   // 超极密 1.10
    case veryCompact  = 1   // 极密   1.25
    case compact      = 2   // 稍密   1.40
    case standard     = 3   // 合适   1.55 (Default)
    case relaxed      = 4   // 稍疏   1.70
    case veryRelaxed  = 5   // 极疏   1.85
    case ultraRelaxed = 6   // 超级疏 2.00

    public var displayName: String {
        switch self {
        case .ultraCompact: return "超极密"
        case .veryCompact:  return "极密"
        case .compact:      return "稍密"
        case .standard:     return "合适"
        case .relaxed:      return "稍疏"
        case .veryRelaxed:  return "极疏"
        case .ultraRelaxed: return "超级疏"
        }
    }

    /// Exact Qidian `lineHeightMultiple` value.
    public var lineHeightMultiple: CGFloat {
        switch self {
        case .ultraCompact: return 1.10
        case .veryCompact:  return 1.25
        case .compact:      return 1.40
        case .standard:     return 1.55
        case .relaxed:      return 1.70
        case .veryRelaxed:  return 1.85
        case .ultraRelaxed: return 2.00
        }
    }

    /// Proportional paragraph spacing scaled cleanly with each line-spacing gear.
    public var paragraphSpacingFactor: CGFloat {
        switch self {
        case .ultraCompact: return 0.35
        case .veryCompact:  return 0.48
        case .compact:      return 0.60
        case .standard:     return 0.72
        case .relaxed:      return 0.86
        case .veryRelaxed:  return 1.00
        case .ultraRelaxed: return 1.15
        }
    }
}

/// Exact 5-gear horizontal margin presets copied directly from Qidian's `QDReaderMarginRepertory`:
/// Names:  ["极密", "稍密", "合适", "稍疏", "极疏"]
/// iPhone: [16,    20,    24,    28,    36]
/// iPad:   [24,    30,    36,    42,    54]
public enum PageMarginPreset: Int, Codable, CaseIterable {
    case tightest = 0   // 极密 16pt (iPad 24pt)
    case tight    = 1   // 稍密 20pt (iPad 30pt)
    case standard = 2   // 合适 24pt (iPad 36pt) (Default)
    case wide     = 3   // 稍疏 28pt (iPad 42pt)
    case widest   = 4   // 极疏 36pt (iPad 54pt)

    public var displayName: String {
        switch self {
        case .tightest: return "极密"
        case .tight:    return "稍密"
        case .standard: return "合适"
        case .wide:     return "稍疏"
        case .widest:   return "极疏"
        }
    }

    public var phoneHorizontalInset: CGFloat {
        switch self {
        case .tightest: return 16
        case .tight:    return 20
        case .standard: return 24
        case .wide:     return 28
        case .widest:   return 36
        }
    }

    public var padHorizontalInset: CGFloat {
        switch self {
        case .tightest: return 24
        case .tight:    return 30
        case .standard: return 36
        case .wide:     return 42
        case .widest:   return 54
        }
    }

    public var horizontalInset: CGFloat {
        #if canImport(UIKit)
        if UIDevice.current.userInterfaceIdiom == .pad {
            return padHorizontalInset
        }
        #endif
        return phoneHorizontalInset
    }
}

/// Built-in iOS Chinese font choices.
public enum ReaderFontFamily: String, Codable, CaseIterable {
    case pingFang   // 系统黑体 (PingFang SC)
    case songti     // 宋体 (Songti SC)
    case kaiti      // 楷体 (Kaiti SC)
    case heiti      // 雅黑 (Hiragino Sans)

    public var displayName: String {
        switch self {
        case .pingFang: return "系统黑体"
        case .songti: return "宋体"
        case .kaiti: return "楷体"
        case .heiti: return "雅黑"
        }
    }

    public var postScriptRegular: String {
        switch self {
        case .pingFang: return "PingFangSC-Regular"
        case .songti: return "STSongti-SC-Regular"
        case .kaiti: return "STKaitiSC-Regular"
        case .heiti: return "HiraginoSans-W3"
        }
    }

    public var postScriptBold: String {
        switch self {
        case .pingFang: return "PingFangSC-Semibold"
        case .songti: return "STSongti-SC-Bold"
        case .kaiti: return "STKaitiSC-Bold"
        case .heiti: return "HiraginoSans-W6"
        }
    }
}

/// Complete reader configuration modeled after `QDReaderSettingDTO`.
public struct ReaderSettings: Codable, Equatable {
    public static let minFontSize: CGFloat = 12
    public static let maxFontSize: CGFloat = 32

    public var fontSize: CGFloat
    public var fontFamily: ReaderFontFamily
    public var lineSpacing: LineSpacingPreset
    public var margin: PageMarginPreset
    public var themeID: ReaderThemeID
    /// Remembers the last light theme so switching out of dark mode restores it cleanly.
    public var lastLightThemeID: ReaderThemeID
    /// Remembers the last dark theme (夜间 / 雅黑 / 墨绿) so switching back to dark mode restores it cleanly.
    public var lastDarkThemeID: ReaderThemeID
    /// When true, automatically switches between `lastLightThemeID` and `lastDarkThemeID` following iOS appearance.
    public var followSystemDarkMode: Bool
    public var flipMode: FlipMode
    /// 0.0 ... 1.0 when `followSystemBrightness` is false.
    public var brightness: CGFloat
    public var followSystemBrightness: Bool
    /// When enabled, tapping left/right zones turns pages; when disabled, tapping only toggles the menu.
    public var tapToTurnPage: Bool
    /// When enabled (and `tapToTurnPage` is on), tapping the left zone also turns to the next page (Qidian one-hand mode).
    public var singleHandMode: Bool
    /// Whether paragraphs start with a 2-em Chinese first-line indent.
    public var firstLineIndent: Bool

    /// Default matches Qidian 5.9.486 defaults:
    /// - 雅白 theme (`#ECEEF0` / `#262626`), with 夜间 (`#393939`) as default dark theme
    /// - Line spacing `合适` (`1.55×`)
    /// - Margin `合适` (`24pt` on iPhone, `36pt` on iPad)
    public static let `default` = ReaderSettings(
        fontSize: 19,
        fontFamily: .pingFang,
        lineSpacing: .standard,
        margin: .standard,
        themeID: .white,
        lastLightThemeID: .white,
        lastDarkThemeID: .night,
        followSystemDarkMode: false,
        flipMode: .curl,
        brightness: 0.65,
        followSystemBrightness: true,
        tapToTurnPage: true,
        singleHandMode: false,
        firstLineIndent: true
    )

    public init(
        fontSize: CGFloat,
        fontFamily: ReaderFontFamily,
        lineSpacing: LineSpacingPreset,
        margin: PageMarginPreset,
        themeID: ReaderThemeID,
        lastLightThemeID: ReaderThemeID,
        lastDarkThemeID: ReaderThemeID = .night,
        followSystemDarkMode: Bool,
        flipMode: FlipMode,
        brightness: CGFloat,
        followSystemBrightness: Bool,
        tapToTurnPage: Bool,
        singleHandMode: Bool,
        firstLineIndent: Bool
    ) {
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.lineSpacing = lineSpacing
        self.margin = margin
        self.themeID = themeID
        self.lastLightThemeID = lastLightThemeID
        self.lastDarkThemeID = lastDarkThemeID
        self.followSystemDarkMode = followSystemDarkMode
        self.flipMode = flipMode
        self.brightness = brightness
        self.followSystemBrightness = followSystemBrightness
        self.tapToTurnPage = tapToTurnPage
        self.singleHandMode = singleHandMode
        self.firstLineIndent = firstLineIndent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontSize = try c.decodeIfPresent(CGFloat.self, forKey: .fontSize) ?? Self.default.fontSize
        fontFamily = try c.decodeIfPresent(ReaderFontFamily.self, forKey: .fontFamily) ?? Self.default.fontFamily
        lineSpacing = try c.decodeIfPresent(LineSpacingPreset.self, forKey: .lineSpacing) ?? Self.default.lineSpacing
        margin = try c.decodeIfPresent(PageMarginPreset.self, forKey: .margin) ?? Self.default.margin
        themeID = try c.decodeIfPresent(ReaderThemeID.self, forKey: .themeID) ?? Self.default.themeID
        lastLightThemeID = try c.decodeIfPresent(ReaderThemeID.self, forKey: .lastLightThemeID) ?? Self.default.lastLightThemeID
        lastDarkThemeID = try c.decodeIfPresent(ReaderThemeID.self, forKey: .lastDarkThemeID) ?? Self.default.lastDarkThemeID
        followSystemDarkMode = try c.decodeIfPresent(Bool.self, forKey: .followSystemDarkMode) ?? Self.default.followSystemDarkMode
        flipMode = try c.decodeIfPresent(FlipMode.self, forKey: .flipMode) ?? Self.default.flipMode
        brightness = try c.decodeIfPresent(CGFloat.self, forKey: .brightness) ?? Self.default.brightness
        followSystemBrightness = try c.decodeIfPresent(Bool.self, forKey: .followSystemBrightness) ?? Self.default.followSystemBrightness
        tapToTurnPage = try c.decodeIfPresent(Bool.self, forKey: .tapToTurnPage) ?? Self.default.tapToTurnPage
        singleHandMode = try c.decodeIfPresent(Bool.self, forKey: .singleHandMode) ?? Self.default.singleHandMode
        firstLineIndent = try c.decodeIfPresent(Bool.self, forKey: .firstLineIndent) ?? Self.default.firstLineIndent
    }

    public var theme: ReaderTheme {
        ReaderTheme.theme(for: themeID)
    }

    public mutating func toggleNightMode() {
        followSystemDarkMode = false
        if theme.isDark {
            lastDarkThemeID = themeID
            themeID = lastLightThemeID
        } else {
            lastLightThemeID = themeID
            themeID = lastDarkThemeID
        }
    }

    public mutating func selectTheme(_ id: ReaderThemeID) {
        followSystemDarkMode = false
        themeID = id
        if ReaderTheme.theme(for: id).isDark {
            lastDarkThemeID = id
        } else {
            lastLightThemeID = id
        }
    }

    /// Synchronizes `themeID` with system light/dark mode if `followSystemDarkMode` is enabled.
    /// Returns true if the active `themeID` changed.
    @discardableResult
    public mutating func applySystemDarkMode(isSystemDark: Bool) -> Bool {
        guard followSystemDarkMode else { return false }
        let target: ReaderThemeID = isSystemDark ? lastDarkThemeID : lastLightThemeID
        guard themeID != target else { return false }
        if theme.isDark {
            lastDarkThemeID = themeID
        } else {
            lastLightThemeID = themeID
        }
        themeID = target
        return true
    }

    /// Key used to invalidate paginated chapter cache only when layout-affecting parameters change.
    public var layoutSignature: String {
        "\(fontSize)|\(fontFamily.rawValue)|\(lineSpacing.rawValue)|\(margin.rawValue)|\(firstLineIndent)"
    }
}
