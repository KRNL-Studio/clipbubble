import XCTest
@testable import ClipBubble

final class PolishSessionTests: XCTestCase {
    @MainActor
    func testCropAndMarkUndoRedo() throws {
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"),
                                preview: PolishRenderFixtures.source(), originalSize: CGSize(width: 840, height: 560))
        let session = PolishSession(input: input, preferences: PolishPreferences(defaults: .standard))
        let original = session.doc
        session.use(.crop)
        session.setAspect(.square)
        XCTAssertEqual(session.doc.crop, CGRect(x: 70, y: 0, width: 280, height: 280))

        var arrow = session.mark(.arrow, at: CGPoint(x: 75, y: 50))
        arrow.points.append(CGPoint(x: 210, y: 70))
        arrow.points.append(CGPoint(x: 130, y: 100))
        session.add(arrow)

        let full = input.original(session.doc)
        XCTAssertEqual(full.crop, CGRect(x: 140, y: 0, width: 560, height: 560))
        let mark = try XCTUnwrap(full.marks.first)
        XCTAssertEqual(mark.bend, CGPoint(x: 260, y: 200))
        XCTAssertEqual(mark.width, arrow.width * 2)

        session.undo()
        XCTAssertTrue(session.doc.marks.isEmpty)
        XCTAssertEqual(session.doc.crop.size, CGSize(width: 280, height: 280))
        session.undo()
        XCTAssertEqual(session.doc, original)
        XCTAssertEqual(session.cropAspect, .free)
        session.redo()
        session.redo()
        XCTAssertEqual(session.doc.marks, [arrow])
    }

    @MainActor
    func testDeletingAStepRenumbersAndUndoRestoresIt() {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let session = PolishSession(input: input, preferences: PolishPreferences(defaults: .standard))
        for x in [40, 80, 120] {
            session.add(session.mark(.step, at: CGPoint(x: x, y: 40)))
        }
        let before = session.doc
        session.selection = before.marks[1].id
        session.deleteSelection()
        XCTAssertEqual(session.doc.marks.map(\.number), [1, 2])
        XCTAssertEqual(session.doc.marks.last?.id, before.marks.last?.id)
        session.undo()
        XCTAssertEqual(session.doc, before)
    }
}
