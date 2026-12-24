import AppKit
import Carbon.HIToolbox
import SwiftUI

// The Polish editor window: a toolbar of tools across the top, the canvas, an inspector on the right,
// and presets plus the ways out (drag, share, save, copy) along the bottom.

/// The settings new marks start with, remembered between screenshots.
struct Ink: Codable, Equatable {
    var color = RGBA.palette[0]
    /// Stroke width in steps of the image's unit (so it looks the same on a small crop and a 5K screen).
    var width: CGFloat = 4
    /// Text and step size, as a multiple of the default.
    var size: CGFloat = 1
    var fill: Mark.Fill = .stroke
    var pill = false
    var doubleHead = false
    var redaction: Mark.Redaction = .solid
    // Optional, so what earlier versions saved still opens.
    var marker: RGBA?
    var zoom: CGFloat?

    /// The color the next mark of a kind gets. A highlighter is yellow until you say otherwise, whatever the arrows are.
    func color(for kind: Mark.Kind?) -> RGBA {
        switch kind {
        case .marker: return marker ?? Mark.markerColor
        case .loupe: return .white
        default: return color
        }
    }

    mutating func use(_ c: RGBA, for kind: Mark.Kind?) {
        if kind == .marker { marker = c } else { color = c }
    }

    private static let key = "polish.ink"
    static var saved: Ink {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Ink.self, from: $0) } ?? Ink() }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }
}

/// What the editor needs from a screenshot, worked out off the main thread while its window opens. Decoding a big one
/// takes a while. Asking for it early waits.
final class PolishPicture {
    private let queue = DispatchQueue(label: "polish.picture", qos: .userInteractive)
    private var made: (preview: CGImage, colors: ColorSet)?

    init(_ image: CGImage, ready: @escaping () -> Void) {
        queue.async { [self] in
            let preview = PolishRenderer.thumbnail(image, maxSide: 2400)
            made = (preview, ColorSet(picture: preview))
            DispatchQueue.main.async(execute: ready)
        }
    }

    /// A smaller copy for crop mode and quick thumbnails.
    var preview: CGImage { queue.sync { made!.preview } }
    /// The screenshot's own colors, for backgrounds that match it.
    var colors: ColorSet { queue.sync { made!.colors } }
}

@Observable
final class PolishModel {
    let source: CGImage
    @ObservationIgnored private(set) var picture: PolishPicture!
    /// Until then, nothing that needs the picture is drawn.
    private(set) var pictureReady = false { didSet { changedOnCanvas() } }
    var preview: CGImage { picture.preview }
    var pictureColors: ColorSet { picture.colors }
    let name: String

    /// The draft. Dragging a mark around tells the canvas and nothing else: no control shows where a mark is.
    var doc: PolishDoc {
        get { access(keyPath: \.doc); return draft }
        set {
            let old = draft
            if newValue.looks(like: old) { draft = newValue } else { withMutation(keyPath: \.doc) { draft = newValue } }
            let redactions = newValue.marks.lazy.filter { $0.kind == .redact }
            let changed = !redactions.elementsEqual(old.marks.lazy.filter { $0.kind == .redact })
            if changed, !thumbs.isEmpty { thumbs = [:] }
            if changed || newValue.crop != old.crop { makeThumbs(delay: 0.15) }
            changedOnCanvas()
        }
    }
    @ObservationIgnored private var draft: PolishDoc
    /// Told of every change the canvas draws, however small.
    @ObservationIgnored var changedOnCanvas: () -> Void = {}
    var tool: PolishTool = .select {
        didSet {
            guard tool != oldValue else { return }
            changedOnCanvas()
            if oldValue == .crop { applyCrop() }
            if tool == .crop { cropDraft = doc.crop; selection = nil }
            if tool == .pick || tool == .redact {
                selection = nil
                pane = .redact
                if tool == .pick { loadElements() }
            } else if tool.kind != nil {
                selection = nil
                pane = .markup
                // A highlighter fits the lines of text it's dragged along.
                if tool == .marker { loadElements() }
            } else if tool == .crop { pane = .style }
        }
    }
    var selection: UUID? {
        didSet {
            changedOnCanvas()
            if let selected { pane = selected.kind == .redact ? .redact : .markup }
        }
    }
    var cropDraft: CGRect { didSet { changedOnCanvas() } }
    var zoom: CGFloat = 1 {
        didSet {
            if !zoom.isFinite { zoom = 1 }
            else if zoom < 0.25 || zoom > 8 { zoom = min(8, max(0.25, zoom)) }
            changedOnCanvas()
        }
    }
    var pan: CGPoint = .zero { didSet { changedOnCanvas() } }
    var ink: Ink = {
        var saved = Ink.saved
        // Visual effects are an explicit choice in each new screenshot.
        if !saved.redaction.isOpaque { saved.redaction = .solid }
        return saved
    }() { didSet { Ink.saved = ink } }
    var pane: Pane = .style
    var toast: Toast?
    private var activity: Activity?
    var busy: String? { activity?.rawValue }
    var findingRedactions: Bool { activity == .finding }
    @ObservationIgnored private var queuedExports: [(PolishModel) -> Void] = []

    private enum Activity: String {
        case finding = "Looking for things to hide…"
        case reading = "Reading text…"
    }
    var thumbs: [String: NSImage] = [:]
    var presets = PolishPreset.all
    var copied = false { didSet { changedOnCanvas() } }
    var redactKinds: Set<Redactor.Kind> = Set(Redactor.Kind.allCases)
    var redactFaces = false
    /// What click to redact can cover, once Vision has looked. Nil until then.
    var scope = RedactScope.items {
        didSet { elements = allElements.map(scope.targets) }
    }
    @ObservationIgnored private var allElements: [RedactElement]?
    private(set) var elements: [RedactElement]? { didSet { changedOnCanvas() } }
    private(set) var findingElements = false { didSet { changedOnCanvas() } }

    var history = DocHistory()
    var onClose: () -> Void = {}
    var onSaved: (URL) -> Void = { _ in }
    var pasteboard = NSPasteboard.general
    var detectRedactions: (CGImage, Set<Redactor.Kind>, Bool) throws -> [(Redactor.Kind?, CGRect)] = Redactor.find
    var detectElements: (CGImage) throws -> [RedactElement] = Redactor.elements

    private static let thumbnailQueue = DispatchQueue(label: "polish.thumbnails", qos: .userInitiated)
    @ObservationIgnored private var thumbnailWork: DispatchWorkItem?
    @ObservationIgnored private var thumbnailRequest = UUID()

    enum Pane: String, CaseIterable { case style = "Style", markup = "Markup", redact = "Redact" }

    struct Toast: Equatable {
        var text: String
        var symbol: String
        var id = UUID()

        /// Warnings read as warnings, and done as done, at a glance.
        var tint: Color {
            if symbol.hasPrefix("exclamationmark") { return .orange }
            if symbol.hasPrefix("checkmark") || symbol == "square.and.arrow.down" { return .green }
            return .accentColor
        }
    }

    init(url: URL, image: CGImage) {
        source = image
        name = url.deletingPathExtension().lastPathComponent
        let d = PolishDoc(source: url, size: CGSize(width: image.width, height: image.height))
        draft = d
        cropDraft = d.crop
        picture = PolishPicture(image) { [weak self] in self?.pictureReady = true }
        makeThumbs()
    }

    deinit { thumbnailWork?.cancel() }

    // MARK: Marks

    @ObservationIgnored private var edge: (crop: CGRect, color: RGBA)?
    /// The color most of the kept part's edge has.
    func edgeColor(_ crop: CGRect) -> RGBA {
        if let edge, edge.crop == crop { return edge.color }
        let k = CGFloat(preview.width) / CGFloat(source.width)
        let part = CGRect(x: crop.minX * k, y: crop.minY * k, width: crop.width * k, height: crop.height * k).integral
        let color = PolishRenderer.edgeColor(of: preview.cropping(to: part) ?? preview)
        edge = (crop, color)
        return color
    }

    /// One unit of stroke width, in source pixels.
    var unit: CGFloat { max(1, CGFloat(max(source.width, source.height)) / 900) }

    func newMark(_ kind: Mark.Kind, at p: CGPoint) -> Mark {
        var m = Mark(kind, kind == .pen ? [p] : [p, p])
        m.color = ink.color(for: kind)
        m.width = ink.width * unit
        m.fill = ink.fill
        m.pill = ink.pill
        m.doubleHead = ink.doubleHead
        m.redaction = ink.redaction
        switch kind {
        case .text: m.size = (22 * unit * ink.size).rounded()
        case .step: m.size = (30 * unit * ink.size).rounded(); m.number = doc.nextStep
        case .measure: m.size = 22 * unit; m.width = max(unit * 2, 2)
        case .redact: m.color = Mark.inkColor
        case .loupe: m.size = ink.zoom ?? 2
        default: break
        }
        return m
    }

    func mark(_ id: UUID) -> Mark? { doc.marks.first { $0.id == id } }

    func update(_ id: UUID, _ f: (inout Mark) -> Void) {
        guard let i = doc.marks.firstIndex(where: { $0.id == id }) else { return }
        f(&doc.marks[i])
    }

    var selected: Mark? { selection.flatMap(mark) }

    @ObservationIgnored private var lastCoalesce: (key: String, at: Date)?
    /// A slider being dragged, and whether its undo step is taken yet.
    @ObservationIgnored private var held: (key: String, recorded: Bool)?

    /// A change from the inspector. Changes to the same control in quick succession undo as one,
    /// and so does a whole slider drag, however long it lingers.
    func edit(_ key: String, _ f: (inout PolishDoc) -> Void) {
        let now = Date()
        if let h = held, h.key == key {
            if !h.recorded { history.record(doc); held?.recorded = true }
        } else if lastCoalesce?.key != key || now.timeIntervalSince(lastCoalesce!.at) > 0.8 {
            history.record(doc)
        }
        lastCoalesce = (key, now)
        f(&doc)
    }

