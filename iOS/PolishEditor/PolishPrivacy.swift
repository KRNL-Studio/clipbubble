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
        try autoreleasepool { try Redactor.elements(in: preview, reuseScan: false) }
    }

    func sensitive(kinds: Set<Redactor.Kind>, faces: Bool) throws -> [CGRect] {
        try autoreleasepool {
            try Redactor.find(in: image(), kinds: kinds, faces: faces, reuseScan: false).map { $0.1 }
        }
    }

    func text(in doc: PolishDoc) throws -> String {
        if memoryLimited && !PolishActionMemory.allowsExport(doc, size: originalSize, retina: true) {
            throw Failure.tooLarge
        }
        // Read the finished image. Use fully opaque covers for OCR so it cannot copy hidden text.
        var covered = doc
        for index in covered.marks.indices where covered.marks[index].kind == .redact {
            covered.marks[index].redaction = .solid
            covered.marks[index].color = .black
        }
        return try autoreleasepool {
            guard let rendered = PolishRenderer.render(covered, source: try image(), reuseRedactions: false) else {
                throw Failure.unreadableImage
            }
            return Redactor.text(in: rendered)
        }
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
            tapTargets = found
        }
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
        doc.marks = doc.marks.filter { !removals.contains($0.id) } + rects.map { cover($0, auto: false) }
        selection = nil
        commit(before)
    }

    /// A successful re-scan replaces its previous automatic masks and preserves manual masks.
    @discardableResult
    func replaceAutoRedactions(_ rects: [CGRect]) -> Int {
        let before = doc
        let bounds = sourceBounds
        let fitted = rects.map { input.previewRect($0).intersection(bounds) }.filter { !$0.isEmpty }
        let automatic = fitted.map { cover($0, auto: true) }
        doc.marks = automatic + doc.marks.filter { !$0.auto }
        selection = nil
        commit(before)
        return fitted.filter { $0.intersects(doc.crop) }.count
    }

    func undoAutoRedactions() { replaceAutoRedactions([]) }

    func cover(_ rect: CGRect, auto: Bool) -> Mark {
        var mask = mark(.redact, at: rect.origin)
        mask.points.append(CGPoint(x: rect.maxX, y: rect.maxY))
        mask.auto = auto
        return mask
    }
}
