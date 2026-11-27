import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Reader color & paper-texture themes referencing Qidian Reader's `readerTheme` palettes.
public enum ReaderThemeID: String, Codable, CaseIterable {
    case white      // -1 默认白
    case pureWhite  // -10 纯白
    case linen      // -2 羊皮纸/暖黄
    case jade       // -3 护眼绿
    case plum       // -4 樱花粉
    case kraft      // -5 牛皮纸（含纸纹）
    case wood       // -6 古木卷（含木纹）
    case dark       // -8 暗夜黑
    case darkGreen  // -9 墨绿夜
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
            displayName: "素雅白",
            backgroundHex: "#F6F6F6",
            panelBackgroundHex: "#FFFFFF",
            textHex: "#262626",
            secondaryTextHex: "#666666",
            highlightHex: "#ED424B",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .linen,
            displayName: "羊皮纸",
            backgroundHex: "#FAF0E6",
            panelBackgroundHex: "#FCF7F2",
            textHex: "#302303",
            secondaryTextHex: "#8C7654",
            highlightHex: "#B8860B",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .jade,
            displayName: "护眼绿",
            backgroundHex: "#D2E4D2",
            panelBackgroundHex: "#E4EFE4",
            textHex: "#132013",
            secondaryTextHex: "#4E6E4E",
            highlightHex: "#2E8B57",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .kraft,
            displayName: "牛皮纸",
            backgroundHex: "#C9B282",
            panelBackgroundHex: "#CCB992",
            textHex: "#302303",
            secondaryTextHex: "#6F5830",
            highlightHex: "#986600",
            isDark: false,
            texture: .kraftPaper
        ),
        ReaderTheme(
            id: .wood,
            displayName: "古木卷",
            backgroundHex: "#D2A679",
            panelBackgroundHex: "#D5B890",
            textHex: "#302303",
            secondaryTextHex: "#6D4B28",
            highlightHex: "#844E00",
            isDark: false,
            texture: .warmWood
        ),
        ReaderTheme(
            id: .plum,
            displayName: "樱花粉",
            backgroundHex: "#FFE4E1",
            panelBackgroundHex: "#FFF1F0",
            textHex: "#330500",
            secondaryTextHex: "#8A5652",
            highlightHex: "#CD5C5C",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .pureWhite,
            displayName: "纯净白",
            backgroundHex: "#FFFFFF",
            panelBackgroundHex: "#F6F6F6",
            textHex: "#000000",
            secondaryTextHex: "#555555",
            highlightHex: "#E5353E",
            isDark: false,
            texture: .none
        ),
        ReaderTheme(
            id: .dark,
            displayName: "暗夜黑",
            backgroundHex: "#000000",
            panelBackgroundHex: "#1A1A1A",
            textHex: "#B2B2B2",
            secondaryTextHex: "#707070",
            highlightHex: "#FF4D55",
            isDark: true,
            texture: .none
        ),
        ReaderTheme(
            id: .darkGreen,
            displayName: "墨绿夜",
            backgroundHex: "#000000",
            panelBackgroundHex: "#061613",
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
        let size = CGSize(width: 128, height: 128)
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
                // Fine organic paper speckles
                for _ in 0..<700 {
                    let x = nextRand() * size.width
                    let y = nextRand() * size.height
                    let r = 0.5 + nextRand() * 1.4
                    let isDarkDot = nextRand() > 0.45
                    let color = isDarkDot
                        ? UIColor.black.withAlphaComponent(0.03 + nextRand() * 0.03)
                        : UIColor.white.withAlphaComponent(0.04 + nextRand() * 0.03)
                    cg.setFillColor(color.cgColor)
                    cg.fillEllipse(in: CGRect(x: x, y: y, width: r, height: r))
                }
                // Delicate paper fibers
                cg.setLineWidth(0.5)
                for _ in 0..<45 {
                    let x = nextRand() * size.width
                    let y = nextRand() * size.height
                    let len = 4 + nextRand() * 10
                    let angle = nextRand() * .pi * 2
                    cg.setStrokeColor(UIColor.black.withAlphaComponent(0.035).cgColor)
                    cg.move(to: CGPoint(x: x, y: y))
                    cg.addLine(to: CGPoint(x: x + cos(angle) * len, y: y + sin(angle) * len))
                    cg.strokePath()
                }
            } else if theme.texture == .warmWood {
                // Subtle horizontal warm wood grain bands
                for y in stride(from: CGFloat(0), to: size.height, by: 2) {
                    let alpha = 0.015 + nextRand() * 0.03
                    let color = nextRand() > 0.5
                        ? UIColor.black.withAlphaComponent(alpha)
                        : UIColor.white.withAlphaComponent(alpha * 0.8)
                    cg.setStrokeColor(color.cgColor)
                    cg.setLineWidth(1.0 + nextRand() * 1.2)
                    cg.move(to: CGPoint(x: 0, y: y))
                    cg.addCurve(
                        to: CGPoint(x: size.width, y: y),
                        control1: CGPoint(x: size.width * 0.33, y: y + (nextRand() - 0.5) * 3.0),
                        control2: CGPoint(x: size.width * 0.66, y: y + (nextRand() - 0.5) * 3.0)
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
