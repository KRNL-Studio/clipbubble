#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import CoreImage
import ImageIO
import UniformTypeIdentifiers

// Polish: make a screenshot presentable. A document is the source image, a crop, a style and the marks drawn on it.
// One renderer draws it for the live preview and for export, so what you see is what you copy.

// MARK: - Color

/// A color that survives JSON.
struct RGBA: Codable, Equatable, Hashable {
    var r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat = 1

    init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) { (self.r, self.g, self.b, self.a) = (r, g, b, a) }

    init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, alpha)
    }

#if os(macOS)
    init(_ ns: NSColor) {
        let c = ns.usingColorSpace(.sRGB) ?? .black
        self.init(c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
    }

    var ns: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
#elseif os(iOS)
    init(_ ui: UIColor) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let components = ui.cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components,
              components.count == 4 else { self = .black; return }
        self.init(components[0], components[1], components[2], components[3])
    }

    var ui: UIColor { UIColor(cgColor: cg) }
#endif

    var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    func alpha(_ x: CGFloat) -> RGBA { RGBA(r, g, b, x) }
    /// Black or white, whichever reads better on this color.
    var contrast: RGBA { (0.299 * r + 0.587 * g + 0.114 * b) > 0.62 ? RGBA(0, 0, 0) : RGBA(1, 1, 1) }

    static let white = RGBA(1, 1, 1), black = RGBA(0, 0, 0)
    /// The markup palette: red first, since that's what most arrows want.
    static let palette: [RGBA] = [RGBA(hex: 0xFF3B30), RGBA(hex: 0xFF9500), RGBA(hex: 0xFFCC00), RGBA(hex: 0x34C759),
                                  RGBA(hex: 0x0A84FF), RGBA(hex: 0xBF5AF2), .white, .black]
}

// MARK: - Style

struct PolishStyle: Codable, Equatable {
    enum Background: Codable, Equatable {
        case none
        case solid(RGBA)
        case gradient(Int)        // index into Gradients.all, from before there were painted ones
        case blurred              // the screenshot itself, blurred and dimmed
        case scene(Backdrop)
        case photo(String)        // a file in PhotoBackdrop.folder
    }

    /// A title bar, or a rim of glass.
    enum Frame: String, Codable, CaseIterable {
        case none, light, dark, glass
        var hasBar: Bool { self == .light || self == .dark }
        var title: String {
            switch self {
            case .none: return "No frame"
            case .light: return "Light window"
            case .dark: return "Dark window"
            case .glass: return "Glass border"
            }
        }
    }

    /// Where the picture sits. Off center, it runs into that edge as if it carried on past it.
    enum Place: String, Codable, CaseIterable {
        case topLeft, top, topRight, left, center, right, bottomLeft, bottom, bottomRight
        /// -1, 0 or 1 across and down.
        var x: Int { (Self.allCases.firstIndex(of: self)! % 3) - 1 }
        var y: Int { (Self.allCases.firstIndex(of: self)! / 3) - 1 }
        var title: String {
            switch self {
            case .center: return "In the middle"
            case .top: return "Run off the top"
            case .bottom: return "Run off the bottom"
            case .left: return "Run off the left"
            case .right: return "Run off the right"
            case .topLeft: return "Into the top left corner"
            case .topRight: return "Into the top right corner"
            case .bottomLeft: return "Into the bottom left corner"
            case .bottomRight: return "Into the bottom right corner"
            }
        }
    }

    enum Size: String, Codable, CaseIterable {
        case auto, wide, classic, square, portrait, tall, x, linkedin

        var title: String {
            switch self {
            case .auto: return "Auto"
            case .wide: return "16:9"
            case .classic: return "4:3"
            case .square: return "1:1"
            case .portrait: return "4:5"
            case .tall: return "9:16"
            case .x: return "X post"
            case .linkedin: return "LinkedIn"
            }
        }

        /// Width over height, or nil to wrap the image.
        var aspect: CGFloat? {
            switch self {
            case .auto: return nil
            case .wide, .x: return 16.0 / 9
            case .classic: return 4.0 / 3
            case .square: return 1
            case .portrait: return 4.0 / 5
            case .tall: return 9.0 / 16
            case .linkedin: return 1200.0 / 627
            }
        }

        /// An exact size in pixels, for the presets made for one site.
        var pixels: CGSize? {
            switch self {
            case .x: return CGSize(width: 1600, height: 900)
            case .linkedin: return CGSize(width: 1200, height: 627)
            default: return nil
            }
        }
    }

    var background: Background = .gradient(0)
    /// Space around the image, as a share of its longer side.
    var padding: CGFloat = 0.08
    /// Corner radius, as a share of the image's shorter side.
    var radius: CGFloat = 0.02
    /// 0 is no shadow, 1 is a deep one.
    var shadow: CGFloat = 0.5
    var frame: Frame = .none
    var size: Size = .auto
    var place: Place = .center
    /// Room added around the image inside its corners, in the image's own edge color, as a share of its longer side.
    var inset: CGFloat = 0
    /// Texture on a painted background, 0 to 1.
    var grain: CGFloat = 0.2
    /// How blurred a photo or the screenshot behind itself is, 0 to 1.
    var soft: CGFloat = 0.5

