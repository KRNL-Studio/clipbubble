import AppKit

// Click to redact: hit testing, toggling, dragging, padding and clean-up, without Vision.

private let pickBounds = CGRect(x: 0, y: 0, width: 800, height: 400)

private func line(_ x: CGFloat, _ y: CGFloat, words: [CGFloat]) -> RedactElement {
    // Words 60 px wide, starting at each x offset, on a 20 px tall line.
    let ws = words.map { CGRect(x: x + $0, y: y, width: 60, height: 20) }
    let r = ws.dropFirst().reduce(ws[0]) { $0.union($1) }
    return RedactElement(kind: .text, rect: r, words: ws)
}

private func pickPaddingTests() {
    let word = CGRect(x: 100, y: 100, width: 60, height: 20)
    let c = RedactPick.cover(word, .text, in: pickBounds)
    check(c.contains(word) && c.minY <= 96 && c.maxY >= 124 && c.minX <= 97 && c.maxX >= 163,
          "a text cover reaches past the glyphs on every side")
    check(c == c.integral, "covers sit on whole pixels")
    let edge = RedactPick.cover(CGRect(x: 0, y: 390, width: 50, height: 10), .text, in: pickBounds)
    check(pickBounds.contains(edge) && edge.maxY == 400 && edge.minX == 0, "covers stay inside the image")
    let face = RedactPick.cover(CGRect(x: 200, y: 200, width: 100, height: 100), .face, in: pickBounds)
    check(face.width >= 130 && face.height >= 140, "a face cover takes in hair and chin")
    let image = RedactPick.cover(CGRect(x: 300, y: 50, width: 40, height: 40), .image, in: pickBounds)
    check(image.contains(CGRect(x: 298, y: 48, width: 44, height: 44)), "a picture gets a small margin")
}

private func pickHitTests() {
    let first = line(100, 100, words: [0, 70, 140])     // 100…300 wide, 100…120 tall
    let second = line(100, 200, words: [0, 70])
    let photo = RedactElement(kind: .image, rect: CGRect(x: 500, y: 50, width: 200, height: 200))
    let caption = line(520, 120, words: [0])            // text inside the photo
    let elements = [first, second, photo, caption]
    func hit(_ x: CGFloat, _ y: CGFloat, word: Bool = false, covers: [RedactCover] = []) -> RedactPick.Hit? {
        RedactPick.hit(at: CGPoint(x: x, y: y), elements: elements, covers: covers, word: word, bounds: pickBounds)
    }

    let whole = hit(110, 110)
    check(whole?.covering == true && whole?.rect == RedactPick.cover(first.rect, .text, in: pickBounds),
          "a click covers the whole line")
    let one = hit(180, 110, word: true)
    check(one?.rect == RedactPick.cover(first.words[1], .text, in: pickBounds), "⌥-click covers the word under the pointer")
    let gap = hit(167, 110, word: true)
    check(gap?.rect == RedactPick.cover(first.words[1], .text, in: pickBounds), "⌥-click between words takes the nearest")
    check(hit(400, 350) == nil, "a click on nothing does nothing")
    check(hit(530, 125)?.rect == RedactPick.cover(caption.rect, .text, in: pickBounds), "text inside a picture wins over the picture")
    check(hit(650, 200)?.rect == RedactPick.cover(photo.rect, .image, in: pickBounds), "a click on a picture covers it")
    check(RedactPick.hit(at: CGPoint(x: 99, y: 110), elements: elements, covers: [], word: false, bounds: pickBounds, slop: 3) != nil,
          "a click just beside a line still counts with slop")

    // Toggling off.
    let lineCover = RedactCover(id: UUID(), rect: RedactPick.cover(first.rect, .text, in: pickBounds))
    let off = hit(200, 110, covers: [lineCover])
    check(off?.covering == false && off?.uncover == [lineCover.id], "clicking a covered line uncovers it")
    let wordCover = RedactCover(id: UUID(), rect: RedactPick.cover(first.words[0], .text, in: pickBounds))
    check(hit(110, 110, covers: [wordCover])?.uncover == [wordCover.id], "clicking a covered word uncovers just that word")
    let up = hit(250, 110, covers: [wordCover])
    check(up?.covering == true && up?.redundant == [wordCover.id], "covering the rest of a line sweeps up its word covers")
    // Two lines 2 px apart: their padded covers overlap.
    let name = line(100, 300, words: [0]), preview = line(100, 322, words: [0])
    let nameCover = RedactCover(id: UUID(), rect: RedactPick.cover(name.rect, .text, in: pickBounds))
    let previewCover = RedactCover(id: UUID(), rect: RedactPick.cover(preview.rect, .text, in: pickBounds))
    check(nameCover.rect.intersects(previewCover.rect)
          && RedactPick.hit(at: CGPoint(x: 150, y: 321), elements: [name, preview], covers: [nameCover, previewCover], word: false,
                            bounds: pickBounds)?.uncover == [nameCover.id],
          "where two covers overlap, a click takes off only the nearer one")
    let handDrawn = RedactCover(id: UUID(), rect: CGRect(x: 0, y: 0, width: 450, height: 400))
    check(hit(110, 110, covers: [handDrawn]) == nil, "a click under a big hand-drawn cover leaves it alone")
    let auto = RedactCover(id: UUID(), rect: first.words[2].insetBy(dx: -3, dy: -3))
    check(hit(260, 110, covers: [auto])?.uncover == [auto.id], "an auto-redact cover on a line can be clicked off")
}

