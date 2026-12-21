import ImageIO
import SwiftUI

/// The editor works in preview pixels. Preserve the oriented source dimensions for full-size export.
struct PolishInput {
    let url: URL
    let preview: CGImage
    let originalSize: CGSize

    var previewSize: CGSize { CGSize(width: preview.width, height: preview.height) }

    static func load(_ url: URL, maxSide: Int = 1600) -> PolishInput? {
        guard maxSide > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (info[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (info[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        let orientation = (info[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let rotated = (5...8).contains(orientation)
        var size = CGSize(width: rotated ? height : width, height: rotated ? width : height)
        // Decode straight to the preview size: the full image is never held in memory just to show it.
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide
        ] as CFDictionary), preview.width > 0, preview.height > 0 else { return nil }
        // The thumbnail is already upright. If its shape disagrees with the metadata, trust the pixels,
        // so marks drawn on the preview don't land on swapped axes at full size.
        let landscape = preview.width > preview.height, portrait = preview.height > preview.width
        if (landscape && size.height > size.width) || (portrait && size.width > size.height) {
            size = CGSize(width: size.height, height: size.width)
        }
        return PolishInput(url: url, preview: preview, originalSize: size)
    }

    /// The crop in original pixels: edges rounded to the nearest whole pixel, so the shape and aspect ratio carry
    /// over without growing a pixel on each side, then kept inside the image and at least one pixel wide and tall.
    func originalCrop(_ crop: CGRect) -> CGRect {
        let units = originalUnits, bounds = CGRect(origin: .zero, size: originalSize)
        guard crop.hasFiniteBounds, units.width.isFinite, units.height.isFinite,
              bounds.width >= 1, bounds.height >= 1 else { return bounds }
        let r = crop.standardized
        func edges(_ low: CGFloat, _ high: CGFloat, unit: CGFloat, limit: CGFloat) -> (CGFloat, CGFloat) {
            var a = min(max((low * unit).rounded(), 0), limit - 1)
            var b = min(max((high * unit).rounded(), 0), limit)
            if b - a < 1 {
                // A crop thinner than one original pixel, or outside the image: keep one pixel where it was.
                a = min(max((low * unit).rounded(.down), 0), limit - 1)
                b = a + 1
            }
            return (a, b)
        }
        let (x0, x1) = edges(r.minX, r.maxX, unit: units.width, limit: bounds.width)
        let (y0, y1) = edges(r.minY, r.maxY, unit: units.height, limit: bounds.height)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    func original(_ doc: PolishDoc) -> PolishDoc {
        let x = originalSize.width / previewSize.width, y = originalSize.height / previewSize.height
        let transform = CGAffineTransform(scaleX: x, y: y)
        let scale = sqrt(x * y)
        var full = doc
        full.crop = originalCrop(doc.crop)
        full.marks = doc.marks.map { mark in
            var result = mark
            result.points = mark.points.map { $0.applying(transform) }
            result.width *= scale
            // A magnifier's size is how much it enlarges, which is the same at any resolution.
            if mark.kind != .loupe { result.size *= scale }
            return result
        }
        return full
    }
}

enum PolishTool: String, CaseIterable, Identifiable {
    case select, crop, arrow, text, marker, loupe, box, ellipse, line, pen, step, redact, pick, highlight, measure

    var id: Self { self }
    var title: String {
        switch self {
        case .pick: "Tap to redact"
        case .redact: "Draw cover"
        case .highlight: "Spotlight"
        case .marker: "Highlighter"
        case .loupe: "Magnifier"
        default: rawValue.capitalized
        }
    }

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .crop: "crop"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .box: "rectangle"
        case .ellipse: "oval"
        case .pen: "scribble"
        case .marker: "highlighter"
        case .loupe: "plus.magnifyingglass"
        case .text: "textformat"
        case .step: "1.circle"
        case .redact: "eye.slash"
        case .pick: "hand.point.up.left.and.text"
        case .highlight: "light.max"
        case .measure: "ruler"
        }
    }

    var shortcut: String {
        switch self {
        case .select: "v"
        case .crop: "c"
        case .arrow: "a"
        case .line: "l"
        case .box: "r"
        case .ellipse: "o"
        case .pen: "p"
        case .marker: "k"
        case .loupe: "z"
        case .text: "t"
        case .step: "n"
        case .redact: "b"
        case .pick: "x"
        case .highlight: "h"
        case .measure: "m"
        }
    }

    var mark: Mark.Kind? {
        switch self {
        case .select, .crop, .pick: nil
        case .arrow: .arrow
        case .line: .line
        case .box: .rect
        case .ellipse: .ellipse
        case .pen: .pen
        case .marker: .marker
        case .loupe: .loupe
        case .text: .text
        case .step: .step
        case .redact: .redact
        case .highlight: .highlight
        case .measure: .measure
        }
    }
}

enum PolishCropAspect: String, CaseIterable, Identifiable {
    case free = "Free", wide = "16:9", classic = "4:3", square = "1:1", tall = "9:16"
    var id: Self { self }
    var ratio: CGFloat? {
        switch self {
        case .free: nil
        case .wide: 16.0 / 9
        case .classic: 4.0 / 3
        case .square: 1
        case .tall: 9.0 / 16
        }
    }

    func fit(in rect: CGRect) -> CGRect {
        guard let ratio else { return rect }
        let width = min(rect.width, rect.height * ratio)
        let height = width / ratio
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }
}

struct PolishInk: Codable, Equatable {
    var color = RGBA.palette[0]
    var width: CGFloat = 6
    var size: CGFloat = 32
    var fill: Mark.Fill = .stroke
    var pill = false
    var doubleHead = false
    // Optional, so what earlier versions saved still opens.
    private var redactionMode: Mark.Redaction?
    private var markerInk: RGBA?
    private var glass: CGFloat?

    var redaction: Mark.Redaction {
        get { redactionMode ?? .solid }
        set { redactionMode = newValue }
    }

    /// A highlighter is yellow until you say otherwise, whatever color the arrows are.
    var marker: RGBA {
        get { markerInk ?? Mark.markerColor }
        set { markerInk = newValue }
    }

    /// How much a magnifier enlarges.
    var zoom: CGFloat {
        get { glass ?? 2 }
        set { glass = newValue }
    }

    /// The color the next mark of a kind gets.
    func color(for kind: Mark.Kind?) -> RGBA {
        switch kind {
        case .marker: marker
        case .loupe: .white
        default: color
        }
    }

    /// Finite sizes in a generous range around what the editor offers, and color channels in 0...1.
    var sanitized: PolishInk {
        func clamp(_ value: CGFloat, _ range: ClosedRange<CGFloat>, _ fallback: CGFloat) -> CGFloat {
            value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
        }
        let defaults = PolishInk()
        var ink = self
        ink.width = clamp(width, 0.5...64, defaults.width)
        ink.size = clamp(size, 2...480, defaults.size)
        func clamp(_ c: RGBA) -> RGBA { RGBA(clamp(c.r, 0...1, 0), clamp(c.g, 0...1, 0), clamp(c.b, 0...1, 0), clamp(c.a, 0...1, 1)) }
        ink.color = clamp(color)
        ink.markerInk = markerInk.map(clamp)
        ink.glass = glass.map { clamp($0, Mark.zoom, 2) }
        return ink
    }
}

@MainActor
final class PolishSession: ObservableObject {
    struct TextRequest {
        let mark: Mark
        let existing: Bool
    }

    let input: PolishInput
    let preferences: PolishPreferences
    let vision: PolishVision
    @Published var doc: PolishDoc
    @Published var tool: PolishTool = .select
    @Published var selection: UUID?
    @Published var cropAspect: PolishCropAspect = .free
    @Published var textRequest: TextRequest?
    @Published var textDraft = ""
    @Published private(set) var ink: PolishInk
    @Published private(set) var savedPresets: [PolishPreset]
    @Published var retina: Bool { didSet { preferences.retina = retina } }
    @Published private(set) var history = DocHistory()
    @Published private(set) var sensitiveKinds: Set<Redactor.Kind>
    @Published var hideFaces: Bool { didSet { preferences.hideFaces = hideFaces } }
    @Published var findingTapTargets = false
    @Published var tapScanFailed = false
    @Published var scope = RedactScope.items {
        didSet { tapTargets = allTargets.map(scope.targets) }
    }
    var allTargets: [RedactElement]?
    @Published var tapTargets: [RedactElement]?
    var cancelInteraction: (() -> Void)?
    /// The document as it opened. Getting back to it, by undo or by hand, leaves nothing to lose.
    let baseline: PolishDoc
    /// The screenshot's own colors, for backgrounds that match it.
    let pictureColors: ColorSet

    init(input: PolishInput, preferences: PolishPreferences, memoryLimited: Bool = false, redactOnOpen: Bool = false) {
        self.input = input
        self.preferences = preferences
        vision = PolishVision(input: input, memoryLimited: memoryLimited)
        pictureColors = ColorSet(picture: input.preview)
        sensitiveKinds = preferences.sensitiveKinds
        hideFaces = preferences.hideFaces
        let initial = PolishDoc(source: input.url, size: input.previewSize, style: redactOnOpen ? .plain : preferences.lastStyle)
        doc = initial
        baseline = initial
        var savedInk = preferences.ink
        if !savedInk.redaction.isOpaque { savedInk.redaction = .solid }
        ink = savedInk
        savedPresets = preferences.savedPresets
        retina = preferences.retina
        if redactOnOpen { use(.pick) }
    }

    var sourceBounds: CGRect { CGRect(origin: .zero, size: input.previewSize) }

    /// Whether closing would lose work: the document differs from how it opened and from what was last exported.
    /// Compares documents rather than history depth, so undoing to the start, or a history trimmed at its limit,
    /// reads correctly.
    func hasUnsavedEdits(exported: PolishDoc?) -> Bool {
        doc != baseline && doc != exported
    }
    var selected: Mark? { doc.marks.first { $0.id == selection } }
    /// One stroke-width unit in preview pixels, so defaults read similarly on different image sizes.
    var inkUnit: CGFloat { max(1, CGFloat(max(input.preview.width, input.preview.height)) / 900) }

    func use(_ tool: PolishTool) {
        cancelInteraction?()
        self.tool = tool
        selection = nil
        // A highlighter fits the lines of text it's dragged along.
        if tool == .pick || tool == .marker { loadTapTargets() }
    }

    func mark(_ kind: Mark.Kind, at point: CGPoint) -> Mark {
        var mark = Mark(kind, [point])
        mark.color = ink.color(for: kind)
        mark.width = ink.width * inkUnit
        mark.size = ink.size * inkUnit
        mark.fill = ink.fill
        mark.pill = ink.pill
        mark.doubleHead = ink.doubleHead
        switch kind {
        case .step: mark.number = doc.nextStep
        case .redact:
            mark.redaction = ink.redaction
            mark.color = Mark.inkColor
        case .measure:
            mark.width = 2 * inkUnit
            mark.size = 22 * inkUnit
        case .loupe: mark.size = ink.zoom
        default: break
        }
        return mark
    }

    /// Temporarily applied during a gesture. Call commit once on lift.
    func replace(_ mark: Mark) {
        if let index = doc.marks.firstIndex(where: { $0.id == mark.id }) { doc.marks[index] = mark }
    }

    func add(_ mark: Mark) {
        let before = doc
        doc.marks.append(mark)
        commit(before)
    }

    func commit(_ before: PolishDoc) {
        guard before != doc else { return }
        history.record(before)
        if before.style != doc.style { preferences.lastStyle = doc.style }
    }

    func undo() {
        cancelInteraction?()
        guard let before = history.undo(doc) else { return }
        restore(before)
    }

    func redo() {
        cancelInteraction?()
        guard let after = history.redo(doc) else { return }
        restore(after)
    }

    private func restore(_ snapshot: PolishDoc) {
        if snapshot.style != doc.style { preferences.lastStyle = snapshot.style }
        doc = snapshot
        if let ratio = cropAspect.ratio, abs(snapshot.crop.width - snapshot.crop.height * ratio) > 1 {
            cropAspect = .free
        }
        selection = nil
    }

    func deleteSelection() {
        cancelInteraction?()
        guard let mark = selected else { return }
        let before = doc
        doc.marks.removeAll { $0.id == mark.id }
        if mark.kind == .step {
            for index in doc.marks.indices where doc.marks[index].kind == .step && doc.marks[index].number > mark.number {
                doc.marks[index].number -= 1
            }
        }
        selection = nil
        commit(before)
    }

    func setInk<Value>(_ value: Value, _ key: WritableKeyPath<PolishInk, Value>,
                       on markKey: WritableKeyPath<Mark, Value>, markValue: Value? = nil,
                       commitChange: Bool = true, applyToSelection: Bool = true) {
        ink[keyPath: key] = value
        preferences.ink = ink
        guard applyToSelection, tool == .select, var mark = selected else { return }
        let before = doc
        mark[keyPath: markKey] = markValue ?? value
        replace(mark)
        if commitChange { commit(before) }
    }

    /// A new color for the selected mark, or for what the tool draws next.
    func setColor(_ color: RGBA, commit change: Bool = true) {
        switch tool == .select ? selected?.kind : tool.mark {
        case .marker: setInk(color, \.marker, on: \.color, commitChange: change)
        case .redact, .loupe:
            // Covers start as ink and magnifiers white, whatever the last one was changed to.
            guard tool == .select, var mark = selected else { return }
            let before = doc
            mark.color = color
            replace(mark)
            if change { commit(before) }
        default: setInk(color, \.color, on: \.color, commitChange: change)
        }
    }

    /// A tap is enough for a magnifier: one lands on what was tapped, at a size that's easy to see.
    func magnifier(_ mark: Mark, around point: CGPoint) -> Mark {
        var glass = mark
        let r = min(inkUnit * 110, min(doc.crop.width, doc.crop.height) * 0.3)
        glass.points = [CGPoint(x: point.x - r, y: point.y - r), CGPoint(x: point.x + r, y: point.y + r)]
        return glass
    }

    func setSensitiveKind(_ kind: Redactor.Kind, enabled: Bool) {
        if enabled { sensitiveKinds.insert(kind) } else { sensitiveKinds.remove(kind) }
        preferences.sensitiveKinds = sensitiveKinds
    }

    func applyStyle<Value>(_ key: WritableKeyPath<PolishStyle, Value>, _ value: Value, commit change: Bool = true) {
        let before = doc
        doc.style[keyPath: key] = value
        if change { commit(before) }
    }

    // MARK: Background

    /// The colors in use, or the ones a painted background would get.
    var tint: Backdrop.Tint { doc.style.tint ?? lastTint }
    private var lastTint = Backdrop.Tint.picture

    private func setBackground(_ background: PolishStyle.Background, commit change: Bool = true) {
        let before = doc
        lastTint = tint
        doc.style.use(background)
        if change { commit(before) }
    }

    func choose(_ ground: PolishStyle.Ground) {
        guard ground != doc.style.ground else { return }
        switch ground {
        case .none: setBackground(.none)
        case .scene(let kind): setBackground(.scene(Backdrop(kind, tint)))
        case .blurred: setBackground(.blurred)
        case .photo: break
        }
    }

    func choose(_ tint: Backdrop.Tint, commit change: Bool = true) {
        setBackground(doc.style.tinted(tint), commit: change)
        lastTint = tint
    }

    /// The same background, arranged differently.
    func shuffle() {
        guard let next = doc.style.shuffled else { return }
        applyStyle(\.background, next)
    }

    func applyPreset(_ preset: PolishPreset) {
        let before = doc
        doc.style = preset.style
        commit(before)
    }

    func savePreset(named rawName: String) {
        guard let name = PolishPreferences.presetName(rawName) else { return }
        savedPresets.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        savedPresets.append(PolishPreset(name: name, style: doc.style.sanitized))
        preferences.savedPresets = savedPresets
        savedPresets = preferences.savedPresets
    }

    func removePreset(_ preset: PolishPreset) {
        savedPresets.removeAll { $0.name.caseInsensitiveCompare(preset.name) == .orderedSame }
        preferences.savedPresets = savedPresets
    }

    func setAspect(_ aspect: PolishCropAspect) {
        cropAspect = aspect
        guard let ratio = aspect.ratio else { return }
        let before = doc
        let current = doc.crop, bounds = sourceBounds
        let width = min(max(current.width, current.height * ratio), bounds.width, bounds.height * ratio)
        let height = width / ratio
        let x = min(max(current.midX - width / 2, bounds.minX), bounds.maxX - width)
        let y = min(max(current.midY - height / 2, bounds.minY), bounds.maxY - height)
        doc.crop = CGRect(x: x, y: y, width: width, height: height)
        commit(before)
    }

    func resetCrop() {
        let before = doc
        doc.crop = cropAspect.fit(in: sourceBounds)
        commit(before)
    }

    func requestText(_ mark: Mark, existing: Bool) {
        textDraft = mark.text
        textRequest = TextRequest(mark: mark, existing: existing)
    }

    func applyText() {
        defer { textRequest = nil }
        guard let request = textRequest else { return }
        let empty = textDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard request.existing else {
            guard !empty else { return }
            var mark = request.mark
            mark.text = textDraft
            add(mark)
            return
        }
        // Edit the mark as it is now, so a move or recolor since the request isn't undone.
        guard let index = doc.marks.firstIndex(where: { $0.id == request.mark.id }) else { return }
        let before = doc
        if empty {
            // Clearing a note removes it, as on the Mac.
            doc.marks.remove(at: index)
            if selection == request.mark.id { selection = nil }
        } else {
            doc.marks[index].text = textDraft
        }
        commit(before)
    }
}
