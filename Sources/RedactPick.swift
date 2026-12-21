import CoreGraphics
import Foundation

// Click to redact: what's under the pointer, and what a click or drag covers or uncovers.
// Everything here is plain geometry in source pixels (origin top left), so it's tested without Vision.

/// Something on a screenshot that one click can cover: a line of text with its words, a face, or a picture.
struct RedactElement: Equatable {
    enum Kind: String { case text, face, image }
    var kind: Kind
    var rect: CGRect
    /// Each word's box, for a line of text.
    var words: [CGRect] = []

    var area: CGFloat { rect.width * rect.height }
}

/// Explicit modes make word and picture selection discoverable without modifier keys.
enum RedactScope: String, CaseIterable {
    case items = "Items", words = "Words", images = "Images"

    func targets(in elements: [RedactElement]) -> [RedactElement] {
        switch self {
        case .items: return elements
        case .words:
            return elements.filter { $0.kind == .text }.flatMap { line in
                (line.words.isEmpty ? [line.rect] : line.words).map { RedactElement(kind: .text, rect: $0) }
            }
        case .images: return elements.filter { $0.kind != .text }
        }
    }
}

/// A redaction already on the screenshot.
struct RedactCover: Equatable {
    var id: UUID
    var rect: CGRect
}

enum RedactPick {
    // MARK: Highlighter

    /// The corners of what a highlighter dragged from `start` to `end` marks. A swipe that keeps to one line of
    /// text is as tall as that line, stops where its words do, and catches on the edges of words close by.
    /// Anywhere else it's at least `height` tall, so a level swipe is a band and not a hairline, and a taller
    /// drag is the box it draws.
    static func swipe(from start: CGPoint, to end: CGPoint, elements: [RedactElement], height: CGFloat, in bounds: CGRect) -> [CGPoint] {
        func aside(_ r: CGRect) -> CGFloat { distance(start.x, r) }
        let crossed = elements.filter { e in
            // A finger or pointer rides a little above or below the words.
            let slack = e.rect.height * 0.35, reach = (e.rect.minY - slack)...(e.rect.maxY + slack)
            return e.kind == .text && reach.contains(start.y) && reach.contains(end.y)
                && max(start.x, end.x) > e.rect.minX && min(start.x, end.x) < e.rect.maxX
        }
        // With columns side by side, the one the swipe began in. With lines close together, the nearest.
        let line = crossed.min { a, b in
            let l = aside(a.rect), r = aside(b.rect)
            return l == r ? abs(a.rect.midY - start.y) < abs(b.rect.midY - start.y) : l < r
        }?.rect
        var left = min(start.x, end.x), right = max(start.x, end.x), top = min(start.y, end.y), bottom = max(start.y, end.y)
        if let line {
            // A row's label and its value are found as two lines, and a swipe across both marks both.
            let row = crossed.filter { abs($0.rect.midY - line.midY) < line.height / 2 }
            let words = row.flatMap { $0.words.isEmpty ? [$0.rect] : $0.words }, pad = line.height * 0.1
            func caught(_ x: CGFloat, _ edges: [CGFloat]) -> CGFloat? {
                // Within about a letter's width.
                edges.filter { abs($0 - x) < line.height * 0.6 }.min { abs($0 - x) < abs($1 - x) }
            }
            let first = (words.map(\.minX).min() ?? left) - pad, last = (words.map(\.maxX).max() ?? right) + pad
            let from = caught(left, words.map(\.minX)).map { $0 - pad } ?? max(left, first)
            let to = caught(right, words.map(\.maxX)).map { $0 + pad } ?? min(right, last)
            if from < to { (left, right) = (from, to) }
            (top, bottom) = (line.minY - pad, line.maxY + pad)
        } else if bottom - top < height {
            let half = min(height, bounds.height) / 2, middle = min(max((top + bottom) / 2, bounds.minY + half), bounds.maxY - half)
            (top, bottom) = (middle - half, middle + half)
        }
        let marked = CGRect(x: left, y: top, width: right - left, height: bottom - top).intersection(bounds)
        return marked.isNull ? [start, start] : [marked.origin, CGPoint(x: marked.maxX, y: marked.maxY)]
    }

