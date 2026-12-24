import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import simd
import UniformTypeIdentifiers

// Painted backgrounds for polished screenshots: soft light, folded silk, dunes, a horizon and a few patterns.
// Each is a small function from a position to a color, so it's sharp at any size, looks the same on Mac and iPhone,
// and comes in every color set, including one taken from the screenshot itself.

/// A background's shape, its colors, and which arrangement of the two.
struct Backdrop: Codable, Equatable, Hashable {
    enum Kind: String, Codable, CaseIterable {
        case plain, glow, silk, dunes, horizon, folds, contour, dots, grid

        var title: String {
            switch self {
            case .plain: return "Plain"
            case .glow: return "Glow"
            case .silk: return "Silk"
            case .dunes: return "Dunes"
            case .horizon: return "Horizon"
            case .folds: return "Folds"
            case .contour: return "Contours"
            case .dots: return "Halftone"
            case .grid: return "Grid"
            }
        }
    }

    enum Tint: Codable, Equatable, Hashable {
        /// Taken from the screenshot.
        case picture
        case set(String)
        /// A whole set built around one color.
        case custom(RGBA)
    }

    var kind = Kind.glow
    var tint = Tint.picture
    /// Which arrangement: every number is another one.
    var seed = 0

    init(_ kind: Kind = .glow, _ tint: Tint = .picture, seed: Int = 0) { (self.kind, self.tint, self.seed) = (kind, tint, seed) }

    /// Five colors from dark to light. `picture` is what the screenshot's own colors came out as.
    func colors(picture: @autoclosure () -> ColorSet) -> ColorSet {
        switch tint {
        case .picture: return picture()
        case .set(let name): return ColorSet.all.first { $0.name == name } ?? ColorSet.all[0]
        case .custom(let c): return ColorSet(around: c)
        }
    }

    /// Whether arranging it differently changes anything.
    var canShuffle: Bool { kind != .plain }

    /// A small picture of it for a button. Patterns are too fine to see whole that small, so it shows a part of one.
    func tile(picture: ColorSet, size: CGSize) -> CGImage? {
        let set = colors(picture: picture)
        guard [.contour, .dots, .grid].contains(kind) else { return image(set, size: size, grain: 0) }
        let whole = CGSize(width: size.width * 2.4, height: size.height * 2.4)
        return image(set, size: whole, grain: 0)?
            .cropping(to: CGRect(x: ((whole.width - size.width) / 2).rounded(), y: whole.height - size.height, width: size.width, height: size.height).integral)
    }
}

// MARK: - Choosing one

extension PolishStyle {
    /// The kinds of background there are to pick from.
    enum Ground: Hashable {
        case none, scene(Backdrop.Kind), blurred, photo

        static let all: [Ground] = [.none, .scene(.plain), .scene(.glow), .scene(.silk), .scene(.dunes), .scene(.folds), .scene(.horizon),
                                    .scene(.contour), .scene(.dots), .scene(.grid), .blurred, .photo]

        var title: String {
            switch self {
            case .none: return "None"
            case .scene(let kind): return kind.title
            case .blurred: return "Blurred screenshot"
            case .photo: return "Your picture"
            }
        }
    }

    /// The kind that's on. A fade from an earlier version isn't any of them.
    var ground: Ground? {
        switch background {
        case .none: return Ground.none
        case .solid: return .scene(.plain)
        case .gradient: return nil
        case .scene(let scene): return .scene(scene.kind)
        case .blurred: return .blurred
        case .photo: return .photo
        }
    }

    /// The colors of a background that has some to choose.
    var tint: Backdrop.Tint? {
        switch background {
        case .scene(let scene): return scene.tint
        case .solid(let c): return .custom(c)
        default: return nil
        }
    }

    /// What's on now in other colors, or a painting in them when it has none of its own.
    func tinted(_ tint: Backdrop.Tint) -> Background {
        switch background {
        case .scene(let now): return .scene(Backdrop(now.kind, tint, seed: now.seed))
        case .solid: return .scene(Backdrop(.plain, tint))
        default: return .scene(Backdrop(.glow, tint))
        }
    }

    /// The same background arranged differently, when that changes anything.
    var shuffled: Background? {
        guard case .scene(var scene) = background, scene.canShuffle else { return nil }
        scene.seed = (scene.seed + 1) % 10_000
        return .scene(scene)
    }

