import CoreGraphics
import Foundation
#if os(iOS)
@testable import ClipBubble
#endif

enum PolishRenderFixtures {
    struct Fixture {
        var name: String
        var doc: PolishDoc
        var textRegions: [CGRect] = []
    }

    static func source() -> CGImage {
        let context = CGContext(data: nil, width: 420, height: 280, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: 280)
        context.scaleBy(x: 1, y: -1)
        for (index, color) in [0x253752, 0x3D5473, 0x5B708D, 0x324663].enumerated() {
            context.setFillColor(RGBA(hex: UInt32(color)).cg)
            context.fill(CGRect(x: 0, y: index * 70, width: 420, height: 70))
        }
        for x in stride(from: 12, to: 420, by: 16) {
            context.setFillColor(RGBA.white.alpha(0.12).cg)
            context.fill(CGRect(x: x, y: 18, width: 5, height: 244))
        }
        return context.makeImage()!
    }

    static func cases() -> [Fixture] {
        let size = CGSize(width: 420, height: 280)
        let url = URL(fileURLWithPath: "/polish-fixture.png")
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        func mark(_ kind: Mark.Kind, _ points: [CGPoint], _ hex: UInt32) -> Mark {
            var result = Mark(kind, points)
            result.color = RGBA(hex: hex)
            return result
        }

        var arrow = mark(.arrow, [point(25, 103), point(132, 103), point(80, 70)], 0xFF5F57)
        arrow.doubleHead = true
        var box = mark(.rect, [point(155, 71), point(228, 114)], 0x39E6B1)
        box.fill = .both
        box.rotation = .pi / 8
        var ellipse = mark(.ellipse, [point(259, 68), point(306, 116)], 0x8EAAFF)
        ellipse.fill = .fill
        var text = mark(.text, [point(27, 25)], 0xFFE08B)
        text.size = 25
        text.text = "Jump here"
        text.pill = true
        var rotatedText = mark(.text, [point(268, 233)], 0xFFFFFF)
        rotatedText.size = 23
        rotatedText.text = "Ag 2"
        rotatedText.rotation = -.pi / 9
        var step = mark(.step, [point(365, 87)], 0xFA893A)
        step.size = 46
        step.number = 12
        var measure = mark(.measure, [point(185, 168), point(369, 183)], 0xC87CFF)
        measure.size = 32

        var annotations = PolishDoc(source: url, size: size, style: PolishStyle(background: .gradient(2), padding: 0.08, radius: 0.02, shadow: 0.6, frame: .light))
        annotations.marks = [
            mark(.highlight, [point(16, 18), point(148, 120)], 0),
            arrow, box, ellipse, text, rotatedText, step, measure,
            mark(.line, [point(25, 156), point(149, 168)], 0xFFD534),
            mark(.pen, [point(28, 225), point(48, 202), point(72, 239), point(96, 214), point(141, 229)], 0x5AD8FF)
        ]
        let layout = PolishLayout(doc: annotations)
        let textRegions = [
            CGRect(x: 24, y: 20, width: 146, height: 50),
            CGRect(x: 253, y: 219, width: 87, height: 54),
            CGRect(x: 345, y: 68, width: 40, height: 38),
            CGRect(x: 186, y: 138, width: 182, height: 35)
        ].map { $0.offsetBy(dx: layout.image.minX, dy: layout.image.minY) }

        var privacy = PolishDoc(source: url, size: size,
                                style: PolishStyle(background: .blurred, padding: 0.16, radius: 0.045,
                                                   shadow: 0.6, frame: .dark, size: .x))
        privacy.crop = CGRect(x: 9, y: 12, width: 395, height: 251)
        // Preserve the three original columns of the reference PNG.
        for (index, mode) in [Mark.Redaction.pixelate, .blur, .solid].enumerated() {
            let x = CGFloat(24 + index * 123)
            var mask = mark(.redact, [point(x, 49), point(x + 114, 226)], 0x101820)
            mask.redaction = mode
            privacy.marks.append(mask)
        }
        var overlappingSolid = mark(.redact, [point(91, 109), point(182, 157)], 0xF3B036)
        overlappingSolid.redaction = .solid
        privacy.marks.append(overlappingSolid)

        return [
            Fixture(name: "annotations-gradient", doc: annotations, textRegions: textRegions),
            Fixture(name: "privacy-blurred-x", doc: privacy)
        ]
    }

    private static func pixels(_ image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                                   | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }

    struct LabelDifference {
        var pixels = 0
        var total = 0
        var over24 = 0

        mutating func add(_ delta: Int) {
            pixels += 1
            total += delta
            if delta > 24 { over24 += 1 }
        }

        var mean: Double { Double(total) / Double(pixels) }
        var outlierFraction: Double { Double(over24) / Double(pixels) }
        var matches: Bool { pixels > 0 && mean <= 6 && outlierFraction <= 0.075 }
    }

    private static func delta(_ first: [UInt8], _ i: Int, _ second: [UInt8], _ j: Int) -> Int {
        max(abs(Int(first[i]) - Int(second[j])),
            abs(Int(first[i + 1]) - Int(second[j + 1])),
            abs(Int(first[i + 2]) - Int(second[j + 2])),
            abs(Int(first[i + 3]) - Int(second[j + 3])))
    }

    struct Comparison {
        var geometryPeak = 0
        var labels: [LabelDifference]
        // Every non-text pixel must match within four 8-bit levels, including Core Image's filters.
        var geometryMatches: Bool { geometryPeak <= 4 }
    }

    static func compare(_ actualImage: CGImage, _ referenceImage: CGImage, fixture: Fixture) -> Comparison? {
        let width = actualImage.width, height = actualImage.height
        guard width == referenceImage.width, height == referenceImage.height,
              let actual = pixels(actualImage), let reference = pixels(referenceImage) else { return nil }
        var result = Comparison(labels: Array(repeating: LabelDifference(), count: fixture.textRegions.count))

        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let error = delta(actual, offset, reference, offset)
                if let label = fixture.textRegions.firstIndex(where: { $0.contains(CGPoint(x: x, y: y)) }) {
                    // UIKit and AppKit round font metrics and antialias glyph edges differently.
                    var forward = error, reverse = error
                    for row in max(0, y - 1)...min(height - 1, y + 1) {
                        for column in max(0, x - 1)...min(width - 1, x + 1) {
                            let neighbor = (row * width + column) * 4
                            forward = min(forward, delta(actual, offset, reference, neighbor))
                            reverse = min(reverse, delta(reference, offset, actual, neighbor))
                        }
                    }
                    result.labels[label].add(max(forward, reverse))
                } else {
                    result.geometryPeak = max(result.geometryPeak, error)
                }
            }
        }

        return result
    }
}
