import AppKit
import SwiftUI

/// Retain the on-disk format and MCP names for custom artwork from earlier versions.
struct Mascot: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var kind: String
    var color: String?
    var idle: String?
    var hover: String?
    var active: String?
}

struct MascotError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Mascot storage shared by the app and the MCP server. Changes are broadcast so the running bubble updates live.
enum Mascots {
    static let dir = Paths.dir.appendingPathComponent("mascots")
    static let settings = Paths.dir.appendingPathComponent("settings.json")
    static let changed = Notification.Name("studio.krnl.clipbubble.mascots")

    static let builtins = [Mascot(id: "krnl", name: "ClipBubble", kind: "mark")]

    static func custom() -> [Mascot] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(Mascot.self, from: Data(contentsOf: $0)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func all() -> [Mascot] { builtins + custom() }

    static func activeID() -> String {
        let json = (try? Data(contentsOf: settings)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        guard let id = json?["mascot"] as? String, id == "krnl" || custom().contains(where: { $0.id == id }) else {
            return "krnl"
        }
        return id
    }

    static func active() -> Mascot {
        let id = activeID()
        return all().first { $0.id == id } ?? builtins[0]
    }

    static func setActive(_ id: String) {
        var values = (try? Data(contentsOf: settings)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        values["mascot"] = id
        if let d = try? JSONSerialization.data(withJSONObject: values) { try? d.write(to: settings, options: .atomic) }
        notify()
    }

    static func notify() {
        DistributedNotificationCenter.default().postNotificationName(changed, object: nil, userInfo: nil, deliverImmediately: true)
    }

    static func url(_ file: String) -> URL {
        file.hasPrefix("/") ? URL(fileURLWithPath: file) : dir.appendingPathComponent(file)
    }

    /// Saves a custom mascot. For images, each state is a file path or inline SVG markup; files are copied in.
    @discardableResult
    static func add(name: String, kind: String, color: String? = nil, states: [String: String]) throws -> Mascot {
        guard ["blob", "emoji", "image"].contains(kind) else { throw MascotError("kind must be blob, emoji or image") }
        if kind == "blob", hexColor(color ?? "") == nil { throw MascotError("blob needs color as a hex like #FF6AD5") }
        if kind != "blob", (states["idle"] ?? "").isEmpty { throw MascotError("\(kind) needs an idle value") }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let slug = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
            .reduce(into: "") { s, c in if !(c == "-" && s.hasSuffix("-")) { s.append(c) } }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let base = slug.isEmpty ? "mascot" : slug
        var id = base, n = 2
        while all().contains(where: { $0.id == id }) { id = "\(base)-\(n)"; n += 1 }

        var m = Mascot(id: id, name: name, kind: kind, color: kind == "blob" ? color : nil)
        var copied: [URL] = []
        // A failed add leaves nothing behind.
        func fail(_ message: String) -> MascotError {
            copied.forEach { try? FileManager.default.removeItem(at: $0) }
            return MascotError(message)
        }
        for state in ["idle", "hover", "active"] {
            guard var value = states[state]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            if kind == "image" {
                let file: String
                if value.hasPrefix("<svg") || value.hasPrefix("<?xml") {
                    file = "\(id)-\(state).svg"
                    do { try Data(value.utf8).write(to: dir.appendingPathComponent(file)) }
                    catch { throw fail("couldn't save the \(state) SVG: \(error.localizedDescription)") }
                } else {
                    let src = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
                    file = "\(id)-\(state).\(src.pathExtension.lowercased())"
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(file))
                    do { try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent(file)) }
                    catch { throw fail("couldn't read the \(state) image at \(src.path)") }
                }
                copied.append(dir.appendingPathComponent(file))
                guard NSImage(contentsOf: dir.appendingPathComponent(file)) != nil else {
                    throw fail("couldn't read the \(state) image; use PNG, GIF, JPG or SVG")
                }
                value = file
            }
            switch state {
            case "idle": m.idle = value
            case "hover": m.hover = value
            default: m.active = value
            }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do { try enc.encode(m).write(to: dir.appendingPathComponent(id + ".json")) }
        catch { throw fail("couldn't save the mascot: \(error.localizedDescription)") }
        notify()
        return m
    }

    /// Deletes a custom mascot and its images. Built-ins can't be removed.
    static func remove(_ id: String) -> Bool {
        guard let m = custom().first(where: { $0.id == id }) else { return false }
        let wasActive = activeID() == id
        // Only this mascot's own files: removing "fox" must not touch "fox-2".
        var files = [id + ".json"]
        if m.kind == "image" { files += [m.idle, m.hover, m.active].compactMap { $0 }.filter { !$0.hasPrefix("/") } }
        for f in Set(files) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent((f as NSString).lastPathComponent))
        }
        if wasActive { setActive("krnl") } else { notify() }
        return true
    }
}

/// No ambient animation. Custom mark states only change when the user interacts with the tile.
struct TileArtwork: View {
    var mark: Mascot
    var hover = false
    var pressed = false
    var light = false

    var value: String? {
        if pressed { return mark.active ?? mark.hover ?? mark.idle }
        return hover ? mark.hover ?? mark.idle : mark.idle
    }

    var body: some View {
        if mark.kind == "image", let file = value {
            AnimatedImage(url: Mascots.url(file), playing: hover || pressed).frame(width: 32, height: 32)
        } else if mark.kind == "emoji", let text = value {
            Text(text).font(.system(size: 23))
        } else {
            ClipMark(size: PanelMetrics.tile * 0.86, paper: light ? K.ink : K.sheet,
                     signal: mark.color.flatMap { hexColor($0) } ?? K.attention)
        }
    }
}

struct AnimatedImage: NSViewRepresentable {
    let url: URL
    let playing: Bool
    private static var cache: [URL: NSImage] = [:]
    /// Files that didn't load, so a broken mascot isn't read from disk again on every hover.
    private static var missing: Set<URL> = []

    static func clearCache() { cache.removeAll(); missing.removeAll() }

    private static func image(_ url: URL) -> NSImage? {
        if let hit = cache[url] { return hit }
        guard !missing.contains(url) else { return nil }
        guard let img = NSImage(contentsOf: url) else { missing.insert(url); return nil }
        cache[url] = img
        return img
    }

    func makeNSView(context: Context) -> NSImageView {
        let v = NSImageView()
        v.imageScaling = .scaleProportionallyUpOrDown
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return v
    }

    func updateNSView(_ v: NSImageView, context: Context) {
        let img = Self.image(url)
        if v.image !== img { v.image = img }
        if v.animates != playing { v.animates = playing }
    }
}
