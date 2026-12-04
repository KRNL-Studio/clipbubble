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

    func testPreferencesCleanWhatTheyReadBack() throws {
        let preferences = try isolatedPolishPreferences()
        var wild = PolishStyle(background: .gradient(99), padding: 1e9, radius: -4, shadow: 7, frame: .dark, size: .square)
        let stored = [
            PolishPreset(name: "  Launch ", style: wild),
            PolishPreset(name: "launch", style: PolishPreset.gradient.style),
            PolishPreset(name: "Window", style: wild),
            PolishPreset(name: "   ", style: wild),
            PolishPreset(name: "Notes\nsecond line", style: PolishPreset.gradient.style)
        ]
        preferences.defaults.set(try JSONEncoder().encode(stored), forKey: "polish.presets")
        XCTAssertEqual(preferences.savedPresets.map(\.name), ["launch", "Notes"])
        XCTAssertEqual(preferences.savedPresets.first?.style, PolishPreset.gradient.style)

        preferences.defaults.set(try JSONEncoder().encode(wild), forKey: "polish.last")
        let style = preferences.lastStyle
        XCTAssertEqual(style.background, .gradient(Gradients.all.count - 1))
        XCTAssertEqual(style.padding, 0.5)
        XCTAssertEqual(style.radius, 0)
        XCTAssertEqual(style.shadow, 1)
        XCTAssertEqual(style.frame, .dark)
        XCTAssertEqual(style.size, .square)
        // A sane style is left exactly as it was.
        wild = PolishPreset.builtIn[3].style
        XCTAssertEqual(wild.sanitized, wild)

        var ink = PolishInk()
        ink.width = 1e6
        ink.size = -1
        ink.color = RGBA(2, -1, 0.5, 3)
        preferences.defaults.set(try JSONEncoder().encode(ink), forKey: "polish.ink")
        XCTAssertEqual(preferences.ink.width, 64)
        XCTAssertEqual(preferences.ink.size, 2)
        XCTAssertEqual(preferences.ink.color, RGBA(1, 0, 0.5, 1))

        let long = String(repeating: "é", count: 80)
        XCTAssertEqual(PolishPreferences.presetName(long)?.count, PolishPreferences.maxPresetNameLength)
        XCTAssertNil(PolishPreferences.presetName(" none "))
    }

    @MainActor
    func testSavedPresetsAreCapped() throws {
        let preferences = try isolatedPolishPreferences()
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let session = PolishSession(input: input, preferences: preferences)
        let count = PolishPreferences.maxSavedPresets + 5
        for index in 1...count { session.savePreset(named: "Preset \(index)") }
        XCTAssertEqual(session.savedPresets.count, PolishPreferences.maxSavedPresets)
        XCTAssertEqual(session.savedPresets.last?.name, "Preset \(count)")
        XCTAssertEqual(session.savedPresets.first?.name, "Preset 6")
        XCTAssertEqual(preferences.savedPresets, session.savedPresets)
        // Saving over a name, in any case, replaces it and moves it to the end.
        session.savePreset(named: "PRESET 6")
        XCTAssertEqual(session.savedPresets.last?.name, "PRESET 6")
        XCTAssertEqual(session.savedPresets.count, PolishPreferences.maxSavedPresets)
        session.removePreset(PolishPreset(name: "preset 6", style: PolishPreset.gradient.style))
        XCTAssertFalse(session.savedPresets.contains { $0.name.lowercased() == "preset 6" })
    }
}
