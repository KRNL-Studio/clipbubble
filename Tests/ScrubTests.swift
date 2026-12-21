import Foundation
import SQLite3

/// Whether these words are in any of the database's files, the way someone reading the disk would find them.
private func onDisk(_ text: String) -> Bool {
    ["", "-wal", "-shm", "-journal"].contains {
        (try? Data(contentsOf: URL(fileURLWithPath: Paths.db.path + $0)))?.range(of: Data(text.utf8)) != nil
    }
}

private func until(_ limit: TimeInterval, _ done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(limit)
    while Date() < end { if done() { return true }; usleep(20_000) }
    return done()
}

func scrubTests() {
    let db = DB()
    db.deleteAll()
    @discardableResult func add(_ text: String, ago: TimeInterval = 10) -> String {
        db.insertIfMissing(kind: "text", text: text, source: "Notes", hash: "t:" + sha(text), created: Date(timeIntervalSinceNow: -ago))
        return "t:" + sha(text)
    }

    // Deleting something private takes it off the disk, short or long, and leaves the rest alone.
    let long = "PRIVATE-LONG-" + String(repeating: "abcdefgh ", count: 2000) + "PRIVATE-TAIL"
    let short = add("PRIVATE-SHORT"), kept = add("keep me")
    add(long)
    check(onDisk("PRIVATE-SHORT") && onDisk("PRIVATE-TAIL"), "saved text is in the database")
    check(db.delete(hash: short) && db.delete(hash: "t:" + sha(long)), "a delete says it worked")
    check(until(4) { !onDisk("PRIVATE-SHORT") && !onDisk("PRIVATE-LONG-") && !onDisk("PRIVATE-TAIL") }, "deleted text is gone from every file")
    check(db.exists(hash: kept) && onDisk("keep me"), "and the rest is still there")
    let quitting = add("PRIVATE-QUITTING")
    db.delete(hash: quitting)
    DB.scrubNow()
    check(!onDisk("PRIVATE-QUITTING"), "quitting right after a delete doesn't leave it for the next launch")
    add("PRIVATE-CLEARED")
    check(db.deleteAll() && !onDisk("PRIVATE-CLEARED") && !onDisk("keep me"), "Clear all leaves no text behind, at once")

    // A database from before that: what was deleted long ago goes too, once.
    var old: OpaquePointer?
    sqlite3_open(Paths.db.path, &old)
    sqlite3_exec(old, "PRAGMA secure_delete=OFF; PRAGMA user_version = 2;", nil, nil, nil)
    let filler = String(repeating: "x", count: 9000)
    sqlite3_exec(old, "INSERT INTO clips(kind,text,source,hash,created) VALUES('text','PRIVATE-OLD \(filler)','Notes','t:old',\(Date().timeIntervalSince1970))", nil, nil, nil)
    sqlite3_exec(old, "DELETE FROM clips WHERE hash = 't:old'; PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
    sqlite3_close(old)
    check(onDisk("PRIVATE-OLD"), "older versions left deleted text in the file")
    add("still here")
    db.prune()
    check(!onDisk("PRIVATE-OLD"), "the first cleanup after updating removes it")
    check(db.exists(hash: "t:" + sha("still here")), "without touching history")

    // Someone else is writing: say so, and change nothing.
    let busy = DB(timeout: 0.05)
    var writer: OpaquePointer?
    sqlite3_open(Paths.db.path, &writer)
    sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil)
    check(!busy.delete(hash: "t:" + sha("still here")) && !busy.deleteAll(), "a delete that couldn't happen says so")
    check(!busy.upsert(kind: "text", text: "later", file: nil, source: "Notes", hash: "t:later"), "and so does a save")
    check(busy.addMissing([.init(kind: "file", text: "/tmp/busy.png", source: "Downloads", hash: "f:busy", created: Date())]) == nil, "and an import")
    sqlite3_exec(writer, "ROLLBACK", nil, nil, nil)
    sqlite3_close(writer)
    check(db.exists(hash: "t:" + sha("still here")), "with everything still there")

    // Importing a folder: only what's new is written, and a deleted file stays deleted.
    let found = (0..<900).map { i in
        DB.Found(kind: "file", text: "/tmp/import/\(i).png", source: "Downloads", hash: "f:import-\(i)", created: Date(timeIntervalSinceNow: -Double(i) - 60))
    }
    check(db.addMissing(found) == 900, "a folder comes in whole")
    db.delete(hash: "f:import-7")
    var told = 0
    let hook = DB.changed
    DB.changed = { _ in told += 1 }
    let changes = { () -> Int32 in
        var h: OpaquePointer?; sqlite3_open(Paths.db.path, &h); defer { sqlite3_close(h) }
        return sqlite3_exec(h, "BEGIN IMMEDIATE", nil, nil, nil)
    }
    // Holding the write lock proves the second pass never asks for it.
    var lock: OpaquePointer?
    sqlite3_open(Paths.db.path, &lock)
    sqlite3_exec(lock, "BEGIN IMMEDIATE", nil, nil, nil)
    check(changes() == SQLITE_BUSY && busy.addMissing(found) == 0, "looking again changes nothing, even while someone else is writing")
    sqlite3_exec(lock, "ROLLBACK", nil, nil, nil)
    sqlite3_close(lock)
    check(told == 0 && !db.exists(hash: "f:import-7"), "tells nobody, and leaves a deleted file deleted")
    DB.changed = hook
    check(db.addMissing(found + [.init(kind: "file", text: "/tmp/import/new.png", source: "Downloads", hash: "f:import-new", created: Date())]) == 1,
          "a new file among them is added")

    // Undo: a row on its way out is hidden, not deleted, and copying it again keeps it.
    db.deleteAll()
    let going = add("going"), other = add("staying")
    let id = db.clip(hash: going)!.id, now = Date().timeIntervalSince1970
    DB.leaving.add(id, at: now)
    check(db.clips().map(\.hash) == [other] && !db.exists(hash: going) && db.clip(hash: going) != nil, "a delete that can be undone only hides the row")
    DB.leaving.remove([id])
    check(db.clips().count == 2, "undoing it brings the row back")
    DB.leaving.add(id, at: now)
    db.upsert(kind: "text", text: "going", file: nil, source: "Notes", hash: going, at: Date(timeIntervalSince1970: now + 1))
    check(db.clips().first?.hash == going, "copied again meanwhile, it shows")
    check(db.delete(ids: [id], at: now) && db.exists(hash: going), "and the delete leaves it")
    check(db.delete(ids: [db.clip(hash: other)!.id], at: now) && db.stamp(hash: other)?.time == now, "a delete counts from when it was asked for")
    DB.leaving.remove([id])

    // Text in pictures.
    let shot = "f:shot-words", pic = "i:pic-words"
    db.insertIfMissing(kind: "file", text: "/tmp/receipt.PNG", source: "Screenshot", hash: shot, created: Date(timeIntervalSinceNow: -5))
    db.upsert(kind: "image", text: "", file: "/tmp/pic.png", source: "Safari", hash: pic, at: Date(timeIntervalSinceNow: -3))
    check(db.nextUnread()?.hash == pic, "the newest picture is read first")
    db.saveWords("", hash: pic)
    check(db.nextUnread()?.hash == shot, "then the next, though the first had no text")
    db.saveWords("Order 100% confirmed\nCode 482_913", hash: shot)
    check(db.nextUnread() == nil, "until there's nothing left to read")
    check(db.clips(query: "482_913").map(\.hash) == [shot] && db.clips(query: "100% conf").map(\.hash) == [shot], "a picture is found by what it says")
    check(db.clips(query: "482x913").isEmpty && db.clips(kind: "text", query: "482_913").isEmpty, "literally, and within the filter")
    check(db.words(in: [shot, pic]) == [shot: "Order 100% confirmed\nCode 482_913"], "and its text can be shown")
    db.upsert(kind: "file", text: "/tmp/receipt.PNG", file: nil, source: "Screenshot", hash: shot)
    check(db.nextUnread()?.hash == shot && db.clips(query: "482_913").isEmpty, "a file saved over is read again")
    db.saveWords("PRIVATE-WORDS", hash: shot)
    db.delete(hash: shot)
    check(!db.saveWords("PRIVATE-WORDS", hash: shot) || db.words(in: [shot]).isEmpty, "a deleted picture's text isn't kept")
    check(until(4) { !onDisk("PRIVATE-WORDS") }, "on disk either")
    db.deleteAll()
}
