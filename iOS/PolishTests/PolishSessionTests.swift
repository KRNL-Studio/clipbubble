import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ClipBubble

final class PolishSessionTests: XCTestCase {
    @MainActor
    func testCropAndMarkUndoRedo() throws {
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"),
                                preview: PolishRenderFixtures.source(), originalSize: CGSize(width: 840, height: 560))
        let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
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
    func testDeletingAStepRenumbersAndUndoRestoresIt() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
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

    func testOriginalCropRoundsEdgesAndStaysInsideTheImage() {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: 1179, height: 786))
        let ux = 1179.0 / 420, uy = 786.0 / 280
        var doc = PolishDoc(source: input.url, size: input.previewSize)

        // Edges round to the nearest pixel instead of each growing outward.
        doc.crop = CGRect(x: 10.2, y: 5.7, width: 100.4, height: 50.1)
        let crop = input.original(doc).crop
        XCTAssertEqual(crop, crop.integral)
        XCTAssertEqual(crop.minX, (10.2 * ux).rounded())
        XCTAssertEqual(crop.maxX, (110.6 * ux).rounded())
        XCTAssertEqual(crop.minY, (5.7 * uy).rounded())
        XCTAssertEqual(crop.maxY, (55.8 * uy).rounded())

        // A crop thinner than a pixel keeps one pixel instead of collapsing to nothing.
        doc.crop = CGRect(x: 200, y: 100, width: 0.1, height: 0.1)
        XCTAssertEqual(input.original(doc).crop.size, CGSize(width: 1, height: 1))

        // Past the edge, or entirely outside, it's kept inside the image.
        doc.crop = CGRect(x: 400, y: 270, width: 100, height: 100)
        let edge = input.original(doc).crop
        XCTAssertEqual(edge.maxX, 1179)
        XCTAssertEqual(edge.maxY, 786)
        XCTAssertEqual(edge.minX, (400 * ux).rounded())
        doc.crop = CGRect(x: -50, y: -50, width: 10, height: 10)
        XCTAssertEqual(input.original(doc).crop, CGRect(x: 0, y: 0, width: 1, height: 1))
        doc.crop = CGRect(x: 0, y: 0, width: CGFloat.nan, height: 10)
        XCTAssertEqual(input.original(doc).crop, CGRect(x: 0, y: 0, width: 1179, height: 786))

        // The whole preview is the whole original, and renders.
        doc.crop = CGRect(origin: .zero, size: input.previewSize)
        XCTAssertEqual(input.original(doc).crop, CGRect(x: 0, y: 0, width: 1179, height: 786))
    }

    func testLoadAppliesOrientationToThePreviewAndOriginalSize() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 300, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 100))
        let image = try XCTUnwrap(context.makeImage())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        // 6: the camera was turned a quarter clockwise, so the picture is taller than it's stored.
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let input = try XCTUnwrap(PolishInput.load(url, maxSide: 150))
        XCTAssertEqual(input.originalSize, CGSize(width: 100, height: 300))
        XCTAssertEqual(input.previewSize, CGSize(width: 50, height: 150))
        XCTAssertEqual(input.originalUnits, CGSize(width: 2, height: 2))
        let full = try XCTUnwrap(PolishRenderer.load(url))
        XCTAssertEqual(CGSize(width: full.width, height: full.height), input.originalSize)
        let doc = PolishDoc(source: url, size: input.previewSize, style: PolishStyle.plain)
        let rendered = try XCTUnwrap(PolishRenderer.render(input.original(doc), source: full))
        XCTAssertEqual(CGSize(width: rendered.width, height: rendered.height), input.originalSize)
    }

    @MainActor
    func testEditingTextKeepsLaterChangesAndClearingRemovesTheNote() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
        var note = session.mark(.text, at: CGPoint(x: 20, y: 20))
        session.requestText(note, existing: false)
        session.textDraft = "Hello"
        session.applyText()
        note = try XCTUnwrap(session.doc.marks.first)
        XCTAssertEqual(note.text, "Hello")

        // The request remembers the mark as it was; a move made meanwhile must survive the edit.
        session.requestText(note, existing: true)
        let beforeMove = session.doc
        session.replace(note.moved(by: CGSize(width: 30, height: 5)))
        session.commit(beforeMove)
        session.textDraft = "Hello again"
        session.applyText()
        XCTAssertNil(session.textRequest)
        XCTAssertEqual(session.doc.marks.first?.text, "Hello again")
        XCTAssertEqual(session.doc.marks.first?.a, CGPoint(x: 50, y: 25))

        session.selection = note.id
        session.requestText(try XCTUnwrap(session.doc.marks.first), existing: true)
        session.textDraft = "  \n "
        session.applyText()
        XCTAssertTrue(session.doc.marks.isEmpty)
        XCTAssertNil(session.selection)
        session.undo()
        XCTAssertEqual(session.doc.marks.first?.text, "Hello again")

        // A blank new note adds nothing.
        session.requestText(session.mark(.text, at: .zero), existing: false)
        session.textDraft = " "
        session.applyText()
        XCTAssertEqual(session.doc.marks.count, 1)
    }

    /// Closing asks to discard only when something would be lost: not after undoing back to the start, not after
    /// reverting by hand, and not right after an export, however deep the history is.
    @MainActor
    func testUnsavedEditsFollowTheDocumentNotTheHistory() throws {
        let preview = PolishRenderFixtures.source()
        let input = PolishInput(url: URL(fileURLWithPath: "/fixture.png"), preview: preview,
                                originalSize: CGSize(width: preview.width, height: preview.height))
        let session = PolishSession(input: input, preferences: try isolatedPolishPreferences())
        XCTAssertEqual(session.baseline, session.doc)
        XCTAssertFalse(session.hasUnsavedEdits(exported: nil), "a fresh editor has nothing to lose")

        let step = session.mark(.step, at: CGPoint(x: 40, y: 40))
        session.add(step)
        XCTAssertTrue(session.hasUnsavedEdits(exported: nil))
        let exported = session.doc
        XCTAssertFalse(session.hasUnsavedEdits(exported: exported), "just exported")

        // Deleting the only mark lands back on the original, with history still to undo.
        session.selection = step.id
        session.deleteSelection()
        XCTAssertTrue(session.history.canUndo)
        XCTAssertFalse(session.hasUnsavedEdits(exported: exported))
        session.undo()
        XCTAssertFalse(session.hasUnsavedEdits(exported: exported), "undo returned to what was exported")
        XCTAssertTrue(session.hasUnsavedEdits(exported: nil))
        session.undo()
        XCTAssertFalse(session.hasUnsavedEdits(exported: nil), "undo returned to the start")

        // A style changed and then set back by hand leaves nothing to discard.
        let padding = session.doc.style.padding
        session.applyStyle(\.padding, padding + 0.05)
        XCTAssertTrue(session.hasUnsavedEdits(exported: nil))
        session.applyStyle(\.padding, padding)
        XCTAssertTrue(session.history.canUndo)
        XCTAssertFalse(session.hasUnsavedEdits(exported: nil), "reverted by hand")

        // A change after an export counts again.
        session.add(session.mark(.step, at: CGPoint(x: 80, y: 40)))
        XCTAssertTrue(session.hasUnsavedEdits(exported: exported))
    }
}