    // MARK: Padding

    /// How far a cover reaches past what it hides, so the edges of letters don't peek out.
    static func padding(for r: CGRect, _ kind: RedactElement.Kind) -> CGSize {
        switch kind {
        case .text: return CGSize(width: max(2, r.height * 0.14), height: max(2, r.height * 0.2))
        case .face: return CGSize(width: r.width * 0.15, height: r.height * 0.2)
        case .image: return CGSize(width: 2, height: 2)
        }
    }

    /// The box to cover for `r`: padded, kept inside the image, on whole pixels.
    static func cover(_ r: CGRect, _ kind: RedactElement.Kind, in bounds: CGRect) -> CGRect {
        let pad = padding(for: r, kind)
        let padded = r.insetBy(dx: -pad.width, dy: -pad.height).integral.intersection(bounds)
        return padded.isNull ? .zero : padded
    }

    // MARK: Hit testing

    /// The smallest element under `p`, so a line inside a picture wins over the picture.
    static func element(at p: CGPoint, in elements: [RedactElement], slop: CGFloat = 0) -> Int? {
        elements.indices
            .filter { elements[$0].rect.insetBy(dx: -slop, dy: -slop).contains(p) }
            .min { elements[$0].area < elements[$1].area }
    }

    /// The word under `p` in a line, or the nearest one when the pointer is in a gap between words.
    static func word(at p: CGPoint, in e: RedactElement) -> CGRect? {
        guard e.kind == .text else { return nil }
        guard !e.words.isEmpty else { return e.rect }
        if let w = e.words.first(where: { $0.minX <= p.x && p.x <= $0.maxX }) { return w }
        return e.words.min { distance(p.x, $0) < distance(p.x, $1) }
    }

    private static func distance(_ x: CGFloat, _ r: CGRect) -> CGFloat { x < r.minX ? r.minX - x : max(0, x - r.maxX) }

    /// What `target` would be covered with, given the element it's part of.
    private static func target(_ e: RedactElement, word: Bool, at p: CGPoint) -> CGRect {
        word ? self.word(at: p, in: e) ?? e.rect : e.rect
    }

    /// The area a cover fits within to count as covering `e`. A cover made from it, or from one of its
    /// words, or one auto-redact placed on part of it, all fit; a big hand-drawn box doesn't.
    private static func fits(_ cover: CGRect, _ e: RedactElement, in bounds: CGRect) -> Bool {
        let c = self.cover(e.rect, e.kind, in: bounds)
        let slack = max(2, min(e.rect.width, e.rect.height) * 0.25)
        return c.insetBy(dx: -slack, dy: -slack).contains(cover)
    }

    /// What a click at `p` would do, for the hover highlight and the click itself.
    struct Hit: Equatable {
        /// The box to highlight: the new cover, or the covers coming off.
        var rect: CGRect
        /// Covers this click removes. Empty when it adds `rect`.
        var uncover: [UUID] = []
        /// Covers made redundant by the new one, swept up with it.
        var redundant: [UUID] = []
        var covering: Bool { uncover.isEmpty }
    }

    /// What a click at `p` does: uncover a cover that fits an element, or cover the line (or word, or face, or picture).
    /// Nil over nothing detectable, or under a larger hand-drawn cover.
    static func hit(at p: CGPoint, elements: [RedactElement], covers: [RedactCover], word: Bool,
                    bounds: CGRect, slop: CGFloat = 0) -> Hit? {
        let under = covers.filter { $0.rect.contains(p) }
        // Padding makes neighbours overlap a little; the one whose middle is nearest is the one meant.
        if let c = under.filter({ c in elements.contains { fits(c.rect, $0, in: bounds) } })
            .min(by: { hypot($0.rect.midX - p.x, $0.rect.midY - p.y) < hypot($1.rect.midX - p.x, $1.rect.midY - p.y) }) {
            return Hit(rect: c.rect, uncover: [c.id])
        }
        guard under.isEmpty, let i = element(at: p, in: elements, slop: slop) else { return nil }
        let e = elements[i]
        let r = cover(target(e, word: word, at: p), e.kind, in: bounds)
        guard !r.isEmpty else { return nil }
        return Hit(rect: r, redundant: covers.filter { r.contains($0.rect) }.map(\.id))
    }

