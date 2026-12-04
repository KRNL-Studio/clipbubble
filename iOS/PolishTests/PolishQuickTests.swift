import ImageIO
import XCTest
@testable import ClipBubble

final class PolishQuickTests: XCTestCase {
    func testQuickPolishUsesTheSavedStyleAndResolution() async throws {
        let key = "PolishQuickTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let settings = PolishPreferences(defaults: defaults)
        settings.lastStyle = PolishStyle(background: .solid(.white), padding: 0.1, radius: 0, shadow: 0, size: .square)
        settings.retina = false
        let original = PolishRenderFixtures.source()
        let input = try PolishStagedImage(filename: "Screenshot.png")
        try XCTUnwrap(PolishRenderer.png(original)).write(to: input.url)

        let output = await PolishQuickRender.png(input.url, using: settings)
        let png = try XCTUnwrap(output)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 252)
        XCTAssertEqual(image.height, 252)
    }
}
