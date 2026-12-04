import SwiftUI
import UIKit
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

/// The mascot's shading, worked out from its base color: lighter toward the sky highlight, cooler and deeper toward
/// the periwinkle edge, and the base itself untouched.
final class MascotToneTests: XCTestCase {
    private func rgb(_ color: UIColor) -> (CGFloat, CGFloat, CGFloat) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(color.getRed(&r, green: &g, blue: &b, alpha: &a))
        return (r, g, b)
    }

    func testMixingMovesPartWayAndClamps() {
        let black = UIColor(red: 0, green: 0, blue: 0, alpha: 1), white = UIColor(red: 1, green: 1, blue: 1, alpha: 1)
        let half = rgb(black.mixed(with: white, by: 0.5))
        XCTAssertEqual(half.0, 0.5, accuracy: 0.001)
        XCTAssertEqual(half.2, 0.5, accuracy: 0.001)
        XCTAssertEqual(rgb(black.mixed(with: white, by: 2)).1, 1, accuracy: 0.001)
        XCTAssertEqual(rgb(black.mixed(with: white, by: -1)).1, 0, accuracy: 0.001)
    }

    func testToneLightsAndShadesTheBubble() {
        let base = UIColor(hex: 0x8EC5FF)
        let tone = Mascot.Tone(Color(uiColor: base))
        let (br, bg, bb) = rgb(base)
        let lit = rgb(UIColor(tone.lit)), shade = rgb(UIColor(tone.shade))
        let luminance = { (c: (CGFloat, CGFloat, CGFloat)) in 0.2126 * c.0 + 0.7152 * c.1 + 0.0722 * c.2 }
        XCTAssertGreaterThan(luminance(lit), luminance((br, bg, bb)), "the highlight is lighter than the body")
        XCTAssertLessThan(luminance(shade), luminance((br, bg, bb)), "the edge is deeper than the body")
        // Periwinkle: the shade keeps blue dominant and leans away from green, toward violet.
        XCTAssertGreaterThan(shade.2, shade.0)
        XCTAssertLessThan(shade.1 - shade.0, bg - br)
    }
}

