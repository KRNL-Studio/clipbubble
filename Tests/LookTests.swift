import AppKit
import ImageIO

/// The screenshot editor's backgrounds, frames and positions, and the two marks that read the picture under them.
func lookTests() {
    savedLookTests()
    choosingTests()
    paintingTests()
    colorTests()
    placeTests()
    photoTests()
    markerTests()
    loupeTests()
    lookModelTests()
}

private let size = CGSize(width: 400, height: 240)

private func picture(_ size: CGSize = size, _ draw: (CGContext) -> Void) -> CGImage {
    let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.translateBy(x: 0, y: size.height); ctx.scaleBy(x: 1, y: -1)
    draw(ctx)
    return ctx.makeImage()!
}

private func filled(_ color: RGBA, _ size: CGSize = size, _ spots: [(CGRect, RGBA)] = []) -> CGImage {
    picture(size) { ctx in
        for (rect, color) in [(CGRect(origin: .zero, size: size), color)] + spots { ctx.setFillColor(color.cg); ctx.fill(rect) }
    }
}

/// Every pixel, top left first, as 0–255 sRGB.
private struct Pixels {
    let width: Int, height: Int
    private var bytes: [UInt8]
    init(_ image: CGImage) {
        (width, height) = (image.width, image.height)
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    subscript(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        let i = (y * width + x) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]), Int(bytes[i + 3]))
    }
    var all: [(r: Int, g: Int, b: Int, a: Int)] { (0..<width * height).map { self[$0 % width, $0 / width] } }
    var data: [UInt8] { bytes }
}

private func document(_ style: PolishStyle, _ marks: [Mark] = []) -> PolishDoc {
    var doc = PolishDoc(source: URL(fileURLWithPath: "/look.png"), size: size, style: style)
    doc.marks = marks
    return doc
}

private func rendered(_ doc: PolishDoc, _ source: CGImage) -> Pixels? { PolishRenderer.render(doc, source: source).map(Pixels.init) }

// MARK: - Saved looks

private func savedLookTests() {
    // Exactly what 2.2 wrote.
    let old = #"{"background":{"gradient":{"_0":2}},"padding":0.08,"radius":0.02,"shadow":0.6,"frame":"light","size":"auto"}"#
    let style = try? JSONDecoder().decode(PolishStyle.self, from: Data(old.utf8))
    check(style == PolishStyle(background: .gradient(2), padding: 0.08, radius: 0.02, shadow: 0.6, frame: .light),
          "a look saved by an earlier version opens unchanged")
    check(style?.place == .center && style?.inset == 0, "with nothing new switched on")

    let newer = #"[{"name":"A","style":{"background":{"hologram":{}},"padding":0.12,"radius":0.02,"shadow":0.6,"frame":"brass","size":"auto"}},"#
        + #"{"name":"B","style":{"background":{"blurred":{}},"padding":0.05,"radius":0.02,"shadow":0.6,"frame":"dark","size":"square"}}]"#
    let list = try? JSONDecoder().decode([PolishPreset].self, from: Data(newer.utf8))
    check(list?.count == 2 && list?[0].style.padding == 0.12 && list?[0].style.frame == PolishStyle.Frame.none
          && list?[1].style.background == .blurred && list?[1].style.size == .square,
          "a look from a newer version keeps what's understood, and doesn't cost you the others")

    var wild = PolishStyle(background: .scene(Backdrop(.silk, .custom(RGBA(4, -1, .nan, 1)))), padding: 0.08, radius: 0.02, shadow: 0.6)
    (wild.inset, wild.grain, wild.soft) = (9, -3, .infinity)
    let sane = wild.sanitized
    check(sane.inset == 0.1 && sane.grain == 0 && sane.soft == PolishStyle().soft, "settings out of range are brought back")
    if case .scene(let scene) = sane.background, case .custom(let c) = scene.tint { check(c == RGBA(1, 0, 0, 1), "and so is a color") }
    else { check(false, "a painted background survives cleaning") }

    let mine = PolishStyle(background: .solid(.black), padding: 0.2)
    let saved = [PolishPreset(name: "Night", style: mine), PolishPreset(name: "Night 2", style: .init()), PolishPreset(name: "Launch", style: .init())]
    let kept = PolishPreset.besideBuiltIn(saved)
    check(kept.map(\.name) == ["Night 3", "Night 2", "Launch"] && kept[0].style == mine,
          "a look of yours with a built-in one's name keeps its style and gets a free name: \(kept.map(\.name))")
    check(Set(PolishPreset.builtIn.map(\.name)).count == PolishPreset.builtIn.count, "every built-in look has its own name")
    check(PolishPreset.builtIn.allSatisfy { $0.style.sanitized == $0.style }, "and settings the editor can show")
}

