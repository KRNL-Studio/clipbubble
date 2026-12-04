import Foundation

/// Owns an input copied from a provider whose URL stops being valid when the callback returns.
final class PolishStagedImage: Sendable {
    let url: URL
    private let folder: URL

    init(filename: String) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let leaf = (filename as NSString).lastPathComponent
        url = folder.appendingPathComponent(leaf.isEmpty || leaf == "." || leaf == ".." ? "Screenshot" : leaf)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}