    /// A slider drag begins (with the key its changes use) or ends (nil).
    func hold(_ key: String?) {
        held = key.map { ($0, false) }
        if key == nil { lastCoalesce = nil }
    }

    /// Change the selected mark (if any) and the ink for the next one.
    func style(_ key: String, ink change: (inout Ink) -> Void, mark apply: (inout Mark) -> Void) {
        change(&ink)
        if let id = selection { edit(key + id.uuidString) { _ in }; update(id, apply) }
    }

    func deleteSelection() {
        guard let id = selection, let index = doc.marks.firstIndex(where: { $0.id == id }) else { return }
        history.record(doc)
        let deleted = doc.marks.remove(at: index)
        selection = nil
        if deleted.kind == .step {
            for i in index..<doc.marks.endIndex where doc.marks[i].kind == .step {
                doc.marks[i].number = max(1, doc.marks[i].number - 1)
            }
        }
    }

    /// A copy of the selected mark, a little down and to the right, on top.
    func duplicateSelection() {
        guard let id = selection, let mark = mark(id) else { NSSound.beep(); return }
        history.record(doc)
        lastCoalesce = nil
        var copy = mark.moved(by: CGSize(width: unit * 14, height: unit * 14))
        copy.id = UUID()
        copy.auto = false
        if copy.kind == .step { copy.number = doc.nextStep }
        doc.marks.append(copy)
        selection = copy.id
    }

    /// Moves the selected mark above or below all the others.
    func arrangeSelection(toFront: Bool) {
        guard let id = selection, let i = doc.marks.firstIndex(where: { $0.id == id }) else { return }
        guard i != (toFront ? doc.marks.count - 1 : 0) else { return }
        history.record(doc)
        lastCoalesce = nil
        let mark = doc.marks.remove(at: i)
        if toFront { doc.marks.append(mark) } else { doc.marks.insert(mark, at: 0) }
    }

    func undo() {
        guard let d = history.undo(doc) else { NSSound.beep(); return }
        doc = d
        dropStaleSelection()
    }

    func redo() {
        guard let d = history.redo(doc) else { NSSound.beep(); return }
        doc = d
        dropStaleSelection()
    }

    private func dropStaleSelection() {
        if let id = selection, mark(id) == nil { selection = nil }
        lastCoalesce = nil
    }

    // MARK: Style

    func apply(_ p: PolishPreset) {
        edit("preset") { $0.style = p.style }
        lastCoalesce = nil
        PolishPreset.last = p.style
    }

    var ground: PolishStyle.Ground? { doc.style.ground }

    /// The colors in use, or the ones a painted background would get.
    var tint: Backdrop.Tint { doc.style.tint ?? lastTint }
    private var lastTint = Backdrop.Tint.picture

    private func setBackground(_ background: PolishStyle.Background, _ key: String = "bg") {
        lastTint = tint
        edit(key) { $0.style.use(background) }
    }

    func choose(_ ground: PolishStyle.Ground) {
        guard ground != self.ground else { return }
        switch ground {
        case .none: setBackground(.none)
        case .scene(let kind): setBackground(.scene(Backdrop(kind, tint)))
        case .blurred: setBackground(.blurred)
        case .photo: if let name = photos.first { use(photo: name) } else { choosePhoto() }
        }
    }

    func choose(_ tint: Backdrop.Tint, dragging: Bool = false) {
        setBackground(doc.style.tinted(tint), dragging ? "bgcolor" : "bg")
        lastTint = tint
    }

    var canShuffle: Bool { doc.style.shuffled != nil }

    /// The same background, arranged differently.
    func shuffle() {
        guard let next = doc.style.shuffled else { return }
        edit("shuffle") { $0.style.background = next }
    }

    /// Pictures added as backgrounds, newest first.
    private(set) var photos = PhotoBackdrop.recent

    func use(photo name: String) {
        setBackground(.photo(name))
    }

