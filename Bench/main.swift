import AppKit
import SQLite3
import SwiftUI
@testable import ClipBubbleApp

// Times the app's own code on made-up history. `./bench.sh` builds it the way a release is built and runs it;
// Bench/README.md says how to compare two versions. Nothing here reads or writes your real history.

isolateTestDefaults()
keepTestsOffscreen()
signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)

let arguments = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? { arguments.first { $0.hasPrefix("--\(name)=") }.map { String($0.dropFirst(name.count + 3)) } }
let only = arguments.filter { !$0.hasPrefix("-") }
/// `--drag=name` repeats one thing for a few seconds, for a profiler. See Bench/README.md.
let onlyDrag = option("drag")
/// `--instructions` counts this thread's instructions, in millions, instead of its milliseconds. A busy Mac makes even
/// CPU time two or three times longer, but not this, so it's what to compare two versions by.
let countInstructions = arguments.contains("--instructions")
let sizes = (option("sizes") ?? "300,3000,20000").split(separator: ",").compactMap { Int($0) }

let home = FileManager.default.temporaryDirectory.appendingPathComponent("clipbubble-bench-\(getpid())")
setenv("CLIPBUBBLE_HOME", home.path, 1)
setenv("CLIPBUBBLE_DOWNLOADS", home.appendingPathComponent("Downloads").path, 1)
defer { try? FileManager.default.removeItem(at: home) }
// A run that was stopped halfway leaves its pictures behind, up to 2.5 GB of them.
for old in (try? FileManager.default.contentsOfDirectory(at: home.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? [] {
    guard old.lastPathComponent.hasPrefix("clipbubble-bench-"), let pid = pid_t(old.lastPathComponent.dropFirst(17)),
          kill(pid, 0) != 0, errno == ESRCH else { continue }
    try? FileManager.default.removeItem(at: old)
}

// MARK: - Measuring

struct Timing { let name: String, ms: [Double] }
var results: [Timing] = []

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
/// What gets timed: the clock on the wall, or for work that's all on this thread, the CPU time it takes. That stays
/// the same however busy the Mac is.
var clock: () -> Double = countInstructions ? threadTime : now
func time(_ body: () -> Void) -> Double { let t = clock(); body(); return clock() - t }

func report(_ name: String, _ ms: [Double], unit: String = countInstructions ? "M" : "ms") {
    let s = ms.sorted()
    guard !s.isEmpty else { return }
    let median = s[s.count / 2], p95 = s[min(s.count - 1, Int(Double(s.count) * 0.95))]
    results.append(Timing(name: name, ms: ms))
    func f(_ v: Double) -> String { String(format: v < 10 ? "%10.3f" : "%10.1f", v) }
    print(name.padding(toLength: 62, withPad: " ", startingAt: 0) + f(median) + f(p95) + f(s.last!) + "  \(unit)  n=\(s.count)")
}

func measure(_ name: String, _ n: Int = 20, warm: Int = 1, _ body: () -> Void) {
    for _ in 0..<warm { autoreleasepool(invoking: body) }
    report(name, (0..<n).map { _ in time { autoreleasepool(invoking: body) } })
}

/// How long each of `pump`'s passes that did something took: one for each frame of an animation.
var passes: [Double] = []

/// Runs the main thread's work until `done`, or gives up. Returns how long the longest single stretch of work took.
@discardableResult
func pump(_ limit: Double = 5, until done: () -> Bool) -> Double {
    let end = now() + limit * 1000
    var longest = 0.0
    while !done(), now() < end {
        let t = clock()
        _ = CFRunLoopRunInMode(.defaultMode, 0, true)
        let took = clock() - t
        longest = max(longest, took)
        if took > (countInstructions ? 1 : 0.15) { passes.append(took) }
        if !done() { usleep(200) }
    }
    return longest
}

func footprint() -> Double {
    var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let ok = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return ok == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
}

func cpu() -> Double {
    var r = rusage()
    getrusage(RUSAGE_SELF, &r)
    return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1000 + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1000
}

private let selfCounts = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "thread_selfcounts")
    .map { unsafeBitCast($0, to: (@convention(c) (UInt32, UnsafeMutableRawPointer, Int) -> Int32).self) }

/// How much work this thread has done, whatever else the Mac is busy with.
func threadTime() -> Double {
    var counts: [UInt64] = [0, 0]   // instructions, cycles
    if countInstructions, let selfCounts, selfCounts(1, &counts, 16) == 0 { return Double(counts[0]) / 1e6 }
    return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6
}

/// The same for the whole program: macOS spreads drawing and encoding a big picture over several threads.
func programWork() -> Double {
    guard countInstructions else { return now() }
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return ok == 0 ? Double(info.ri_instructions) / 1e6 : 0
}

/// `--screen` draws the editor's window on the real display, almost clear, where macOS draws it as it would any other.
/// Otherwise every window stays past the edge of the displays.
let onScreen = arguments.contains("--screen")

func present(_ w: NSWindow, _ size: NSSize) {
    if onScreen {
        w.alphaValue = 0.01
        w.ignoresMouseEvents = true
        w.level = .floating
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }
    w.setFrame(NSRect(origin: NSPoint(x: offscreenX, y: 0), size: size), display: false)
    w.orderFrontRegardless()
    if onScreen { w.setFrameOrigin(NSScreen.main!.visibleFrame.origin) }
}

final class Clock: NSObject {
    var tick: () -> Void = {}
    @objc func fire(_: CADisplayLink) { tick() }
}

/// Changes something over and over, as a drag does, and reports the main thread's work for each: the change, the views
/// it updates, and drawing them. On a real display it goes at the display's own pace and counts the refreshes missed.
func animate(_ name: String, in window: NSWindow, frames: Int = 60, _ step: @escaping (Int) -> Void) {
    var costs: [Double] = []
    if onScreen {
        let clock = Clock(), link = window.contentView!.displayLink(target: clock, selector: #selector(Clock.fire))
        var n = 0, began = 0.0, last = 0.0
        clock.tick = {
            let t = threadTime()
            if n > 10 { costs.append(t - last) }
            if n == 10 { began = now() }
            last = t
            if n < frames + 11 { step(n) }
            n += 1
        }
        link.add(to: .main, forMode: .common)
        pump(8) { n > frames + 10 }
        guard n > frames + 10 else { link.invalidate(); print(name + ": macOS isn't drawing this window, so there's nothing to time"); return }
        let refreshes = (now() - began) / (link.duration * 1000)
        link.invalidate()
        clock.tick = {}
        report(name + ", per frame", costs)
        let missed = Int(refreshes.rounded()) - frames
        if missed > 1 { print("   missed \(missed) of \(missed + frames) refreshes") }
        return
    }
    for n in 0..<frames + 10 {
        let t = threadTime()
        autoreleasepool {
            step(n)
            // What waits for the end of this pass of the run loop, then the update itself.
            pump(0.001) { false }
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
        }
        if n >= 10 { costs.append(threadTime() - t) }
    }
    report(name + ", per frame", costs)
}

func section(_ name: String, _ body: () throws -> Void) {
    guard only.isEmpty || only.contains(name) else { return }
    print("\n== \(name)".padding(toLength: 63, withPad: " ", startingAt: 0) + "    median       p95       max")
    clock = countInstructions ? threadTime : now
    do { try body() } catch { print("   failed: \(error)") }
}

// MARK: - Made-up data

/// The same numbers every run.
struct Dice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        var x = state
        x ^= x >> 33; x = x &* 0xFF51AFD7ED558CCD; x ^= x >> 33
        return x
    }
}

