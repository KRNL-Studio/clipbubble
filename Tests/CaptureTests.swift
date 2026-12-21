import AppKit
import SQLite3

extension Capture.Input {
    /// Someone at the Mac who just pressed ⌘C, and a tool that wrote to the clipboard on its own.
    static let atWork = Capture.Input(idle: { 0 }, hand: { 0 }, command: { true })
    static let unattended = Capture.Input(idle: { 0 }, hand: { .infinity }, command: { false })
}

/// A real Capture on a clipboard of its own.
private final class Clipboard {
    let board = NSPasteboard(name: .init("clipbubble-capture-" + UUID().uuidString))
    let db = DB()
    private(set) var capture: Capture!
    private let lock = NSLock()
    private var told: [Bool] = []
    var copied: Int { lock.withLock { told.filter { $0 }.count } }
    var quiet: Int { lock.withLock { told.filter { !$0 }.count } }

    init(_ input: Capture.Input = .atWork) {
        db.deleteAll()
        // One clipboard's own change must not pass for another's: they all count from the start.
        Capture.ignoreChange(-1, hash: "")
        capture = Capture(board: board, input: input) { [weak self] c in
            guard let self else { return }
            self.lock.withLock { self.told.append(c) }
        }
        pause(0.2)
    }

    deinit { board.releaseGlobally() }

    func put(_ text: String, type: String? = nil) {
        board.clearContents()
        board.setString(text, forType: .string)
        if let type { board.setString("", forType: .init(type)) }
    }

    func has(_ text: String) -> Bool { db.exists(hash: "t:" + sha(text)) }
    var history: [String] { db.clips(limit: 50).map(\.text) }
}

private func pause(_ s: TimeInterval) { usleep(UInt32(s * 1_000_000)) }

private func until(_ limit: TimeInterval = 4, _ done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(limit)
    while Date() < end { if done() { return true }; usleep(10_000) }
    return done()
}

/// Holds the write lock on history, the way another process (an agent, a sync) can.
private final class Writer {
    private var h: OpaquePointer?
    init() { sqlite3_open(Paths.db.path, &h); sqlite3_busy_timeout(h, 3000); sqlite3_exec(h, "BEGIN IMMEDIATE", nil, nil, nil) }
    func release() { sqlite3_exec(h, "COMMIT", nil, nil, nil); sqlite3_close(h); h = nil }
}

/// Answers a request for its text and remembers when that was, like a tool that takes the request as its paste.
private final class Promise: NSObject, NSPasteboardItemDataProvider {
    let text: String
    private let lock = NSLock()
    private var at: Date?
    var asked: Date? { lock.withLock { at } }
    init(_ text: String) { self.text = text }
    func pasteboard(_ p: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        lock.withLock { if at == nil { at = Date() } }
        if stall > 0 { usleep(UInt32(stall * 1_000_000)) }
        item.setString(text, forType: type)
    }
    /// How long the app takes to answer.
    var stall: TimeInterval = 0
}

private func picture(_ gray: CGFloat) -> Data {
    let c = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.setFillColor(CGColor(gray: gray, alpha: 1))
    c.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
    return PolishRenderer.png(c.makeImage()!)!
}

