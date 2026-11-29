import AppKit
import Carbon
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Model

final class Model: ObservableObject {
    static let filters: [(tag: String, title: String)] =
        [("all", "All"), ("text", "Text"), ("image", "Images"), ("file", "Files"), ("shots", "Screenshots"),
         ("downloads", "Downloads"), ("iphone", "iPhone")]

    @Published var clips: [Clip] = []
    @Published var recent: [Clip] = []
    /// Kept items older than free ClipBubble shows (see `Tier`).
    @Published var locked = 0
    @Published var query = "" { didSet { if query != oldValue { reload() } } }
    @Published var filter = "all" { didSet { if filter != oldValue { reload() } } }
    @Published var selection: Int64?
    @Published var previewing = false
    @Published var prefsTick = 0
    @Published var folderAccess: [OnboardingFolder: Bool] = [:]
    @Published var showsScreenshotThumbnail = true
    @Published var shown = 0          // bumps on every open: refocuses search and refreshes relative times
    @Published var pulse = false
    @Published var pulseTicks = 0
    @Published var unseen = 0
    @Published var pressed = false
    @Published var hoverTicks = 0
    @Published var bubbleHover = false {
        didSet { if bubbleHover && !oldValue { hoverTicks += 1 }; if bubbleHover != oldValue { hoverChanged() } }
    }
    // Only real changes reach hoverChanged: hidePeek clears this, and a repeat would schedule hidePeek again, forever.
    @Published var peekHover = false { didSet { if peekHover != oldValue { hoverChanged() } } }
    @Published var links: [String: LinkState] = [:]
    @Published var syncPaused = SyncEngine.paused
    @Published var devices: [String: String] = [:]
    @Published var transfers: [String: Transfer] = [:]
    @Published var linked: [Hello] = []
    @Published private(set) var directPeers = DirectPeers.all
    @Published private(set) var directHosts = Set(SyncEngine.enabledHosts.filter(DirectPeers.isDirect))
    @Published var discoveredPeers: [DiscoveredPeer] = []
    @Published var mascot = Mascots.active()
    @Published var mascots = Mascots.all()
    @Published var hideBubble = UserDefaults.standard.bool(forKey: "hideBubble") {
        didSet { UserDefaults.standard.set(hideBubble, forKey: "hideBubble"); bubbleModeChanged() }
    }
    @Published var bubbleShortcut = Shortcut.saved() { didSet { bubbleShortcut.save(); bubbleModeChanged() } }
    @Published var recordingShortcut = false { didSet { bubbleModeChanged() } }
    @Published var shortcutNote: String?
    let db = DB()
    var pickClip: (Clip, _ paste: Bool) -> Bool = { _, _ in false }
    var hoverChanged: () -> Void = {}
    var prefsChanged: (String) -> Void = { _ in }
    var screenshotThumbnailChanged: (_ applyRequested: Bool) -> Void = { _ in }
    var bubbleModeChanged: () -> Void = {}
    var openApp: (AppPage) -> Void = { _ in }
    var historyChanged: () -> Void = {}
    var polish: (Clip) -> Void = { _ in }
    var openPolishEditor: (URL) -> Void = { _ in }
    @Published var polishActivity: (clipID: Int64, status: OneShotStatus)?
    @Published var polishToast: (source: URL, thumbnail: NSImage?)?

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

    @discardableResult
    func pick(_ clip: Clip, _ paste: Bool) -> Bool { pickClip(clip, paste) }

    func reload() {
        let kind = ["text", "image", "file"].contains(filter) ? filter : nil
        let source = ["iphone": "iPhone", "shots": "Screenshot", "downloads": "Downloads"][filter]
        clips = db.clips(kind: kind, source: source, query: query, sinceHours: Tier.sinceHours)
        locked = Tier.sinceHours.map { db.count(kind: kind, source: source, query: query, olderThanHours: $0) } ?? 0
        if clips.contains(where: { !$0.origin.isEmpty }) { refreshDeviceNames() }
        if !clips.contains(where: { $0.id == selection }) { selection = clips.first?.id }
        Thumbs.prewarm(clips.prefix(40))
    }

    @discardableResult
    func refreshDeviceNames() -> Bool {
        let names = db.deviceNames()
        guard names != devices else { return false }
        devices = names
        return true
    }

    func reloadRecent() {
        recent = db.clips(limit: 3, sinceHours: Tier.sinceHours)
        Thumbs.prewarm(recent)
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
        selection = clips[min(max(i + delta, 0), clips.count - 1)].id
    }

    func cycleFilter(_ delta: Int) {
        let i = Self.filters.firstIndex { $0.tag == filter } ?? 0
        filter = Self.filters[(i + delta + Self.filters.count) % Self.filters.count].tag
    }

    func delete(_ c: Clip) {
        let i = clips.firstIndex { $0.id == c.id } ?? 0
        db.delete(id: c.id)
        clips.removeAll { $0.id == c.id }
        if selection == c.id { selection = clips.isEmpty ? nil : clips[min(i, clips.count - 1)].id }
        reloadRecent()
        historyChanged()
    }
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
enum Thumbs {
    private static let cache = NSCache<NSString, NSImage>()
    private static var dims: [String: CGSize] = [:]   // main thread only
    private static let queue = DispatchQueue(label: "clipbubble.thumbs", qos: .userInitiated, attributes: .concurrent)

