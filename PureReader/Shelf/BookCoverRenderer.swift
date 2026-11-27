#if canImport(UIKit)
import UIKit

/// Loads embedded EPUB cover art (with disk & memory caching) or renders a refined
/// literary paperback cover with spine crease and tasteful typography for TXT / coverless books.
public final class BookCoverRenderer {
    public static let shared = BookCoverRenderer()

    private let memoryCache = NSCache<NSString, UIImage>()
    private let coverCacheDir: URL

    private struct CoverPalette {
        let topHex: String
        let bottomHex: String
        let textHex: String
        let accentHex: String
    }

    private let palettes: [CoverPalette] = [
        CoverPalette(topHex: "#F3EFE6", bottomHex: "#E7DFCF", textHex: "#2F2A22", accentHex: "#B57B45"), // Warm Linen
        CoverPalette(topHex: "#E3ECE6", bottomHex: "#CFDCD3", textHex: "#1E3026", accentHex: "#4F7D63"), // Misty Sage
        CoverPalette(topHex: "#E6EBF2", bottomHex: "#D3DCE8", textHex: "#1E2B3C", accentHex: "#557196"), // Slate Blue
        CoverPalette(topHex: "#F4E8E5", bottomHex: "#E7D5D0", textHex: "#3C221E", accentHex: "#B85C4F"), // Soft Terracotta
        CoverPalette(topHex: "#2C3545", bottomHex: "#1D2430", textHex: "#EFECE6", accentHex: "#C7A26B"), // Midnight Indigo
        CoverPalette(topHex: "#3B2F2F", bottomHex: "#261E1E", textHex: "#F2EAE1", accentHex: "#D18D67"), // Espresso Cloth
        CoverPalette(topHex: "#2A3B36", bottomHex: "#1B2925", textHex: "#E8F0EC", accentHex: "#7FB09C"), // Deep Forest
        CoverPalette(topHex: "#EFE9F2", bottomHex: "#DFD5E6", textHex: "#2D2235", accentHex: "#7B6191")  // Lavender Paper
    ]

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.coverCacheDir = caches.appendingPathComponent("PureReaderCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: coverCacheDir, withIntermediateDirectories: true)
    }

    public func invalidateCover(for syncKey: String) {
        memoryCache.removeAllObjects()
        let diskURL = coverCacheDir.appendingPathComponent("\(syncKey).jpg")
        try? FileManager.default.removeItem(at: diskURL)
    }

    public func coverImage(for book: Book, store: ReadingStore = .shared) -> UIImage {
        let cacheKey = "\(book.syncKey)_\(book.title)_\(book.isCloudOnly ? "c" : "l")" as NSString
        if let cached = memoryCache.object(forKey: cacheKey) {
            return cached
        }

        // 0. Check permanent Wenku8 cover stored under Documents/PureReaderBooks/wenku8/{aid}/cover.jpg
        if book.format == .wenku8, let aid = book.wenkuAid, aid > 0 {
            let permanentCover = store.wenku8CoverURL(forAid: aid)
            if let coverData = try? Data(contentsOf: permanentCover), let img = UIImage(data: coverData) {
                memoryCache.setObject(img, forKey: cacheKey)
                return img
            }
        }

        // 1. Check cached extracted EPUB cover on disk
        let diskURL = coverCacheDir.appendingPathComponent("\(book.syncKey).jpg")
        if let diskData = try? Data(contentsOf: diskURL), let img = UIImage(data: diskData) {
            memoryCache.setObject(img, forKey: cacheKey)
            return img
        }

        // 2. Attempt lazy EPUB cover extraction for local EPUBs
        if book.format == .epub, let fileURL = store.fileURL(for: book),
           let epub = try? EPUBBookParser(fileURL: fileURL),
           let coverData = epub.coverImageData,
           let img = UIImage(data: coverData) {
            try? coverData.write(to: diskURL, options: .atomic)
            memoryCache.setObject(img, forKey: cacheKey)
            return img
        }

        // 3. Render refined procedural paperback cover
        let generated = renderProceduralCover(for: book)
        memoryCache.setObject(generated, forKey: cacheKey)
        return generated
    }