// MARK: - Choosing

private func choosingTests() {
    var style = PolishStyle.plain
    style.use(.scene(Backdrop(.silk)))
    check(style.padding > 0 && style.radius > 0 && style.shadow > 0, "a background on a bare picture makes room to be seen")
    style.padding = 0.03
    style.use(.scene(Backdrop(.dunes)))
    check(style.padding == 0.03, "but never changes room you set")
    style.place = .bottom
    style.use(.none)
    check(style.isPlain && style.place == .center, "taking it off leaves the bare picture")

    let ember = Backdrop.Tint.set("Ember")
    style.background = .scene(Backdrop(.folds, .picture, seed: 7))
    check(style.tinted(ember) == .scene(Backdrop(.folds, ember, seed: 7)), "new colors keep the shape and its arrangement")
    style.background = .solid(.black)
    check(style.tinted(ember) == .scene(Backdrop(.plain, ember)), "a plain color stays plain")
    style.background = .blurred
    check(style.tinted(ember) == .scene(Backdrop(.glow, ember)), "colors on something without any paint one")

    style.background = .scene(Backdrop(.glow, ember, seed: 9_999))
    check(style.shuffled == .scene(Backdrop(.glow, ember, seed: 0)), "shuffling starts over at the end")
    style.background = .scene(Backdrop(.plain, ember))
    check(style.shuffled == nil, "one flat color has nothing to shuffle")
    style.background = .gradient(1)
    check(style.shuffled == nil && style.ground == nil, "and a fade from before isn't any of the new ones")

    style.soft = 0.9
    style.use(.photo("a.heic"))
    check(style.soft == 0, "a photo starts sharp")
    style.soft = 0.3
    style.use(.photo("b.heic"))
    check(style.soft == 0.3, "another photo keeps the blur")
    style.use(.blurred)
    check(style.soft == 0.5, "and the screenshot behind itself starts blurred")
}

// MARK: - Painting

private func paintingTests() {
    let set = ColorSet.all[0], small = CGSize(width: 96, height: 64)
    func paint(_ b: Backdrop, _ size: CGSize = small, grain: CGFloat = 0) -> Pixels? { b.image(set, size: size, grain: grain).map(Pixels.init) }
    for kind in Backdrop.Kind.allCases {
        let one = paint(Backdrop(kind, seed: 3)), again = Backdrop(kind, seed: 3).image(set, size: CGSize(width: 97, height: 64), grain: 0)
        check(one?.width == 96 && one?.height == 64 && again?.width == 97, "\(kind) paints at the size asked for")
        check(one?.all.allSatisfy { $0.a == 255 } == true, "\(kind) covers the whole canvas")
        let other = paint(Backdrop(kind, seed: 4))
        check((one?.data == other?.data) == (kind == .plain), "shuffling \(kind) \(kind == .plain ? "changes nothing" : "changes it")")
    }
    // Past the small ones that are kept, so it really paints twice.
    let big = CGSize(width: 2400, height: 1700), silk = Backdrop(.silk, seed: 1)
    let first = silk.image(set, size: big, grain: 0.2).map(Pixels.init), second = silk.image(set, size: big, grain: 0.2).map(Pixels.init)
    check(first != nil && first?.data == second?.data, "the same background always comes out the same")
    let huge = silk.image(set, size: CGSize(width: 9000, height: 3000), grain: 0)
    check(huge?.width == 3200 && huge?.height == 1067, "a huge canvas is painted a little smaller: \(huge?.width ?? 0)×\(huge?.height ?? 0)")
    for bad in [CGSize.zero, CGSize(width: CGFloat.nan, height: 10), CGSize(width: 10, height: CGFloat.infinity)] {
        check(silk.image(set, size: bad, grain: 0) == nil, "no size, no painting")
    }
    let rough = paint(Backdrop(.plain), grain: 1), flat = paint(Backdrop(.plain))
    check(Set(flat?.all.map { $0.r } ?? []).count == 1, "a plain color without grain is one color")
    check(Set(rough?.all.map { $0.r } ?? []).count > 4, "and grain gives it texture")
    let tile = Backdrop(.dots).tile(picture: set, size: CGSize(width: 106, height: 76))
    check(tile?.width == 106 && tile?.height == 76, "a button's picture fits the button")
}

// MARK: - Colors

