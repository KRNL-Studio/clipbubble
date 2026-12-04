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
