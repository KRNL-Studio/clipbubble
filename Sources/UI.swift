import AppKit
import Carbon
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Model

/// Views redraw only for the properties they read.
@Observable
final class Model {
    static let filters: [(tag: String, title: String)] =
        [("all", "All"), ("text", "Text"), ("image", "Images"), ("file", "Files"), ("shots", "Screenshots"),
         ("downloads", "Downloads"), ("iphone", "iPhone")]

    /// What a search found. In one piece, because SwiftUI updates the panel once for every property that changes, even
    /// when they change together.
    struct Results {
        var clips: [Clip] = []
        /// Kept items older than free ClipBubble shows (see `Tier`).
        var locked = 0
        var matches = PictureMatches()
    }
    private(set) var results = Results() { didSet { if results.clips.isEmpty, previewing { previewing = false } } }
    var clips: [Clip] { results.clips }
    var recent: [Clip] = []
    @ObservationIgnored private var resettingSearch = false
    var query = "" { didSet { if query != oldValue { searchChanged() } } }
    var filter = "all" { didSet { if filter != oldValue { searchChanged() } } }
    var selection: Int64?
    var previewing = false
    var showingShortcuts = false
    var prefsTick = 0
    var folderAccess: [OnboardingFolder: Bool] = [:]
    var showsScreenshotThumbnail = true
    var shown = 0          // Quick Search only. Hovering Recent must not focus or scroll it.
    var pulse = false
    var pulseTicks = 0

    var searchTicks = 0    // typing while the search field isn't focused puts focus back there
    var unseen = 0
    var pressed = false

    var bubbleHover = false {
        didSet { if bubbleHover != oldValue { hoverChanged() } }
    }
    // Tracking the gap between windows doesn't need to redraw the views.
    @ObservationIgnored var peekHover = false
    func hoverRecent(_ inside: Bool) {
        guard peekHover != inside else { return }
        peekHover = inside
        hoverChanged()
    }

    var links: [String: LinkState] = [:]
    var syncPaused = SyncEngine.paused
    var devices: [String: String] = [:]
    var transfers: [String: Transfer] = [:]
    var linked: [Hello] = []
    private(set) var directPeers = DirectPeers.all
    private(set) var directHosts = Set(SyncEngine.enabledHosts.filter(DirectPeers.isDirect))
    var discoveredPeers: [DiscoveredPeer] = []
    var mascot = Mascots.active()
    var mascots = Mascots.all()
    var previewOnHover = UserDefaults.standard.object(forKey: "previewOnHover") as? Bool ?? true {
        didSet { UserDefaults.standard.set(previewOnHover, forKey: "previewOnHover"); hoverChanged() }
    }
    var showCount = UserDefaults.standard.object(forKey: "showTileCount") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showCount, forKey: "showTileCount") }
    }
    var hideBubble = UserDefaults.standard.bool(forKey: "hideBubble") {
        didSet { UserDefaults.standard.set(hideBubble, forKey: "hideBubble"); bubbleModeChanged() }
    }
    var bubbleShortcut = Shortcut.saved() { didSet { bubbleShortcut.save(); bubbleModeChanged() } }
    var recordingShortcut = false { didSet { bubbleModeChanged() } }
    var shortcutNote: String?
    let db = DB()
    @ObservationIgnored var pickClip: (Clip, Bool, Bool, @escaping (Bool) -> Void) -> Void = { _, _, _, done in done(false) }
    @ObservationIgnored var hoverChanged: () -> Void = {}
    @ObservationIgnored var clipDragChanged: (Bool) -> Void = { _ in }
    @ObservationIgnored var prefsChanged: (String) -> Void = { _ in }
    @ObservationIgnored var screenshotThumbnailChanged: (_ applyRequested: Bool) -> Void = { _ in }
    @ObservationIgnored var bubbleModeChanged: () -> Void = {}
    @ObservationIgnored var openApp: (AppPage) -> Void = { _ in }
    @ObservationIgnored var historyChanged: () -> Void = {}
    @ObservationIgnored var polish: (Clip) -> Void = { _ in }
    @ObservationIgnored var openPolishEditor: (URL) -> Void = { _ in }
    @ObservationIgnored var openRedactionEditor: (URL) -> Void = { _ in }
    func redact(_ clip: Clip) {
        if let path = clip.polishPath { openRedactionEditor(URL(fileURLWithPath: path)) }
    }
    var polishActivity: (clipID: Int64, status: OneShotStatus)?
    var polishToast: (source: URL, thumbnail: NSImage?)?

    func polishStatus(for clip: Clip) -> OneShotStatus? {
        polishActivity?.clipID == clip.id ? polishActivity?.status : nil
    }

    func editInPolish(_ clip: Clip) {
        if let path = clip.polishPath { openPolishEditor(URL(fileURLWithPath: path)) }
    }

    var selected: Clip? { clips.first { $0.id == selection } ?? clips.first }

    var nearbyDevices: [DiscoveredPeer] {
        let linkedIDs = Set(directPeers.map(\.id))
        return discoveredPeers.filter { !linkedIDs.contains($0.id) }
    }

    func refreshDirectPeers() {
        let peers = DirectPeers.all
        if directPeers != peers { directPeers = peers }
        let hosts = Set(SyncEngine.enabledHosts.filter(DirectPeers.isDirect))
        if directHosts != hosts { directHosts = hosts }
    }

    func isDirectConnected(_ peer: DirectPeer) -> Bool {
        !syncPaused && (linked.contains { $0.device == peer.id } || links[DirectPeers.alias(for: peer.id)]?.ok == true)
    }

    func setDirectHost(_ peer: DirectPeer, on: Bool) {
        SyncEngine.shared.setHost(DirectPeers.alias(for: peer.id), on: on)
        refreshDirectPeers()
    }

    func unlinkDirect(_ peer: DirectPeer) {
        SyncEngine.shared.setHost(DirectPeers.alias(for: peer.id), on: false)
        DirectPeers.remove(id: peer.id, engine: SyncEngine.shared)
        refreshDirectPeers()
    }

    func pick(_ clip: Clip, _ paste: Bool, asFile: Bool = false, done: @escaping (Bool) -> Void = { _ in }) {
        pickClip(clip, paste, asFile, done)
    }

    private func searchChanged() {
        if showingShortcuts { showingShortcuts = false }
        if !resettingSearch { reload() }
    }

    /// Clearing both fields on open must only run one search.
    func openSearch(reset: Bool) {
        if reset {
            resettingSearch = true
            if !query.isEmpty { query = "" }
            if filter != "all" { filter = "all" }
            resettingSearch = false
            selection = nil
        }
        reload()
    }

    /// What a filter's button looks for.
    static func scope(_ filter: String) -> (kind: String?, source: String?) {
        (["text", "image", "file"].contains(filter) ? filter : nil,
         ["iphone": "iPhone", "shots": "Screenshot", "downloads": "Downloads"][filter])
    }

    func reload() {
        let (kind, source) = Self.scope(filter)
        let clips = db.clips(kind: kind, source: source, query: query, sinceHours: Tier.sinceHours)
        results = Results(clips: clips,
                          locked: Tier.sinceHours.flatMap { db.count(kind: kind, source: source, query: query, olderThanHours: $0) } ?? 0,
                          matches: PictureMatches(query, in: clips, db: db))
        if clips.contains(where: { !$0.origin.isEmpty }) { refreshDeviceNames() }
        if !clips.contains(where: { $0.id == selection }) { selection = clips.first?.id }
        Thumbs.prewarm(clips.prefix(40))
    }

    /// Puts the text in a picture on the clipboard, as a copy of its own.
    func copyText(in clip: Clip) {
        PictureText.text(of: clip) { [weak self] text in
            guard let self else { return }
            guard let text else { self.tell("No text in that picture"); return }
            let copy = Clip(id: -1, kind: "text", text: text, file: nil, source: "Picture text", created: Date(), hash: "t:" + sha(text))
            // With Copied text off it only goes to the clipboard, like any other text.
            if Prefs.on("text") { self.db.upsert(kind: copy.kind, text: text, file: nil, source: copy.source, hash: copy.hash) }
            self.pick(self.db.clip(hash: copy.hash) ?? copy, false)
        }
    }

    @discardableResult
    func refreshDeviceNames() -> Bool {
        let names = db.deviceNames()
        guard names != devices else { return false }
        devices = names
        return true
    }

    func reloadRecent() {
        let latest = db.clips(limit: PanelMetrics.recentCount, sinceHours: Tier.sinceHours)
        if recent != latest { recent = latest }
        if recent.contains(where: { !$0.origin.isEmpty }) { refreshDeviceNames() }
        Thumbs.prewarm(recent)
    }

    /// Capture, sync, imports, edits and preference changes maintain Recent.
    /// A clip may also age out while the Mac is asleep, without any of those events.
    func expireRecent(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Tier.historyHours() * 3600)
        if recent.contains(where: { $0.created < cutoff }) { recent.removeAll { $0.created < cutoff } }
    }

    func setPref(_ key: String, _ on: Bool) {
        Prefs.set(key, on)
        prefsTick += 1
        reload()
        reloadRecent()
        prefsChanged(key)
    }

    func loadMascots() {
        AnimatedImage.clearCache()
        mascots = Mascots.all()
        mascot = Mascots.active()
    }

    func move(_ delta: Int) {
        guard !clips.isEmpty else { return }
        let i = clips.firstIndex { $0.id == selection } ?? 0
        let id = clips[min(max(i + delta, 0), clips.count - 1)].id
        guard id != selection else { return }
        // Only keyboard moves slide the highlight; a reload just puts it in place.
        withAnimation(Motion.reduced ? nil : Motion.snappy) { selection = id }
    }

    func cycleFilter(_ delta: Int) {
        let i = Self.filters.firstIndex { $0.tag == filter } ?? 0
        filter = Self.filters[(i + delta + Self.filters.count) % Self.filters.count].tag
    }

    // MARK: Deleting

    /// Gone from every list, but only really deleted once it's too late for Undo. Newest last.
    private(set) var leaving: [Leaving] = []
    struct Leaving { let clip: Clip, at: Double }
    /// Something went wrong that the lists alone don't show.
    var notice: String?
    static var undoTime: TimeInterval = 5
    @ObservationIgnored private var leavingWork: DispatchWorkItem?
    @ObservationIgnored private var noticeWork: DispatchWorkItem?
    // Deleting waits for whoever else is writing, and cleans up files. None of that may hold up the app.
    private static let deletes = DispatchQueue(label: "clipbubble.deletes", qos: .userInitiated)
    private static let deletesDB = DB() // initialized and used on `deletes` only

    func delete(_ c: Clip) {
        let i = clips.firstIndex { $0.id == c.id } ?? 0
        let at = max(Date().timeIntervalSince1970, c.created.timeIntervalSince1970)
        DB.leaving.add(c.id, at: at)
        withAnimation(Motion.reduced ? nil : Motion.snappy) {
            leaving.append(Leaving(clip: c, at: at))
            results.clips.removeAll { $0.id == c.id }
            if selection == c.id { selection = clips.isEmpty ? nil : clips[min(i, clips.count - 1)].id }
        }
        waitToDelete()
        reloadRecent()
        historyChanged()
    }

    /// Brings back the last one deleted. Nil when there's nothing to bring back.
    @discardableResult
    func undoDelete() -> Clip? {
        guard let last = leaving.last else { return nil }
        DB.leaving.remove([last.clip.id])
        withAnimation(Motion.reduced ? nil : Motion.snappy) {
            leaving.removeLast()
            reload()
            if clips.contains(where: { $0.id == last.clip.id }) { selection = last.clip.id }
        }
        waitToDelete()
        reloadRecent()
        historyChanged()
        return last.clip
    }

    private func waitToDelete() {
        leavingWork?.cancel()
        leavingWork = leaving.isEmpty ? nil : .onMain(after: Self.undoTime) { [weak self] in self?.finishDeleting() }
    }

    /// Too late for Undo, or the app is quitting, which has to wait for it.
    func finishDeleting(wait: Bool = false) {
        leavingWork?.cancel()
        let rows = leaving
        guard !rows.isEmpty else {
            // One that's already under way counts too.
            if wait { Self.deletes.sync {} }
            return
        }
        withAnimation(Motion.reduced ? nil : Motion.snappy) { leaving = [] }
        let work = { [weak self] in
            let left = rows.filter { !Self.deletesDB.delete(ids: [$0.clip.id], at: $0.at) }
            DB.leaving.remove(rows.map(\.clip.id))
            guard !left.isEmpty else { return }
            DispatchQueue.main.async { self?.deleteFailed(left.count == 1 ? "Couldn’t delete that. Try again." : "Couldn’t delete \(left.count) items. Try again.") }
        }
        if wait { Self.deletes.sync(execute: work) } else { Self.deletes.async(execute: work) }
    }

    /// Everything, here and on linked devices.
    func clearHistory() {
        leavingWork?.cancel()
        let rows = leaving.map(\.clip.id)
        leaving = []
        results = Results()
        recent = []
        Self.deletes.async { [weak self] in
            let cleared = Self.deletesDB.deleteAll()
            DB.leaving.remove(rows)
            DispatchQueue.main.async {
                guard cleared else { self?.deleteFailed("Couldn’t clear history. Try again."); return }
                self?.refresh()
            }
        }
    }

    private func deleteFailed(_ why: String) {
        refresh()
        tell(why)
    }

    private func tell(_ what: String) {
        notice = what
        noticeWork?.cancel()
        noticeWork = .onMain(after: 5) { [weak self] in self?.notice = nil }
    }

    private func refresh() { reload(); reloadRecent(); historyChanged() }
}

