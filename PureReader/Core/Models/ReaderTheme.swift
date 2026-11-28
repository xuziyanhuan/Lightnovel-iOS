import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Reader color & paper-texture themes aligned with Qidian Reader's 10 system backgrounds:
/// 雅白 / 夜间 / 雅黑 / 青瓷 / 木纹 / 牛皮纸 / 梅子 / 亚麻 / 纯白 / 墨绿
public enum ReaderThemeID: String, Codable, CaseIterable {
    case white      // -1 雅白
    case night      // -7 夜间（深炭灰）
    case dark       // -8 雅黑（纯黑）
    case jade       // -3 青瓷
    case wood       // -6 木纹
    case kraft      // -5 牛皮纸
    case plum       // -4 梅子
    case linen      // -2 亚麻
    case pureWhite  // -10 纯白
    case darkGreen  // -9 墨绿
}

public enum ReaderPaperTexture: String, Codable {
    case none
    case kraftPaper
    case warmWood
}

public struct ReaderTheme: Equatable {
    public let id: ReaderThemeID
    public let displayName: String
    public let backgroundHex: String
    public let panelBackgroundHex: String
    public let textHex: String
    public let secondaryTextHex: String
    public let highlightHex: String
    public let isDark: Bool
    public let texture: ReaderPaperTexture

    public static let allThemes: [ReaderTheme] = [
        ReaderTheme(
            id: .white,
            displayName: "雅白",
            backgroundHex: "#F6F6F6",
            panelBackgroundHex: "#FFFFFF",
            textHex: "#262626",
            secondaryTextHex: "#666666",
            highlightHex: "#ED424B",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .night,
            displayName: "夜间",
            backgroundHex: "#1A1A1A",
            panelBackgroundHex: "#262626",
            textHex: "#B2B2B2",
            secondaryTextHex: "#7F7F7F",
            highlightHex: "#FF4D55",
            isDark: true,
            texture: .none
        ),
        ReaderTheme(
            id: .dark,
            displayName: "雅黑",
            backgroundHex: "#000000",
            panelBackgroundHex: "#1A1A1A",
            textHex: "#B2B2B2",
            secondaryTextHex: "#7F7F7F",
            highlightHex: "#FF4D55",
            isDark: true,
            texture: .none
        ),
        ReaderTheme(
            id: .jade,
            displayName: "青瓷",
            backgroundHex: "#D2E4D2",
            panelBackgroundHex: "#E4EFE4",
            textHex: "#132013",
            secondaryTextHex: "#4E6E4E",
            highlightHex: "#2E8B57",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .wood,
            displayName: "木纹",
            backgroundHex: "#E7CAA2",
            panelBackgroundHex: "#D5B890",
            textHex: "#302303",
            secondaryTextHex: "#6D4B28",
            highlightHex: "#844E00",
            isDark: false,
            texture: .warmWood
        ),
        ReaderTheme(
            id: .kraft,
            displayName: "牛皮纸",
            backgroundHex: "#D8C6A3",
            panelBackgroundHex: "#CCB992",
            textHex: "#302303",
            secondaryTextHex: "#6F5830",
            highlightHex: "#986600",
            isDark: false,
            texture: .kraftPaper
        ),
        ReaderTheme(
            id: .plum,
            displayName: "梅子",
            backgroundHex: "#FFE4E1",
            panelBackgroundHex: "#FFF1F0",
            textHex: "#330500",
            secondaryTextHex: "#8A5652",
            highlightHex: "#CD5C5C",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .linen,
            displayName: "亚麻",
            backgroundHex: "#FAF0E6",
            panelBackgroundHex: "#FCF7F2",
            textHex: "#302303",
            secondaryTextHex: "#8C7654",
            highlightHex: "#B8860B",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .pureWhite,
            displayName: "纯白",
            backgroundHex: "#FFFFFF",
            panelBackgroundHex: "#F6F6F6",
            textHex: "#000000",
            secondaryTextHex: "#333333",
            highlightHex: "#E5353E",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .darkGreen,
            displayName: "墨绿",
            backgroundHex: "#000000",
            panelBackgroundHex: "#01110F",
            textHex: "#229975",
            secondaryTextHex: "#176B52",
            highlightHex: "#19AB7F",
            isDark: true,
            texture: .none
        )
    ]

    public static func theme(for id: ReaderThemeID) -> ReaderTheme {
        allThemes.first(where: { $0.id == id }) ?? allThemes[0]
    }
}

#if canImport(UIKit)
public extension UIColor {
    convenience init(hex: String, alpha: CGFloat = 1.0) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: alpha)
    }
}

public extension ReaderTheme {
    var backgroundColor: UIColor { ReaderThemeColorCache.shared.colors(for: self).background }
    var panelBackgroundColor: UIColor { ReaderThemeColorCache.shared.colors(for: self).panel }
    var textColor: UIColor { ReaderThemeColorCache.shared.colors(for: self).text }
    var secondaryTextColor: UIColor { ReaderThemeColorCache.shared.colors(for: self).secondaryText }
    var highlightColor: UIColor { ReaderThemeColorCache.shared.colors(for: self).highlight }
    var separatorColor: UIColor { ReaderThemeColorCache.shared.colors(for: self).separator }

