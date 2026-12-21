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
    func testDismissingStyleRestoresFullCanvasBeforeInsetUpdates() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
        let canvas = PolishCanvasView(session: session)
        canvas.bounds = CGRect(x: 0, y: 0, width: 402, height: 780)
        canvas.showsStylePreview = true
        canvas.bottomInset = 426
        XCTAssertEqual(canvas.stage.height, 354)
        canvas.bounds.size.height = 554
        canvas.showsStylePreview = false
        XCTAssertEqual(canvas.stage, canvas.bounds)
        canvas.bottomInset = 0
        XCTAssertEqual(canvas.stage, canvas.bounds)
    }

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
        XCTAssertEqual(first.doc.style, PolishPreset.match.style)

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

    @MainActor
    func testBackgroundsKeepTheirColorsAndUndoAsOneStep() throws {
        let preferences = try isolatedPolishPreferences()
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let session = PolishSession(input: input, preferences: preferences)
        session.applyPreset(try XCTUnwrap(PolishPreset.builtIn.first))
        XCTAssertTrue(session.doc.style.isPlain)

        session.choose(.scene(.silk))
        XCTAssertGreaterThan(session.doc.style.padding, 0, "a background on a bare picture makes room to be seen")
        session.choose(.set("Moss"))
        session.shuffle()
        XCTAssertEqual(session.doc.style.background, .scene(Backdrop(.silk, .set("Moss"), seed: 1)))
        XCTAssertEqual(preferences.lastStyle, session.doc.style)
        session.undo()
        XCTAssertEqual(session.doc.style.background, .scene(Backdrop(.silk, .set("Moss"))))

        session.choose(PolishStyle.Ground.none)
        XCTAssertTrue(session.doc.style.isPlain)
        session.choose(.scene(.dots))
        XCTAssertEqual(session.tint, .set("Moss"), "the colors are remembered")

        // Dragging through the color picker is one step.
        let before = session.doc
        session.choose(.custom(RGBA(1, 0, 0)), commit: false)
        session.choose(.custom(RGBA(0, 1, 0)), commit: false)
        session.commit(before)
        session.undo()
        XCTAssertEqual(session.doc, before)
    }

    @MainActor
    func testMagnifierKeepsItsZoomAtFullSizeAndMarkersTheirOwnInk() throws {
        let preferences = try isolatedPolishPreferences()
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: preview.width * 3, height: preview.height * 3))
        let session = PolishSession(input: input, preferences: preferences)
        session.use(.loupe)
        let glass = session.magnifier(session.mark(.loupe, at: CGPoint(x: 200, y: 140)), around: CGPoint(x: 200, y: 140))
        XCTAssertEqual(glass.size, 2)
        XCTAssertEqual(glass.rect.midX, 200, accuracy: 0.001)
        XCTAssertEqual(glass.rect.width, glass.rect.height, accuracy: 0.001)
        session.add(glass)
        let full = try XCTUnwrap(input.original(session.doc).marks.first)
        XCTAssertEqual(full.size, 2, "a zoom is the same at any resolution")
        XCTAssertEqual(full.rect.width, glass.rect.width * 3, accuracy: 0.001)

        session.use(.marker)
        XCTAssertEqual(session.mark(.marker, at: .zero).color, Mark.markerColor)
        session.setColor(Mark.markerColors[1])
        XCTAssertEqual(session.mark(.marker, at: .zero).color, Mark.markerColors[1])
        XCTAssertEqual(session.mark(.arrow, at: .zero).color, RGBA.palette[0], "arrows keep theirs")
        XCTAssertEqual(preferences.ink.marker, Mark.markerColors[1])

        // Coloring a magnifier's rim changes that one, not what arrows are drawn with.
        session.use(.select)
        session.selection = glass.id
        session.setColor(.black)
        XCTAssertEqual(session.selected?.color, .black)
        XCTAssertEqual(session.ink.color, RGBA.palette[0])

        // Ink saved before either tool existed still opens.
        preferences.defaults.set(Data(#"{"color":{"r":0,"g":0,"b":1,"a":1},"width":9,"size":40,"fill":"stroke","pill":true,"doubleHead":false}"#.utf8), forKey: "polish.ink")
        XCTAssertEqual(preferences.ink.width, 9)
        XCTAssertEqual(preferences.ink.marker, Mark.markerColor)
        XCTAssertEqual(preferences.ink.zoom, 2)
    }

    func testPreferencesCleanWhatTheyReadBack() throws {
        let preferences = try isolatedPolishPreferences()
        var wild = PolishStyle(background: .gradient(99), padding: 1e9, radius: -4, shadow: 7, frame: .dark, size: .square)
        let stored = [
            PolishPreset(name: "  Launch ", style: wild),
            PolishPreset(name: "launch", style: PolishPreset.match.style),
            PolishPreset(name: "Window", style: wild),
            PolishPreset(name: "   ", style: wild),
            PolishPreset(name: "Notes\nsecond line", style: PolishPreset.match.style)
        ]
        preferences.defaults.set(try JSONEncoder().encode(stored), forKey: "polish.presets")
        // A look saved before there was a built-in one with its name keeps its style under a new name.
        XCTAssertEqual(preferences.savedPresets.map(\.name), ["launch", "Window 2", "Notes"])
        XCTAssertEqual(preferences.savedPresets[1].style, wild.sanitized)
        XCTAssertEqual(preferences.savedPresets.first?.style, PolishPreset.match.style)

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
        session.removePreset(PolishPreset(name: "preset 6", style: PolishPreset.match.style))
        XCTAssertFalse(session.savedPresets.contains { $0.name.lowercased() == "preset 6" })
    }
}

