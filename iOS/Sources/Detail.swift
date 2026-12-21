import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct PolishImage: Identifiable {
    let url: URL
    var redact = false
    var onSaved: ((Clip) -> Void)?
    var id: URL { url }
}

extension Clip {
    var polishImage: PolishImage? {
        guard !remote, let imagePath, FileManager.default.isReadableFile(atPath: imagePath) else { return nil }
        return PolishImage(url: URL(fileURLWithPath: imagePath))
    }
}

extension Model {
    /// Opens the editor with a soft tap, so the full-screen cover feels like it came from the finger.
    func polish(_ image: PolishImage) {
        guard polishing == nil else { return }
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        polishing = image
    }

    /// The last Polish style, straight onto the clipboard: no editor, one tap.
    func polishAndCopy(_ image: PolishImage) {
        guard !quickPolishing else { return }
        quickPolishing = true
        let haptics = UINotificationFeedbackGenerator()
        haptics.prepare()
        // Stays up for as long as rendering takes; the result replaces it.
        say("Polishing…", .busy, for: 30)
        Task {
            defer { quickPolishing = false }
            guard let png = await PolishQuickRender.png(image.url, using: PolishPreferences(defaults: Platform.defaults)) else {
                haptics.notificationOccurred(.error)
                say("Couldn’t polish this image", .failed)
                return
            }
            UIPasteboard.general.setData(png, forPasteboardType: UTType.png.identifier)
            haptics.notificationOccurred(.success)
            say("Polished image copied")
        }
    }

    /// The editor's Save to History: the new picture joins the top of Recent.
    func savePolishedImage(_ png: Data, for request: PolishImage) async -> Bool {
        guard let savedHash = await Task.detached(priority: .userInitiated, operation: {
            Inbox.savePNG(png, source: "Polish")
        }).value, let saved = clip(savedHash), saved.polishImage != nil else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
        request.onSaved?(saved)
        reload()
        say("Edited copy saved")
        return true
    }
}

extension View {
    /// Long-press: a large preview of the whole item, with Open first in the menu. A tap stays Copy.
    func clipMenu(_ clip: Clip, open: @escaping () -> Void) -> some View {
        contextMenu { ClipMenu(clip: clip, open: open) } preview: { ClipPreview(clip: clip) }
    }
}

struct ClipMenu: View {
    @EnvironmentObject var model: Model
    let clip: Clip
    let open: () -> Void

    var body: some View {
        Button(action: open) { Label("Open", systemImage: "arrow.up.left.and.arrow.down.right") }
        Button { model.copy(clip) } label: { Label("Copy", systemImage: "doc.on.doc") }
        if clip.remote {
            Button { model.get(clip) } label: { Label("Get from \(model.devices[clip.origin] ?? "computer")", systemImage: "icloud.and.arrow.down") }
        } else {
            if let image = clip.polishImage {
                Button { model.polish(PolishImage(url: image.url, redact: true)) } label: { Label("Redact", systemImage: "eye.slash") }
                Button { model.polish(image) } label: { Label("Edit", systemImage: "pencil") }
                Button { model.polishAndCopy(image) } label: { Label("Polish and Copy", systemImage: "sparkles") }
                    .disabled(model.quickPolishing)
            }
            ClipShare(clip: clip)
        }
        Button(role: .destructive) { model.delete(clip) } label: { Label("Delete", systemImage: "trash") }
    }
}

struct ClipShare: View {
    @EnvironmentObject var model: Model
    let clip: Clip

    var body: some View {
        if clip.kind == "text" {
            ShareLink(item: model.whole(clip).text) { Label("Share", systemImage: "square.and.arrow.up") }
        } else if let p = clip.file ?? clip.paths.first {
            ShareLink(item: URL(fileURLWithPath: p)) { Label("Share or Save", systemImage: "square.and.arrow.up") }
        }
    }
}

/// What the long-press shows: the item at a readable size.
struct ClipPreview: View {
    let clip: Clip

    var body: some View {
        if let p = clip.imagePath, !clip.remote {
            let size = imageSize(p)
            FillThumb(p).frame(width: size.width, height: size.height)
        } else if clip.kind == "text" {
            Text(clip.text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.read(17)).lineLimit(18)
                .padding(18).frame(width: 340, alignment: .leading)
        } else {
            VStack(spacing: 10) {
                Image(systemName: clip.remote ? "icloud.and.arrow.down" : "doc.fill").font(.system(size: 44)).foregroundStyle(Brand.tint)
                Text(clip.names).font(.subheadline).multilineTextAlignment(.center).lineLimit(6)
            }
            .padding(24).frame(width: 300)
        }
    }