private func pickDragTests() {
    let first = line(100, 100, words: [0, 70, 140])
    let second = line(100, 200, words: [0, 70])
    let photo = RedactElement(kind: .image, rect: CGRect(x: 500, y: 50, width: 200, height: 200))
    let elements = [first, second, photo]
    func touched(_ band: CGRect, word: Bool = false, covers: [RedactCover] = []) -> [CGRect] {
        RedactPick.touched(by: band, elements: elements, covers: covers, word: word, bounds: pickBounds)
    }
    let down = touched(CGRect(x: 150, y: 90, width: 10, height: 130))
    check(down.count == 2 && down.contains(RedactPick.cover(first.rect, .text, in: pickBounds))
          && down.contains(RedactPick.cover(second.rect, .text, in: pickBounds)), "a drag covers every line it touches")
    let words = touched(CGRect(x: 150, y: 90, width: 30, height: 20), word: true)
    check(words.count == 2 && words.contains(RedactPick.cover(first.words[0], .text, in: pickBounds))
          && words.contains(RedactPick.cover(first.words[1], .text, in: pickBounds)), "a ⌥-drag covers only the words it touches")
    check(touched(CGRect(x: 150, y: 90, width: 400, height: 20)).count == 2, "a drag takes in pictures too")
    let existing = RedactCover(id: UUID(), rect: RedactPick.cover(first.rect, .text, in: pickBounds))
    check(touched(CGRect(x: 150, y: 90, width: 10, height: 130), covers: [existing]) == [RedactPick.cover(second.rect, .text, in: pickBounds)],
          "a drag skips what's already covered")
    check(touched(CGRect(x: 0, y: 300, width: 400, height: 50)).isEmpty, "a drag across nothing covers nothing")
    let wordCover = RedactCover(id: UUID(), rect: RedactPick.cover(first.words[0], .text, in: pickBounds))
    check(RedactPick.redundant([wordCover, existing], under: [RedactPick.cover(second.rect, .text, in: pickBounds)]).isEmpty
          && RedactPick.redundant([wordCover], under: [existing.rect]) == [wordCover.id], "covers inside a new one are redundant")
}

