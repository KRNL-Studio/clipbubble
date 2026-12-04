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
            compare(try pixels(actual), try pixels(reference), width: actual.width, height: actual.height, fixture: fixture)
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

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height,
                                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                                    | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return bytes
    }

    private struct Difference {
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
    }

    private func delta(_ first: [UInt8], _ i: Int, _ second: [UInt8], _ j: Int) -> Int {
        max(abs(Int(first[i]) - Int(second[j])),
            abs(Int(first[i + 1]) - Int(second[j + 1])),
            abs(Int(first[i + 2]) - Int(second[j + 2])),
            abs(Int(first[i + 3]) - Int(second[j + 3])))
    }

    private func compare(_ actual: [UInt8], _ reference: [UInt8], width: Int, height: Int,
                         fixture: PolishRenderFixtures.Fixture) {
        var geometryPeak = 0
        var text = [Difference](repeating: Difference(), count: fixture.textRegions.count)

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
                    text[label].add(max(forward, reverse))
                } else {
                    geometryPeak = max(geometryPeak, error)
                }
            }
        }

        // Every non-text pixel must match within four 8-bit levels, including Core Image's filters.
        XCTAssertLessThanOrEqual(geometryPeak, 4, "\(fixture.name) geometry")
        // Compare each label separately so one missing label cannot average out across the canvas.
        for (index, result) in text.enumerated() {
            XCTAssertGreaterThan(result.pixels, 0, "\(fixture.name) label \(index)")
            XCTAssertLessThanOrEqual(result.mean, 6, "\(fixture.name) label \(index) mean channel difference")
            XCTAssertLessThanOrEqual(result.outlierFraction, 0.075, "\(fixture.name) label \(index) unmatched coverage")
        }
    }
}
