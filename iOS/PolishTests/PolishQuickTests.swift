import ImageIO
import XCTest
@testable import ClipBubble

final class PolishQuickTests: XCTestCase {
    func testQuickPolishUsesTheSavedStyleAndResolution() async throws {
        let settings = try isolatedPolishPreferences()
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

    func testStagedImagesUseSafeNamesAndCleanUp() throws {
        XCTAssertEqual(PolishStagedImage.leaf("../../etc/passwd"), "passwd")
        XCTAssertEqual(PolishStagedImage.leaf(""), "Screenshot")
        XCTAssertEqual(PolishStagedImage.leaf(".."), "Screenshot")
        XCTAssertEqual(PolishStagedImage.leaf("..."), "Screenshot")
        XCTAssertEqual(PolishStagedImage.leaf("IMG_0001.HEIC"), "IMG_0001.HEIC")
        let long = PolishStagedImage.leaf(String(repeating: "é", count: 300) + ".png")
        XCTAssertLessThanOrEqual(long.utf8.count, Int(NAME_MAX))
        XCTAssertTrue(long.hasSuffix("é.png"))

        var staged: PolishStagedImage? = try PolishStagedImage(filename: "Shot.png")
        let folder = try XCTUnwrap(staged?.url.deletingLastPathComponent())
        XCTAssertEqual(folder.deletingLastPathComponent().standardizedFileURL, PolishStagedImage.root.standardizedFileURL)
        try Data([1, 2, 3]).write(to: try XCTUnwrap(staged?.url))
        staged = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testAbandonedStagingFoldersAreSwept() throws {
        let fm = FileManager.default
        let old = PolishStagedImage.root.appendingPathComponent("Abandoned-" + UUID().uuidString, isDirectory: true)
        let fresh = PolishStagedImage.root.appendingPathComponent("Open-" + UUID().uuidString, isDirectory: true)
        for folder in [old, fresh] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { for folder in [old, fresh] { try? fm.removeItem(at: folder) } }
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -2 * PolishStagedImage.abandonedAfter)],
                             ofItemAtPath: old.path)
        PolishStagedImage.sweep()
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        XCTAssertTrue(fm.fileExists(atPath: fresh.path))
    }
}