let vocabulary = """
    the of and to in is it you that was for on are with as they be at one have this from or had by hot but some what there we can out
    other were all your when up use word how said an each she which do their time if will way about many then them would write like so
    these her long make thing see him two has look more day could go come did my sound no most number who over know water than call
    first people may down side been now find invoice meeting deploy branch commit release staging customer refund password server
    timeout request response header payload schema migration index query panel window bubble history screenshot clipboard editor
    background gradient shadow corner radius export import settings permission notification keyboard shortcut project deadline budget
    """.split(whereSeparator: \.isWhitespace).map(String.init)

func words(_ n: Int, _ dice: inout Dice) -> String {
    var out = ""
    for i in 0..<n { if i > 0 { out += i % 14 == 0 ? "\n" : " " }; out += vocabulary[Int.random(in: 0..<vocabulary.count, using: &dice)] }
    return out
}

/// A screen of text, panels and a photo-like area, about as hard to compress as a real screenshot.
func screenshot(_ w: Int, _ h: Int, seed: UInt64) -> CGImage {
    var dice = Dice(state: seed)
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    func color(_ l: CGFloat) -> CGColor {
        CGColor(red: l * CGFloat.random(in: 0.7...1, using: &dice), green: l * CGFloat.random(in: 0.7...1, using: &dice), blue: l, alpha: 1)
    }
    ctx.setFillColor(color(0.97)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    for _ in 0..<14 {
        ctx.setFillColor(color(.random(in: 0.3...0.98, using: &dice)))
        ctx.fill(CGRect(x: .random(in: 0..<w, using: &dice), y: .random(in: 0..<h, using: &dice), width: .random(in: 80...w / 2, using: &dice), height: .random(in: 40...h / 3, using: &dice)))
    }
    // A noisy photo in one corner.
    let side = min(w, h) / 3
    var noise = [UInt8](repeating: 255, count: side * side * 4)
    for i in 0..<side * side {
        let base = Int((sin(Double(i % side) / 40) + cos(Double(i / side) / 55) + 2) * 50)
        for c in 0..<3 { noise[i * 4 + c] = UInt8(clamping: base + c * 12 + Int.random(in: 0..<14, using: &dice)) }
    }
    noise.withUnsafeMutableBytes { p in
        let photo = CGContext(data: p.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        ctx.draw(photo, in: CGRect(x: w - side - 40, y: 40, width: side, height: side))
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.black]
    for line in 0..<h / 64 {
        (words(Int.random(in: 4...13, using: &dice), &dice) as NSString).draw(at: NSPoint(x: 60 + (line % 3) * 30, y: h - 60 - line * 60), withAttributes: attributes)
    }
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()!
}

func png(_ image: CGImage) -> Data { NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])! }

