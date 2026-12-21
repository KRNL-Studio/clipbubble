import AppKit
import ImageIO
import UniformTypeIdentifiers

extension Clip {
    /// Groups must remain groups, even if the first member is a screenshot.
    var singleImage: String? {
        if kind == "image" { return file }
        if kind == "file", !text.contains("\n"), isImagePath(text) { return text }
        return nil
    }
}

/// Writes clips back to the macOS clipboard.
enum Board {
    static let polishedType = NSPasteboard.PasteboardType("studio.krnl.clipbubble.polished")
    /// Names the history item behind what an agent put on the clipboard, so the app moves that item up instead of
    /// saving it again: a screenshot's pixels would otherwise become a second, unrelated image.
    static let itemType = NSPasteboard.PasteboardType("studio.krnl.clipbubble.item")

    /// A file URL alongside a PNG can be promoted to text by a chat composer.
    /// Paste one image as pixels. Keep explicit file copies, Finder and groups as files.
    enum Payload {
        case text(String), image(Data), files([URL])

        @discardableResult
        func write(to board: NSPasteboard) -> Bool {
            let item = NSPasteboardItem()
            switch self {
            case let .text(text):
                guard item.setString(text, forType: .string) else { return false }
            case let .image(data):
                return Board.writePNG(data, to: board)
            case let .files(urls):
                guard !urls.isEmpty else { return false }
                board.clearContents()
                return board.writeObjects(urls as [NSURL])
            }
            board.clearContents()
            return board.writeObjects([item])
        }
    }

    /// No AppKit drawing and no per-pixel conversion for a PNG. Decode other formats
    /// with ImageIO on a worker, including EXIF orientation, at their original size.
    static func pngData(_ path: String) -> Data? {
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size > 0, size <= 96 * 1024 * 1024,
              let data = try? Data(contentsOf: url),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(src) == .statusComplete,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 64_000_000 / h else { return nil }
        if CGImageSourceGetType(src) as String? == UTType.png.identifier {
            guard data.suffix(12).elementsEqual([0,0,0,0,73,69,78,68,174,66,96,130]) else { return nil }
            return data
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(w, h)]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete else { return nil }
        return PolishRenderer.png(image)
    }

    static func prepare(_ c: Clip, asFile: Bool = false) -> Payload? {
        guard !c.remote else { return nil }
        if c.kind == "text" { return .text(c.text) }
        let paths = c.kind == "image" ? [c.file].compactMap { $0 } : c.paths
        if !asFile, let path = c.singleImage, path.hasPrefix("/") {
            return pngData(path).map(Payload.image)
        }
        let urls = paths.compactMap { path -> URL? in
            var directory: ObjCBool = false
            guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &directory) else { return nil }
            return URL(fileURLWithPath: path, isDirectory: directory.boolValue)
        }
        return urls.isEmpty ? nil : .files(urls)
    }

    /// Synchronous for the command-line process. UI callers use Delivery below.
    @discardableResult
    static func write(_ c: Clip, to board: NSPasteboard = .general, asFile: Bool = false) -> Bool {
        guard prepare(c, asFile: asFile)?.write(to: board) == true else { return false }
        if !c.hash.isEmpty {
            board.addTypes([itemType], owner: nil)
            board.setString(c.hash, forType: itemType)
        }
        return true
    }

    enum Receipt: Equatable { case copied(Int), failed, cancelled }
    typealias Writer = (Clip, Bool, @escaping (Receipt) -> Void) -> Void
    static let delivery = Delivery()

    /// Submission, completion and pasteboard ownership stay on the main thread.
    /// The worker can miss its deadline or block on a volume without holding up a drag.
    final class Delivery {
        private let board: NSPasteboard
        private let prepare: (Clip, Bool) -> Payload?
        private let queue = OperationQueue()
        private let timeout: TimeInterval
        private var serial = 0
        private var pending: ((Receipt) -> Void)?

        init(to board: NSPasteboard = .general, timeout: TimeInterval = 3,
             prepare: @escaping (Clip, Bool) -> Payload? = Board.prepare) {
            self.board = board
            self.prepare = prepare
            self.timeout = timeout
            queue.name = "clipbubble.clipboard"
            queue.qualityOfService = .userInitiated
            queue.maxConcurrentOperationCount = 2
        }

        func submit(_ clip: Clip, asFile: Bool, done: @escaping (Receipt) -> Void) {
            dispatchPrecondition(condition: .onQueue(.main))
            serial &+= 1
            let ticket = serial, count = board.changeCount
            let previous = pending
            pending = done
            queue.cancelAllOperations()
            previous?(.cancelled)
            guard ticket == serial else { return }
            if clip.kind == "text" {
                finish(ticket, count: count, payload: prepare(clip, asFile))
                return
            }
            let deadline = DispatchTime.now() + timeout
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
                self?.finish(ticket, count: count, payload: nil)
            }
            queue.addOperation { [weak self, prepare] in
                let payload = autoreleasepool { prepare(clip, asFile) }
                DispatchQueue.main.async {
                    self?.finish(ticket, count: count, payload: .now() < deadline ? payload : nil)
                }
            }
        }

        private func finish(_ ticket: Int, count: Int, payload: Payload?) {
            guard ticket == serial, let done = pending else { return }
            pending = nil
            guard board.changeCount == count else { done(.cancelled); return }
            guard let payload, payload.write(to: board) else { done(.failed); return }
            done(.copied(board.changeCount))
        }
    }

    @discardableResult
    static func writePNG(_ data: Data, to board: NSPasteboard = .general, polished: Bool = false) -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else { return false }
        if polished, !item.setString("", forType: polishedType) { return false }
        board.clearContents()
        return board.writeObjects([item])
    }

    /// `transient` marks it so clipboard managers (ClipBubble included) don't save it.
    static func writeText(_ s: String, transient: Bool = false) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        if transient { NSPasteboard.general.setString("", forType: .init("org.nspasteboard.TransientType")) }
    }
}