    /// Puts a background on, with what it takes to look right.
    mutating func use(_ next: Background) {
        let was = background
        background = next
        if next == .none {
            // Nothing to show around it, so no empty margin either.
            (padding, shadow, place) = (0, 0, .center)
        } else if was == .none, padding < 0.02 {
            // A background behind a picture that fills everything can't be seen: make room for it.
            padding = 0.08
            if radius == 0 { radius = 0.022 }
            if shadow == 0 { shadow = 0.55 }
        }
        // A photo starts sharp. The screenshot behind itself has to be blurred to be a background at all.
        switch (was, next) {
        case (.photo, .photo), (.blurred, .blurred): break
        case (_, .photo): soft = 0
        case (_, .blurred): soft = 0.5
        default: break
        }
    }
}

// MARK: - Color

/// Five colors that belong together, from dark to light.
struct ColorSet: Equatable {
    let name: String
    let colors: [RGBA]
    /// The one a plain background uses.
    let flat: Int

    /// Pale all through: its lines and shapes are drawn darker than their ground instead of lighter.
    var isLight: Bool { OKLab(colors[0]).l > 0.6 }

    private init(_ name: String, _ hex: [UInt32], flat: Int) { (self.name, colors, self.flat) = (name, hex.map { RGBA(hex: $0) }, flat) }
    private init(_ name: String, _ lab: [OKLab], flat: Int) { (self.name, colors, self.flat) = (name, lab.map(\.color), flat) }

    static let all = [
        ColorSet("Ember", [0x160A08, 0x5C1A0E, 0xE4470F, 0xFF9A56, 0xFFE3BF], flat: 2),
        ColorSet("Dusk", [0x17143A, 0x4B3391, 0xB45CC4, 0xFF9DAE, 0xFFE2C6], flat: 1),
        ColorSet("Midnight", [0x04071A, 0x0C1F5C, 0x2458E6, 0x5FB6FF, 0xDFF2FF], flat: 1),
        ColorSet("Lagoon", [0x031F29, 0x0A5566, 0x1FA6A2, 0x8FE0C8, 0xF3F3DE], flat: 1),
        ColorSet("Moss", [0x0C1A12, 0x234D36, 0x6C9A55, 0xCBD98B, 0xF7F4D9], flat: 1),
        ColorSet("Graphite", [0x0B0C0E, 0x1B1D21, 0x32363D, 0x5B616B, 0xA5ACB6], flat: 1),
        ColorSet("Blush", [0xE98FA2, 0xF6B1B4, 0xFBCFC6, 0xFDE4D8, 0xFFF6EC], flat: 2),
        ColorSet("Glacier", [0x8AA9DC, 0xA9C3EA, 0xC6D9F3, 0xDDE8F8, 0xF6F9FE], flat: 2),
        ColorSet("Linen", [0xC9B79C, 0xDCCDB4, 0xE8DECB, 0xF1EADC, 0xFAF7F0], flat: 3),
        ColorSet("Snow", [0xBFC4CD, 0xD6DAE0, 0xE8EAEE, 0xF4F5F7, 0xFFFFFF], flat: 4),
    ]

    /// A set built around one color, which stays exactly itself as the plain one.
    init(around color: RGBA) {
        let c = OKLab(color), hue = c.hue, chroma = c.chroma
        let steps: [Float], at: Int
        if c.l > 0.82 { (steps, at) = ([-0.24, -0.16, -0.09, 0, min(0.05, 0.995 - c.l)], 3) }
        else if c.l < 0.30 { (steps, at) = ([-c.l * 0.5, 0, 0.09, 0.24, 0.48], 1) }
        else { (steps, at) = ([0.17 - c.l, (0.17 - c.l) * 0.52, 0, (0.94 - c.l) * 0.48, 0.94 - c.l], 2) }
        let strength: [Float] = [0.55, 0.9, 1, 0.8, 0.35]
        var set = steps.indices.map { i in
            OKLab(l: c.l + steps[i], chroma: chroma * strength[i] / strength[at], hue: hue + Float(i - at) * 0.10).fitted.color
        }
        set[at] = color.alpha(1)
        (name, colors, flat) = ("Custom", set, at)
    }