/// A 14-inch MacBook's whole screen, and a handful like it.
let shotSize = (w: 3024, h: 1964)
let pictures = home.appendingPathComponent("pictures")
let shots: [URL] = {
    try! FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
    return (0..<8).map { i in
        let url = pictures.appendingPathComponent("shot \(i).png")
        try! png(screenshot(shotSize.w, shotSize.h, seed: UInt64(i + 1))).write(to: url)
        return url
    }
}()

/// A week of history in the proportions of a real one: two thirds files (most of them screenshots), a quarter text, some images.
/// One text in 60 is long: a log, a JSON export. All of it is newer than the free plan's day, so no plan hides any.
func fill(_ n: Int) {
    let db = DB()
    db.deleteAll()
    // The app remembers what was deleted and doesn't take it back, but the next history has some of the same items.
    sql("DELETE FROM forgotten")
    var dice = Dice(state: UInt64(n)), found: [DB.Found] = [], pictures: [(hash: String, words: String)] = []
    let start = Date()
    for i in 0..<n {
        let at = start.addingTimeInterval(-Double(i) * min(6 * 24 * 3600 / Double(n), 240) - 1)
        switch i % 12 {
        case 0..<3:
            let long = Int.random(in: 0..<15, using: &dice) == 0
            let text = "\(i) " + words(long ? Int.random(in: 4_000...60_000, using: &dice) : Int.random(in: 1...60, using: &dice), &dice)
            found.append(.init(kind: "text", text: text, source: ["Safari", "Terminal", "Notes", "Slack"][i % 4], hash: "t:" + sha(text), created: at))
        case 3..<10:
            let path = shotLink(i), hash = "f:" + sha(path)
            found.append(.init(kind: "file", text: path, source: "Screenshot", hash: hash, created: at))
            pictures.append((hash, words(Int.random(in: 0...160, using: &dice), &dice)))
        default:
            let path = "/Users/someone/Downloads/\(words(2, &dice).replacingOccurrences(of: " ", with: "-")) \(i).zip"
            found.append(.init(kind: "file", text: path, source: "Downloads", hash: "f:" + sha(path), created: at))
        }
    }
    db.addMissing(found)
    for p in pictures { db.saveWords(p.words, hash: p.hash) }
    db.scrub()
    precondition(sql("SELECT count(*) FROM clips") == n && sql("SELECT count(*) FROM words") == pictures.count, "the made-up history isn't all there")
}

/// Straight to the database, for what the app has no need to do.
@discardableResult
func sql(_ query: String) -> Int {
    var db: OpaquePointer?, s: OpaquePointer?
    defer { sqlite3_finalize(s); sqlite3_close(db) }
    guard sqlite3_open(Paths.db.path, &db) == SQLITE_OK, sqlite3_busy_timeout(db, 3000) == SQLITE_OK,
          sqlite3_prepare_v2(db, query, -1, &s, nil) == SQLITE_OK else { return -1 }
    return sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int64(s, 0)) : 0
}

