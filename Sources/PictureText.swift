import AppKit
import ImageIO

/// Reads the words in screenshots and other pictures, so search finds them by what they say.
///
/// It all happens on this Mac, and the words stay in its own history: they're never synced, and go when the picture
/// goes. Recognition needs more memory than the rest of the app put together, so a helper (`ClipBubble --read-pictures`)
/// does it and leaves when it's done.
enum PictureText {
    static let option = "--read-pictures"
    private static let key = "readPictures"
    /// The helper read as many as it may in one go, and there are more.
    private static let more: Int32 = 10

    static var on: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Reading is a nicety: it waits while the Mac is saving power or running hot.
    private static var suits: Bool {
        !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    // MARK: The helper

    /// With a picture's hash, prints what that one says. Otherwise reads what's waiting, newest first.
    static func run(_ arguments: [String]) -> Never {
        let db = DB()
        if let i = arguments.firstIndex(of: option), let hash = arguments[safe: i + 1] {
            guard let clip = db.clip(hash: hash) else { exit(1) }
            let text = words(in: clip) ?? ""
            if on { db.saveWords(text, hash: hash) }
            FileHandle.standardOutput.write(Data(text.utf8))
            exit(0)
        }
        // An app that quit takes no more interest; one picture is as long as that takes to notice.
        exit(readWaiting(db, while: { on && suits && getppid() != 1 }) ? more : 0)
    }

    /// Reads up to `limit` pictures. True when it got that far, so there may be more. Ones that can't be opened are left
    /// for another time and don't count, or enough of them would have the app start a helper over and over.
    static func readWaiting(_ db: DB, limit: Int = 40, while wanted: () -> Bool = { true }) -> Bool {
        var unreadable: [String] = [], read = 0
        while read < limit {
            guard wanted(), unreadable.count < 500, let clip = db.nextUnread(skipping: unreadable) else { return false }
            guard let text = autoreleasepool(invoking: { words(in: clip) }) else { unreadable.append(clip.hash); continue }
            guard wanted(), db.saveWords(text, hash: clip.hash) else { return false }
            read += 1
        }
        return true
    }

    /// What a clip's pictures say, empty when that's nothing. Nil when one is there but can't be opened, which may pass.
    static func words(in clip: Clip) -> String? {
        let paths = clip.kind == "image" ? [clip.file].compactMap { $0 } : clip.paths.filter(isImagePath)
        var found: [String] = []
        for path in paths.prefix(8) {
            guard FileManager.default.fileExists(atPath: path) else {
                // On a drive that isn't connected it may be back. Anywhere else it's gone.
                let parts = path.split(separator: "/", maxSplits: 2)
                if parts.first == "Volumes", parts.count > 1, !FileManager.default.fileExists(atPath: "/Volumes/\(parts[1])") { return nil }
                continue
            }
            guard FileManager.default.isReadableFile(atPath: path),
                  let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
            // Upright, and no larger than a screen: recognition gains nothing from more.
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceThumbnailMaxPixelSize: 4096] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options), image.width > 40, image.height > 14 else { continue }
            let text = Redactor.text(in: image, corrected: false)
            if !text.isEmpty { found.append(text) }
        }
        return String(found.joined(separator: "\n").prefix(20_000))
    }

    // MARK: The app

    // Main thread only.
    private static var helper: Process?
    private static var again = false
    private static var soon: DispatchWorkItem?
    private static let queue = DispatchQueue(label: "clipbubble.pictures", qos: .utility)
    /// Pictures were read, so a search may find more now.
    static var finished: () -> Void = {}

    /// Something new may be waiting to be read. Only an app bundle has a helper to do it; the tests don't.
    static func check(after delay: TimeInterval = 2) {
        guard on, Bundle.main.bundleIdentifier != nil, soon == nil else { return }
        guard helper == nil else { again = true; return }
        soon = .onMain(after: delay) {
            soon = nil
            guard on, suits, helper == nil else { return }
            queue.async {
                guard DB().nextUnread() != nil else { return }
                DispatchQueue.main.async(execute: read)
            }
        }
    }

    private static func read() {
        guard on, helper == nil, let p = process([option]) else { return }
        p.terminationHandler = { p in
            DispatchQueue.main.async {
                helper = nil
                finished()
                if again || (p.terminationReason == .exit && p.terminationStatus == more) { again = false; check() }
            }
        }
        do { try p.run(); helper = p } catch { helper = nil }
    }

    private static func process(_ arguments: [String]) -> Process? {
        guard let binary = Bundle.main.executableURL else { return nil }
        let p = Process()
        p.executableURL = binary
        p.arguments = arguments
        p.qualityOfService = .utility
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return p
    }

    /// Switching it off also forgets what was read.
    static func set(_ enabled: Bool) {
        on = enabled
        guard !enabled else { return check(after: 0) }
        helper?.terminate()
        queue.async { DB().forgetWords() }
    }

    /// The text of one picture, for Copy Text: straight away if it has been read, else as soon as it has been.
    static func text(of clip: Clip, done: @escaping (String?) -> Void) {
        queue.async {
            var text = DB().words(in: [clip.hash])[clip.hash]
            if text == nil, Bundle.main.bundleIdentifier != nil, let p = process([option, clip.hash]) {
                let out = Pipe()
                p.qualityOfService = .userInitiated
                p.standardOutput = out
                if (try? p.run()) != nil {
                    text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
                    p.waitUntilExit()
                }
            }
            let found = text.flatMap { $0.isEmpty ? nil : $0 }
            DispatchQueue.main.async { done(found) }
        }
    }
}

