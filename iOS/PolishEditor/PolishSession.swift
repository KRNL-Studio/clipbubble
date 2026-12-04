import ImageIO
import SwiftUI

/// The editor works in preview pixels. Preserve the oriented source dimensions for full-size export.
struct PolishInput {
    let url: URL
    let preview: CGImage
    let originalSize: CGSize

    var previewSize: CGSize { CGSize(width: preview.width, height: preview.height) }

    static func load(_ url: URL, maxSide: Int = 1600) -> PolishInput? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let size = CGSize(width: rotated ? height : width, height: rotated ? width : height)
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide
        ] as CFDictionary) else { return nil }
        return PolishInput(url: url, preview: preview, originalSize: size)
    }

    func original(_ doc: PolishDoc) -> PolishDoc {
        let x = originalSize.width / previewSize.width, y = originalSize.height / previewSize.height
        let transform = CGAffineTransform(scaleX: x, y: y)
        let scale = sqrt(x * y)
        var full = doc
        full.crop = doc.crop.applying(transform).integral.intersection(CGRect(origin: .zero, size: originalSize))
        full.marks = doc.marks.map { mark in
            var result = mark
            result.points = mark.points.map { $0.applying(transform) }
            result.width *= scale
            result.size *= scale
            return result
        }
        return full
    }
}

enum PolishTool: String, CaseIterable, Identifiable {
    case select, crop, arrow, line, box, ellipse, pen, text, step

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .crop: "crop"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .box: "rectangle"
        case .ellipse: "oval"
        case .pen: "scribble"
        case .text: "textformat"
        case .step: "1.circle"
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
        case .text: "t"
        case .step: "n"
        }
    }

    var mark: Mark.Kind? {
        switch self {
        case .select, .crop: nil
        case .arrow: .arrow
        case .line: .line
        case .box: .rect
        case .ellipse: .ellipse
        case .pen: .pen
        case .text: .text
        case .step: .step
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


}

@MainActor
final class PolishSession: ObservableObject {
    struct TextRequest {
        let mark: Mark
        let existing: Bool
    }

    let input: PolishInput
    let preferences: PolishPreferences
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
    var cancelInteraction: (() -> Void)?

    init(input: PolishInput, preferences: PolishPreferences = .shared) {
        self.input = input
        self.preferences = preferences
        doc = PolishDoc(source: input.url, size: input.previewSize, style: preferences.lastStyle)
        ink = preferences.ink
        savedPresets = preferences.savedPresets
        retina = preferences.retina
    }

    var sourceBounds: CGRect { CGRect(origin: .zero, size: input.previewSize) }
    var selected: Mark? { doc.marks.first { $0.id == selection } }
    /// One stroke-width unit in preview pixels, so defaults read similarly on different image sizes.
    var inkUnit: CGFloat { max(1, CGFloat(max(input.preview.width, input.preview.height)) / 900) }

    func use(_ tool: PolishTool) {
        cancelInteraction?()
        self.tool = tool
        selection = nil
    }

    func mark(_ kind: Mark.Kind, at point: CGPoint) -> Mark {
        var mark = Mark(kind, [point])
        mark.color = ink.color
        mark.width = ink.width * inkUnit
        mark.size = ink.size * inkUnit
        mark.fill = ink.fill
        mark.pill = ink.pill
        mark.doubleHead = ink.doubleHead
        if kind == .step { mark.number = doc.nextStep }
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
                       on markKey: WritableKeyPath<Mark, Value>, markValue: Value? = nil, commitChange: Bool = true) {
        ink[keyPath: key] = value
        preferences.ink = ink
        guard tool == .select, var mark = selected else { return }
        let before = doc
        mark[keyPath: markKey] = markValue ?? value
        replace(mark)
        if commitChange { commit(before) }
    }

    func applyStyle<Value>(_ key: WritableKeyPath<PolishStyle, Value>, _ value: Value, commit change: Bool = true) {
        let before = doc
        doc.style[keyPath: key] = value
        if change { commit(before) }
    }

    func applyPreset(_ preset: PolishPreset) {
        let before = doc
        doc.style = preset.style
        commit(before)
    }

    func savePreset(named rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !PolishPreset.builtIn.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return }
        savedPresets.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        savedPresets.append(PolishPreset(name: name, style: doc.style))
        preferences.savedPresets = savedPresets
    }

    func removePreset(_ preset: PolishPreset) {
        savedPresets.removeAll { $0.id == preset.id }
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
        var mark = request.mark
        guard !textDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        mark.text = textDraft
        if request.existing {
            let before = doc
            replace(mark)
            commit(before)
        } else {
            add(mark)
        }
    }
}