/// Its own name for each clip. The bytes are shared, so thousands take no room.
func shotLink(_ i: Int) -> String {
    let url = pictures.appendingPathComponent("Screenshot \(i).png")
    if !FileManager.default.fileExists(atPath: url.path) { clonefile(shots[i % shots.count].path, url.path, 0) }
    return url.path
}

let typed = ["i", "in", "inv", "invo", "invoi", "invoic", "invoice"]

// MARK: - Memory

/// First, so that nothing an earlier section kept is let go of while this counts.
section("memory") {
    for n in sizes {
        fill(n)
        let model = Model()
        let before = footprint()
        model.reload()
        pump(6) { false }
        report("held by the list and its thumbnails, \(n) clips", [footprint() - before], unit: "MB")
    }
}

// MARK: - The database

section("store") {
    clock = threadTime
    for n in sizes {
        fill(n)
        let db = DB()
        measure("open a connection, \(n) clips") { _ = DB() }
        measure("list the newest 300, \(n) clips") { _ = db.clips() }
        measure("list images, \(n) clips") { _ = db.clips(kind: "image") }
        report("search one keystroke, \(n) clips", typed.flatMap { q in (0..<4).map { _ in time { _ = db.clips(query: q) } } })
        measure("search with no match, \(n) clips") { _ = db.clips(query: "zzqqzz") }
        measure("next picture to read, \(n) clips") { _ = db.nextUnread() }
        measure("stamps for a link, \(n) clips") { _ = db.stamps() }
        var i = 0
        measure("save one copy, \(n) clips", 60) { i += 1; db.upsert(kind: "text", text: "copy \(i)", file: nil, source: "Notes", hash: "t:" + sha("copy \(i)")) }
        measure("delete one, \(n) clips", 40) { db.delete(hash: "t:" + sha("copy \(i)")); i -= 1 }
        measure("expire old items, \(n) clips", 5) { db.prune() }
    }
}

// MARK: - Search and lists as the app does them

/// One change, and whatever it leaves for later: the longest it holds the main thread up.
func change(_ act: () -> Void) -> Double { max(time(act), pump(0.02) { false }) }

func typing(_ name: String, set: (String) -> Void) {
    var held: [Double] = []
    for _ in 0..<4 {
        for q in typed { held.append(change { set(q) }) }
        _ = change { set("") }
    }
    report(name, held)
}

section("model") {
    clock = threadTime
    for n in sizes {
        fill(n)
        let model = Model()
        model.reload()
        pump(0.3) { false }
        typing("Quick Search keystroke, \(n) clips") { model.query = $0 }
        report("open Quick Search, \(n) clips", (0..<20).map { _ in change { model.openSearch(reset: true) } })
        measure("refresh Recent, \(n) clips") { model.reloadRecent() }

        let browser = HistoryBrowser(model: model)
        browser.reload(resetPages: true)
        pump(0.3) { false }
        typing("History keystroke, \(n) clips") { browser.query = $0 }
        if n > 300 {
            var pages: [Double] = []
            for _ in 0..<5 where browser.clips.last != nil {
                let last = browser.clips.last!.id
                pages.append(change { browser.loadMore(after: last) })
            }
            report("History next page, \(n) clips", pages)
        }
    }
}

// MARK: - Drawing the panel

