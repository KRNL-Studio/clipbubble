import XCTest
@testable import ClipBubble

final class PolishPrivacyTests: XCTestCase {
    @MainActor
    func testAutomaticRedactionsMapToPreviewAndUndoPreservesManualMarks() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/screenshot.png"), preview: preview,
                                originalSize: CGSize(width: preview.width * 2, height: preview.height * 2))
        let session = PolishSession(input: input)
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
        let session = PolishSession(input: input)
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
}