private func pickCleanTests() {
    let size = pickBounds.size
    let a = line(100, 100, words: [0, 70])
    var nearly = a
    nearly.rect = a.rect.offsetBy(dx: 1, dy: 1)
    let lines = RedactPick.clean(lines: [a, nearly], faces: [], pictures: [], size: size)
    check(lines.count == 1, "the same line read twice is offered once")
    let offEdge = RedactPick.clean(lines: [line(780, 10, words: [0])], faces: [], pictures: [], size: size)
    check(offEdge.first?.rect.maxX == 800 && offEdge.first?.words.first?.maxX == 800, "lines are kept inside the image")

    let face = CGRect(x: 600, y: 200, width: 80, height: 80)
    let found = RedactPick.clean(lines: [a], faces: [face, face.offsetBy(dx: 2, dy: 0)],
                                 pictures: [pickBounds, CGRect(x: 0, y: 0, width: 760, height: 390), face.insetBy(dx: -2, dy: -2)], size: size)
    check(found.filter { $0.kind == .face }.count == 1, "one face found twice is offered once")
    check(found.filter { $0.kind == .image }.isEmpty, "no box covering the whole image, and no picture repeating a face")

    let panel = CGRect(x: 90, y: 90, width: 300, height: 150)
    let two = RedactPick.clean(lines: [a, line(100, 200, words: [0])], faces: [], pictures: [panel], size: size)
    check(!two.contains { $0.kind == .image }, "a panel holding several lines is left to its lines")
    let button = CGRect(x: 95, y: 95, width: 140, height: 30)
    check(!RedactPick.clean(lines: [a], faces: [], pictures: [button], size: size).contains { $0.kind == .image },
          "a button that's all label is left to its line")

    let partial = CGRect(x: 108, y: 75, width: 121, height: 86)
    check(!RedactPick.clean(lines: [a], faces: [], pictures: [partial], size: size).contains { $0.kind == .image },
          "a loose region through a headline is not offered as a picture")
    let icons = [CGRect(x: 20, y: 300, width: 30, height: 30), CGRect(x: 60, y: 300, width: 30, height: 30)]
    let row = CGRect(x: 10, y: 290, width: 90, height: 50)
    let kept = RedactPick.clean(lines: [], faces: [], islands: icons, pictures: [row], size: size).map(\.rect)
    check(kept == icons, "a loose box around a row of icons gives way to the icons")
    let avatar = CGRect(x: 300, y: 300, width: 40, height: 40)
    let nested = RedactPick.clean(lines: [], faces: [], islands: [avatar], pictures: [avatar.insetBy(dx: -8, dy: -8)], size: size)
    check(nested.map(\.rect) == [avatar], "a loose box around one picture gives way to the tight one")
    check(RedactPick.clean(lines: [], faces: [], pictures: [CGRect(x: 10, y: 10, width: 300, height: 20)], size: size).isEmpty,
          "long thin strips aren't pictures")
}

private func pickWordTests() {
    let s = "mail  hidden@example.com\tnow"
    let words = RedactPick.wordRanges(s).map { String(s[$0]) }
    check(words == ["mail", "hidden@example.com", "now"], "words split on white space only")
    check(RedactPick.wordRanges("   ").isEmpty, "blank text has no words")
    let lineBox = CGRect(x: 0, y: 10, width: 100, height: 20)
    let r = RedactPick.estimate(RedactPick.wordRanges("ab cd")[1], in: "ab cd", line: lineBox)
    check(r == CGRect(x: 60, y: 10, width: 40, height: 20), "an estimated word box takes its share of the line")
}

private func pickDetailTests() {
    // A flat 100 × 60 grid with two squares far apart, and a third under a line of text.
    let w = 100, h = 60
    var gray = [UInt8](repeating: 30, count: w * h)
    func square(_ x0: Int, _ y0: Int, _ side: Int) {
        for y in y0..<(y0 + side) { for x in x0..<(x0 + side) { gray[y * w + x] = (x + y) % 2 == 0 ? 220 : 120 } }
    }
    square(5, 5, 12)
    square(60, 30, 16)
    square(40, 5, 10)
    let map = DetailMap(gray: gray, width: w, height: h, cell: 2)
    let text = [CGRect(x: 76, y: 6, width: 24, height: 24)]   // covers the third square, in source pixels
    let islands = map.islands(excluding: text)
    check(islands.count == 2, "two pictures on a flat background are two islands (\(islands))")
    check(islands.contains { $0.insetBy(dx: -3, dy: -3).contains(CGRect(x: 10, y: 10, width: 24, height: 24)) }
          && islands.contains { $0.insetBy(dx: -3, dy: -3).contains(CGRect(x: 120, y: 60, width: 32, height: 32)) },
          "islands hug their pictures, in source pixels")
    check(map.density(in: CGRect(x: 10, y: 10, width: 24, height: 24)) > 0.5 && map.density(in: CGRect(x: 0, y: 100, width: 60, height: 20)) == 0,
          "density tells detail from flat background")
    let flat = CGRect(x: 0, y: 80, width: 60, height: 40)
    check(RedactPick.clean(lines: [], faces: [], pictures: [flat], size: CGSize(width: 200, height: 120), detail: map).isEmpty,
          "a flat box isn't a picture")
}