section("panel") {
    clock = threadTime
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    for n in sizes {
        fill(n)
        let x = offscreenX
        let screen = NSRect(x: x, y: 0, width: 1512, height: 982)
        var launch: [Double] = []
        for i in 0..<5 {
            let app = AppDelegate()
            app.clipboardCount = { 0 }
            app.displays = { [Display(id: 901, frame: screen, visible: screen)] }
            app.pointer = { NSPoint(x: x + 700, y: 400) }
            let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
            launch.append(time { app.setUpWindows(keyable: false) })
            let windows = NSApp.windows.filter { !prior.contains(ObjectIdentifier($0)) }
            if i == 4 {
                pump(0.5) { false }
                var open: [Double] = [], frames: [Double] = []
                for _ in 0..<12 {
                    var held = time { app.toggle() }
                    held += time { windows.forEach { $0.contentView?.layoutSubtreeIfNeeded(); $0.displayIfNeeded() }; CATransaction.flush() }
                    open.append(held)
                    frames.append(pump(0.5) { false })
                    app.toggle()
                    pump(0.4) { false }
                }
                report("open the panel and draw it, \(n) clips", open)
                report("longest stall while it opens, \(n) clips", frames)
                app.toggle()
                pump(0.5) { false }
                var typed2: [Double] = []
                for _ in 0..<(onlyDrag == "typing" ? 30 : 3) {
                    for q in typed + [""] {
                        let t = clock()
                        app.model.query = q
                        let held = clock() - t
                        typed2.append(max(held, pump(0.12) { false }))
                    }
                }
                report("type a letter and redraw, longest stall, \(n) clips", typed2)
                var moves: [Double] = []
                for _ in 0..<(onlyDrag == "arrows" ? 250 : 40) { let t = time { app.model.move(1) }; moves.append(max(t, pump(0.03) { false })) }
                report("press ↓, longest stall, \(n) clips", moves)
                passes = []
                for _ in 0..<(onlyDrag == "settling" ? 80 : 12) { app.model.move(-1); pump(0.3) { false } }
                report("the highlight sliding, each frame, \(n) clips", passes)
                app.toggle()
            }
            windows.forEach { $0.orderOut(nil) }
        }
        report("set up the app's windows at launch, \(n) clips", launch)
    }
}

// MARK: - Drawing the History window