    func add(photo url: URL) {
        // A big picture takes a moment to read.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let name = PhotoBackdrop.add(url, keeping: PolishPreset.photos)
            DispatchQueue.main.async {
                guard let self else { return }
                guard let name else { self.say("That picture couldn’t be read", "exclamationmark.triangle"); return }
                self.photos = PhotoBackdrop.recent
                self.use(photo: name)
            }
        }
    }

    func choosePhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose a picture to put behind your screenshots."
        panel.prompt = "Use Picture"
        panel.begin { [weak self] answer in
            if answer == .OK, let url = panel.url { self?.add(photo: url) }
        }
    }

    /// The picture on this Mac's desktop.
    func useWallpaper(_ screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main, let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return }
        add(photo: url)
    }

    func saveAsPreset(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        var saved = PolishPreset.saved.filter { $0.name != n }
        saved.append(PolishPreset(name: n, style: doc.style))
        PolishPreset.saved = saved
        presets = PolishPreset.all
        makeThumbs()
        say("Saved “\(n)”", "star")
    }

    func removePreset(_ p: PolishPreset) {
        PolishPreset.saved = PolishPreset.saved.filter { $0.name != p.name }
        presets = PolishPreset.all
    }

    private var validCropDraft: CGRect? {
        guard cropDraft.hasFiniteBounds else { return nil }
        let r = cropDraft.intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        // Validate before snapping so a subpixel drag can't become an applied crop.
        return r.width >= 1 && r.height >= 1 ? r.integral : nil
    }

    var cropBadgeText: String {
        guard let crop = validCropDraft else { return "Crop too small" }
        var draft = doc
        draft.crop = crop
        return exportSize(draft)
    }

    /// The finished picture's size, as the controls show it.
    var exportSize: String { exportSize(doc) }
    private func exportSize(_ doc: PolishDoc) -> String {
        let size = PolishLayout(doc: doc, scale: PolishRenderer.exportScale(for: doc.style)).canvas
        return "\(PolishModel.pixels(size.width)) × \(PolishModel.pixels(size.height))"
    }

    /// A whole-pixel readout that can't trap on an odd value.
    static func pixels(_ v: CGFloat) -> Int { v.isFinite ? Int(v.rounded()) : 0 }

    func applyCrop() {
        guard let r = validCropDraft, r != doc.crop else { return }
        edit("crop") { $0.crop = r }
        lastCoalesce = nil
    }

    private func canUseCropDraft() -> Bool {
        guard tool != .crop || validCropDraft != nil else {
            say("Crop too small — adjust or reset it", "exclamationmark.triangle")
            return false
        }
        return true
    }

    func finishCrop() {
        guard canUseCropDraft() else { return }
        tool = .select
    }

    func cancelCrop() {
        cropDraft = doc.crop
        tool = .select
    }

    func resetCrop() {
        cropDraft = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        if tool != .crop { applyCrop() }
    }

    /// Small renders of each preset with this screenshot, for the preset strip.
    private func makeThumbs(delay: TimeInterval = 0) {
        thumbnailWork?.cancel()
        let request = UUID()
        thumbnailRequest = request
        let work = DispatchWorkItem { [weak self, doc, source, picture = picture!, list = presets] in
            let src = picture.preview, colors = picture.colors
            let kx = CGFloat(src.width) / CGFloat(source.width), ky = CGFloat(src.height) / CGFloat(source.height)
            var d = doc
            let transform = CGAffineTransform(scaleX: kx, y: ky)
            d.crop = doc.crop.applying(transform).integral
            d.marks = doc.marks.compactMap { mark in
                guard mark.kind == .redact, !mark.rect.isEmpty else { return nil }
                var scaled = mark
                let rect = mark.rect.integral.applying(transform)
                scaled.points = [rect.origin, CGPoint(x: rect.maxX, y: rect.maxY)]
                return scaled
            }
            var out: [String: NSImage] = [:]
            for p in list {
                d.style = p.style
                // About 130 px across: sharp at 2× in a 66-point chip.
                let one = PolishLayout(doc: d, scale: 1).canvas
                if let img = PolishRenderer.render(d, source: src, scale: 130 / max(one.width, one.height), picture: colors) {
                    out[p.name] = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
                }
            }
            DispatchQueue.main.async {
                guard let self, self.thumbnailRequest == request else { return }
                self.thumbnailWork = nil
                self.thumbs = out
            }
        }
        thumbnailWork = work
        Self.thumbnailQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Out

    @ObservationIgnored private var startedForRedaction = false

    func rememberStyle() {
        if !startedForRedaction || !doc.style.isPlain { PolishPreset.last = doc.style }
    }

    /// The last finished PNG, so Copy then Save (or Drag) of the same picture encodes it once.
    private final class LastExport {
        private let lock = NSLock()
        private var kept: (doc: PolishDoc, scale: CGFloat, data: Data)?

        func data(_ doc: PolishDoc, _ scale: CGFloat) -> Data? { lock.withLock { kept.flatMap { $0.doc == doc && $0.scale == scale ? $0.data : nil } } }
        func keep(_ doc: PolishDoc, _ scale: CGFloat, _ data: Data) { lock.withLock { kept = (doc, scale, data) } }
        func clear() { lock.withLock { kept = nil } }
    }
    @ObservationIgnored private let lastExport = LastExport()

    /// The draft as it was when it was asked for. Rendering and encoding a big one takes most of a second, so never on
    /// the main thread.
    private struct Export {
        let doc: PolishDoc
        let source: CGImage
        let scale: CGFloat
        let picture: PolishPicture
        let last: LastExport

        func png() -> Data? {
            if let data = last.data(doc, scale) { return data }
            let data = autoreleasepool {
                PolishRenderer.render(doc, source: source, scale: scale, reuseRedactions: false, picture: picture.colors).flatMap(PolishRenderer.png)
            }
            if let data { last.keep(doc, scale, data) }
            return data
        }
    }

    private func snapshot() -> Export? {
        guard !findingRedactions, canUseCropDraft() else { return nil }
        if tool == .crop { tool = .select }
        rememberStyle()
        return Export(doc: doc, source: source, scale: PolishRenderer.exportScale(for: doc.style), picture: picture, last: lastExport)
    }

    private static let exportQueue = DispatchQueue(label: "clipbubble.editor-export", qos: .userInitiated)
    /// Quitting right after Save still leaves the file.
    static func finishSaving() { exportQueue.sync {} }

    @ObservationIgnored private var copyTicket = 0
    @ObservationIgnored private var copyWork: DispatchWorkItem?

    /// Lets go of everything big that can be made again, when the window closes.
    func releaseCaches() {
        thumbnailWork?.cancel()
        thumbnailWork = nil
        lastExport.clear()
        cancelExports()
    }

    private func whenReady(_ action: @escaping (PolishModel, Export) -> Void) {
        let run: (PolishModel) -> Void = { model in
            // Find and Hide can finish after the draft has changed.
            if let export = model.snapshot() { action(model, export) }
        }
        if findingRedactions {
            if canUseCropDraft() { queuedExports.append(run) }
        } else { run(self) }
    }

    private struct Failure: Error { let text: String }

    /// Makes the PNG and does something with it off the main thread, then says how it went. Closing the window doesn't stop it.
    private func export(_ use: @escaping (Data, PolishDoc) throws -> URL, then: @escaping (PolishModel, URL) -> Void) {
        whenReady { model, export in
            Self.exportQueue.async {
                let result = Result {
                    guard let data = export.png() else { throw Failure(text: "Couldn't make the image") }
                    return try use(data, export.doc)
                }
                DispatchQueue.main.async {
                    switch result {
                    case .success(let url): then(model, url)
                    case .failure(let error):
                        model.say((error as? Failure)?.text ?? "Couldn't save: \(error.localizedDescription)", "exclamationmark.triangle")
                    }
                }
            }
        }
    }

    private func copy(closeAfter: Bool) {
        copyTicket &+= 1
        copyWork?.cancel()
        copied = false
        let ticket = copyTicket, baseline = pasteboard.changeCount
        whenReady { model, export in
            guard ticket == model.copyTicket else { return }
            let work = DispatchWorkItem { [weak model] in
                let data = export.png()
                DispatchQueue.main.async {
                    guard let model, model.copyTicket == ticket else { return }
                    model.copyWork = nil
                    // Never put an older, potentially unredacted draft on a
                    // newer clipboard, or close a document edited in the meantime.
                    guard !model.findingRedactions, model.doc == export.doc,
                          model.pasteboard.changeCount == baseline else {
                        model.say("Copy cancelled. The image or clipboard changed.", "exclamationmark.triangle")
                        return
                    }
                    guard let data, Board.writePNG(data, to: model.pasteboard) else {
                        model.say("Couldn't copy the image", "exclamationmark.triangle")
                        return
                    }
                    model.copied = true
                    model.say("Copied", "checkmark")
                    if closeAfter {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak model] in
                            guard let model, ticket == model.copyTicket, model.doc == export.doc,
                                  !model.findingRedactions, model.tool != .crop else { return }
                            model.close()
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak model] in
                        if model?.copyTicket == ticket { model?.copied = false }
                    }
                }
            }
            model.copyWork = work
            Self.exportQueue.async(execute: work)
        }
    }

    func copy() { copy(closeAfter: false) }
    func copyAndClose() { copy(closeAfter: true) }

    func save() {
        export({ data, doc in
            let noFolder = Failure(text: "Couldn't find a folder for the saved copy")
            guard let url = PolishRenderer.saveURL(for: doc.source) else { throw noFolder }
            let parent = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            guard let path = realpath(parent.path, nil) else { throw noFolder }
            defer { free(path) }
            let folder = URL(fileURLWithPath: String(cString: path), isDirectory: true)
            guard !PolishHandoffs.contains(folder) else { throw noFolder }
            let saved = folder.appendingPathComponent(url.lastPathComponent)
            try data.write(to: saved, options: .withoutOverwriting)
            return saved
        }, then: { model, url in
            model.onSaved(url)
            model.say("Saved as “\(url.lastPathComponent)”", "square.and.arrow.down")
        })
    }

    /// Snapshot the current edits once. Rendering, PNG encoding and the temporary
    /// file write all happen off the drag tracking loop, even on a cache miss.
    func dragExport() -> AttachmentDrag? {
        guard let export = snapshot() else { return nil }
        let name = PolishRenderer.polishedFilename(base: self.name)
        return AttachmentDrag {
            guard let data = export.png() else { return [] }
            guard let url = try? PolishHandoffs.write(data, name: name) else { return [.pixels(data)] }
            return [.file(url, png: data)]
        }
    }

    func share(_ show: @escaping (URL) -> Void) {
        let name = PolishRenderer.polishedFilename(base: self.name)
        export({ data, _ in
            do { return try PolishHandoffs.write(data, name: name) } catch { throw Failure(text: "Couldn't prepare the image") }
        }, then: { _, url in show(url) })
    }

    func cancelExports() {
        queuedExports.removeAll()
        copyTicket &+= 1
        copyWork?.cancel()
        copyWork = nil
        copied = false
    }

    func close() { onClose() }

    func say(_ text: String, _ symbol: String, for seconds: TimeInterval = 2) {
        let t = Toast(text: text, symbol: symbol)
        withAnimation(Motion.snappy) { toast = t }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard self?.toast?.id == t.id else { return }
            withAnimation(.easeOut(duration: 0.25)) { self?.toast = nil }
        }
    }

    // MARK: Vision

    /// Covers emails, numbers, keys and (if asked) faces. Replaces the last auto-redact, keeps hand-drawn ones.
    func autoRedact() {
        guard busy == nil else { return }
        activity = .finding
        let src = source, kinds = redactKinds, faces = redactFaces, detect = detectRedactions
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let detected = try? detect(src, kinds, faces)
            DispatchQueue.main.async {
                guard let self else { return }
                // A failed scan must leave the existing coverage and clipboard alone.
                guard let detected else {
                    self.cancelExports()
                    self.activity = nil
                    self.say("Couldn't check the image; nothing was copied", "exclamationmark.triangle")
                    return
                }
                let crop = (self.tool == .crop ? self.validCropDraft : nil) ?? self.doc.crop
                if !detected.isEmpty || self.doc.marks.contains(where: \.auto) {
                    self.history.record(self.doc)
                    self.doc.marks.removeAll(where: \.auto)
                }
                for (_, r) in detected {
                    var m = Mark(.redact, [r.origin, CGPoint(x: r.maxX, y: r.maxY)])
                    m.redaction = self.ink.redaction.isOpaque ? self.ink.redaction : .solid
                    m.color = Mark.inkColor
                    m.auto = true
                    self.doc.marks.insert(m, at: 0)
                }
                self.selection = nil
                if detected.isEmpty {
                    self.say("Nothing sensitive found", "checkmark.shield")
                } else {
                    let visible = detected.filter { !crop.intersection($0.1).isEmpty }.count
                    let total = detected.count
                    let detail = visible == total ? "select one to remove it" : "\(visible) in this crop"
                    self.say("Hid \(total) \(total == 1 ? "thing" : "things") · \(detail)", "eye.slash")
                }
                self.activity = nil
                let exports = self.queuedExports
                self.queuedExports.removeAll()
                for export in exports { export(self) }
            }
        }
    }

    func removeAutoRedactions() {
        guard doc.marks.contains(where: \.auto) else { return }
        history.record(doc)
        doc.marks.removeAll(where: \.auto)
    }

    func showPane(_ page: Pane) {
        if page == .redact {
            if tool != .pick && tool != .redact && selected?.kind != .redact { tool = .pick }
        } else if tool == .pick || tool == .redact || selected?.kind == .redact {
            selection = nil
            tool = .select
        }
        pane = page
    }

    func useInkForEffects() {
        guard doc.effectCount > 0 else { return }
        history.record(doc)
        lastCoalesce = nil
        doc.replaceEffectsWithInk()
        ink.redaction = .solid
    }

    /// Direct redaction starts with the original dimensions, without changing the user's saved Polish style.
    func beginRedacting(original: Bool = false) {
        if original {
            startedForRedaction = true
            doc.style = .plain
        }
        selection = nil
        tool = .pick
        pane = .redact
        loadElements()
    }

    // MARK: Click to redact

    static let pickHint = "Click a line, face or image. ⌥-click selects one word."

    /// Looks for lines, words, faces and pictures in the background. The scan is kept, so it's once per screenshot.
    func loadElements() {
        guard elements == nil, !findingElements else { return }
        findingElements = true
        let src = source, detect = detectElements
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = try? detect(src)
            DispatchQueue.main.async {
                guard let self else { return }
                self.findingElements = false
                guard let found else {
                    // Left unloaded, so coming back to the tool tries again.
                    if self.tool == .pick { self.say("Couldn’t scan this image. Choose Draw or press B.", "exclamationmark.triangle", for: 3) }
                    return
                }
                self.allElements = found
                self.elements = self.scope.targets(in: found)
            }
        }
    }

    /// The redactions on the screenshot, as click to redact sees them.
    var covers: [RedactCover] { doc.marks.filter { $0.kind == .redact }.map { RedactCover(id: $0.id, rect: $0.rect) } }

    /// What a highlighter dragged from `start` to `end` marks, fitted to the line of text it follows.
    func swipe(from start: CGPoint, to end: CGPoint) -> [CGPoint] {
        RedactPick.swipe(from: start, to: end, elements: allElements ?? [], height: 16 * unit, in: imageBounds)
    }

    private var imageBounds: CGRect { CGRect(x: 0, y: 0, width: source.width, height: source.height) }

    /// What a click at `p` would do. `slop` is how near counts as on, in source pixels.
    func pickHit(at p: CGPoint, word: Bool, slop: CGFloat = 0) -> RedactPick.Hit? {
        guard let elements else { return nil }
        return RedactPick.hit(at: p, elements: elements, covers: covers, word: word, bounds: imageBounds, slop: slop)
    }

    /// The covers a drag across `band` would add.
    func pickBand(_ band: CGRect, word: Bool) -> [CGRect] {
        guard let elements else { return [] }
        return RedactPick.touched(by: band, elements: elements, covers: covers, word: word, bounds: imageBounds)
    }

    /// What a click or drag changed, so the canvas can animate it.
    struct PickChange: Equatable {
        var added: [CGRect] = []
        var removed: [CGRect] = []
    }

    /// A click: covers the line (or word, face or picture) under the pointer, or takes its cover off.
    @discardableResult
    func pick(at p: CGPoint, word: Bool, slop: CGFloat = 0) -> PickChange {
        guard let hit = pickHit(at: p, word: word, slop: slop) else { return PickChange() }
        return hit.covering ? change(add: [hit.rect], remove: hit.redundant) : change(add: [], remove: hit.uncover)
    }

    /// A drag: covers everything it touched, as one undo.
    @discardableResult
    func pick(band: CGRect, word: Bool) -> PickChange {
        let add = pickBand(band, word: word)
        return change(add: add, remove: RedactPick.redundant(covers, under: add))
    }

    private func change(add: [CGRect], remove ids: [UUID]) -> PickChange {
        guard !add.isEmpty || !ids.isEmpty else { return PickChange() }
        history.record(doc)
        lastCoalesce = nil
        var marks = doc.marks
        let removed = marks.filter { ids.contains($0.id) }.map(\.rect)
        marks.removeAll { ids.contains($0.id) && (add.isEmpty || ink.redaction.isOpaque || !$0.redaction.isOpaque) }
        for r in add {
            // Ordinary redactions in the current style, so undo, export and the inspector treat them like any other.
            var m = newMark(.redact, at: r.origin)
            m.points = [r.origin, CGPoint(x: r.maxX, y: r.maxY)]
            marks.append(m)
        }
        doc.marks = marks
        selection = nil
        return PickChange(added: add, removed: add.isEmpty ? removed : [])
    }

    func copyText() {
        guard canUseCropDraft(), busy == nil else { return }
        if tool == .crop { tool = .select }
        activity = .reading
        let src = source, doc = self.doc.forTextRecognition
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let image = PolishRenderer.render(doc, source: src, reuseRedactions: false)
            let text = image.map { Redactor.text(in: $0) } ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                self.activity = nil
                guard !text.isEmpty else { self.say("No text found", "text.viewfinder"); return }
                self.pasteboard.clearContents()
                self.pasteboard.setString(text, forType: .string)
                let lines = text.split(separator: "\n").count
                self.say("Copied \(lines) \(lines == 1 ? "line" : "lines") of text", "text.viewfinder")
            }
        }
    }
}

