import Foundation

/// Owns an input copied from a provider whose URL stops being valid when the callback returns.
/// Each copy gets its own folder under one staging folder, removed when the copy is released. An extension can be
/// killed before that happens, so folders left behind by an earlier run are swept the next time one is staged.
final class PolishStagedImage: Sendable {
    let url: URL
    private let folder: URL

    /// Where staged copies live, inside this process's temporary directory.
    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PolishStaged", isDirectory: true)
    }

    /// How long a staged folder can sit before a later run treats it as abandoned.
    static let abandonedAfter: TimeInterval = 6 * 60 * 60

    init(filename: String) throws {
        _ = Self.sweepOnce
        folder = Self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        url = folder.appendingPathComponent(Self.leaf(filename))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// A safe file name from whatever the provider called it: one path component, never `.` or `..`,
    /// and short enough for the file system, keeping its extension.
    static func leaf(_ filename: String) -> String {
        var leaf = (filename as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        if leaf.isEmpty || leaf == "." || leaf == ".." || leaf.hasPrefix(".") && leaf.dropFirst().allSatisfy({ $0 == "." }) {
            leaf = "Screenshot"
        }
        let limit = Int(NAME_MAX)
        guard leaf.utf8.count > limit else { return leaf }
        let ext = (leaf as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        var stem = ""
        for character in (leaf as NSString).deletingPathExtension {
            guard stem.utf8.count + character.utf8.count + suffix.utf8.count <= limit else { break }
            stem.append(character)
        }
        return (stem.isEmpty ? "Screenshot" : stem) + suffix
    }

    private static let sweepOnce: Void = sweep()

    /// Removes staged folders older than `abandonedAfter`. Newer ones may belong to an editor that's still open.
    static func sweep(olderThan age: TimeInterval = abandonedAfter, now: Date = Date()) {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                       options: [.skipsHiddenFiles]) else { return }
        for folder in folders {
            let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, now.timeIntervalSince(modified) > age else { continue }
            try? fm.removeItem(at: folder)
        }
    }
}