    private static func key(_ path: String, _ px: Int) -> NSString { "\(px)|\(path)" as NSString }
    static func cached(_ path: String, _ px: Int) -> NSImage? { cache.object(forKey: key(path, px)) }
    static func size(of path: String) -> CGSize? { dims[path] }

    static func load(_ path: String, _ px: Int, attempt: Int = 0, done: @escaping (NSImage?) -> Void) {
        if let hit = cached(path, px) { done(hit); return }
        queue.async {
            let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
            let props = src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: px,
                        kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
            let img = src.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, opts) }.map { NSImage(cgImage: $0, size: .zero) }
            if img == nil, attempt == 0, FileManager.default.fileExists(atPath: path) {
                // A brand-new screenshot may still be flushing bytes to disk; retry once shortly after.
                queue.asyncAfter(deadline: .now() + 0.15) { load(path, px, attempt: 1, done: done) }
                return
            }
            if let img { cache.setObject(img, forKey: key(path, px)) }
            let w = props?[kCGImagePropertyPixelWidth] as? Int, h = props?[kCGImagePropertyPixelHeight] as? Int
            DispatchQueue.main.async {
                if let w, let h { dims[path] = CGSize(width: w, height: h) }
                done(img)
            }
        }
    }

    static func prewarm<S: Sequence>(_ clips: S) where S.Element == Clip {
        for c in clips { if let p = c.imagePath, cached(p, 64) == nil { load(p, 64) { _ in } } }
    }
}

struct Thumb: View {
    let path: String
    let px: Int
    var fit = false
    @State private var image: NSImage?

    init(path: String, px: Int, fit: Bool = false) {
        self.path = path
        self.px = px
        self.fit = fit
        _image = State(initialValue: Thumbs.cached(path, px))
    }

    var body: some View {
        // Let the tile set the size, even when an aspect-filled image is much wider or taller.
        Color.clear
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: fit ? .fit : .fill)
                } else {
                    Color.white.opacity(0.06)
                }
            }
            .clipped()
            .onAppear { if image == nil { Thumbs.load(path, px) { image = $0 } } }
    }
}

// MARK: - Helpers

func ago(_ d: Date) -> String {
    let s = Int(-d.timeIntervalSinceNow)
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

func isURL(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return (t.hasPrefix("http://") || t.hasPrefix("https://")) && !t.contains(where: \.isWhitespace)
}

private var appIcons: [String: NSImage] = [:]
func appIcon(_ name: String) -> NSImage? {
    if let hit = appIcons[name] { return hit }
    let img = NSWorkspace.shared.runningApplications.first { $0.localizedName == name }?.icon
    if let img { appIcons[name] = img }
    return img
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
final class ClickThroughHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Windows

final class FloatingPanel: NSPanel {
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

/// Frosted glass masked to a rounded rectangle (a circle when radius is half the size).
func glass(frame: NSRect, radius: CGFloat, material: NSVisualEffectView.Material = .hudWindow,
           blendingMode: NSVisualEffectView.BlendingMode = .behindWindow) -> NSVisualEffectView {
    let v = NSVisualEffectView(frame: frame)
    v.material = material
    v.blendingMode = blendingMode
    v.state = .active
    v.autoresizingMask = [.width, .height]
    let side = radius * 2 + 1
    let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
        NSColor.black.setFill()
        NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
        return true
    }
    mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    mask.resizingMode = .stretch
    v.maskImage = mask
    return v
}

/// Click toggles the panel; drag moves the bubble, and releasing snaps it to the nearest corner.
final class BubbleView: NSView {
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
    override func accessibilityHelp() -> String? { "Opens your clipboard history" }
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

// MARK: - Bubble face

struct BubbleFace: View {
    @ObservedObject var model: Model
    @State private var ringScale: CGFloat = 1
    @State private var ringOpacity = 0.0

    var body: some View {
        ZStack {
            Circle().stroke(Color.accentColor, lineWidth: 2).scaleEffect(ringScale).opacity(ringOpacity)
            Circle().fill(LinearGradient(colors: [.white.opacity(0.16), .clear], startPoint: .top, endPoint: .center))
            Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.08)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 1)
            MascotView(mascot: model.mascot, hover: model.bubbleHover, pressed: model.pressed, happy: model.pulse,
                       hoverTicks: model.hoverTicks, happyTicks: model.pulseTicks)
        }
        .frame(width: 46, height: 46)
        .overlay(alignment: .topTrailing) {
            if model.unseen > 0 {
                Text("\(min(model.unseen, 99))")
                    .font(.system(size: 10, weight: .bold, design: .rounded)).foregroundStyle(.white)
                    .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                    .background(Capsule().fill(Color.accentColor))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.35)))
                    .offset(x: 5, y: -5)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottomLeading) {
            if model.syncPaused && !SyncEngine.enabledHosts.isEmpty {
                Image(systemName: "pause.circle.fill").font(.system(size: 13)).foregroundStyle(.white, Color.orange)
                    .offset(x: -4, y: 4).help("Sync is paused")
            }
        }
        .scaleEffect(model.bubbleHover ? 1.06 : 1)
        .animation(.spring(response: 0.2, dampingFraction: 0.7), value: model.bubbleHover)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: model.unseen)
        .frame(width: 64, height: 64)
        .onChange(of: model.pulseTicks) {
            ringScale = 1
            ringOpacity = 0.8
            withAnimation(.easeOut(duration: 0.7)) { ringScale = 1.55; ringOpacity = 0 }
        }
    }
}