    /// Covers for everything a drag across `band` touches: whole lines, or single words with ⌥.
    /// Leaves out what's already covered.
    static func touched(by band: CGRect, elements: [RedactElement], covers: [RedactCover], word: Bool,
                        bounds: CGRect) -> [CGRect] {
        var out: [CGRect] = []
        for e in elements where e.rect.intersects(band) {
            let parts = word && e.kind == .text && !e.words.isEmpty ? e.words.filter { $0.intersects(band) } : [e.rect]
            for part in parts {
                let r = cover(part, e.kind, in: bounds)
                guard !r.isEmpty, !out.contains(where: { $0.contains(r) }) else { continue }
                // Something already hiding all of it needs no second cover.
                guard !covers.contains(where: { $0.rect.insetBy(dx: -1, dy: -1).contains(r) }) else { continue }
                out.removeAll { r.contains($0) }
                out.append(r)
            }
        }
        return out
    }

    /// Covers that new ones make redundant: entirely inside one of them.
    static func redundant(_ covers: [RedactCover], under added: [CGRect]) -> [UUID] {
        covers.filter { c in added.contains { $0.contains(c.rect) } }.map(\.id)
    }

    // MARK: Cleaning up what Vision found

    /// Words split on white space, so an email or a key stays one word.
    static func wordRanges(_ s: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var start: String.Index?
        for i in s.indices {
            if s[i].isWhitespace {
                if let st = start { out.append(st..<i); start = nil }
            } else if start == nil { start = i }
        }
        if let st = start { out.append(st..<s.endIndex) }
        return out
    }

    /// A word's box worked out from its share of the line's characters, for when Vision can't say.
    static func estimate(_ range: Range<String.Index>, in s: String, line: CGRect) -> CGRect {
        let n = CGFloat(max(1, s.count))
        let a = CGFloat(s.distance(from: s.startIndex, to: range.lowerBound)), b = CGFloat(s.distance(from: s.startIndex, to: range.upperBound))
        return CGRect(x: line.minX + line.width * a / n, y: line.minY, width: line.width * (b - a) / n, height: line.height)
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull, !i.isEmpty else { return 0 }
        let inter = i.width * i.height
        return inter / (a.width * a.height + b.width * b.height - inter)
    }