// MARK: - Shortcuts

/// A global shortcut. `code` and `mods` are what Carbon registers; `label` is what the keyboard said when it was recorded.
struct Shortcut: Codable, Equatable {
    static let panel = Shortcut(code: UInt32(kVK_ANSI_V), mods: UInt32(controlKey | optionKey), label: "⌃⌥V")
    static let bubble = Shortcut(code: UInt32(kVK_ANSI_B), mods: UInt32(controlKey | optionKey), label: "⌃⌥B")
    var code: UInt32, mods: UInt32, label: String

    static func == (a: Shortcut, b: Shortcut) -> Bool { a.code == b.code && a.mods == b.mods }

    init(code: UInt32, mods: UInt32, label: String) { self.code = code; self.mods = mods; self.label = label }

    /// Nil for keys that can't be a global shortcut: it needs ⌃ or ⌘ plus another modifier, so typing and ⌘C keep working.
    init?(_ e: NSEvent) {
        let held: [(NSEvent.ModifierFlags, Int, String)] = [(.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")]
        let on = held.filter { e.modifierFlags.contains($0.0) }
        guard on.count >= 2, e.modifierFlags.contains(.control) || e.modifierFlags.contains(.command) else { return nil }
        let key = Int(e.keyCode) == kVK_Space ? "Space" : (e.charactersIgnoringModifiers ?? "").uppercased()
        // Tab, Return, arrows and F-keys have no character a label could show.
        let printable = CharacterSet.alphanumerics.union(.punctuationCharacters).union(.symbols)
        guard !key.isEmpty, key.unicodeScalars.allSatisfy(printable.contains) else { return nil }
        self.init(code: UInt32(e.keyCode), mods: on.reduce(0) { $0 | UInt32($1.1) }, label: on.map(\.2).joined() + key)
    }

    static func saved() -> Shortcut {
        UserDefaults.standard.data(forKey: "bubbleHotkey").flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) } ?? .bubble
    }

    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "bubbleHotkey") }
}

// MARK: - Thumbnails

/// Decodes small thumbnails off the main thread and keeps them in memory, so rows never flash.
/// Requests for the same image share one decode, and only a few decode at once, so a fast scroll can't pile up threads.
enum Thumbs {
    /// Bounded by decoded bytes, so a long scroll through big screenshots or a few full-size previews can't
    /// keep hundreds of megabytes alive. Row thumbnails are tiny and stay; the large ones are evicted first.
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.name = "clipbubble.thumbs"
        c.totalCostLimit = 160 * 1024 * 1024
        c.countLimit = 1500
        return c
    }()
    private static var dims: [String: CGSize] = [:]   // main thread only
    private static var waiting: [NSString: [(NSImage?) -> Void]] = [:]   // main thread only
    private static let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "clipbubble.thumbs"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 4
        return q
    }()

    private static func key(_ path: String, _ px: Int) -> NSString { "\(px)|\(path)" as NSString }
    static func cached(_ path: String, _ px: Int) -> NSImage? { cache.object(forKey: key(path, px)) }
    static func size(of path: String) -> CGSize? { dims[path] }

    /// What's on screen goes ahead of what might be scrolled to.
    private static var queued: [NSString: Operation] = [:]   // main thread only

    /// Call on the main thread; `done` runs there too.
    static func load(_ path: String, _ px: Int, ahead: Bool = false, done: @escaping (NSImage?) -> Void) {
        if let hit = cached(path, px) { done(hit); return }
        let k = key(path, px)
        if waiting[k] != nil {
            waiting[k]!.append(done)
            if !ahead { queued[k]?.queuePriority = .high }
            return
        }
        waiting[k] = [done]
        decode(path, px, priority: ahead ? .low : .high, attempt: 0) { img, size in
            queued[k] = nil
            if let size {
                // Pixel sizes are tiny, but a week of screenshots is unbounded: start over rather than grow forever.
                if dims.count > 4000 { dims.removeAll(keepingCapacity: true) }
                dims[path] = size
            }
            waiting.removeValue(forKey: k)?.forEach { $0(img) }
        }
    }

    private static func decode(_ path: String, _ px: Int, priority: Operation.QueuePriority, attempt: Int,
                               done: @escaping (NSImage?, CGSize?) -> Void) {
        let work = BlockOperation {
            let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
            let props = src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            // Decoded here, so drawing on the main thread never has to.
            let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: px,
                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            let cg = src.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, opts) }
            let img = cg.map { NSImage(cgImage: $0, size: .zero) }
            if img == nil, attempt == 0, FileManager.default.fileExists(atPath: path) {
                // A brand-new screenshot may still be flushing bytes to disk; retry once shortly after.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { decode(path, px, priority: priority, attempt: 1, done: done) }
                return
            }
            if let img, let cg { cache.setObject(img, forKey: key(path, px), cost: cg.bytesPerRow * cg.height) }
            let w = props?[kCGImagePropertyPixelWidth] as? Int, h = props?[kCGImagePropertyPixelHeight] as? Int
            let size = w.flatMap { w in h.map { CGSize(width: w, height: $0) } }
            DispatchQueue.main.async { done(img, size) }
        }
        work.queuePriority = priority
        queued[key(path, px)] = work
        queue.addOperation(work)
    }

    static func prewarm<S: Sequence>(_ clips: S) where S.Element == Clip {
        for c in clips where !c.remote { if let p = c.imagePath, cached(p, 64) == nil { load(p, 64, ahead: true) { _ in } } }
    }
}

struct Thumb: View {
    let path: String
    let px: Int
    var fit = false
    /// Rounds the picture itself, so a fitted one keeps its corners instead of the box around it.
    var corner: CGFloat = 0
    @State private var missing = false
    @State private var image: NSImage?

    init(path: String, px: Int, fit: Bool = false, corner: CGFloat = 0) {
        self.path = path
        self.px = px
        self.fit = fit
        self.corner = corner
        _image = State(initialValue: Thumbs.cached(path, px))
    }

    var body: some View {
        // Let the tile set the size, even when an aspect-filled image is much wider or taller.
        Color.clear
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: fit ? .fit : .fill)
                        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                        .transition(.opacity)
                } else {
                    RoundedRectangle(cornerRadius: corner, style: .continuous).fill(Color.primary.opacity(0.06))
                        .overlay {
                            if missing {
                                Image(systemName: "photo").font(.system(size: fit ? 30 : 13))
                                    .foregroundStyle(.secondary).accessibilityLabel("Preview unavailable")
                            }
                        }
                }
            }
            .clipped()
            .onAppear {
                guard image == nil else { return }
                // One that was already decoded shows at once; one that wasn't fades in rather than popping.
                Thumbs.load(path, px) { img in
                    withAnimation(.easeOut(duration: 0.18)) { image = img; missing = img == nil }
                }
            }
    }
}

/// Finder icons for file rows, cards and previews. Asking NSWorkspace touches the disk (and a slow volume can stall),
/// so each path is looked up once and then drawn from memory on every scroll, hover and redraw.
enum FileIcons {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.name = "clipbubble.fileicons"
        c.countLimit = 400
        return c
    }()

    static func icon(_ path: String) -> NSImage {
        if let hit = cache.object(forKey: path as NSString) { return hit }
        let img = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(img, forKey: path as NSString)
        return img
    }
}

// MARK: - Helpers

/// What an empty list says, so an empty filter never claims nothing was ever copied.
struct EmptyHistory {
    let symbol: String, title: String, hint: String?

    init(filter: String, query: String) {
        if !query.isEmpty {
            symbol = "magnifyingglass"
            title = "No matches for “\(query)”"
            hint = filter == "all" ? "Try fewer words" : "Try fewer words, or search All"
            return
        }
        switch filter {
        case "text": (symbol, title, hint) = ("text.alignleft", "No text yet", "Copied words and links show up here")
        case "image": (symbol, title, hint) = ("photo", "No images yet", "Copy a picture and it lands here")
        case "file": (symbol, title, hint) = ("doc", "No files yet", "Copy a file in Finder and it lands here")
        case "shots": (symbol, title, hint) = ("camera.viewfinder", "No screenshots yet", "Press ⇧⌘4 and it lands here")
        case "downloads": (symbol, title, hint) = ("arrow.down.circle", "No downloads yet", "New files in Downloads show up here")
        case "iphone": (symbol, title, hint) = ("iphone", "Nothing from your iPhone yet", "Copy on your iPhone and it lands here")
        default: (symbol, title, hint) = ("doc.on.clipboard", "Copy anything — it lands here", nil)
        }
    }
}

/// One formatter for every transfer row, instead of a new one per redraw.
let byteFormatter = ByteCountFormatter()

func ago(_ d: Date, asOf now: Date = Date()) -> String {
    let s = Int(now.timeIntervalSince(d))
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

/// `#RRGGBB` or `RRGGBB` → a color.
func hexColor(_ s: String) -> Color? {
    var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.hasPrefix("#") { t.removeFirst() }
    guard t.count == 6, let v = UInt32(t, radix: 16) else { return nil }
    return Color(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
}

/// Relative luminance (0 black … 1 white) of a `#RRGGBB` color, for picking a label that stays readable on it.
func hexLuminance(_ s: String) -> Double? {
    var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.hasPrefix("#") { t.removeFirst() }
    guard t.count == 6, let v = UInt32(t, radix: 16) else { return nil }
    func linear(_ c: UInt32) -> Double {
        let x = Double(c & 0xFF) / 255
        return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(v >> 16) + 0.7152 * linear(v >> 8) + 0.0722 * linear(v)
}

func isURL(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return (t.hasPrefix("http://") || t.hasPrefix("https://")) && !t.contains(where: \.isWhitespace)
}

/// A display as the bubble and panel use it. Tests make their own, away from every real one, so a run stays off screen.
struct Display {
    let id: Int?
    let frame: NSRect, visible: NSRect

    static var real: [Display] {
        NSScreen.screens.map { Display(id: $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? Int, frame: $0.frame, visible: $0.visibleFrame) }
    }
}

/// Hosting view that takes the first click even when its window isn't key.
private final class ClickThroughHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Windows

final class FloatingPanel: NSPanel {
    lazy var fade = WindowFade(self)
    private let keyable: Bool

    init(size: NSSize, keyable: Bool) {
        self.keyable = keyable
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        appearance = NSAppearance(named: .darkAqua)
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { keyable }
}

/// The AppKit windows and their SwiftUI views share the same point sizes.
enum PanelMetrics {
    static let radius = KRNLTokens.Radius.accessoryFrame
    static let inset = KRNLTokens.Spacing.accessoryInset
    static let inner = KRNLTokens.Radius.accessoryPage
    static let listInset = KRNLTokens.Spacing.xs
    static let row = KRNLTokens.Size.accessoryRow
    static let hit = KRNLTokens.Size.accessoryHit
    // The header surrounds a 28 pt control with a full text inset above and below.
    // Keep those margins independent of the result rows and the generated KRNL tokens.
    static let search = hit + 2 * KRNLTokens.Spacing.accessoryText
    static let utility = KRNLTokens.Size.accessoryButton
    static let quickCount = 9
    static let recentCount = 3
    static let panel = NSSize(width: 400, height: search + utility + row * CGFloat(quickCount) + 2 * listInset + inset)
    static let peekWidth: CGFloat = 300
    static func peekSize(rows: Int) -> NSSize {
        // The empty message occupies one row. Avoid a SwiftUI measurement during hover.
        NSSize(width: peekWidth, height: utility + CGFloat(max(1, rows)) * row + listInset * 2 + inset)
    }
    static let tile: CGFloat = 40
    static let target: CGFloat = 64
    static let tileInset = (target - tile) / 2
    static let gap = KRNLTokens.Spacing.sm
}

/// What a small floating window shows. The SwiftUI surface supplies the fill, and opaque content needs no live desktop blur.
func hosted<V: View>(_ view: V, size: NSSize, radius: CGFloat) -> NSView {
    let host = ClickThroughHostingView(rootView: view)
    host.sizingOptions = []
    return rounded(host, size: size, radius: radius)
}

/// `host` filling a view with round corners.
func rounded(_ host: NSView, size: NSSize, radius: CGFloat) -> NSView {
    let v = NSView(frame: NSRect(origin: .zero, size: size))
    v.wantsLayer = true
    v.autoresizingMask = [.width, .height]
    v.layer?.cornerRadius = radius
    v.layer?.cornerCurve = .continuous
    v.layer?.masksToBounds = true
    host.frame = v.bounds
    host.autoresizingMask = [.width, .height]
    v.addSubview(host)
    return v
}

/// Click toggles the panel; drag moves the bubble, and releasing snaps it to the nearest corner.
final class BubbleView: NSView {
    var status: () -> String = { "" }
    var onClick: () -> Void = {}
    var onPress: (Bool) -> Void = { _ in }
    var onDragStart: () -> Void = {}
    var onDragEnd: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }
    var onMenu: () -> NSMenu = { NSMenu() }
    private var downAt = NSPoint.zero
    private var startOrigin = NSPoint.zero
    private var moved = false
    private var contextClick = false
    override func hitTest(_ p: NSPoint) -> NSView? { frame.contains(p) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { "ClipBubble" }
    override func accessibilityValue() -> Any? { status() }
    override func accessibilityHelp() -> String? { "Show clipboard history. Drag to move to another corner." }
    override func accessibilityPerformShowMenu() -> Bool {
        onMenu().popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self)
    }
    override func accessibilityPerformPress() -> Bool { onClick(); return true }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds.insetBy(dx: 9, dy: 9), options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self))
    }
    override func mouseEntered(with e: NSEvent) { onHover(true) }
    override func mouseExited(with e: NSEvent) { onHover(false) }

    override func mouseDown(with e: NSEvent) {
        contextClick = e.modifierFlags.contains(.control)
        if contextClick { rightMouseDown(with: e); return }
        downAt = NSEvent.mouseLocation
        startOrigin = window?.frame.origin ?? .zero
        moved = false
        onPress(true)
    }

    override func mouseDragged(with e: NSEvent) {
        guard !contextClick else { return }
        let p = NSEvent.mouseLocation
        if !moved {
            guard hypot(p.x - downAt.x, p.y - downAt.y) > 3 else { return }
            moved = true
            onDragStart()
            // A snap that was still settling stops where it was, and the drag carries on from there.
            startOrigin = window?.frame.origin ?? startOrigin
        }
        window?.setFrameOrigin(NSPoint(x: startOrigin.x + p.x - downAt.x, y: startOrigin.y + p.y - downAt.y))
    }

    override func mouseUp(with e: NSEvent) {
        guard !contextClick else { contextClick = false; return }
        onPress(false)
        moved ? onDragEnd() : onClick()
    }

    override func rightMouseDown(with e: NSEvent) { NSMenu.popUpContextMenu(onMenu(), with: e, for: self) }
}