enum PolishHandoffs {
    private static let lifetime: TimeInterval = 3600
    private static let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    private static let lock = NSLock()
    private static var closed = false
    private static let temp = FileManager.default.temporaryDirectory
    private static let rootPrefix = "ClipBubble Polish"
    static let root: URL = {
        // A second instance with its own data folder also has its own handoffs.
        let suffix = ProcessInfo.processInfo.environment["CLIPBUBBLE_HOME"].map { "-" + sha($0) } ?? ""
        return temp.appendingPathComponent(rootPrefix + suffix, isDirectory: true)
    }()
    private static let launch = root.appendingPathComponent("\(getpid())-\(UUID())", isDirectory: true)
    private static let startup: Void? = try? sweep(root, matching: canRemoveLaunch)

    static func prepare() { _ = startup }

    static func clear() {
        lock.withLock {
            closed = true
            remove(launch)
        }
    }

    static func contains(_ child: URL) -> Bool {
        func isHandoffPath(_ url: URL, under parent: URL) -> Bool {
            relativePath(of: url, in: parent)?.first?.range(of: rootPrefix, options: [.anchored, .caseInsensitive]) != nil
        }
        let resolvedTemp = temp.resolvingSymlinksInPath()
        return isHandoffPath(child, under: temp) || isHandoffPath(child, under: resolvedTemp)
            || isHandoffPath(resolvingSymlinks(child), under: resolvedTemp)
    }

    private static func relativePath(of child: URL, in parent: URL) -> ArraySlice<String>? {
        let path = child.standardizedFileURL.pathComponents
        let prefix = parent.standardizedFileURL.pathComponents
        guard path.starts(with: prefix, by: { $0.caseInsensitiveCompare($1) == .orderedSame }) else { return nil }
        return path.dropFirst(prefix.count)
    }

    // A save can create a directory below a symlink, so resolve the existing ancestor.
    private static func resolvingSymlinks(_ url: URL) -> URL {
        var ancestor = url.standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { return url }
            missing.append(ancestor.lastPathComponent)
            ancestor = parent
        }
        return missing.reversed().reduce(ancestor.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
    }

    private static func remove(_ folder: URL) {
        // Never follow a redirect out of the handoff root or launch folder.
        guard ![root, folder.deletingLastPathComponent(), folder].contains(where: {
            (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
        }) else { return }
        if let destination = PolishRenderer.saveFolder,
           relativePath(of: destination, in: folder) != nil ||
           relativePath(of: resolvingSymlinks(destination), in: folder.resolvingSymlinksInPath()) != nil { return }
        try? FileManager.default.removeItem(at: folder)
    }

    private static func canRemoveLaunch(_ name: String) -> Bool {
        if UUID(uuidString: name) != nil { return true } // Older versions used only a UUID.
        let parts = name.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let pid = pid_t(parts[0]), pid > 0, String(pid) == parts[0],
              UUID(uuidString: String(parts[1])) != nil else { return false }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    private static func sweep(_ folder: URL, matching: (String) -> Bool) throws {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        let stale = Date().addingTimeInterval(-lifetime)
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: keys), values.isDirectory == true,
                  values.isSymbolicLink == false, let date = values.contentModificationDate, date < stale,
                  matching(entry.lastPathComponent) else { continue }
            remove(entry)
        }
    }

    static func write(_ data: Data, name: String) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw POSIXError(.EINVAL)
        }
        return try lock.withLock {
            guard !closed else { throw POSIXError(.ECANCELED) }
            prepare()
            let fm = FileManager.default
            try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: permissions)
            guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
                throw POSIXError(.ENOTDIR)
            }
            try fm.createDirectory(at: launch, withIntermediateDirectories: true, attributes: permissions)
            try sweep(launch) { UUID(uuidString: $0) != nil }

            let folder = launch.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: permissions)
            let url = folder.appendingPathComponent(name)
            do {
                let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try file.write(contentsOf: data)
                try file.close()
            } catch {
                remove(folder)
                throw error
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + lifetime) {
                lock.withLock { remove(folder) }
            }
            return url
        }
    }
}

extension Clip {
    /// The image Polish can open: a copied image or an image file, here on this Mac.
    var polishPath: String? {
        remote ? nil : imagePath
    }
}

// MARK: - Window

final class PolishWindow: NSObject, NSWindowDelegate {
    private static var open: [PolishWindow] = []
    /// Called with each saved copy, so it can join history.
    static var onSaved: (URL) -> Void = { _ in }

    let window: EditorWindow
    let model: PolishModel
    let canvas = PolishCanvas()

    /// Opens a screenshot in the editor, or brings forward the window it's already open in.
    @discardableResult
    static func open(_ url: URL, redact: Bool = false) -> Bool {
        if let w = open.first(where: { $0.model.doc.source == url }) {
            if redact { w.model.beginRedacting() }
            NSApp.activate(ignoringOtherApps: true)
            w.window.makeKeyAndOrderFront(nil)
            return true
        }
        guard let img = PolishRenderer.load(url) else { return false }
        PolishHandoffs.prepare()
        let w = PolishWindow(url: url, image: img)
        if redact { w.model.beginRedacting(original: true) }
        open.append(w)
        w.show()
        return true
    }

    init(url: URL, image: CGImage) {
        model = PolishModel(url: url, image: image)
        window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init()
        canvas.model = model
        window.canvas = canvas
        window.title = "Polish — \(model.name)"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingView(rootView: Optional(PolishView(model: model, canvas: canvas)))
        host.sizingOptions = []
        window.contentView = host
        model.onClose = { [weak self] in self?.window.performClose(nil) }
        model.onSaved = { PolishWindow.onSaved($0) }
    }

    private func show() {
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            window.minSize = NSSize(width: min(900, area.width), height: min(600, area.height))
            let width = min(area.width, 1280, max(900, (area.width * 0.7).rounded()))
            let height = min(area.height, 820, max(600, (area.height * 0.7).rounded()))
            window.setFrame(NSRect(x: area.midX - width / 2, y: area.midY - height / 2,
                                   width: width, height: height), display: false)
        }
        Presence.opened(window)
        window.alphaValue = 0
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        window.fade.to(1, over: 0.18)
    }

    func windowWillClose(_ n: Notification) {
        canvas.endTextEdit(commit: true)
        model.cancelExports()
        canvas.detach()
        window.makeFirstResponder(nil)
        window.canvas = nil
        // SwiftUI can keep the detached hosting view around until the next update.
        (window.contentView as? NSHostingView<PolishView?>)?.rootView = nil
        window.contentView = nil
        ColorPanelLink.shared.detach()
        model.releaseCaches()
        model.rememberStyle()
        if PolishWindow.open.contains(where: { $0 === self }) {
            Presence.closed(window)
            PolishWindow.open.removeAll { $0 === self }
        }
    }
}