    /// The elements worth offering: inside the image, no duplicates, and no boxes so big they'd cover the whole screenshot.
    /// Pictures that turn out to be mostly text, flat, or a group of other pictures are left to what's inside them.
    /// `islands` are tight boxes from the detail map; `pictures` are looser ones from Vision, which only fill in what the islands missed.
    static func clean(lines: [RedactElement], faces: [CGRect], islands: [CGRect] = [], pictures: [CGRect], size: CGSize,
                      detail: DetailMap? = nil) -> [RedactElement] {
        let bounds = CGRect(origin: .zero, size: size), imageArea = size.width * size.height
        func clamp(_ r: CGRect) -> CGRect? {
            let c = r.intersection(bounds)
            return c.isNull || c.width < 3 || c.height < 3 ? nil : c
        }
        var out: [RedactElement] = []
        for var line in lines {
            guard let r = clamp(line.rect), !out.contains(where: { overlap($0.rect, r) > 0.8 }) else { continue }
            line.rect = r
            line.words = line.words.compactMap(clamp)
            out.append(line)
        }
        let text = out
        func tooBig(_ r: CGRect) -> Bool { r.width * r.height > imageArea * 0.3 || r.width > size.width * 0.9 || r.height > size.height * 0.9 }
        for f in faces {
            guard let r = clamp(f), !tooBig(r), !out.contains(where: { $0.kind == .face && overlap($0.rect, r) > 0.5 }) else { continue }
            out.append(RedactElement(kind: .face, rect: r))
        }
        let tight = islands.compactMap(clamp), loose = pictures.compactMap(clamp), candidates = tight + loose
        for (i, r) in candidates.enumerated() {
            guard !tooBig(r), min(r.width, r.height) >= 8, max(r.width, r.height) <= min(r.width, r.height) * 5 else { continue }
            // The same picture twice, or a loose box around one already offered.
            guard !out.contains(where: { k in
                k.kind != .text && (overlap(k.rect, r) > 0.6 || (r.insetBy(dx: -2, dy: -2).contains(k.rect) && k.area >= r.width * r.height * 0.4))
            }) else { continue }
            // A loose box around a row of icons or avatars: each one is offered on its own instead.
            if i >= tight.count, candidates.filter({ $0 != r && r.insetBy(dx: -2, dy: -2).contains($0) }).count >= 2 { continue }
            // A card or panel of text, or a button that's mostly label: its lines already cover it.
            // Vision sometimes cuts a loose salient box through a headline. A partial
            // label with lots of flat space around it is a bad target for a single click.
            if i >= tight.count, text.contains(where: { line in
                let part = line.rect.intersection(r)
                return !part.isEmpty && part.width >= r.width * 0.6 && part.height >= line.rect.height * 0.7
                    && part.height >= r.height * 0.18 && !r.insetBy(dx: -2, dy: -2).contains(line.rect)
            }) { continue }
            let inside = text.filter { r.insetBy(dx: -2, dy: -2).contains($0.rect) }
            guard inside.count < 2, !inside.contains(where: { $0.area > r.width * r.height * 0.2 }) else { continue }
            let textArea = text.reduce(CGFloat(0)) { sum, t in
                let i = t.rect.intersection(r)
                return i.isNull ? sum : sum + i.width * i.height
            }
            guard textArea < r.width * r.height * 0.5 else { continue }
            // Nothing inside: an empty panel or a gap, not a picture. A smooth photo has few edges but still varies.
            if let detail, detail.density(in: r) < 0.05, detail.spread(in: r) < 8 { continue }
            out.append(RedactElement(kind: .image, rect: r))
        }
        return out
    }
}

/// Where a screenshot has detail: edges between colors, sampled on a coarse grid.
/// Icons, avatars and photos are islands of detail on flat backgrounds, so the islands are the pictures.
struct DetailMap {
    let width: Int, height: Int
    /// Source pixels per cell.
    let cell: CGFloat
    private(set) var busy: [Bool]
    private let gray: [UInt8]