    private func renderProceduralCover(for book: Book) -> UIImage {
        let size = CGSize(width: 180, height: 240)
        let hashVal = book.syncKey.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
        let palette = palettes[abs(hashVal) % palettes.count]

        let topColor = UIColor(hex: palette.topHex)
        let bottomColor = UIColor(hex: palette.bottomHex)
        let textColor = UIColor(hex: palette.textHex)
        let accentColor = UIColor(hex: palette.accentHex)

        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cg = ctx.cgContext

            // Soft vertical gradient paper backdrop
            let colors = [topColor.cgColor, bottomColor.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }

            // Realistic book spine shadow & crease on the left edge
            cg.setFillColor(UIColor.black.withAlphaComponent(0.08).cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: 9, height: size.height))
            cg.setFillColor(UIColor.white.withAlphaComponent(0.18).cgColor)
            cg.fill(CGRect(x: 9, y: 0, width: 1.5, height: size.height))
            cg.setFillColor(UIColor.black.withAlphaComponent(0.06).cgColor)
            cg.fill(CGRect(x: 10.5, y: 0, width: 1, height: size.height))

            // Delicate editorial border frame
            let frameRect = CGRect(x: 20, y: 18, width: size.width - 34, height: size.height - 36)
            let borderPath = UIBezierPath(roundedRect: frameRect, cornerRadius: 3)
            accentColor.withAlphaComponent(0.32).setStroke()
            borderPath.lineWidth = 0.8
            borderPath.stroke()

            // Top accent divider line
            accentColor.withAlphaComponent(0.75).setFill()
            cg.fill(CGRect(x: 32, y: 36, width: 22, height: 2.5))

            // Title text (Songti / Serif editorial look)
            let titleFont = UIFont(name: "STSongti-SC-Bold", size: 19) ?? UIFont.systemFont(ofSize: 18, weight: .semibold)
            let titlePara = NSMutableParagraphStyle()
            titlePara.lineSpacing = 4
            titlePara.lineBreakMode = .byTruncatingTail
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: titleFont,
                .foregroundColor: textColor,
                .paragraphStyle: titlePara
            ]
            let titleRect = CGRect(x: 32, y: 50, width: size.width - 56, height: 106)
            (book.title as NSString).draw(with: titleRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: titleAttrs, context: nil)

            // Author / subtle format footer at bottom of cover
            let metaFont = UIFont.systemFont(ofSize: 10.5, weight: .regular)
            let metaAttrs: [NSAttributedString.Key: Any] = [
                .font: metaFont,
                .foregroundColor: textColor.withAlphaComponent(0.55)
            ]
            let authorStr = (book.author.isEmpty || book.author == "本地 TXT" || book.author == "本地书籍")
                ? book.format.rawValue.uppercased()
                : book.author
            let metaRect = CGRect(x: 32, y: size.height - 42, width: size.width - 80, height: 16)
            (authorStr as NSString).draw(with: metaRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: metaAttrs, context: nil)

            // Tiny crisp format badge at bottom right
            let badgeText = (book.format == .wenku8) ? "WK8" : book.format.rawValue.uppercased()
            let badgeFont = UIFont.systemFont(ofSize: 8.5, weight: .semibold)
            let badgeRect = CGRect(x: size.width - 54, y: size.height - 42, width: 32, height: 15)
            let badgePath = UIBezierPath(roundedRect: badgeRect, cornerRadius: 3)
            accentColor.withAlphaComponent(0.18).setFill()
            badgePath.fill()
            let badgePara = NSMutableParagraphStyle()
            badgePara.alignment = .center
            let badgeAttrs: [NSAttributedString.Key: Any] = [
                .font: badgeFont,
                .foregroundColor: accentColor,
                .paragraphStyle: badgePara
            ]
            (badgeText as NSString).draw(in: badgeRect.offsetBy(dx: 0, dy: 2), withAttributes: badgeAttrs)
        }
    }
}
#endif
