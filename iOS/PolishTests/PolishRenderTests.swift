import CoreGraphics
import UIKit
import XCTest
@testable import ClipBubble

final class PolishRenderTests: XCTestCase {
    func testMacRenderParity() throws {
        let source = PolishRenderFixtures.source()
        for fixture in PolishRenderFixtures.cases() {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: fixture.name, withExtension: "png"))
            let reference = try XCTUnwrap(PolishRenderer.load(url))
            let actual = try XCTUnwrap(PolishRenderer.render(fixture.doc, source: source))
            let size = CGSize(width: reference.width, height: reference.height)
            let actualSize = CGSize(width: actual.width, height: actual.height)
            XCTAssertEqual(actualSize, size, fixture.name)
            guard actualSize == size else { continue }
            if fixture.doc.style.size == .x {
                XCTAssertEqual(actualSize, CGSize(width: 1600, height: 900))
            }
            let comparison = try XCTUnwrap(PolishRenderFixtures.compare(actual, reference, fixture: fixture), fixture.name)
            XCTAssertTrue(comparison.geometryMatches, "\(fixture.name) geometry channel difference \(comparison.geometryPeak)")
            for (index, label) in comparison.labels.enumerated() {
                XCTAssertTrue(label.matches, "\(fixture.name) label \(index) mean channel difference \(label.mean), unmatched coverage \(label.outlierFraction)")
            }
        }
    }

    func testUIColorComponentsAndAlpha() {
        let color = RGBA(hex: 0x5AD8FF, alpha: 0.42)
        let roundTrip = RGBA(color.ui)
        XCTAssertEqual(roundTrip.r, color.r, accuracy: 0.0001)
        XCTAssertEqual(roundTrip.g, color.g, accuracy: 0.0001)
        XCTAssertEqual(roundTrip.b, color.b, accuracy: 0.0001)
        XCTAssertEqual(roundTrip.a, color.a, accuracy: 0.0001)
        let gray = RGBA(UIColor(white: 0.25, alpha: 0.5))
        XCTAssertEqual(gray.r, gray.g, accuracy: 0.0001)
        XCTAssertEqual(gray.g, gray.b, accuracy: 0.0001)
        XCTAssertEqual(gray.a, 0.5, accuracy: 0.0001)
    }

    func testBlurredFillOnlyRendersWhatLandsOnTheCanvas() throws {
        // A wide screenshot on a tall canvas: the fill is scaled to cover the height, so most of it hangs off the sides.
        let scaled = CGSize(width: 4336.4, height: 2000), canvas = CGSize(width: 1125, height: 2000)
        let region = PolishRenderer.blurredRegion(scaled: scaled, canvas: canvas)
        XCTAssertLessThanOrEqual(region.width, canvas.width + 6)
        XCTAssertLessThanOrEqual(region.height, canvas.height + 6)
        let placed = PolishRenderer.blurredPlacement(region, scaled: scaled, canvas: canvas)
        XCTAssertLessThanOrEqual(placed.minX, 0)
        XCTAssertLessThanOrEqual(placed.minY, 0)
        XCTAssertGreaterThanOrEqual(placed.maxX, canvas.width)
        XCTAssertGreaterThanOrEqual(placed.maxY, canvas.height)
        XCTAssertEqual(placed.size, region.size)

        var doc = PolishDoc(source: URL(fileURLWithPath: "/fixture.png"), size: CGSize(width: 420, height: 280),
                            style: PolishStyle(background: .blurred, padding: 0.1, radius: 0.02, shadow: 0.5, size: .tall))
        doc.crop = CGRect(x: 0, y: 100, width: 420, height: 60)
        let image = try XCTUnwrap(PolishRenderer.render(doc, source: PolishRenderFixtures.source()))
        XCTAssertEqual(CGSize(width: image.width, height: image.height), PolishLayout(doc: doc).canvas)
        // The corners are filled by the blur, not left clear.
        let corner = try XCTUnwrap(Self.pixel(image, x: 1, y: 1))
        XCTAssertEqual(corner.a, 255)
    }

    func testFractionalCropKeepsPixelsUnderTheirMarks() throws {
        // Black on the left half, white from column 50.
        let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 50, height: 10))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 50, y: 0, width: 50, height: 10))
        let source = try XCTUnwrap(context.makeImage())
        var doc = PolishDoc(source: URL(fileURLWithPath: "/edge.png"), size: CGSize(width: 100, height: 10), style: .plain)
        doc.crop = CGRect(x: 0.5, y: 0, width: 59, height: 10)
        let image = try XCTUnwrap(PolishRenderer.render(doc, source: source, scale: 10))
        let layout = PolishLayout(doc: doc, scale: 10)
        XCTAssertEqual(image.width, Int(layout.canvas.width))
        // The edge belongs where a mark at source x 50 would be drawn: 495 on the canvas.
        let edge = layout.toCanvas(CGPoint(x: 50, y: 5), crop: doc.crop).x
        XCTAssertEqual(edge, 495, accuracy: 0.001)
        let before = try XCTUnwrap(Self.pixel(image, x: Int(edge) - 3, y: 50))
        let after = try XCTUnwrap(Self.pixel(image, x: Int(edge) + 3, y: 50))
        XCTAssertLessThan(before.r, 128)
        XCTAssertGreaterThan(after.r, 128)
    }

    func testPaintedBackgroundsCountTowardsTheActionsMemory() {
        func painting(_ size: CGSize) -> (bytes: Double, canvas: Double) {
            var doc = PolishDoc(source: URL(fileURLWithPath: "/phone.png"), size: size, style: PolishPreset.match.style)
            let painted = PolishActionMemory.exportEstimate(doc, size: size, scale: 1), canvas = PolishLayout(doc: doc).canvas
            doc.style.background = .solid(.white)
            return (painted - PolishActionMemory.exportEstimate(doc, size: size, scale: 1), Double(canvas.width * canvas.height * 4))
        }
        let small = painting(CGSize(width: 1000, height: 1400)), tall = painting(CGSize(width: 1290, height: 5600))
        XCTAssertEqual(small.bytes, small.canvas, accuracy: 16)
        XCTAssertGreaterThan(tall.bytes, 0)
        XCTAssertLessThan(tall.bytes, tall.canvas / 2, "a big one is painted smaller and scaled up")
    }

    func testActionExportShrinksToFitItsMemory() {
        var doc = PolishDoc(source: URL(fileURLWithPath: "/big.png"), size: CGSize(width: 4000, height: 3000), style: .plain)
        doc.style.background = .solid(.white)
        doc.style.padding = 0.1
        let size = CGSize(width: 4000, height: 3000)
        let full = PolishActionMemory.exportEstimate(doc, size: size, scale: 1)
        XCTAssertEqual(PolishActionMemory.exportScale(for: doc, size: size, retina: true, budget: full * 2), 1)
        let reduced = PolishActionMemory.exportEstimate(doc, size: size, scale: 0.8)
        XCTAssertLessThan(reduced, full)
        let budget = reduced + 8 * 1024 * 1024 + 1
        XCTAssertEqual(PolishActionMemory.exportScale(for: doc, size: size, retina: true, budget: budget), 0.8)
        XCTAssertNil(PolishActionMemory.exportScale(for: doc, size: size, retina: true, budget: 1024 * 1024))
        // A fixed output size isn't shrunk below the size it promises.
        doc.style.size = .x
        let social = PolishActionMemory.exportEstimate(doc, size: size, scale: 1)
        XCTAssertNil(PolishActionMemory.exportScale(for: doc, size: size, retina: true, budget: social))
        XCTAssertEqual(PolishActionMemory.exportScale(for: doc, size: size, retina: true, budget: social * 2), 1)
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int)? {
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // Top-left origin: move the wanted pixel onto the one-pixel context.
            context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            return true
        }
        return drawn ? (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]), Int(bytes[3])) : nil
    }
}