    /// From a grayscale copy of the screenshot, `cell` source pixels to each byte.
    init(gray: [UInt8], width: Int, height: Int, cell: CGFloat, threshold: Int = 20) {
        self.width = width
        self.height = height
        self.cell = cell
        self.gray = gray
        var busy = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let v = Int(gray[y * width + x])
                let right = x + 1 < width ? abs(Int(gray[y * width + x + 1]) - v) : 0
                let down = y + 1 < height ? abs(Int(gray[(y + 1) * width + x]) - v) : 0
                busy[y * width + x] = max(right, down) > threshold
            }
        }
        self.busy = busy
    }

    private func cells(_ r: CGRect) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
        (max(0, Int(r.minX / cell)), max(0, Int(r.minY / cell)), min(width, Int((r.maxX / cell).rounded(.up))), min(height, Int((r.maxY / cell).rounded(.up))))
    }

    /// The share of `r` (in source pixels) that has detail.
    func density(in r: CGRect) -> CGFloat {
        let c = cells(r)
        guard c.x1 > c.x0, c.y1 > c.y0 else { return 0 }
        var n = 0
        for y in c.y0..<c.y1 { for x in c.x0..<c.x1 where busy[y * width + x] { n += 1 } }
        return CGFloat(n) / CGFloat((c.x1 - c.x0) * (c.y1 - c.y0))
    }

    /// How much the shade varies across `r`: the standard deviation, 0 for a flat fill.
    func spread(in r: CGRect) -> CGFloat {
        let c = cells(r)
        guard c.x1 > c.x0, c.y1 > c.y0 else { return 0 }
        var sum = 0.0, squares = 0.0
        for y in c.y0..<c.y1 { for x in c.x0..<c.x1 { let v = Double(gray[y * width + x]); sum += v; squares += v * v } }
        let n = Double((c.x1 - c.x0) * (c.y1 - c.y0)), mean = sum / n
        return CGFloat(max(0, squares / n - mean * mean).squareRoot())
    }

    /// Grows every set cell into the square `reach` cells around it. A square grows one axis at a time, so a
    /// busy screenshot costs two short passes per cell instead of a 5×5 stamp for every busy cell.
    static func dilate(_ mask: [Bool], width: Int, height: Int, reach: Int) -> [Bool] {
        guard reach > 0, width > 0, height > 0, mask.count == width * height else { return mask }
        var rows = [Bool](repeating: false, count: mask.count)
        for y in 0..<height {
            let row = y * width
            // Distance to the last set cell on the left; a cell is set when one lies within reach on either side.
            var last = Int.min / 2
            for x in 0..<width {
                if mask[row + x] { last = x }
                if x - last <= reach { rows[row + x] = true }
            }
            last = Int.max / 2
            for x in stride(from: width - 1, through: 0, by: -1) {
                if mask[row + x] { last = x }
                if last - x <= reach { rows[row + x] = true }
            }
        }
        var out = [Bool](repeating: false, count: mask.count)
        for x in 0..<width {
            var last = Int.min / 2
            for y in 0..<height {
                if rows[y * width + x] { last = y }
                if y - last <= reach { out[y * width + x] = true }
            }
            last = Int.max / 2
            for y in stride(from: height - 1, through: 0, by: -1) {
                if rows[y * width + x] { last = y }
                if last - y <= reach { out[y * width + x] = true }
            }
        }
        return out
    }

    /// Islands of detail away from the text, in source pixels: icons, avatars, emoji and photos.
    func islands(excluding text: [CGRect], minSide: CGFloat = 12) -> [CGRect] {
        var mask = busy
        for t in text {
            let c = cells(t.insetBy(dx: -cell, dy: -cell))
            guard c.x1 > c.x0, c.y1 > c.y0 else { continue }
            for y in c.y0..<c.y1 { for x in c.x0..<c.x1 { mask[y * width + x] = false } }
        }
        // Join the strokes of one icon, a cell or two apart, into one island.
        let reach = 2
        let grown = DetailMap.dilate(mask, width: width, height: height, reach: reach)
        var seen = [Bool](repeating: false, count: width * height)
        var out: [CGRect] = []
        var stack: [Int] = []
        for start in grown.indices where grown[start] && !seen[start] {
            var x0 = width, y0 = height, x1 = 0, y1 = 0
            stack.append(start)
            seen[start] = true
            while let i = stack.popLast() {
                let x = i % width, y = i / width
                x0 = min(x0, x); y0 = min(y0, y); x1 = max(x1, x); y1 = max(y1, y)
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < width && ny < height {
                    let j = ny * width + nx
                    if grown[j] && !seen[j] { seen[j] = true; stack.append(j) }
                }
            }
            // Take back the growth, so the box hugs the picture.
            let g = CGFloat(reach) * cell
            let r = CGRect(x: CGFloat(x0) * cell + g, y: CGFloat(y0) * cell + g,
                           width: CGFloat(x1 - x0 + 1) * cell - g * 2, height: CGFloat(y1 - y0 + 1) * cell - g * 2)
            guard r.width >= minSide, r.height >= minSide else { continue }
            out.append(r)
        }
        return out
    }
}
