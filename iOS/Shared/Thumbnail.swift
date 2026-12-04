import ImageIO
import SwiftUI
import UIKit

/// Small copies of history images, made off the main thread and kept in memory. A full Mac screenshot decodes to
/// about 22 MB, which stalls scrolling and can push the keyboard past its memory limit.
enum Thumbnails {
    /// Capped well under the keyboard's memory limit; a 540-pixel thumbnail costs about 1 MB.
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        let isExtension = Bundle.main.bundleURL.pathExtension == "appex"
        c.totalCostLimit = (isExtension ? 8 : 32) << 20
        return c
    }()

    /// Decodes in progress, so a row and its long-press preview asking for the same picture decode it once.
    private static let lock = NSLock()
    private static var loading: [NSString: Task<UIImage?, Never>] = [:]

    static func cached(_ path: String, pixels: Int) -> UIImage? { cache.object(forKey: key(path, pixels)) }

    /// No side longer than `pixels`.
    static func load(_ path: String, pixels: Int) async -> UIImage? {
        await shared(key(path, pixels)) { decode(path, longest: pixels) }
    }

    static func cached(_ path: String, filling box: CGSize) -> UIImage? {
        guard let k = key(path, box) else { return nil }
        return cache.object(forKey: k)
    }

    /// Exactly what shows in a `box` (in pixels) the picture fills: decoded at the size the box needs and cut to its
    /// shape. A phone screenshot shown across a wide row stays sharp, and the copy kept is no bigger than the box.
    static func load(_ path: String, filling box: CGSize) async -> UIImage? {
        guard let k = key(path, box) else { return nil }
        let box = CGSize(width: bucket(box.width), height: bucket(box.height))
        return await shared(k) { fill(path, box: box) }
    }

    private static func shared(_ key: NSString, _ make: @escaping @Sendable () -> UIImage?) async -> UIImage? {
        if let img = cache.object(forKey: key) { return img }
        let task = lock.withLock {
            if let running = loading[key] { return running }
            let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
                let img = autoreleasepool { make() }
                if let img, let cg = img.cgImage { cache.setObject(img, forKey: key, cost: cg.bytesPerRow * cg.height) }
                lock.withLock { loading[key] = nil }
                return img
            }
            loading[key] = task
            return task
        }
        return await task.value
    }

    private static let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary

    private static func decode(_ path: String, longest: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, sourceOptions),
              let cg = thumbnail(src, longest: longest) else { return nil }
        return UIImage(cgImage: cg)
    }

    private static func thumbnail(_ src: CGImageSource, longest: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(longest, 1),
        ] as CFDictionary)
    }

    private static func fill(_ path: String, box: CGSize) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, sourceOptions),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var w = (props[kCGImagePropertyPixelWidth] as? NSNumber).map({ CGFloat($0.doubleValue) }), w > 0,
              var h = (props[kCGImagePropertyPixelHeight] as? NSNumber).map({ CGFloat($0.doubleValue) }), h > 0
        else { return nil }
        if let o = props[kCGImagePropertyOrientation] as? NSNumber, (5...8).contains(o.intValue) { swap(&w, &h) }
        // Just big enough to cover the box, never bigger than the picture itself.
        let scale = min(1, max(box.width / w, box.height / h))
        guard let decoded = thumbnail(src, longest: Int((max(w, h) * scale).rounded(.up))) else { return nil }
        let iw = CGFloat(decoded.width), ih = CGFloat(decoded.height), aspect = box.width / box.height
        let cw = min(iw, (ih * aspect).rounded()), ch = min(ih, (iw / aspect).rounded())
        guard cw < iw - 1 || ch < ih - 1 else { return UIImage(cgImage: decoded) }
        // Drawn into a buffer of its own: a cropped CGImage would keep the whole decode alive.
        let space = decoded.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: Int(cw), height: Int(ch), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return UIImage(cgImage: decoded) }
        ctx.interpolationQuality = .high
        ctx.draw(decoded, in: CGRect(x: -((iw - cw) / 2).rounded(), y: -((ih - ch) / 2).rounded(), width: iw, height: ih))
        return ctx.makeImage().map { UIImage(cgImage: $0) } ?? UIImage(cgImage: decoded)
    }

    private static func key(_ path: String, _ pixels: Int) -> NSString { "\(pixels):\(path)" as NSString }

    /// Box sizes snap to a coarse grid so a row a point wider doesn't decode again.
    private static func key(_ path: String, _ box: CGSize) -> NSString? {
        guard box.width >= 1, box.height >= 1 else { return nil }
        return "fill:\(Int(bucket(box.width)))x\(Int(bucket(box.height))):\(path)" as NSString
    }

    private static func bucket(_ v: CGFloat) -> CGFloat { (v / 16).rounded(.up) * 16 }
}

/// An image from the history at thumbnail size, with a plain placeholder while it loads.
struct Thumb: View {
    let path: String
    let pixels: Int
    @State private var image: UIImage?

    init(_ path: String, pixels: Int) {
        self.path = path
        self.pixels = pixels
        _image = State(initialValue: Thumbnails.cached(path, pixels: pixels))
    }

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().transition(.opacity) } else { Color(.tertiarySystemFill) }
        }
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: path) { if image == nil { image = await Thumbnails.load(path, pixels: pixels) } }
    }
}

/// An image from the history that fills whatever frame it's given, decoded at that frame's size so it stays sharp,
/// and cut to it so it costs no more memory than it shows.
struct FillThumb: View {
    let path: String

    init(_ path: String) { self.path = path }

    var body: some View {
        GeometryReader { geo in FillThumbBody(path: path, size: geo.size) }
    }
}

private struct FillThumbBody: View {
    let path: String
    let size: CGSize
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?

    private var box: CGSize { CGSize(width: size.width * scale, height: size.height * scale) }

    var body: some View {
        ThumbImage(image: image ?? Thumbnails.cached(path, filling: box))
            .frame(width: size.width, height: size.height)
            .clipped()
            .task(id: "\(path)|\(Int(box.width))x\(Int(box.height))") {
                if let hit = Thumbnails.cached(path, filling: box) { image = hit; return }
                guard box.width >= 1, box.height >= 1 else { return }
                let loaded = await Thumbnails.load(path, filling: box)
                if !Task.isCancelled { image = loaded }
            }
    }
}

/// The picture, faded in when it arrives instead of popping over the placeholder.
private struct ThumbImage: View {
    let image: UIImage?

    var body: some View {
        ZStack {
            Color(.tertiarySystemFill)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: image != nil)
    }
}