/// Sends tool keys to the canvas wherever focus is (except while typing), and handles the editor's shortcuts.
final class EditorWindow: NSWindow {
    lazy var fade = WindowFade(self)
    weak var canvas: PolishCanvas?

    private var typing: Bool { firstResponder is NSTextView }

    override func sendEvent(_ e: NSEvent) {
        if zoomIn(with: e) { return }
        if e.type == .keyDown, !typing, let c = canvas, c.handleKey(e) { return }
        super.sendEvent(e)
    }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.type == .keyDown, let m = canvas?.model else { return super.performKeyEquivalent(with: e) }
        if zoomIn(with: e) { return true }
        let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if let text = firstResponder as? NSTextView {
            switch (mods, key) {
            case (.command, "z"): text.undoManager?.undo(); return true
            case ([.command, .shift], "z"): text.undoManager?.redo(); return true
            case (.command, "c"): text.copy(nil); return true
            case (.command, "v"): text.paste(nil); return true
            case (.command, "x"): text.cut(nil); return true
            case (.command, "a"): text.selectAll(nil); return true
            default: break
            }
        }
        switch (mods, key) {
        case (.command, "s"): m.save(); return true
        case (.command, "c"): m.copy(); return true
        case ([.command, .shift], "c"): m.copyText(); return true
        case (.command, "z"): m.undo(); return true
        case ([.command, .shift], "z"): m.redo(); return true
        case (.command, "0"): m.zoom = 1; m.pan = .zero; return true
        case (.command, "-"):
            if let c = canvas { c.zoomStep(in: false) } else { m.zoom = max(0.25, m.zoom / 1.25); if m.zoom <= 1 { m.pan = .zero } }
            return true
        case ([.command, .shift], "r"): m.autoRedact(); return true
        case (.command, "d") where m.selection != nil: m.duplicateSelection(); return true
        case (.command, "]") where m.selection != nil: m.arrangeSelection(toFront: true); return true
        case (.command, "[") where m.selection != nil: m.arrangeSelection(toFront: false); return true
        default: return super.performKeyEquivalent(with: e)
        }
    }

    private func zoomIn(with e: NSEvent) -> Bool {
        guard e.type == .keyDown, let model = canvas?.model else { return false }
        let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        guard mods == .command || mods == [.command, .shift] else { return false }
        let key = e.charactersIgnoringModifiers
        guard e.keyCode == kVK_ANSI_Equal || e.keyCode == kVK_ANSI_KeypadPlus || key == "=" || key == "+" else { return false }
        if let c = canvas, c.geometry != nil { c.zoomStep(in: true) } else { model.zoom = min(8, model.zoom * 1.25) }
        return true
    }
}

// MARK: - Views

private struct CanvasHost: NSViewRepresentable {
    let canvas: PolishCanvas
    func makeNSView(context: Context) -> PolishCanvas { canvas }
    func updateNSView(_: PolishCanvas, context: Context) {}
}

/// Empty toolbar space that drags the window, like a real title bar.
private struct WindowDragArea: NSViewRepresentable {
    final class V: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with e: NSEvent) {
            if e.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: e) }
        }
    }
    func makeNSView(context: Context) -> V { V() }
    func updateNSView(_ v: V, context: Context) {}
}

struct PolishView: View {
    let model: PolishModel
    let canvas: PolishCanvas
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        VStack(spacing: 0) {
            PolishToolbar(model: model, canvas: canvas)
            HStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    CanvasHost(canvas: canvas)
                        .background(look.hover)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    ToastView(model: model).padding(.bottom, 16)
                }
                .padding(.leading, 10)
                PolishInspector(model: model)
                    .frame(width: 284)
            }
            PolishBottomBar(model: model)
        }
        .font(.read(13))
        .foregroundStyle(look.frameText)
        .tint(look == .light ? K.focus : K.coral)
        .background(look.frame)
        .environment(\.colorScheme, look.frameScheme)
        .ignoresSafeArea(.container, edges: .top)
    }
}

// MARK: Toolbar

private struct PolishToolbar: View {
    let model: PolishModel
    let canvas: PolishCanvas
    /// A window near its smallest size, where the crop buttons and Redact need the room between the tools.
    @State private var tight = false

    var body: some View {
        HStack(spacing: tight ? 6 : 10) {
            Color.clear.frame(width: 72)  // the traffic lights
            ForEach(Array(PolishTool.groups.enumerated()), id: \.offset) { i, group in
                if i > 0 { Divider().frame(height: 18) }
                HStack(spacing: tight ? 0 : 2) {
                    ForEach(group) { t in
                        ToolButton(tool: t, on: model.tool == t, width: tight ? 28 : 30) {
                            if t == .crop && model.tool == .crop { model.finishCrop() } else { model.tool = t }
                        }
                    }
                }
            }
            if model.tool != .crop {
                Button { model.beginRedacting() } label: {
                    Label("Redact", systemImage: "eye.slash").font(.label(13)).fixedSize()
                        .padding(.horizontal, 10).frame(height: 30)
                        .foregroundStyle(model.pane == .redact ? K.ink : Color.primary)
                        .background(model.pane == .redact ? K.apricot : Color.primary.opacity(0.1),
                                    in: RoundedRectangle(cornerRadius: 7))
                }.buttonStyle(.plain)
                    .help("Click to redact  X\nDraw a cover  B")
                    .accessibilityAddTraits(model.pane == .redact ? .isSelected : [])
            }
            WindowDragArea().frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.tool == .crop {
                HStack(spacing: 10) {
                    Button("Reset") { model.resetCrop() }.controlSize(.small).help("Back to the whole screenshot")
                    Button("Cancel") { model.cancelCrop() }.controlSize(.small).help("Discard this crop  Esc")
                    Button("Done") { model.finishCrop() }.controlSize(.small).buttonStyle(ClipButton(primary: true)).help("Apply the crop  Return")
                    Divider().frame(height: 18)
                }
                .fixedSize()
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            IconButton(symbol: "arrow.uturn.backward", help: "Undo  ⌘Z", disabled: !model.history.canUndo) { model.undo() }
            IconButton(symbol: "arrow.uturn.forward", help: "Redo  ⇧⌘Z", disabled: !model.history.canRedo) { model.redo() }
            ZoomMenu(model: model, canvas: canvas)
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .animation(Motion.snappy, value: model.tool == .crop)
        .onGeometryChange(for: Bool.self) { $0.size.width < 980 } action: { tight = $0 }
    }
}

private struct ZoomMenu: View {
    let model: PolishModel
    let canvas: PolishCanvas

    var body: some View {
        Menu {
            Button("Zoom to Fit  ⌘0") { model.zoom = 1; model.pan = .zero }
            Button("Zoom In  ⌘+") { canvas.zoomStep(in: true) }
            Button("Zoom Out  ⌘−") { canvas.zoomStep(in: false) }
        } label: {
            Text(model.zoom == 1 ? "Fit" : "\(Int((model.zoom * 100).rounded()))%")
                .font(.label(11.5).monospacedDigit())
                .frame(width: 40)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Zoom  ⌘+ ⌘− ⌘0 · pinch or ⌘-scroll to zoom at the pointer")
    }
}

private struct ToolButton: View {
    let tool: PolishTool
    @Environment(\.colorScheme) private var scheme
    let on: Bool
    var width: CGFloat = 30
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: tool.symbol)
                .font(.system(size: 13.5, weight: on ? .semibold : .regular))
                .frame(width: width, height: 28)
                .foregroundStyle(on ? (scheme == .dark ? K.ink : K.sheet) : Color.primary.opacity(0.88))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(on ? (scheme == .dark ? K.sheet : K.ink) : Color.primary.opacity(hover ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .accessibilityLabel(tool.title)
        .accessibilityAddTraits(on ? .isSelected : [])
        .help("\(tool.title)  \(tool.key.uppercased())")
        .animation(Motion.snappy, value: on)
    }
}

private struct IconButton: View {
    let symbol: String
    let help: String
    var disabled = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(hover && !disabled ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .onHover { hover = $0 }
        .accessibilityLabel(help)
        .help(help)
    }
}

// MARK: Toast

private struct ToastView: View {
    let model: PolishModel

    var body: some View {
        Group {
            if let busy = model.busy ?? (model.findingElements && model.tool == .pick ? "Finding text, faces and pictures…" : nil) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busy)
                }
                .pill()
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let t = model.toast {
                ToastPill(toast: t)
                    .id(t.id)
                    .transition(.move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.92, anchor: .bottom)))
            }
        }
        .animation(Motion.snappy, value: model.busy)
        .animation(Motion.snappy, value: model.findingElements)
        .allowsHitTesting(false)
    }
}

/// One message with its symbol tinted by the result.
private struct ToastPill: View {
    let toast: PolishModel.Toast

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: toast.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(toast.tint)
            Text(toast.text)
        }
        .pill()
    }
}