final class ClipIdentityTests: XCTestCase {
    func testLinkPreviewPreservesDistinctTargetsAndTheOriginalCopy() {
        func clip(_ text: String) -> Clip {
            Clip(id: 1, kind: "text", text: text, file: nil, source: "Safari", created: .now)
        }
        let url = "https://krnl.studio:8443/print%20workshop?q=ink#proofs"
        let c = clip(url)
        XCTAssertEqual(c.webPreview?.host, "krnl.studio:8443")
        XCTAssertEqual(c.webPreview?.path, "/print%20workshop?q=ink#proofs")
        XCTAssertEqual(c.text, url)
        XCTAssertEqual(clip("https://krnl.studio/").webPreview?.path, "")
        XCTAssertEqual(clip("https://krnl.studio/?p=2").webPreview?.path, "?p=2")
        XCTAssertNil(clip("See https://krnl.studio").webPreview)
        XCTAssertNil(clip("https://krnl.studio\nToday").webPreview)
        XCTAssertTrue(clip("  let preview = history.prefix(3)").isCodeSnippet)
        XCTAssertFalse(clip("Let me know").isCodeSnippet)
    }

    @MainActor
    func testLibraryTilesUseMatchingHeightsAndSupportLargeType() throws {
        func size(_ text: String, _ type: DynamicTypeSize = .large, width: CGFloat = 152) -> CGSize {
            let clip = Clip(id: 1, kind: "text", text: text, file: nil, source: "Messages", created: .now)
            let tile = LibraryTile(clip: clip, device: "Studio computer with a long name")
                .environment(\.dynamicTypeSize, type).frame(width: width)
            return UIHostingController(rootView: tile).sizeThatFits(in: CGSize(width: width, height: 600))
        }
        let short = size("Print workshop")
        XCTAssertEqual(short.width, 152, accuracy: 0.5)
        XCTAssertEqual(short.height, 112, accuracy: 0.5)
        for text in ["https://example.com/" + String(repeating: "long-path/", count: 40),
                     String(repeating: "multiple lines \n", count: 40), "git status"] {
            XCTAssertEqual(size(text), short)
        }
        XCTAssertGreaterThan(size("Print", .accessibility2, width: 320).height, short.height)
    }


    @MainActor
    func testFontsAndContrastInBothAppearances() throws {
        XCTAssertNotNil(ClipAssets.printImage?.cgImage)
        XCTAssertNotNil(ClipAssets.onInk?.cgImage)
        XCTAssertNotNil(ClipAssets.onPaper?.cgImage)
        for name in ClipAssets.fonts {
            XCTAssertNotNil(UIFont(name: name, size: 16), "Missing bundled font \(name)")
        }
        for scheme in [UIUserInterfaceStyle.light, .dark] {
            func luminance(_ color: Color) -> CGFloat {
                let ui = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: scheme))
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                XCTAssertTrue(ui.getRed(&r, green: &g, blue: &b, alpha: &a))
                func channel(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
                return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
            }
            for (foreground, background) in [(Brand.text, Brand.background), (Brand.tint, Brand.background),
                                             (Brand.muted, Brand.background), (Brand.onSelected, Brand.selected)] {
                let l = luminance(foreground), r = luminance(background)
                XCTAssertGreaterThanOrEqual((max(l, r) + 0.05) / (min(l, r) + 0.05), 4.5)
            }
        }
    }
}
