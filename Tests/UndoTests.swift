import AppKit
import SQLite3

private func until(_ limit: TimeInterval = 3, _ done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(limit)
    while Date() < end { if done() { return true }; RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    return done()
}

/// Deleting shows at once, can be taken back for a moment, and is real after that.
func undoTests() {
    let model = Model(), db = DB(), wait = Model.undoTime
    let browser = HistoryBrowser(model: model)
    model.historyChanged = { [weak browser] in browser?.reload() }
    defer { Model.undoTime = wait; db.deleteAll() }
    func fill(_ names: [String]) {
        db.deleteAll()
        for (i, name) in names.enumerated() {
            db.insertIfMissing(kind: "text", text: name, source: "Notes", hash: "t:" + sha(name), created: Date(timeIntervalSinceNow: -Double(i + 1)))
        }
        model.reload(); model.reloadRecent(); browser.reload()
    }
    func saved(_ name: String) -> Bool { DB().clip(hash: "t:" + sha(name)) != nil && DB.leaving.sql.isEmpty }
    let all = ["one", "two", "three", "four"]

    fill(all)
    Model.undoTime = 60
    model.selection = model.clips[1].id
    model.delete(model.clips[1])
    check(model.clips.map(\.text) == ["one", "three", "four"] && browser.clips.map(\.text) == ["one", "three", "four"]
          && model.recent.map(\.text) == ["one", "three", "four"], "a deleted item leaves every list at once")
    check(model.selected?.text == "three", "and the one after it is selected")
    model.delete(model.clips[0])
    check(model.leaving.map(\.clip.text) == ["two", "one"], "several can be on their way out")
    check(model.undoDelete()?.text == "one" && model.clips.map(\.text) == ["one", "three", "four"], "Undo brings back the last one")
    check(model.undoDelete()?.text == "two" && model.clips.map(\.text) == all && model.selected?.text == "two", "then the one before, where it was")
    check(model.undoDelete() == nil && all.allSatisfy(saved), "and then there's nothing left to undo, or lost")

    // From the History window, with the same undo.
    browser.selection = browser.clips[2].id
    browser.delete(browser.clips[2])
    check(browser.results.count == 3 && browser.selected?.text == "four" && model.leaving.count == 1, "History deletes the same way")
    check(browser.undoDelete() && browser.results.count == 4 && browser.selected?.text == "three", "and brings it back selected")
    check(!browser.undoDelete(), "once")

    // Time's up.
    Model.undoTime = 0.15
    model.delete(model.clips[3])
    check(until { DB().clip(hash: "t:" + sha("four")) == nil }, "it's really deleted once Undo is gone")
    check(until { DB.leaving.sql.isEmpty } && model.leaving.isEmpty && model.undoDelete() == nil, "and can't come back")
    check(DB().stamp(hash: "t:" + sha("four"))?.deleted == true, "linked devices delete it too")

    // Copied again while it was going: it stays.
    Model.undoTime = 0.3
    model.delete(model.clips[0])
    db.upsert(kind: "text", text: "one", file: nil, source: "Safari", hash: "t:" + sha("one"))
    model.reload()
    check(model.clips.first?.text == "one", "copying it again brings it back to the lists")
    check(until { model.leaving.isEmpty } && until { DB.leaving.sql.isEmpty } && saved("one"), "and the delete lets it be")

    // Quitting doesn't wait for the countdown.
    Model.undoTime = 60
    model.delete(model.clips.first { $0.text == "two" }!)
    model.finishDeleting(wait: true)
    check(DB().clip(hash: "t:" + sha("two")) == nil && model.leaving.isEmpty, "quitting finishes the delete")

    // Someone else holds the database for longer than anyone should.
    var writer: OpaquePointer?
    sqlite3_open(Paths.db.path, &writer)
    sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil)
    var blocked = 0.0
    let began = Date()
    model.delete(model.clips.first { $0.text == "three" }!)
    model.finishDeleting()
    blocked = Date().timeIntervalSince(began)
    check(blocked < 0.25, "a busy database never holds up the app, got \(blocked) s")
    check(until(6) { model.notice != nil }, "a delete that didn't happen says so")
    check(model.clips.contains { $0.text == "three" }, "and the item is back")
    sqlite3_exec(writer, "ROLLBACK", nil, nil, nil)
    sqlite3_close(writer)

    model.delete(model.clips.first { $0.text == "three" }!)
    model.clearHistory()
    check(model.clips.isEmpty && model.recent.isEmpty && model.leaving.isEmpty, "Clear all empties the lists at once")
    check(until { DB().clips().isEmpty && DB.leaving.sql.isEmpty }, "and history with them")

    // Clear all and quit at once, while something else is writing.
    fill(all)
    sqlite3_open(Paths.db.path, &writer)
    sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil)
    model.clearHistory()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { sqlite3_exec(writer, "ROLLBACK", nil, nil, nil); sqlite3_close(writer) }
    model.finishDeleting(wait: true)
    check(DB().clips().isEmpty, "quitting waits for Clear all")
}