/// A menu item that runs a closure.
final class MenuAction: NSObject {
    private let run: () -> Void
    private init(_ run: @escaping () -> Void) { self.run = run }
    @objc private func fire() { run() }

    static func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
        let target = MenuAction(run)
        let i = NSMenuItem(title: title, action: #selector(fire), keyEquivalent: "")
        i.target = target
        i.representedObject = target   // the item keeps its target alive
        return i
    }
}

// MARK: - Floating tile

struct FloatingTile: View {
    let model: Model
    @ObservedObject private var health = LinkHealth.shared
    @AppStorage(ClipAppearance.key) var look = ClipAppearance.mixed

    private var light: Bool { (look == .light) != model.pressed }
    private var edge: Color {
        if model.pulse { return K.attention }
        if model.bubbleHover { return (light ? K.ink : K.chalk).opacity(0.52) }
        return light ? K.field : K.smoke
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        TileArtwork(mark: model.mascot, hover: model.bubbleHover, pressed: model.pressed || model.pulse)
            .frame(width: PanelMetrics.tile, height: PanelMetrics.tile)
            .background(light ? K.sheet : (model.bubbleHover ? K.hover : K.frame), in: shape)
            .overlay(shape.strokeBorder(edge, lineWidth: model.pulse ? 2 : 1))
            .overlay(alignment: .topTrailing) {
                if model.showCount && model.unseen > 0 {
                    Text(model.unseen > 99 ? "99+" : "\(model.unseen)")
                        .font(.fact(11))
                        .padding(.horizontal, 4).frame(minWidth: 17, minHeight: 17)
                        .foregroundStyle(K.ink).background(K.apricot, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(K.frame, lineWidth: 1))
                        .offset(x: 7, y: -7).transition(.opacity)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if model.syncPaused && !SyncEngine.enabledHosts.isEmpty {
                    warning("pause.fill").help("Sync is paused")
                } else if let issue = health.issues.first {
                    warning("exclamationmark").help(issue.title)
                }
            }
            .scaleEffect(model.pressed && !Motion.reduced ? 0.95 : 1)
            .animation(Motion.touch, value: model.pressed)
            .animation(Motion.touch, value: model.pulse)
            .animation(Motion.touch, value: model.bubbleHover)
            .frame(width: PanelMetrics.target, height: PanelMetrics.target)
    }

    private func warning(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 9, weight: .bold))
            .frame(width: 15, height: 15).foregroundStyle(K.ink)
            .background(K.sheet, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(K.frame))
            .offset(x: -4, y: 4)
    }
}

// MARK: - Rows

extension Clip {
    /// Only the start of the text matters for a row, so long copies don't slow the list. Counted in bytes, because
    /// stepping over 20,000 characters takes longer than drawing the row.
    var head: Substring { Substring(text.utf8.prefix(20_000)) }

    private var firstLine: String {
        let line = head.drop(while: \.isWhitespace).prefix(200).prefix(while: { !$0.isNewline })
        return String(line).trimmingCharacters(in: .whitespaces)
    }

    /// A compact label only. Paste, drag, search and the context menu use the original clip.
    var rowLink: (host: String, path: String)? {
        guard kind == "text" else { return nil }
        let line = firstLine
        guard isURL(line) else { return nil }
        let address = line.dropFirst(line.hasPrefix("https://") ? 8 : 7)
        let authority = address.prefix { !"/?#".contains($0) }
        guard !authority.isEmpty, !authority.contains("@") else { return nil }
        let host = authority.hasPrefix("www.") && authority.dropFirst(4).contains(".") ? authority.dropFirst(4) : authority
        let tail = address.dropFirst(authority.count)
        return (String(host), tail == "/" ? "" : String(tail))
    }

    var clipboardTitle: String {
        switch kind {
        case "image":
            guard let p = imagePath, let s = Thumbs.size(of: p) else { return "Image" }
            return "Image  \(Int(s.width))×\(Int(s.height))"
        case "file": return paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        default:
            let t = firstLine
            return isURL(t) ? t.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "") : t
        }
    }
    /// Only abbreviate a system-generated screenshot name. Recopying a file changes
    /// the age of the row, so the time in the title comes from the name itself.
    var quickTitle: String {
        let full = clipboardTitle
        guard source == "Screenshot", kind == "file", paths.count == 1,
              let match = full.wholeMatch(of: Self.screenshotName) else { return full }
        let today = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let date = match.1 == today ? "" : "\(match.1) · "
        let suffix = match.5.map { " " + $0 } ?? ""
        return "Screenshot · \(date)\(match.2):\(match.3):\(match.4)\(suffix)"
    }

    private static let screenshotName = #/Screenshot (\d{4}-\d{2}-\d{2}) at (\d{1,2})\.(\d{2})\.(\d{2})(?:\s*([AP]M))?\.(?:png|jpg|jpeg|heic|tiff|pdf)/#

}

struct Row: View, Equatable {
    let clip: Clip
    /// The 1–9 to press with ⌘, for the first nine in Quick Search.
    var number: Int?
    let selected: Bool
    let age: String
    let transfer: Transfer?
    let polishStatus: OneShotStatus?
    var match: PictureMatch?
    let model: Model        // not observed, so a row redraws only when its own inputs change
    var look: ClipAppearance = .mixed
    /// In Recent, where there's room for the name and nothing else.
    var peek = false
    @State private var hover = false

    static func == (a: Row, b: Row) -> Bool {
        a.clip == b.clip && a.number == b.number && a.selected == b.selected && a.age == b.age
            && a.transfer == b.transfer && a.polishStatus == b.polishStatus && a.match == b.match
            && a.look == b.look && a.peek == b.peek
    }

    private var secondary: Color { selected ? look.hoverText : look.muted }
    @State private var dimensions: CGSize?

    private func detail(_ title: String) -> String {
        if !clip.origin.isEmpty { return model.devices[clip.origin] ?? "Other device" }
        if clip.source == "Screenshot" || clip.source == "Polished" {
            if let size = dimensions ?? clip.imagePath.flatMap(Thumbs.size) {
                return "\(Int(size.width)) × \(Int(size.height))"
            }
            if clip.source == "Screenshot" && title.hasPrefix("Screenshot") { return "" }
        }
        return clip.source
    }

    @ViewBuilder private func name(_ title: String) -> some View {
        let size = KRNLTokens.FontSize.accessoryRow
        if let match {
            match.label(look: secondary, size: size)
        } else if let link = clip.rowLink {
            // A single line shares one truncation point, even if the host is wider than the row.
            (Text(verbatim: link.host).font(.label(size)) + Text(verbatim: link.path).font(.read(size)).foregroundColor(secondary))
                .lineLimit(1).truncationMode(.tail)
        } else {
            Text(verbatim: title)
                .font(selected ? .label(size) : .read(size))
                .lineLimit(1).truncationMode(clip.kind == "file" ? .middle : .tail)
        }
    }

    @ViewBuilder private func content(_ title: String) -> some View {
        let detail = peek || transfer != nil ? "" : detail(title)
        if detail.isEmpty {
            name(title).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            NameAndDetail {
                name(title)
                // The row's own description has this too.
                Text(verbatim: detail).font(.read(12)).foregroundStyle(secondary).fixedSize().accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var imageActions: some View {
        Button { model.redact(clip) } label: {
            Image(systemName: "eye.slash").font(.system(size: 12, weight: .medium)).frame(width: PanelMetrics.hit, height: PanelMetrics.hit)
        }
        .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 6), rest: 0.08))
        .accessibilityLabel("Redact").help("Redact  ⇧⌘X")
        Button {
            if NSEvent.modifierFlags.contains(.option) { model.editInPolish(clip) }
            else { model.polish(clip) }
        } label: {
            Group {
                if polishStatus == .rendering { ProgressView().controlSize(.mini) }
                else {
                    Image(systemName: polishStatus?.symbol ?? "sparkles").font(.system(size: 12, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
                .frame(width: PanelMetrics.hit, height: PanelMetrics.hit)
        }
        .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 6), rest: 0.08))
        .accessibilityLabel("Polish and copy")
        .help("Polish and copy  ⌘E\nEdit in Polish  ⇧⌘E or ⌥-click")
        .transition(.opacity)
    }

    /// Reserve the same trailing space while hovering so actions never move the title.
    @ViewBuilder private var trailing: some View {
        if let t = transfer {
            ProgressView(value: t.fraction).progressViewStyle(.linear).frame(width: 42).controlSize(.mini)
            Button { SyncEngine.shared.cancelTransfer(clip.hash) } label: {
                Image(systemName: "xmark.circle").frame(width: PanelMetrics.hit, height: PanelMetrics.hit)
            }
            .buttonStyle(.plain).help("Stop transfer").accessibilityLabel("Stop transfer")
        } else if clip.remote {
            Button { SyncEngine.shared.get(clip.hash) } label: {
                Label("Get", systemImage: "arrow.down.circle").font(.label(12)).frame(minHeight: PanelMetrics.hit)
            }
            .buttonStyle(.plain).help("Download from \(model.devices[clip.origin] ?? "the other device")")
        } else {
            let editable = clip.polishPath != nil
            HStack(spacing: 6) {
                if editable && (hover || polishStatus != nil) {
                    imageActions
                } else {
                    Text(age).font(.fact(11)).foregroundStyle(secondary).fixedSize()
                    if let number {
                        Text("⌘\(number)").font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(selected ? look.selectedText : secondary)
                            .frame(width: 25, height: 19)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill((selected ? look.selectedText : look.text).opacity(selected ? 0.14 : 0.055)))
                    }
                }
            }
            .frame(width: number != nil || editable ? 60 : 23, alignment: .trailing)
        }
    }

    var body: some View {
        let title = clip.quickTitle, subtitle = subtitle
        HStack(spacing: 7) {
            Tile(clip: clip, compact: true, highlighted: hover || selected)
            content(title)
            trailing
        }
        .padding(.horizontal, 6).frame(height: PanelMetrics.row)
        .foregroundStyle(selected ? look.selectedText : look.text)
        .environment(\.colorScheme, selected ? look.selectedScheme : look.scheme)
        .background {
            if hover, !selected {
                RoundedRectangle(cornerRadius: PanelMetrics.inner, style: .continuous).fill(look.text.opacity(look == .dark ? 0.105 : 0.067))
            }
        }
        .contentShape(Rectangle())
        .onHover { h in withAnimation(Motion.touch) { hover = h } }
        .warmsDrag(clip, hover)
        .onAppear {
            if !peek, !clip.remote, let path = clip.imagePath,
               clip.source == "Screenshot" || clip.source == "Polished" {
                Thumbs.load(path, 64) { _ in dimensions = Thumbs.size(of: path) }
            }
        }
        .help(clip.clipboardTitle + "\n" + subtitle)
        .onTapGesture { model.pick(clip, !NSEvent.modifierFlags.contains(.option)) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityValue(subtitle)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.pick(clip, true) }
        .accessibilityAction(named: "Copy") { model.pick(clip, false) }
        .attachmentDrag(clip, model: model)
        .contextMenu {
            if !clip.remote {
                Button("Paste") { model.pick(clip, true) }
                Button("Copy") { model.pick(clip, false) }
                if clip.singleImage != nil {
                    Button("Copy as File") { model.pick(clip, false, asFile: true) }
                }
                if clip.polishPath != nil {
                    Button("Redact…") { model.redact(clip) }
                    Button("Polish") { model.polish(clip) }
                    Button("Edit in Polish…") { model.editInPolish(clip) }
                }
                if clip.imagePath != nil { Button("Copy Text") { model.copyText(in: clip) } }
                if let p = clip.imagePath ?? clip.paths.first {
                    Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
                }
            }
            if clip.remote && transfer == nil {
                Button("Get from \(model.devices[clip.origin] ?? "other device")") { SyncEngine.shared.get(clip.hash) }
            } else if clip.kind != "text", !clip.remote, !model.linked.isEmpty {
                Menu("Send to") {
                    ForEach(model.linked, id: \.device) { h in
                        Button(h.name) { SyncEngine.shared.send(clip.hash, toDevice: h.device) }
                    }
                }
            }
            if transfer != nil { Button("Stop transfer") { SyncEngine.shared.cancelTransfer(clip.hash) } }
            Divider()
            Button("Delete") { model.delete(clip) }
        }
    }