    /// Nothing around the image at all: export is the cropped, marked-up image.
    var isPlain: Bool { background == .none && padding == 0 && frame == .none && size == .auto && inset == 0 }

    /// Just the cropped, marked-up image, with no background, frame or fixed output size.
    static let plain = PolishStyle(background: .none, padding: 0, radius: 0, shadow: 0, frame: .none, size: .auto)

    /// The style with every number finite and in a range the editor can produce, for styles read back from storage.
    /// A corrupt or hand-edited preset can't then ask for a gigantic canvas or an invalid gradient.
    var sanitized: PolishStyle {
        func clamp(_ value: CGFloat, _ range: ClosedRange<CGFloat>, _ fallback: CGFloat) -> CGFloat {
            value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
        }
        var style = self
        let defaults = PolishStyle()
        style.padding = clamp(padding, 0...0.5, defaults.padding)
        style.radius = clamp(radius, 0...0.5, defaults.radius)
        style.shadow = clamp(shadow, 0...1, defaults.shadow)
        style.inset = clamp(inset, 0...0.1, defaults.inset)
        style.grain = clamp(grain, 0...1, defaults.grain)
        style.soft = clamp(soft, 0...1, defaults.soft)
        func clamp(_ c: RGBA) -> RGBA { RGBA(clamp(c.r, 0...1, 0), clamp(c.g, 0...1, 0), clamp(c.b, 0...1, 0), clamp(c.a, 0...1, 1)) }
        switch background {
        case .gradient(let index): style.background = .gradient(min(max(index, 0), Gradients.all.count - 1))
        case .solid(let c): style.background = .solid(clamp(c))
        case .scene(var scene):
            if case .custom(let c) = scene.tint { scene.tint = .custom(clamp(c)); style.background = .scene(scene) }
        case .none, .blurred, .photo: break
        }
        return style
    }
}

extension PolishStyle {
    private enum CodingKeys: String, CodingKey { case background, padding, radius, shadow, frame, size, place, inset, grain, soft }

    /// Looks saved before a setting existed, or by a newer version, still open: whatever can't be read gets its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), defaults = PolishStyle()
        func read<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        background = read(.background, defaults.background)
        padding = read(.padding, defaults.padding)
        radius = read(.radius, defaults.radius)
        shadow = read(.shadow, defaults.shadow)
        frame = read(.frame, defaults.frame)
        size = read(.size, defaults.size)
        place = read(.place, defaults.place)
        inset = read(.inset, defaults.inset)
        grain = read(.grain, defaults.grain)
        soft = read(.soft, defaults.soft)
    }
}

extension ColorSet {
    /// The screenshot's own colors, worked out only for a style that uses them.
    init?(picture image: CGImage, for style: PolishStyle) {
        guard case .scene(let scene) = style.background, scene.tint == .picture else { return nil }
        self.init(picture: image)
    }
}

/// The plain two-color fades of earlier versions. Looks saved with one still open.
enum Gradients {
    static let all: [(name: String, colors: [RGBA])] = [
        ("Dusk", [RGBA(hex: 0x6A5AF9), RGBA(hex: 0xD66EFD)]),
        ("Sunset", [RGBA(hex: 0xFF7E5F), RGBA(hex: 0xFEB47B)]),
        ("Ocean", [RGBA(hex: 0x2193B0), RGBA(hex: 0x6DD5ED)]),
        ("Mint", [RGBA(hex: 0x11998E), RGBA(hex: 0x38EF7D)]),
        ("Candy", [RGBA(hex: 0xF953C6), RGBA(hex: 0xB91D73)]),
        ("Peach", [RGBA(hex: 0xFFDDE1), RGBA(hex: 0xEE9CA7)]),
        ("Night", [RGBA(hex: 0x232526), RGBA(hex: 0x414345)]),
        ("Sky", [RGBA(hex: 0xE0EAFC), RGBA(hex: 0xCFDEF3)]),
    ]
}

struct PolishPreset: Codable, Equatable, Identifiable {
    var id: String { name }
    var name: String
    var style: PolishStyle

    static let clean = PolishPreset(name: "Clean", style: PolishStyle(background: .solid(Mark.paperColor), padding: 0.07, radius: 0.018, shadow: 0.35))
    /// Colors from the screenshot, so it suits any of them.
    static let match = PolishPreset(name: "Match", style: PolishStyle(background: .scene(Backdrop(.glow, .picture)), padding: 0.08, radius: 0.022, shadow: 0.55))