func captureTests() {
    // Several things copied quickly, one after another. Every one of them counts, in order, whatever the rhythm.
    for gap in [0.45, 0.6, 0.8] {
        let c = Clipboard()
        let items = (1...6).map { "quick \(gap) number \($0), alpha\($0)" }
        for item in items { c.put(item); pause(gap) }
        check(until { c.copied == items.count }, "copies \(gap) s apart are each announced once, got \(c.copied)")
        check(c.history == items.reversed(), "copies \(gap) s apart are all kept in order, got \(c.history)")
    }

    // The time and the app are from when it was copied, not from when it was read.
    do {
        let c = Clipboard(.unattended), at = Date()
        c.put("timed")
        check(until { c.has("timed") }, "a copy nobody made by hand is saved too")
        let created = c.db.clip(hash: "t:" + sha("timed"))!.created
        check(created.timeIntervalSince(at) < 0.35, "its time is when it was copied, \(created.timeIntervalSince(at)) s off")
        check(Date().timeIntervalSince(at) > 0.6, "and it was left alone until it settled")
    }

    // Paste-through: text goes on the clipboard, is pasted, and the old contents come back.
    do {
        let c = Clipboard()
        c.put("mine")
        check(until { c.copied == 1 }, "a copy is announced")
        var deletes = 0
        let hook = DB.changed
        DB.changed = { _ in deletes += 1 }
        c.put("dictated"); pause(0.4); c.put("mine"); pause(1.4)
        check(!c.has("dictated") && c.history == ["mine"], "text that's pasted through never reaches history, got \(c.history)")
        check(c.copied == 1 && c.quiet == 0 && deletes == 0, "or the bubble, or a linked device")
        DB.changed = hook
        c.put("slow dictation"); pause(1.1); c.put("mine")
        check(until { c.quiet == 1 && !c.has("slow dictation") }, "one that had settled is taken out again")
        check(c.history == ["mine"], "and what was there before stays, got \(c.history)")
    }

    // Two quick copies right after a screenshot was put on the clipboard are both kept.
    do {
        let c = Clipboard()
        c.board.clearContents()
        c.board.setData(picture(0.4), forType: .png)
        Capture.ignoreChange(c.board.changeCount, hash: "f:shot")
        pause(0.9)
        c.put("first after a shot"); pause(0.45); c.put("second after a shot")
        check(until { c.copied == 2 }, "two quick copies after a screenshot are both kept, got \(c.history)")
    }

    // Never the first to ask for text that a tool is about to paste.
    do {
        let c = Clipboard()
        let promise = Promise("spoken words"), item = NSPasteboardItem()
        item.setDataProvider(promise, forTypes: [.string])
        let at = Date()
        c.board.clearContents()
        c.board.writeObjects([item])
        // The provider is called on this thread's run loop.
        while promise.asked == nil, Date().timeIntervalSince(at) < 3 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        check(promise.asked.map { $0.timeIntervalSince(at) >= 0.25 } == true,
              "a paste has a quarter of a second before anything is read, got \(promise.asked?.timeIntervalSince(at) ?? -1)")
        let marked = Promise("transient words"), secret = NSPasteboardItem()
        secret.setDataProvider(marked, forTypes: [.string])
        secret.setString("", forType: .init("org.nspasteboard.TransientType"))
        c.board.clearContents()
        c.board.writeObjects([secret])
        RunLoop.current.run(until: Date().addingTimeInterval(1.3))
        check(marked.asked == nil, "text marked as passing through is never asked for")
    }

    // An app can empty the clipboard and take its time to fill it, which doesn't count as another change.
    do {
        let c = Clipboard()
        c.put("before the big one"); pause(0.45)
        c.board.clearContents(); pause(1.1)
        check(c.history == ["before the big one"], "an emptied clipboard changes nothing, got \(c.history)")
        c.board.setString("a big selection", forType: .string)
        check(until { c.copied == 2 }, "a copy that takes a while to arrive is kept, got \(c.history)")
        pause(0.3)
        check(c.history == ["a big selection", "before the big one"], "once, got \(c.history)")
    }

    // Secrets are skipped, and don't take the copy before them down with them.
    do {
        let c = Clipboard()
        c.put("before the secret"); pause(0.45)
        c.put("hunter2", type: "org.nspasteboard.ConcealedType"); pause(1.2)
        check(c.history == ["before the secret"], "a copy right before a password is kept, the password isn't, got \(c.history)")
    }

    // Copy-on-select: a word, then its line.
    do {
        let c = Clipboard()
        c.put("word"); pause(0.42)
        c.put("a line with a word in it")
        check(until { c.has("a line with a word in it") }, "the final selection is kept")
        pause(0.3)
        check(!c.has("word"), "a selection that grew leaves one item, got \(c.history)")
    }

    // Looking at history doesn't wait for a copy to settle, and quitting doesn't lose it.
    do {
        let c = Clipboard()
        c.put("just now"); pause(0.45)
        check(!c.has("just now"), "a fresh copy hasn't settled yet")
        c.capture.flush()
        check(until(0.1) { c.has("just now") }, "but it's there once someone looks")
        c.put("last words")
        c.capture.finish()
        check(c.has("last words"), "and a copy made right before quitting is saved")
        let stuck = Promise("never mind"), item = NSPasteboardItem()
        stuck.stall = 2.5
        item.setDataProvider(stuck, forTypes: [.string])
        c.board.clearContents()
        c.board.writeObjects([item])
        let began = Date()
        c.capture.finish(within: 0.5)
        let took = Date().timeIntervalSince(began)
        check(took < 1.5, "an app that stopped answering doesn't hold up quitting, got \(took) s")
        RunLoop.current.run(until: Date().addingTimeInterval(2.6))
    }

    // A picture that can't be written doesn't keep the copies after it out of history.
    do {
        let c = Clipboard(), images = Paths.images.path
        chmod(images, 0o500)
        c.board.clearContents()
        c.board.setData(picture(0.2), forType: .png)
        pause(0.9)
        c.put("after the picture")
        check(until { c.has("after the picture") }, "a copy after a picture that can't be written is saved")
        check(until { c.copied == 1 } && c.history == ["after the picture"], "and the picture isn't announced, got \(c.copied)")
        chmod(images, 0o700)
    }

    // Another process is writing. The copy waits for it, and is only announced once it's saved.
    do {
        let c = Clipboard(), writer = Writer()
        c.put("while busy one"); pause(0.7)
        c.put("while busy two"); pause(1.2)
        check(c.copied == 0, "a copy that isn't saved yet isn't announced")
        writer.release()
        check(until { c.copied == 2 }, "it's announced once history could take it, got \(c.copied)")
        check(c.history == ["while busy two", "while busy one"], "with nothing lost and the order kept, got \(c.history)")
    }

    // An agent puts an item from history on the clipboard, in a process of its own.
    do {
        let c = Clipboard()
        let shot = testHome.appendingPathComponent("agent shot.png")
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 6, pixelsHigh: 6, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try? rep.representation(using: .png, properties: [:])!.write(to: shot)
        let hash = "f:" + sha(shot.path)
        c.db.insertIfMissing(kind: "file", text: shot.path, source: "Screenshot", hash: hash, created: Date(timeIntervalSinceNow: -60))
        c.db.insertIfMissing(kind: "text", text: "newer", source: "Notes", hash: "t:" + sha("newer"), created: Date(timeIntervalSinceNow: -30))
        check(Board.write(c.db.clip(hash: hash)!, to: c.board), "an agent can copy a screenshot")
        check(c.board.data(forType: .png) != nil, "as an image that pastes")
        check(until { c.copied == 1 }, "which counts as a copy")
        check(c.db.clips(limit: 9).map(\.hash) == [hash, "t:" + sha("newer")], "and moves the screenshot up instead of saving it twice")
    }
    DB().deleteAll()
}