/// What a search found in pictures, by hash. Each row works out its own match, and only when it's shown.
struct PictureMatches: Equatable {
    private var query = ""
    private var words: [String: String] = [:]
    var isEmpty: Bool { words.isEmpty }
    subscript(hash: String) -> PictureMatch? { words[hash].flatMap { PictureMatch($0, query: query) } }

    init() {}
    /// A picture that matches by name or app needs no explaining.
    init(_ query: String, in clips: [Clip], db: DB) {
        guard !query.isEmpty else { return }
        self.query = query
        words = db.words(in: clips.filter {
            $0.imagePath != nil && !$0.text.localizedCaseInsensitiveContains(query) && !$0.source.localizedCaseInsensitiveContains(query)
        }.map(\.hash))
    }

    mutating func add(_ more: PictureMatches) { words.merge(more.words) { $1 } }
}

/// The part of a picture's text that a search matched, for its row in the results.
struct PictureMatch: Equatable {
    let before, hit, after: String

    init?(_ text: String, query: String) {
        let flat = Self.oneLine(text), wanted = Self.oneLine(query)
        guard !wanted.isEmpty, let range = flat.range(of: wanted, options: .caseInsensitive) else { return nil }
        // Enough before it to place it, starting at a word, and the match still in sight on a narrow row.
        let start = flat.index(range.lowerBound, offsetBy: -18, limitedBy: flat.startIndex) ?? flat.startIndex
        var lead = flat[start..<range.lowerBound]
        if start > flat.startIndex { lead = lead.firstIndex(of: " ").map { lead[lead.index(after: $0)...] } ?? "" }
        before = (start > flat.startIndex ? "…" : "") + lead
        hit = String(flat[range])
        after = String(flat[range.upperBound...].prefix(160))
    }

    /// Every run of spaces and line breaks as one space. Byte by byte, since a picture can say a lot.
    private static func oneLine(_ text: String) -> String {
        var line: [UInt8] = []
        line.reserveCapacity(text.utf8.count)
        for byte in text.utf8 {
            if byte != 0x20, !(0x09...0x0D).contains(byte) { line.append(byte) }
            else if let last = line.last, last != 0x20 { line.append(0x20) }
        }
        if line.last == 0x20 { line.removeLast() }
        return String(decoding: line, as: UTF8.self)
    }
}