    static let builtIn: [PolishPreset] = [
        PolishPreset(name: "None", style: PolishStyle(background: .none, padding: 0, radius: 0, shadow: 0, frame: .none, size: .auto)),
        clean,
        match,
        PolishPreset(name: "Window", style: PolishStyle(background: .scene(Backdrop(.folds, .set("Lagoon"))), padding: 0.08, radius: 0.02, shadow: 0.6, frame: .light)),
        PolishPreset(name: "Silk", style: PolishStyle(background: .scene(Backdrop(.silk, .set("Dusk"))), padding: 0.08, radius: 0.022, shadow: 0.6)),
        PolishPreset(name: "Glass", style: PolishStyle(background: .scene(Backdrop(.silk, .set("Ember"), seed: 2)), padding: 0.09, radius: 0.026, shadow: 0.5, frame: .glass)),
        PolishPreset(name: "Night", style: PolishStyle(background: .scene(Backdrop(.horizon, .set("Midnight"))), padding: 0.10, radius: 0.02, shadow: 0.7, frame: .dark)),
        PolishPreset(name: "Dunes", style: PolishStyle(background: .scene(Backdrop(.dunes, .set("Blush"))), padding: 0.08, radius: 0.022, shadow: 0.4)),
        PolishPreset(name: "Print", style: PolishStyle(background: .scene(Backdrop(.dots, .set("Ember"))), padding: 0.09, radius: 0.012, shadow: 0.5)),
        PolishPreset(name: "Peek", style: PolishStyle(background: .scene(Backdrop(.glow, .set("Glacier"))), padding: 0.09, radius: 0.03, shadow: 0.45, place: .bottom)),
        PolishPreset(name: "Post", style: PolishStyle(background: .scene(Backdrop(.folds, .set("Dusk"), seed: 3)), padding: 0.07, radius: 0.022, shadow: 0.55, size: .x)),
    ]

    private static let savedKey = "polish.presets", lastKey = "polish.last"

    /// Presets you saved yourself.
    static var saved: [PolishPreset] {
        get {
            let saved = UserDefaults.standard.data(forKey: savedKey).flatMap { try? JSONDecoder().decode([PolishPreset].self, from: $0) } ?? []
            return besideBuiltIn(saved)
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: savedKey) }
    }

    static var all: [PolishPreset] { builtIn + saved }

    /// The style the editor opens with: the last one used, else the default from Settings.
    static var last: PolishStyle {
        get { UserDefaults.standard.data(forKey: lastKey).flatMap { try? JSONDecoder().decode(PolishStyle.self, from: $0) } ?? match.style }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: lastKey) }
    }

    /// A new version can bring a look with a name that's taken. Yours keeps its style, under a name of its own.
    static func besideBuiltIn(_ saved: [PolishPreset]) -> [PolishPreset] {
        let ours = Set(builtIn.map { $0.name.lowercased() })
        var taken = ours.union(saved.map { $0.name.lowercased() })
        return saved.map { p in
            guard ours.contains(p.name.lowercased()) else { return p }
            var n = 2
            while taken.contains("\(p.name) \(n)".lowercased()) { n += 1 }
            taken.insert("\(p.name) \(n)".lowercased())
            return PolishPreset(name: "\(p.name) \(n)", style: p.style)
        }
    }

    /// The photos saved looks and the last one use, which have to stay.
    static var photos: Set<String> {
        Set((saved.map(\.style) + [last]).compactMap { if case .photo(let name) = $0.background { return name }; return nil })
    }
}

// MARK: - Document

struct PolishDoc: Codable, Equatable {
    var source: URL
    /// The part of the source that's kept, in source pixels, origin top left.
    var crop: CGRect
    var style: PolishStyle
    var marks: [Mark] = []

    init(source: URL, size: CGSize, style: PolishStyle = PolishPreset.last) {
        self.source = source
        crop = CGRect(origin: .zero, size: size)
        self.style = style
    }

    /// The same but for where the marks are and what they say.
    func looks(like other: PolishDoc) -> Bool {
        source == other.source && crop == other.crop && style == other.style
            && marks.elementsEqual(other.marks) { $0.looks(like: $1) }
    }

    /// The next number for a step marker.
    var nextStep: Int { (marks.filter { $0.kind == .step }.map(\.number).max() ?? 0) + 1 }
}

// MARK: - Layout

extension CGPoint {
    var hasFiniteCoordinates: Bool { x.isFinite && y.isFinite }
}

extension CGRect {
    var hasFiniteBounds: Bool {
        !isNull && !isInfinite && origin.hasFiniteCoordinates && size.width.isFinite && size.height.isFinite
            && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite
    }
}

/// Where everything goes for a document at a given scale (1 = the source's own pixels).
struct PolishLayout: Equatable {
    /// The whole picture.
    var canvas: CGSize
    /// The window (title bar and image) inside it.
    var card: CGRect
    /// Just the image inside the card.
    var image: CGRect
    var titleBar: CGFloat
    var radius: CGFloat
    /// The glass around the card, which lies in the padding.
    var rim: CGFloat = 0
    /// Which way the card runs off the canvas: -1, 0 or 1 across and down. Its corners are square there.
    var bleed: (x: Int, y: Int) = (0, 0)
    /// Image pixels per source pixel.
    var scale: CGFloat

    static func == (a: PolishLayout, b: PolishLayout) -> Bool {
        a.canvas == b.canvas && a.card == b.card && a.image == b.image && a.titleBar == b.titleBar && a.radius == b.radius
            && a.rim == b.rim && a.bleed == b.bleed && a.scale == b.scale
    }