/// A paste-through when what's put back isn't something history knows by that name: it was there before ClipBubble started,
/// it's a password, it's the picture of a screenshot, or it's an item that was picked.
func pasteThroughTests() {
    let board = NSPasteboard(name: .init("clipbubble-capture-" + UUID().uuidString)), db = DB()
    let shot = testHome.appendingPathComponent("restored shot.png"), item = "t:" + sha("an item")
    try? picture(0.5).write(to: shot)
    func fill(_ before: String) {
        board.clearContents()
        switch before {
        case "a screenshot": board.setData(picture(0.5), forType: .png)
        case "a password": board.setString("hunter2", forType: .string); board.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        case "an item": Board.write(db.clip(hash: item)!, to: board)
        default: board.setString("from before", forType: .string)
        }
    }
    for before in ["something from before launch", "a password", "a screenshot", "an item"] {
        for stay in [0.3, 0.5] {
            db.deleteAll()
            db.insertIfMissing(kind: "text", text: "an item", source: "Notes", hash: item, created: Date())
            board.clearContents()
            if before.hasPrefix("something") { fill(before) }
            let capture = Capture(board: board, input: .atWork) { _ in }
            pause(0.15)
            if !before.hasPrefix("something") {
                fill(before)
                if before == "a screenshot" {
                    db.insertIfMissing(kind: "file", text: shot.path, source: "Screenshot", hash: "f:" + sha(shot.path), created: Date())
                    Capture.ignoreChange(board.changeCount, hash: "f:" + sha(shot.path))
                }
                pause(0.9)
            }
            let known = db.clips().map(\.hash)
            board.clearContents()
            board.setString("dictated", forType: .string)
            pause(stay)
            fill(before)
            pause(1)
            check(!db.exists(hash: "t:" + sha("dictated")), "text pasted through \(before) for \(stay) s isn't kept")
            if !before.hasPrefix("something") { check(db.clips().map(\.hash) == known, "and \(before) isn't saved again") }
            withExtendedLifetime(capture) {}
        }
    }
    board.releaseGlobally()
    DB().deleteAll()
}