private func swipeTests() {
    let first = line(100, 100, words: [0, 70, 140])     // 100…300 wide, 100…120 tall
    let below = line(100, 126, words: [0, 70]), beside = line(500, 104, words: [0, 70])
    let photo = RedactElement(kind: .image, rect: CGRect(x: 50, y: 50, width: 700, height: 300))
    func swipe(_ a: CGPoint, _ b: CGPoint, _ elements: [RedactElement]) -> CGRect {
        Mark(.marker, RedactPick.swipe(from: a, to: b, elements: elements, height: 16, in: pickBounds)).rect
    }
    let page = [photo, first, below, beside]
    let level = swipe(CGPoint(x: 130, y: 112), CGPoint(x: 210, y: 112), page)
    check(level.minX == 130 && level.maxX == 210, "a level swipe marks what it passed over: \(level)")
    check(level.contains(CGRect(x: 130, y: 100, width: 80, height: 20)) && level.height <= 26, "and is as tall as the line of text")
    for (from, to) in [(107.0, 118.0), (95, 97), (120, 104)] {
        let wobbly = swipe(CGPoint(x: 130, y: from), CGPoint(x: 210, y: to), page)
        check(wobbly == level, "an unsteady swipe on that line marks the same: \(wobbly)")
    }
    check(swipe(CGPoint(x: 210, y: 112), CGPoint(x: 130, y: 112), page) == level, "and so does one from right to left")
    for (from, to) in [(104.0, 226.0), (91, 237), (220, 110)] {
        let caught = swipe(CGPoint(x: from, y: 112), CGPoint(x: to, y: 112), page)
        check(caught.minX == 98 && caught.maxX == 232, "ends that nearly reach a word's edge take in the whole word: \(caught)")
    }
    let over = swipe(CGPoint(x: 40, y: 112), CGPoint(x: 400, y: 112), page)
    check(over.minX == 98 && over.maxX == 302, "a swipe past the ends of a line stops where its words do: \(over)")
    let row = swipe(CGPoint(x: 130, y: 112), CGPoint(x: 780, y: 112), page)
    check(row.minX == 130 && row.maxX == 632 && row.midY == first.rect.midY, "and one across a whole row marks from its label to its value: \(row)")
    check(swipe(CGPoint(x: 90, y: 125), CGPoint(x: 200, y: 134), page).midY == below.rect.midY, "the nearest line wins where two are close")
    check(swipe(CGPoint(x: 510, y: 108), CGPoint(x: 90, y: 108), page).midY == beside.rect.midY, "with two columns, it's the one the swipe began in")

    let empty = swipe(CGPoint(x: 110, y: 250), CGPoint(x: 220, y: 250), page)
    check(empty == CGRect(x: 110, y: 242, width: 110, height: 16), "with no text under it, a level swipe is a band: \(empty)")
    let edge = swipe(CGPoint(x: 110, y: 399), CGPoint(x: 220, y: 400), page)
    check(edge.height == 16 && edge.maxY == 400, "that stays in the picture: \(edge)")
    let tall = swipe(CGPoint(x: 90, y: 95), CGPoint(x: 310, y: 150), page)
    check(tall == CGRect(x: 90, y: 95, width: 220, height: 55), "a drag over two lines is the box it draws: \(tall)")
}

