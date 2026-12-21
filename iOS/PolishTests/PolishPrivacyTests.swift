import XCTest
@testable import ClipBubble

final class PolishPrivacyTests: XCTestCase {
    @MainActor
    func testAutomaticRedactionsMapToPreviewAndUndoPreservesManualMarks() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/screenshot.png"), preview: preview,
                                originalSize: CGSize(width: preview.width * 2, height: preview.height * 2))
        let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
        let manual = session.cover(CGRect(x: 150, y: 24, width: 35, height: 21), auto: false)
        session.add(manual)
        let original = CGRect(x: 60, y: 40, width: 130, height: 28)
        XCTAssertEqual(session.replaceAutoRedactions([original]), 1)
        let automatic = try XCTUnwrap(session.doc.marks.first)
        XCTAssertTrue(automatic.auto)
        XCTAssertEqual(automatic.rect, CGRect(x: 30, y: 20, width: 65, height: 14))
        XCTAssertEqual(input.original(session.doc).marks.first?.rect, original)

        session.undoAutoRedactions()
        XCTAssertEqual(session.doc.marks, [manual])
        session.undo()
        XCTAssertEqual(session.doc.marks, [automatic, manual])
    }

    @MainActor
    func testSaveSwitchesDetailToExactExportAndPreservesOriginal() async throws {
        let model = Model()
        let source = PolishRenderFixtures.source()
        let original = try XCTUnwrap(PolishRenderer.png(source))
        let originalHash = try XCTUnwrap(Inbox.savePNG(original, source: "Screenshot"))
        let url = try XCTUnwrap(model.clip(originalHash)?.polishImage?.url)
        let input = try XCTUnwrap(PolishInput.load(url, maxSide: 1600))
        let edit = PolishSession(input: input, preferences: try isolatedPolishPreferences(), redactOnOpen: true)
        edit.add(edit.cover(CGRect(x: 10, y: 9, width: 123, height: 31), auto: false))
        let png = try XCTUnwrap(PolishRenderer.png(input.original(edit.doc), scale: 1, reuseRedactions: false))
        XCTAssertNotEqual(original, png)
        var focused: Clip?
        let request = PolishImage(url: url, redact: true) { focused = $0 }
        model.query = "No results for this filter"
        let success = await model.savePolishedImage(png, for: request)
        XCTAssertTrue(success)
        model.reload()
        let copy = try XCTUnwrap(focused)
        XCTAssertNotEqual(copy.hash, originalHash)
        XCTAssertEqual(copy.hash, "i:" + sha(png))
        let savedURL = try XCTUnwrap(model.clip(copy.hash)?.polishImage?.url)
        XCTAssertEqual(try Data(contentsOf: savedURL), png)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    @MainActor
    func testTapAWordAndDragAcrossLines() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/screenshot.png"), preview: preview,
                                originalSize: CGSize(width: preview.width * 2, height: preview.height * 3))
        let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
        let firstWord = CGRect(x: 10, y: 20, width: 30, height: 12)
        let line = CGRect(x: 10, y: 20, width: 115, height: 12)
        let secondLine = CGRect(x: 10, y: 42, width: 100, height: 12)
        session.tapTargets = [
            RedactElement(kind: .text, rect: line, words: [firstWord, CGRect(x: 48, y: 20, width: 75, height: 12)]),
            RedactElement(kind: .text, rect: secondLine)
        ]
        let word = try XCTUnwrap(session.tapTarget(at: CGPoint(x: 22, y: 25), word: true, slop: 0))
        session.applyTapTarget(word)
        XCTAssertEqual(session.doc.marks.map(\.rect), [RedactPick.cover(firstWord, .text, in: session.sourceBounds)])
        let exported = try XCTUnwrap(input.original(session.doc).marks.first)
        XCTAssertTrue(exported.rect.contains(firstWord.applying(CGAffineTransform(scaleX: 2, y: 3))))

        let band = CGRect(x: 12, y: 24, width: 1, height: 25)
        let covers = session.tapTargets(in: band, words: false)
        session.applyTapTargets(covers)
        XCTAssertEqual(session.doc.marks.map(\.rect), [line, secondLine].map { RedactPick.cover($0, .text, in: session.sourceBounds) })
        session.undo()
        XCTAssertEqual(session.doc.marks.map(\.rect), [word.rect])
    }

    @MainActor
    func testAHighlighterFitsTheLineItIsDraggedAlong() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/screenshot.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
        func swipe(_ y: CGFloat) -> CGRect {
            Mark(.marker, session.swipe(from: CGPoint(x: 20, y: y), to: CGPoint(x: 90, y: y))).rect
        }
        let band = swipe(60)
        XCTAssertEqual(band.width, 70, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(band.height, 12, "a perfectly level swipe isn't a hairline")

        let line = CGRect(x: 10, y: 50, width: 115, height: 24)
        session.allTargets = [RedactElement(kind: .text, rect: line)]
        session.scope = .images
        for y in [52, 62, 72] as [CGFloat] {
            let fitted = swipe(y)
            XCTAssertEqual(fitted.midY, line.midY, accuracy: 0.001)
            XCTAssertGreaterThan(fitted.height, line.height)
            XCTAssertEqual(fitted.width, 70, accuracy: 0.001)
        }
    }

    @MainActor
    func testOpaqueCoversReplaceTheOriginalPixelsAfterPreviewScaling() throws {
        // Only the private area changes. The full-resolution exports must then be identical.
        var reference = [Mark.Redaction: Data]()
        var originals = [Data]()
        for value in [UInt32(0xE94215), UInt32(0x204D69)] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: url) }
            let context = try XCTUnwrap(CGContext(data: nil, width: 421, height: 281, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(RGBA(hex: 0xF5F4ED).cg)
            context.fill(CGRect(x: 0, y: 0, width: 421, height: 281))
            let secret = CGRect(x: 101, y: 69, width: 71, height: 24)
            context.setFillColor(RGBA(hex: value).cg)
            context.fill(CGRect(x: 101, y: 281 - secret.maxY, width: 71, height: 24))
            let data = try XCTUnwrap(PolishRenderer.png(try XCTUnwrap(context.makeImage())))
            originals.append(data)
            try data.write(to: url)
            let input = try XCTUnwrap(PolishInput.load(url, maxSide: 137))
            XCTAssertEqual(input.preview.width, 137)
            let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
            session.doc.style = .plain
            session.doc.crop = CGRect(x: 4.2, y: 2.1, width: 116, height: 80)
            for mode in Mark.Redaction.covers {
                var mask = session.cover(CGRect(x: 32.7, y: 22.1, width: 23.5, height: 9.2), auto: false)
                mask.redaction = mode
                session.doc.marks = [mask]
                let doc = input.original(session.doc)
                XCTAssertTrue(doc.marks[0].rect.contains(secret), mode.title)
                let export = try XCTUnwrap(PolishRenderer.png(doc, scale: 1, reuseRedactions: false))
                if let first = reference[mode] { XCTAssertEqual(first, export, mode.title) }
                reference[mode] = export
            }
        }
        XCTAssertNotEqual(originals[0], originals[1])
        XCTAssertEqual(reference.count, 4)
    }

    @MainActor
    func testEffectsNeverBecomeDefaultsAndCanBeReplacedTogether() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/screenshot.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let prefs = try isolatedPolishPreferences()
        prefs.ink.redaction = .blur
        let session = PolishSession(input: input, preferences: prefs)
        XCTAssertEqual(session.ink.redaction, .solid)
        let name = CGRect(x: 12, y: 43, width: 80, height: 16)
        let email = CGRect(x: 12, y: 70, width: 120, height: 16)
        session.applyTapTargets([name])
        session.setInk(.pixelate, \.redaction, on: \.redaction, applyToSelection: false)
        session.applyTapTargets([email])
        session.setInk(.blur, \.redaction, on: \.redaction, applyToSelection: false)
        session.applyTapTargets([name.union(email)])
        XCTAssertTrue(session.doc.marks.contains { $0.rect == name && $0.redaction.isOpaque })
        XCTAssertEqual(session.doc.effectCount, 1)
        XCTAssertTrue(session.cover(name, auto: true).redaction.isOpaque)
        let before = session.doc
        session.useInkForEffects()
        XCTAssertEqual(session.doc.effectCount, 0)
        XCTAssertEqual(session.ink.redaction, .solid)
        session.undo()
        XCTAssertEqual(session.doc, before)
        session.redo()
        XCTAssertEqual(session.doc.effectCount, 0)
    }

    func testMeasureUsesOriginalPixelsForEachAxis() {
        let mark = Mark(.measure, [.zero, CGPoint(x: 30, y: 20)])
        XCTAssertEqual(mark.measurementLabel(units: CGSize(width: 2, height: 4)), "100 px  (60×80)")
    }

    func testVisionFindsTargetsAndOCRLeavesCoveredTextOut() async throws {
        let source = PolishRenderFixtures.source()
        let size = CGSize(width: source.width, height: source.height)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        var fixture = PolishDoc(source: url, size: size, style: PolishPreset.builtIn[0].style)
        for (text, y) in [("TRAVEL ITINERARY", 32.0), ("PRIVATE", 130.0)] {
            var label = Mark(.text, [CGPoint(x: 24, y: y)])
            label.color = .white
            label.text = text
            label.size = 30
            fixture.marks.append(label)
        }
        let image = try XCTUnwrap(PolishRenderer.render(fixture, source: source))
        try XCTUnwrap(PolishRenderer.png(image)).write(to: url)
        let input = PolishInput(url: url, preview: image, originalSize: size)
        let vision = PolishVision(input: input)
        let targets = try await vision.elements()
        XCTAssertGreaterThanOrEqual(targets.filter { $0.kind == .text }.count, 2)

        var doc = PolishDoc(source: url, size: size, style: PolishPreset.builtIn[0].style)
        let before = try await vision.text(in: doc).uppercased()
        XCTAssertTrue(before.contains("PRIVATE"))

        var mask = Mark(.redact, [CGPoint(x: 12, y: 118), CGPoint(x: 210, y: 178)])
        mask.redaction = .pixelate
        doc.marks = [mask]
        let text = try await vision.text(in: doc).uppercased()
        XCTAssertTrue(text.contains("TRAVEL ITINERARY"))
        XCTAssertFalse(text.contains("PRIVATE"))
    }

    @MainActor
    func testAutomaticCoversSkipRepeatsAndWhatYouAlreadyCovered() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/screenshot.png"), preview: preview,
                                originalSize: CGSize(width: preview.width * 2, height: preview.height * 2))
        let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
        let manual = session.cover(CGRect(x: 10, y: 10, width: 100, height: 40), auto: false)
        session.add(manual)
        let found = [
            CGRect(x: 30, y: 30, width: 40, height: 20),     // inside the cover you drew
            CGRect(x: 300, y: 300, width: 100, height: 60),  // a face
            CGRect(x: 320, y: 320, width: 20, height: 10),   // an email inside it
            CGRect(x: 500, y: 40, width: 80, height: 20),
            CGRect(x: 500, y: 40, width: 80, height: 20)     // the same email twice
        ]
        XCTAssertEqual(session.replaceAutoRedactions(found), found.count)
        let automatic = session.doc.marks.filter(\.auto).map(\.rect)
        XCTAssertEqual(automatic, [CGRect(x: 150, y: 150, width: 50, height: 30), CGRect(x: 250, y: 20, width: 40, height: 10)])
        XCTAssertEqual(session.doc.marks.filter { !$0.auto }, [manual])

        XCTAssertEqual(PolishVision.distinctCovers([]), [])
        let same = CGRect(x: 1, y: 1, width: 5, height: 5)
        XCTAssertEqual(PolishVision.distinctCovers([same, same, same]), [same])
    }

    func testCopyTextReadsThePlainCropWithOpaqueCovers() {
        var doc = PolishDoc(source: URL(fileURLWithPath: "/screenshot.png"), size: CGSize(width: 4000, height: 3000),
                            style: PolishStyle(background: .blurred, padding: 0.2, radius: 0.04, shadow: 1, frame: .light, size: .x))
        doc.crop = CGRect(x: 100, y: 200, width: 3000, height: 1000)
        var mask = Mark(.redact, [CGPoint(x: 200, y: 300), CGPoint(x: 900, y: 500)])
        mask.redaction = .blur
        var note = Mark(.text, [CGPoint(x: 120, y: 220)])
        note.text = "Keep me"
        doc.marks = [mask, note]
        let readable = PolishVision.readable(doc)
        XCTAssertEqual(readable.style, .plain)
        XCTAssertTrue(readable.style.isPlain)
        // Read at the crop's own size: an X post would otherwise shrink 3,000 pixels of text to 1,600.
        XCTAssertEqual(PolishLayout(doc: readable).canvas, CGSize(width: 3000, height: 1000))
        XCTAssertEqual(readable.marks[0].redaction, .solid)
        XCTAssertEqual(readable.marks[0].color, .black)
        XCTAssertEqual(readable.marks[1], note)
    }

    func testCopiedTextReadsRowByRow() {
        // Vision boxes: origin bottom left, so a larger y is higher up.
        let lines: [(string: String, box: CGRect)] = [
            ("right", CGRect(x: 0.6, y: 0.80, width: 0.2, height: 0.05)),
            ("second", CGRect(x: 0.1, y: 0.70, width: 0.3, height: 0.05)),
            ("left", CGRect(x: 0.1, y: 0.81, width: 0.2, height: 0.05)),
            ("", CGRect(x: 0.1, y: 0.65, width: 0.3, height: 0.05)),
            ("third", CGRect(x: 0.1, y: 0.60, width: 0.3, height: 0.05)),
            ("middle", CGRect(x: 0.35, y: 0.805, width: 0.2, height: 0.05))
        ]
        XCTAssertEqual(Redactor.readingOrder(lines), "left  middle  right\nsecond\nthird")
        XCTAssertEqual(Redactor.readingOrder(Array(lines.reversed())), "left  middle  right\nsecond\nthird")
        XCTAssertEqual(Redactor.readingOrder([]), "")
    }

    func testIslandGrowthMatchesAStampedSquare() {
        func stamped(_ mask: [Bool], width: Int, height: Int, reach: Int) -> [Bool] {
            var grown = mask
            for y in 0..<height { for x in 0..<width where mask[y * width + x] {
                for dy in -reach...reach { for dx in -reach...reach {
                    let nx = x + dx, ny = y + dy
                    if nx >= 0, ny >= 0, nx < width, ny < height { grown[ny * width + nx] = true }
                } }
            } }
            return grown
        }
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<60 {
            let width = Int.random(in: 1...30, using: &generator), height = Int.random(in: 1...30, using: &generator)
            let mask = (0..<(width * height)).map { _ in Int.random(in: 0..<10, using: &generator) == 0 }
            for reach in 1...3 {
                XCTAssertEqual(DetailMap.dilate(mask, width: width, height: height, reach: reach),
                               stamped(mask, width: width, height: height, reach: reach))
            }
        }
    }
}
