import XCTest
@testable import ClipBubble

extension XCTestCase {
    func isolatedPolishPreferences() throws -> PolishPreferences {
        let suite = "PolishTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return PolishPreferences(defaults: defaults)
    }
}

final class PolishStyleTests: XCTestCase {
    @MainActor
    func testPresetsAndStyleSurviveANewEditor() throws {
        let key = "PolishStyleTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let preferences = PolishPreferences(defaults: defaults)
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let first = PolishSession(input: input, preferences: preferences)
        XCTAssertEqual(first.doc.style, PolishPreset.gradient.style)

        let window = try XCTUnwrap(PolishPreset.builtIn.first { $0.name == "Window" })
        first.applyPreset(window)
        first.applyStyle(\.background, .blurred)
        first.savePreset(named: "  Blurred window  ")
        first.retina = false

        let second = PolishSession(input: input, preferences: preferences)
        XCTAssertEqual(second.doc.style.background, .blurred)
        XCTAssertEqual(second.savedPresets.map(\.name), ["Blurred window"])
        XCTAssertFalse(second.retina)
        XCTAssertEqual(PolishRenderer.exportScale(for: second.doc.style, retina: second.retina), 0.5)
        second.applyStyle(\.size, .x)
        XCTAssertEqual(PolishRenderer.exportScale(for: second.doc.style, retina: second.retina), 1)
        second.undo()
        XCTAssertEqual(preferences.lastStyle, first.doc.style)
        second.savePreset(named: "window")
        XCTAssertEqual(second.savedPresets.count, 1)
        second.removePreset(try XCTUnwrap(second.savedPresets.first))
        XCTAssertTrue(preferences.savedPresets.isEmpty)

        let beforeDrag = second.doc
        second.applyStyle(\.padding, 0.11, commit: false)
        second.applyStyle(\.padding, 0.12, commit: false)
        XCTAssertEqual(preferences.lastStyle, beforeDrag.style)
        second.commit(beforeDrag)
        XCTAssertEqual(preferences.lastStyle.padding, 0.12)
        second.undo()
        XCTAssertEqual(second.doc, beforeDrag)
    }
}