// MARK: - Rows

struct Row: View, Equatable {
    let clip: Clip
    let index: Int          // ⌘1–9 hint for the first nine; pass -1 to hide
    let selected: Bool
    let tick: Int
    let transfer: Transfer?
    let polishStatus: OneShotStatus?
    let model: Model        // not observed, so a row redraws only when its own inputs change
    @State private var hover = false

    static func == (a: Row, b: Row) -> Bool {
        a.clip == b.clip && a.index == b.index && a.selected == b.selected && a.tick == b.tick
            && a.transfer == b.transfer && a.polishStatus == b.polishStatus
    }

    var body: some View {
        HStack(spacing: 10) {
            Tile(clip: clip)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                HStack(spacing: 4) {
                    if !clip.origin.isEmpty {
                        Image(systemName: clip.remote ? "icloud.and.arrow.down" : "desktopcomputer").font(.system(size: 9.5))
                    } else if clip.source == "iPhone" {
                        Image(systemName: "iphone").font(.system(size: 9.5))
                    } else if clip.source == "Screenshot" {
                        Image(systemName: "camera.viewfinder").font(.system(size: 9.5))
                    } else if clip.source == "Downloads" {
                        Image(systemName: "arrow.down.circle").font(.system(size: 9.5))
                    } else if clip.source == "Polished" {
                        Image(systemName: "sparkles").font(.system(size: 9.5))
                    } else if let icon = appIcon(clip.source) {
                        Image(nsImage: icon).resizable().frame(width: 12, height: 12)
                    }
                    Text(subtitle).lineLimit(1)
                }
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            if let t = transfer {
                ProgressView(value: t.fraction).progressViewStyle(.linear).frame(width: 44).controlSize(.mini)
                Button { SyncEngine.shared.cancelTransfer(clip.hash) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).help("Stop")
            } else if clip.remote {
                Button { SyncEngine.shared.get(clip.hash) } label: {
                    Label("Get", systemImage: "arrow.down.circle").font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.borderless).help("Download it from \(model.devices[clip.origin] ?? "the other device")")
            }
            if hover || polishStatus != nil, transfer == nil, clip.polishPath != nil {
                Button {
                    if NSEvent.modifierFlags.contains(.option) { model.editInPolish(clip) }
                    else { model.polish(clip) }
                } label: {
                    Group {
                        if polishStatus == .rendering { ProgressView().controlSize(.mini) }
                        else { Image(systemName: polishStatus?.symbol ?? "sparkles").font(.system(size: 12, weight: .medium)) }
                    }
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Polish and copy")
                .help("Polish and copy  ⌘E\nEdit in Polish  ⇧⌘E or ⌥-click")
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            if index >= 0 && index < 9 {
                Text("⌘\(index + 1)").font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(selected ? .secondary : .tertiary)
            }
        }
        .padding(.horizontal, 8).frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color.white.opacity(selected ? 0.12 : hover ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .onTapGesture { model.pick(clip, !NSEvent.modifierFlags.contains(.option)) }
        .onDrag { dragItem }
        .contextMenu {
            if !clip.remote {
                Button("Paste") { model.pick(clip, true) }
                Button("Copy") { model.pick(clip, false) }
                if clip.polishPath != nil {
                    Button("Polish") { model.polish(clip) }
                    Button("Edit in Polish…") { model.editInPolish(clip) }
                }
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

    /// Only the start of the text matters for a row, so long copies don't slow the list.
    private var head: Substring { clip.text.prefix(20_000) }

    private var firstLine: String {
        head.split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) }
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    private var title: String {
        switch clip.kind {
        case "image":
            guard let p = clip.imagePath, let s = Thumbs.size(of: p) else { return "Image" }
            return "Image  \(Int(s.width))×\(Int(s.height))"
        case "file": return clip.paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        default:
            let t = String(firstLine.prefix(200))
            return isURL(t) ? t.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "") : t
        }
    }

    private var subtitle: String {
        if let t = transfer {
            let f = ByteCountFormatter()
            return "\(t.sending ? "Sending to" : "Getting from") \(t.peer) · \(f.string(fromByteCount: t.done)) of \(f.string(fromByteCount: t.total))"
        }
        var parts = [clip.source, ago(clip.created)]
        if !clip.origin.isEmpty { parts.insert(model.devices[clip.origin] ?? "Other device", at: 0) }
        if clip.remote {
            parts.append("not downloaded yet")
        } else if clip.kind == "file", let p = clip.paths.first {
            parts.append(((p as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
        } else if clip.kind == "text" {
            let lines = head.split(whereSeparator: \.isNewline).count
            if lines > 1 { parts.append(clip.text.count > head.count ? "\(lines)+ lines" : "\(lines) lines") }
        }
        return parts.joined(separator: " · ")
    }

    private var dragItem: NSItemProvider {
        if let p = clip.imagePath ?? clip.paths.first {
            // A file that's gone drags nothing rather than an empty string.
            return NSItemProvider(contentsOf: URL(fileURLWithPath: p)) ?? NSItemProvider()
        }
        return NSItemProvider(object: clip.text as NSString)
    }
}

struct Tile: View {
    let clip: Clip

    var body: some View {
        Group {
            if let p = clip.imagePath {
                Thumb(path: p, px: 64)
            } else if let p = clip.paths.first {
                Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().padding(2)
            } else if let c = hexColor(clip.text) {
                c
            } else if isURL(clip.text) {
                symbol("link", Color.blue)
            } else {
                symbol("text.alignleft", Color.white)
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
    }

    private func symbol(_ name: String, _ tint: Color) -> some View {
        Image(systemName: name).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint.opacity(0.85))
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(tint.opacity(0.12))
    }
}

// MARK: - Panel

struct PanelView: View {
    @ObservedObject var model: Model
    @ObservedObject private var updater = Updater.shared
    @FocusState private var searchFocused: Bool
    @State private var lift: CGFloat = 0

    var body: some View {
        Group {
            main
        }
        .frame(width: 420, height: 470)
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.1)))
        .offset(y: lift)
        .onChange(of: model.shown) {
            searchFocused = true
            lift = 6
            withAnimation(.spring(response: 0.2, dampingFraction: 0.9)) { lift = 0 }
        }
    }

    private var main: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                TextField("Search clipboard…", text: $model.query)
                    .textFieldStyle(.plain).font(.system(size: 16)).focused($searchFocused)
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16).frame(height: 50)

            HStack(spacing: 2) {
                ForEach(Model.filters, id: \.tag) { f in
                    let on = model.filter == f.tag
                    Button { model.filter = f.tag } label: {
                        Text(f.title).font(.system(size: 11.5, weight: .medium)).fixedSize()
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(on ? 0.14 : 0)))
                            .foregroundStyle(on ? Color.primary : Color.secondary)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text("tab").font(.system(size: 10, weight: .medium, design: .rounded)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.bottom, 8)

            Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1)

            ZStack {
                list
                if model.previewing, let c = model.selected { PreviewPane(clip: c) }
            }
            .frame(maxHeight: .infinity)

            if let toast = model.polishToast {
                polishToast(source: toast.source, thumbnail: toast.thumbnail)
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
            Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1)
            footer
        }
    }

    @ViewBuilder private var list: some View {
        if model.clips.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard").font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary)
                Text(model.query.isEmpty ? "Copy anything — it lands here" : "No matches")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                if model.locked > 0 { LockedHistoryRow(count: model.locked, compact: true).padding(.horizontal, 12).padding(.top, 6) }
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(model.clips.enumerated()), id: \.element.id) { i, c in
                            Row(clip: c, index: i, selected: c.id == model.selection, tick: model.shown,
                                transfer: model.transfers[c.hash], polishStatus: model.polishStatus(for: c), model: model)
                                .equatable().id(c.id)
                        }
                        if model.locked > 0 { LockedHistoryRow(count: model.locked, compact: true).padding(.top, 4) }
                    }
                    .padding(6)
                }
                .scrollIndicators(.never)
                .onChange(of: model.selection) { _, id in if let id { proxy.scrollTo(id) } }
                .onChange(of: model.shown) { if let id = model.selected?.id { proxy.scrollTo(id, anchor: .top) } }
            }
        }
    }

    private var updateAvailable: Bool { if case .available = updater.state { return true } else { return false } }

    private func polishToast(source: URL, thumbnail: NSImage?) -> some View {
        HStack(spacing: 8) {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable().scaledToFit()
                    .frame(width: 32, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            Text(thumbnail == nil ? "Couldn’t polish image" : "Polished and copied")
                .font(.system(size: 12, weight: .medium))
            if thumbnail != nil {
                Button("Edit") { model.openPolishEditor(source) }
                    .controlSize(.small)
                    .help("Edit in Polish")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.12)))
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Button { model.openApp(.general) } label: {
                Image(systemName: "gearshape.fill").font(.system(size: 12)).foregroundStyle(.secondary)
                    .overlay(alignment: .topTrailing) {
                        if case .available = updater.state { Circle().fill(Color.accentColor).frame(width: 6, height: 6).offset(x: 3, y: -2) }
                    }
            }
            .buttonStyle(.plain).help(updateAvailable ? "Settings: an update is available" : "Settings")
            Button { model.openApp(.history) } label: {
                Image(systemName: "macwindow").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain).help("Open ClipBubble")
            Spacer()
            Key(keys: "↩", label: "Paste")
            Key(keys: "⌥↩", label: "Copy")
            Key(keys: "⌘Y", label: "Preview")
            if model.selected?.polishPath != nil {
                Key(keys: "⌘E", label: "Polish")
            } else { Key(keys: "⌘⌫", label: "Delete") }
        }
        .padding(.horizontal, 14).frame(height: 36)
    }

}

