import AppKit

/// Watches the system clipboard and records every change, including Universal Clipboard copies from iPhone.
///
/// macOS doesn't announce clipboard changes, so this asks for the change count: often while someone is at the Mac,
/// seldom while nobody is. A copy goes through three steps:
/// 1. Noticed. Its time and the app in front are noted right away, since both can be different a second later.
/// 2. Read, once the clipboard has been left alone for a moment.
/// 3. Published to history when it has settled, or as soon as another copy replaces it.
final class Capture {
    /// How long ago anyone used this Mac, how long ago they last pressed a key or clicked, and whether ⌘ is down.
    /// None of it needs a permission.
    struct Input {
        var idle: () -> TimeInterval
        var hand: () -> TimeInterval
        var command: () -> Bool
        static let live = Input(
            idle: { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) },
            hand: {
                [CGEventType.keyDown, .leftMouseDown, .leftMouseUp, .rightMouseUp]
                    .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
            },
            command: { CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand) })
    }

    /// What was on the clipboard, by its hash in history and by any other it could come back as.
    private struct Contents {
        let hash: String
        var same: Set<String> = []
        func has(_ h: String) -> Bool { h == hash || same.contains(h) }
    }
    private struct Copy {
        let kind, text: String, file: String?, hash: String, png: Data?
        let source: String, polished: Bool, at: Date
        /// What it replaced, when that's known.
        var before: Contents?
    }
    private enum Step { case save(Copy), drop(hash: String) }
    private enum Outcome { case done, later, never }

    /// Paste-through tools like Wispr Flow put text on the clipboard, press ⌘V and then restore the old contents. Some
    /// only hand the text over when it's asked for, and take that as the paste. By `settle` that's all over. A copy that
    /// follows a key press or a click is read a little sooner, after any paste would have happened, so that copying
    /// several things quickly keeps every one of them.
    private static let handDelay: TimeInterval = 0.25, settle: TimeInterval = 0.6
    /// How long an app that has emptied the clipboard gets to fill it. The change count only moves for the emptying.
    private static let filling: TimeInterval = 10
    /// Contents that come back within this long of something else were being restored, not copied.
    private static let pasteThrough: TimeInterval = 2.5

    // Its own connection, with a short wait: a busy database must not hold up noticing the next copy.
    private let db = DB(timeout: 0.25)
    private let queue = DispatchQueue(label: "clipbubble.capture", qos: .userInitiated)
    private let board: NSPasteboard
    private let input: Input
    /// The clipboard as last noticed, and the last change that has been dealt with.
    private var seen: (count: Int, at: Date, app: String, byHand: Bool)
    private var count: Int
    /// The clipboard has settled with nothing on it, which might be an app still working on what it's copying.
    private var empty = false
    /// Read, but not in history yet.
    private var held: Copy?
    /// What history still has to be told, oldest first. It only holds anything while the database is busy or the disk is full.
    private var steps: [Step] = []
    private var retryAt = Date.distantPast
    /// The latest capture and what it replaced, to spot tools that paste through the clipboard.
    private var last: (contents: Contents, at: Date, inserted: Bool, before: Contents?)?
    /// Whether `last`, or what's held, is what's on the clipboard. It isn't after a password, or at launch. Then there's
    /// no telling what a tool puts back from a new copy, so the next one gets the full time to settle.
    private var known: Bool
    private let timer: DispatchSourceTimer
    private let onChange: (_ copied: Bool) -> Void

    /// The pasteboard change ClipBubble made itself, and the item it put there: another device's copy, or a pick from history.
    /// Capturing it would bounce the copy back, or take a pick of the previous item for a paste-through.
    private static let skipLock = NSLock()
    private static var ownChange: (count: Int, hash: String)?
    static func ignoreChange(_ changeCount: Int, hash: String) { skipLock.lock(); ownChange = (changeCount, hash); skipLock.unlock() }
    private static func ownWrite(_ changeCount: Int) -> String? {
        skipLock.lock(); defer { skipLock.unlock() }
        return ownChange?.count == changeCount ? ownChange?.hash : nil
    }

    /// Password managers and other tools mark secrets and throwaway copies with these; never record them.
    private static let skipTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword",
        "de.petermaurer.TransientPasteboardType", "com.typeit4me.clipping", "Pasteboard generator type",
    ]

    /// `copied` is false when history changed but nothing new was copied: a paste-through was undone.
    init(board: NSPasteboard = .general, input: Input = .live, onChange: @escaping (_ copied: Bool) -> Void) {
        self.board = board
        self.input = input
        self.onChange = onChange
        count = board.changeCount
        known = board.types?.isEmpty ?? true
        seen = (count, Date(), "", false)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.schedule(deadline: .now())
        timer.resume()
    }

    deinit { timer.cancel() }

    /// Someone is about to look at history: show the newest copy without waiting for it to settle.
    func flush() { queue.async { [weak self] in self?.publishNow() } }

    /// The app is quitting: save what's been copied so far. An app that stopped answering can keep its copy back for
    /// minutes, and quitting doesn't wait for that.
    func finish(within limit: TimeInterval = 1) {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            look()
            if count != seen.count { read(settled: true) }
            publish()
            retryAt = .distantPast
            work()
            done.signal()
        }
        _ = done.wait(timeout: .now() + limit)
    }

    private func publishNow() {
        // Unless something newer is there: whether this was a copy or a paste-through is settled when that's read.
        guard held != nil, count == board.changeCount else { return }
        publish()
        work()
    }

    private func tick() {
        look()
        // Someone at the Mac might copy at any moment. With nobody there, and all day long, this shouldn't cost battery.
        let idle = input.idle()
        var (wait, leeway) = idle < 3 ? (0.12, 20) : idle < 60 ? (0.5, 80) : (1, 250)
        // ⌘C is probably next. The sooner a copy is noticed, the sooner it's read, and the next one might come quickly.
        if input.command() { (wait, leeway) = (0.03, 5) }
        if (count != seen.count && !empty) || held != nil {
            let due = seen.at.addingTimeInterval(count != seen.count ? delay : Self.settle)
            (wait, leeway) = (min(wait, 0.12, max(0.01, due.timeIntervalSinceNow)), 5)
        }
        timer.schedule(deadline: .now() + wait, leeway: .milliseconds(leeway))
    }

    /// How long the clipboard has to be left alone before it's read.
    private var delay: TimeInterval { seen.byHand && known ? Self.handDelay : Self.settle }

    private func look() {
        let current = board.changeCount
        if current != seen.count {
            seen = (current, Date(), NSWorkspace.shared.frontmostApplication?.localizedName ?? "Mac", input.hand() < 1)
            empty = false
        } else {
            let age = Date().timeIntervalSince(seen.at)
            if count != current, age >= delay { read(settled: age >= Self.settle) }
            if held != nil, count == current, age >= Self.settle { publish() }
        }
        work()
    }

    private func read(settled: Bool) {
        let types = Set((board.types ?? []).map(\.rawValue))
        // Not filled in yet, or it still has to come over from the iPhone: give it the full time.
        if !settled, types.isEmpty || types.contains("com.apple.is-remote-clipboard") { seen.byHand = false; return }
        if types.isEmpty, Date().timeIntervalSince(seen.at) < Self.filling { publish(); known = false; empty = true; return }
        empty = false
        count = seen.count
        if let own = Self.ownWrite(count) { publish(); settledOn(own); return }
        guard !types.isEmpty, types.isDisjoint(with: Self.skipTypes) else { publish(); known = false; return }
        // An agent put an item from history here, in another process. Or a tool put it back.
        if types.contains(Board.itemType.rawValue), let hash = board.string(forType: Board.itemType), db.exists(hash: hash) {
            if putBack(hash, at: seen.at) { return }
            publish()
            let again = last?.contents.hash == hash
            settledOn(hash)
            if again { return }
            db.bump(hash: hash, to: seen.at.timeIntervalSince1970)
            onChange(true)
            return
        }
        let found = contents()
        // Replaced while it was being read, so this might be half of one and half of the other. The next look reads the new one.
        guard board.changeCount == count else { return }
        guard let found else { publish(); known = false; return }
        let polished = found.kind == "image" && types.contains(Board.polishedType.rawValue)
        let source = polished ? "Polished" : types.contains("com.apple.is-remote-clipboard") ? "iPhone" : seen.app
        arrived(Copy(kind: found.kind, text: found.text, file: found.file, hash: found.hash, png: found.png,
                     source: source, polished: polished, at: seen.at))
        if settled { publish() }
    }

    /// History already has this one, so nothing before it can be a paste-through. A screenshot is a file in history and
    /// a picture on the clipboard, which is how a tool would put it back.
    private func settledOn(_ hash: String) {
        last = (Contents(hash: hash, same: Set([contents()?.hash].compactMap { $0 })), seen.at, false, nil)
        known = true
    }

    /// Whether these contents were there right before the latest copy. Then a tool only pasted that one through the
    /// clipboard and has put things back: history forgets it, and what's back stays where it was.
    private func putBack(_ hash: String, at: Date) -> Bool {
        if let h = held {
            // It never reached history.
            guard h.before?.has(hash) == true else { return false }
            held = nil
            return true
        }
        guard let l = last, let before = l.before, before.has(hash), at.timeIntervalSince(l.at) < Self.pasteThrough else { return false }
        // It had settled by then, and may have been saved.
        if isWaiting(l.contents.hash) {
            steps.removeAll { if case let .save(c) = $0 { return c.hash == l.contents.hash }; return false }
        } else if l.inserted {
            steps.append(.drop(hash: l.contents.hash))
        }
        last = (before, at, false, nil)
        known = true
        return true
    }

    private func arrived(_ copy: Copy) {
        var copy = copy
        if copy.hash == held?.hash, copy.polished == held?.polished { return }
        if !copy.polished, putBack(copy.hash, at: copy.at) { return }
        if let h = held {
            // Copy-on-select takes a word on the second click and its line on the third.
            if h.kind == "text", copy.kind == "text", h.source == copy.source, copy.text.contains(h.text),
               copy.at.timeIntervalSince(h.at) < Self.settle { held = nil } else { publish() }
        }
        // The same copy again is a no-op unless it was deleted or needs the Polished source.
        if let l = last?.contents, l.has(copy.hash),
           copy.polished ? db.clip(hash: copy.hash)?.source == "Polished" : db.exists(hash: l.hash) || isWaiting(l.hash) {
            known = true
            return
        }
        copy.before = known && !copy.polished ? last?.contents : nil
        known = false
        let category = copy.source == "iPhone" ? "iphone" : (["image": "images", "file": "files"][copy.kind] ?? "text")
        guard Prefs.on(category) else { return }
        if copy.source == "iPhone", copy.kind == "file", Self.isEcho(copy.text.components(separatedBy: "\n"), db: db) { return }
        held = copy
        known = true
    }

    private func isWaiting(_ hash: String) -> Bool {
        steps.contains { if case let .save(c) = $0 { return c.hash == hash }; return false }
    }

    private func publish() {
        guard let copy = held else { return }
        held = nil
        last = (Contents(hash: copy.hash), copy.at, false, copy.before)
        steps.append(.save(copy))
        // A database that stays locked for this long isn't coming back; don't hold ever more images in memory for it.
        if steps.count > 20 { steps.removeFirst() }
    }

    /// Brings history up to date. What can't be saved now is tried again, and only announced once it's really there.
    private func work() {
        guard !steps.isEmpty, Date() >= retryAt else { return }
        while let step = steps.first {
            let outcome = perform(step)
            if outcome == .later { retryAt = Date().addingTimeInterval(0.5); return }
            steps.removeFirst()
            guard outcome == .done else { continue }
            if case .save = step { onChange(true) } else { onChange(false) }
        }
    }

    private func perform(_ step: Step) -> Outcome {
        switch step {
        case let .drop(hash): return db.delete(hash: hash) ? .done : .later
        case let .save(copy):
            if let png = copy.png, let path = copy.file, !FileManager.default.fileExists(atPath: path) {
                // Unlike a busy database this won't pass by itself, and the copies after it shouldn't wait to find out.
                do { try png.write(to: URL(fileURLWithPath: path), options: .atomic) } catch { return .never }
            }
            let inserted = !db.exists(hash: copy.hash)
            guard db.upsert(kind: copy.kind, text: copy.text, file: copy.file, source: copy.source, hash: copy.hash, at: copy.at) else { return .later }
            if last?.contents.hash == copy.hash { last?.inserted = inserted }
            return .done
        }
    }

    /// Universal Clipboard hands over a file under a new path each time, so it would be a new item with a new hash.
    /// When its bytes match a recent item's file, it's that item coming back (often ClipBubble's own write on the
    /// other Mac); recording it would sync it back there as new, and round again.
    static func isEcho(_ paths: [String], db: DB) -> Bool {
        let recent = db.clips(limit: 200, kind: "file", sinceHours: 1).filter { !$0.remote }.flatMap(\.paths)
        return !paths.isEmpty && paths.allSatisfy { p in recent.contains { $0 != p && sameBytes($0, p) } }
    }

    /// What's on the clipboard. An image isn't written anywhere yet: Copied images might be off.
    private func contents() -> (kind: String, text: String, file: String?, hash: String, png: Data?)? {
        let pb = board
        let string = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let looksLikeURL = string.map { !$0.contains(" ") && !$0.contains("\n") && $0.hasPrefix("http") } ?? false

        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let paths = urls.map(\.path).joined(separator: "\n")
            return ("file", paths, nil, "f:" + sha(paths), nil)
        }
        if string?.isEmpty ?? true || looksLikeURL, let png = imagePNG(pb) {
            let h = sha(png)
            return ("image", "", Paths.images.appendingPathComponent(h + ".png").path, "i:" + h, png)
        }
        // Text bigger than Sync.maxText (a log dump, a database export) isn't kept: it would slow every list and search.
        if let raw = pb.string(forType: .string), !(string?.isEmpty ?? true), raw.utf8.count <= Sync.maxText {
            return ("text", raw, nil, "t:" + sha(raw), nil)
        }
        return nil
    }

    private func imagePNG(_ pb: NSPasteboard) -> Data? {
        if let d = pb.data(forType: .png) { return d }
        for t in [NSPasteboard.PasteboardType.tiff, .init("public.jpeg"), .init("public.heic")] {
            if let d = pb.data(forType: t), let rep = NSBitmapImageRep(data: d) {
                return rep.representation(using: .png, properties: [:])
            }
        }
        return nil
    }
}