private func colorTests() {
    for set in ColorSet.all {
        let light = set.colors.map { OKLab($0).l }
        check(set.colors.count == 5 && light == light.sorted(), "\(set.name) runs from dark to light")
    }
    check(Set(ColorSet.all.map(\.name)).count == ColorSet.all.count, "every color set has its own name")
    for color in [RGBA(hex: 0xED5017), RGBA(hex: 0x101820), RGBA(hex: 0xF4F0E6), RGBA(hex: 0x3A7BD5), .black, .white] {
        let set = ColorSet(around: color)
        check(set.colors[set.flat] == color, "a set around one color keeps that color exactly")
        check(set.colors.allSatisfy { [$0.r, $0.g, $0.b].allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 } }, "and only has colors a screen can show")
    }

    func hue(_ image: CGImage) -> (hue: Float, chroma: Float) { let c = OKLab(ColorSet(picture: image).colors[2]); return (c.hue, c.chroma) }
    func near(_ a: Float, _ b: Float) -> Bool { abs(remainderf(a - b, 2 * .pi)) < 0.35 }
    let blue = RGBA(hex: 0x2458E6), orange = RGBA(hex: 0xED5017)
    check(near(hue(filled(blue)).hue, OKLab(blue).hue), "a blue screenshot gets blue")
    let page = filled(.white, size, [(CGRect(x: 20, y: 20, width: 24, height: 24), orange)])
    check(near(hue(page).hue, OKLab(orange).hue) && hue(page).chroma > 0.1, "one orange logo on a white page is enough")
    check(hue(filled(.white)).chroma < 0.03 && hue(filled(RGBA(0.1, 0.1, 0.1))).chroma < 0.03, "a gray screenshot stays quiet")
    check(ColorSet(picture: page, for: PolishStyle(background: .blurred)) == nil, "the colors aren't worked out when nothing uses them")
}

// MARK: - Position, inset and glass

private func placeTests() {
    let scene = PolishStyle.Background.scene(Backdrop(.glow, .set("Ember")))
    for place in PolishStyle.Place.allCases {
        for shape in [PolishStyle.Size.auto, .square, .x] {
            var style = PolishStyle(background: scene, padding: 0.1, radius: 0.03, shadow: 0, size: shape)
            style.place = place
            let L = PolishLayout(doc: document(style)), c = L.card, all = CGRect(origin: .zero, size: L.canvas)
            check(all.contains(c) && (c.minX == 0) == (place.x < 0) && (c.maxX == all.maxX) == (place.x > 0)
                  && (c.minY == 0) == (place.y < 0) && (c.maxY == all.maxY) == (place.y > 0), "\(place) in \(shape) touches just the edges it names")
            check(place.x != 0 || abs(c.midX - all.midX) <= 1, "\(place) in \(shape) is centered across")
            check(place.y != 0 || abs(c.midY - all.midY) <= 1, "\(place) in \(shape) is centered down")
            // A corner is only square where it runs off the canvas.
            for (x, y, side) in [(c.minX, c.minY, (-1, -1)), (c.maxX, c.minY, (1, -1)), (c.minX, c.maxY, (-1, 1)), (c.maxX, c.maxY, (1, 1))] {
                let square = L.outline().contains(CGPoint(x: x - CGFloat(side.0) * 0.6, y: y - CGFloat(side.1) * 0.6))
                check(square == (place.x == side.0 || place.y == side.1), "\(place) in \(shape) rounds the corners you can see")
            }
        }
    }
    var bare = PolishStyle.plain
    bare.place = .topLeft
    check(PolishLayout(doc: document(bare)) == PolishLayout(doc: document(.plain)), "with no room around it, there's nowhere to move")

    var inset = PolishStyle(background: scene, padding: 0.1, radius: 0.02, shadow: 0)
    inset.inset = 0.05
    let L = PolishLayout(doc: document(inset))
    check(L.image == L.card.insetBy(dx: 20, dy: 20) && L.image.size == size, "an inset puts the same room on every side of the picture")
    let green = RGBA(hex: 0x1E8449), out = rendered(document(inset), filled(green, size, [(CGRect(x: 100, y: 60, width: 200, height: 120), .white)]))
    let edge = out?[Int(L.card.minX) + 8, Int(L.card.midY)]
    check(edge.map { abs($0.r - 0x1E) < 4 && abs($0.g - 0x84) < 4 && abs($0.b - 0x49) < 4 } == true, "in the color of the picture's own edge: \(edge as Any)")

    let glass = PolishStyle(background: scene, padding: 0.1, radius: 0.02, shadow: 0, frame: .glass), G = PolishLayout(doc: document(glass))
    check(G.rim > 0 && G.rim < G.card.minX && G.titleBar == 0, "glass lies in the padding and has no title bar")
    var none = glass
    none.frame = .none
    let source = filled(.black)
    if let with = rendered(document(glass), source), let without = rendered(document(none), source) {
        let x = Int(G.card.minX - G.rim / 2), y = Int(G.card.midY)
        check(with[x, y].b > without[x, y].b + 20, "and lets the background through, lighter")
        check(with[2, 2] == without[2, 2], "without touching the rest of it")
    } else { check(false, "a glass frame renders") }
}