struct ShortcutBox: View {
    @ObservedObject var model: Model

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

struct Key: View {
    let keys: String, label: String
    var body: some View {
        HStack(spacing: 5) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(keys).font(.system(size: 10.5, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.white.opacity(0.09)))
        }
    }
}

/// ⌘Y: the selected item at full size.
struct PreviewPane: View {
    let clip: Clip

    var body: some View {
        Group {
            if let p = clip.imagePath {
                Thumb(path: p, px: 1400, fit: true).padding(12)
            } else if !clip.paths.isEmpty {
                VStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: clip.paths[0])).resizable().frame(width: 64, height: 64)
                    Text(clip.paths.joined(separator: "\n")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).textSelection(.enabled)
                }
                .padding(20)
            } else {
                ScrollView {
                    // Laying out megabytes of text would freeze the panel; the full text still pastes.
                    let shown = clip.text.prefix(100_000)
                    Text(shown.count < clip.text.count ? shown + "\n\n… the rest is too long to preview, but it pastes in full" : shown)
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.55))
        .background(.ultraThinMaterial)
    }
}

/// Hovering the bubble: the last three items, one click to paste.
struct PeekView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text("RECENT").font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.tertiary)
                Spacer()
                Text("⌃⌥V for all").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 3)
            if model.recent.isEmpty {
                Text("Nothing copied yet").font(.system(size: 12)).foregroundStyle(.secondary).padding(8)
            }
            ForEach(model.recent) { c in
                Row(clip: c, index: -1, selected: false, tick: model.shown, transfer: model.transfers[c.hash],
                    polishStatus: model.polishStatus(for: c), model: model)
            }
        }
        .padding(6)
        .frame(width: 300)
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.1)))
        .onHover { model.peekHover = $0 }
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
    private static let idleAlpha: CGFloat = 0.4
    private static let margin: CGFloat = 10
    /// Seconds the bubble stays after the last thing that needed it, in Hide bubble until needed.
    static var hideAfter: TimeInterval = 3
    let model = Model()
    private var bubble: FloatingPanel!
    private var panel: FloatingPanel!
    private var peek: FloatingPanel!
    private var peekHost: NSView!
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
    private var capture: Capture!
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
    private var dragging = false
    private var resumePanel = false
    private var askedForAccessibility = false
    /// Puts a clip on the clipboard and returns the change it made, or nil if it couldn't.
    /// Tests swap it so they never touch the real clipboard.
    var putOnClipboard: (Clip) -> Int? = { clip in
        let board = NSPasteboard.general
        let type: NSPasteboard.PasteboardType = clip.kind == "text" ? .string : clip.kind == "image" ? .png : .fileURL
        guard Board.write(clip), board.availableType(from: [type]) != nil else { return nil }
        return board.changeCount
    }
    var displays: () -> [Display] = { Display.real }
    var pointer: () -> NSPoint = { NSEvent.mouseLocation }

    func applicationDidFinishLaunching(_ n: Notification) {
        let launch = NSAppleEventManager.shared().currentAppleEvent
        setUpWindows()
        startServices()
        guard launch?.eventClass == AEEventClass(kCoreEventClass), launch?.eventID == AEEventID(kAEOpenApplication),
              launch?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue != OSType(keyAELaunchedAsLogInItem),
              launch?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) == nil,
              !CommandLine.arguments.contains(Updater.relaunchArgument) else { return }
        DispatchQueue.main.async { [weak self] in
            // Launch Services can hide the app just after it finishes launching.
            guard let self, !NSApp.isHidden, !NSRunningApplication.current.isHidden, self.appWindow.window == nil else { return }
            self.appWindow.show(.history)
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        screencapture?.restore()
        PolishHandoffs.clear()
    }

    func applicationDidBecomeActive(_ n: Notification) {
        syncScreenshotThumbnail()
        guard let window = appWindow?.window, window.isVisible, !window.isMiniaturized else { return }
        screenshots?.retryIfPaused()
        downloads?.retryIfPaused()
        backfillWatchedFolders()
    }

    /// The bubble, panel and peek. Tests stop here, so they start no capture, sync or global shortcuts, and pass
    /// `keyable: false` so a run can't take the keyboard, or lose its panel to a click you make somewhere else.
    func setUpWindows(keyable: Bool = true) {
        UserDefaults.standard.register(defaults: ["copyScreenshots": true, "corner": "br", "polishCard": true,
                                                   Screencapture.replacementKey: true])
        model.db.prune()
        model.reload()
        model.reloadRecent()
        MainMenu.install(full: false)
        appWindow = AppWindow(model: model)
        appWindow.onboarding.setFolderPreference = { [weak model] folder, enabled in model?.setPref(folder.rawValue, enabled) }
        appWindow.onboarding.didCompleteFirstRun = { [weak self] in self?.refreshFolderServices() }
        MainMenu.openPage = { [weak self] in self?.appWindow.show($0) }
        MainMenu.runSetup = { [weak self] in self?.openSetupWindow() }

        bubble = FloatingPanel(size: NSSize(width: 64, height: 64), keyable: false)
        let view = BubbleView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        view.addSubview(glass(frame: NSRect(x: 9, y: 9, width: 46, height: 46), radius: 23))
        let face = NSHostingView(rootView: BubbleFace(model: model))
        face.frame = view.bounds
        view.addSubview(face)
        view.onClick = { [weak self] in self?.toggle() }
        view.onPress = { [weak self] in self?.model.pressed = $0 }
        view.onDragStart = { [weak self] in
            guard let self else { return }
            self.dragging = true
            self.hidePanel()
            self.hidePeek()
            self.shotCard.hide(animated: false)
            self.bubble.alphaValue = 1
        }
        view.onDragEnd = { [weak self] in self?.dragging = false; self?.snap(animated: true) }
        view.onHover = { [weak self] in self?.model.bubbleHover = $0 }
        bubble.contentView = view
        snap(animated: false, on: savedDisplay)
        bubble.alphaValue = Self.idleAlpha
        if !model.hideBubble { bubble.orderFrontRegardless() }

        panel = FloatingPanel(size: NSSize(width: 420, height: 470), keyable: keyable)
        panel.contentView = hosted(PanelView(model: model), size: NSSize(width: 420, height: 470), radius: 16)

        peek = FloatingPanel(size: NSSize(width: 300, height: 100), keyable: false)
        peekHost = ClickThroughHostingView(rootView: PeekView(model: model))
        let peekGlass = glass(frame: NSRect(x: 0, y: 0, width: 300, height: 100), radius: 14)
        peekHost.frame = peekGlass.bounds
        peekHost.autoresizingMask = [.width, .height]
        peekGlass.addSubview(peekHost)
        peek.contentView = peekGlass

        model.pickClip = { [weak self] c, paste in self?.pick(c, paste: paste) ?? false }
        model.hoverChanged = { [weak self] in self?.updatePeek() }
        model.bubbleModeChanged = { [weak self] in self?.bubbleModeChanged() }
        model.openApp = { [weak self] page in self?.openAppWindow(page) }
        model.historyChanged = { [weak self] in self?.appWindow.historyChanged() }
        view.onMenu = { [weak self] in self?.bubbleMenu() ?? NSMenu() }
        model.polish = { [weak self] in self?.polish($0) }
        model.openPolishEditor = { [weak self] in self?.editInPolish($0) }
        PolishWindow.onSaved = { [weak self] in self?.polishedSaved($0) }
        shotCard.onPolish = { [weak self] url, done in
            guard let self else { return false }
            return self.oneShot.start(url, putOnClipboard: self.putPolishedOnClipboard, done: done)
        }
        shotCard.onEdit = { [weak self] in self?.editInPolish($0) }
        shotCard.onCopy = { [weak self] url in
            guard let self, let c = self.model.db.clip(hash: "f:" + sha(url.path)) else { return false }
            return self.model.pick(c, false)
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

    private func editInPolish(_ url: URL) {
        hidePanel()
        hidePeek()
        shotCard.hide()
        if !PolishWindow.open(url) { NSSound.beep() }
    }

    /// A saved copy joins history as Polished, not as a new screenshot.
    func polishedSaved(_ url: URL) {
        if let file = fileIdentity(url) { polishedPaths[file.path] = file }
        model.db.insertIfMissing(kind: "file", text: url.path, source: "Polished", hash: "f:" + sha(url.path), created: Date())
        refreshLists()
    }

    /// The card by the bubble, for a screenshot just taken. Not for backfills, and not over the open panel.
    private func offerPolish(_ url: URL) {
        guard UserDefaults.standard.bool(forKey: "polishCard"), isImagePath(url.path), !panel.isVisible else { return }
        // A hidden bubble will reappear on the pointer's display if capture reveals it.
        if bubble.isVisible { bubble.animator().alphaValue = 1 }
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
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.backfillWatchedFolders() }
        let maintainHistory: @MainActor @Sendable () -> Void = { [weak self] in
            self?.model.db.prune()
            self?.backfillWatchedFolders()
        }
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            MainActor.assumeIsolated(maintainHistory)
        }
        let snapToDisplay: @MainActor @Sendable () -> Void = { [weak self] in self?.snap(animated: false) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated(snapToDisplay)
        }
        // Mascot changes from the MCP server (another process) land here.
        let reloadMascots: @MainActor @Sendable () -> Void = { [weak self] in
            self?.model.loadMascots()
            self?.model.pulseTicks += 1
        }
        DistributedNotificationCenter.default().addObserver(forName: Mascots.changed, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated(reloadMascots)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            return self.handleKey(e)
        }
        registerHotKey()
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
        sync.onNew = { [weak self] in self?.captured() }
        sync.onStatus = { [weak self] in
            self?.model.links = sync.statuses
            self?.model.linked = sync.linked
            self?.model.refreshDirectPeers()
            direct.updateDiscovery()
            if self?.model.refreshDeviceNames() == true { self?.model.historyChanged() }
            SyncStatus.write(sync.statuses, paused: self?.model.syncPaused ?? false, openAtLogin: LoginItem.describe())
        }
        sync.onTransfers = { [weak self] in self?.transfersChanged($0) }
    }

    /// A copy from another device goes on this clipboard. The bubble shows only if it got there.
    private func applySynced(_ c: Clip) {
        guard let change = putOnClipboard(c) else { return }
        Capture.ignoreChange(change, hash: c.hash)
        reveal()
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
            isImagePath($0.path) ? !markedOnly || FolderWatcher.isScreenCapture($0) : ["mov", "mp4"].contains($0.pathExtension.lowercased())
        }, onAccessChanged: { [weak model] allowed in
            model?.folderAccess[.screenshots] = allowed
        }) { [weak self] url, date in
            self?.screenshotAdded(url, at: date)
        }
    }

    func screenshotAdded(_ url: URL, at date: Date) {
        guard Prefs.on("screenshots") else { return }
        let watcher = screenshots
        let baseline = clipboardBaseline()
        guard !polishedPaths.isEmpty else {
            announceScreenshot(url, at: date, file: nil, baseline: baseline)
            return
        }
        let read = fileIdentity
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
        let identity = file ?? fileIdentity(url)
        if let identity, announcedScreenshots.contains(identity) { return }
        guard let hash = recordScreenshot(url, at: date, file: file) else { return }
        if let identity { announcedScreenshots.insert(identity) }
        // A copy to the clipboard is announced when capture saves it, unless copied files aren't saved.
        if UserDefaults.standard.bool(forKey: "copyScreenshots"), let c = model.db.clip(hash: hash),
           clipboardBaseline() == baseline {
            if let count = putOnClipboard(c) { shotWrite = (count, baseline) }
            if !Prefs.on("files") { captured() }
        } else { captured() }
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
        let apply: ([(URL, Date, PolishedFile?)]) -> Void = { [weak self] files in
            guard let self else { return }
            guard source != "Screenshot" || (self.screenshots === watcher && Prefs.on("screenshots")) else { return }
            for (url, date, file) in files {
                if source == "Screenshot" {
                    _ = self.recordScreenshot(url, at: date, file: file)
                } else {
                    self.model.db.insertIfMissing(kind: "file", text: url.path, source: source, hash: "f:" + sha(url.path), created: date)
                }
            }
            self.model.reload()
            self.model.reloadRecent()
            self.model.historyChanged()
        }
        guard source == "Screenshot", !polishedPaths.isEmpty else {
            apply(found.map { ($0.0, $0.1, nil) })
            return
        }
        // Resolving aliases and reading file metadata can block on a mounted volume.
        let read = fileIdentity
        DispatchQueue.global(qos: .utility).async {
            let files = found.map { ($0.0, $0.1, read($0.0)) }
            DispatchQueue.main.async { apply(files) }
        }
    }

    private func hosted<V: View>(_ view: V, size: NSSize, radius: CGFloat) -> NSView {
        let container = glass(frame: NSRect(origin: .zero, size: size), radius: radius)
        let host = ClickThroughHostingView(rootView: view)
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        return container
    }

    // MARK: Picking

    /// Puts the clip on the clipboard and, unless copying only, pastes it into the app underneath.
    @discardableResult
    private func pick(_ c: Clip, paste: Bool) -> Bool {
        // Still on another device: fetch it, as Get does.
        if c.remote { SyncEngine.shared.get(c.hash); return false }
        let change = putOnClipboard(c)
        if let change {
            // It's already in history, so it moves up and keeps its source. Captured again, a file would become a second item.
            Capture.ignoreChange(change, hash: c.hash)
            model.db.bump(hash: c.hash, to: Date().timeIntervalSince1970)
        }
        hidePanel()
        hidePeek()
        // Its image or files are gone: say so rather than paste whatever was copied before.
        guard change != nil else { NSSound.beep(); return false }
        refreshLists()
        guard paste, UserDefaults.standard.object(forKey: "autoPaste") as? Bool ?? true else { return true }
        guard AXIsProcessTrusted() else {
            if !askedForAccessibility {
                askedForAccessibility = true
                AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            }
            return true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let src = CGEventSource(stateID: .combinedSessionState)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down)
                e?.flags = .maskCommand
                e?.post(tap: .cghidEventTap)
            }
        }
        return true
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
        if model.recordingShortcut { recordShortcut(e); return nil }
        let cmd = e.modifierFlags.contains(.command), opt = e.modifierFlags.contains(.option)
        switch Int(e.keyCode) {
        case kVK_DownArrow: model.move(1)
        case kVK_UpArrow: model.move(-1)
        case kVK_Return, kVK_ANSI_KeypadEnter: if let c = model.selected { pick(c, paste: !opt) }
        case kVK_Tab: model.cycleFilter(e.modifierFlags.contains(.shift) ? -1 : 1)
        case kVK_Escape:
            if model.previewing { model.previewing = false }
            else if !model.query.isEmpty { model.query = "" }
            else { hidePanel() }
        case kVK_Delete where cmd: if let c = model.selected { model.delete(c) }
        case kVK_ANSI_Y where cmd: model.previewing.toggle()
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

    /// Moves the bubble to the nearest screen corner (or the saved one when not dragging), with a little overshoot.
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
        guard animated else { bubble.setFrame(target, display: true); return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.32
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 1.35, 0.5, 1)
            bubble.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in self?.restBubble() })
    }

    /// History changed, but there's nothing new to announce.
    private func refreshLists() {
        model.reloadRecent()
        appWindow.historyChanged()
        if panel.isVisible { model.reload() }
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

    /// The mascot hops and the bubble flashes opaque whenever something is captured.
    private func captured() {
        refreshLists()
        if !panel.isVisible { model.unseen += 1 }
        pulse()
    }

    private func pulse() {
        model.pulse = true
        model.pulseTicks += 1
        bubble.animator().alphaValue = 1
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
        if abs(bubble.alphaValue - Self.idleAlpha) > 0.01 { bubble.animator().alphaValue = Self.idleAlpha }
        guard model.hideBubble else { return }
        let w = DispatchWorkItem { [weak self] in self?.fadeBubble() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideAfter, execute: w)
    }

    private func fadeBubble() {
        guard model.hideBubble, !bubbleNeeded, bubble.isVisible else { return }
        hiding = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            bubble.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // A fade that was overtaken still lands here, part way down. A reveal cleared `hiding`.
            guard let self, self.hiding else { return }
            self.hiding = false
            if !self.bubbleNeeded { self.bubble.orderOut(nil) }
        })
    }

    /// Back on screen but still see-through: whoever calls this sets how opaque. Hidden, it has no position to
    /// jump from, so it comes back on the screen with the pointer.
    private func showBubble(on display: Display? = nil) {
        hideWork?.cancel()
        hiding = false
        guard !bubble.isVisible else { return }
        snap(animated: false, on: display ?? pointerDisplay)
        bubble.alphaValue = 0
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

    func toggle() { panel.isVisible ? hidePanel() : showPanel() }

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
        showBubble()
        hidePeek()
        shotCard.hide()
        if !resumePanel {
            model.query = ""
            model.filter = "all"
            model.selection = nil
        }
        resumePanel = false
        model.previewing = false
        model.reload()
        model.unseen = 0
        let b = bubble.frame
        let area = bubbleDisplay?.visible ?? .zero
        let size = panel.frame.size
        var x = b.midX > area.midX ? b.maxX - size.width - 9 : b.minX + 9
        var y = b.midY > area.midY ? b.minY - size.height + 4 : b.maxY - 4
        x = min(max(x, area.minX + 8), area.maxX - size.width - 8)
        y = min(max(y, area.minY + 8), area.maxY - size.height - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        model.shown += 1
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.1
            panel.animator().alphaValue = 1
        }
        bubble.alphaValue = 1
        guard panel.canBecomeKey else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hidePanel()
        }
        // A click in ClipBubble's own window doesn't reach the global monitor.
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            if let self, e.window != nil, e.window !== self.panel, e.window !== self.bubble { self.hidePanel() }
            return e
        }
    }

    /// Instant, so a paste lands without waiting on an animation.
    private func hidePanel() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        if let m = localClickMonitor { NSEvent.removeMonitor(m); localClickMonitor = nil }
        // orderOut doesn't count as disappearing to SwiftUI, and recording keeps both shortcuts off.
        if model.recordingShortcut { model.recordingShortcut = false }
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        restBubble()
    }

    // MARK: Peek

    private func updatePeek() {
        peekWork?.cancel()
        let want = (model.bubbleHover || model.peekHover) && !panel.isVisible && !shotCard.isVisible && !dragging
        if want && peek.isVisible { return }
        let w = DispatchWorkItem { [weak self] in want ? self?.showPeek() : self?.hidePeek() }
        peekWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (want ? 0.3 : 0.2), execute: w)
        if want { bubble.animator().alphaValue = 1 } else { restBubble() }
    }

    private func resizePeek() {
        let size = peekHost.fittingSize
        let b = bubble.frame
        let area = bubbleDisplay?.visible ?? .zero
        var x = b.midX > area.midX ? b.minX - size.width - 4 : b.maxX + 4
        var y = b.midY > area.midY ? b.maxY - 9 - size.height : b.minY + 9
        x = min(max(x, area.minX + 8), area.maxX - size.width - 8)
        y = min(max(y, area.minY + 8), area.maxY - size.height - 8)
        peek.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    private func showPeek() {
        // Re-check at show time: a click may have opened the panel while this was scheduled.
        guard !peek.isVisible, !panel.isVisible, !dragging, model.bubbleHover || model.peekHover else { return }
        model.reloadRecent()
        model.shown += 1
        model.unseen = 0
        resizePeek()
        peek.alphaValue = 0
        peek.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            peek.animator().alphaValue = 1
        }
    }

    private func hidePeek() {
        peekWork?.cancel()
        if model.peekHover { model.peekHover = false }   // a repeat would still redraw every view of the model
        guard peek.isVisible else { return }
        peek.orderOut(nil)
        restBubble()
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