private func pickPump(_ seconds: TimeInterval = 3, until test: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !test() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    return test()
}

private func pickModelTests() {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 400, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let url = testHome.appendingPathComponent("pick.png")
    let model = PolishModel(url: url, image: rep.cgImage!)
    let first = line(100, 100, words: [0, 70, 140]), second = line(100, 200, words: [0, 70])
    var scans = 0
    model.detectElements = { _ in scans += 1; return [first, second] }
    let previousInk = model.ink
    defer { model.ink = previousInk }
    model.ink.redaction = .blur
    model.tool = .pick
    check(pickPump { model.elements != nil } && model.elements?.count == 2 && !model.findingElements, "picking the tool finds elements")
    model.tool = .select
    model.tool = .pick
    check(scans == 1, "the scan runs once per screenshot")

    model.pick(at: CGPoint(x: 110, y: 110), word: false)
    let mark = model.doc.marks.first
    check(model.doc.marks.count == 1 && mark?.kind == .redact && mark?.redaction == .blur && mark?.auto == false
          && mark?.rect == RedactPick.cover(first.rect, .text, in: pickBounds), "a click adds an ordinary redaction in the current style")
    model.pick(at: CGPoint(x: 110, y: 110), word: false)
    check(model.doc.marks.isEmpty, "a second click takes it off")
    model.undo()
    check(model.doc.marks.count == 1, "undo puts the cover back")
    model.undo()
    check(model.doc.marks.isEmpty, "undo takes the first cover off")
    let change = model.pick(band: CGRect(x: 150, y: 90, width: 10, height: 130), word: false)
    check(change.added.count == 2 && model.doc.marks.count == 2, "a drag covers both lines")
    model.undo()
    check(model.doc.marks.isEmpty, "a drag undoes as one step")
    model.redo()
    check(model.doc.marks.count == 2, "and redoes as one step")
    model.scope = .words
    check(model.elements?.count == 5, "Words exposes individual words without an Option key")
    model.scope = .images
    check(model.elements?.isEmpty == true, "Images excludes text")
    let swiped = Mark(.marker, model.swipe(from: CGPoint(x: 110, y: 110), to: CGPoint(x: 250, y: 110))).rect
    check(swiped.minY < first.rect.minY && swiped.maxY > first.rect.maxY, "a highlighter fits lines of text whatever Redact is set to")
    model.scope = .items
    check(scans == 1 && model.elements?.count == 2, "switching targets reuses the original scan")
    model.useInkForEffects()
    check(model.doc.effectCount == 0 && model.doc.marks.allSatisfy { $0.redaction == .solid },
          "one action upgrades all visual effects to ink")
    model.undo()
    check(model.doc.effectCount == 2, "the upgrade is one undo step")
    model.doc.marks = []
    model.ink.redaction = .solid
    model.pick(at: CGPoint(x: 110, y: 110), word: true)
    model.ink.redaction = .pixelate
    model.pick(at: CGPoint(x: 185, y: 110), word: false)
    check(model.doc.marks.contains { $0.redaction == .solid }, "a larger effect never discards an opaque word cover")
    model.showPane(.style)
    check(model.tool == .select && model.pane == .style, "leaving the redaction inspector stops covering items")
    let previousStyle = PolishPreset.last
    defer { PolishPreset.last = previousStyle }
    PolishPreset.last = PolishPreset.match.style
    model.beginRedacting(original: true)
    model.rememberStyle()
    check(PolishPreset.last == PolishPreset.match.style, "redacting does not reset the regular editor's style")
    check(model.tool == .pick && model.pane == .redact && model.doc.style.isPlain,
          "direct redaction opens the original image with manual picking active")
    check(PolishTool.allCases.filter { $0.key == PolishTool.pick.key }.count == 1, "the click-to-redact key is its own")
}

func redactPickTests() {
    pickPaddingTests()
    pickHitTests()
    pickDragTests()
    pickCleanTests()
    pickWordTests()
    pickDetailTests()
    swipeTests()
    pickModelTests()
}