// MARK: - Photos

private func photoTests() {
    let folder = testHome.appendingPathComponent("photos-\(UUID())", isDirectory: true), before = PhotoBackdrop.folder
    PhotoBackdrop.folder = folder
    defer { PhotoBackdrop.folder = before; try? FileManager.default.removeItem(at: folder) }
    try? FileManager.default.createDirectory(at: testHome, withIntermediateDirectories: true)
    let file = testHome.appendingPathComponent("beach.jpg")
    let data = NSMutableData()
    if let out = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) {
        CGImageDestinationAddImage(out, filled(RGBA(hex: 0x2E86C1), CGSize(width: 600, height: 300)),
                                   [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N"]] as CFDictionary)
        CGImageDestinationFinalize(out)
    }
    try? (data as Data).write(to: file)

    guard let name = PhotoBackdrop.add(file) else { check(false, "a picture can be added"); return }
    check(PhotoBackdrop.recent == [name] && PhotoBackdrop.image(name, side: 200)?.width == 240, "an added picture is kept")
    let info = PhotoBackdrop.url(name).flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
    check(info != nil && info?[kCGImagePropertyGPSDictionary] == nil, "without where it was taken")
    try? FileManager.default.removeItem(at: file)
    var style = PolishStyle(background: .photo(name), padding: 0.1, shadow: 0)
    style.soft = 0
    let shown = rendered(document(style), filled(.white))?[4, 4]
    check(shown.map { abs($0.r - 0x2E) < 10 && abs($0.g - 0x86) < 10 && abs($0.b - 0xC1) < 10 } == true, "and still shows after the original is gone: \(shown as Any)")

    let note = testHome.appendingPathComponent("note.txt")
    try? "not a picture".write(to: note, atomically: true, encoding: .utf8)
    check(PhotoBackdrop.add(note) == nil && PhotoBackdrop.recent == [name], "something that isn't a picture is turned down")
    for bad in ["", "..", "../clips.sqlite", "/etc/hosts", ".hidden"] { check(PhotoBackdrop.url(bad) == nil, "a stored name can't reach outside the folder: \(bad)") }

    for _ in 0..<(PhotoBackdrop.keep + 2) {
        try? (data as Data).write(to: file)
        _ = PhotoBackdrop.add(file, keeping: [name])
    }
    check(PhotoBackdrop.recent.count == PhotoBackdrop.keep + 1 && PhotoBackdrop.recent.contains(name),
          "old pictures are cleared out, but never one a saved look uses: \(PhotoBackdrop.recent.count)")
    style.background = .photo("gone.heic")
    let missing = rendered(document(style), filled(.white))?[4, 4]
    check(missing.map { $0.a == 255 && $0.r < 60 } == true, "a missing picture leaves a dark background, not a hole")
}

// MARK: - Highlighter and magnifier

private func markerTests() {
    let word = CGRect(x: 100, y: 100, width: 40, height: 20)
    for (page, ink) in [(RGBA.white, RGBA.black), (RGBA(hex: 0x14161A), RGBA.white)] {
        let mark = Mark(.marker, [CGPoint(x: 80, y: 90), CGPoint(x: 160, y: 130)])
        var yellow = mark
        yellow.color = Mark.markerColor
        guard let out = rendered(document(.plain, [yellow]), filled(page, size, [(word, ink)])) else { check(false, "a highlight renders"); continue }
        let on = out[90, 110], text = out[120, 110], away = out[20, 20]
        check(on.r > on.b + 40, "a highlight shows on a \(page == .white ? "light" : "dark") page: \(on)")
        check(abs((text.r + text.g) - (on.r + on.g)) > 180, "and the word under it stays readable: \(text) on \(on)")
        check(abs(away.r - Int(page.r * 255)) < 3, "with the rest left alone")
    }
}

private func loupeTests() {
    // A 10-pixel square in the middle of the glass.
    let dot = CGRect(x: 195, y: 115, width: 10, height: 10)
    var glass = Mark(.loupe, [CGPoint(x: 140, y: 60), CGPoint(x: 260, y: 180)])
    glass.color = .white
    for zoom in [2, 4] as [CGFloat] {
        glass.size = zoom
        guard let out = rendered(document(.plain, [glass]), filled(.white, size, [(dot, .black)])) else { check(false, "a magnifier renders"); continue }
        let wide = (150..<250).filter { out[$0, 120].r < 128 }.count
        check(abs(wide - Int(10 * zoom)) <= 2, "\(Int(zoom))× makes ten pixels \(Int(10 * zoom)): \(wide)")
    }

    // Covered pixels must not show in the glass, wherever the cover sits and however it's drawn.
    let secret = CGRect(x: 180, y: 110, width: 40, height: 20), red = RGBA(1, 0, 0), source = filled(.white, size, [(secret, red)])
    func reddest(_ marks: [Mark], _ style: PolishStyle = .plain) -> Int {
        rendered(document(style, marks), source)?.all.map { $0.r - max($0.g, $0.b) }.max() ?? 255
    }
    glass.size = 3
    check(reddest([glass]) > 200, "the check can see an uncovered secret")
    var cover = Mark(.redact, [secret.insetBy(dx: -4, dy: -4).origin, CGPoint(x: secret.maxX + 4, y: secret.maxY + 4)])
    cover.color = Mark.inkColor
    check(reddest([cover, glass]) < 40, "a magnifier over a cover shows the cover: \(reddest([cover, glass]))")
    check(reddest([glass, cover]) < 40, "in either order: \(reddest([glass, cover]))")
    var framed = PolishPreset.builtIn[3].style
    framed.background = .solid(.black)
    framed.frame = .none
    check(reddest([cover, glass], framed) < 40, "and inside a styled frame: \(reddest([cover, glass], framed))")
    // The same through what the editor itself draws, which reads the original picture.
    let doc = document(.plain, [glass, cover]), L = PolishLayout(doc: doc)
    let live = picture { ctx in MarkPainter.draw(doc.marks, doc: doc, source: source, layout: L, in: ctx) }
    check(Pixels(live).all.allSatisfy { $0.r - max($0.g, $0.b) < 40 }, "and on the canvas while you edit")

    // Against an edge it looks further in, and it never needs to see past the picture.
    var corner = Mark(.loupe, [CGPoint(x: -40, y: -40), CGPoint(x: 40, y: 40)])
    corner.size = 2
    corner.color = .white
    check(rendered(document(.plain, [corner]), filled(.black)).map { $0[12, 12].r < 20 } == true, "a magnifier in a corner isn't empty")
    for size in [CGFloat.nan, 0, 900] {
        corner.size = size
        check(rendered(document(.plain, [corner]), source) != nil, "a zoom of \(size) is brought back in range")
    }
}

// MARK: - The editor

private func lookModelTests() {
    let last = PolishPreset.last
    defer { PolishPreset.last = last }
    let model = PolishModel(url: testHome.appendingPathComponent("look.png"), image: filled(RGBA(hex: 0x2458E6)))
    model.doc.style = .plain
    model.choose(.scene(.silk))
    check(model.ground == .scene(.silk) && model.tint == .picture && model.doc.style.padding > 0, "picking a background turns it on in the screenshot's colors")
    model.choose(.set("Moss"))
    model.shuffle()
    check(model.doc.style.background == .scene(Backdrop(.silk, .set("Moss"), seed: 1)), "colors and shuffle change only their own part")
    model.choose(.scene(.dots))
    check(model.tint == .set("Moss"), "another background keeps the colors")
    model.choose(PolishStyle.Ground.none)
    check(model.doc.style.isPlain && !model.canShuffle, "None leaves the bare screenshot")
    model.choose(.scene(.horizon))
    check(model.tint == .set("Moss"), "and the colors are remembered for the next one")
    let before = model.doc
    model.shuffle()
    model.undo()
    check(model.doc.style.background == before.style.background, "a shuffle can be undone")

    let glass = model.newMark(.loupe, at: CGPoint(x: 50, y: 50)), ink = model.newMark(.marker, at: .zero), arrow = model.newMark(.arrow, at: .zero)
    check(Mark.zoom.contains(glass.size) && glass.color == .white, "a magnifier starts at a zoom, not a font size")
    check(Mark.markerColors.contains(ink.color) && !Mark.markerColors.contains(arrow.color), "a highlighter has its own color, and arrows keep theirs")
}
