import AppKit
import SwiftUI

/// A snapshot of what leaves the app. Materialize it on a worker before AppKit
/// starts tracking the drag. No promised data, URL coercion or I/O during tracking.
struct AttachmentDrag {
    enum Payload {
        case text(String)
        case file(URL, png: Data?)
        case pixels(Data)

        func writer() -> NSPasteboardWriting {
            let item = NSPasteboardItem()
            switch self {
            case .text(let text):
                item.setString(text, forType: .string)
            case .file(let url, let png):
                // A single item, with a real file for file drop zones and pixels
                // for image drop zones. Do not register public.url or plain text.
                item.setString(url.absoluteString, forType: .fileURL)
                if let png { item.setData(png, forType: .png) }
            case .pixels(let png):
                item.setData(png, forType: .png)
            }
            return item
        }
    }

    /// How long the pointer can move before the picture has to be under it.
    static let patience: TimeInterval = 0.08

    let prepare: () -> [Payload]
    init(prepare: @escaping () -> [Payload]) { self.prepare = prepare }

    init(_ clip: Clip) {
        self.init {
            guard let payload = Board.prepare(clip, asFile: true) else { return [] }
            switch payload {
            case .text(let s): return [.text(s)]
            case .image(let data): return [.pixels(data)]
            case .files(let urls):
                // Almost everything takes the file. Pixels still being converted don't hold up the drag.
                let pixels = clip.singleImage.flatMap { Board.pngData($0, within: Self.patience) }
                return urls.map { .file($0, png: pixels) }
            }
        }
    }

    init(screenshot: URL) {
        self.init {
            guard FileManager.default.fileExists(atPath: screenshot.path) else { return [] }
            return [.file(screenshot, png: Board.pngData(screenshot.path, within: Self.patience))]
        }
    }

    private static let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "clipbubble.drag"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 6
        return q
    }()

    func load(_ done: @escaping ([Payload]) -> Void) {
        Self.queue.addOperation {
            let items = autoreleasepool { prepare() }
            DispatchQueue.main.async { done(items) }
        }
    }

    static func preview(_ path: String?) -> NSImage {
        if let path, let thumb = Thumbs.cached(path, 640) ?? Thumbs.cached(path, 64) { return thumb }
        return NSImage(systemSymbolName: path == nil ? "doc.on.clipboard" : "photo", accessibilityDescription: nil) ?? NSImage()
    }
}

/// One AppKit drag per mouse press, independent of a row's lifetime. The pointer
/// can leave Recent while the source file or the receiver is being prepared.
final class AttachmentSession: NSObject, NSDraggingSource {
    static let shared = AttachmentSession()
    private var current: UUID?
    private var finish: ((Bool) -> Void)?
    private var monitor: Any?
    private var prepared: ((NSEvent) -> Void)?

    func begin(_ drag: AttachmentDrag, event: NSEvent, preview: NSImage,
               started: () -> Void = {}, ended: @escaping (Bool) -> Void = { _ in }) {
        guard current == nil, event.type == .leftMouseDragged,
              let view = event.window?.contentView else { return }
        let id = UUID()
        current = id
        finish = ended
        started()
        // If a disk is slow, never start a drag after mouse-up or on a later press.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown]) { [weak self] next in
            guard let self, self.current == id else { return next }
            if next.type == .leftMouseDragged && next.window === event.window {
                // Window-routed drags (including assistive input) need not hold
                // the global hardware button. Start on a real drag event.
                self.prepared?(next)
            } else { self.cancelPreparation(id) }
            return next
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.cancelPreparation(id) }
        drag.load { [weak self, weak view] items in
            guard let self, self.current == id else { return }
            guard !items.isEmpty else { self.cancelPreparation(id); return }
            self.prepared = { [weak self, weak view] dragEvent in
                guard let self, self.current == id, let view, let window = view.window,
                      window.isVisible, dragEvent.window === window else { return }
                self.stopMonitoring()
                let point = view.convert(dragEvent.locationInWindow, from: nil)
                let scale = min(1, 112 / max(1, preview.size.width, preview.size.height))
                let size = NSSize(width: max(28, preview.size.width * scale), height: max(28, preview.size.height * scale))
                let frame = NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
                let dragging = items.map { payload in
                    let item = NSDraggingItem(pasteboardWriter: payload.writer())
                    item.setDraggingFrame(frame, contents: preview)
                    return item
                }
                view.beginDraggingSession(with: dragging, event: dragEvent, source: self)
            }
            if NSEvent.pressedMouseButtons & 1 != 0 { self.prepared?(event) }
        }
    }

    private func stopMonitoring() {
        prepared = nil
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    }

    private func cancelPreparation(_ id: UUID) {
        guard current == id, monitor != nil else { return }
        stopMonitoring()
        complete(false)
    }

    private func complete(_ dropped: Bool) {
        let callback = finish
        finish = nil
        current = nil
        callback?(dropped)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        complete(!operation.isEmpty)
    }
}

extension View {
    /// A JPEG or HEIC takes a moment to become the PNG that image drop zones want. Resting on it is a good sign it's
    /// about to be used, so have that ready; just passing over it isn't.
    func warmsDrag(_ clip: Clip, _ hover: Bool) -> some View {
        task(id: hover) {
            guard hover, !clip.remote, let path = clip.singleImage, (path as NSString).pathExtension.lowercased() != "png" else { return }
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            DispatchQueue.global(qos: .userInitiated).async { Board.warm(path) }
        }
    }

    /// Keep the row's native buttons, double click, context menu and accessibility actions.
    func attachmentDrag(_ clip: Clip, model: Model) -> some View {
        simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { _ in
            guard !clip.remote, let event = NSApp.currentEvent, event.type == .leftMouseDragged else { return }
            AttachmentSession.shared.begin(AttachmentDrag(clip), event: event, preview: AttachmentDrag.preview(clip.imagePath),
                                           started: { model.clipDragChanged(true) },
                                           ended: { _ in model.clipDragChanged(false) })
        })
    }
}