private extension View {
    func pill() -> some View {
        font(.label(12.5))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(K.key, in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(K.sheet)
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }
}

// MARK: Inspector

private struct PolishInspector: View {
    let model: PolishModel
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(PolishModel.Pane.allCases, id: \.self) { page in
                    let selected = model.pane == page
                    Button { model.showPane(page) } label: {
                        Text(page.rawValue).font(.label(13)).frame(maxWidth: .infinity, minHeight: 35)
                            .foregroundStyle(selected ? look.text : look.quiet)
                            .background { if selected { JoinedTab(join: 9).fill(look.page) } }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }.padding(.horizontal, 15)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch model.pane {
                    case .style: StylePane(model: model)
                    case .markup: MarkupPane(model: model)
                    case .redact: RedactionPane(model: model)
                    }
                }
                .frame(width: 236, alignment: .leading)
                .padding(14)
            }
            .id(model.pane)
            .foregroundStyle(look.text)
            .background(look.page, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .tint(look.tint)
            .environment(\.colorScheme, look.scheme)
        }
        .padding(.horizontal, 10)
    }
}

private struct Section<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionTitle(title)
            content
        }
    }
}

private struct SectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View { Text(title.uppercased()).font(.fact(10.5)).tracking(0.5).foregroundStyle(.secondary).fixedSize() }
}

private struct SliderRow: View {
    let title: String
    @Binding var value: CGFloat
    let range: ClosedRange<CGFloat>
    var format: (CGFloat) -> String = { "\(SliderRow.whole($0 * 100))" }
    /// Told when a drag starts and ends, so the whole drag is one undo step.
    var editing: (Bool) -> Void = { _ in }
    @State private var active = false

    /// A whole number for a readout, safe for any value a slider can hold.
    static func whole(_ v: CGFloat) -> Int { v.isFinite ? Int(v.rounded()) : 0 }

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.read(12)).frame(width: 52, alignment: .leading)
            Slider(value: $value, in: range) { dragging in
                active = dragging
                editing(dragging)
            }
            .controlSize(.small)
            .accessibilityLabel(title)
            Text(format(value))
                .font((active ? Font.label(11.5) : .read(11.5)).monospacedDigit())
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .frame(width: 28, alignment: .trailing)
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.12), value: active)
    }
}

// Each control takes just the values it shows, and no closures, so SwiftUI rebuilds only the ones that changed.

private struct StylePane: View {
    let model: PolishModel

    var body: some View {
        let doc = model.doc, style = doc.style
        VStack(alignment: .leading, spacing: 10) {
            BackgroundPicker(background: style.background, ground: style.ground, tint: model.tint, canShuffle: model.canShuffle, model: model)
            switch style.ground {
            case .scene(let kind): if kind != .plain { StyleSlider("Grain", \.grain, to: 1, style, model) }
            case .blurred, .photo: StyleSlider("Blur", \.soft, to: 1, style, model)
            case .some(.none), nil: EmptyView()
            }
        }
        Section(title: "Picture") {
            VStack(spacing: 6) {
                StyleSlider("Padding", \.padding, to: 0.25, style, model)
                StyleSlider("Inset", \.inset, to: 0.1, style, model)
                StyleSlider("Corners", \.radius, to: 0.08, style, model)
                StyleSlider("Shadow", \.shadow, to: 1, style, model)
            }
        }
        Section(title: "Frame and position") {
            HStack(spacing: 8) {
                FramePicker(current: style.frame, model: model)
                Spacer(minLength: 0).frame(maxWidth: .infinity)
                PlacePad(place: style.place, model: model)
            }
        }
        Section(title: "Size") {
            SizePicker(current: style.size, model: model)
            InspectorHintLabel(text: Text("Exports at \(model.exportSize) px").font(.read(11.5).monospacedDigit()))
        }
    }
}

private struct StyleSlider: View {
    let title: String
    let key: WritableKeyPath<PolishStyle, CGFloat>
    let top: CGFloat
    let value: CGFloat
    let model: PolishModel

    init(_ title: String, _ key: WritableKeyPath<PolishStyle, CGFloat>, to top: CGFloat, _ style: PolishStyle, _ model: PolishModel) {
        self.title = title
        self.key = key
        self.top = top
        value = style[keyPath: key]
        self.model = model
    }

    var body: some View {
        SliderRow(title: title, value: Binding(get: { value }, set: { v in model.edit(title) { $0.style[keyPath: key] = v } }),
                  range: 0...top, format: { "\(SliderRow.whole($0 / top * 100))" }, editing: { model.hold($0 ? title : nil) })
    }
}

/// The backgrounds there are, and the colors or pictures for the one that's on.
private struct BackgroundPicker: View {
    let background: PolishStyle.Background
    let ground: PolishStyle.Ground?
    let tint: Backdrop.Tint
    let canShuffle: Bool
    let model: PolishModel
    @State private var hovered: PolishStyle.Ground?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                SectionTitle("Background")
                Text((hovered ?? ground)?.title ?? "Classic").font(.read(11.5)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Button { model.shuffle() } label: {
                    Label("Shuffle", systemImage: "shuffle").font(.label(11.5)).labelStyle(.titleAndIcon)
                        .padding(.horizontal, 7).frame(height: 22)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(canShuffle ? 1 : 0)
                .disabled(!canShuffle)
                .help("Arrange it differently  S")
            }
            .frame(height: 22)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(53), spacing: 8), count: 4), spacing: 8) {
                ForEach(PolishStyle.Ground.all, id: \.self) { ground in
                    ChoiceTile(on: self.ground == ground, title: ground.title, size: CGSize(width: 53, height: 38), hovered: { over in
                        if over { hovered = ground } else if hovered == ground { hovered = nil }
                    }, action: { model.choose(ground) }) { preview(ground) }
                }
            }
            options
        }
    }

    /// What can be changed about the background that's on.
    @ViewBuilder private var options: some View {
        switch ground {
        case .scene:
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 6.4), count: 6), spacing: 6) {
                tint(.picture, "Colors from this screenshot", model.pictureReady ? model.pictureColors.colors : [.white, .white])
                    .overlay(Image(systemName: "photo").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.5), radius: 1.5).allowsHitTesting(false))
                ForEach(ColorSet.all, id: \.name) { set in tint(.set(set.name), set.name, set.colors) }
                ColorWell(color: customColor ?? .white, alpha: false, on: customColor != nil) { model.choose(.custom($0), dragging: true) }
                    .frame(width: 34, height: 20)
                    .help("Any color")
            }
        case .photo:
            HStack(spacing: 8) {
                ForEach(model.photos.prefix(3), id: \.self) { name in
                    ChoiceTile(on: background == .photo(name), title: "Your picture", size: CGSize(width: 36, height: 28),
                         action: { model.use(photo: name) }) { PhotoPreview(name: name) }
                }
                Spacer(minLength: 0)
                Button("Choose…") { model.choosePhoto() }.buttonStyle(ClipButton()).help("Use a picture of your own")
                Button("Wallpaper") { model.useWallpaper(NSApp.keyWindow?.screen) }.buttonStyle(ClipButton()).help("Use this Mac’s desktop picture")
            }
            .controlSize(.small)
        case .blurred, .some(.none), nil: EmptyView()
        }
    }

    private var customColor: RGBA? { if case .custom(let c) = tint { return c }; return nil }

    private func tint(_ tint: Backdrop.Tint, _ name: String, _ colors: [RGBA]) -> some View {
        ChoiceTile(on: self.tint == tint, title: name, size: CGSize(width: 34, height: 20), action: { model.choose(tint) }) {
            LinearGradient(colors: colors.map { Color(nsColor: $0.ns) }, startPoint: .leading, endPoint: .trailing)
        }
    }

    /// What a background tile looks like, in the colors that are on.
    @ViewBuilder private func preview(_ ground: PolishStyle.Ground) -> some View {
        switch ground {
        case .none: Checker()
        case .scene(let kind): painting(kind, tint)
        case .blurred:
            // A control should never redisplay a private original, even as a thumbnail. Its colors are enough.
            painting(.glow, .picture).overlay(Image(systemName: "drop.halffull").font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                .shadow(color: .black.opacity(0.4), radius: 2))
        case .photo:
            if let name = model.photos.first { PhotoPreview(name: name) } else {
                ZStack {
                    Color.primary.opacity(0.06)
                    Image(systemName: "photo.badge.plus").font(.system(size: 14)).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private func painting(_ kind: Backdrop.Kind, _ tint: Backdrop.Tint) -> some View {
        let seed = if case .scene(let scene) = background, scene.kind == kind { scene.seed } else { 0 }
        if model.pictureReady, let image = Backdrop(kind, tint, seed: seed).tile(picture: model.pictureColors, size: CGSize(width: 106, height: 76)) {
            Image(decorative: image, scale: 2)
        } else { Color.clear }
    }
}

private struct FramePicker: View {
    let current: PolishStyle.Frame
    let model: PolishModel
    var body: some View {
        ForEach([PolishStyle.Frame.none, .light, .dark, .glass], id: \.self) { frame in
            ChoiceTile(on: current == frame, title: frame.title, size: CGSize(width: 37, height: 38),
                 action: { model.edit("frame") { $0.style.frame = frame } }) { FramePreview(frame: frame) }
        }
    }
}

private struct SizePicker: View {
    let current: PolishStyle.Size
    let model: PolishModel
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(PolishStyle.Size.allCases, id: \.self) { s in
                Chip(title: s.title, on: current == s) { model.edit("size") { $0.style.size = s } }
            }
        }
    }
}

/// A small picture that's a choice.
private struct ChoiceTile<Content: View>: View {
    let on: Bool
    let title: String
    let size: CGSize
    var hovered: (Bool) -> Void = { _ in }
    let action: () -> Void
    @ViewBuilder var content: Content
    @State private var hover = false

    private var corner: CGFloat { min(8, size.height * 0.24) }

    var body: some View {
        Button(action: action) {
            content
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(Color.primary.opacity(hover ? 0.34 : 0.13)))
                .overlay(RoundedRectangle(cornerRadius: corner + 2.5, style: .continuous).strokeBorder(Color.primary, lineWidth: 2)
                    .padding(-3.5).opacity(on ? 1 : 0))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: hover)
        .animation(Motion.snappy, value: on)
        .onHover { hover = $0; hovered($0) }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct PhotoPreview: View {
    let name: String
    var body: some View {
        if let image = PhotoBackdrop.image(name, side: 240) {
            Color.clear.overlay(Image(decorative: image, scale: 2).resizable().scaledToFill()).clipped()
        } else { Color.primary.opacity(0.08) }
    }
}

/// A tiny window, with or without its bar or its glass.
private struct FramePreview: View {
    let frame: PolishStyle.Frame
    var body: some View {
        ZStack {
            Color.primary.opacity(0.07)
            if frame == .glass {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.30), lineWidth: 0.75))
                    .frame(width: 29, height: 24)
            }
            VStack(spacing: 0) {
                if frame.hasBar {
                    HStack(spacing: 1.5) {
                        ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { Circle().fill(Color(nsColor: RGBA(hex: UInt32($0)).ns)).frame(width: 2.5, height: 2.5) }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 2.5).frame(height: 5.5)
                    .background(Color(white: frame == .dark ? 0.17 : 0.88))
                }
                Color(white: frame == .dark ? 0.32 : 1)
            }
            .frame(width: 24, height: 19)
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(Color.black.opacity(0.22), lineWidth: 0.5))
        }
    }
}

