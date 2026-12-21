import SwiftUI

/// Press. The paperclip continues past the edge of a 120-unit print.
enum PressArtwork {
    static let side: CGFloat = 120
    static let orange = Color(.sRGB, red: 1, green: 80 / 255, blue: 16 / 255)
    static let black = Color(.sRGB, red: 22 / 255, green: 20 / 255, blue: 17 / 255)
    static let angle = CGFloat.pi * 31 / 180
    static let center = CGPoint(x: 69, y: 53)
    static let bend: CGFloat = 33
    static let tip: CGFloat = 8
    static let weight: CGFloat = 9.25

    // A solid cut for the search field, menu-sized art and low-resolution displays.
    static let solid: CGPath = {
        let spine = CGMutablePath()
        spine.move(to: CGPoint(x: -bend, y: side))
        spine.addLine(to: CGPoint(x: -bend, y: 0))
        spine.addArc(center: .zero, radius: bend, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
        spine.addLine(to: CGPoint(x: bend, y: side))
        spine.move(to: CGPoint(x: 0, y: side))
        spine.addLine(to: CGPoint(x: 0, y: tip))
        let turn = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: angle)
        return spine.copy(strokingWithWidth: 2 * weight, lineCap: .round, lineJoin: .round,
                          miterLimit: 1, transform: turn)
    }()

    /// A 45-degree screen. Dot size follows the distance to the two wire segments.
    /// Generate it once. The icon builder and the floating bubble use the same master.
    static let dots: [CGRect] = {
        let pitch: CGFloat = 2.63, step = pitch / sqrt(2)
        let cosine = cos(angle), sine = sin(angle)
        let limit = Int(ceil((side + pitch) / step))
        var cells = [CGRect]()
        for column in -2...limit {
            for row in -2...limit where (column + row).isMultiple(of: 2) {
                let x = CGFloat(column) * step, y = CGFloat(row) * step
                let dx = x - center.x + 1.4, dy = y - center.y - 1
                let u = cosine * dx + sine * dy, v = cosine * dy - sine * dx
                let arch = abs(hypot(u, min(0, v)) - bend)
                let wire = hypot(u, min(0, v - tip))
                let distance = (min(arch, wire) - weight) / 7.6
                let q = max(0, min(1, (1 - distance) / 2))
                let fringe = 0.225 * (1 - q) * max(0, 1 - distance / 2.4)
                let grain = sin(CGFloat(column * 71 + row) * 23.46) * 0.025
                let radius = pitch * (0.742 * q * q * (3 - 2 * q) + fringe + grain)
                guard radius >= 0.08 else { continue }
                cells.append(CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
            }
        }
        return cells
    }()

    static let screen: CGPath = {
        let p = CGMutablePath()
        for dot in dots { p.addEllipse(in: dot) }
        return p.copy()!
    }()

    static func artwork(pixels: CGFloat) -> CGPath {
        pixels >= 72 ? screen : solid
    }

    private static let lock = NSLock()
    private static var prints: [Int: CGImage] = [:]

    /// The ink alone. Filling two thousand overlapping dots takes longer than a frame, so each size is drawn once and
    /// kept: the floating tile redraws whenever it's hovered, pressed or catches a copy.
    static func ink(pixels: Int, light: Bool) -> CGImage? {
        lock.withLock {
            let key = pixels * 2 + (light ? 1 : 0)
            if let hit = prints[key] { return hit }
            guard pixels > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            let factor = CGFloat(pixels) / side
            context.translateBy(x: 0, y: CGFloat(pixels))
            context.scaleBy(x: factor, y: -factor)
            context.addPath(artwork(pixels: CGFloat(pixels)))
            context.setFillColor(light ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
                                       : CGColor(srgbRed: 22 / 255, green: 20 / 255, blue: 17 / 255, alpha: 1))
            context.fillPath()
            let image = context.makeImage()
            prints[key] = image
            return image
        }
    }
}

struct ClipMark: View {
    @Environment(\.displayScale) private var scale
    var size: CGFloat
    var tint: Color?
    var lightInk = false

    var body: some View {
        let substrate = tint ?? PressArtwork.orange
        let tile = RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
        Group {
            if let ink = PressArtwork.ink(pixels: Int((size * scale).rounded()), light: lightInk) {
                Image(decorative: ink, scale: scale).resizable()
            }
        }
        .frame(width: size, height: size)
        .background(substrate)
        .clipShape(tile)
        .accessibilityHidden(true)
    }
}