section("history") {
    clock = threadTime
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    for n in sizes {
        fill(n)
        for grid in [false, true] where onlyDrag == nil || onlyDrag!.hasPrefix("grid") == grid {
            UserDefaults.standard.set(grid, forKey: "history.grid")
            let what = (grid ? "grid" : "list") + ", \(n) clips"
            let app = AppWindow(model: Model())
            let browser = app.history, model = app.model
            var opened: [Double] = [], window: NSWindow!
            for _ in 0..<5 {
                // An old window would go on updating along with the new one.
                window?.contentViewController = nil
                window?.close()
                window = nil
                pump(0.2) { false }
                opened.append(time {
                    window = NSWindow(contentRect: NSRect(x: offscreenX, y: 0, width: 1020, height: 660), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    browser.reload(resetPages: true)
                    window.contentViewController = NSHostingController(rootView: AppRootView(model: model, nav: app.nav, history: browser).environmentObject(app.nav))
                    window.setContentSize(NSSize(width: 1020, height: 660))
                    window.orderFrontRegardless()
                    window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded(); CATransaction.flush()
                })
            }
            report("open History, \(what)", opened)
            pump(1) { false }
            var held: [Double] = []
            for _ in 0..<(onlyDrag?.hasSuffix("typing") == true ? 30 : 3) {
                for q in typed + [""] {
                    let t = time { browser.query = q }
                    held.append(max(t, pump(0.12) { false }))
                }
            }
            report("type a letter and redraw, \(what)", held)
            held = []
            for i in 0..<(onlyDrag?.hasSuffix("arrows") == true ? 150 : 30) { let t = time { browser.move(i / 30 % 2 == 0 ? 1 : -1) }; held.append(max(t, pump(0.05) { false })) }
            report("press →, \(what)", held)
            held = []
            for i in 0..<20 { let t = time { model.unseen = i; model.pulse.toggle() }; held.append(max(t, pump(0.02) { false })) }
            report("something changes that History doesn't show, \(what)", held)
            window.contentViewController = nil
            window.close()
        }
        UserDefaults.standard.removeObject(forKey: "history.grid")
    }
}

// MARK: - Thumbnails

section("thumbs") {
    let urls = (0..<40).map { shotLink(50_000 + $0) }
    let t = now(), before = cpu()
    var left = urls.count
    var first: Double?
    for u in urls { Thumbs.load(u, 64, ahead: true) { _ in left -= 1; if first == nil { first = now() - t } } }
    pump(30) { left == 0 }
    report("first of 40 small thumbnails", [first ?? .infinity], unit: "ms")
    report("all 40 small thumbnails", [now() - t], unit: "ms")
    report("CPU for 40 small thumbnails", [cpu() - before], unit: "ms")

    // A preview opened while the list's own thumbnails are still being made.
    let more = (0..<40).map { shotLink(51_000 + $0) }
    var waiting: [Double] = []
    for round in 0..<4 {
        for u in more { Thumbs.load(u + (round == 0 ? "" : "?\(round)"), 64 + round, ahead: true) { _ in } }
        let s = now()
        var done = false
        Thumbs.load(shotLink(52_000 + round), 1200) { _ in done = true }
        pump(30) { done }
        waiting.append(now() - s)
        pump(2) { false }
    }
    report("large preview behind 40 queued thumbnails", waiting, unit: "ms")
}

// MARK: - Capturing a copy

section("capture") {
    fill(300)
    let image = screenshot(shotSize.w, shotSize.h, seed: 99)
    let encoded = png(image), tiff = NSBitmapImageRep(cgImage: image).tiffRepresentation!
    func capture(_ name: String, _ n: Int, _ put: (NSPasteboard, Int) -> Void) {
        let board = NSPasteboard(name: .init("clipbubble-bench-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var copied = 0
        let capture = Capture(board: board, input: .init(idle: { 0 }, hand: { 0 }, command: { false })) { _ in copied += 1 }
        usleep(300_000)
        var wall: [Double] = [], work: [Double] = []
        for i in 0..<n {
            let was = copied, c = cpu(), t = now()
            board.clearContents()
            put(board, i)
            while copied == was, now() - t < 8000 { usleep(1000) }
            wall.append(now() - t)
            work.append(cpu() - c)
            usleep(900_000)
        }
        withExtendedLifetime(capture) {}
        report("\(name): saved after", wall, unit: "ms")
        report("\(name): CPU", work, unit: "ms")
    }
    capture("copy text", 4) { b, i in b.setString("a short copy \(i)", forType: .string) }
    capture("copy a full-screen PNG", 3) { b, i in b.setData(encoded + Data([UInt8(i)]), forType: .png) }
    capture("copy a full-screen TIFF", 3) { b, i in
        var t = tiff
        t[t.count / 2] = t[t.count / 2] &+ UInt8(i + 1)
        b.setData(t, forType: .tiff)
    }
}

// MARK: - The editor

section("editor-open") {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    var held: [Double] = [], drawn: [Double] = [], pictured: [Double] = [], ready: [Double] = [], work: [Double] = []
    for i in 0..<7 {
        autoreleasepool {
            let t = now(), began = threadTime()
            let w = PolishWindow(url: shots[i], image: PolishRenderer.load(shots[i])!)
            present(w.window, NSSize(width: 1280, height: 820))
            var stall = now() - t
            CATransaction.flush()
            stall = max(stall, now() - t, pump(5) { w.canvas.geometry != nil })
            held.append(threadTime() - began)
            drawn.append(now() - t)
            // The picture is up once either the quick stand-in or the real render has been drawn.
            pump(5) {
                w.window.displayIfNeeded()
                return Mirror(reflecting: w.canvas).children.contains { $0.label == "drewLive" && $0.value as? Bool == true || $0.label == "base" && ($0.value as? CGImage?) != .some(nil) }
            }
            CATransaction.flush()
            pictured.append(now() - t)
            pump(5) { !w.model.thumbs.isEmpty }
            ready.append(now() - t)
            work.append(threadTime() - began)
            pump(0.3) { false }
            w.window.close()
            pump(0.2) { false }
        }
    }
    // The first one also warms up SwiftUI, fonts and Metal.
    report("open the editor, first time after launch", [drawn[0]], unit: "ms")
    report("open the editor", Array(drawn.dropFirst()), unit: "ms")
    report("open the editor: main thread's work until then", Array(held.dropFirst()))
    report("open the editor, until the picture shows", Array(pictured.dropFirst()), unit: "ms")
    report("open the editor: main thread's work until it's all there", Array(work.dropFirst()))
    report("open the editor, until the preset pictures show", Array(ready.dropFirst()), unit: "ms")
}

section("editor-draw") {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    let source = PolishRenderer.load(shots[0])!
    let w = PolishWindow(url: shots[0], image: source)
    present(w.window, NSSize(width: 1280, height: 820))
    let model = w.model
    model.doc.style = PolishPreset.clean.style
    pump(1) { false }
    func drag(_ name: String, _ step: @escaping (Int) -> Void) {
        guard onlyDrag == nil || onlyDrag == name else { return }
        animate(name, in: w.window, frames: onlyDrag == nil ? 60 : 300, step)
        pump(0.4) { false }
    }
    drag("nothing changing") { _ in }
    drag("padding slider") { n in model.edit("padding") { $0.style.padding = 0.04 + CGFloat(n % 40) / 400 } }
    drag("shadow slider") { n in model.edit("shadow") { $0.style.shadow = CGFloat(n % 40) / 40 } }
    drag("zooming") { n in model.zoom = 1 + CGFloat(n) / 40 }
    model.zoom = 1
    pump(0.4) { false }
    let arrow = model.newMark(.arrow, at: CGPoint(x: 300, y: 300))
    model.doc.marks.append(arrow)
    drag("arrow") { n in model.update(arrow.id) { $0.points[1] = CGPoint(x: 700 + n * 9 % 900, y: 600 + n % 50 * 8) } }
    for kind in Mark.Redaction.allCases {
        var m = model.newMark(.redact, at: CGPoint(x: 100, y: 100))
        m.redaction = kind
        model.doc.marks.append(m)
        drag("\(kind) redaction") { n in
            model.update(m.id) { $0.points = [CGPoint(x: 100 + n * 11 % 500, y: 200), CGPoint(x: 900 + n * 11 % 500, y: 700)] }
        }
        model.doc.marks.removeAll { $0.id == m.id }
    }
    for kind in [Mark.Kind.marker, .loupe] {
        let m = model.newMark(kind, at: CGPoint(x: 100, y: 100))
        model.doc.marks.append(m)
        drag(kind == .marker ? "highlighter" : "magnifier") { n in
            model.update(m.id) { $0.points = [CGPoint(x: 100 + n * 11 % 500, y: 200), CGPoint(x: 900 + n * 11 % 500, y: kind == .marker ? 240 : 700)] }
        }
        model.doc.marks.removeAll { $0.id == m.id }
    }
    var pen = model.newMark(.pen, at: CGPoint(x: 200, y: 900))
    pen.points = (0..<900).map { CGPoint(x: 200 + Double($0) * 2.4, y: 900 + sin(Double($0) / 14) * 220) }
    model.doc.marks.append(pen)
    drag("900-point pen stroke") { n in model.update(pen.id) { $0.points.append(CGPoint(x: 2360 + n % 9, y: 900 + n % 30)) } }
    w.window.close()
    pump(0.3) { false }
}

section("editor-export") {
    clock = programWork
    let url = shots[0], source = PolishRenderer.load(url)!
    let plain = PolishDoc(source: url, size: CGSize(width: source.width, height: source.height), style: .plain)
    let looks: [(String, PolishStyle)] = [("clean", PolishPreset.clean.style)] + PolishPreset.builtIn.filter { !$0.style.isPlain && $0.name != PolishPreset.clean.name }.prefix(3).map { ($0.name, $0.style) }
    for (name, style) in looks {
        var doc = plain
        doc.style = style
        let scale = PolishRenderer.exportScale(for: style)
        var made: CGImage?
        measure("render the export, \(name)", 5) { made = PolishRenderer.render(doc, source: source, scale: scale) }
        if let made { measure("encode the PNG, \(name) \(made.width)×\(made.height)", 3) { _ = PolishRenderer.png(made) } }
    }

    clock = countInstructions ? threadTime : now
    var saves: [Double] = []
    let saved = home.appendingPathComponent("save.png")
    try FileManager.default.copyItem(at: url, to: saved)
    for _ in 0..<3 {
        let m = PolishModel(url: saved, image: source)
        m.doc.style = PolishPreset.clean.style
        var done = false
        m.onSaved = { try? FileManager.default.removeItem(at: $0); done = true }
        let held = time { m.save() }
        saves.append(max(held, pump(20) { done }))
    }
    report("Save: main thread held", saves)
}

section("backdrops") {
    clock = programWork
    let set = ColorSet(picture: PolishRenderer.load(shots[1])!)
    for kind in Backdrop.Kind.allCases {
        var seed = 0
        measure("paint \(kind) 3200×2100", 4) { seed += 1; _ = Backdrop(kind, .picture, seed: seed).image(set, size: CGSize(width: 3200, height: 2100), grain: 0.3) }
    }
}

// MARK: - Reading pictures

section("vision") {
    let image = PolishRenderer.load(shots[2])!
    measure("read a picture for search", 3) { _ = Redactor.text(in: image, corrected: false) }
    measure("find things to redact", 3) { _ = try? Redactor.find(in: image, kinds: Set(Redactor.Kind.allCases), faces: true, reuseScan: false) }
    measure("find things to click", 3) { _ = try? Redactor.elements(in: image, reuseScan: false) }
}

// MARK: - Sync

/// A link whose far end is this file.
final class Wire: SessionTransport {
    private(set) var frames = 0
    private let lock = NSLock()
    var receive: ((Data?) -> Void)?
    func start(on queue: DispatchQueue, receive: @escaping (Data?) -> Void) { self.receive = receive }
    func write(_ bytes: Data, completion: @escaping (Bool) -> Void) { lock.withLock { frames += 1 }; completion(true) }
    func close() {}
    var sent: Int { lock.withLock { frames } }
}

section("sync") {
    var dice = Dice(state: 7)
    let texts = (0..<20_000).map { "\($0) " + words(12, &dice) }
    let time0 = Date().timeIntervalSince1970
    func put(_ i: Int) -> Frame {
        .put(Entry(hash: "t:" + sha(texts[i]), time: time0 - 100 - Double(i), kind: "text", text: texts[i], source: "Notes", origin: "far", blobs: []))
    }
    let puts = (0..<2000).map(put), bytes = puts.reduce(into: Data()) { $0.append($1.encoded()) }
    measure("write 2,000 items as frames", 10) { for p in puts { _ = p.encoded() } }
    measure("read 2,000 items, all at once", 5) { var r = FrameReader(); _ = try! r.feed(bytes) }
    measure("read 2,000 items, 64 KB at a time", 5) {
        var r = FrameReader(), at = 0
        while at < bytes.count { _ = try! r.feed(bytes.subdata(in: at..<min(at + 65_536, bytes.count))); at += 65_536 }
    }
    let chunk = Frame.chunk(hash: "f:x", index: 0, offset: 0, total: 1 << 30, bytes: Data(count: 1 << 18)).encoded()
    measure("read 256 MB of file chunks, 64 KB at a time", 3) {
        var r = FrameReader()
        let pieces = stride(from: 0, to: chunk.count, by: 65_536).map { chunk.subdata(in: $0..<min($0 + 65_536, chunk.count)) }
        for _ in 0..<1024 { for p in pieces { _ = try! r.feed(p) } }
    }
    let stamps = texts.enumerated().map { Stamp(hash: "t:" + sha($1), time: time0 - Double($0), deleted: false) }
    let summary = Frame.summary(stamps).encoded()
    measure("read a 20,000-item summary", 5) { var r = FrameReader(); _ = try! r.feed(summary) }

    DB().deleteAll()
    let engine = SyncEngine.shared
    engine.apply = { _ in }
    func link(_ name: String) -> (Session, Wire) {
        let wire = Wire(), s = Session(transport: wire, engine: engine)
        engine.queue.sync {
            engine.begin(s)
            engine.handle(.hello(Hello(proto: Sync.proto, device: name, name: name, os: "linux", version: "9.9.9", clock: Date().timeIntervalSince1970)), from: s)
        }
        return (s, wire)
    }
    let (s, wire) = link("far")
    engine.queue.sync { engine.handle(.summary([]), from: s) }
    report("receive 2,000 new items", [time { engine.queue.sync { wire.receive?(bytes) } }])
    report("receive them all again", [time { engine.queue.sync { wire.receive?(bytes) } }])
    engine.queue.sync { s.close() }
    for n in sizes {
        fill(n)
        let (s, wire) = link("fresh\(n)")
        let started = clock()
        engine.queue.sync { engine.handle(.summary([]), from: s) }
        report("send everything to a new device, \(n) clips", [clock() - started])
        let mine = DB().stamps()
        engine.queue.sync { s.close() }
        let (again, _) = link("same\(n)")
        report("reconnect with nothing new, \(n) clips", [time { engine.queue.sync { engine.handle(.summary(mine), from: again) } }])
        engine.queue.sync { again.close() }
        _ = wire.sent
    }
    DB.changed = nil
}

// MARK: - Agents

section("mcp") {
    for n in sizes {
        fill(n)
        measure("clipboard_history, 20 items, \(n) clips") { _ = MCP.call("clipboard_history", [:]) }
        measure("clipboard_history with a search, \(n) clips") { _ = MCP.call("clipboard_history", ["query": "invoice"]) }
    }
    let picture = DB().clips(source: "Screenshot").first!
    measure("clipboard_get on a screenshot", 4) { _ = MCP.call("clipboard_get", ["id": NSNumber(value: picture.id)]) }
}

if let path = option("json") {
    let out = Dictionary(results.map { ($0.name, $0.ms) }, uniquingKeysWith: { $1 })
    try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
}