/// Nine spots for the picture: the middle, or run into an edge or a corner.
private struct PlacePad: View {
    let place: PolishStyle.Place
    let model: PolishModel
    @State private var hovered: PolishStyle.Place?

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(16), spacing: 0), count: 3), spacing: 0) {
            ForEach(PolishStyle.Place.allCases, id: \.self) { spot in
                Button { model.edit("place") { $0.style.place = spot } } label: {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Color.primary.opacity(place == spot ? 1 : hovered == spot ? 0.45 : 0.18))
                        .frame(width: place == spot ? 9 : 5, height: place == spot ? 7 : 4)
                        .frame(width: 16, height: 12.6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { over in if over { hovered = spot } else if hovered == spot { hovered = nil } }
                .help(spot.title)
                .accessibilityLabel(spot.title)
                .accessibilityAddTraits(place == spot ? .isSelected : [])
            }
        }
        .frame(width: 48, height: 38)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .animation(Motion.snappy, value: place)
    }
}

private struct Checker: View {
    var body: some View {
        Canvas { ctx, size in
            let s: CGFloat = 6
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            for y in stride(from: 0, to: size.height, by: s) {
                for x in stride(from: 0, to: size.width, by: s) where Int(x / s + y / s) % 2 == 0 {
                    ctx.fill(Path(CGRect(x: x, y: y, width: s, height: s)), with: .color(Color(white: 0.85)))
                }
            }
        }
    }
}

private struct Chip: View {
    let title: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(on ? .label(11.5) : .read(11.5))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .foregroundStyle(on ? Color(nsColor: .textBackgroundColor) : Color.primary)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(on ? Color.primary : Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: on)
    }
}

enum InspectorHint: CaseIterable, View {
    case arrow, text, redact, pick, spotlight, marker, loupe, measure, tools, privacy

    private var message: String {
        switch self {
        case .arrow: return "Drag the middle handle to curve it."
        case .text: return "Double-click text to edit it. Return finishes, ⌥Return adds a line."
        case .redact: return "Covered pixels are replaced in the exported image, not just hidden."
        case .pick: return PolishModel.pickHint + " Drag across to hide several. Click a cover again to take it off."
        case .spotlight: return "Everything outside the box is dimmed. Draw several to spotlight more than one thing."
        case .marker: return "Drag along the words and it fits their line. Hold Shift to draw your own box."
        case .loupe: return "Click what you want enlarged, or drag out from its middle. Covered areas stay covered in the glass."
        case .measure: return "Shows the distance in the screenshot's own pixels. Hold Shift for straight lines."
        case .tools: return "Press a key to switch tools at any time. ⌥‑click reaches marks stacked underneath."
        case .privacy: return "Text is read on this Mac. Check the result: anything missed can be covered with the Redact tool."
        }
    }

    var body: some View { InspectorHintLabel(text: Text(message).font(.read(11.5))) }
}

private struct InspectorHintLabel: View {
    let text: Text
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        text.foregroundStyle(Color(white: colorScheme == .dark ? 0.78 : 0.33))
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MarkupPane: View {
    let model: PolishModel

    /// What the controls apply to: the selected mark, or the tool's next one.
    private var kind: Mark.Kind? { model.selected?.kind ?? model.tool.kind }

    var body: some View {
        if let kind {
            Section(title: model.selected != nil ? "Selected \(title(kind))" : "New \(title(kind))") { EmptyView() }
            if kind != .redact && kind != .highlight && kind != .loupe { colors(kind) }
            if [.arrow, .line, .rect, .ellipse, .pen].contains(kind) {
                SliderRow(title: "Width", value: Binding(
                    get: { model.selected.map { $0.width / model.unit } ?? model.ink.width },
                    set: { v in model.style("width", ink: { $0.width = v }, mark: { $0.width = v * model.unit }) }),
                          range: 1...14, format: { "\(SliderRow.whole($0))" },
                          editing: { model.hold($0 ? model.selection.map { "width" + $0.uuidString } : nil) })
            }
            if kind == .rect || kind == .ellipse {
                Picker("", selection: Binding(
                    get: { model.selected?.fill ?? model.ink.fill },
                    set: { v in model.style("fill", ink: { $0.fill = v }, mark: { $0.fill = v }) })) {
                    Text("Outline").tag(Mark.Fill.stroke)
                    Text("Tinted").tag(Mark.Fill.both)
                    Text("Filled").tag(Mark.Fill.fill)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if kind == .arrow {
                Toggle("Arrow at both ends", isOn: Binding(
                    get: { model.selected?.doubleHead ?? model.ink.doubleHead },
                    set: { v in model.style("double", ink: { $0.doubleHead = v }, mark: { $0.doubleHead = v }) }))
                    .font(.read(12))
                InspectorHint.arrow
            }
            if kind == .text || kind == .step {
                SliderRow(title: "Size", value: Binding(
                    get: { model.selected.map { $0.size / ((kind == .text ? 22 : 30) * model.unit) } ?? model.ink.size },
                    set: { v in model.style("size", ink: { $0.size = v }, mark: { $0.size = ((kind == .text ? 22 : 30) * model.unit * v).rounded() }) }),
                          range: 0.5...3, format: { String(format: "%.1f×", $0) },
                          editing: { model.hold($0 ? model.selection.map { "size" + $0.uuidString } : nil) })
            }
            if kind == .text {
                Toggle("Background pill", isOn: Binding(
                    get: { model.selected?.pill ?? model.ink.pill },
                    set: { v in model.style("pill", ink: { $0.pill = v }, mark: { $0.pill = v }) }))
                    .font(.read(12))
                InspectorHint.text
            }
            if kind == .step, let m = model.selected {
                Stepper("Number \(m.number)", value: Binding(
                    get: { m.number },
                    set: { v in model.edit("number" + m.id.uuidString) { _ in }; model.update(m.id) { $0.number = max(1, v) } }), in: 1...99)
                    .font(.read(12))
            }
            if kind == .loupe {
                SliderRow(title: "Zoom", value: Binding(
                    get: { model.selected?.size ?? model.ink.zoom ?? 2 },
                    set: { v in model.style("zoom", ink: { $0.zoom = v }, mark: { $0.size = v }) }),
                          range: Mark.zoom, format: { String(format: "%.1f×", $0) },
                          editing: { model.hold($0 ? model.selection.map { "zoom" + $0.uuidString } : nil) })
                InspectorHint.loupe
            }
            if kind == .marker { InspectorHint.marker }
            if kind == .highlight {
                InspectorHint.spotlight
            }
            if kind == .measure {
                InspectorHint.measure
            }
            if model.selected != nil {
                HStack(spacing: 4) {
                    Button { model.duplicateSelection() } label: { Image(systemName: "plus.square.on.square").accessibilityLabel("Duplicate") }
                        .help("Duplicate  ⌘D")
                    Button { model.arrangeSelection(toFront: true) } label: { Image(systemName: "square.3.layers.3d.top.filled").accessibilityLabel("Bring to Front") }
                        .help("Bring to Front  ⌘]")
                    Button { model.arrangeSelection(toFront: false) } label: { Image(systemName: "square.3.layers.3d.bottom.filled").accessibilityLabel("Send to Back") }
                        .help("Send to Back  ⌘[")
                    Spacer(minLength: 0)
                    Button(role: .destructive) { model.deleteSelection() } label: { Label("Delete", systemImage: "trash").fixedSize() }
                        .help("Delete  ⌫")
                }
                .buttonStyle(ClipButton())
            }
            Divider()
        } else {
            toolList
            InspectorHint.tools
            Divider()
        }
        Button("Redact private information") { model.beginRedacting() }
            .buttonStyle(ClipButton())
    }

    /// Every tool by name, for anyone who doesn't know the icons yet.
    private var toolList: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
            ForEach(PolishTool.groups.joined().filter { $0 != .select && $0 != .crop }) { tool in ToolRow(tool: tool) { model.tool = tool } }
        }
    }

    private func title(_ k: Mark.Kind) -> String {
        switch k {
        case .rect: return "box"
        case .highlight: return "spotlight"
        case .marker: return "highlighter"
        case .loupe: return "magnifier"
        default: return k.rawValue
        }
    }


    private func colors(_ kind: Mark.Kind) -> some View {
        let current = model.selected?.color ?? model.ink.color(for: kind)
        return HStack(spacing: 4) {
            ForEach(kind == .marker ? Mark.markerColors : RGBA.palette, id: \.self) { c in
                Circle()
                    .fill(Color(nsColor: c.ns))
                    .frame(width: 18, height: 18)
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.15)))
                    .padding(2)
                    .overlay(Circle().strokeBorder(Color.primary, lineWidth: current == c ? 2 : 0))
                    .contentShape(Circle())
                    .onTapGesture { model.style("color", ink: { $0.use(c, for: kind) }, mark: { $0.color = c }) }
            }
            ColorWell(color: current, alpha: true) { c in model.style("color", ink: { $0.use(c, for: kind) }, mark: { $0.color = c }) }
                .frame(width: 22, height: 22)
                .help("Any color")
        }
    }
}

