import CoreGraphics
import Foundation

/// Runs scans away from the UI and releases full-size images when each scan finishes.
actor PolishVision {
    enum Failure: Error { case unreadableImage, tooLarge }

    private let url: URL
    private let preview: CGImage
    private let originalSize: CGSize
    private let memoryLimited: Bool

    init(input: PolishInput, memoryLimited: Bool = false) {
        url = input.url
        preview = input.preview
        originalSize = input.originalSize
        self.memoryLimited = memoryLimited
    }

    private func image() throws -> CGImage {
        if memoryLimited && !PolishActionMemory.allowsScan(size: originalSize) { throw Failure.tooLarge }
        guard let image = PolishRenderer.load(url) else { throw Failure.unreadableImage }
        return image
    }

    func elements() throws -> [RedactElement] {
        try Task.checkCancellation()
        return try autoreleasepool { try Redactor.elements(in: preview, reuseScan: false) }
    }

    func sensitive(kinds: Set<Redactor.Kind>, faces: Bool) throws -> [CGRect] {
        guard !kinds.isEmpty || faces else { return [] }
        try Task.checkCancellation()
        return try autoreleasepool {
            try Redactor.find(in: image(), kinds: kinds, faces: faces, reuseScan: false).map { $0.1 }
        }
    }

    func text(in doc: PolishDoc) throws -> String {
        let readable = PolishVision.readable(doc)
        if memoryLimited && !PolishActionMemory.allowsExport(readable, size: originalSize, retina: true) {
            throw Failure.tooLarge
        }
        try Task.checkCancellation()
        return try autoreleasepool {
            guard let rendered = PolishRenderer.render(readable, source: try image(), reuseRedactions: false) else {
                throw Failure.unreadableImage
            }
            return Redactor.text(in: rendered)
        }
    }

    /// What Copy Text reads: the cropped image and its marks at full size, with every cover made fully opaque so
    /// OCR can't read text back through a blur, and none of the style around it. A background or frame is only
    /// more pixels to hold and scan, and a fixed output size (an X post) would shrink the text before it's read.
    static func readable(_ doc: PolishDoc) -> PolishDoc {
        doc.forTextRecognition
    }
}

extension PolishVision {
    /// The boxes worth covering: none already inside `existing`, none inside another box,
    /// and exact repeats kept once. Order is preserved.
    static func distinctCovers(_ rects: [CGRect], existing: [CGRect] = []) -> [CGRect] {
        // Covers are drawn on whole pixels, so compare them that way.
        func contains(_ outer: CGRect, _ inner: CGRect) -> Bool { outer.integral.contains(inner.integral) }
        var out: [CGRect] = []
        for (i, r) in rects.enumerated() {
            if existing.contains(where: { contains($0, r) }) { continue }
            // Inside a larger box, or a repeat of one listed earlier.
            let covered = rects.enumerated().contains { j, other in
                j != i && contains(other, r) && (!contains(r, other) || j < i)
            }
            if !covered { out.append(r) }
        }
        return out
    }
}

extension PolishInput {
    var originalUnits: CGSize {
        CGSize(width: originalSize.width / previewSize.width, height: originalSize.height / previewSize.height)
    }

    func previewRect(_ original: CGRect) -> CGRect {
        original.applying(CGAffineTransform(scaleX: 1 / originalUnits.width, y: 1 / originalUnits.height))
    }
}

extension PolishSession {
    func loadTapTargets() {
        guard tapTargets == nil, !findingTapTargets else { return }
        findingTapTargets = true
        tapScanFailed = false
        Task { [weak self, vision] in
            let found = try? await vision.elements()
            guard let self else { return }
            findingTapTargets = false
            guard let found else {
                tapScanFailed = true
                return
            }
            allTargets = found
            tapTargets = scope.targets(in: found)
        }
    }

    /// What a highlighter dragged from `start` to `end` marks, fitted to the line of text it follows.
    func swipe(from start: CGPoint, to end: CGPoint) -> [CGPoint] {
        RedactPick.swipe(from: start, to: end, elements: allTargets ?? [], height: 16 * inkUnit, in: doc.crop)
    }

    private var covers: [RedactCover] {
        doc.marks.filter { $0.kind == .redact }.map { RedactCover(id: $0.id, rect: $0.rect) }
    }

    func tapTarget(at point: CGPoint, word: Bool, slop: CGFloat) -> RedactPick.Hit? {
        guard let tapTargets else { return nil }
        let current = covers
        return RedactPick.hit(at: point, elements: tapTargets, covers: current, word: word, bounds: sourceBounds)
            ?? RedactPick.hit(at: point, elements: tapTargets, covers: current, word: word, bounds: sourceBounds, slop: slop)
    }

    func tapTargets(in band: CGRect, words: Bool) -> [CGRect] {
        guard let tapTargets else { return [] }
        return RedactPick.touched(by: band, elements: tapTargets, covers: covers, word: words, bounds: sourceBounds)
    }

    func applyTapTarget(_ hit: RedactPick.Hit) {
        if hit.covering {
            updateCovers(adding: [hit.rect], removing: hit.redundant)
        } else {
            updateCovers(adding: [], removing: hit.uncover)
        }
    }

    func applyTapTargets(_ rects: [CGRect]) {
        updateCovers(adding: rects, removing: RedactPick.redundant(covers, under: rects))
    }

    private func updateCovers(adding rects: [CGRect], removing ids: [UUID]) {
        guard !rects.isEmpty || !ids.isEmpty else { return }
        let before = doc, removals = Set(ids)
        let keepOpaque = !rects.isEmpty && !ink.redaction.isOpaque
        doc.marks = doc.marks.filter { !removals.contains($0.id) || (keepOpaque && $0.redaction.isOpaque) }
            + rects.map { cover($0, auto: false) }
        selection = nil
        commit(before)
    }

    /// A successful re-scan replaces its previous automatic masks and preserves manual masks.
    /// Returns how many of the found items are in the crop.
    @discardableResult
    func replaceAutoRedactions(_ rects: [CGRect]) -> Int {
        let before = doc
        let bounds = sourceBounds
        let fitted = rects.map { input.previewRect($0).intersection(bounds) }.filter { !$0.isNull && !$0.isEmpty }
        // One cover per place: skip a box inside another found box, or inside a cover you drew yourself.
        let manual = doc.marks.filter { $0.kind == .redact && !$0.auto && $0.redaction.isOpaque }.map(\.rect)
        let needed = PolishVision.distinctCovers(fitted, existing: manual)
        let automatic = needed.map { cover($0, auto: true) }
        doc.marks = automatic + doc.marks.filter { !$0.auto }
        selection = nil
        commit(before)
        return fitted.filter { $0.intersects(doc.crop) }.count
    }

    func useInkForEffects() {
        guard doc.effectCount > 0 else { return }
        let before = doc
        doc.replaceEffectsWithInk()
        setInk(.solid, \.redaction, on: \.redaction, applyToSelection: false)
        commit(before)
    }

    func undoAutoRedactions() { replaceAutoRedactions([]) }

    func cover(_ rect: CGRect, auto: Bool) -> Mark {
        var mask = mark(.redact, at: rect.origin)
        mask.points.append(CGPoint(x: rect.maxX, y: rect.maxY))
        if auto && !mask.redaction.isOpaque { mask.redaction = .solid }
        mask.auto = auto
        return mask
    }
}