    /// Generates a subtle tiled paper or wood grain texture procedurally (no external assets needed).
    func makeBackgroundPatternColor() -> UIColor {
        guard texture != .none else { return backgroundColor }
        return ReaderTextureCache.shared.patternColor(for: self)
    }
}

private final class ReaderThemeColorCache {
    static let shared = ReaderThemeColorCache()

    struct Palette {
        let background: UIColor
        let panel: UIColor
        let text: UIColor
        let secondaryText: UIColor
        let highlight: UIColor
        let separator: UIColor
    }

    private var palettes: [ReaderThemeID: Palette] = [:]
    private let lock = NSLock()

    func colors(for theme: ReaderTheme) -> Palette {
        lock.lock()
        defer { lock.unlock() }
        if let existing = palettes[theme.id] { return existing }
        let p = Palette(
            background: UIColor(hex: theme.backgroundHex),
            panel: UIColor(hex: theme.panelBackgroundHex),
            text: UIColor(hex: theme.textHex),
            secondaryText: UIColor(hex: theme.secondaryTextHex),
            highlight: UIColor(hex: theme.highlightHex),
            separator: theme.isDark ? UIColor.white.withAlphaComponent(0.10) : UIColor.black.withAlphaComponent(0.08)
        )
        palettes[theme.id] = p
        return p
    }
}

private final class ReaderTextureCache {
    static let shared = ReaderTextureCache()
    private var cache: [ReaderThemeID: UIImage] = [:]
    private var patternColors: [ReaderThemeID: UIColor] = [:]

    func patternColor(for theme: ReaderTheme) -> UIColor {
        if let existing = patternColors[theme.id] { return existing }
        let color = UIColor(patternImage: textureImage(for: theme))
        patternColors[theme.id] = color
        return color
    }

    func textureImage(for theme: ReaderTheme) -> UIImage {
        if let existing = cache[theme.id] { return existing }
        let size = CGSize(width: 160, height: 160)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            theme.backgroundColor.setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            var seed: UInt64 = theme.id == .kraft ? 0x5EED1234 : 0x9988AABB
            func nextRand() -> CGFloat {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return CGFloat((seed >> 33) & 0xFFFF) / 65535.0
            }

            if theme.texture == .kraftPaper {
                // Soft warm parchment mottling clouds
                for _ in 0..<28 {
                    let cx = nextRand() * size.width
                    let cy = nextRand() * size.height
                    let rad = 16 + nextRand() * 28
                    let isDarkPatch = nextRand() > 0.45
                    let patchColor = isDarkPatch
                        ? UIColor(red: 0.42, green: 0.30, blue: 0.12, alpha: 0.022)
                        : UIColor(red: 1.0, green: 0.98, blue: 0.92, alpha: 0.032)
                    cg.setFillColor(patchColor.cgColor)
                    cg.fillEllipse(in: CGRect(x: cx - rad, y: cy - rad, width: rad * 2, height: rad * 2))
                }
                // Fine organic paper speckles
                for _ in 0..<850 {
                    let x = nextRand() * size.width
                    let y = nextRand() * size.height
                    let r = 0.5 + nextRand() * 1.2
                    let isDarkDot = nextRand() > 0.45
                    let color = isDarkDot
                        ? UIColor(red: 0.35, green: 0.25, blue: 0.10, alpha: 0.025 + nextRand() * 0.028)
                        : UIColor.white.withAlphaComponent(0.03 + nextRand() * 0.028)
                    cg.setFillColor(color.cgColor)
                    cg.fillEllipse(in: CGRect(x: x, y: y, width: r, height: r))
                }
                // Delicate paper fibers
                cg.setLineWidth(0.5)
                for _ in 0..<50 {
                    let x = nextRand() * size.width
                    let y = nextRand() * size.height
                    let len = 4 + nextRand() * 9
                    let angle = nextRand() * .pi * 2
                    cg.setStrokeColor(UIColor(red: 0.35, green: 0.24, blue: 0.10, alpha: 0.032).cgColor)
                    cg.move(to: CGPoint(x: x, y: y))
                    cg.addLine(to: CGPoint(x: x + cos(angle) * len, y: y + sin(angle) * len))
                    cg.strokePath()
                }
            } else if theme.texture == .warmWood {
                // Subtle vertical natural wood grain streaks matching Qidian's light wood theme
                for x in stride(from: CGFloat(0), to: size.width, by: 2.0) {
                    let alpha = 0.012 + nextRand() * 0.026
                    let isWarmDark = nextRand() > 0.42
                    let color = isWarmDark
                        ? UIColor(red: 0.48, green: 0.30, blue: 0.10, alpha: alpha)
                        : UIColor(red: 1.0, green: 0.96, blue: 0.88, alpha: alpha * 0.95)
                    cg.setStrokeColor(color.cgColor)
                    cg.setLineWidth(1.0 + nextRand() * 1.6)
                    let sway1 = (nextRand() - 0.5) * 2.4
                    let sway2 = (nextRand() - 0.5) * 2.4
                    cg.move(to: CGPoint(x: x, y: 0))
                    cg.addCurve(
                        to: CGPoint(x: x, y: size.height),
                        control1: CGPoint(x: x + sway1, y: size.height * 0.33),
                        control2: CGPoint(x: x + sway2, y: size.height * 0.66)
                    )
                    cg.strokePath()
                }
            }
        }
        cache[theme.id] = image
        return image
    }
}
#endif