private struct ToolRow: View {
    let tool: PolishTool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: tool.symbol).font(.system(size: 12)).frame(width: 17)
                Text(tool.title).font(.read(12)).lineLimit(1).fixedSize()
                Spacer(minLength: 0)
                Text(tool.key.uppercased()).font(.fact(10)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7)
            .frame(height: 28)
            .background(Color.primary.opacity(hover ? 0.12 : 0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .accessibilityLabel(tool.title)
    }
}

/// A rainbow swatch that opens the system color panel, for any color beyond the presets. Shows the color once it's in use.
private struct ColorWell: View {
    let color: RGBA
    let alpha: Bool
    var on = false
    let changed: (RGBA) -> Void
    @State private var hover = false

    var body: some View {
        GeometryReader { g in
            let corner = g.size.width > g.size.height * 1.3 ? g.size.height * 0.24 : g.size.height / 2
            let shape = RoundedRectangle(cornerRadius: corner, style: .continuous), inner = g.size.height * 0.22
            ZStack {
                shape.fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                RoundedRectangle(cornerRadius: max(1, corner - inner * 0.6), style: .continuous).fill(Color(nsColor: color.ns)).padding(inner)
                    .overlay(RoundedRectangle(cornerRadius: max(1, corner - inner * 0.6), style: .continuous).strokeBorder(Color.white.opacity(0.9), lineWidth: 1.25).padding(inner))
            }
            .overlay(RoundedRectangle(cornerRadius: corner + 2.5, style: .continuous).strokeBorder(Color.primary, lineWidth: 2).padding(-3.5).opacity(on ? 1 : 0))
        }
        .animation(Motion.snappy, value: on)
        .brightness(hover ? 0.06 : 0)
        .onHover { hover = $0 }
        .contentShape(Rectangle())
        .onTapGesture { ColorPanelLink.shared.open(color, alpha: alpha, changed) }
        .accessibilityLabel("Any color")
        .accessibilityAddTraits(.isButton)
    }
}

/// Points the shared color panel at whichever swatch opened it last.
final class ColorPanelLink: NSObject {
    static let shared = ColorPanelLink()
    private var changed: ((RGBA) -> Void)?

    fileprivate func open(_ c: RGBA, alpha: Bool, _ f: @escaping (RGBA) -> Void) {
        let p = NSColorPanel.shared
        changed = nil
        p.showsAlpha = alpha
        p.color = c.ns
        p.isContinuous = true
        p.setTarget(self)
        p.setAction(#selector(picked))
        changed = f
        p.orderFront(nil)
    }

    @objc private func picked(_ p: NSColorPanel) { changed?(RGBA(p.color)) }

    /// When the editor that owns it closes.
    func detach() {
        changed = nil
        NSColorPanel.shared.setTarget(nil)
        NSColorPanel.shared.close()
    }
}

// MARK: Bottom bar

private struct PolishBottomBar: View {
    let model: PolishModel

    var body: some View {
        HStack(spacing: 12) {
            if model.pane == .redact { CoverSummary(model: model) } else { PresetStrip(model: model) }
            Divider().frame(height: 36)
            BottomActions(model: model)
        }.frame(height: model.pane == .redact ? 66 : 74)
    }
}

private struct CoverSummary: View {
    let model: PolishModel
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        let count = model.covers.count
        HStack(spacing: 14) {
            Image(systemName: count == 0 ? "viewfinder" : "eye.slash")
                .font(.system(size: 17)).foregroundStyle(look.quiet)
            VStack(alignment: .leading, spacing: 4) {
                Text(count == 0 ? "Choose what to hide" : count == 1 ? "1 area covered" : "\(count) areas covered").font(.label(14))
                Text(verbatim: "PNG  /  \(model.exportSize)").font(.fact(11)).foregroundStyle(look.quiet)
            }
            Spacer(minLength: 0)
        }.padding(.leading, 22).lineLimit(1)
    }
}

private struct PresetStrip: View {
    let model: PolishModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(model.presets) { p in
                    PresetChip(preset: p, image: model.thumbs[p.name], on: model.doc.style == p.style, model: model)
                }
                SaveLook(model: model)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        // More looks carry on past the edge.
        .mask(HStack(spacing: 0) { Color.black; LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 22) })
    }
}

private struct EffectsWarning: View {
    let model: PolishModel
    var body: some View {
        if model.doc.effectCount > 0 {
            Button { model.showPane(.redact) } label: {
                Label("Effects", systemImage: "exclamationmark.triangle").font(.label(12))
            }.buttonStyle(.plain).help("Blur or pixelation may leave details visible. Review covers.")
        }
    }
}

private struct BottomActions: View {
    let model: PolishModel

    var body: some View {
        HStack(spacing: 4) {
            EffectsWarning(model: model)
            IconButton(symbol: "text.viewfinder", help: "Copy text in the image  ⇧⌘C", disabled: model.busy != nil) { model.copyText() }
            DragOut(model: model)
            ShareButton(model: model).frame(width: 28, height: 28).help("Share")
        }
        Button { model.save() } label: { Text("Save") }.buttonStyle(ClipButton())
            .help("Save a copy  ⌘S")
            .controlSize(.large)
        Button { model.copy() } label: {
            Label(model.copied ? "Copied" : "Copy", systemImage: model.copied ? "checkmark" : "doc.on.doc")
                .frame(minWidth: 74)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(ClipButton(primary: true))
        .controlSize(.large)
        .help("Copy the image  ⌘C · Return copies and closes")
        .padding(.trailing, 14)
    }
}

/// The last tile of the strip: keeps the style that's on as a look of your own.
private struct SaveLook: View {
    let model: PolishModel
    @State private var naming = false
    @State private var name = ""
    @State private var hover = false

    var body: some View {
        Button { name = ""; naming = true } label: {
            VStack(spacing: 4) {
                Image(systemName: "plus").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                    .frame(width: 66, height: 40)
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(hover ? 0.5 : 0.24), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                Text("Save look").font(.read(10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 70)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Keep this style for other screenshots")
        .popover(isPresented: $naming, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Name this look").font(.label(13))
                TextField("My look", text: $name).frame(width: 200).onSubmit(save)
                HStack {
                    Spacer()
                    Button("Cancel") { naming = false }.buttonStyle(ClipButton())
                    Button("Save", action: save).buttonStyle(ClipButton(primary: true)).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(16)
        }
    }

    private func save() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        model.saveAsPreset(name)
        naming = false
    }
}

private struct PresetChip: View {
    let preset: PolishPreset
    let image: NSImage?
    let on: Bool
    let model: PolishModel
    @State private var hover = false

    private var removable: Bool { !PolishPreset.builtIn.contains { $0.name == preset.name } }

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.05))
                if let image { Image(nsImage: image).resizable().scaledToFit().padding(3) }
            }
            .frame(width: 66, height: 40)
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(on ? Color.primary : Color.primary.opacity(hover ? 0.45 : 0.13), lineWidth: on ? 2 : 1))
            Text(preset.name).font(on ? .label(10.5) : .read(10.5)).foregroundStyle(on ? .primary : .secondary).lineLimit(1)
        }
        .frame(width: 70)
        .animation(Motion.snappy, value: hover)
        .onHover { hover = $0 }
        .contentShape(Rectangle())
        .onTapGesture { model.apply(preset) }
        .contextMenu { if removable { Button("Remove Look", role: .destructive) { model.removePreset(preset) } } }
    }
}

/// A handle that drags the finished image out, into Slack, a browser or Finder.
private struct DragOut: View {
    let model: PolishModel
    @State private var hover = false

    var body: some View {
        Image(systemName: "hand.draw")
            .font(.system(size: 13))
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(hover ? 0.08 : 0)))
            .onHover { hover = $0 }
            .gesture(DragGesture(minimumDistance: 4).onChanged { _ in
                guard let event = NSApp.currentEvent, event.type == .leftMouseDragged,
                      let drag = model.dragExport() else { return }
                // Never use a source thumbnail for an edited (possibly redacted) export.
                AttachmentSession.shared.begin(drag, event: event, preview: AttachmentDrag.preview(nil))
            })
            .disabled(model.findingRedactions)
            .opacity(model.findingRedactions ? 0.45 : 1)
            .help(model.findingRedactions ? "Drag available after Find and Hide finishes" : "Drag the finished image anywhere")
    }
}

private struct ShareButton: NSViewRepresentable {
    let model: PolishModel

    final class Coordinator: NSObject {
        weak var model: PolishModel?
        init(_ m: PolishModel) { model = m }
        @objc func share(_ b: NSButton) {
            model?.share { [weak b] url in
                guard let b, b.window?.isVisible == true else { return }
                NSSharingServicePicker(items: [url]).show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Share")!,
                         target: context.coordinator, action: #selector(Coordinator.share))
        b.isBordered = false
        b.imageScaling = .scaleProportionallyDown
        b.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        return b
    }

    func updateNSView(_ b: NSButton, context: Context) { context.coordinator.model = model }
}