    /// The colors of a screenshot: its two strongest hues, on a ramp with contrast of its own so it never turns to mud.
    /// Most of a screenshot is white or black, so gray only counts when there's nothing else.
    init(picture image: CGImage) {
        let side = 56
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = bytes.withUnsafeMutableBytes { b -> Bool in
            guard let ctx = CGContext(data: b.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        // How much of each hue there is, in 24 directions around the wheel.
        var weight = [Float](repeating: 0, count: 24), light: Float = 0, count: Float = 0
        var direction = [SIMD2<Float>](repeating: .zero, count: 24)
        for i in stride(from: 0, to: drawn ? bytes.count : 0, by: 4) where bytes[i + 3] > 127 {
            let c = OKLab(RGBA(CGFloat(bytes[i]) / 255, CGFloat(bytes[i + 1]) / 255, CGFloat(bytes[i + 2]) / 255))
            light += c.l; count += 1
            guard c.chroma > 0.035 else { continue }
            let bin = (Int((c.hue / (2 * .pi) * 24).rounded(.down)) % 24 + 24) % 24, w = c.chroma * c.chroma
            weight[bin] += w
            direction[bin] += SIMD2(c.a, c.b) * c.chroma
        }
        let dark = count > 0 && light / count < 0.45
        func hue(_ bin: Int) -> Float {
            // The neighbours pull it to where the color really is.
            let d = (-1...1).reduce(SIMD2<Float>.zero) { $0 + direction[(bin + $1 + 24) % 24] }
            return atan2f(d.y, d.x)
        }
        let total = weight.reduce(0, +)
        // A logo or a button is enough: a small bright spot is what a page's color is, however white the rest.
        guard count > 0, total / count > 0.00004, let first = weight.indices.max(by: { weight[$0] < weight[$1] }) else {
            // A gray screenshot gets quiet ink or cloud, whichever sets it off.
            let l: [Float] = dark ? [0.66, 0.75, 0.83, 0.90, 0.96] : [0.17, 0.27, 0.40, 0.58, 0.78]
            self.init("Picture", l.map { OKLab(l: $0, chroma: 0.012, hue: 4.5) }, flat: dark ? 3 : 1)
            return
        }
        let second = weight.indices.filter { min(abs($0 - first), 24 - abs($0 - first)) >= 3 }.max { weight[$0] < weight[$1] }
        let a = hue(first)
        var b = a + 0.38
        if let second, weight[second] > weight[first] * 0.12 { b = hue(second) }
        // The short way round the wheel, and never so far that the middle passes through every color.
        var turn = remainderf(b - a, 2 * .pi)
        turn = min(1.9, max(-1.9, turn))
        let l: [Float] = [0.19, 0.37, 0.62, 0.79, 0.94], c: [Float] = [0.07, 0.14, 0.21, 0.13, 0.05]
        // Yellow and orange go brown when they get dark. A step towards red keeps them warm instead.
        let warm = cosf(a - 1.1) > 0.6 ? Float(1) : 0
        self.init("Picture", l.indices.map { i in
            OKLab(l: l[i], chroma: c[i], hue: a + turn * [0, 0, 0.12, 0.65, 1][i] - warm * [0.22, 0.16, 0, 0, 0][i]).fitted
        }, flat: dark ? 3 : 1)
    }
}

/// A color space where halfway between two colors looks halfway, so blends stay clean.
struct OKLab: Equatable {
    var v: SIMD3<Float>
    var l: Float { v.x }
    var a: Float { v.y }
    var b: Float { v.z }
    var chroma: Float { hypotf(v.y, v.z) }
    var hue: Float { atan2f(v.z, v.y) }

    init(_ v: SIMD3<Float>) { self.v = v }
    init(l: Float, chroma: Float, hue: Float) { v = SIMD3(l, chroma * cosf(hue), chroma * sinf(hue)) }

    init(_ c: RGBA) {
        func lin(_ x: CGFloat) -> Float { let c = Float(x); return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4) }
        let r = lin(c.r), g = lin(c.g), b = lin(c.b)
        let l = cbrtf(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrtf(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrtf(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        v = SIMD3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                  1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                  0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    /// Linear light, which can fall outside 0…1 for a color no screen has.
    @inline(__always) static func linear(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let l = c.x + 0.3963377774 * c.y + 0.2158037573 * c.z
        let m = c.x - 0.1055613458 * c.y - 0.0638541728 * c.z
        let s = c.x - 0.0894841775 * c.y - 1.2914855480 * c.z
        let q = SIMD3(l * l * l, m * m * m, s * s * s)
        return SIMD3(4.0767416621 * q.x - 3.3077115913 * q.y + 0.2309699292 * q.z,
                     -1.2684380046 * q.x + 2.6097574011 * q.y - 0.3413193965 * q.z,
                     -0.0041960863 * q.x - 0.7034186147 * q.y + 1.7076147010 * q.z)
    }

    /// The same lightness and hue, with as much color as a screen can show.
    var fitted: OKLab {
        var c = self
        for _ in 0..<24 {
            let p = Self.linear(c.v)
            if p.min() >= -0.001, p.max() <= 1.001 { break }
            c.v.y *= 0.93; c.v.z *= 0.93
        }
        return c
    }

    var color: RGBA {
        let p = simd_clamp(Self.linear(v), .zero, .one)
        func out(_ x: Float) -> CGFloat { CGFloat(x <= 0.0031308 ? 12.92 * x : 1.055 * powf(x, 1 / 2.4) - 0.055) }
        return RGBA(out(p.x), out(p.y), out(p.z))
    }
}

// MARK: - Painting

extension Backdrop {
    private typealias V2 = SIMD2<Float>
    private typealias V3 = SIMD3<Float>

    /// Anything longer than this is drawn from a slightly smaller painting: nobody can tell, and it's four times the work.
    static let maxSide: CGFloat = 3200

    private final class Key: NSObject {
        struct Value: Hashable { let kind: Kind, seed: Int, colors: [RGBA], width: Int, height: Int, grain: Int, hidden: Pane? }
        let value: Value
        init(_ value: Value) { self.value = value }
        override var hash: Int { value.hashValue }
        override func isEqual(_ o: Any?) -> Bool { (o as? Key)?.value == value }
    }
    /// Small ones only: swatches, thumbnails and the editor's stand-in while something moves.
    private static let cache: NSCache<Key, CGImage> = {
        let c = NSCache<Key, CGImage>()
        c.countLimit = 160
        c.totalCostLimit = 24 * 1024 * 1024
        return c
    }()

    /// The last big one, so changing the shadow or the corners in front of it doesn't paint it again.
    private static let last: NSCache<Key, CGImage> = {
        let c = NSCache<Key, CGImage>()
        c.countLimit = 1
        return c
    }()

    /// The pixels a painting leaves out.
    private struct Pane: Hashable { let x: Range<Int>, y: Range<Int> }

    /// The painting at a size in pixels. `hidden` is a part, in 0…1, that something covers up. `grain` is 0…1; a trace is always there, so long soft fades don't show steps.
    func image(_ set: ColorSet, size: CGSize, grain: CGFloat, hidden: CGRect = .null) -> CGImage? {
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1 else { return nil }
        let k = min(1, Self.maxSide / max(size.width, size.height))
        let w = max(1, Int((size.width * k).rounded())), h = max(1, Int((size.height * k).rounded()))
        // Not quite up to its edge, since stretching the painting reads a few pixels around each.
        let pane: Pane? = {
            guard !hidden.isEmpty else { return nil }
            let x0 = Int(hidden.minX * CGFloat(w)) + 8, x1 = Int(hidden.maxX * CGFloat(w)) - 8
            let y0 = Int(hidden.minY * CGFloat(h)) + 8, y1 = Int(hidden.maxY * CGFloat(h)) - 8
            return x0 < x1 && y0 < y1 && x0 >= 0 && y0 >= 0 && x1 <= w && y1 <= h ? Pane(x: x0..<x1, y: y0..<y1) : nil
        }()
        let key = Key(.init(kind: kind, seed: seed, colors: set.colors, width: w, height: h, grain: Int((grain * 100).rounded()), hidden: pane)), cache = w * h <= 700 * 700 ? Self.cache : w * h <= 4_000_000 ? Self.last : nil
        if let image = cache?.object(forKey: key) { return image }
        guard let image = paint(set, width: w, height: h, grain: Float(grain), hidden: pane) else { return nil }
        cache?.setObject(image, forKey: key, cost: w * h * 4)
        return image
    }

    private struct Nodes: @unchecked Sendable { let p: UnsafeMutablePointer<V3> }
    private struct Pixels: @unchecked Sendable { let p: UnsafeMutablePointer<UInt8>; let stride: Int }

    private func paint(_ set: ColorSet, width w: Int, height h: Int, grain: Float, hidden: Pane?) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = ctx.data else { return nil }
        let out = Pixels(p: data.assumingMemoryBound(to: UInt8.self), stride: ctx.bytesPerRow)
        let color = field(set, aspect: Float(w) / Float(h))
        let amount: Float = kind == .plain && grain == 0 ? 0 : 0.0035 + 0.045 * grain * grain + 0.012 * grain
        // These two are soft all over: blending between colors worked out every few pixels looks the same as working out each.
        let step = kind == .glow || kind == .silk ? min(8, max(1, min(w, h) / 256)) : 1
        let across = (w - 1) / step + 2, down = (h - 1) / step + 2
        let nodes = step == 1 ? [] : [V3](unsafeUninitializedCapacity: across * down) { buffer, count in
            let nodes = Nodes(p: buffer.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: down) { j in
                for i in 0..<across {
                    (nodes.p + j * across + i).initialize(to: color(V2((Float(i * step) + 0.5) / Float(w), (Float(j * step) + 0.5) / Float(h))))
                }
            }
            count = across * down
        }
        // Noise in steps of the picture, not of the pixel, so a big export and a small one have the same texture.
        let gamma = Self.gamma
        // Rows are independent, and a full-size export has millions of pixels.
        gamma.withUnsafeBufferPointer { table in
            let table = table
            DispatchQueue.concurrentPerform(iterations: (h + 7) / 8) { block in
                var line = [V3](repeating: .zero, count: step == 1 ? 0 : across)
                for y in (block * 8)..<min(h, block * 8 + 8) {
                    let row = out.p + y * out.stride, v = (Float(y) + 0.5) / Float(h)
                    if step > 1 {
                        let above = y / step * across, t = Float(y % step) / Float(step)
                        for i in 0..<across { line[i] = Self.mix(nodes[above + i], nodes[above + across + i], t) }
                    }
                    let skip = hidden.flatMap { $0.y.contains(y) ? $0.x : nil } ?? w..<w
                    var x = 0
                    while x < w {
                        if x == skip.lowerBound { x = skip.upperBound; continue }
                        defer { x += 1 }
                        var c = step == 1 ? color(V2((Float(x) + 0.5) / Float(w), v))
                            : Self.mix(line[x / step], line[x / step + 1], Float(x % step) / Float(step))
                        c.x += (Self.noise(x, y) + Self.noise(x &+ 91, y &+ 47) - 1) * amount
                        let p = simd_clamp(OKLab.linear(c), .zero, .one) * Float(table.count - 1)
                        row[x * 4] = table[Int(p.x)]; row[x * 4 + 1] = table[Int(p.y)]; row[x * 4 + 2] = table[Int(p.z)]; row[x * 4 + 3] = 255
                    }
                }
            }
        }
        return ctx.makeImage()
    }

    /// Linear light to sRGB, looked up: the power function is most of the cost of a pixel.
    private static let gamma: [UInt8] = (0..<8192).map { i in
        let x = (Float(i) + 0.5) / 8192
        return UInt8(min(255, max(0, ((x <= 0.0031308 ? 12.92 * x : 1.055 * powf(x, 1 / 2.4) - 0.055) * 255).rounded())))
    }

    @inline(__always) private static func noise(_ x: Int, _ y: Int) -> Float {
        var h = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263)
        h = (h ^ (h >> 13)) &* 1274126177
        h ^= h >> 16
        return Float(h & 0xFFFFFF) / Float(0xFFFFFF)
    }

    /// The same numbers every time for the same seed.
    private struct Dice {
        var state: UInt64
        mutating func roll(_ a: Float, _ b: Float) -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            var x = state
            x ^= x >> 33; x = x &* 0xFF51AFD7ED558CCD; x ^= x >> 33
            return a + (b - a) * Float(x >> 40) / Float(1 << 24)
        }
        mutating func flip() -> Bool { roll(0, 1) < 0.5 }
    }

    @inline(__always) private static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    @inline(__always) private static func mix(_ a: V3, _ b: V3, _ t: Float) -> V3 { a + (b - a) * t }

    /// Along the five colors, dark to light.
    @inline(__always) private static func ramp(_ c: (V3, V3, V3, V3, V3), _ t: Float) -> V3 {
        let x = min(max(t, 0), 1) * 4, i = min(Int(x), 3), f = x - Float(i), s = f * f * (3 - 2 * f)
        switch i {
        case 0: return mix(c.0, c.1, s)
        case 1: return mix(c.1, c.2, s)
        case 2: return mix(c.2, c.3, s)
        default: return mix(c.3, c.4, s)
        }
    }

    /// The painting as a function from a position (0…1 both ways, origin top left) to a color in OKLab.
    /// Shapes are measured in short sides, so they don't stretch when the canvas gets wider.
    private func field(_ set: ColorSet, aspect: Float) -> (V2) -> V3 {
        let lab = set.colors.map { OKLab($0).v }
        let c = (lab[0], lab[1], lab[2], lab[3], lab[4])
        var dice = Dice(state: UInt64(bitPattern: Int64(seed)) &* 7919 &+ 17 &+ UInt64(Kind.allCases.firstIndex(of: kind)!) &* 104729)
        for _ in 0..<4 { _ = dice.roll(0, 1) }
        let size = V2(max(1, aspect), max(1, 1 / aspect)), long = max(size.x, size.y), turn = 2 * Float.pi, light = set.isLight
        let smooth = Self.smooth, mix = Self.mix, ramp = Self.ramp

        switch kind {
        case .plain:
            let flat = lab[set.flat]
            return { _ in flat }

        case .glow:
            // Big soft lights laid over each other, so every color stays itself instead of averaging to mud.
            // Most sit in the corners, since that's what shows around a screenshot.
            let a = dice.roll(0, turn), b = dice.roll(0, turn), s: Float = dice.flip() ? 1 : 0, t = 1 - s, up = dice.flip()
            let mid = dice.roll(0.3, 0.7)
            let lights: [(at: V2, reach: Float, color: V3, strength: Float)] = [
                (V2(s, 0), 0.95, c.1, 1), (V2(t, 1.05), 0.95, c.3, 1), (V2(t, -0.05), 0.72, c.2, 0.95),
                (V2(s, 1.08), 0.62, c.2, 0.9), (V2(mid, 1.12), 0.50, c.4, 0.85), (V2(s + (s - t) * 0.04, 0.45), 0.42, c.1, 0.7),
            ].map { (V2($0.0.x, up ? 1 - $0.0.y : $0.0.y) * size, $0.1 * (0.55 + 0.45 * long), $0.2, $0.3) }
            let ground = mix(c.1, c.2, 0.5)
            return { uv in
                var p = uv * size
                p.x += 0.12 * sinf(p.y * 2.6 + a) + 0.04 * sinf(p.y * 6.3 + b)
                p.y += 0.12 * sinf(p.x * 2.2 + b) + 0.04 * sinf(p.x * 5.1 + a)
                var color = ground
                for l in lights { color = mix(color, l.color, smooth(1, 0, simd_distance(p, l.at) / l.reach) * l.strength) }
                return color
            }

        case .silk:
            // A bent wave read as the height of cloth, then lit from the top left.
            let q0 = dice.roll(0, turn), q1 = dice.roll(0, turn), q2 = dice.roll(0, turn), q3 = dice.roll(0, turn)
            let q4 = dice.roll(0, turn), q5 = dice.roll(0, turn), q6 = dice.roll(0, turn)
            let angle = dice.roll(-0.9, -0.3), f = dice.roll(1.5, 2.1), ca = cosf(angle), sa = sinf(angle)
            func height(_ p: V2) -> Float {
                var q = V2(p.x * ca - p.y * sa, p.x * sa + p.y * ca) * f
                q.x += 0.55 * sinf(q.y * 1.1 + q0) + 0.22 * sinf(q.y * 2.3 + q1)
                q.y += 0.65 * sinf(q.x * 1.3 + q2) + 0.20 * sinf(q.x * 2.9 + q3)
                q.x += 0.30 * sinf(q.y * 2.0 + q4)
                return sinf(q.y * 2.4 + q5 + 0.6 * sinf(q.x * 0.9 + q6))
            }
            let sun = simd_normalize(V3(-0.5, -0.75, 0.62)), half = simd_normalize(sun + V3(0, 0, 1)), e: Float = 0.004
            return { uv in
                let p = uv * size, h = height(p)
                let slope = V2(height(p + V2(e, 0)) - h, height(p + V2(0, e)) - h) / e
                let n = simd_normalize(V3(-slope.x * 0.22, -slope.y * 0.22, 1)), lit = simd_dot(n, sun)
                var color = ramp(c, 0.05 + 0.60 * (0.5 + 0.5 * h) + 0.22 * smooth(-0.2, 1, lit))
                color.x += 0.10 * (lit - 0.55)
                return mix(color, c.4, 0.35 * powf(max(0, simd_dot(n, half)), 40))
            }

        case .dunes:
            // Soft hills from back to front, each lit along its crest and shading the one behind.
            let layers = (0..<6).map { _ in (a: dice.roll(0, turn), b: dice.roll(0, turn), slow: dice.roll(1.8, 3.5), quick: dice.roll(4.2, 6.6)) }
            let tilt = dice.roll(-0.22, 0.22), wide = size.x / max(1, sqrtf(size.x))
            return { uv in
                let x = uv.x * wide
                var color = mix(c.4, c.3, smooth(-0.1, 0.55, uv.y))
                for i in 0..<6 {
                    let t = Float(i) / 5, l = layers[i]
                    let crest = 0.16 + 0.68 * t + tilt * (uv.x - 0.5) + 0.085 * sinf(x * l.slow + l.a) + 0.035 * sinf(x * l.quick + l.b)
                    let d = uv.y - crest
                    if d < 0 { color.x -= 0.09 * expf(d * 16) * (0.5 + 0.5 * t); continue }
                    color = mix(ramp(c, 0.86 - 0.86 * t), ramp(c, 0.70 - 0.86 * t), smooth(0, 0.42, d))
                    color.x += 0.055 * expf(-d * 26)
                }
                return color
            }

        case .horizon:
            // Light coming over a huge curve.
            let center = V2(dice.roll(0.3, 0.7) * size.x, 0), top = dice.roll(0.58, 0.76) * size.y, radius = 1.9 * long
            let lean = dice.roll(-0.35, 0.35), below = mix(c.0, c.0 * V3(0.75, 1, 1), light ? 0.35 : 1)
            return { uv in
                let p = uv * size, d = radius - simd_distance(p, V2(center.x, top + radius)), off = (p.x - center.x - lean) / (0.75 * size.x)
                let side = expf(-off * off * 2.2)
                if d > 0 { return mix(below, c.2, 0.75 * expf(-d * 9) * side) }
                var color = mix(c.0, c.1, 0.9 * expf(d * 2) * (0.35 + 0.65 * side))
                color = mix(color, c.2, expf(d * 4.6) * side)
                color = mix(color, c.3, expf(d * 11) * side)
                return mix(color, c.4, 0.95 * expf(d * 42) * side)
            }

        case .folds:
            // Sheets of paper fanned out from a corner, each casting a soft shadow on the next.
            let left = dice.flip(), top = dice.flip(), a = dice.roll(0, turn), b = dice.roll(0, turn)
            let slow = dice.roll(3.4, 5.3), quick = dice.roll(6.8, 9.9), diagonal = simd_length(size)
            return { uv in
                let p = V2(left ? uv.x : 1 - uv.x, top ? uv.y : 1 - uv.y) * size
                let along = (p.x - p.y) / diagonal, across = (p.x + p.y) / diagonal
                var color = c.4
                for i in 0..<6 {
                    let t = Float(i) / 5
                    let edge = 1.18 - 0.98 * t + 0.085 * sinf(along * slow + a + t * 1.7) + 0.035 * sinf(along * quick + b + t * 2.6)
                    let d = edge - across
                    if d < 0 { color.x -= (0.05 + 0.10 * t) * expf(d * 13); continue }
                    color = mix(ramp(c, 0.92 - 0.80 * t), ramp(c, 0.74 - 0.80 * t), smooth(0, 0.45, d))
                    color.x += 0.05 * expf(-d * 34)
                }
                return color
            }

        case .contour:
            let q0 = dice.roll(0, turn), q1 = dice.roll(0, turn), q2 = dice.roll(0, turn), q3 = dice.roll(0, turn), q4 = dice.roll(0, turn)
            func height(_ p: V2) -> Float {
                sinf(p.x * 2.1 + q0 + 0.9 * sinf(p.y * 1.7 + q1)) + 0.8 * sinf(p.y * 2.6 + q2 + 0.8 * sinf(p.x * 1.9 + q3)) + 0.35 * sinf((p.x + p.y) * 4.1 + q4)
            }
            let e: Float = 0.002, lines: Float = 4.2
            return { uv in
                let p = uv * size, h = height(p), slope = V2(height(p + V2(e, 0)) - h, height(p + V2(0, e)) - h) / e
                // How far the nearest line is, so all of them are equally thick on steep ground and flat.
                let k = h * lines, d = abs(k - k.rounded()) / max(0.001, lines * simd_length(slope))
                let ground = mix(light ? c.3 : c.0, c.1, smooth(0, 1.25, (p.x + p.y) / (size.x + size.y) + 0.08 * h))
                return mix(ground, light ? c.0 : c.2, (1 - smooth(0.0016, 0.0042, d)) * (light ? 0.55 : 0.75))
            }

        case .dots:
            // A halftone: the dots swell towards a light just off the edge.
            let lamp = V2(dice.roll(0.15, 0.85), dice.flip() ? 0.02 : 0.98) * size, a = dice.roll(0, turn), step: Float = 0.034, r: Float = 0.70710678
            return { uv in
                let q = uv * size / step, turned = V2(r * (q.x - q.y), r * (q.x + q.y))
                let cell = V2(turned.x.rounded(), turned.y.rounded()), at = V2(r * (cell.x + cell.y), r * (cell.y - cell.x)) * step
                let d = simd_distance(at, lamp) / long + 0.05 * sinf(at.x * 5 + a)
                let dot = 0.07 + 0.50 * smooth(0.95, 0.05, d)
                let ground = mix(light ? c.4 : c.0, light ? c.3 : c.1, smooth(0, 1, uv.y * 0.6 + uv.x * 0.4))
                let ink = mix(light ? c.1 : c.2, light ? c.0 : c.3, smooth(0.7, 0.1, d))
                return mix(ground, ink, 1 - smooth(dot - 0.05, dot + 0.05, simd_distance(turned, cell)))
            }

        case .grid:
            let lamp = V2(dice.roll(0.2, 0.8), dice.flip() ? -0.10 : 1.10) * size, step: Float = 0.085
            return { uv in
                // Counted from the middle, so both edges cut the squares the same.
                let q = (uv - 0.5) * size / step, dx = abs(q.x - q.x.rounded()) * step, dy = abs(q.y - q.y.rounded()) * step
                let line = 1 - smooth(0.0010, 0.0030, min(dx, dy)), d = simd_distance(uv * size, lamp) / long, glow = expf(-d * d * 3.4)
                let ground = mix(light ? c.3 : c.0, light ? c.4 : c.2, glow * (light ? 1 : 0.72))
                return mix(ground, light ? c.0 : c.3, line * (light ? 0.50 : 0.14 + 0.22 * glow))
            }
        }
    }
}

// MARK: - Photos

/// Pictures of your own behind a screenshot. Each is copied in, so a saved look keeps working when the original moves.
enum PhotoBackdrop {
    /// Where the copies are kept. The iPhone editor doesn't offer photos.
#if os(macOS)
    static var folder: URL? = Paths.dir.appendingPathComponent("backgrounds", isDirectory: true)
#else
    static var folder: URL?
#endif
    /// How many are kept, not counting ones a saved look uses.
    static let keep = 8

    private static let cache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    static func url(_ name: String) -> URL? {
        // The name comes from a stored style: only ever a file right in the folder.
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { return nil }
        return folder?.appendingPathComponent(name)
    }

    /// The photo, no longer than `side`, as blurred as `soft` says.
    static func image(_ name: String, side: CGFloat, soft: CGFloat = 0) -> CGImage? {
        guard side.isFinite, side >= 1, let url = url(name) else { return nil }
        let blur = Int((min(1, max(0, soft)) * 100).rounded())
        // In a few sizes, so dragging a slider doesn't decode one for every pixel of difference. A blur needs no detail.
        let size = [240, 1200, 4096].first { CGFloat($0) >= (blur > 8 ? min(side, 1200) : side) } ?? 4096
        let key = "\(name) \(size) \(blur)" as NSString
        if let image = cache.object(forKey: key) { return image }
        var made: CGImage?
        if blur > 0 {
            guard let sharp = self.image(name, side: CGFloat(size)) else { return nil }
            let whole = CIImage(cgImage: sharp), sigma = CGFloat(max(sharp.width, sharp.height)) * 0.05 * CGFloat(blur) / 100
            made = PolishRenderer.ci.createCGImage(whole.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: whole.extent), from: whole.extent)
        } else {
            made = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { thumbnail($0, side: size) }
        }
        if let made { cache.setObject(made, forKey: key, cost: made.bytesPerRow * made.height) }
        return made
    }

    private static func thumbnail(_ source: CGImageSource, side: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side, kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// Copies a picture in and returns its name, or nil when it isn't one. The copy has no location or camera details.
    static func add(_ url: URL, keeping used: Set<String> = []) -> String? {
        guard let folder, let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = thumbnail(source, side: 4096) else { return nil }
        let name = UUID().uuidString + ".heic", file = folder.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let out = CGImageDestinationCreateWithURL(file as CFURL, UTType.heic.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { return nil }
        for old in recent.dropFirst(keep) where !used.contains(old) { remove(old) }
        return name
    }

    /// Newest first.
    static var recent: [String] {
        guard let folder, let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles) else { return [] }
        let dated = files.filter { $0.pathExtension == "heic" }.map { ($0.lastPathComponent, (try? $0.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast) }
        return dated.sorted { $0.1 > $1.1 }.map(\.0)
    }

    static func remove(_ name: String) {
        guard let url = url(name) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