    init(doc: PolishDoc, scale requested: CGFloat = 1) {
        let style = doc.style
        let crop = doc.crop.hasFiniteBounds ? doc.crop.size : .zero
        let content = CGSize(width: max(1, crop.width), height: max(1, crop.height)), long = max(content.width, content.height)
        let bar = style.frame.hasBar ? min(max(content.width / 36, 22), 60) : 0
        let border = style.inset.isFinite ? max(0, style.inset) * long : 0
        let cardSize = CGSize(width: content.width + border * 2, height: content.height + border * 2 + bar)
        let padding = max(0, style.padding) * long * 2
        let pad = padding.isFinite ? padding : 0
        // A card that runs off one side has no padding there.
        let place = pad > 0 || style.size.aspect != nil ? style.place : .center
        var size = CGSize(width: cardSize.width + (place.x == 0 ? pad : pad / 2), height: cardSize.height + (place.y == 0 ? pad : pad / 2))
        if let aspect = style.size.aspect {
            // Grow the short side so the card still fits with its padding.
            if size.width / size.height < aspect { size.width = size.height * aspect } else { size.height = size.width / aspect }
        }
        var s = requested.isFinite && requested > 0 ? requested : 1
        if let px = style.size.pixels { s *= px.width / size.width }
        canvas = CGSize(width: max(1, (size.width * s).rounded()), height: max(1, (size.height * s).rounded()))
        // Snap the clip and image together so odd sizes keep their opaque edges at 1×.
        let edge = (border * s).rounded()
        let iw = max(1, (content.width * s).rounded()), ih = max(1, (content.height * s).rounded())
        let cw = iw + edge * 2, ch = max(ih + edge * 2, ((content.height + bar) * s).rounded() + edge * 2)
        func along(_ side: Int, _ room: CGFloat) -> CGFloat { side < 0 ? 0 : side > 0 ? room : (room / 2).rounded() }
        card = CGRect(x: along(place.x, canvas.width - cw), y: along(place.y, canvas.height - ch), width: cw, height: ch)
        titleBar = ch - ih - edge * 2
        image = CGRect(x: card.minX + edge, y: card.minY + titleBar + edge, width: iw, height: ih)
        let corner = style.radius * min(content.width, content.height) * s
        radius = corner.isFinite ? max(0, corner) : 0
        bleed = (place.x, place.y)
        rim = style.frame == .glass ? min(pad / 2 * 0.6, max(long * 0.012, 5)) * s : 0
        scale = s
    }

    /// The card's outline, or that of something `out` around it. Corners that run off the canvas are square, and a corner
    /// always fits, even halfway through an animation.
    func outline(_ out: CGFloat = 0) -> CGPath {
        let r = card.insetBy(dx: -out, dy: -out), corner = max(0, min(radius + (radius > 0 || out > 0 ? out : 0), r.width / 2, r.height / 2))
        guard bleed.x != 0 || bleed.y != 0 else { return CGPath(roundedRect: r, cornerWidth: corner, cornerHeight: corner, transform: nil) }
        func size(_ x: Int, _ y: Int) -> CGFloat { bleed.x == x || bleed.y == y ? 0 : corner }
        let path = CGMutablePath()
        path.move(to: CGPoint(x: r.minX + size(-1, -1), y: r.minY))
        path.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.maxY), radius: size(1, -1))
        path.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY), radius: size(1, 1))
        path.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.minY), radius: size(-1, 1))
        path.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY), radius: size(-1, -1))
        path.closeSubpath()
        return path
    }

    /// A point in source pixels to a point on the canvas (origin top left).
    func toCanvas(_ p: CGPoint, crop: CGRect) -> CGPoint {
        guard crop.hasFiniteBounds else { return image.origin }
        return CGPoint(x: image.minX + (p.x - crop.minX) * (image.width / max(1, crop.width)),
                       y: image.minY + (p.y - crop.minY) * (image.height / max(1, crop.height)))
    }

    /// A point on the canvas back to source pixels.
    func toSource(_ p: CGPoint, crop: CGRect) -> CGPoint {
        guard crop.hasFiniteBounds else { return .zero }
        return CGPoint(x: (p.x - image.minX) * (max(1, crop.width) / max(1, image.width)) + crop.minX,
                       y: (p.y - image.minY) * (max(1, crop.height) / max(1, image.height)) + crop.minY)
    }

    func pixelAspect(crop: CGRect) -> CGFloat {
        guard crop.hasFiniteBounds else { return 1 }
        return (max(1, image.width) / max(1, crop.width)) / (max(1, image.height) / max(1, crop.height))
    }
}

// MARK: - Rendering

enum PolishRenderer {
    static let ci = CIContext(options: [.cacheIntermediates: false])

    static func load(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        guard let value = properties?[kCGImagePropertyOrientation] as? UInt32,
              let orientation = CGImagePropertyOrientation(rawValue: value) else { return image }
        return orient(image, as: orientation)
    }