/// Watches a folder (screenshots, Downloads) and hands each new item that passes `include` to `onNew`.
final class FolderWatcher {
    static let tempExts: Set<String> = ["crdownload", "download", "part", "partial", "tmp", "opdownload", "icloud"]
    static let recordingExts: Set<String> = ["mov", "mp4"]
    /// How long after its last frame a recording can still arrive: macOS holds it back while its own preview is open.
    static let recordingHold: TimeInterval = 600
    /// Where macOS saves screenshots (⌘⇧5 → Options → Save to), or the Desktop if that's never been set.
    static var macOSScreenshotFolder: URL {
        let raw = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location") ?? "~/Desktop"
        return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
    }
    /// A folder picked in Settings wins over the macOS setting.
    static var screenshotFolder: URL {
        if let custom = UserDefaults.standard.string(forKey: "screenshotFolder"), !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return macOSScreenshotFolder
    }
    static var downloadsFolder: URL? { FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first }

    static func isScreenCapture(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) >= 0
    }

    /// Whether we can read the folder (asks macOS the first time, which may show its privacy prompt).
    static func canRead(_ url: URL?) -> Bool {
        guard let url else { return false }
        return (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
    }

    let folder: URL
    private let include: (URL) -> Bool
    private let maxAge: TimeInterval?
    private let onNew: (URL, Date) -> Void
    private let openFolder: (URL) throws -> Int32
    private let list: (URL) throws -> [URL]
    private let onAccessChanged: (Bool) -> Void
    private let retryDelay: TimeInterval
    private let takesRenamed: Bool
    private var drafts: Set<UInt64> = []
    private let queue: DispatchQueue
    private let lifecycle = NSLock()
    private var cancelled = false
    private var stopped: Bool { lifecycle.withLock { cancelled } }
    private var known: Set<URL> = []
    private var seenFiles: Set<PolishedFile> = []
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var since: Date? = Date()
    private var paused = false
    private var canAccess: Bool?
    private var nextRetryDelay: TimeInterval

    /// `maxAge` ignores files older than that (so moving old screenshots in doesn't count); nil takes everything new.
    /// `takesRenamed` hands over a file that was written under a hidden name and then renamed, as macOS does with a
    /// screenshot, the moment it appears: it's already whole. Anything else waits for the folder to settle.
    init(folder: URL, maxAge: TimeInterval?, include: @escaping (URL) -> Bool, takesRenamed: Bool = false,
         retryDelay: TimeInterval = 5, openFolder: @escaping (URL) throws -> Int32 = FolderWatcher.openFolder,
         list: @escaping (URL) throws -> [URL] = FolderWatcher.listFiles,
         onAccessChanged: @escaping (Bool) -> Void = { _ in }, onNew: @escaping (URL, Date) -> Void) {
        self.folder = folder
        self.maxAge = maxAge
        self.include = include
        self.takesRenamed = takesRenamed
        // Someone is waiting to see their screenshot, even while the Mac is busy.
        self.queue = DispatchQueue(label: "clipbubble.folder", qos: takesRenamed ? .userInitiated : .utility)
        self.retryDelay = retryDelay
        self.nextRetryDelay = retryDelay
        self.openFolder = openFolder
        self.list = list
        self.onAccessChanged = onAccessChanged
        self.onNew = onNew
        queue.async { [weak self] in self?.start() }
    }

    deinit { source?.cancel() }

    func stop() {
        lifecycle.withLock { cancelled = true }
        queue.async { self.stopWatching() }
    }

    func retryIfPaused() {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.paused else { return }
            self.paused = false
            self.start()
        }
    }

    private func stopWatching() {
        pending?.cancel()
        pending = nil
        source?.cancel()
        source = nil
    }

    private func start() {
        guard !stopped else { return }
        let fd: Int32
        do { fd = try openFolder(folder) } catch {
            handleFailure(error)
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src, self.source === src, !self.stopped else { return }
            // The folder itself moved or vanished: the old handle is dead, so watch the path afresh.
            if !src.data.isDisjoint(with: [.rename, .delete]) {
                self.stopWatching()
                self.since = Date()
                self.schedule(after: 1) { $0.start() }
                return
            }
            self.takeRenamed()
            self.scheduleScan()
        }
        src.setCancelHandler { close(fd) }
        source = src
        // Arm the watch before taking the first snapshot so writes during that read still trigger a scan.
        src.activate()
        do {
            try scan()
            scheduleScan()
        } catch {
            handleFailure(error)
        }
    }

    /// Runs on every change to the folder, between a draft's last two renames, so it reads only names until there's one
    /// to hand over. A copy still being made has the screenshot mark but not its real dates, so the mark isn't enough.
    private func takeRenamed() {
        guard takesRenamed, since == nil, let dir = opendir(folder.path) else { return }
        var hidden: Set<UInt64> = [], arrived: Set<String> = []
        while let entry = readdir(dir) {
            let inode = UInt64(entry.pointee.d_ino)
            if entry.pointee.d_name.0 == 46 { hidden.insert(inode); continue }  // "."
            guard drafts.contains(inode) else { continue }
            arrived.insert(withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
        }
        closedir(dir)
        drafts = hidden
        guard !arrived.isEmpty, let urls = try? list(folder), !stopped else { return }
        let fresh = urls.filter { arrived.contains($0.lastPathComponent) && include($0) }
        known.formUnion(fresh)
        seenFiles.formUnion(fresh.compactMap(PolishedFile.read))
        handOver(fresh, after: .distantPast)
    }

    private func scheduleScan() {
        schedule(after: 0.4) { watcher in
            do { try watcher.scan() } catch { watcher.handleFailure(error) }
        }
    }

    private func schedule(after delay: TimeInterval, _ action: @escaping (FolderWatcher) -> Void) {
        guard !stopped else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.pending = nil
            action(self)
        }
        pending = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleFailure(_ error: Error) {
        stopWatching()
        reportAccess(false)
        let error = error as NSError
        if (error.domain == NSPOSIXErrorDomain && (error.code == Int(EPERM) || error.code == Int(EACCES)))
            || (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError) {
            paused = true
            nextRetryDelay = retryDelay
            return
        }
        let delay = nextRetryDelay
        nextRetryDelay = min(delay * 2, 60)
        schedule(after: delay) { $0.start() }
    }

    private func reportAccess(_ allowed: Bool) {
        guard canAccess != allowed else { return }
        canAccess = allowed
        deliver { $0.onAccessChanged(allowed) }
    }

    static func added(_ u: URL) -> Date {
        let v = try? u.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
        return v?.addedToDirectoryDate ?? v?.creationDate ?? .distantPast
    }

    /// For recency-gated folders (screenshots), require both directory-addition and file creation to be recent,
    /// so old screenshots moved or re-synced onto Desktop (e.g. by iCloud) never appear as newly captured.
    /// A recording is created when it starts and saved when it ends, so it goes by its last write instead.
    static func recencyDate(_ u: URL) -> Date {
        let v = try? u.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey])
        let made = recordingExts.contains(u.pathExtension.lowercased())
            ? (v?.contentModificationDate ?? v?.creationDate)?.addingTimeInterval(recordingHold)
            : v?.creationDate
        switch (v?.addedToDirectoryDate, made) {
        case let (a?, m?): return min(a, m)
        case let (a?, nil): return a
        case let (nil, m?): return m
        case (nil, nil): return .distantPast
        }
    }

    /// Everything already in the folder from the last `days` days, for backfilling history.
    func existing(days: Double, done: @escaping ([(URL, Date)]) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.source != nil else { return }
            let cutoff = Date().addingTimeInterval(-days * 86400)
            do {
                let found = try self.list(self.folder).filter(self.include).map { ($0, Self.added($0)) }.filter { $0.1 > cutoff }
                self.deliver { _ in done(found) }
            } catch {
                self.handleFailure(error)
            }
        }
    }

    static func openFolder(_ folder: URL) throws -> Int32 {
        let fd = open(folder.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return fd
    }

    static func listFiles(_ folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey, .addedToDirectoryDateKey], options: [.skipsHiddenFiles])
    }

    private func scan() throws {
        let urls = try list(folder)
        guard !stopped else { return }
        let now = urls.filter(include)
        let identities = Dictionary(uniqueKeysWithValues: now.compactMap { url in
            PolishedFile.read(url).map { (url, $0) }
        })
        let fresh = since == nil ? now.filter { url in
            if let id = identities[url] { return !seenFiles.contains(id) }
            return !known.contains(url)
        } : now.filter { url in
            if let id = identities[url] { return !seenFiles.contains(id) }
            return true
        }
        known = Set(now)
        seenFiles.formUnion(identities.values)
        let start = since ?? .distantPast
        since = nil
        nextRetryDelay = retryDelay
        reportAccess(true)
        handOver(fresh, after: start)
    }

    private func handOver(_ fresh: [URL], after start: Date) {
        let cutoff = max(start, maxAge.map { Date().addingTimeInterval(-$0) } ?? .distantPast)
        let added = fresh.compactMap { url -> (URL, Date)? in
            let date = Self.added(url)
            let checkDate = maxAge == nil ? date : Self.recencyDate(url)
            return checkDate >= cutoff ? (url, date) : nil
        }.sorted { $0.1 < $1.1 }
        if !added.isEmpty {
            deliver { watcher in
                for (url, date) in added where !watcher.stopped {
                    watcher.onNew(url, watcher.maxAge == nil ? Date() : date)
                }
            }
        }
    }

    private func deliver(_ action: @escaping (FolderWatcher) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            action(self)
        }
    }
}
