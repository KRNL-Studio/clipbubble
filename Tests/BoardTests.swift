import AppKit
import ImageIO
import UniformTypeIdentifiers

/// In-memory receivers for tests that only need a synchronous success or failure.
func testWriter(_ write: @escaping (Clip) -> Int?) -> Board.Writer {
    { clip, _, done in done(write(clip).map(Board.Receipt.copied) ?? .failed) }
}

func boardTests() {
    do { try checkAttachments() }
    catch { check(false, "attachment fixtures: \(error)") }
}

private func checkAttachments() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let folder = Paths.dir.appendingPathComponent("Chat drop \(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let image = folder.appendingPathComponent("A   _   Detail · pièce 🟠 100% #2 @2x.png")
    let photo = folder.appendingPathComponent("Picture.JPEG")
    let file = folder.appendingPathComponent("document.txt")
    let context = CGContext(data: nil, width: 173, height: 47, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(red: 1, green: 0.32, blue: 0.04, alpha: 0.75)
    context.fill(CGRect(x: 5, y: 1, width: 93, height: 46))
    let fixture = context.makeImage()!
    let png = PolishRenderer.png(fixture)!
    try png.write(to: image)
    let output = CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(output, fixture, nil)
    check(CGImageDestinationFinalize(output), "fixture JPEG encoded")
    try Data("demo".utf8).write(to: file)

    func clip(_ paths: String, _ kind: String = "file") -> Clip {
        Clip(id: 42, kind: kind, text: kind == "image" ? "" : paths, file: kind == "image" ? paths : nil,
             source: "Downloads", created: Date())
    }
    func paths() -> [String] {
        (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).map(\.path)
    }
    func attachment(_ drag: AttachmentDrag) -> Bool {
        var result: [AttachmentDrag.Payload]?
        drag.load { result = $0 }
        guard waitForBoard({ result != nil }), let result, !result.isEmpty else { return false }
        board.clearContents()
        return board.writeObjects(result.map { $0.writer() })
    }
    func pixels(_ data: Data?) -> Bool {
        guard let data, let rep = NSBitmapImageRep(data: data) else { return false }
        return rep.pixelsWide == 173 && rep.pixelsHigh == 47
    }
    func noText() -> Bool { board.string(forType: .string) == nil && board.string(forType: .URL) == nil }

    for c in [clip(image.path), clip(image.path, "image"), clip(photo.path)] {
        check(Board.write(c, to: board), "image copy succeeds")
        check(paths().isEmpty && noText() && board.availableType(from: [.fileURL]) == nil, "paste has no URL or text fallback")
        check(pixels(board.data(forType: .png)) && NSImage(pasteboard: board) != nil, "chat and native receivers get full resolution pixels")
        if c.singleImage == image.path { check(board.data(forType: .png) == png, "PNG bytes including transparency are preserved") }
        check(attachment(AttachmentDrag(c)), "history drag prepares its attachment")
        check(board.pasteboardItems?.count == 1 && paths() == [c.singleImage!] && noText(), "one file with no string or general URL")
        check(pixels(board.data(forType: .png)), "an image-only drop receiver also gets pixels")
        check(Board.write(c, to: board, asFile: true) && paths() == [c.singleImage!] && noText(), "explicit file copy preserves the original path")
    }
    check(attachment(AttachmentDrag(screenshot: image)) && noText() && paths() == [image.path] &&
          board.data(forType: .png) == png, "card drags one file and pixels even with spaces, percent signs and non-ASCII names")
    // A photo that still has to become a PNG doesn't hold up the drag, and is only converted once.
    let large = folder.appendingPathComponent("Large.jpg")
    let canvas = CGContext(data: nil, width: 3000, height: 2000, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for i in 0..<4000 {
        canvas.setFillColor(red: Double(i * 37 % 255) / 255, green: Double(i * 91 % 255) / 255, blue: Double(i * 13 % 255) / 255, alpha: 1)
        canvas.fill(CGRect(x: i * 71 % 3000, y: i * 53 % 2000, width: 60, height: 40))
    }
    let writer = CGImageDestinationCreateWithURL(large as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(writer, canvas.makeImage()!, nil)
    check(CGImageDestinationFinalize(writer), "a large fixture JPEG encoded")
    check(Board.pngData(large.path, within: 0) == nil, "a photo isn't ready the first time")
    let first = Board.pngData(large.path)
    let again = Date()
    check(first != nil && Board.pngData(large.path, within: 0) == first && Date().timeIntervalSince(again) < 0.02, "and is at once after that")
    try png.write(to: large)
    check(Board.pngData(large.path) == png, "a file saved over is read afresh")
    let group = clip(image.path + "\n" + file.path)
    check(Board.write(group, to: board) && paths() == [image.path, file.path], "group includes every file in order")
    check(attachment(AttachmentDrag(group)) && paths() == [image.path, file.path] && noText(), "the whole group drags")
    check(Board.write(clip(file.path), to: board) && paths() == [file.path], "non-image files remain files")
    check(Board.write(clip(image.absoluteString, "text"), to: board) && board.string(forType: .string) == image.absoluteString &&
          paths().isEmpty, "literal path text never discloses a file")
    var remote = clip(image.path)
    remote.remote = true
    let corrupt = folder.appendingPathComponent("broken.png")
    try png.dropLast(15).write(to: corrupt)
    let original = board.changeCount
    check(!Board.write(clip(corrupt.path), to: board) && !Board.write(clip(image.path + ".gone"), to: board) &&
          !Board.write(remote, to: board) && board.changeCount == original, "invalid, missing and remote items leave the board alone")
    check(!attachment(AttachmentDrag(remote)) && !attachment(AttachmentDrag(clip(file.path + ".gone"))), "missing files and remote placeholders do not drag")

    // Deliberately hold a worker open. The UI must still process input, and a
    // late result must never overwrite an external copy, a newer pick or a timeout.
    for scenario in ["external", "newer", "timeout", "success"] {
        var started = false, finished = false, heartbeat = false
        let gate = DispatchSemaphore(value: 0)
        var receipts: [Board.Receipt] = []
        let delivery = Board.Delivery(to: board, timeout: scenario == "timeout" ? 0.15 : 2) { c, asFile in
            if c.kind != "text" {
                DispatchQueue.main.async { started = true }
                _ = gate.wait(timeout: .now() + 2)
                DispatchQueue.main.async { finished = true }
            }
            return Board.prepare(c, asFile: asFile)
        }
        let before = board.changeCount
        delivery.submit(clip(image.path), asFile: false) { receipts.append($0) }
        DispatchQueue.main.async { heartbeat = true }
        check(waitForBoard { started && heartbeat } && !finished, "an unresponsive file leaves the UI responsive")
        switch scenario {
        case "external":
            board.clearContents()
            board.setString("new", forType: .string)
        case "newer":
            delivery.submit(clip("new", "text"), asFile: false) { receipts.append($0) }
        case "timeout":
            check(waitForBoard { !receipts.isEmpty } && board.changeCount == before, "copy deadline leaves previous contents intact")
        default: break
        }
        gate.signal()
        check(waitForBoard { finished && !receipts.isEmpty }, "worker returned and completion delivered")
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        switch scenario {
        case "timeout": check(receipts == [.failed] && board.changeCount == before, "timeout completes only once")
        case "success": check(receipts == [.copied(board.changeCount)] && board.data(forType: .png) == png, "normal delivery returns ownership")
        default:
            let expected: [Board.Receipt] = scenario == "external" ? [.cancelled] : [.cancelled, .copied(board.changeCount)]
            check(receipts == expected && board.string(forType: .string) == "new", "a newer clipboard always wins")
        }
    }
}

private func waitForBoard(_ ready: () -> Bool) -> Bool {
    let until = Date().addingTimeInterval(3)
    while !ready() && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    return ready()
}
