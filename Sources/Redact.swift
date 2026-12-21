import CoreGraphics
import CoreML
import Darwin
import Foundation
import Vision

// Finding what to hide in a screenshot: emails, phone and card numbers, IP addresses, keys and tokens, and faces.
// Vision reads the text on the device.

enum Redactor {
    enum Kind: String, CaseIterable {
        case email, phone, card, ip, secret
        var title: String {
            switch self {
            case .email: return "Emails"
            case .phone: return "Phone numbers"
            case .card: return "Card numbers"
            case .ip: return "IP addresses"
            case .secret: return "Keys and tokens"
            }
        }
    }

    struct Match: Equatable {
        var kind: Kind
        var range: NSRange
    }

    // MARK: Matching (pure, so it can be tested without Vision)

    private static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }

    private static let email = rx(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}"#)
    private static let cardRun = rx(#"(?<![\d-])\d++(?:[ -]\d++)*(?![\d-])"#)
    private static let digitGroup = rx(#"\d+"#)
    private static let phone = rx(#"(?<![\w.])\+?\(?\d[\d ().-]{7,18}\d(?![\w:])"#)
    private static let timestampLabel = rx(#"(?<!\w)(?:(?i:ts|time|timestamp|created|updated|date|epoch|exp|iat|nbf)|\w+_at|[a-z]\w*At)[=:]$"#)
    private static let ipv4 = rx(#"(?<![\p{L}\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\d.])"#)
    // Try a bare address first so a leading hextet isn't consumed as a label.
    private static let ipv6 = rx(#"(?<![\w:.])(?:[\p{L}_]\w*:)??([0-9A-Fa-f]*:[0-9A-Fa-f:.]*:(?:[0-9A-Fa-f:.]*[0-9A-Fa-f:])?)(?![\w:]|\.[\w.])"#)
    private static let secrets: [NSRegularExpression] = [
        #"sk-[A-Za-z0-9_-]{16,}"#,                            // OpenAI and Anthropic style
        #"[sr]k[_ -](?:live|test)[_ -][A-Za-z0-9]{16,}"#,    // Stripe (tolerates OCR dropping underscores)
        #"gh[pousr][_ -][A-Za-z0-9]{20,}"#,                  // GitHub tokens
        #"github_pat_[A-Za-z0-9_]{20,}"#,
        #"AKIA[0-9A-Z]{16}"#,                                 // AWS access key ids
        #"xox[abprs]-[A-Za-z0-9-]{10,}"#,                     // Slack
        #"AIza[0-9A-Za-z_-]{35}"#,                            // Google API keys
        #"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, // JWTs
        #"(?<![A-Za-z0-9])[0-9a-fA-F]{32,}(?![A-Za-z0-9])"#,  // long hex: hashes, keys
        #"(?<![A-Za-z0-9+/_-])[A-Za-z0-9+/_-]{32,}={0,2}"#,   // long base64-ish runs
    ].map(rx)

    /// Everything worth hiding in one line of text, longest first where two overlap.
    static func matches(in s: String, kinds: Set<Kind> = Set(Kind.allCases)) -> [Match] {
        let ns = s as NSString, all = NSRange(location: 0, length: ns.length)
        var found: [Match] = []
        func add(_ kind: Kind, _ r: NSRegularExpression, group: Int = 0, _ ok: (NSTextCheckingResult) -> Bool = { _ in true }) {
            guard kinds.contains(kind) else { return }
            for m in r.matches(in: s, range: all) where ok(m) { found.append(Match(kind: kind, range: m.range(at: group))) }
        }
        for r in secrets.dropLast() { add(.secret, r) }
        add(.secret, secrets.last!) { looksRandom(ns.substring(with: $0.range)) }
        add(.email, email)
        let cards = kinds.contains(.card) ? cardSpans(in: s, range: all) : []
        found += cards.map { Match(kind: .card, range: $0) }
        add(.ip, ipv4) { m in (1...4).allSatisfy { Int(ns.substring(with: m.range(at: $0))).map { $0 <= 255 } ?? false } }
        add(.ip, ipv6, group: 1) { m in
            var address = in6_addr()
            return ns.substring(with: m.range(at: 1)).withCString { inet_pton(AF_INET6, $0, &address) == 1 }
        }
        add(.phone, phone) { m in
            let number = ns.substring(with: m.range)
            let count = digits(number).count
            if count == m.range.length, timestamp(m.range, in: s) { return false }
            // A date and time reads like a long number too.
            return (10...15).contains(count) &&
                number.range(of: #"^\d{4}[-./]\d{1,2}[-./]\d{1,2}"#, options: .regularExpression) == nil &&
                !cards.contains { NSIntersectionRange($0, m.range).length > 0 }
        }
        // Keep the earliest, longest match where they overlap: a card number isn't also a phone number.
        found.sort { $0.range.location != $1.range.location ? $0.range.location < $1.range.location : $0.range.length > $1.range.length }
        var kept: [Match] = []
        for m in found {
            if let last = kept.last, NSIntersectionRange(last.range, m.range).length > 0 {
                if m.range.length > last.range.length { kept[kept.count - 1] = m }
                continue
            }
            kept.append(m)
        }
        return kept
    }

    private static func timestamp(_ range: NSRange, in s: String) -> Bool {
        guard range.length == 10 || range.length == 13, range.location > 0 else { return false }
        return timestampLabel.firstMatch(in: s, range: NSRange(location: 0, length: range.location)) != nil
    }

    private static func cardSpans(in s: String, range: NSRange) -> [NSRange] {
        let ns = s as NSString
        var spans: [NSRange] = []
        for run in cardRun.matches(in: s, range: range) where run.range.length >= 13 {
            let groups = digitGroup.matches(in: s, range: run.range).map(\.range)
            let numbers = groups.map { digits(ns.substring(with: $0)) }
            for start in groups.indices {
                let first = groups[start].location
                var candidate: [Int] = []
                // Start and end on group boundaries so an expiry can follow the card.
                for end in start..<groups.count {
                    guard candidate.count + numbers[end].count <= 19 else { break }
                    candidate += numbers[end]
                    guard luhn(candidate) else { continue }
                    let span = NSRange(location: first, length: NSMaxRange(groups[end]) - first)
                    // One valid window can start inside another and extend beyond it.
                    if let last = spans.last, NSIntersectionRange(last, span).length > 0 {
                        spans[spans.count - 1] = NSUnionRange(last, span)
                    } else {
                        spans.append(span)
                    }
                }
            }
        }
        return spans
    }

    static func digits(_ s: String) -> [Int] { s.compactMap { $0.wholeNumberValue } }

    /// The check digit test every payment card number passes.
    static func luhn(_ d: [Int]) -> Bool {
        guard (13...19).contains(d.count) else { return false }
        var sum = 0
        for (i, n) in d.reversed().enumerated() {
            if i % 2 == 1 { let x = n * 2; sum += x > 9 ? x - 9 : x } else { sum += n }
        }
        return sum % 10 == 0
    }

    /// A long run that mixes upper case, lower case and digits, so a long word or path isn't mistaken for a key.
    static func looksRandom(_ s: String) -> Bool {
        let up = s.contains { $0.isUppercase }, low = s.contains { $0.isLowercase }, num = s.contains { $0.isNumber }
        return up && low && num && !s.contains("/") || (s.hasSuffix("=") && up && low)
    }

    // MARK: Vision

    private static func perform(_ requests: [VNRequest], in image: CGImage) throws {
        try perform(requests, with: VNImageRequestHandler(cgImage: image))
    }

    /// Runs requests on a handler that may be shared, so Vision converts and scales the image once for all of them.
    private static func perform(_ requests: [VNRequest], with handler: VNImageRequestHandler) throws {
#if targetEnvironment(simulator)
        // The simulator can advertise accelerated inference even when a model needs the host CPU.
        for request in requests {
            for (stage, devices) in (try? request.supportedComputeStageDevices) ?? [:] {
                if let cpu = devices.first(where: { if case .cpu = $0 { return true }; return false }) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        }
#endif
        try handler.perform(requests)
    }

    private static func textRequest(corrected: Bool) -> VNRecognizeTextRequest {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        // Language correction "fixes" keys and numbers into words, so it's off when looking for them.
        req.usesLanguageCorrection = corrected
        // Text that's copied out reads in whatever language it's in, not only English.
        if corrected { req.automaticallyDetectsLanguage = true }
        return req
    }

    private static func recognize(_ image: CGImage, corrected: Bool) throws -> [VNRecognizedTextObservation] {
        let req = textRequest(corrected: corrected)
        try perform([req], in: image)
        return req.results ?? []
    }

    /// A Vision box (normalized, origin bottom left) in pixels with origin top left.
    static func pixels(_ r: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: r.minX * size.width, y: (1 - r.maxY) * size.height, width: r.width * size.width, height: r.height * size.height)
    }

    /// Boxes to cover, in the image's pixels. Slow: call it off the main thread.
    static func find(in image: CGImage, kinds: Set<Kind> = Set(Kind.allCases), faces: Bool = false) throws -> [(Kind?, CGRect)] {
        try find(in: image, kinds: kinds, faces: faces, reuseScan: true)
    }

    static func find(in image: CGImage, kinds: Set<Kind>, faces: Bool, reuseScan: Bool) throws -> [(Kind?, CGRect)] {
        let scan = reuseScan ? Scan.of(image) : Scan(image)
        defer { scan.finish() }
        var boxes: [(Kind?, CGRect)] = []
        for line in try scan.lines() {
            let s = line.string
            for m in matches(in: s, kinds: kinds) {
                guard let range = Range(m.range, in: s) else { continue }
                // Vision can't always box part of a line. Estimate it from the line rather than giving up on every match.
                let r = (try? line.text.boundingBox(for: range)).flatMap { $0 }.map { pixels($0.boundingBox, in: scan.size) }
                    ?? RedactPick.estimate(range, in: s, line: line.box)
                // A little extra all round, so the tops of letters aren't left showing.
                let pad = max(2, r.height * 0.18)
                boxes.append((m.kind, r.insetBy(dx: -pad, dy: -pad)))
            }
        }
        if faces {
            for r in try scan.faces() {
                boxes.append((nil, r.insetBy(dx: -r.width * 0.15, dy: -r.height * 0.2)))
            }
        }
        return boxes
    }

    /// Every line of text (with its words), face and picture that one click can cover. Slow: call it off the main thread.
    static func elements(in image: CGImage) throws -> [RedactElement] {
        try elements(in: image, reuseScan: true)
    }

    static func elements(in image: CGImage, reuseScan: Bool) throws -> [RedactElement] {
        let scan = reuseScan ? Scan.of(image) : Scan(image)
        defer { scan.finish() }
        // Some devices cannot run every Vision request. Keep each successful detector's targets.
        let text = try? scan.lines()
        let faces = try? scan.faces()
        let pictures = try? scan.pictures()
        guard text != nil || faces != nil || pictures != nil else { throw DetectionError.unavailable }
        let lines = (text ?? []).map { RedactElement(kind: .text, rect: $0.box, words: $0.words) }
        return RedactPick.clean(lines: lines, faces: faces ?? [], islands: (try? scan.islands()) ?? [],
                                pictures: pictures ?? [], size: scan.size, detail: try? scan.detail())
    }

    private enum DetectionError: Error { case unavailable }

    /// What Vision found in one image, worked out once and shared by Find and Hide and click to redact.
    private final class Scan {
        struct Line {
            let text: VNRecognizedText
            var string: String { text.string }
            let box: CGRect
            let words: [CGRect]
        }

        let image: CGImage
        let size: CGSize
        private let textOnce: Once<[Line]>, facesOnce: Once<[CGRect]>, picturesOnce: Once<[CGRect]>
        private let detailOnce: Once<DetailMap>, islandsOnce: Once<[CGRect]>

        private let vision: Requests

        init(_ image: CGImage) {
            self.image = image
            let size = CGSize(width: image.width, height: image.height)
            self.size = size
            let vision = Requests(image)
            self.vision = vision
            textOnce = Once { try Scan.readLines(vision, size: size) }
            facesOnce = Once {
                let req = VNDetectFaceRectanglesRequest()
                try vision.perform([req])
                return (req.results ?? []).map { pixels($0.boundingBox, in: size) }
            }
            detailOnce = Once { try Scan.detail(of: image) }
            islandsOnce = Once { [textOnce, detailOnce] in try detailOnce.get().islands(excluding: try textOnce.get().map(\.box)) }
            picturesOnce = Once { try Scan.findPictures(vision, size: size) }
        }

        /// Done asking for now: let go of Vision's copies of the image. Answers already worked out are kept.
        func finish() { vision.release() }

        /// One Vision handler for every request on this image, made when first needed and dropped by `finish()`.
        /// Vision isn't documented as thread safe, so requests take turns.
        private final class Requests {
            private let image: CGImage
            private let lock = NSLock()
            private var handler: VNImageRequestHandler?

            init(_ image: CGImage) { self.image = image }

            func perform(_ requests: [VNRequest]) throws {
                try lock.withLock {
                    let handler = self.handler ?? VNImageRequestHandler(cgImage: image)
                    self.handler = handler
                    try Redactor.perform(requests, with: handler)
                }
            }

            func release() { lock.withLock { handler = nil } }
        }

        func lines() throws -> [Line] { try textOnce.get() }
        func faces() throws -> [CGRect] { try facesOnce.get() }
        func pictures() throws -> [CGRect] { try picturesOnce.get() }
        func detail() throws -> DetailMap { try detailOnce.get() }
        func islands() throws -> [CGRect] { try islandsOnce.get() }

        private static let lock = NSLock()
        private static var recent: [Scan] = []

        /// The scan for this image, kept for the last few images so reopening a tool is instant.
        static func of(_ image: CGImage) -> Scan {
            lock.withLock {
                if let i = recent.firstIndex(where: { $0.image === image }) {
                    let scan = recent.remove(at: i)
                    recent.append(scan)
                    return scan
                }
                let scan = Scan(image)
                recent.append(scan)
                if recent.count > 4 { recent.removeFirst() }
                return scan
            }
        }

        private static func readLines(_ vision: Requests, size: CGSize) throws -> [Line] {
            let req = textRequest(corrected: false)
            try vision.perform([req])
            return (req.results ?? []).compactMap { obs in
                guard let best = obs.topCandidates(1).first else { return nil }
                let box = pixels(obs.boundingBox, in: size)
                let s = best.string
                let ranges = RedactPick.wordRanges(s)
                var words: [CGRect] = ranges.map { range in
                    guard let b = try? best.boundingBox(for: range) else { return RedactPick.estimate(range, in: s, line: box) }
                    return pixels(b.boundingBox, in: size)
                }
                // Some text gives each word the whole line's box; share the line out instead.
                if words.count > 1, words.contains(where: { $0.width > box.width * 0.95 }) {
                    words = ranges.map { RedactPick.estimate($0, in: s, line: box) }
                }
                return Line(text: best, box: box, words: words)
            }
        }

        private enum ScanError: Error { case unreadable }

        /// A grayscale copy about 1,000 cells across: fine enough for small icons, quick to walk.
        private static func detail(of image: CGImage) throws -> DetailMap {
            let cell = max(1, CGFloat(max(image.width, image.height)) / 1000)
            let w = max(1, Int((CGFloat(image.width) / cell).rounded())), h = max(1, Int((CGFloat(image.height) / cell).rounded()))
            var gray = [UInt8](repeating: 0, count: w * h)
            let drawn = gray.withUnsafeMutableBytes { buffer -> Bool in
                guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard drawn else { throw ScanError.unreadable }
            // The context's rows run top down in memory, matching the map.
            return DetailMap(gray: gray, width: w, height: h, cell: CGFloat(image.width) / CGFloat(w))
        }

        /// Photos, avatars, icons and other pictures: rectangles with strong edges, and whatever stands out.
        private static func findPictures(_ vision: Requests, size: CGSize) throws -> [CGRect] {
            let rects = VNDetectRectanglesRequest()
            rects.maximumObservations = 32
            rects.minimumConfidence = 0.6
            rects.minimumAspectRatio = 0.2
            rects.minimumSize = 0.02
            rects.quadratureTolerance = 6
            let salient = VNGenerateObjectnessBasedSaliencyImageRequest()
            let animals = VNRecognizeAnimalsRequest()
            try vision.perform([rects, salient, animals])
            var out = (rects.results ?? []).map { pixels($0.boundingBox, in: size) }
            out += (animals.results ?? []).map { pixels($0.boundingBox, in: size) }
            out += (salient.results ?? []).flatMap { $0.salientObjects ?? [] }.map { pixels($0.boundingBox, in: size) }
            return out
        }
    }

    /// Works something out the first time it's asked for, then hands back the same answer. A failure is tried again next time.
    private final class Once<T> {
        private let lock = NSLock()
        private var value: T?
        private let make: () throws -> T

        init(_ make: @escaping () throws -> T) { self.make = make }

        func get() throws -> T {
            try lock.withLock {
                if let value { return value }
                let v = try make()
                value = v
                return v
            }
        }
    }

    /// All the text, in reading order. Slow: call it off the main thread.
    static func text(in image: CGImage, corrected: Bool = true) -> String {
        let request = textRequest(corrected: corrected)
        request.automaticallyDetectsLanguage = true
        guard (try? perform([request], in: image)) != nil else { return "" }
        let obs = request.results ?? []
        let lines = obs.compactMap { o in o.topCandidates(1).first.map { (string: $0.string, box: o.boundingBox) } }
        return readingOrder(lines)
    }

    /// Lines of text (Vision boxes, origin bottom left) joined top to bottom, with pieces that share a row
    /// joined left to right. Rows are grouped first and then sorted, so the order is stable: comparing
    /// "same row" pairwise isn't transitive and can shuffle a sort.
    static func readingOrder(_ lines: [(string: String, box: CGRect)]) -> String {
        var rows: [(top: CGFloat, bottom: CGFloat, items: [(string: String, box: CGRect)])] = []
        for line in lines.sorted(by: { $0.box.midY > $1.box.midY }) where !line.string.isEmpty {
            // Joins the row it overlaps by at least half of the shorter of the two heights.
            if let i = rows.indices.last, min(rows[i].top, line.box.maxY) - max(rows[i].bottom, line.box.minY)
                >= min(rows[i].top - rows[i].bottom, line.box.height) / 2 {
                rows[i].items.append(line)
                rows[i].top = max(rows[i].top, line.box.maxY)
                rows[i].bottom = min(rows[i].bottom, line.box.minY)
            } else {
                rows.append((line.box.maxY, line.box.minY, [line]))
            }
        }
        return rows.map { row in row.items.sorted { $0.box.minX < $1.box.minX }.map(\.string).joined(separator: "  ") }
            .joined(separator: "\n")
    }
}