    private var subtitle: String {
        if let t = transfer {
            let f = byteFormatter
            return "\(t.sending ? "Sending to" : "Getting from") \(t.peer) · \(f.string(fromByteCount: t.done)) of \(f.string(fromByteCount: t.total))"
        }
        var parts = [clip.source, ago(clip.created)].filter { !$0.isEmpty }
        if !clip.origin.isEmpty { parts.insert(model.devices[clip.origin] ?? "Other device", at: 0) }
        if clip.remote {
            parts.append("not downloaded yet")
        } else if clip.kind == "file", clip.source == "Screenshot" || clip.source == "Polished" {
            if let path = clip.imagePath, let size = Thumbs.size(of: path) {
                parts.append("\(Int(size.width)) × \(Int(size.height))")
            }
        } else if clip.kind == "file", let p = clip.paths.first {
            let parent = (p as NSString).deletingLastPathComponent as NSString
            if parent.lastPathComponent != clip.source { parts.append(parent.abbreviatingWithTildeInPath) }
        } else if clip.kind == "text" {
            let head = clip.head, lines = head.split(whereSeparator: \.isNewline).count
            if lines > 1 { parts.append(head.endIndex < clip.text.endIndex ? "\(lines)+ lines" : "\(lines) lines") }
        }
        return parts.joined(separator: " · ")
    }
}

/// A name with its detail at the end of the row, or only the name when there isn't room for all of both. `ViewThatFits`
/// can choose too, but it makes every row twice.
private struct NameAndDetail: Layout {
    static let gap: CGFloat = 20

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let name = subviews[0].sizeThatFits(.unspecified), detail = subviews[1].sizeThatFits(.unspecified)
        return CGSize(width: proposal.width ?? name.width + Self.gap + detail.width, height: max(name.height, detail.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let name = subviews[0].sizeThatFits(.unspecified), detail = subviews[1].sizeThatFits(.unspecified)
        let fits = name.width + Self.gap + detail.width <= bounds.width
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: fits ? .unspecified : ProposedViewSize(width: bounds.width, height: nil))
        // Without room for it, far outside the list, which clips.
        subviews[1].place(at: CGPoint(x: bounds.maxX + (fits ? 0 : 10_000), y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

struct Tile: View {
    let clip: Clip
    var compact = false
    var highlighted = false
    var side: CGFloat?
    @Environment(\.colorScheme) private var scheme
    private var edge: CGFloat { side ?? (compact ? 22 : KRNLTokens.Size.tile) }
    private var radius: CGFloat { edge < 26 ? 5 : 7 }
    private var accent: Color { scheme == .dark ? K.coral : K.focus }

    var body: some View {
        Group {
            if clip.remote {
                symbol("icloud.and.arrow.down", Color.primary)
            } else if let p = clip.imagePath {
                Thumb(path: p, px: 64).id(p)
            } else if let p = clip.paths.first {
                // A Finder icon can block on a network volume. Compact rows never
                // need to resolve the file just to open the menu.
                if compact { symbol("doc", highlighted ? accent : .primary) }
                else { Image(nsImage: FileIcons.icon(p)).resizable().padding(2) }
            } else if let c = swatch {
                c
            } else if clip.rowLink != nil {
                symbol("link", compact ? accent : .primary)
            } else {
                symbol("text.alignleft", highlighted && compact ? accent : .primary)
            }
        }
        .frame(width: edge, height: edge)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay {
            if !compact || clip.imagePath != nil || swatch != nil {
                RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.primary.opacity(0.1))
            }
        }
    }

    private var swatch: Color? {
        // Never trim a whole document to decide whether to paint a tiny color chip.
        guard clip.kind == "text", clip.text.utf8.count <= 64 else { return nil }
        return hexColor(clip.text)
    }

    private func symbol(_ name: String, _ tint: Color) -> some View {
        Image(systemName: name).font(.system(size: 12, weight: compact ? .medium : .semibold))
            .foregroundStyle(tint.opacity(compact ? 0.94 : 0.85))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(tint.opacity(compact ? (scheme == .dark ? 0.12 : 0.07) : 0.12))
    }
}

/// ⌘Z, wherever Z is on this keyboard.
func isUndo(_ e: NSEvent) -> Bool {
    e.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
        && e.charactersIgnoringModifiers?.lowercased() == "z"
}

/// Floats over a list for as long as what was just deleted can come back, or says why something didn't work.
struct DeletedToast: View {
    let model: Model
    let look: ClipAppearance
    var undo: () -> Void

    var body: some View {
        Group {
            if let notice = model.notice {
                pill { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)); Text(notice).padding(.trailing, 6) }
            } else if !model.leaving.isEmpty {
                pill {
                    Text(model.leaving.count == 1 ? "Deleted" : "\(model.leaving.count) deleted").monospacedDigit()
                    Button(action: undo) {
                        HStack(spacing: 7) { Text("Undo"); ShortcutKey(text: "⌘Z") }
                            .padding(.leading, 9).padding(.trailing, 5).frame(height: 26)
                    }
                    .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 7, style: .continuous), rest: 0.1))
                    .accessibilityLabel("Undo delete")
                }
            }
        }
        .padding(.bottom, 10)
        .animation(Motion.reduced ? nil : Motion.snappy, value: model.leaving.count)
        .animation(Motion.reduced ? nil : Motion.snappy, value: model.notice)
    }

    private func pill<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 10) { content() }
            .font(.label(12.5)).foregroundStyle(look.selectedText)
            .padding(.leading, 13).padding(.trailing, 5).frame(height: 36)
            .background(look.selection, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .environment(\.colorScheme, look.selectedScheme)
            .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
            .lineLimit(1).fixedSize()
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Panel

/// Quick Search. Each part reads only what it shows, so typing or an arrow key redraws just the parts that changed.
struct PanelView: View {
    let model: Model
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(model: model, look: look)
            PanelFilters(model: model, look: look)
            PanelPage(model: model, look: look)
            PanelNotices(model: model, look: look)
        }
        .padding([.horizontal, .bottom], PanelMetrics.inset)
        .frame(width: PanelMetrics.panel.width, height: PanelMetrics.panel.height)
        .foregroundStyle(look.frameText)
        .background(look.frame)
        .tint(look.frameScheme == .dark ? K.coral : K.focus)
        .environment(\.colorScheme, look.frameScheme)
        .overlay(RoundedRectangle(cornerRadius: PanelMetrics.radius, style: .continuous).strokeBorder(look.divider))
        .clipShape(RoundedRectangle(cornerRadius: PanelMetrics.radius, style: .continuous))
    }
}

private struct PanelHeader: View {
    @Bindable var model: Model
    let look: ClipAppearance
    @ObservedObject private var updater = Updater.shared
    @FocusState private var searchFocused: Bool

    private var updateAvailable: Bool { if case .available = updater.state { return true } else { return false } }

    var body: some View {
        HStack(spacing: KRNLTokens.Spacing.sm) {
            Button {
                if model.previewing { model.previewing = false }
                else { model.openApp(.history) }
            } label: {
                Group {
                    if model.previewing { Image(systemName: "chevron.left").font(.system(size: 14, weight: .medium)) }
                    else { ClipMark(size: 22) }
                }.frame(width: PanelMetrics.hit, height: PanelMetrics.hit)
            }
            .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 7)))
            .accessibilityLabel(model.previewing ? "Back to results" : "Open history")
            .help(model.previewing ? "Back to results  esc" : "Open history")
            TextField("Search clipboard", text: $model.query,
                      prompt: Text("Search clipboard").foregroundColor(look.quiet))
                .textFieldStyle(.plain).font(.read(14)).focused($searchFocused)
            if !model.query.isEmpty {
                Button { model.query = "" } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 6)))
                .help("Clear search  esc").accessibilityLabel("Clear search")
            }
            Button { model.showingShortcuts.toggle() } label: {
                Image(systemName: model.showingShortcuts ? "questionmark.circle.fill" : "questionmark.circle")
                    .font(.system(size: 14)).foregroundStyle(model.showingShortcuts ? look.frameText : look.quiet)
                    .frame(width: PanelMetrics.hit, height: PanelMetrics.hit)
            }
            .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 6)))
            .help("Keyboard shortcuts  ⌘/").accessibilityLabel("Keyboard shortcuts")
            .accessibilityAddTraits(model.showingShortcuts ? .isSelected : [])
            Button { model.openApp(.general) } label: {
                Image(systemName: "gearshape").font(.system(size: 15)).foregroundStyle(look.quiet)
                    .frame(width: PanelMetrics.hit, height: PanelMetrics.hit)
                    .overlay(alignment: .topTrailing) {
                        if updateAvailable { Circle().fill(K.attention).frame(width: 6, height: 6).offset(x: -2, y: 2) }
                    }
            }
            .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 6)))
            .accessibilityLabel("Settings")
            .help(updateAvailable ? "Settings · Update available" : "Settings")
        }
        .padding(.horizontal, KRNLTokens.Spacing.accessoryText).frame(height: PanelMetrics.search)
        .onChange(of: model.shown) { searchFocused = true }
        .onChange(of: model.searchTicks) { searchFocused = true }
    }
}

/// Short labels keep all seven filters visible without horizontal scrolling.
private struct PanelFilters: View {
    let model: Model
    let look: ClipAppearance

    var body: some View {
        HStack(spacing: 1) {
            ForEach(Model.filters, id: \.tag) { f in
                let on = model.filter == f.tag
                Button { model.filter = f.tag } label: {
                    Text(f.tag == "shots" ? "Shots" : f.title)
                        .font(.read(12)).lineLimit(1).fixedSize()
                        .padding(.horizontal, 5).frame(maxWidth: .infinity, minHeight: PanelMetrics.utility)
                        .foregroundStyle(on ? look.text : look.quiet)
                        .background { if on { JoinedTab(join: KRNLTokens.Radius.accessoryJoin).fill(look.page) } }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(f.title)
                .accessibilityAddTraits(on ? .isSelected : [])
                .help(f.title + " · Tab and ⇧Tab switch filters")
            }
        }
        .frame(maxWidth: .infinity)
        .clipped()
    }
}

private struct PanelPage: View {
    let model: Model
    let look: ClipAppearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            PanelList(model: model, look: look).padding(PanelMetrics.listInset)
                .accessibilityHidden(model.previewing || model.showingShortcuts)
            if model.showingShortcuts {
                ShortcutGuide(look: look) { model.showingShortcuts = false }
            } else if model.previewing, let c = model.selected {
                PreviewPane(clip: c)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(Motion.snappy, value: model.previewing)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) { DeletedToast(model: model, look: look) { model.undoDelete() } }
        .foregroundStyle(look.text)
        .tint(look.tint)
        .background(look.page)
        .clipShape(UnevenRoundedRectangle(
            topLeadingRadius: model.filter == Model.filters.first?.tag ? 0 : PanelMetrics.inner,
            bottomLeadingRadius: PanelMetrics.inner, bottomTrailingRadius: PanelMetrics.inner,
            topTrailingRadius: model.filter == Model.filters.last?.tag ? 0 : PanelMetrics.inner))
        .environment(\.colorScheme, look.scheme)
    }
}

private struct PanelList: View {
    let model: Model
    let look: ClipAppearance

    var body: some View {
        let results = model.results
        if results.clips.isEmpty { empty } else {
            // Opening the panel again brings the ages up to date.
            let _ = model.shown
            let numbers = Dictionary(uniqueKeysWithValues: results.clips.prefix(PanelMetrics.quickCount).enumerated().map { ($1.id, $0 + 1) })
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(results.clips) { c in
                            PanelRow(model: model, clip: c, number: numbers[c.id], age: ago(c.created), match: results.matches[c.hash], look: look)
                                .transition(.opacity)
                        }
                        if results.locked > 0 { LockedHistoryRow(count: results.locked, compact: true).padding(.top, 4) }
                    }
                    .background(alignment: .top) { PanelSelection(model: model, look: look, proxy: proxy) }
                }
                .scrollIndicators(.automatic)
            }
        }
    }

    private var empty: some View {
        let empty = EmptyHistory(filter: model.filter, query: model.query)
        return VStack(spacing: 8) {
            Image(systemName: empty.symbol)
                .font(.system(size: 24, weight: .regular)).foregroundStyle(look.muted)
                .frame(height: 30)
            Text(empty.title)
                .font(.label(13)).foregroundStyle(look.text)
                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 24)
            if let hint = empty.hint {
                Text(hint).font(.read(12)).foregroundStyle(look.muted)
            }
            if model.results.locked > 0 { LockedHistoryRow(count: model.results.locked, compact: true).padding(.horizontal, 12).padding(.top, 6) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .transition(.opacity)
    }
}