/// Finding a picture by its text, from pixels to the row that shows it.
func pictureTests() {
    let db = DB()
    db.deleteAll()
    defer { db.deleteAll() }
    func picture(_ lines: [String], _ name: String) -> URL {
        let w = 900, h = 90 + lines.count * 70
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(.white)
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        for (i, line) in lines.enumerated() {
            (line as NSString).draw(at: NSPoint(x: 40, y: h - 90 - i * 70), withAttributes: [.font: NSFont.systemFont(ofSize: 38), .foregroundColor: NSColor.black])
        }
        NSGraphicsContext.restoreGraphicsState()
        let url = testHome.appendingPathComponent(name)
        try? PolishRenderer.png(c.makeImage()!)!.write(to: url)
        return url
    }
    func add(_ url: URL, ago: TimeInterval) -> Clip {
        db.insertIfMissing(kind: "file", text: url.path, source: "Screenshot", hash: "f:" + sha(url.path), created: Date(timeIntervalSinceNow: -ago))
        return db.clip(hash: "f:" + sha(url.path))!
    }
    let receipt = add(picture(["Studio lamp receipt", "Order 48213 shipped"], "Screenshot one.png"), ago: 20)
    let blank = add(picture([], "Screenshot two.png"), ago: 10)
    let text = PictureText.words(in: receipt)
    check(text?.contains("48213") == true && text?.localizedCaseInsensitiveContains("lamp receipt") == true, "a picture's text is read, got \(text ?? "nothing")")
    check(PictureText.words(in: blank) == "", "one without any says nothing")
    let gone = Clip(id: 9, kind: "file", text: "/nowhere/gone.png", file: nil, source: "Screenshot", created: Date(), hash: "f:gone")
    check(PictureText.words(in: gone) == "", "nor does one that's gone")
    let locked = picture(["secret"], "locked.png")
    chmod(locked.path, 0)
    check(PictureText.words(in: add(locked, ago: 5)) == nil, "one that can't be opened now is left for later")
    check(db.nextUnread(skipping: ["f:" + sha(locked.path)])?.hash == blank.hash, "without holding up the others")
    // However many can't be opened, the rest are read and there's no reason to start again.
    let more = (0..<4).map { i -> Clip in
        let url = testHome.appendingPathComponent("locked \(i).png")
        try? Data("x".utf8).write(to: url)
        chmod(url.path, 0)
        return add(url, ago: Double(i))
    }
    check(!PictureText.readWaiting(db, limit: 3), "a run that only met unreadable pictures doesn't ask for another")
    check(db.words(in: [receipt.hash])[receipt.hash]?.contains("48213") == true, "and still got to the older ones")
    check(PictureText.words(in: Clip(id: 9, kind: "file", text: "/Volumes/Not Connected/a.png", file: nil, source: "Downloads", created: Date(), hash: "f:drive")) == nil,
          "one on a drive that isn't connected is left for later")
    for c in more { db.delete(hash: c.hash) }
    db.delete(hash: "f:" + sha(locked.path))

    // A search in the panel and in History.
    db.saveWords(text ?? "", hash: receipt.hash)
    db.saveWords("", hash: blank.hash)
    let model = Model(), browser = HistoryBrowser(model: model)
    model.query = "48213"
    check(model.clips.map(\.hash) == [receipt.hash] && model.results.matches[receipt.hash]?.hit == "48213", "Quick Search finds it and shows where")
    browser.query = "receipt order"
    check(browser.clips.map(\.hash) == [receipt.hash] && browser.results.matches[receipt.hash]?.hit.lowercased() == "receipt order",
          "History does too, across a line break")
    model.query = "Screenshot"
    check(model.clips.count == 2 && model.results.matches.isEmpty, "a match by name or app is shown as usual")
    model.query = ""
    check(model.results.matches.isEmpty, "and so is everything without a search")

    func parts(_ text: String, _ query: String) -> [String]? { PictureMatch(text, query: query).map { [$0.before, $0.hit, $0.after] } }
    check(parts("Total due today is 42.50 EUR", "42.5") == ["…due today is ", "42.5", "0 EUR"], "a match starts at a word, got \(parts("Total due today is 42.50 EUR", "42.5") ?? [])")
    check(parts("Total", "tot") == ["", "Tot", "al"] && parts("a\n b", "A B") == ["", "a b", ""] && parts("abc", "x") == nil, "whatever the case or the spacing")

    // Copy Text makes a copy like any other.
    var picked: Clip?
    model.pickClip = { c, paste, _, done in picked = paste ? nil : c; done(true) }
    model.copyText(in: receipt)
    check(until { picked != nil } && picked?.kind == "text" && picked?.text == text, "Copy Text copies what was read")
    Prefs.set("text", false)
    picked = nil
    db.delete(hash: "t:" + sha(text ?? ""))
    model.copyText(in: receipt)
    check(until { picked != nil } && picked?.text == text && !db.exists(hash: "t:" + sha(text ?? "")), "with Copied text off it isn't saved")
    Prefs.set("text", true)
    model.copyText(in: blank)
    check(until { model.notice == "No text in that picture" }, "and says when there's none")

    let kept = PictureText.on
    PictureText.set(false)
    check(until { DB().words(in: [receipt.hash]).isEmpty } && !PictureText.on, "switching it off forgets the text")
    PictureText.on = kept
}
