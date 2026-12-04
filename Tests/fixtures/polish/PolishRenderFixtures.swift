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

        var annotations = PolishDoc(source: url, size: size, style: PolishPreset.builtIn[3].style)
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
        for (index, mode) in Mark.Redaction.allCases.enumerated() {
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
}