/// Follows the selection, so that only the two rows it moves between redraw.
private struct PanelRow: View {
    let model: Model
    let clip: Clip
    let number: Int?
    let age: String
    let match: PictureMatch?
    let look: ClipAppearance

    var body: some View {
        Row(clip: clip, number: number, selected: clip.id == model.selection, age: age,
            transfer: model.transfers[clip.hash], polishStatus: model.polishStatus(for: clip), match: match, model: model, look: look)
            .equatable()
    }
}

/// The selection, one shape behind the rows that slides from one to the next. Rows are all the same height.
private struct PanelSelection: View {
    let model: Model
    let look: ClipAppearance
    let proxy: ScrollViewProxy

    var body: some View {
        RoundedRectangle(cornerRadius: PanelMetrics.inner, style: .continuous).fill(look.selection)
            .frame(height: PanelMetrics.row)
            .offset(y: CGFloat(model.clips.firstIndex { $0.id == model.selection } ?? 0) * PanelMetrics.row)
            .onChange(of: model.selection) { _, id in if let id { proxy.scrollTo(id) } }
            .onChange(of: model.shown) { if let id = model.selected?.id { proxy.scrollTo(id, anchor: .top) } }
    }
}

/// Under the list: a link that needs you, and what polishing a picture came to.
private struct PanelNotices: View {
    let model: Model
    let look: ClipAppearance
    @ObservedObject private var health = LinkHealth.shared

    var body: some View {
        VStack(spacing: 0) {
            if let issue = health.issues.first {
                linkBanner(issue, more: health.issues.count - 1)
                    .padding(.top, PanelMetrics.inset)
                    .transition(.opacity)
            }
            if let toast = model.polishToast {
                polishToast(source: toast.source, thumbnail: toast.thumbnail)
                    .padding(.top, PanelMetrics.inset)
                    .transition(.opacity)
            }
        }
        .animation(Motion.snappy, value: model.polishToast?.source)
        .animation(Motion.snappy, value: health.issues)
    }

    /// A link only you can fix. The Devices page has the whole story.
    private func linkBanner(_ issue: LinkIssue, more: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(issue.title + (more > 0 ? " (and \(more) more)" : ""))
                .font(.label(12.5)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Button("Details") { model.openApp(.devices) }.controlSize(.small)
        }
        .help(issue.detail)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: PanelMetrics.inner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: PanelMetrics.inner, style: .continuous).strokeBorder(Color.orange.opacity(0.35)))
    }

    private func polishToast(source: URL, thumbnail: NSImage?) -> some View {
        HStack(spacing: 8) {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable().scaledToFit()
                    .frame(width: 32, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            Text(thumbnail == nil ? "Couldn’t polish image" : "Polished and copied")
                .font(.label(12.5))
            Spacer(minLength: 0)
            if thumbnail != nil {
                Button("Edit") { model.openPolishEditor(source) }
                    .controlSize(.small)
                    .help("Edit in Polish")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(look.hover, in: RoundedRectangle(cornerRadius: PanelMetrics.inner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: PanelMetrics.inner, style: .continuous).strokeBorder(.primary.opacity(0.12)))
    }
}

private struct ShortcutGuide: View {
    let look: ClipAppearance
    let close: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Keyboard shortcuts").font(.label(15))
                    Spacer()
                    Button(action: close) { ShortcutKey(text: "esc") }
                        .buttonStyle(.plain).accessibilityLabel("Close keyboard shortcuts")
                }.frame(height: 34)
                shortcut("Select a clip", "↑ ↓")
                shortcut("Switch filter", "⇧ ⇥", "⇥")
                shortcut("Preview", "⌘Y")
                shortcut("Paste", "↩")
                shortcut("Copy", "⌥↩")
                shortcut("Paste by number", "⌘1–9")
                shortcut("Redact", "⇧⌘X")
                shortcut("Polish and copy", "⌘E")
                shortcut("Edit in Polish", "⇧⌘E")
                shortcut("Delete", "⌘⌫")
                shortcut("Undo delete", "⌘Z")
            }
            .padding(.horizontal, 15).padding(.vertical, 7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(look.page)
    }

    private func shortcut(_ label: String, _ keys: String...) -> some View {
        HStack(spacing: 5) {
            Text(label).font(.read(13))
            Spacer()
            ForEach(keys, id: \.self) { key in ShortcutKey(text: key) }
        }
        .frame(height: 24)
        .accessibilityElement(children: .combine)
    }
}

/// A borderless button with a stationary hit target.
struct HoverButtonStyle<S: Shape>: ButtonStyle {
    var shape: S
    var rest = 0.0

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, shape: shape, rest: rest) }

    private struct Face: View {
        let configuration: Configuration
        let shape: S
        let rest: Double
        @State private var hover = false

        var body: some View {
            configuration.label
                .background(shape.fill(Color.primary.opacity(configuration.isPressed ? 0.16 : hover ? 0.1 : rest)))
                .contentShape(shape)
                .animation(Motion.touch, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: hover)
                .onHover { hover = $0 }
        }
    }
}

struct ShortcutBox: View {
    let model: Model

    var body: some View {
        Button(model.recordingShortcut ? "Press keys…" : model.bubbleShortcut.label) {
            model.shortcutNote = nil
            model.recordingShortcut.toggle()
        }
        .controlSize(.small)
        .onDisappear {
            model.shortcutNote = nil
            if model.recordingShortcut { model.recordingShortcut = false }
        }
    }
}

/// ⌘Y: the selected item at full size.
struct PreviewPane: View {
    let clip: Clip
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        Group {
            if let p = clip.imagePath {
                Thumb(path: p, px: 1400, fit: true, corner: 8).id(p).padding(14)
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
            } else if !clip.paths.isEmpty {
                VStack(spacing: 10) {
                    Image(nsImage: FileIcons.icon(clip.paths[0])).resizable().frame(width: 64, height: 64)
                    Text(clip.paths.joined(separator: "\n")).font(.read(12)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).textSelection(.enabled)
                }
                .padding(20)
            } else {
                ScrollView {
                    // Laying out megabytes of text would freeze the panel; the full text still pastes.
                    let shown = clip.text.prefix(100_000)
                    Text(shown.count < clip.text.count ? shown + "\n\n… the rest is too long to preview, but it pastes in full" : shown)
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(look.page)
    }
}

/// Hovering the bubble: the last three items, one click to paste.
struct PeekView: View {
    let model: Model

    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                HStack(spacing: 2) {
                    ForEach(0..<3) { i in
                        Capsule().fill(K.attention.opacity(1 - Double(i) * 0.23))
                            .frame(width: 2.5, height: 10).rotationEffect(.degrees(23))
                    }
                }
                .accessibilityHidden(true)
                Text(model.leaving.isEmpty ? "RECENT" : "DELETED").font(.fact(11)).tracking(0.7)
                if !model.leaving.isEmpty {
                    Button { model.undoDelete() } label: {
                        Text("Undo").font(.label(12)).padding(.horizontal, 7).frame(height: 22)
                    }
                    .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 6), rest: 0.1))
                    .accessibilityLabel("Undo delete")
                }
                Spacer()
                Button { model.openApp(.history) } label: {
                    HStack(spacing: 5) {
                        Text("History").font(.read(12))
                        Image(systemName: "arrow.up.right").font(.system(size: 10))
                    }
                    .padding(.horizontal, 6).frame(height: PanelMetrics.hit).contentShape(Rectangle())
                }
                .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 6)))
                .foregroundStyle(look.quiet).help("Open history")
            }
            .foregroundStyle(look.frameText)
            .padding(.leading, 11).padding(.trailing, 5).frame(height: PanelMetrics.utility)
            VStack(spacing: 0) {
                if model.recent.isEmpty {
                    Text("Copy something to see it here.").font(.read(13)).foregroundStyle(look.muted)
                        .frame(height: PanelMetrics.row)
                }
                ForEach(model.recent) { c in
                    Row(clip: c, selected: false, age: ago(c.created), transfer: model.transfers[c.hash],
                        polishStatus: model.polishStatus(for: c), model: model, look: look, peek: true)
                        .equatable()
                }
            }
            .frame(maxWidth: .infinity)
            .padding(PanelMetrics.listInset)
            .background(look.page, in: RoundedRectangle(cornerRadius: PanelMetrics.inner, style: .continuous))
            .environment(\.colorScheme, look.scheme)
        }
        .padding([.horizontal, .bottom], PanelMetrics.inset)
        .frame(width: PanelMetrics.peekWidth)
        .background(look.frame)
        .environment(\.colorScheme, look.frameScheme)
        .overlay(RoundedRectangle(cornerRadius: PanelMetrics.radius, style: .continuous).strokeBorder(look.divider))
        .clipShape(RoundedRectangle(cornerRadius: PanelMetrics.radius, style: .continuous))
        .onHover(perform: model.hoverRecent)
    }
}

// MARK: - App

struct PolishedFile: Hashable {
    let path: String
    private let device: dev_t
    private let inode: ino_t
    private let birthSeconds: Int
    private let birthNanoseconds: Int

