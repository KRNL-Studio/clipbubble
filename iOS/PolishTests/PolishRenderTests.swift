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
}