    private static func orient(_ image: CGImage, as orientation: CGImagePropertyOrientation) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let transform: CGAffineTransform
        switch orientation {
        case .up: return image
        case .upMirrored: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case .down: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case .downMirrored: transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case .leftMirrored: transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case .right: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case .rightMirrored: transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .left: transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        @unknown default: return image
        }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let size = rect.applying(transform).size
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? sRGB
        // Some embedded RGB profiles can't back an 8-bit context. Fall back to sRGB rather than failing to open.
        func context(_ space: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        guard let ctx = context(space) ?? context(sRGB) else { return nil }
        ctx.concatenate(transform)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    /// The whole picture. `marks: false` leaves them out, for the editor, which draws them live on top.
    /// `picture` is the screenshot's own colors, for a caller that has them already.
    static func render(_ doc: PolishDoc, source: CGImage, scale: CGFloat = 1, marks drawMarks: Bool = true,
                       originalUnits: CGSize = CGSize(width: 1, height: 1), reuseRedactions: Bool = true,
                       picture: ColorSet? = nil) -> CGImage? {
        guard doc.crop.hasFiniteBounds, scale.isFinite, scale > 0 else { return nil }
        let sourceBounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let bounds = doc.crop.integral.intersection(sourceBounds)
        guard !bounds.isEmpty, let cropped = bounds == sourceBounds ? source : source.cropping(to: bounds) else { return nil }
        let L = PolishLayout(doc: doc, scale: scale)
        guard let width = Int(exactly: L.canvas.width), let height = Int(exactly: L.canvas.height),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        // Draw top-down, like the layout.
        ctx.translateBy(x: 0, y: L.canvas.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        // The editor draws the masks live over the foreground, but padding also reads source pixels.
        let masks = drawMarks || doc.style.background == .blurred
            ? MarkPainter.redactions(doc.marks, in: doc.crop, source: source, originalUnits: originalUnits) : []
        guard let redacted = MarkPainter.redactedCrop(cropped, source: source, bounds: bounds, redactions: masks,
                                                       reuse: reuseRedactions) else { return nil }
        let cardPath = L.outline(), casts = doc.style.shadow > 0 && !doc.style.isPlain && doc.style.background != .none
        // What casts the shadow is solid, so the background behind it is never seen. Glass lets it through.
        let hidden = casts && L.rim == 0 ? L.card.insetBy(dx: L.radius, dy: L.radius) : .null
        drawBackground(doc.style, cropped: redacted, picture: picture ?? ColorSet(picture: source, for: doc.style), in: ctx, L: L, hidden: hidden)

        if casts {
            let s = doc.style.shadow, d = max(L.card.width, L.card.height)
            ctx.saveGState()
            if L.rim > 0 {
                // Glass lets the background through, so its shadow is only drawn outside it.
                ctx.addRect(CGRect(origin: .zero, size: L.canvas))
                ctx.addPath(L.outline(L.rim))
                ctx.clip(using: .evenOdd)
            }
            let caster = L.rim > 0 ? L.outline(L.rim) : cardPath
            drawShadow(of: caster, drop: d * 0.012 * s, blur: d * 0.05 * s, alpha: 0.25 + 0.3 * s, canvas: L.canvas, hidden: hidden, in: ctx)
            ctx.addPath(caster)
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fillPath()
            ctx.restoreGState()
        }
        drawRim(doc.style, in: ctx, L: L)
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()
        if L.titleBar > 0 { drawTitleBar(doc.style.frame, in: ctx, L: L) }
        if doc.style.inset > 0 { fillInset(edgeColor(of: redacted), in: ctx, L: L) }
        let content = drawMarks ? redacted : cropped
        if bounds == doc.crop {
            drawImage(content, in: L.image, ctx: ctx)
        } else {
            // A fractional crop reads the whole pixels around it. Put them where the marks expect them
            // instead of stretching them over the image, so marks and pixels line up in the live preview.
            ctx.saveGState()
            ctx.clip(to: L.image)
            drawImage(content, in: MarkPainter.rectOnCanvas(bounds) { L.toCanvas($0, crop: doc.crop) }, ctx: ctx)
            ctx.restoreGState()
        }
        if drawMarks {
            MarkPainter.drawAnnotations(doc.marks, crop: doc.crop, layout: L, excluding: masks, hiding: masks, source: source, in: ctx,
                                        measurementUnits: originalUnits)
        }
        ctx.restoreGState()
        if L.titleBar > 0 || L.radius > 0, !doc.style.isPlain {
            // A hairline, so a white screenshot doesn't melt into a white background.
            ctx.addPath(hairline(L))
            ctx.setStrokeColor(gray: 0, alpha: doc.style.frame == .dark ? 0.5 : 0.12)
            ctx.setLineWidth(max(1, L.scale))
            ctx.strokePath()
        }
        return ctx.makeImage()
    }

    /// Half a pixel inside the card's edge, with the card's own corners.
    static func hairline(_ L: PolishLayout) -> CGPath {
        var line = L
        line.card = L.card.insetBy(dx: 0.5, dy: 0.5)
        return line.outline()
    }

    /// The glass around the card: a wash of light with a brighter line along its outside.
    static func drawRim(_ style: PolishStyle, in ctx: CGContext, L: PolishLayout, at origin: CGPoint = .zero) {
        guard L.rim > 0 else { return }
        var glass = L
        glass.card = L.card.offsetBy(dx: origin.x, dy: origin.y)
        ctx.saveGState()
        ctx.addPath(glass.outline(L.rim))
        ctx.setFillColor(gray: 1, alpha: 0.26)
        ctx.fillPath()
        let line = max(1, L.rim * 0.09)
        ctx.addPath(glass.outline(L.rim - line / 2))
        ctx.setStrokeColor(gray: 1, alpha: 0.42)
        ctx.setLineWidth(line)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// The room between the card's edge and the image.
    static func fillInset(_ color: RGBA, in ctx: CGContext, L: PolishLayout, at origin: CGPoint = .zero) {
        ctx.setFillColor(color.alpha(1).cg)
        ctx.fill(CGRect(x: L.card.minX + origin.x, y: L.card.minY + L.titleBar + origin.y, width: L.card.width, height: L.card.height - L.titleBar))
    }

    /// The color most of an image's edge has, so room added around it looks like it was always there.
    static func edgeColor(of image: CGImage) -> RGBA {
        let side = 64
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = bytes.withUnsafeMutableBytes { b -> Bool in
            guard let ctx = CGContext(data: b.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return .white }
        // Shades that are nearly the same count together, and the biggest group's average is the answer.
        var groups: [Int: (n: Int, r: Int, g: Int, b: Int)] = [:]
        for i in 0..<side * side where i < side || i >= side * (side - 1) || i % side == 0 || i % side == side - 1 {
            let r = Int(bytes[i * 4]), g = Int(bytes[i * 4 + 1]), b = Int(bytes[i * 4 + 2])
            guard bytes[i * 4 + 3] > 200 else { continue }
            let old = groups[(r + 8) / 20 * 400 + (g + 8) / 20 * 20 + (b + 8) / 20] ?? (0, 0, 0, 0)
            groups[(r + 8) / 20 * 400 + (g + 8) / 20 * 20 + (b + 8) / 20] = (old.n + 1, old.r + r, old.g + g, old.b + b)
        }
        guard let best = groups.max(by: { ($0.value.n, $0.key) < ($1.value.n, $1.key) })?.value else { return .white }
        let n = CGFloat(best.n) * 255
        return RGBA(CGFloat(best.r) / n, CGFloat(best.g) / n, CGFloat(best.b) / n)
    }

    /// Draws an image the right way up in a top-down context.
    static func drawImage(_ img: CGImage, in r: CGRect, ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: r.minX, y: r.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(origin: .zero, size: r.size))
        ctx.restoreGState()
    }

    /// The backgrounds that don't come from the screenshot's pixels, filling `all`. False for one that does.
    /// `quick` is for the editor while something moves: a small painting, stretched.
    @discardableResult
    static func paintBackground(_ style: PolishStyle, picture: ColorSet?, in all: CGRect, ctx: CGContext, quick: Bool = false, hidden: CGRect = .null) -> Bool {
        switch style.background {
        case .none: break
        case .solid(let c):
            ctx.setFillColor(c.cg)
            ctx.fill(all)
        case .gradient(let i):
            let colors = Gradients.all[min(max(i, 0), Gradients.all.count - 1)].colors.map(\.cg) as CFArray
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(g, start: all.origin, end: CGPoint(x: all.maxX, y: all.maxY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        case .scene(let scene):
            let k = quick ? min(1, 560 / max(all.width, all.height)) : 1
            let set = scene.colors(picture: picture ?? ColorSet.all[5])
            if let image = scene.image(set, size: CGSize(width: all.width * k, height: all.height * k), grain: style.grain,
                                       hidden: hidden.applying(CGAffineTransform(scaleX: 1 / all.width, y: 1 / all.height))) {
                ctx.saveGState()
                ctx.interpolationQuality = quick ? .medium : .high
                drawImage(image, in: all, ctx: ctx)
                ctx.restoreGState()
            }
        case .photo(let name):
            guard let photo = PhotoBackdrop.image(name, side: quick ? 1200 : max(all.width, all.height), soft: style.soft) else {
                // It was removed, or this is another device.
                ctx.setFillColor(CGColor(gray: 0.16, alpha: 1))
                ctx.fill(all)
                break
            }
            let k = max(all.width / CGFloat(photo.width), all.height / CGFloat(photo.height))
            let size = CGSize(width: CGFloat(photo.width) * k, height: CGFloat(photo.height) * k)
            ctx.saveGState()
            ctx.clip(to: all)
            ctx.interpolationQuality = quick ? .medium : .high
            drawImage(photo, in: CGRect(x: all.midX - size.width / 2, y: all.midY - size.height / 2, width: size.width, height: size.height), ctx: ctx)
            ctx.restoreGState()
        case .blurred: return false
        }
        return true
    }

    /// Just the shadow, without the shape that casts it. It's too soft to have any detail, so a big one is blurred small
    /// and stretched: at full size that was the slowest part of an export.
    private static func drawShadow(of path: CGPath, drop: CGFloat, blur: CGFloat, alpha: CGFloat, canvas: CGSize, hidden: CGRect, in ctx: CGContext) {
        let k = min(1, 12 / blur), size = CGSize(width: (canvas.width * k).rounded(.up), height: (canvas.height * k).rounded(.up))
        guard let small = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        // The shape itself is drawn past the edge, and its shadow is thrown back.
        let away = size.width * 2
        small.setShadow(offset: CGSize(width: away, height: -drop * k), blur: blur * k, color: CGColor(gray: 0, alpha: alpha))
        small.translateBy(x: -away, y: size.height)
        small.scaleBy(x: k, y: -k)
        small.addPath(path)
        small.setFillColor(gray: 0, alpha: 1)
        small.fillPath()
        guard let shadow = small.makeImage() else { return }
        ctx.saveGState()
        exclude(hidden, from: canvas, in: ctx)
        ctx.interpolationQuality = .low
        drawImage(shadow, in: CGRect(x: 0, y: 0, width: size.width / k, height: size.height / k), ctx: ctx)
        ctx.restoreGState()
    }

    /// Leaves out a part that gets covered up anyway.
    private static func exclude(_ hidden: CGRect, from canvas: CGSize, in ctx: CGContext) {
        guard !hidden.isEmpty else { return }
        ctx.addRect(CGRect(origin: .zero, size: canvas))
        ctx.addRect(hidden.insetBy(dx: 1, dy: 1).integral)
        ctx.clip(using: .evenOdd)
    }

    private static func drawBackground(_ style: PolishStyle, cropped: CGImage, picture: ColorSet?, in ctx: CGContext, L: PolishLayout, hidden: CGRect) {
        let all = CGRect(origin: .zero, size: L.canvas)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        exclude(hidden, from: L.canvas, in: ctx)
        if !paintBackground(style, picture: picture, in: all, ctx: ctx, hidden: hidden) {
            let blur = max(L.canvas.width, L.canvas.height) * 0.08 * max(0.02, style.soft)
            let img = CIImage(cgImage: cropped)
            // Fill the canvas, then blur: clamped first so the edges don't fade to clear.
            let k = max(L.canvas.width / img.extent.width, L.canvas.height / img.extent.height)
            let scaled = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
            let visible = blurredRegion(scaled: scaled.extent.size, canvas: L.canvas)
            let out = scaled.clampedToExtent().applyingGaussianBlur(sigma: blur).cropped(to: visible)
            if let cg = ci.createCGImage(out, from: visible) {
                drawImage(cg, in: blurredPlacement(visible, scaled: scaled.extent.size, canvas: L.canvas), ctx: ctx)
            }
            ctx.setFillColor(gray: 0, alpha: 0.18)
            ctx.fill(all)
        }
    }

    /// The part of the scaled-up screenshot (Core Image coordinates, origin bottom left) that lands on the canvas.
    /// The fill is scaled to cover the canvas on both axes, so on a mismatched aspect ratio (a wide screenshot on
    /// a square or tall canvas) most of it hangs off the edges. Blurring and copying only what shows saves that
    /// memory; a couple of spare pixels keep the edge resampling the same as drawing the whole image.
    static func blurredRegion(scaled: CGSize, canvas: CGSize, margin: CGFloat = 2) -> CGRect {
        let dx = max(0, (scaled.width - canvas.width) / 2), dy = max(0, (scaled.height - canvas.height) / 2)
        let x0 = max(0, floor(dx) - margin), y0 = max(0, floor(dy) - margin)
        let x1 = min(ceil(scaled.width), ceil(dx + canvas.width) + margin)
        let y1 = min(ceil(scaled.height), ceil(dy + canvas.height) + margin)
        return CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    /// Where `region` of the scaled fill goes on the canvas (origin top left), keeping the fill centered.
    static func blurredPlacement(_ region: CGRect, scaled: CGSize, canvas: CGSize) -> CGRect {
        let dx = (scaled.width - canvas.width) / 2, dy = (scaled.height - canvas.height) / 2
        return CGRect(x: region.minX - dx, y: scaled.height - region.maxY - dy, width: region.width, height: region.height)
    }

    private static func drawTitleBar(_ frame: PolishStyle.Frame, in ctx: CGContext, L: PolishLayout) {
        let bar = CGRect(x: L.card.minX, y: L.card.minY, width: L.card.width, height: L.titleBar)
        ctx.setFillColor(frame == .dark ? CGColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1) : CGColor(srgbRed: 0.93, green: 0.93, blue: 0.94, alpha: 1))
        ctx.fill(bar)
        let d = L.titleBar * 0.42, gap = d * 0.55
        for (i, hex) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() {
            let x = bar.minX + L.titleBar * 0.55 + CGFloat(i) * (d + gap)
            ctx.setFillColor(RGBA(hex: UInt32(hex)).cg)
            ctx.fillEllipse(in: CGRect(x: x, y: bar.midY - d / 2, width: d, height: d))
        }
        ctx.setFillColor(gray: 0, alpha: frame == .dark ? 0.6 : 0.08)
        ctx.fill(CGRect(x: bar.minX, y: bar.maxY - max(1, L.scale), width: bar.width, height: max(1, L.scale)))
    }

    // MARK: Export

    static func thumbnail(_ image: CGImage, maxSide: CGFloat) -> CGImage {
        let scale = maxSide / CGFloat(max(image.width, image.height))
        guard scale < 1 else { return image }
        let width = max(1, Int(CGFloat(image.width) * scale))
        let height = max(1, Int(CGFloat(image.height) * scale))
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage() ?? image
    }

    static func exportScale(for style: PolishStyle, retina: Bool = !UserDefaults.standard.bool(forKey: "polish.export1x")) -> CGFloat {
        retina || style.size.pixels != nil ? 1 : 0.5
    }

    /// A finished PNG. `retina: false` halves a 2× screenshot for a smaller file.
    static func png(_ doc: PolishDoc, retina: Bool = true, reuseRedactions: Bool = true) -> Data? {
        png(doc, scale: exportScale(for: doc.style, retina: retina), reuseRedactions: reuseRedactions)
    }

    /// A finished PNG at an explicit scale, for exports that have to fit a memory budget.
    static func png(_ doc: PolishDoc, scale: CGFloat, reuseRedactions: Bool = true, picture: ColorSet? = nil) -> Data? {
        // Let the decoded source go before encoding, so both full-size bitmaps aren't held through the PNG write.
        let rendered: CGImage? = {
            guard let src = load(doc.source) else { return nil }
            return render(doc, source: src, scale: scale, reuseRedactions: reuseRedactions, picture: picture)
        }()
        return rendered.flatMap { png($0) }
    }

    static func png(_ img: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

#if os(macOS)
    static var saveFolder: URL? {
        guard let path = UserDefaults.standard.string(forKey: "polish.folder"), !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }
#endif

    static func polishedFilename(base: String, copy: Int = 1) -> String {
        let suffix = copy == 1 ? " polished.png" : " polished \(copy).png"
        var remaining = Int(NAME_MAX) - suffix.utf8.count
        var prefix = ""
        for character in base {
            remaining -= character.utf8.count
            guard remaining >= 0 else { break }
            prefix.append(character)
        }
        return prefix + suffix
    }

#if os(macOS)
    /// Temporary originals default to the watched screenshot folder. A saved copy always outlives the handoff.
    static func saveURL(for source: URL) -> URL? {
        let custom = saveFolder
        let originalFolder = source.deletingLastPathComponent()
        let inApp = originalFolder.resolvingSymlinksInPath().path == Paths.images.resolvingSymlinksInPath().path
        let preferred = custom ?? originalFolder
        let fm = FileManager.default
        let dir: URL
        if PolishHandoffs.contains(preferred) || (custom == nil && (inApp || PolishHandoffs.contains(source))) {
            let screenshots = FolderWatcher.screenshotFolder
            if !PolishHandoffs.contains(screenshots), FolderWatcher.canRead(screenshots),
               fm.isWritableFile(atPath: screenshots.path) {
                dir = screenshots
            } else {
                dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
            }
        } else {
            dir = preferred
        }
        guard !PolishHandoffs.contains(dir) else { return nil }
        let base = inApp ? "Image" : source.deletingPathExtension().lastPathComponent
        var url = dir.appendingPathComponent(polishedFilename(base: base))
        var n = 2
        var info = stat()
        while lstat(url.path, &info) == 0 {
            url = dir.appendingPathComponent(polishedFilename(base: base, copy: n))
            n += 1
        }
        return url
    }
#endif
}

#if os(macOS)
extension PolishRenderer {
    /// A copy this editor saved, so the screenshot watcher doesn't treat it as a new screenshot.
    static func isPolished(_ url: URL) -> Bool {
        url.deletingPathExtension().lastPathComponent.range(of: #" polished( \d+)?$"#, options: .regularExpression) != nil
    }
}
#endif

// MARK: - Undo

/// Undo and redo as whole-document snapshots: documents are small, and it can't get out of step.
struct DocHistory {
    private(set) var undos: [PolishDoc] = [], redos: [PolishDoc] = []
    var limit = 200

    /// Call with the document as it was, before a change.
    mutating func record(_ before: PolishDoc) {
        if undos.last == before { return }
        undos.append(before)
        if undos.count > limit { undos.removeFirst() }
        redos.removeAll()
    }

    mutating func undo(_ now: PolishDoc) -> PolishDoc? {
        guard let prev = undos.popLast() else { return nil }
        redos.append(now)
        return prev
    }

    mutating func redo(_ now: PolishDoc) -> PolishDoc? {
        guard let next = redos.popLast() else { return nil }
        undos.append(now)
        return next
    }

    /// Forget the last record, for a change that was started and then abandoned (a click that drew nothing).
    mutating func cancel() { _ = undos.popLast() }

    var canUndo: Bool { !undos.isEmpty }
    var canRedo: Bool { !redos.isEmpty }
}

extension PolishDoc {
    /// Exported text should never contain words that were visually obscured, even with a cosmetic effect.
    var forTextRecognition: Self {
        var copy = self
        copy.style = .plain
        for i in copy.marks.indices where copy.marks[i].kind == .redact {
            copy.marks[i].redaction = .solid
            copy.marks[i].color = .black
        }
        return copy
    }

    var effectCount: Int { marks.filter { $0.kind == .redact && !$0.redaction.isOpaque }.count }

    mutating func replaceEffectsWithInk() {
        for i in marks.indices where marks[i].kind == .redact && !marks[i].redaction.isOpaque {
            marks[i].redaction = .solid
            marks[i].color = Mark.inkColor
        }
    }
}