    static func read(_ url: URL) -> PolishedFile? {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return PolishedFile(path: path, device: info.st_dev, inode: info.st_ino,
                            birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let restingAlpha: CGFloat = 0.88
    /// See-through at rest, unless Reduce Transparency asks for things to stay solid.
    static var idleAlpha: CGFloat { Motion.reducedTransparency ? 1 : restingAlpha }
    private static let margin: CGFloat = 10
    /// Seconds the bubble stays after the last thing that needed it, in Hide bubble until needed.
    static var hideAfter: TimeInterval = 3
    let model = Model()
    private var bubble: FloatingPanel!
    private var glide: WindowGlide!
    private let toast = BubbleToast()
    private var panel: FloatingPanel!
    private var peek: FloatingPanel!
    private(set) var appWindow: AppWindow!
    private(set) var shotCard = ShotCard()
    private let oneShot = OneShot()
    private var polishRowReset: DispatchWorkItem?
    private var polishToastReset: DispatchWorkItem?
    var putPolishedOnClipboard: (Data) -> Bool = { Board.writePNG($0, polished: true) }
    private var polishedPaths: [String: PolishedFile] = [:]
    private var announcedScreenshots: Set<PolishedFile> = []
    var fileIdentity: (URL) -> PolishedFile? = PolishedFile.read
    var clipboardCount: () -> Int = { NSPasteboard.general.changeCount }
    private var shotWrite: (count: Int, baseline: Int)?
    // Keep screenshot notifications in arrival order.
    private static let shotQueue = DispatchQueue(label: "clipbubble.screenshotIdentity", qos: .userInitiated)
    private var localClickMonitor: Any?
    private var capture: Capture?
    private var screenshots: FolderWatcher?
    private var screencapture: Screencapture?
    private var downloads: FolderWatcher?
    private var clickMonitor: Any?
    private var keyMonitor: Any?
    private var hotKey: EventHotKeyRef?
    private var bubbleHotKey: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var pulseWork: DispatchWorkItem?
    private var peekWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?
    private var hiding = false
    private var peekHiding = false
    private var panelHiding = false
    private var panelGeneration = 0
    private var panelAnchor = CGPoint(x: 1, y: 0)
    private var dragging = false
    private var draggingClip = false
    private var resumePanel = false
    private var refreshWork: DispatchWorkItem?
    private var refreshAgain = false
    private var askedForAccessibility = false
    var putOnClipboard: Board.Writer = Board.delivery.submit
    private var pickSerial = 0
    private static let pickQueue = DispatchQueue(label: "clipbubble.history-picks", qos: .userInitiated)
    private static let pickDB = DB() // initialized and used on pickQueue only
    /// Expiring old items and looking through folders: a lot of reading that nobody is waiting for.
    private static let upkeep = DispatchQueue(label: "clipbubble.upkeep", qos: .utility)
    var displays: () -> [Display] = { Display.real }
    var pointer: () -> NSPoint = { NSEvent.mouseLocation }

    static let reopenNotification = Notification.Name("studio.krnl.clipbubble.reopen")

    /// Decide whether startup should pop open a window and take focus.
    /// ClipBubble is a floating-bubble accessory app: returning users (`!needsSetup`) stay quietly in the
    /// background as the bubble only (even on `open -g` or login launch), and open the window on demand via
    /// the bubble menu or reopening the app. First-run onboarding opens only on a normal interactive launch.
    static func shouldOpenWindowOnLaunch(needsSetup: Bool, isOpenApplicationEvent: Bool,
                                         isLoginItem: Bool, isHidden: Bool,
                                         arguments: [String]) -> Bool {
        guard needsSetup, isOpenApplicationEvent, !isLoginItem, !isHidden,
              !arguments.contains(Updater.relaunchArgument),
              !arguments.contains("--background") else { return false }
        return true
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let launch = NSAppleEventManager.shared().currentAppleEvent
        setUpWindows()
        startServices()
        DistributedNotificationCenter.default().addObserver(forName: Self.reopenNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.openAppWindow() }
        }
        let isOpenEvent = launch?.eventClass == AEEventClass(kCoreEventClass)
            && launch?.eventID == AEEventID(kAEOpenApplication)
        let isLoginItem = launch?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
            || launch?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
        let args = CommandLine.arguments
        DispatchQueue.main.async { [weak self] in
            // Launch Services can hide the app just after it finishes launching.
            guard let self, self.appWindow.window == nil else { return }
            let hidden = NSApp.isHidden || NSRunningApplication.current.isHidden
            guard Self.shouldOpenWindowOnLaunch(needsSetup: self.appWindow.onboarding.needsSetup,
                                                isOpenApplicationEvent: isOpenEvent,
                                                isLoginItem: isLoginItem,
                                                isHidden: hidden,
                                                arguments: args) else { return }
            self.appWindow.showSetup()
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        model.finishDeleting(wait: true)
        capture?.finish()
        DB.scrubNow()
        screencapture?.restore()
        PolishModel.finishSaving()
        PolishHandoffs.clear()
    }

    func applicationDidBecomeActive(_ n: Notification) {
        syncScreenshotThumbnail()
        if let window = appWindow?.window, window.isVisible, !window.isMiniaturized {
            screenshots?.retryIfPaused()
            downloads?.retryIfPaused()
            backfillWatchedFolders()
            return
        }
        // An accessory app with no visible window or modal must never stay frontmost eating keystrokes with beeps.
        guard !Presence.showing, appWindow?.isConfirmingDirectPair != true,
              NSApp.modalWindow == nil, panel?.isKeyWindow != true else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, NSApp.isActive, !Presence.showing, self.appWindow?.isConfirmingDirectPair != true,
                  NSApp.modalWindow == nil, self.panel?.isKeyWindow != true else { return }
            NSApp.deactivate()
        }
    }

    /// The bubble, panel and peek. Tests stop here, so they start no capture, sync or global shortcuts, and pass
    /// `keyable: false` so a run can't take the keyboard, or lose its panel to a click you make somewhere else.
    func setUpWindows(keyable: Bool = true) {
        UserDefaults.standard.register(defaults: ["copyScreenshots": true, "corner": "br", "polishCard": true,
                                                   Screencapture.replacementKey: true])
        // The lists leave out what's expired by themselves, so opening doesn't wait for this.
        Self.upkeep.async { DB().prune() }
        model.reload()
        model.reloadRecent()
        MainMenu.install(full: false)
        appWindow = AppWindow(model: model)
        appWindow.onboarding.setFolderPreference = { [weak model] folder, enabled in model?.setPref(folder.rawValue, enabled) }
        appWindow.onboarding.didCompleteFirstRun = { [weak self] in self?.refreshFolderServices() }
        MainMenu.openPage = { [weak self] in self?.openAppWindow($0) }
        MainMenu.runSetup = { [weak self] in self?.openSetupWindow() }

        bubble = FloatingPanel(size: NSSize(width: PanelMetrics.target, height: PanelMetrics.target), keyable: false)
        glide = WindowGlide(bubble)
        let view = BubbleView(frame: NSRect(origin: .zero, size: bubble.frame.size))
        let tile = NSHostingView(rootView: FloatingTile(model: model))
        tile.sizingOptions = []
        tile.frame = view.bounds
        tile.autoresizingMask = [.width, .height]
        view.addSubview(tile)
        view.status = { [weak model] in
            guard let model else { return "" }
            var parts: [String] = []
            if model.showCount && model.unseen > 0 { parts.append("\(model.unseen) new") }
            if model.syncPaused { parts.append("Sync paused") }
            else if let issue = LinkHealth.shared.issues.first { parts.append(issue.title) }
            return parts.joined(separator: ", ")
        }
        view.onClick = { [weak self] in self?.toggle() }
        view.onPress = { [weak self] in self?.model.pressed = $0 }
        view.onDragStart = { [weak self] in
            guard let self else { return }
            self.dragging = true
            self.glide.stop()
            self.toast.hide(animated: false)
            self.hidePanel()
            self.hidePeek()
            self.shotCard.hide(animated: false)
            self.highlightTile(instant: true)
        }
        view.onDragEnd = { [weak self] in self?.dragging = false; self?.snap(animated: true) }
        view.onHover = { [weak self] in self?.model.bubbleHover = $0 }
        bubble.contentView = view
        snap(animated: false, on: savedDisplay)
        bubble.alphaValue = Self.idleAlpha
        if !model.hideBubble { bubble.orderFrontRegardless() }

        panel = FloatingPanel(size: PanelMetrics.panel, keyable: keyable)
        panel.appearance = nil
        panel.contentView = hosted(PanelView(model: model), size: PanelMetrics.panel, radius: PanelMetrics.radius)

        let initialPeekSize = PanelMetrics.peekSize(rows: model.recent.count)
        peek = FloatingPanel(size: initialPeekSize, keyable: false)
        peek.appearance = nil
        peek.contentView = hosted(PeekView(model: model), size: initialPeekSize, radius: PanelMetrics.radius)
        // Realize the offscreen hosting tree before the first pointer entry.
        peek.contentView?.layoutSubtreeIfNeeded()

        model.pickClip = { [weak self] c, paste, asFile, done in
            self?.pick(c, paste: paste, asFile: asFile, done: done)
        }
        model.hoverChanged = { [weak self] in self?.updatePeek() }
        model.clipDragChanged = { [weak self] active in
            guard let self else { return }
            self.draggingClip = active
            self.updatePeek()
        }
        model.bubbleModeChanged = { [weak self] in self?.bubbleModeChanged() }
        model.openApp = { [weak self] page in self?.openAppWindow(page) }
        model.historyChanged = { [weak self] in
            guard let self else { return }
            self.appWindow.historyChanged()
            if self.peek.isVisible { self.resizePeek() }
        }
        view.onMenu = { [weak self] in
            self?.hidePeek()
            return self?.bubbleMenu() ?? NSMenu()
        }
        model.polish = { [weak self] in self?.polish($0) }
        model.openPolishEditor = { [weak self] in self?.editInPolish($0) }
        PolishWindow.onSaved = { [weak self] in self?.polishedSaved($0) }
        shotCard.onPolish = { [weak self] url, done in
            guard let self else { return false }
            return self.oneShot.start(url, putOnClipboard: self.putPolishedOnClipboard, done: done)
        }
        model.openRedactionEditor = { [weak self] in self?.editInPolish($0, redact: true) }
        shotCard.onRedact = model.openRedactionEditor
        shotCard.onEdit = { [weak self] in self?.editInPolish($0) }
        shotCard.onCopy = { [weak self] url, done in
            guard let self, let c = self.model.db.clip(hash: "f:" + sha(url.path)) else { done(false); return }
            self.model.pick(c, false, done: done)
        }
        shotCard.onHidden = { [weak self] in self?.restBubble() }
    }

    // MARK: Polish

    func polish(_ c: Clip) {
        guard let path = c.polishPath else { return }
        let source = URL(fileURLWithPath: path)
        guard oneShot.start(source, putOnClipboard: putPolishedOnClipboard, done: { [weak self] output in
            guard let self else { return }
            let thumbnail = output?.thumbnail
            self.model.polishActivity = (c.id, thumbnail == nil ? .failed : .copied)
            self.model.polishToast = (source, thumbnail)
            self.polishRowReset = .onMain(after: 1.5) { [weak self] in self?.model.polishActivity = nil }
            self.polishToastReset = .onMain(after: thumbnail == nil ? 1.5 : 4) { [weak self] in self?.model.polishToast = nil }
        }) else { return }
        polishRowReset?.cancel()
        polishToastReset?.cancel()
        model.polishToast = nil
        model.polishActivity = (c.id, .rendering)
    }

    private func editInPolish(_ url: URL, redact: Bool = false) {
        hidePanel()
        hidePeek()
        shotCard.hide()
        if !PolishWindow.open(url, redact: redact) { NSSound.beep() }
    }

    /// A saved copy joins history as Polished, not as a new screenshot.
    func polishedSaved(_ url: URL) {
        if let file = fileIdentity(url) { polishedPaths[file.path] = file }
        model.db.insertIfMissing(kind: "file", text: url.path, source: "Polished", hash: "f:" + sha(url.path), created: Date())
        refreshLists()
    }

    /// The card by the bubble, for a screenshot just taken. Not for backfills, and not over the open panel.
    private func offerPolish(_ url: URL) {
        guard UserDefaults.standard.bool(forKey: "polishCard"), isImagePath(url.path), !panelOpen else { return }
        // A hidden bubble will reappear on the pointer's display if capture reveals it.
        if bubble.isVisible { highlightTile() }
        else { snap(animated: false, on: pointerDisplay) }
        hidePeek()
        shotCard.show(url, beside: bubble.frame, in: bubbleDisplay?.visible ?? NSScreen.main?.visibleFrame ?? .zero)
    }

    @MainActor private func startServices() {
        capture = Capture { [weak self] copied in DispatchQueue.main.async { self?.clipboardChanged(copied: copied) } }
        // Before the folder watchers: a pending privacy prompt for a folder mustn't keep linked devices waiting.
        connectSync()
        SyncEngine.shared.start()
        Updater.shared.start()
        screencapture = .system()
        model.screenshotThumbnailChanged = { [weak self] in self?.syncScreenshotThumbnail(applyRequested: $0) }
        model.prefsChanged = { [weak self] key in
            self?.refreshFolderServices(retrying: OnboardingFolder(rawValue: key))
        }
        refreshFolderServices()
        // Notice thumbnail and location changes in ⌘⇧5 → Options.
        let refreshScreenshots: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.syncScreenshotThumbnail()
            guard self.screenshots?.folder != FolderWatcher.screenshotFolder,
                  self.screenshots != nil || (Prefs.on("screenshots") && self.appWindow.onboarding.canWatch(.screenshots))
            else { return }
            self.refreshFolderServices()
        }
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            MainActor.assumeIsolated(refreshScreenshots)
        }.tolerance = 5
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.backfillWatchedFolders() }
        let maintainHistory: @MainActor @Sendable () -> Void = { [weak self] in
            Self.upkeep.async { DB().prune() }
            self?.backfillWatchedFolders()
            PictureText.check()
        }
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            MainActor.assumeIsolated(maintainHistory)
        }.tolerance = 300
        let snapToDisplay: @MainActor @Sendable () -> Void = { [weak self] in self?.snap(animated: false) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated(snapToDisplay)
        }
        // Mascot changes from the MCP server (another process) land here.
        let reloadMascots: @MainActor @Sendable () -> Void = { [weak self] in
            self?.model.loadMascots()

        }
        DistributedNotificationCenter.default().addObserver(forName: Mascots.changed, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated(reloadMascots)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            return self.handleKey(e)
        }
        registerHotKey()
        // Not while everything else is starting.
        PictureText.finished = { [weak self] in
            guard let self else { return }
            if self.panel.isVisible, !self.model.query.isEmpty { self.model.reload() }
            self.appWindow.picturesRead()
        }
        PictureText.check(after: 15)
    }

    func connectSync() {
        let sync = SyncEngine.shared
        let direct = DirectRuntime.shared
        direct.onNearbyChange = { [weak model] in model?.discoveredPeers = $0 }
        direct.onPairRequest = { [weak self] request, decide in
            guard let self, let appWindow else { return decide(false) }
            appWindow.confirmDirectPairing(request) { [weak model = self.model] allowed in
                decide(allowed)
                guard allowed else { return }
                // The server handles the decision on the sync queue and saves the peer before replying.
                sync.queue.async { [weak model] in
                    DispatchQueue.main.async { [weak model] in model?.refreshDirectPeers() }
                }
            }
        }
        sync.apply = { [weak self] c in DispatchQueue.main.async { self?.applySynced(c) } }
        sync.onReceived = { [weak self] in self?.refreshLists() }
        sync.onNew = { [weak self] in self?.announce($0) }
        sync.onStatus = { [weak self] in
            self?.model.links = sync.statuses
            self?.model.linked = sync.linked
            self?.model.refreshDirectPeers()
            direct.updateDiscovery()
            if self?.model.refreshDeviceNames() == true { self?.model.historyChanged() }
            LinkHealth.shared.refresh()
            SyncStatus.write(sync.statuses, paused: self?.model.syncPaused ?? false, openAtLogin: LoginItem.describe())
        }
        sync.onTransfers = { [weak self] in self?.transfersChanged($0) }
        // Notifications belong to an app bundle; a bare binary (the tests) has none.
        if Bundle.main.bundleIdentifier != nil {
            let alerts = LinkAlerts { [weak self] in self?.openAppWindow(.devices) }
            LinkHealth.shared.notify = { alerts.post($0) }
        }
        LinkHealth.shared.start()
    }

    /// A copy from another device goes on this clipboard. The bubble shows only if it got there.
    private func applySynced(_ c: Clip) {
        putOnClipboard(c, false) { [weak self] receipt in
            guard case let .copied(change) = receipt else { return }
            Capture.ignoreChange(change, hash: c.hash)
            self?.reveal()
        }
    }

    private func refreshFolderServices(retrying folder: OnboardingFolder? = nil) {
        syncScreenshotThumbnail()
        if appWindow.onboarding.canWatch(.screenshots) {
            syncScreenshots()
        } else {
            screenshots?.stop()
            screenshots = nil
            model.folderAccess[.screenshots] = nil
        }
        syncDownloads()
        if folder == .screenshots { screenshots?.retryIfPaused() }
        if folder == .downloads { downloads?.retryIfPaused() }
        backfillWatchedFolders()
    }

    private func backfillWatchedFolders() {
        if !appWindow.onboarding.needsSetup || screenshots != nil || downloads != nil { importFolders() }
    }

    private func syncScreenshotThumbnail(applyRequested: Bool = false) {
        guard let screencapture else { return }
        let screenshotsActive = Prefs.on("screenshots") && appWindow.onboarding.canWatch(.screenshots)
        screencapture.sync(saveScreenshots: screenshotsActive, applyRequested: applyRequested)
        if model.showsScreenshotThumbnail != screencapture.showsThumbnail {
            model.showsScreenshotThumbnail = screencapture.showsThumbnail
        }
    }

    /// Every screenshot lands in history; copying it to the clipboard as well is optional.
    func syncScreenshots() {
        let folder = FolderWatcher.screenshotFolder
        let enabled = Prefs.on("screenshots")
        if enabled, screenshots?.folder == folder { return }
        screenshots?.stop()
        model.folderAccess[.screenshots] = nil
        guard enabled else { screenshots = nil; return }
        // A picture that lands on the Desktop isn't a screenshot. Only macOS marks its own, so a folder picked in Settings isn't held to that.
        let markedOnly = folder == FolderWatcher.macOSScreenshotFolder
        screenshots = FolderWatcher(folder: folder, maxAge: 30, include: {
            isImagePath($0.path) ? !markedOnly || FolderWatcher.isScreenCapture($0) : FolderWatcher.recordingExts.contains($0.pathExtension.lowercased())
        }, takesRenamed: true, onAccessChanged: { [weak model] allowed in
            model?.folderAccess[.screenshots] = allowed
        }) { [weak self] url, date in
            self?.screenshotAdded(url, at: date)
        }
    }

    func screenshotAdded(_ url: URL, at date: Date) {
        guard Prefs.on("screenshots") else { return }
        let watcher = screenshots
        let baseline = clipboardBaseline()
        let read = fileIdentity
        // Decode while the history is being written, so the card comes out with its picture.
        if UserDefaults.standard.bool(forKey: "polishCard"), isImagePath(url.path) { Thumbs.load(url.path, ShotCard.pixels) { _ in } }
        Self.shotQueue.async { [weak self] in
            let file = read(url)
            DispatchQueue.main.async {
                guard let self, self.screenshots === watcher, Prefs.on("screenshots") else { return }
                self.announceScreenshot(url, at: date, file: file, baseline: baseline)
            }
        }
    }

    private func clipboardBaseline() -> Int {
        let count = clipboardCount()
        // A run of our own screenshot writes shares the clipboard count it started from.
        if let write = shotWrite, write.count == count { return write.baseline }
        return count
    }

    private func announceScreenshot(_ url: URL, at date: Date, file: PolishedFile?, baseline: Int) {
        if let file, announcedScreenshots.contains(file) { return }
        guard let hash = recordScreenshot(url, at: date, file: file) else { return }
        if let file { announcedScreenshots.insert(file) }
        // The history row is the source file. Do not recapture its pixel copy as another row.
        if UserDefaults.standard.bool(forKey: "copyScreenshots"), let c = model.db.clip(hash: hash),
           clipboardBaseline() == baseline {
            putOnClipboard(c, false) { [weak self] receipt in
                guard case let .copied(count) = receipt else { return }
                Capture.ignoreChange(count, hash: hash)
                self?.shotWrite = (count, baseline)
            }
        }
        captured()
        offerPolish(url)
    }

    /// A path can be reused by a new screenshot after an editor save.
    private func recordScreenshot(_ url: URL, at date: Date, file: PolishedFile?) -> String? {
        let saved = file.flatMap { polishedPaths[$0.path] }
        if let saved, saved == file { return nil }
        let hash = "f:" + sha(url.path)
        if saved != nil, model.db.clip(hash: hash)?.source == "Polished" {
            model.db.upsert(kind: "file", text: url.path, file: nil, source: "Screenshot", hash: hash)
        } else {
            model.db.insertIfMissing(kind: "file", text: url.path, source: "Screenshot", hash: hash, created: date)
        }
        return hash
    }

    /// Watches ~/Downloads only while that's switched on (so the privacy prompt only shows up if you want it).
    private func syncDownloads() {
        if Prefs.on("downloads"), appWindow.onboarding.canWatch(.downloads) {
            guard downloads == nil, let dir = FolderWatcher.downloadsFolder else { return }
            downloads = FolderWatcher(folder: dir, maxAge: nil,
                                      include: { !FolderWatcher.tempExts.contains($0.pathExtension.lowercased()) && $0.lastPathComponent != "ClipBubble" },
                                      onAccessChanged: { [weak model] allowed in model?.folderAccess[.downloads] = allowed }) { [weak self] url, date in
                self?.model.db.insertIfMissing(kind: "file", text: url.path, source: "Downloads", hash: "f:" + sha(url.path), created: date)
                self?.captured()
            }
        } else {
            downloads?.stop()
            downloads = nil
            model.folderAccess[.downloads] = nil
        }
    }

    /// Backfills the last 7 days of screenshots and downloads. Cheap and idempotent, so it also reruns after access is granted.
    private func importFolders() {
        screenshots?.existing(days: 7) { [weak self] in self?.importFiles($0, source: "Screenshot") }
        downloads?.existing(days: 7) { [weak self] in self?.importFiles($0, source: "Downloads") }
        if screenshots == nil, downloads == nil { refreshLists() }
    }

    func importFiles(_ found: [(URL, Date)], source: String) {
        let watcher = source == "Screenshot" ? screenshots : nil
        // Resolving aliases and reading file metadata can block on a mounted volume, so that stays off the main thread
        // too, and only happens when there's an editor save to tell apart.
        let saves = source == "Screenshot" ? polishedPaths : [:], read = fileIdentity
        Self.upkeep.async { [weak self] in
            var new: [DB.Found] = [], replaced: [(URL, Date, PolishedFile)] = []
            for (url, date) in found {
                if !saves.isEmpty, let file = read(url), let save = saves[file.path] {
                    // The editor's own save, unless a newer screenshot has taken its place.
                    if save != file { replaced.append((url, date, file)) }
                } else {
                    new.append(.init(kind: "file", text: url.path, source: source, hash: "f:" + sha(url.path), created: date))
                }
            }
            DispatchQueue.main.async {
                guard let self, source != "Screenshot" || (self.screenshots === watcher && Prefs.on("screenshots")) else { return }
                for (url, date, file) in replaced { _ = self.recordScreenshot(url, at: date, file: file) }
                Self.upkeep.async { [weak self] in
                    // Nothing new is the usual answer, and then nothing needs to be drawn again.
                    guard DB().addMissing(new) != 0 || !replaced.isEmpty else { return }
                    DispatchQueue.main.async { self?.refreshLists(); PictureText.check() }
                }
            }
        }
    }

    // MARK: Picking

    /// Puts the clip on the clipboard and, unless copying only, pastes it into the app underneath.
    private func pick(_ c: Clip, paste: Bool, asFile: Bool = false, done: @escaping (Bool) -> Void = { _ in }) {
        if c.remote { SyncEngine.shared.get(c.hash); done(false); return }
        let fromBubble = (panel.isVisible || peek.isVisible) && bubble.isVisible
        let pastes = paste && (UserDefaults.standard.object(forKey: "autoPaste") as? Bool ?? true)
        let target = pastes ? NSWorkspace.shared.frontmostApplication : nil
        let deadline = DispatchTime.now() + 1.5
        pickSerial &+= 1
        let serial = pickSerial
        hidePanel()
        hidePeek()
        putOnClipboard(c, asFile || target?.bundleIdentifier == "com.apple.finder") { [weak self] receipt in
            guard let self, case let .copied(change) = receipt else {
                if receipt == .failed { NSSound.beep() }
                done(false)
                return
            }
            Capture.ignoreChange(change, hash: c.hash)
            // SQLite can wait seconds for a competing writer. Moving a history
            // row up must never delay the paste or block the next drag.
            let time = Date().timeIntervalSince1970
            Self.pickQueue.async { [weak self, hash = c.hash] in
                Self.pickDB.bump(hash: hash, to: time)
                DispatchQueue.main.async { self?.refreshLists() }
            }
            done(true)
            guard let target, AXIsProcessTrusted() else {
                if fromBubble { self.confirmPick(pasted: false) }
                if pastes && !self.askedForAccessibility && !AXIsProcessTrusted() {
                    self.askedForAccessibility = true
                    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                }
                return
            }
            // Leave time for the non-activating panel to return focus. A later copy,
            // another pick or a switch of apps must never paste into the new target.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.pickSerial == serial, self.clipboardCount() == change else { return }
                guard .now() < deadline, !target.isTerminated,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier,
                      !self.panel.isVisible else {
                    if fromBubble { self.confirmPick(pasted: false) }
                    return
                }
                let src = CGEventSource(stateID: .combinedSessionState)
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down)
                    e?.flags = .maskCommand
                    e?.postToPid(target.processIdentifier)
                }
                if fromBubble { self.confirmPick(pasted: true) }
            }
        }
    }

    /// A short confirmation beside the tile, without moving the target.
    private func confirmPick(pasted: Bool) {
        highlightTile()
        toast.show(pasted ? "Pasted" : "Copied", symbol: "checkmark", beside: bubble.frame,
                   in: bubbleDisplay?.visible ?? NSScreen.main?.visibleFrame ?? .zero)
        // Stay solid while it shows, then rest as usual.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.restBubble() }
    }

    private func recordShortcut(_ e: NSEvent) {
        if Int(e.keyCode) == kVK_Escape { model.recordingShortcut = false; return }
        guard let s = Shortcut(e) else { model.shortcutNote = "Hold ⌃ or ⌘ with another modifier"; return }
        model.shortcutNote = s == .panel ? "Taken, try another" : nil
        if s != .panel { model.bubbleShortcut = s }
        model.recordingShortcut = false
    }

    private func handleKey(_ e: NSEvent) -> NSEvent? {
        // Settings records a new shortcut in the ClipBubble window.
        if model.recordingShortcut, e.window != nil, e.window === appWindow.window { recordShortcut(e); return nil }
        guard panel.isKeyWindow else { return appWindow.handleKey(e) }
        // On its way out: keys neither edit the search nor act on a row the user has already dismissed.
        if panelHiding { return nil }
        if model.recordingShortcut { recordShortcut(e); return nil }
        let cmd = e.modifierFlags.contains(.command), opt = e.modifierFlags.contains(.option)
        if isUndo(e), model.undoDelete() != nil { return nil }
        if cmd && Int(e.keyCode) == kVK_ANSI_Slash {
            model.showingShortcuts.toggle()
            return nil
        }
        if model.showingShortcuts {
            model.showingShortcuts = false
            // Never act on a hidden selection.
            if Int(e.keyCode) != kVK_Tab && (cmd || [kVK_Escape, kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(e.keyCode))) { return nil }
        }
        switch Int(e.keyCode) {
        case kVK_DownArrow: model.move(cmd ? model.clips.count : 1)
        case kVK_UpArrow: model.move(cmd ? -model.clips.count : -1)
        case kVK_PageDown: model.move(8)
        case kVK_PageUp: model.move(-8)
        case kVK_Home where !(panel.firstResponder is NSText): model.move(-model.clips.count)
        case kVK_End where !(panel.firstResponder is NSText): model.move(model.clips.count)
        case kVK_Return, kVK_ANSI_KeypadEnter: if let c = model.selected { pick(c, paste: !opt) }
        case kVK_Tab: model.cycleFilter(e.modifierFlags.contains(.shift) ? -1 : 1)
        case kVK_Escape:
            if model.previewing { model.previewing = false }
            else if !model.query.isEmpty { model.query = "" }
            else { hidePanel(animated: true) }
        case kVK_Delete where cmd: if let c = model.selected { model.delete(c) }
        case kVK_ANSI_Y where cmd: if model.selected != nil { model.previewing.toggle() }
        case kVK_ANSI_X where cmd && e.modifierFlags.contains(.shift) && !opt:
            if let clip = model.selected, clip.polishPath != nil { model.redact(clip) } else { return e }
        case kVK_ANSI_E where cmd && !opt && !e.modifierFlags.contains(.control):
            if let c = model.selected {
                if e.modifierFlags.contains(.shift) { model.editInPolish(c) }
                else { model.polish(c) }
            }
        default:
            if cmd, let d = Int(e.charactersIgnoringModifiers ?? ""), (1...9).contains(d), d <= model.clips.count {
                pick(model.clips[d - 1], paste: !opt)
                return nil
            }
            // Typing always searches, even after a click moved focus off the field.
            let plain = e.modifierFlags.intersection([.command, .control]).isEmpty
            if plain, !(panel.firstResponder is NSText), let t = e.characters, !t.isEmpty,
               t.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }) {
                model.query += t
                model.searchTicks += 1
                return nil
            }
            return e
        }
        return nil
    }

    // MARK: Corner magnet

    private var savedDisplay: Display? {
        let id = UserDefaults.standard.object(forKey: "cornerDisplay") as? Int
        return displays().first { $0.id == id }
    }

    /// The one it's mostly on: a drop can leave its center past the edge of every display.
    private var bubbleDisplay: Display? {
        func overlap(_ d: Display) -> CGFloat { let r = d.frame.intersection(bubble.frame); return r.width * r.height }
        return displays().max { overlap($0) < overlap($1) }
    }

    private var pointerDisplay: Display? {
        let p = pointer()
        return displays().first { NSMouseInRect(p, $0.frame, false) }
    }

    /// Moves the bubble to the nearest screen corner (or the saved one when not dragging).
    private func snap(animated: Bool, on chosen: Display? = nil) {
        let center = NSPoint(x: bubble.frame.midX, y: bubble.frame.midY)
        guard let display = chosen ?? bubbleDisplay else { return }
        let area = display.visible
        if shotCard.isVisible && !display.frame.intersects(shotCard.frame) { shotCard.hide(animated: false) }
        var corner = UserDefaults.standard.string(forKey: "corner") ?? "br"
        if animated {
            corner = (center.y > area.midY ? "t" : "b") + (center.x > area.midX ? "r" : "l")
            UserDefaults.standard.set(corner, forKey: "corner")
            UserDefaults.standard.set(display.id, forKey: "cornerDisplay")
        }
        let size = bubble.frame.size
        let target = NSRect(
            x: corner.hasSuffix("l") ? area.minX + Self.margin : area.maxX - size.width - Self.margin,
            y: corner.hasPrefix("b") ? area.minY + Self.margin : area.maxY - size.height - Self.margin,
            width: size.width, height: size.height)
        guard animated else { glide.stop(); bubble.setFrame(target, display: true); return }
        // Land exactly at the corner. Another drag can interrupt the glide.
        glide.move(to: target.origin) { [weak self] in self?.restBubble() }
    }

    /// History changed, but there's nothing new to announce. The first of a run shows at once, the rest together: a
    /// hundred files landing in Downloads don't redraw the lists a hundred times.
    private func refreshLists() {
        guard refreshWork == nil else { refreshAgain = true; return }
        refreshAgain = false
        refreshWork = .onMain(after: 0.05) { [weak self] in
            self?.refreshWork = nil
            if self?.refreshAgain == true { self?.refreshLists() }
        }
        model.reloadRecent()
        appWindow.historyChanged()
        if panel.isVisible { withAnimation(Motion.reduced ? nil : Motion.snappy) { model.reload() } }
        if peek.isVisible { resizePeek() }
    }

    func clipboardChanged(copied: Bool) {
        guard copied else { return refreshLists() }
        // If ShotCard is already up for a just-taken screenshot, reveal the bubble beside it instead of jumping displays and hiding the card.
        showBubble(on: shotCard.isVisible ? bubbleDisplay : nil)
        captured()
    }

    func transfersChanged(_ t: [String: Transfer]) {
        let finished = model.transfers.keys.contains { t[$0] == nil }
        model.transfers = t
        if finished { refreshLists() }
    }

    private func captured() {
        refreshLists()
        announce(1)
    }

    /// Something new highlights the border once, without moving the control.
    private func announce(_ count: Int) {
        PictureText.check()
        if !panelOpen { model.unseen += count }
        pulse()
    }

    private func highlightTile(instant: Bool = false) {
        hiding = false
        bubble.fade.to(1, over: instant ? 0 : 0.16)
    }

    private func pulse() {
        model.pulse = true
        model.pulseTicks += 1
        highlightTile()
        pulseWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.model.pulse = false
            self.restBubble()
        }
        pulseWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: w)
    }

    /// Worked out when asked, never stored. A press counts because the rim of the bubble takes clicks but isn't hover.
    private var bubbleNeeded: Bool {
        panel.isVisible || peek.isVisible || shotCard.isVisible || model.bubbleHover || model.pulse || dragging || model.pressed
    }

    /// Nothing needs the bubble now: dim it and, in Hide bubble until needed, start the countdown.
    private func restBubble() {
        hideWork?.cancel()
        guard !bubbleNeeded, bubble.isVisible, !hiding else { return }
        bubble.fade.to(Self.idleAlpha)
        guard model.hideBubble else { return }
        let w = DispatchWorkItem { [weak self] in self?.fadeBubble() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideAfter, execute: w)
    }

    private func fadeBubble() {
        guard model.hideBubble, !bubbleNeeded, bubble.isVisible else { return }
        hiding = true
        bubble.fade.to(0, over: 0.25) { [weak self] in
            guard let self, self.hiding else { return }
            self.hiding = false
            if self.bubbleNeeded { self.highlightTile(instant: true) }
            else { self.bubble.orderOut(nil) }
        }
    }

    /// Back on screen but still see-through: whoever calls this sets how opaque. Hidden, it has no position to
    /// jump from, so it comes back on the screen with the pointer.
    private func showBubble(on display: Display? = nil) {
        hideWork?.cancel()
        hiding = false
        guard !bubble.isVisible else { return }
        snap(animated: false, on: display ?? pointerDisplay)
        bubble.fade.to(0, over: 0)
        bubble.orderFrontRegardless()
    }

    func reveal() {
        showBubble()
        pulse()
    }

    /// The bubble's own shortcut. While it's showing, everything goes at once.
    func toggleBubble() {
        guard !dragging, !model.pressed else { return }
        guard (bubble.isVisible && !hiding) || shotCard.isVisible else { return reveal() }
        shotCard.hide(animated: false)
        hidePanel()
        hidePeek()
        toast.hide(animated: false)
        model.bubbleHover = false

        pulseWork?.cancel()
        model.pulse = false
        hideWork?.cancel()
        fadeBubble()
    }

    private func bubbleModeChanged() {
        syncHotKeys()
        if !model.hideBubble { showBubble() }
        restBubble()
    }

    // MARK: Panel

    /// Closing from the shortcut eases back into the bubble; a panel already on its way out comes back instead.
    func toggle() { panelOpen ? hidePanel(animated: true) : showPanel() }

    /// On screen and not already on its way out.
    private var panelOpen: Bool { panel.isVisible && !panelHiding }

    /// Opening ClipBubble again, from Finder, Spotlight or the Dock, opens its window. The panel stays on its shortcut.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openAppWindow()
        return false
    }

    private func openAppWindow(_ page: AppPage? = nil) {
        // A click on the Dock or Finder may already have dismissed the panel.
        resumePanel = true
        hidePanel()
        appWindow.show(page)
    }

    private func openSetupWindow() {
        resumePanel = true
        hidePanel()
        appWindow.showSetup()
    }

    /// Right-clicking the bubble.
    private func bubbleMenu() -> NSMenu {
        let m = NSMenu()
        let items: [(String, AppPage?)] = [("Open ClipBubble", .history), ("Settings…", .general)]
        for (title, page) in items {
            let i = MenuAction.item(title) { [weak self] in self?.openAppWindow(page) }
            m.addItem(i)
        }
        m.addItem(MenuAction.item("Run Setup…") { [weak self] in self?.openSetupWindow() })
        m.addItem(.separator())
        m.addItem(MenuAction.item("Quit ClipBubble") { NSApp.terminate(nil) })
        return m
    }

    /// Opens the panel anchored to the bubble's corner, growing toward the screen center.
    private func showPanel() {
        capture?.flush()
        showBubble()
        hidePeek()
        shotCard.hide()
        // Caught on its way out: it turns around from wherever the fade got to, with its search and selection as they were.
        let resuming = panelHiding && panel.isVisible
        panelHiding = false
        panelGeneration += 1
        if !resuming { model.previewing = false; model.showingShortcuts = false }
        model.openSearch(reset: !resumePanel && !resuming)
        resumePanel = false
        model.unseen = 0
        let b = bubble.frame
        let area = bubbleDisplay?.visible ?? .zero
        let size = panel.frame.size
        var x = b.midX > area.midX ? b.maxX - size.width - PanelMetrics.tileInset : b.minX + PanelMetrics.tileInset
        var y = b.midY > area.midY ? b.minY + PanelMetrics.tileInset - size.height - PanelMetrics.gap : b.maxY - PanelMetrics.tileInset + PanelMetrics.gap
        x = min(max(x, area.minX + 8), area.maxX - size.width - 8)
        y = min(max(y, area.minY + 8), area.maxY - size.height - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        toast.hide(animated: false)
        panelAnchor = Motion.anchor(facing: b, from: panel.frame)
        Motion.presentMenu(panel, anchor: panelAnchor)
        panel.makeKeyAndOrderFront(nil)
        model.shown += 1
        highlightTile(instant: true)
        guard panel.canBecomeKey, clickMonitor == nil else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hidePanel(animated: true)
        }
        // A click in ClipBubble's own window doesn't reach the global monitor.
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            if let self, e.window != nil, e.window !== self.panel, e.window !== self.bubble { self.hidePanel(animated: true) }
            return e
        }
    }

    /// Instant by default, so a paste lands without waiting on an animation. Dismissing it (esc, a click elsewhere,
    /// the shortcut) eases it back into the bubble instead; it stops taking keys the moment it starts to go.
    private func hidePanel(animated: Bool = false) {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        if let m = localClickMonitor { NSEvent.removeMonitor(m); localClickMonitor = nil }
        // orderOut doesn't count as disappearing to SwiftUI, and recording keeps both shortcuts off.
        if model.recordingShortcut { model.recordingShortcut = false }
        guard panel.isVisible else { return }
        guard animated, !Motion.reduced else { return finishPanelHide() }
        guard !panelHiding else { return }
        panelHiding = true
        let generation = panelGeneration
        Motion.disappear(panel, anchor: panelAnchor, scale: 0.97, duration: 0.13) { [weak self] in
            guard let self, self.panelHiding, self.panelGeneration == generation else { return }
            self.finishPanelHide()
        }
    }

    private func finishPanelHide() {
        panelHiding = false
        panelGeneration += 1
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        Motion.settle(panel)
        restBubble()
    }

    // MARK: Peek

    private func updatePeek() {
        peekWork?.cancel()
        peekWork = nil
        guard !draggingClip else { return }
        guard model.previewOnHover, !panelOpen, !shotCard.isVisible, !dragging else {
            hidePeek()
            restBubble()
            return
        }
        if model.bubbleHover || model.peekHover {
            capture?.flush()
            highlightTile(instant: true)
            guard !peek.isVisible || peekHiding else { return }
            // Coalesce an enter followed by a click or exit in the same event turn.
            // No dwell timer on entry. Only leaving needs grace to cross the gap.
            let work = DispatchWorkItem { [weak self] in self?.showPeek() }
            peekWork = work
            DispatchQueue.main.async(execute: work)
        } else if peek.isVisible {
            let work = DispatchWorkItem { [weak self] in self?.hidePeek(animated: true) }
            peekWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
        } else {
            restBubble()
        }
    }

    private func resizePeek() {
        let size = PanelMetrics.peekSize(rows: model.recent.count)
        let b = bubble.frame
        let area = bubbleDisplay?.visible ?? .zero
        var x = b.midX > area.midX ? b.minX + PanelMetrics.tileInset - size.width - PanelMetrics.gap : b.maxX - PanelMetrics.tileInset + PanelMetrics.gap
        var y = b.midY > area.midY ? b.maxY - PanelMetrics.tileInset - size.height : b.minY + PanelMetrics.tileInset
        x = min(max(x, area.minX + 8), area.maxX - size.width - 8)
        y = min(max(y, area.minY + 8), area.maxY - size.height - 8)
        let frame = NSRect(x: x, y: y, width: size.width, height: size.height)
        if peek.frame != frame { peek.setFrame(frame, display: false) }
    }

    private func showPeek() {
        guard model.previewOnHover, !peek.isVisible || peekHiding, !panelOpen, !shotCard.isVisible,
              !dragging, !draggingClip, model.bubbleHover || model.peekHover else { return }
        peekHiding = false
        model.expireRecent()
        if model.unseen != 0 { model.unseen = 0 }
        resizePeek()
        toast.hide(animated: false)
        Motion.presentMenu(peek, anchor: Motion.anchor(facing: bubble.frame, from: peek.frame))
        peek.orderFrontRegardless()
    }

    /// At once when something else takes over; a short fade when the pointer just wanders off.
    private func hidePeek(animated: Bool = false) {
        model.peekHover = false
        peekWork?.cancel()
        peekWork = nil
        guard peek.isVisible else { return }
        guard animated else {
            peekHiding = false
            peek.orderOut(nil)
            Motion.settle(peek)
            restBubble()
            return
        }
        guard !peekHiding else { return }
        peekHiding = true
        Motion.disappear(peek, anchor: Motion.anchor(facing: bubble.frame, from: peek.frame), scale: 0.987, duration: 0.085) { [weak self] in
            guard let self, self.peekHiding else { return }
            self.peekHiding = false
            self.peek.orderOut(nil)
            Motion.settle(self.peek)
            self.restBubble()
        }
    }

    /// ⌃⌥V toggles the panel from anywhere, and id 2 toggles the bubble.
    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx!).takeUnretainedValue()
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let bubble = id.id == 2
            DispatchQueue.main.async { bubble ? me.toggleBubble() : me.toggle() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        syncHotKeys()
    }

    /// The panel's shortcut always, the bubble's only in Hide bubble until needed, and neither during recording,
    /// or the keys being pressed would act instead of reaching the recorder.
    private func syncHotKeys() {
        guard hotKeyHandler != nil else { return }
        for r in [hotKey, bubbleHotKey] { if let r { UnregisterEventHotKey(r) } }
        hotKey = nil
        bubbleHotKey = nil
        guard !model.recordingShortcut else { return }
        let signature = OSType(0x434C4950), target = GetApplicationEventTarget()
        RegisterEventHotKey(Shortcut.panel.code, Shortcut.panel.mods, EventHotKeyID(signature: signature, id: 1), target, 0, &hotKey)
        guard model.hideBubble else { return }
        let s = model.bubbleShortcut
        RegisterEventHotKey(s.code, s.mods, EventHotKeyID(signature: signature, id: 2), target, 0, &bubbleHotKey)
    }
}