    private func imageSize(_ path: String) -> CGSize {
        guard let size = ImageInfo.pixelSize(path) else { return CGSize(width: 340, height: 260) }
        let scale = min(340 / size.width, 420 / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}

/// A picture's upright size in pixels, read from its header once and remembered, so a screen can lay out at its real
/// shape before the pixels arrive.
enum ImageInfo {
    private static let sizes = NSCache<NSString, NSValue>()

    static func pixelSize(_ path: String) -> CGSize? {
        if let known = sizes.object(forKey: path as NSString) { return known.cgSizeValue }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let image = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue, width > 0,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let size = (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        sizes.setObject(NSValue(cgSize: size), forKey: path as NSString)
        return size
    }
}

/// Everything about one item: all of its text, the full picture, or its files, and where and when it came from.
struct ClipDetail: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) private var dismiss
    /// Text this long already takes a while to scroll, and a megabyte of it freezes the app.
    private static let shownLength = 20_000
    private let item: Clip
    @State private var currentHash: String
    @State private var confirmDelete = false
    /// Starts as the row's copy, so the screen never opens on "Item deleted"; the whole item replaces it at once.
    @State private var live: Clip?
    /// Counting the characters of a long text is slow, so it's done once per change, not on every redraw.
    @State private var length: Int
    @State private var counted = false

    init(clip: Clip) {
        item = clip
        _currentHash = State(initialValue: clip.hash)
        _live = State(initialValue: clip)
        _length = State(initialValue: clip.kind == "text" ? clip.text.count : 0)
    }

    var body: some View {
        Group {
            if let live {
                detail(live).id(live.hash)
            } else {
                ContentUnavailableView("Item deleted", systemImage: "trash",
                                       description: Text("This item is no longer in your ClipBubble history."))
            }
        }
        .background(Brand.background)
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(currentHash != item.hash || live?.source == "Polish" ? "Edited image" : item.look.name)
        .navigationBarTitleDisplayMode(.inline)
        .toast(model.line)
        .onChange(of: model.revision, initial: true) {
            live = model.clip(currentHash)
            if live == nil { confirmDelete = false }
            // An item's text never changes, so the whole of it is counted once.
            if !counted, let live, live.kind == "text" { length = live.text.count; counted = true }
        }
    }

    private func detail(_ clip: Clip) -> some View {
        let device = clip.origin.isEmpty ? "This iPhone" : model.devices[clip.origin] ?? "computer"
        let image = clip.polishImage
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack { detailActions(clip, image: image, device: device, fitsRow: false) }
                }
                if let t = model.transfers[clip.hash] { TransferRow(hash: clip.hash, transfer: t).brandCard() }
                content(clip, device: device)
                details(clip, device: device)
            }
            .padding()
        }
        .toolbar {
            if !clip.remote {
                ToolbarItem(placement: .topBarTrailing) {
                    if clip.kind == "text" {
                        ShareLink(item: model.whole(clip).text)
                    } else if let p = clip.file ?? clip.paths.first {
                        ShareLink(item: URL(fileURLWithPath: p))
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }.accessibilityLabel("Delete")
            }
        }
        .confirmationDialog("Delete this item from ClipBubble everywhere?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.delete(clip); dismiss() }
        }
        .safeAreaInset(edge: .bottom) {
            if !dynamicTypeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    HStack { detailActions(clip, image: image, device: device, fitsRow: true) }
                    VStack { detailActions(clip, image: image, device: device, fitsRow: false) }
                }
                .padding(.horizontal).padding(.bottom, 8)
                .background(Brand.background)
            }
        }
    }

    private func edit(_ image: PolishImage, redact: Bool = false) {
        model.polish(PolishImage(url: image.url, redact: redact) { saved in
            // Share, Copy, Delete and subsequent history refreshes must all address this exact export.
            currentHash = saved.hash
            live = saved
            confirmDelete = false
        })
    }

    @ViewBuilder private func detailActions(_ clip: Clip, image: PolishImage?, device: String, fitsRow: Bool) -> some View {
        if let image {
            Button { edit(image, redact: true) } label: {
                Label("Redact", systemImage: "eye.slash").fixedSize(horizontal: fitsRow, vertical: true)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(MobileButton())
            Menu {
                Button { edit(image) } label: { Label("Edit image", systemImage: "pencil") }
                Button { model.polishAndCopy(image) } label: { Label("Polish and copy", systemImage: "sparkles") }
                    .disabled(model.quickPolishing)
            } label: {
                Label("Edit", systemImage: "slider.horizontal.3").fixedSize(horizontal: fitsRow, vertical: true)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(MobileButton(primary: false))
        }
        Button { model.copy(clip) } label: {
            Label(clip.remote ? "Get from \(device)" : "Copy", systemImage: clip.remote ? "icloud.and.arrow.down" : "doc.on.doc")
                .fixedSize(horizontal: fitsRow && image != nil, vertical: true)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(MobileButton(primary: image == nil))
    }

    @ViewBuilder private func content(_ clip: Clip, device: String) -> some View {
        if let p = clip.imagePath, !clip.remote {
            ZoomableImage(path: p)
        } else if clip.kind == "text" {
            VStack(alignment: .leading, spacing: 12) {
                let shown = clip.text.prefix(Self.shownLength)
                Text(String(shown)).font(.read(17)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if shown.endIndex < clip.text.endIndex {
                    Text("Showing the start of it. Copy and Share take all of it.").font(.footnote).foregroundStyle(.secondary)
                }
                if clip.look == .link, let url = URL(string: clip.text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    Link(destination: url) { Label("Open link", systemImage: "safari") }.font(.label(16))
                }
            }
            .brandCard()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if clip.remote {
                    Label("Still on \(device). Get it to open or share it here.", systemImage: "icloud.and.arrow.down")
                        .foregroundStyle(.secondary)
                }
                ForEach(clip.kind == "image" ? [clip.file ?? "Image"] : clip.paths, id: \.self) { p in
                    HStack(spacing: 12) {
                        Image(systemName: "doc.fill").font(.title2).foregroundStyle(Brand.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text((p as NSString).lastPathComponent).font(.read(17)).lineLimit(2)
                            if let size = fileSize(p) { Text(size).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .brandCard()
        }
    }

    private func details(_ clip: Clip, device: String) -> some View {
        VStack(spacing: 0) {
            row("From", device)
            Divider()
            row("Source", clip.source)
            Divider()
            row("Saved", clip.created.formatted(date: .abbreviated, time: .shortened))
            if clip.kind == "text" {
                Divider()
                row("Length", length == 1 ? "1 character" : "\(length.formatted()) characters")
            }
        }
        .brandCard(padding: 0)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.read(14, relativeTo: .subheadline)).foregroundStyle(Brand.muted)
            Spacer()
            Text(value).font(.label(15, relativeTo: .subheadline)).foregroundStyle(Brand.text).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func fileSize(_ p: String) -> String? {
        guard let n = (try? FileManager.default.attributesOfItem(atPath: p)[.size] as? NSNumber)?.int64Value else { return nil }
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}

/// Pinch and pan to inspect an image, then double-tap to fit it back on screen.
struct ZoomableImage: View {
    let path: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                ImageScrollView(image: image)
                    .aspectRatio(image.size, contentMode: .fit)
                    .accessibilityLabel("Image")
                    .accessibilityHint("Pinch to zoom. Double-tap to reset.")
                    .transition(.opacity)
            } else {
                // Already the picture's shape, so nothing jumps when it arrives.
                Color(.tertiarySystemFill)
                    .aspectRatio(ImageInfo.pixelSize(path).map { $0.width / $0.height } ?? 4 / 3, contentMode: .fit)
                    .overlay { ProgressView() }
            }
        }
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .task(id: path) {
            image = Thumbnails.cached(path, pixels: 2400)
            if image == nil {
                let loaded = await Thumbnails.load(path, pixels: 2400)
                if !Task.isCancelled { image = loaded }
            }
        }
    }
}

private struct ImageScrollView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        let imageView = context.coordinator.imageView
        scroll.delegate = context.coordinator
        scroll.maximumZoomScale = 4
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.panGestureRecognizer.isEnabled = false
        scroll.contentInsetAdjustmentBehavior = .never
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        let reset = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.resetZoom(_:)))
        reset.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(reset)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        let imageView = context.coordinator.imageView
        if imageView.image !== image {
            scroll.setZoomScale(1, animated: false)
            imageView.image = image
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        let imageView = UIImageView()

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            // At fit size, leave vertical scrolling to the detail screen.
            let zoomed = scrollView.zoomScale > scrollView.minimumZoomScale
            if scrollView.panGestureRecognizer.isEnabled != zoomed { scrollView.panGestureRecognizer.isEnabled = zoomed }
        }

        @objc func resetZoom(_ tap: UITapGestureRecognizer) {
            guard let scroll = tap.view as? UIScrollView else { return }
            scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
        }
    }
}

extension Clip {
    var names: String {
        kind == "image" ? "Image" : paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
    }

    /// What VoiceOver reads for an item.
    var spoken: String {
        let what = kind == "text" ? String(text.prefix(300)) : kind == "image" ? "Image" : "File, \(names)"
        return remote ? "\(what), still on another device" : what
    }
}

/// A file on its way, with how far along it is and a way to stop it.
struct TransferRow: View {
    let hash: String
    let transfer: Transfer

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(transfer.sending ? "Sending to \(transfer.peer)" : "Getting from \(transfer.peer)")
                    Spacer()
                    Text(transfer.fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.subheadline)
                ProgressView(value: transfer.fraction).tint(Brand.tint)
            }
            .accessibilityElement(children: .combine)
            Button("Cancel") { SyncEngine.shared.cancelTransfer(hash) }.buttonStyle(.borderless).font(.subheadline)
        }
    }
}
