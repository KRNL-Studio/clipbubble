import AppKit
import CoreImage
import QuartzCore

// The editor's canvas: shows the polished picture, and draws, selects, moves and resizes marks on it.
// The background, frame and shadow come from the renderer as one image; marks are drawn live on top
// with the same painter the export uses, so nothing shifts between the editor and the copy.

enum PolishTool: String, CaseIterable, Identifiable {
    case select, crop, arrow, line, rect, ellipse, pen, marker, text, step, measure, loupe, highlight, redact, pick
    var id: String { rawValue }

    var title: String {
        switch self {
        case .select: return "Select"
        case .crop: return "Crop"
        case .arrow: return "Arrow"
        case .line: return "Line"
        case .rect: return "Box"
        case .ellipse: return "Ellipse"
        case .pen: return "Pen"
        case .text: return "Text"
        case .step: return "Step"
        case .measure: return "Measure"
        case .highlight: return "Spotlight"
        case .marker: return "Highlighter"
        case .loupe: return "Magnifier"
        case .redact: return "Redact"
        case .pick: return "Click to Redact"
        }
    }

    var key: Character {
        switch self {
        case .select: return "v"
        case .crop: return "c"
        case .arrow: return "a"
        case .line: return "l"
        case .rect: return "r"
        case .ellipse: return "o"
        case .pen: return "p"
        case .text: return "t"
        case .step: return "n"
        case .measure: return "m"
        case .highlight: return "h"
        case .marker: return "k"
        case .loupe: return "z"
        case .redact: return "b"
        case .pick: return "x"
        }
    }

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .crop: return "crop"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rect: return "rectangle"
        case .ellipse: return "circle"
        case .pen: return "scribble"
        case .text: return "textformat"
        case .step: return "1.circle"
        case .measure: return "ruler"
        case .highlight: return "light.max"
        case .marker: return "highlighter"
        case .loupe: return "plus.magnifyingglass"
        case .redact: return "eye.slash"
        case .pick: return "hand.point.up.left.and.text"
        }
    }

    var kind: Mark.Kind? { Mark.Kind(rawValue: rawValue) }

    /// The toolbar's groups.
    static let groups: [[PolishTool]] = [[.select, .crop], [.arrow, .line, .rect, .ellipse, .pen], [.text, .step, .marker], [.loupe, .highlight, .measure]]
}

/// Where the picture sits in the view, and how big.
struct Geometry: Equatable {
    var origin: CGPoint
    var layout: PolishLayout
    var crop: CGRect

    func view(_ p: CGPoint) -> CGPoint {
        let c = layout.toCanvas(p, crop: crop)
        return CGPoint(x: c.x + origin.x, y: c.y + origin.y)
    }

    func source(_ v: CGPoint) -> CGPoint { layout.toSource(CGPoint(x: v.x - origin.x, y: v.y - origin.y), crop: crop) }

    func view(_ r: CGRect) -> CGRect {
        guard r.hasFiniteBounds else { return .null }
        let a = view(r.origin), b = view(CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    func rotationTransform(for mark: Mark) -> CGAffineTransform {
        guard mark.rotation != 0 else { return .identity }
        return mark.rotationTransform(around: view(mark.rotationCenter), aspect: layout.pixelAspect(crop: crop))
    }

    var canvasRect: CGRect { CGRect(origin: origin, size: layout.canvas) }

    static func lerp(_ a: Geometry, _ b: Geometry, _ t: CGFloat) -> Geometry {
        func l(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * t }
        func p(_ x: CGPoint, _ y: CGPoint) -> CGPoint { CGPoint(x: l(x.x, y.x), y: l(x.y, y.y)) }
        func r(_ x: CGRect, _ y: CGRect) -> CGRect { CGRect(x: l(x.minX, y.minX), y: l(x.minY, y.minY), width: l(x.width, y.width), height: l(x.height, y.height)) }
        var g = b
        g.origin = p(a.origin, b.origin)
        g.layout.canvas = CGSize(width: l(a.layout.canvas.width, b.layout.canvas.width), height: l(a.layout.canvas.height, b.layout.canvas.height))
        g.layout.card = r(a.layout.card, b.layout.card)
        g.layout.image = r(a.layout.image, b.layout.image)
        g.layout.titleBar = l(a.layout.titleBar, b.layout.titleBar)
        g.layout.radius = l(a.layout.radius, b.layout.radius)
        g.layout.rim = l(a.layout.rim, b.layout.rim)
        // Scale follows the image's width, so marks stay pinned to it while it moves.
        g.layout.scale = g.layout.image.width / max(b.crop.width, 1)
        g.layout.image.size.height = max(1, b.crop.height * g.layout.scale)
        return g
    }
}

final class PolishCanvas: NSView, NSTextViewDelegate {
    weak var model: PolishModel? {
        didSet { model?.changedOnCanvas = { [weak self] in self?.needsLayout = true } }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // What's on screen. `shown` animates toward the target when the style or zoom changes.
    private var shown: Geometry?
    var geometry: Geometry? { shown }
    /// `reshape` is a change of style or crop: until the new base lands, the canvas draws a live stand-in.
    private var anim: (from: Geometry, to: Geometry, start: CFTimeInterval, reshape: Bool)?
    private var base: CGImage?
    private var baseKey: BaseKey?, wantedKey: BaseKey?
    private var baseWork: DispatchWorkItem?
    private var generation = 0
    /// A render skipped while a gesture was under way, owed when it ends.
    private var deferredBase = false
    /// The live stand-in was on screen last frame; the rendered base fades in over it.
    private var drewLive = false, fading = false, fadeStart: CFTimeInterval = 0
    /// A tiny blurred copy of the screenshot, for a blurred background's stand-in.
    private var backdrop: (crop: CGRect, image: CGImage)?, backdropPending: CGRect?
    private var link: CADisplayLink?
    private var last: (style: PolishStyle, crop: CGRect, tool: PolishTool, zoom: CGFloat, pan: CGPoint)?
    /// Until then, zoom changes snap instead of gliding: a pinch or scroll follows the fingers exactly.
    private var snapUntil: CFTimeInterval = 0
    private var wasCopied = false, copyFlash: CFTimeInterval?
    private static let renderQueue = DispatchQueue(label: "polish.render", qos: .userInteractive)

    struct BaseKey: Equatable {
        let style: PolishStyle
        let crop: CGRect
        let scale: CGFloat
        private let redactions: [MarkPainter.Redaction]

        init(doc: PolishDoc, source: CGImage, scale: CGFloat) {
            style = doc.style
            crop = doc.crop
            self.scale = scale
            // Blurred padding reads the same masked pixels as the renderer.
            redactions = style.background == .blurred ? MarkPainter.redactions(doc.marks, in: crop, source: source) : []
        }

        /// Draws the same card in the same place: only the pixel density or the blurred padding's masks differ.
        func sameShape(_ other: BaseKey) -> Bool { style == other.style && crop == other.crop }
    }

    private enum Handle: Equatable { case point(Int), box(Int, Int), rotation }
    private enum Drag {
        case none
        case create(Mark, CGPoint)
        /// The mark as it was when the drag began, and where the drag began.
        case move(Mark, CGPoint)
        case handle(Mark, Handle, CGPoint)
        case pan(CGPoint)
        case cropNew(CGPoint), cropMove(CGPoint), cropHandle(Int, Int, CGRect)
        /// Click to redact: where it started in source pixels and in the view, whether ⌥ was down, and the band once it's a drag.
        case pick(CGPoint, CGPoint, Bool, CGRect?)
    }
    private var drag = Drag.none
    private var recorded = false
    private var creationBefore: PolishDoc?
    /// The pointer has left the slop circle, so this press is a drag and not a wobbly click.
    private var armed = false
    private var downView: CGPoint = .zero
    /// Where the pointer is during a drag, in the view and in source pixels.
    private var dragPointer: (view: CGPoint, source: CGPoint)?
    /// A live readout beside the pointer: an angle, a size, a length.
    private var hud: String?
    /// A pointer gesture or a pinch is under way: renders that don't change the picture's shape wait for it to end.
    private var interacting = false {
        didSet { if oldValue && !interacting { flushDeferredBase() } }
    }
    private var pinching = false {
        didSet { if oldValue && !pinching { flushDeferredBase() } }
    }
    /// Only while a button is really down, so a press whose mouse-up went elsewhere can't hold renders back.
    private var gestureUnderway: Bool { pinching || inLiveResize || (interacting && NSEvent.pressedMouseButtons != 0) }

    // Hover feedback for the select tool.
    private var hoverMark: UUID?
    private var hoverHandle: Handle?

    // In-place text editing.
    private var editor: NSTextView?
    private var editingID: UUID?
    private var editingNew = false
    private var editingBefore = ""

    private let animDuration: CFTimeInterval = 0.24, fadeDuration: CFTimeInterval = 0.16, copyFlashDuration: CFTimeInterval = 0.38

    // Click to redact. The hover box glides toward what's under the pointer; covers flash as they go on and off.
    private var pickShown: [RedactElement]?
    private var pickAppear: CFTimeInterval = 0
    private var pointer: CGPoint?
    private var hoverTarget: RedactPick.Hit?, hoverShown: CGRect?, hoverAlpha: CGFloat = 0, hoverCovering = true
    private var bandPreview: [CGRect] = []
    private var flashes: [(rect: CGRect, start: CFTimeInterval, adding: Bool)] = []
    private var lastTick: CFTimeInterval = 0
    private let outlineFade: CFTimeInterval = 0.32, flashDuration: CFTimeInterval = 0.42
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    // MARK: Sync

    /// Once a frame, however many times the model changed.
    override func layout() {
        super.layout()
        sync()
    }

    /// Catches up with the model.
    func sync() {
        guard let m = model else { return }
        let now = (m.doc.style, m.doc.crop, m.tool, m.zoom, m.pan)
        let reshape = last.map { $0.style != now.0 || $0.crop != now.1 } ?? false
        let zoomed = last.map { $0.zoom != now.3 } ?? false
        let toolSwitch = last.map { ($0.tool == .crop) != (now.2 == .crop) } ?? false
        last = now
        let glide = (reshape || (zoomed && CACurrentMediaTime() > snapUntil)) && !toolSwitch && !reduceMotion
        relayout(animated: glide, reshape: reshape)
        requestBase()
        if let id = editingID, m.mark(id) == nil { endTextEdit(commit: false) }
        if let id = hoverMark, m.mark(id) == nil || m.tool != .select { hoverMark = nil }
        if m.selection == nil { hoverHandle = nil }
        layoutEditor()
        syncPick(m)
        if m.copied != wasCopied {
            wasCopied = m.copied
            // A quick bright wash over the card says the picture went to the clipboard.
            if m.copied && !reduceMotion { copyFlash = CACurrentMediaTime(); startLink() }
        }
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        relayout(animated: false)
        requestBase()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        flushDeferredBase()
    }

    /// Everything here is 8 bits a color. Left alone, macOS would draw it all in 16 on a wide-color display.
    override func makeBackingLayer() -> CALayer {
        let layer = super.makeBackingLayer()
        layer.contentsFormat = .RGBA8Uint
        layer.drawsAsynchronously = true
        return layer
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestBase()
    }

    /// The document being shown: in crop mode, the whole screenshot with no style.
    private var shownDoc: PolishDoc? {
        guard let m = model else { return nil }
        guard m.tool == .crop else { return m.doc }
        var d = m.doc
        d.crop = CGRect(x: 0, y: 0, width: m.source.width, height: m.source.height)
        d.style = PolishPreset.builtIn[0].style
        return d
    }

    /// The scale that fits the whole picture in the view, with a margin.
    private func fitScale(_ d: PolishDoc) -> CGFloat {
        let one = PolishLayout(doc: d, scale: 1)
        return max(0.01, min((bounds.width - 72) / one.canvas.width, (bounds.height - 60) / one.canvas.height, 1))
    }

    private func target() -> Geometry? {
        guard let m = model, let d = shownDoc, d.crop.hasFiniteBounds, !d.crop.isEmpty,
              bounds.hasFiniteBounds, bounds.width > 40, bounds.height > 40 else { return nil }
        let L = PolishLayout(doc: d, scale: fitScale(d) * m.zoom)
        let origin = CGPoint(x: ((bounds.width - L.canvas.width) / 2 + m.pan.x).rounded(),
                             y: ((bounds.height - L.canvas.height) / 2 + m.pan.y).rounded())
        guard origin.hasFiniteCoordinates, L.card.hasFiniteBounds, L.image.hasFiniteBounds,
              L.scale.isFinite, L.scale > 0 else { return nil }
        return Geometry(origin: origin, layout: L, crop: d.crop)
    }

    private func relayout(animated: Bool, reshape: Bool = false) {
        guard let t = target() else { shown = nil; anim = nil; needsDisplay = true; return }
        if animated, let s = shown, s != t {
            anim = (s, t, CACurrentMediaTime(), reshape || (anim?.reshape ?? false))
            startLink()
        } else if let a = anim, a.to == t {
            // Something else changed (a toast, the thumbnails, the selection): let the glide land where it was going.
        } else {
            anim = nil
            shown = t
        }
        needsDisplay = true
    }

    // MARK: Zoom and pan

    /// Keeps a zoomed picture from sliding off: a margin of it always stays in view.
    private func clampedPan(_ pan: CGPoint) -> CGPoint {
        guard let m = model, m.zoom > 1, let d = shownDoc, pan.hasFiniteCoordinates else { return .zero }
        let one = PolishLayout(doc: d, scale: 1).canvas, k = fitScale(d) * m.zoom
        let mx = max(0, (one.width * k - bounds.width) / 2 + 48), my = max(0, (one.height * k - bounds.height) / 2 + 48)
        return CGPoint(x: min(mx, max(-mx, pan.x)), y: min(my, max(-my, pan.y)))
    }

    /// ⌘+ and ⌘−: a glide in or out around the middle of the view, never losing the picture.
    func zoomStep(in zoomIn: Bool) {
        guard let m = model else { return }
        zoom(to: zoomIn ? m.zoom * 1.25 : m.zoom / 1.25, at: CGPoint(x: bounds.midX, y: bounds.midY), glide: true)
    }

    /// Zooms to `level`, keeping the pixel under `anchor` (a point in the view) where it is.
    private func zoom(to level: CGFloat, at anchor: CGPoint?, glide: Bool = false) {
        guard let m = model, level.isFinite, level > 0 else { return }
        let fixed = anchor.flatMap { v in target().map { (source: $0.source(v), view: v) } }
        if !glide { snapUntil = CACurrentMediaTime() + 0.05 }
        // Arithmetic drift shouldn't leave the label at 100% instead of Fit.
        m.zoom = abs(level - 1) < 0.0001 ? 1 : min(8, max(0.25, level))
        guard m.zoom > 1 else {
            if m.pan != .zero { m.pan = .zero }
            return
        }
        var pan = m.pan
        if let fixed, fixed.source.hasFiniteCoordinates, let after = target() {
            let now = after.view(fixed.source)
            pan.x += fixed.view.x - now.x
            pan.y += fixed.view.y - now.y
        }
        let clamped = clampedPan(pan)
        if clamped != m.pan { m.pan = clamped }
    }

    override func magnify(with e: NSEvent) {
        guard let m = model else { return }
        if e.phase == .began || e.phase == .changed { pinching = true }
        zoom(to: m.zoom * (1 + e.magnification), at: point(e))
        if e.phase == .ended || e.phase == .cancelled || e.phase.isEmpty {
            // Let go near fit: settle on it, centred.
            if abs(m.zoom - 1) < 0.06 && m.zoom != 1 { m.zoom = 1; m.pan = .zero }
            pinching = false
        }
    }

    /// A two-finger double tap toggles between fit and a close look at what's under the pointer.
    override func smartMagnify(with e: NSEvent) {
        guard let m = model else { return }
        if m.zoom > 1.01 { m.zoom = 1; m.pan = .zero } else { zoom(to: 2.5, at: point(e), glide: true) }
    }

    override func scrollWheel(with e: NSEvent) {
        guard let m = model else { return }
        let precise = e.hasPreciseScrollingDeltas
        if e.modifierFlags.contains(.command) {
            // Trackpads send many small deltas, wheels a few big notches.
            zoom(to: m.zoom * exp(e.scrollingDeltaY * (precise ? 0.01 : 0.08)), at: point(e))
        } else if m.zoom > 1 {
            let k: CGFloat = precise ? 1 : 12
            let pan = clampedPan(CGPoint(x: m.pan.x + e.scrollingDeltaX * k, y: m.pan.y + e.scrollingDeltaY * k))
            if pan != m.pan { m.pan = pan }
        } else {
            super.scrollWheel(with: e)
        }
    }

    // MARK: Base image

    private func currentBaseKey() -> BaseKey? {
        guard let m = model, let t = target() else { return nil }
        // Enough pixels for this screen, rounded up so a live resize doesn't re-render every frame.
        let backing = window?.backingScaleFactor ?? 2
        let wanted = t.layout.scale / max(PolishLayout(doc: m.doc, scale: 1).scale, 0.0001) * backing
        let scale = min(1, max(0.1, (wanted * 8).rounded(.up) / 8))
        return BaseKey(doc: m.doc, source: m.source, scale: scale)
    }

    private func cancelBaseRequest() {
        baseWork?.cancel()
        baseWork = nil
        wantedKey = nil
        generation += 1
    }

    private func flushDeferredBase() {
        guard deferredBase else { return }
        deferredBase = false
        requestBase()
    }

    private func requestBase() {
        guard let m = model, let key = currentBaseKey(), key != wantedKey else { return }
        // Undo can land on the image we already have while another render is pending.
        if wantedKey != nil { cancelBaseRequest() }
        guard key != baseKey else { return }
        // Mid-gesture, a base of the right shape is good enough: dragging a mask over a blurred background, pinching
        // or resizing the window would otherwise re-render the whole picture on every event. One render when it ends.
        if base != nil, let have = baseKey, have.sameShape(key), gestureUnderway {
            deferredBase = true
            return
        }
        wantedKey = key
        let gen = generation, doc = m.doc, src = m.source, picture = m.picture!
        let work = DispatchWorkItem { [weak self] in
            let img = PolishRenderer.render(doc, source: src, scale: key.scale, marks: false, picture: picture.colors)
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                self.baseWork = nil
                self.wantedKey = nil
                guard self.currentBaseKey() == key else { self.requestBase(); return }
                guard let img else { return }
                self.base = img
                self.baseKey = key
                self.needsDisplay = true
            }
        }
        baseWork = work
        PolishCanvas.renderQueue.async(execute: work)
    }

    /// The tiny blurred backdrop for a crop, made in the background the first time it's needed.
    private func blurredBackdrop(_ m: PolishModel, crop: CGRect) -> CGImage? {
        if let b = backdrop, b.crop == crop { return b.image }
        guard backdropPending != crop else { return nil }
        backdropPending = crop
        let preview = m.preview, r = previewRect(m, crop)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let small = (preview.cropping(to: r) ?? preview).thumbnailed(maxSide: 120)
            let ci = CIImage(cgImage: small)
            let sigma = CGFloat(max(small.width, small.height)) * 0.045
            let out = PolishRenderer.ci.createCGImage(ci.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: ci.extent),
                                                      from: ci.extent)
            DispatchQueue.main.async {
                guard let self, self.backdropPending == crop else { return }
                self.backdropPending = nil
                if let out { self.backdrop = (crop, out); self.needsDisplay = true }
            }
        }
        return nil
    }

    func detach() {
        model = nil
        cancelBaseRequest()
        deferredBase = false
        interacting = false
        pinching = false
        link?.invalidate()
        link = nil
        anim = nil
        base = nil
        baseKey = nil
        backdrop = nil
        backdropPending = nil
        creationBefore = nil
        drag = .none
        dragPointer = nil
        pickShown = nil
        flashes.removeAll()
        hoverTarget = nil
        bandPreview = []
    }

    // MARK: Animation

    private func startLink() {
        guard link == nil else { return }
        link = displayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        if let a = anim {
            let t = min(1, (now - a.start) / animDuration)
            // Ease out: quick to respond, gentle to land.
            let e = 1 - pow(1 - t, 3)
            shown = Geometry.lerp(a.from, a.to, CGFloat(e))
            if t >= 1 { anim = nil; shown = a.to; window?.invalidateCursorRects(for: self) }
            layoutEditor()
        }
        if fading, now - fadeStart >= fadeDuration { fading = false }
        if let f = copyFlash, now - f >= copyFlashDuration { copyFlash = nil }
        let picking = tickPick(now)
        needsDisplay = true
        if anim == nil && !fading && copyFlash == nil && !picking { link?.invalidate(); link = nil }
    }

    // MARK: Drawing

    override func draw(_ dirty: NSRect) {
        guard let m = model, m.pictureReady, let g = shown, let ctx = NSGraphicsContext.current?.cgContext else { return }
        if m.tool == .crop { drawCrop(m, g, ctx); drawLoupe(m, g, ctx); return }
        let canvas = g.canvasRect
        if m.doc.style.background == .none { drawChecker(in: g.view(g.crop).intersection(canvas), ctx) }
        if let b = base, let k = baseKey, k.style == m.doc.style, k.crop == m.doc.crop, !(anim?.reshape ?? false) {
            if drewLive, !fading, !reduceMotion { fading = true; fadeStart = CACurrentMediaTime(); startLink() }
            drewLive = false
            let t = fading ? min(1, (CACurrentMediaTime() - fadeStart) / fadeDuration) : 1
            if t < 1 { drawLive(m, g, ctx); ctx.setAlpha(CGFloat(t)) }
            PolishRenderer.drawImage(b, in: canvas, ctx: ctx)
            ctx.setAlpha(1)
        } else {
            // The rendered picture is for another style or crop. Draw a quick one that matches the geometry exactly,
            // so sliders and presets answer on the very next frame and marks never drift off their pixels.
            drawLive(m, g, ctx)
            drewLive = true
        }
        drawMarks(m, g, ctx)
        drawCopyFlash(m, g, ctx)
        if m.tool == .pick { drawPick(m, g, ctx) }
        drawHover(m, g, ctx)
        drawSelection(m, g, ctx)
        drawLoupe(m, g, ctx)
        if let hud, let v = dragPointer?.view { drawPill(hud, at: CGPoint(x: v.x, y: v.y + 22), ctx) }
    }

    private func drawMarks(_ m: PolishModel, _ g: Geometry, _ ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: g.origin.x, y: g.origin.y)
        let L = g.layout
        ctx.addPath(L.outline())
        ctx.clip()
        var doc = m.doc
        doc.crop = g.crop
        MarkPainter.draw(doc.marks, doc: doc, source: m.source, layout: L, in: ctx)
        ctx.restoreGState()
    }

    /// A rounded rect whose corners always fit, even mid-animation.
    private func roundedPath(_ r: CGRect, _ radius: CGFloat) -> CGPath {
        let c = max(0, min(radius, r.width / 2, r.height / 2))
        return CGPath(roundedRect: r, cornerWidth: c, cornerHeight: c, transform: nil)
    }

    /// A stand-in for the rendered picture, drawn straight from the style: background, a soft shadow, the title bar
    /// and the screenshot. Cheap enough to draw every frame of a slider drag.
    private func drawLive(_ m: PolishModel, _ g: Geometry, _ ctx: CGContext) {
        let style = m.doc.style, L = g.layout, canvas = g.canvasRect
        let card = L.card.offsetBy(dx: g.origin.x, dy: g.origin.y)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: canvas)
        if !PolishRenderer.paintBackground(style, picture: m.pictureColors, in: canvas, ctx: ctx, quick: true) {
            if let b = blurredBackdrop(m, crop: g.crop) {
                let k = max(canvas.width / CGFloat(b.width), canvas.height / CGFloat(b.height))
                let w = CGFloat(b.width) * k, h = CGFloat(b.height) * k
                ctx.interpolationQuality = .medium
                PolishRenderer.drawImage(b, in: CGRect(x: canvas.midX - w / 2, y: canvas.midY - h / 2, width: w, height: h), ctx: ctx)
            } else {
                ctx.setFillColor(gray: 0.4, alpha: 1)
                ctx.fill(canvas)
            }
            ctx.setFillColor(gray: 0, alpha: 0.18)
            ctx.fill(canvas)
        }
        var here = L
        here.card = card
        if style.shadow > 0, !style.isPlain, style.background != .none {
            // A few soft rings stand in for the real Gaussian shadow, which is too slow to draw every frame.
            let s = style.shadow, d = max(card.width, card.height)
            let spread = d * 0.05 * s, drop = d * 0.012 * s, alpha = 0.25 + 0.3 * s, steps = 12
            var fallen = here
            fallen.card = card.offsetBy(dx: 0, dy: drop)
            ctx.saveGState()
            if L.rim > 0 { ctx.addRect(canvas); ctx.addPath(here.outline(L.rim)); ctx.clip(using: .evenOdd) }
            for i in 0..<steps {
                ctx.addPath(fallen.outline(L.rim + spread * CGFloat(steps - i) / CGFloat(steps)))
                ctx.setFillColor(gray: 0, alpha: alpha / CGFloat(steps))
                ctx.fillPath()
            }
            ctx.restoreGState()
        }
        PolishRenderer.drawRim(style, in: ctx, L: here)
        let cardPath = here.outline()
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()
        if L.titleBar > 0 {
            let bar = CGRect(x: card.minX, y: card.minY, width: card.width, height: L.titleBar)
            ctx.setFillColor(style.frame == .dark ? CGColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1)
                                                  : CGColor(srgbRed: 0.93, green: 0.93, blue: 0.94, alpha: 1))
            ctx.fill(bar)
            let dot = L.titleBar * 0.42, gap = dot * 0.55
            for (i, hex) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() {
                ctx.setFillColor(RGBA(hex: UInt32(hex)).cg)
                ctx.fillEllipse(in: CGRect(x: bar.minX + L.titleBar * 0.55 + CGFloat(i) * (dot + gap), y: bar.midY - dot / 2,
                                           width: dot, height: dot))
            }
            ctx.setFillColor(gray: 0, alpha: style.frame == .dark ? 0.6 : 0.08)
            ctx.fill(CGRect(x: bar.minX, y: bar.maxY - 1, width: bar.width, height: 1))
        }
        if style.inset > 0 { PolishRenderer.fillInset(m.edgeColor(g.crop), in: ctx, L: here) }
        ctx.interpolationQuality = .medium
        PolishRenderer.drawImage(m.preview.cropping(to: previewRect(m, g.crop)) ?? m.preview, in: g.view(g.crop), ctx: ctx)
        ctx.restoreGState()
        if L.titleBar > 0 || L.radius > 0, !style.isPlain {
            ctx.addPath(PolishRenderer.hairline(here))
            ctx.setStrokeColor(gray: 0, alpha: style.frame == .dark ? 0.5 : 0.12)
            ctx.setLineWidth(1)
            ctx.strokePath()
        }
    }

    private func drawCopyFlash(_ m: PolishModel, _ g: Geometry, _ ctx: CGContext) {
        guard let start = copyFlash else { return }
        let t = CGFloat(min(1, (CACurrentMediaTime() - start) / copyFlashDuration))
        ctx.saveGState()
        ctx.translateBy(x: g.origin.x, y: g.origin.y)
        ctx.addPath(g.layout.outline())
        ctx.setFillColor(gray: 1, alpha: 0.42 * (1 - t) * (1 - t))
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// The part of the downsized preview that matches a crop in source pixels.
    private func previewRect(_ m: PolishModel, _ r: CGRect) -> CGRect {
        let k = CGFloat(m.preview.width) / CGFloat(m.source.width)
        return CGRect(x: r.minX * k, y: r.minY * k, width: r.width * k, height: r.height * k).integral
    }

    private func drawChecker(in r: CGRect, _ ctx: CGContext) {
        guard r.hasFiniteBounds, !r.isEmpty else { return }
        ctx.saveGState()
        ctx.clip(to: r)
        ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(r)
        ctx.setFillColor(gray: 0.86, alpha: 1)
        let s: CGFloat = 8
        var y = r.minY, row = 0
        while y < r.maxY {
            var x = r.minX + (row % 2 == 0 ? 0 : s)
            while x < r.maxX { ctx.fill(CGRect(x: x, y: y, width: s, height: s)); x += s * 2 }
            y += s; row += 1
        }
        ctx.restoreGState()
    }

    private var accent: CGColor { NSColor(K.attention).cgColor }

    /// Strokes a path twice: a pale halo, then the accent, so it reads on dark, light and busy screenshots alike.
    private func strokeWithHalo(_ path: CGPath, width: CGFloat, alpha: CGFloat = 1, dashed: Bool = false, _ ctx: CGContext) {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.55 * alpha))
        ctx.setLineWidth(width + 2)
        ctx.strokePath()
        ctx.addPath(path)
        ctx.setStrokeColor(accent.copy(alpha: alpha) ?? accent)
        ctx.setLineWidth(width)
        if dashed { ctx.setLineDash(phase: 0, lengths: [4, 3]) }
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// The outline that shows which mark is selected or under the pointer.
    private func outline(_ mk: Mark, _ g: Geometry) -> (path: CGPath, dashed: Bool)? {
        var transform = g.rotationTransform(for: mk)
        if mk.isBoxy { return (CGPath(rect: g.view(mk.rect), transform: &transform), false) }
        if mk.isLiney {
            let path = CGMutablePath()
            if let c = mk.bend {
                path.addLines(between: Mark.curve(mk.a, c, mk.b).map { g.view($0) })
            } else {
                path.move(to: g.view(mk.a))
                path.addLine(to: g.view(mk.b))
            }
            return (path, false)
        }
        let r = g.view(mk.unrotatedBounds).insetBy(dx: -5, dy: -5)
        guard r.hasFiniteBounds, !r.isEmpty else { return nil }
        return (CGPath(roundedRect: r, cornerWidth: min(4, r.width / 2), cornerHeight: min(4, r.height / 2), transform: &transform), true)
    }

    private func drawHover(_ m: PolishModel, _ g: Geometry, _ ctx: CGContext) {
        guard m.tool == .select, case .none = drag, let id = hoverMark, id != m.selection, id != editingID,
              let mk = m.mark(id), let o = outline(mk, g) else { return }
        // A line is hard to see under itself: a broad translucent band says "this one".
        if mk.isLiney {
            ctx.saveGState()
            ctx.addPath(o.path)
            ctx.setStrokeColor(accent.copy(alpha: 0.28) ?? accent)
            ctx.setLineWidth(mk.width * g.layout.scale + 8)
            ctx.setLineCap(.round)
            ctx.strokePath()
            ctx.restoreGState()
        } else {
            strokeWithHalo(o.path, width: 1.5, alpha: 0.7, dashed: o.dashed, ctx)
        }
    }

    private func drawSelection(_ m: PolishModel, _ g: Geometry, _ ctx: CGContext) {
        guard let id = m.selection, id != editingID, let mk = m.mark(id) else { return }
        if !mk.isLiney, let o = outline(mk, g) { strokeWithHalo(o.path, width: mk.isBoxy ? 1 : 1.25, dashed: o.dashed, ctx) }
        if let arm = rotationArm(mk, g) {
            let path = CGMutablePath()
            path.move(to: g.view(arm.start))
            path.addLine(to: g.view(arm.end))
            strokeWithHalo(path, width: 1, ctx)
        }
        let active: Handle? = { if case .handle(_, let h, _) = drag, armed { return h }; return nil }()
        for (h, p) in handles(mk, g) {
            drawHandle(g.view(p), kind: h, hot: h == hoverHandle || h == active, ctx)
        }
    }

    private func drawHandle(_ p: CGPoint, kind: Handle, hot: Bool, _ ctx: CGContext) {
        let bend = kind == .point(2), rotation = kind == .rotation
        let r: CGFloat = (bend ? 4 : rotation ? 5 : 4.5) + (hot ? 1.5 : 0)
        let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: CGColor(gray: 0, alpha: 0.35))
        ctx.setFillColor(bend || (hot && !rotation) ? accent : CGColor(gray: 1, alpha: 1))
        ctx.fillEllipse(in: rect)
        ctx.restoreGState()
        ctx.setStrokeColor(bend || (hot && !rotation) ? CGColor(gray: 1, alpha: 1) : accent)
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: rect)
        if rotation {
            // A dot in the knob tells it apart from the resize handles.
            ctx.setFillColor(accent)
            let d: CGFloat = hot ? 2.6 : 2
            ctx.fillEllipse(in: CGRect(x: p.x - d, y: p.y - d, width: d * 2, height: d * 2))
        }
    }

    /// A small dark capsule of text, kept inside the view.
    private func drawPill(_ text: String, at anchor: CGPoint, _ ctx: CGContext, centered: Bool = true) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                                                    .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attrs)
        var pill = CGRect(x: centered ? anchor.x - size.width / 2 - 8 : anchor.x, y: anchor.y,
                          width: size.width + 16, height: size.height + 6)
        pill.origin.x = min(max(pill.minX, bounds.minX + 6), bounds.maxX - pill.width - 6)
        pill.origin.y = min(max(pill.minY, bounds.minY + 6), bounds.maxY - pill.height - 6)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 5, color: CGColor(gray: 0, alpha: 0.3))
        ctx.setFillColor(gray: 0.1, alpha: 0.84)
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: pill.height / 2, cornerHeight: pill.height / 2, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(CGPath(roundedRect: pill.insetBy(dx: 0.5, dy: 0.5), cornerWidth: pill.height / 2 - 0.5,
                           cornerHeight: pill.height / 2 - 0.5, transform: nil))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.14))
        ctx.setLineWidth(1)
        ctx.strokePath()
        MarkPainter.text(text, at: CGPoint(x: pill.minX + 8, y: pill.minY + 3), attrs: attrs, in: ctx)
    }

    private var cropDragging: Bool {
        switch drag {
        case .cropNew, .cropMove, .cropHandle: return armed
        default: return false
        }
    }

    private func drawCrop(_ m: PolishModel, _ g: Geometry, _ ctx: CGContext) {
        let img = g.view(g.crop)
        PolishRenderer.drawImage(m.preview, in: img, ctx: ctx)
        drawMarks(m, g, ctx)
        let r = g.view(m.cropDraft)
        guard r.hasFiniteBounds else { return }
        let active = cropDragging
        // Dim what's cut away.
        let dim = CGMutablePath()
        dim.addRect(img); dim.addRect(r)
        ctx.addPath(dim)
        ctx.setFillColor(gray: 0, alpha: 0.52)
        ctx.fillPath(using: .evenOdd)
        // Thirds, faint at rest and clearer while you drag, to help line things up.
        let thirds = CGMutablePath()
        for i in 1...2 {
            let x = r.minX + r.width * CGFloat(i) / 3, y = r.minY + r.height * CGFloat(i) / 3
            thirds.move(to: CGPoint(x: x, y: r.minY)); thirds.addLine(to: CGPoint(x: x, y: r.maxY))
            thirds.move(to: CGPoint(x: r.minX, y: y)); thirds.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        ctx.addPath(thirds)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: active ? 0.22 : 0.1))
        ctx.setLineWidth(2)
        ctx.strokePath()
        ctx.addPath(thirds)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: active ? 0.6 : 0.26))
        ctx.setLineWidth(1)
        ctx.strokePath()
        // The edge: a dark hairline outside a white one, crisp on light and dark screenshots.
        let edge = CGMutablePath()
        if r.isEmpty {
            edge.move(to: r.origin)
            edge.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        } else { edge.addRect(r) }
        ctx.addPath(edge)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.35))
        ctx.setLineWidth(2.5)
        ctx.strokePath()
        ctx.addPath(edge)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
        ctx.setLineWidth(1)
        ctx.strokePath()
        // L-shaped corner brackets hugging the outside, and short bars on the edges: obvious grab points.
        let w: CGFloat = 3.5, o = r.insetBy(dx: -w / 2 + 0.5, dy: -w / 2 + 0.5)
        let k = min(20, max(8, min(r.width, r.height) / 3))
        let grips = CGMutablePath()
        for (x, y, dx, dy) in [(o.minX, o.minY, 1.0, 1.0), (o.maxX, o.minY, -1.0, 1.0), (o.minX, o.maxY, 1.0, -1.0), (o.maxX, o.maxY, -1.0, -1.0)] {
            grips.move(to: CGPoint(x: x, y: y + k * dy)); grips.addLine(to: CGPoint(x: x, y: y)); grips.addLine(to: CGPoint(x: x + k * dx, y: y))
        }
        let bar = min(22, max(r.width, r.height) / 5)
        if r.width > 72 {
            for y in [o.minY, o.maxY] { grips.move(to: CGPoint(x: r.midX - bar / 2, y: y)); grips.addLine(to: CGPoint(x: r.midX + bar / 2, y: y)) }
        }
        if r.height > 72 {
            for x in [o.minX, o.maxX] { grips.move(to: CGPoint(x: x, y: r.midY - bar / 2)); grips.addLine(to: CGPoint(x: x, y: r.midY + bar / 2)) }
        }
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 2.5, color: CGColor(gray: 0, alpha: 0.45))
        ctx.addPath(grips)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
        ctx.setLineWidth(w)
        ctx.setLineJoin(.miter)
        ctx.setLineCap(.butt)
        ctx.strokePath()
        ctx.restoreGState()
        // The size it will export at, above the crop (or just inside it near the top of the view).
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        let height = ("0" as NSString).size(withAttributes: [.font: font]).height + 6
        var y = r.minY - height - 12
        if y < 6 { y = r.minY + 10 }
        drawPill(m.cropBadgeText, at: CGPoint(x: r.midX, y: y), ctx)
    }

    /// A magnifier beside the pointer while placing something precisely: crop edges and line ends.
    private func drawLoupe(_ m: PolishModel, _ g: Geometry, _ ctx: CGContext) {
        guard armed, let at = dragPointer, wantsLoupe else { return }
        let v = at.view, p = at.source, D: CGFloat = 112, gap: CGFloat = 30
        // View points per source pixel: four times closer than the canvas, up to big, countable pixels.
        let zoomPx = min(16, max(g.layout.scale * 4, 3)), side = D / zoomPx
        var c = CGPoint(x: v.x - D / 2 - gap, y: v.y - D / 2 - gap)
        if c.x - D / 2 < bounds.minX + 6 { c.x = v.x + D / 2 + gap }
        if c.y - D / 2 < bounds.minY + 6 { c.y = v.y + D / 2 + gap }
        let circle = CGRect(x: c.x - D / 2, y: c.y - D / 2, width: D, height: D)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 12, color: CGColor(gray: 0, alpha: 0.4))
        ctx.setFillColor(gray: 0.12, alpha: 1)
        ctx.fillEllipse(in: circle)
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.saveGState()
        ctx.addEllipse(in: circle)
        ctx.clip()
        let sourceBounds = CGRect(x: 0, y: 0, width: m.source.width, height: m.source.height)
        let r = CGRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side).integral.intersection(sourceBounds)
        if !r.isEmpty, let img = m.source.cropping(to: r) {
            ctx.interpolationQuality = .none
            PolishRenderer.drawImage(img, in: CGRect(x: c.x + (r.minX - p.x) * zoomPx, y: c.y + (r.minY - p.y) * zoomPx,
                                                     width: r.width * zoomPx, height: r.height * zoomPx), ctx: ctx)
        }
        let cross = CGMutablePath()
        cross.move(to: CGPoint(x: circle.minX, y: c.y)); cross.addLine(to: CGPoint(x: c.x - 5, y: c.y))
        cross.move(to: CGPoint(x: c.x + 5, y: c.y)); cross.addLine(to: CGPoint(x: circle.maxX, y: c.y))
        cross.move(to: CGPoint(x: c.x, y: circle.minY)); cross.addLine(to: CGPoint(x: c.x, y: c.y - 5))
        cross.move(to: CGPoint(x: c.x, y: c.y + 5)); cross.addLine(to: CGPoint(x: c.x, y: circle.maxY))
        strokeWithHalo(cross, width: 1, alpha: 0.85, ctx)
        if zoomPx >= 8 {
            // Outline the one source pixel the pointer is on.
            let px = CGRect(x: c.x + (floor(p.x) - p.x) * zoomPx, y: c.y + (floor(p.y) - p.y) * zoomPx, width: zoomPx, height: zoomPx)
            strokeWithHalo(CGPath(rect: px, transform: nil), width: 1, ctx)
        }
        ctx.restoreGState()
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
        ctx.setLineWidth(2.5)
        ctx.strokeEllipse(in: circle.insetBy(dx: 1.25, dy: 1.25))
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.3))
        ctx.setLineWidth(0.5)
        ctx.strokeEllipse(in: circle)
    }

    private var wantsLoupe: Bool {
        switch drag {
        case .cropNew, .cropHandle: return true
        case .handle(let mk, let h, _): return mk.isLiney && (h == .point(0) || h == .point(1))
        case .create(let mk, _): return mk.isLiney
        default: return false
        }
    }

    // MARK: Handles

    private func rotationArm(_ mk: Mark, _ g: Geometry) -> (start: CGPoint, end: CGPoint)? {
        guard mk.canRotate else { return nil }
        let r = mk.unrotatedBounds
        guard r.hasFiniteBounds else { return nil }
        let transform = mk.rotationTransform
        let top = CGPoint(x: r.midX, y: r.minY)
        let knob = CGPoint(x: top.x, y: top.y - 18 / g.layout.scale)
        let start = top.applying(transform), end = knob.applying(transform)
        guard start.hasFiniteCoordinates, end.hasFiniteCoordinates else { return nil }
        return (start, end)
    }

    private func handles(_ mk: Mark, _ g: Geometry) -> [(Handle, CGPoint)] {
        var out: [(Handle, CGPoint)] = []
        if let arm = rotationArm(mk, g) { out.append((.rotation, arm.end)) }
        if mk.isBoxy {
            let r = mk.rect, transform = mk.rotationTransform
            for dy in -1...1 { for dx in -1...1 where dx != 0 || dy != 0 {
                let p = CGPoint(x: r.midX + CGFloat(dx) * r.width / 2, y: r.midY + CGFloat(dy) * r.height / 2)
                out.append((.box(dx, dy), p.applying(transform)))
            } }
        }
        if mk.isLiney {
            out += [(.point(0), mk.a), (.point(1), mk.b)]
            if mk.kind == .arrow { out.append((.point(2), mk.bendHandle)) }
        }
        return out.filter { $0.1.hasFiniteCoordinates }
    }

    private func handle(at v: CGPoint, for mk: Mark, _ g: Geometry) -> Handle? {
        // Endpoints win over the bend handle when they're close together.
        handles(mk, g).min { hypot(g.view($0.1).x - v.x, g.view($0.1).y - v.y) < hypot(g.view($1.1).x - v.x, g.view($1.1).y - v.y) }
            .flatMap { hypot(g.view($0.1).x - v.x, g.view($0.1).y - v.y) <= 8 ? $0.0 : nil }
    }

    private static func resize(_ r: CGRect, _ dx: Int, _ dy: Int, to p: CGPoint, square: Bool) -> CGRect {
        var x0 = r.minX, x1 = r.maxX, y0 = r.minY, y1 = r.maxY
        if dx == -1 { x0 = p.x } else if dx == 1 { x1 = p.x }
        if dy == -1 { y0 = p.y } else if dy == 1 { y1 = p.y }
        if square, dx != 0, dy != 0 {
            let fixed = CGPoint(x: dx == -1 ? x1 : x0, y: dy == -1 ? y1 : y0)
            let q = Mark.square(fixed, CGPoint(x: dx == -1 ? x0 : x1, y: dy == -1 ? y0 : y1))
            return CGRect(x: min(fixed.x, q.x), y: min(fixed.y, q.y), width: abs(q.x - fixed.x), height: abs(q.y - fixed.y))
        }
        return CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
    }

    // MARK: Hit testing

    /// Every mark under a source point, the one a click picks first: direct hits before near misses, and within
    /// each, solid redactions, other redactions, annotations, then spotlights, topmost first.
    private func hitStack(at p: CGPoint, _ m: PolishModel, _ g: Geometry) -> [Mark] {
        let marks = Array(m.doc.marks.reversed())
        func inPaintOrder(slop: CGFloat) -> [Mark] {
            marks.filter { $0.kind == .redact && $0.redaction.isOpaque && $0.hit(p, slop: slop) }
                + marks.filter { $0.kind == .redact && !$0.redaction.isOpaque && $0.hit(p, slop: slop) }
                + marks.filter { $0.kind != .redact && $0.kind != .highlight && $0.hit(p, slop: slop, in: (g.layout, g.crop)) }
                + marks.filter { $0.kind == .highlight && $0.hit(p, slop: slop) }
        }
        let direct = inPaintOrder(slop: 0)
        let near = inPaintOrder(slop: 6 / g.layout.scale).filter { mark in !direct.contains { $0.id == mark.id } }
        return direct + near
    }

    // MARK: Mouse

    private func point(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }

    private func record() {
        guard !recorded, let m = model else { return }
        m.history.record(m.doc)
        recorded = true
    }

    /// Whether Space is held: then a drag pans, whatever the tool.
    private static var spaceHeld: Bool { CGEventSource.keyState(.combinedSessionState, key: 49) }

    private static func degrees(_ radians: CGFloat) -> String {
        let d = Int((radians * 180 / .pi).rounded())
        return "\(d == -180 ? 180 : d)°"
    }

    private static func pixels(_ v: CGFloat) -> String { v.isFinite ? "\(Int(v.rounded()))" : "–" }

    override func mouseDown(with e: NSEvent) {
        if editor != nil { endTextEdit(commit: true) }
        window?.makeFirstResponder(self)
        guard let m = model, let g = shown else { return }
        let v = point(e), p = g.source(v)
        recorded = false
        creationBefore = nil
        drag = .none
        armed = false
        hud = nil
        dragPointer = nil
        downView = v
        guard v.hasFiniteCoordinates, p.hasFiniteCoordinates else { return }
        interacting = true

        // Space-drag pans a zoomed-in picture with any tool, as on every other canvas on the Mac.
        if m.zoom > 1, PolishCanvas.spaceHeld { drag = .pan(v); NSCursor.closedHand.set(); return }
        if m.tool == .crop { cropDown(m, g, v, p); return }
        if m.tool == .pick {
            // A double-click would cover and then uncover at once; the first click has done the work.
            if e.clickCount == 1 { drag = .pick(p, v, e.modifierFlags.contains(.option), nil) }
            if m.elements == nil { m.loadElements() }
            return
        }

        // The selected mark's handles come first, whatever the tool.
        if let id = m.selection, let mk = m.mark(id), let h = handle(at: v, for: mk, g) {
            drag = .handle(mk, h, p)
            return
        }
        let stack = hitStack(at: p, m, g)
        let hit = stack.first

        switch m.tool {
        case .select:
            if var picked = hit {
                // ⌥-click reaches under the selection to the next mark stacked at the same spot.
                if e.modifierFlags.contains(.option), stack.count > 1, let current = m.selection,
                   let i = stack.firstIndex(where: { $0.id == current }) {
                    picked = stack[(i + 1) % stack.count]
                }
                m.selection = picked.id
                if e.clickCount == 2, picked.kind == .text { beginTextEdit(picked.id, new: false); return }
                if e.clickCount == 2, picked.kind == .step { return }
                drag = .move(picked, p)
            } else {
                m.selection = nil
                if m.zoom > 1 { drag = .pan(v); NSCursor.closedHand.set() }
            }

        case .text:
            if let hit, hit.kind == .text {
                m.selection = hit.id
                beginTextEdit(hit.id, new: false)
                return
            }
            var mk = m.newMark(.text, at: p)
            mk.points = [CGPoint(x: p.x, y: p.y - mk.size * 0.6)]
            m.doc.marks.append(mk)
            m.selection = mk.id
            beginTextEdit(mk.id, new: true)

        case .step:
            if let hit, hit.kind == .step { m.selection = hit.id; drag = .move(hit, p); return }
            record()
            let mk = m.newMark(.step, at: p)
            m.doc.marks.append(mk)
            m.selection = mk.id
            drag = .move(mk, p)

        default:
            guard let kind = m.tool.kind else { return }
            drag = .create(m.newMark(kind, at: p), p)
        }
    }

    override func mouseDragged(with e: NSEvent) {
        guard let m = model, let g = shown else { return }
        let v = point(e), p = g.source(v), shift = e.modifierFlags.contains(.shift)
        guard v.hasFiniteCoordinates, p.hasFiniteCoordinates else { return }
        if !armed {
            // Hand wobble on a click isn't a drag: nothing moves, nothing tiny is drawn, and undo is untouched.
            let slop: CGFloat
            switch drag {
            case .none: return
            case .pan, .pick: slop = 0
            case .handle: slop = 2
            default: slop = 3
            }
            guard hypot(v.x - downView.x, v.y - downView.y) >= slop else { return }
            armed = true
        }
        dragPointer = (v, p)
        if case .pan = drag {} else { autoscroll(with: e) }
        switch drag {
        case .none: return
        case .create(let draft, let start):
            guard creationBefore != nil || p != start else { return }
            if creationBefore == nil {
                creationBefore = m.doc
                m.doc.marks.append(draft)
                m.selection = draft.id
            }
            m.update(draft.id) { mk in
                switch mk.kind {
                case .pen: mk.points.append(p)
                case .rect, .ellipse, .highlight, .redact: mk.points = [start, shift ? Mark.square(start, p) : p]
                // Along a line of text it fits the line. Shift draws exactly the box that's dragged.
                case .marker: mk.points = shift ? [start, p] : m.swipe(from: start, to: p)
                // A round glass from the middle out, with Shift for an oval.
                case .loupe:
                    let r = hypot(p.x - start.x, p.y - start.y), d = shift ? CGSize(width: abs(p.x - start.x), height: abs(p.y - start.y)) : CGSize(width: r, height: r)
                    mk.points = [CGPoint(x: start.x - d.width, y: start.y - d.height), CGPoint(x: start.x + d.width, y: start.y + d.height)]
                default: mk.points = [start, shift ? Mark.snap45(start, p) : p]
                }
            }
            if let mk = m.mark(draft.id) {
                if mk.isBoxy { hud = "\(PolishCanvas.pixels(mk.rect.width)) × \(PolishCanvas.pixels(mk.rect.height))" }
                else if mk.isLiney, mk.kind != .measure { hud = "\(PolishCanvas.pixels(hypot(mk.b.x - mk.a.x, mk.b.y - mk.a.y))) px" }
            }
        case .move(let original, let origin):
            record()
            var d = CGSize(width: p.x - origin.x, height: p.y - origin.y)
            // Shift keeps it on one axis.
            if shift { if abs(d.width) >= abs(d.height) { d.height = 0 } else { d.width = 0 } }
            m.update(original.id) { $0 = original.moved(by: d) }
            NSCursor.closedHand.set()
        case .handle(let original, let h, let start):
            guard let current = m.mark(original.id) else { return }
            var mk = current
            switch h {
            case .box(let dx, let dy):
                let transform = original.rotationTransform
                let local = p.applying(transform.inverted())
                let r = PolishCanvas.resize(original.rect, dx, dy, to: local, square: shift)
                // Rotate around the resized centre while keeping the opposite edge in place.
                let center = CGPoint(x: r.midX, y: r.midY)
                let moved = center.applying(transform)
                let result = r.offsetBy(dx: moved.x - center.x, dy: moved.y - center.y)
                guard result.hasFiniteBounds else { return }
                mk.points = [result.origin, CGPoint(x: result.maxX, y: result.maxY)]
                hud = "\(PolishCanvas.pixels(result.width)) × \(PolishCanvas.pixels(result.height))"
            case .rotation:
                let center = original.rotationCenter
                guard p != center else { return }
                let delta = atan2(p.y - center.y, p.x - center.x) - atan2(start.y - center.y, start.x - center.x)
                var angle = original.rotation + delta
                if shift {
                    let step = CGFloat.pi / 12
                    angle = (angle / step).rounded() * step
                } else {
                    // A gentle pull to level and plumb, so square is easy to find without Shift.
                    let quarter = CGFloat.pi / 2, nearest = (angle / quarter).rounded() * quarter
                    if abs(angle - nearest) < 1.5 * .pi / 180 { angle = nearest }
                }
                mk.rotation = atan2(sin(angle), cos(angle))
                hud = PolishCanvas.degrees(mk.rotation)
            case .point(2):
                // Dragged back onto the straight line, the bend goes away.
                let straight = Mark.distance(p, mk.a, mk.b) < 4 / g.layout.scale
                if straight { mk.points = Array(mk.points.prefix(2)) }
                else if mk.points.count > 2 { mk.points[2] = p } else { mk.points.append(p) }
            case .point(let i):
                let other = mk.points[1 - i]
                mk.points[i] = shift ? Mark.snap45(other, p) : p
                if mk.kind != .measure { hud = "\(PolishCanvas.pixels(hypot(mk.b.x - mk.a.x, mk.b.y - mk.a.y))) px" }
            }
            guard mk != current else { return }
            record()
            m.update(original.id) { $0 = mk }
        case .pan(let from):
            let pan = clampedPan(CGPoint(x: m.pan.x + v.x - from.x, y: m.pan.y + v.y - from.y))
            if pan != m.pan { m.pan = pan }
            drag = .pan(v)
        case .cropNew(let start):
            m.cropDraft = clampCrop(m, CGRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y)))
        case .cropMove(let from):
            var r = m.cropDraft
            r.origin.x = min(max(0, r.minX + p.x - from.x), CGFloat(m.source.width) - r.width)
            r.origin.y = min(max(0, r.minY + p.y - from.y), CGFloat(m.source.height) - r.height)
            m.cropDraft = r
            drag = .cropMove(p)
        case .cropHandle(let dx, let dy, let rect):
            m.cropDraft = clampCrop(m, PolishCanvas.resize(rect, dx, dy, to: p, square: shift))
        case .pick(let start, let startView, let word, let band):
            // A few points of wobble is still a click.
            guard band != nil || hypot(v.x - startView.x, v.y - startView.y) > 4 else { return }
            let r = CGRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y))
            drag = .pick(start, startView, word, r)
            bandPreview = m.pickBand(r, word: word)
            hoverTarget = nil
            startLink()
        }
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        defer {
            drag = .none; recorded = false; creationBefore = nil; armed = false; hud = nil; dragPointer = nil
            interacting = false
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
        guard let m = model, let g = shown else { return }
        switch drag {
        case .create(let draft, let at):
            let id = draft.id
            guard let before = creationBefore else {
                m.selection = nil
                // A click is enough for a magnifier: it lands on what was clicked, at a size that's easy to see.
                if draft.kind == .loupe {
                    var mk = draft
                    let r = min(m.unit * 62, min(g.crop.width, g.crop.height) * 0.3)
                    mk.points = [CGPoint(x: at.x - r, y: at.y - r), CGPoint(x: at.x + r, y: at.y + r)]
                    m.history.record(m.doc)
                    m.doc.marks.append(mk)
                    m.selection = mk.id
                }
                return
            }
            guard var mk = m.mark(id) else { return }
            let size: CGFloat
            switch mk.kind {
            case .pen: size = max(mk.bounds.width, mk.bounds.height)
            // As tall as its text, which can be tiny in a big screenshot that's zoomed out.
            case .marker: size = mk.rect.height * g.layout.scale < 2 ? 0 : mk.rect.width
            default: size = mk.isBoxy ? min(mk.rect.width, mk.rect.height) : hypot(mk.b.x - mk.a.x, mk.b.y - mk.a.y)
            }
            if size * g.layout.scale < (mk.kind == .pen ? 2 : 4) {
                m.doc.marks.removeAll { $0.id == id }
                m.selection = nil
            } else {
                // Keep redo until the drag has made a mark worth keeping.
                m.history.record(before)
                if mk.kind == .pen { mk.points = Mark.smooth(mk.points, minGap: 1.5 / g.layout.scale) }
                m.update(id) { $0 = mk }
            }
        case .pick(let start, _, let word, let band):
            bandPreview = []
            let change = band.map { m.pick(band: $0, word: word) } ?? m.pick(at: start, word: word, slop: 3 / g.layout.scale)
            flash(change)
        default: break
        }
    }

    // The middle button pans a zoomed-in picture too.
    override func otherMouseDown(with e: NSEvent) {
        guard let m = model, m.zoom > 1, editor == nil else { return super.otherMouseDown(with: e) }
        drag = .pan(point(e))
        armed = true
        interacting = true
        NSCursor.closedHand.set()
    }

    override func otherMouseDragged(with e: NSEvent) {
        guard case .pan = drag else { return super.otherMouseDragged(with: e) }
        mouseDragged(with: e)
    }

    override func otherMouseUp(with e: NSEvent) {
        guard case .pan = drag else { return super.otherMouseUp(with: e) }
        drag = .none
        armed = false
        interacting = false
        window?.invalidateCursorRects(for: self)
    }

    private func cropDown(_ m: PolishModel, _ g: Geometry, _ v: CGPoint, _ p: CGPoint) {
        let r = m.cropDraft.hasFiniteBounds ? m.cropDraft : m.doc.crop
        var nearest: (dx: Int, dy: Int, distance: CGFloat)?
        for dy in -1...1 { for dx in -1...1 where dx != 0 || dy != 0 {
            let h = g.view(CGPoint(x: r.midX + CGFloat(dx) * r.width / 2, y: r.midY + CGFloat(dy) * r.height / 2))
            let distance = hypot(h.x - v.x, h.y - v.y)
            if distance <= 12, distance < (nearest?.distance ?? .infinity) { nearest = (dx, dy, distance) }
        } }
        if let nearest { drag = .cropHandle(nearest.dx, nearest.dy, r); return }
        // Anywhere along an edge grabs that edge, not just its middle.
        let rv = g.view(r)
        if rv.hasFiniteBounds {
            let alongY = v.y >= rv.minY && v.y <= rv.maxY, alongX = v.x >= rv.minX && v.x <= rv.maxX
            let edge: (Int, Int)? = alongY && abs(v.x - rv.minX) <= 6 ? (-1, 0)
                : alongY && abs(v.x - rv.maxX) <= 6 ? (1, 0)
                : alongX && abs(v.y - rv.minY) <= 6 ? (0, -1)
                : alongX && abs(v.y - rv.maxY) <= 6 ? (0, 1) : nil
            if let edge { drag = .cropHandle(edge.0, edge.1, r); return }
        }
        // Inside a crop that's already been drawn, a drag moves it. Over the whole image, it draws a new one.
        let whole = r.size == CGSize(width: m.source.width, height: m.source.height)
        if r.contains(p) && !whole { drag = .cropMove(p); return }
        let start = CGPoint(x: min(max(0, p.x), CGFloat(m.source.width)), y: min(max(0, p.y), CGFloat(m.source.height)))
        drag = .cropNew(start)
    }

    private func clampCrop(_ m: PolishModel, _ r: CGRect) -> CGRect {
        // Clamp both edges to the image so a drag past it can still leave a finite line.
        let w = CGFloat(m.source.width), h = CGFloat(m.source.height)
        let x0 = min(w, max(0, r.minX)), x1 = min(w, max(0, r.maxX))
        let y0 = min(h, max(0, r.minY)), y1 = min(h, max(0, r.maxY))
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    // MARK: Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let m = model, let g = shown, m.tool != .crop, m.tool != .pick, editor == nil else { return nil }
        let p = g.source(point(event))
        if p.hasFiniteCoordinates, let hit = hitStack(at: p, m, g).first { m.selection = hit.id }
        guard m.selection != nil else { return nil }
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String = "", _ symbol: String) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = key.isEmpty ? [] : .command
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.target = self
            menu.addItem(item)
        }
        add("Duplicate", #selector(duplicateSelection(_:)), "d", "plus.square.on.square")
        add("Bring to Front", #selector(bringToFront(_:)), "]", "square.3.layers.3d.top.filled")
        add("Send to Back", #selector(sendToBack(_:)), "[", "square.3.layers.3d.bottom.filled")
        menu.addItem(.separator())
        add("Delete", #selector(delete(_:)), "", "trash")
        return menu
    }

    @objc func duplicateSelection(_ sender: Any?) { model?.duplicateSelection() }
    @objc func bringToFront(_ sender: Any?) { model?.arrangeSelection(toFront: true) }
    @objc func sendToBack(_ sender: Any?) { model?.arrangeSelection(toFront: false) }

    // MARK: Cursor

    override func resetCursorRects() {
        registerCursorRects(addCursorRect(_:cursor:))
    }

    func registerCursorRects(_ register: (CGRect, NSCursor) -> Void) {
        guard let m = model else { return }
        func add(_ rect: CGRect, _ cursor: NSCursor) {
            guard rect.hasFiniteBounds, !rect.isEmpty else { return }
            register(rect, cursor)
        }
        let cursor: NSCursor
        switch m.tool {
        case .pick: cursor = hoverTarget != nil ? .pointingHand : .crosshair
        case .select: cursor = m.zoom > 1 && m.tool == .select ? .openHand : .arrow
        case .text: cursor = .iBeam
        default: cursor = .crosshair
        }
        add(bounds, cursor)
        guard let g = shown else { return }
        if m.tool == .crop {
            let rect = g.view(m.cropDraft)
            guard rect.hasFiniteBounds else { return }
            // Insetting past the centre gives CGRect.null, which AppKit can't register.
            if rect.width > 20, rect.height > 20 { add(rect.insetBy(dx: 10, dy: 10), .openHand) }
            if rect.height > 28 {
                for x in [rect.minX, rect.maxX] { add(CGRect(x: x - 6, y: rect.minY + 12, width: 12, height: rect.height - 24), .resizeLeftRight) }
            }
            if rect.width > 28 {
                for y in [rect.minY, rect.maxY] { add(CGRect(x: rect.minX + 12, y: y - 6, width: rect.width - 24, height: 12), .resizeUpDown) }
            }
            for x in [rect.minX, rect.maxX] { for y in [rect.minY, rect.maxY] { add(CGRect(x: x - 9, y: y - 9, width: 18, height: 18), .crosshair) } }
            return
        }
        if m.tool == .select {
            for mk in m.doc.marks { add(g.view(mk.bounds).insetBy(dx: -4, dy: -4), .openHand) }
        }
        if m.tool == .pick {
            let image = g.view(g.crop)
            for e in m.elements ?? [] { add(g.view(e.rect).intersection(image), .pointingHand) }
            return
        }
        if let id = m.selection, let mk = m.mark(id) {
            for (h, p) in handles(mk, g) {
                let v = g.view(p)
                // Square-on boxes say which way an edge handle goes.
                var c = NSCursor.crosshair
                if case .box(let dx, let dy) = h, mk.rotation == 0 {
                    c = dx == 0 ? .resizeUpDown : dy == 0 ? .resizeLeftRight : .crosshair
                }
                add(CGRect(x: v.x - 7, y: v.y - 7, width: 14, height: 14), c)
            }
        }
    }

    // MARK: Keys

    /// Single-key tools and editing keys. Returns whether the key was used.
    func handleKey(_ e: NSEvent) -> Bool {
        guard let m = model, editor == nil else { return false }
        let mods = e.modifierFlags.intersection([.command, .control, .option])
        switch Int(e.keyCode) {
        case 53: // Esc
            if m.tool == .crop { m.cancelCrop() }
            else if m.selection != nil { m.selection = nil }
            else if m.tool != .select { m.tool = .select }
            else { m.close() }
            return true
        case 36, 76: // Return, Enter
            if m.tool == .crop { m.finishCrop() } else { m.copyAndClose() }
            return true
        case 51, 117: // Delete
            guard m.selection != nil else { return false }
            m.deleteSelection()
            return true
        case 123, 124, 125, 126: // Arrows nudge by a screen point, Shift by ten.
            guard let id = m.selection, let g = shown else { return false }
            let step = (e.modifierFlags.contains(.shift) ? 10 : 1) / g.layout.scale
            let d: CGSize = [123: CGSize(width: -step, height: 0), 124: CGSize(width: step, height: 0),
                             125: CGSize(width: 0, height: step), 126: CGSize(width: 0, height: -step)][Int(e.keyCode)]!
            // A run of nudges undoes as one step, not one per key repeat.
            m.edit("nudge" + id.uuidString) { _ in }
            m.update(id) { $0 = $0.moved(by: d) }
            return true
        case 49: // Space: held, a drag pans. Swallowed while the canvas has focus, so it doesn't beep.
            guard mods.isEmpty, window?.firstResponder === self else { return false }
            if m.zoom > 1 { NSCursor.openHand.set() }
            return true
        default: break
        }
        guard mods.isEmpty, let c = e.charactersIgnoringModifiers?.lowercased().first else { return false }
        if c == "s", m.tool != .crop, m.canShuffle { m.shuffle(); return true }
        guard let tool = PolishTool.allCases.first(where: { $0.key == c }) else { return false }
        if tool == .crop && m.tool == .crop { m.finishCrop() } else { m.tool = tool }
        return true
    }

    @objc func undo(_ sender: Any?) { model?.undo() }
    @objc func redo(_ sender: Any?) { model?.redo() }
    @objc func copy(_ sender: Any?) { model?.copy() }
    @objc func delete(_ sender: Any?) { model?.deleteSelection() }

    // MARK: Text editing

    var isEditingText: Bool { editor != nil }

    private func beginTextEdit(_ id: UUID, new: Bool) {
        guard let m = model, let mk = m.mark(id) else { return }
        let tv = NSTextView(frame: .zero)
        tv.isRichText = false
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        tv.allowsUndo = true
        tv.delegate = self
        // The canvas draws the text itself, exactly as it will export; the editor only shows the caret and selection.
        tv.textColor = .clear
        tv.insertionPointColor = (mk.pill ? mk.color.contrast : mk.color).ns
        tv.string = mk.text
        editor = tv
        editingID = id
        editingNew = new
        editingBefore = mk.text
        hoverMark = nil
        addSubview(tv)
        layoutEditor()
        window?.makeFirstResponder(tv)
        tv.selectAll(nil)
        needsDisplay = true
    }

    private func layoutEditor() {
        guard let tv = editor, let id = editingID, let m = model, let mk = m.mark(id), let g = shown else { return }
        let s = g.layout.scale
        let pad = mk.pill ? CGSize(width: mk.size * 0.4 * s, height: mk.size * 0.18 * s) : .zero
        let r = g.view(mk.textRect)
        tv.font = Mark.font(mk.size * s)
        let transform = g.rotationTransform(for: mk)
        let origin = CGPoint(x: r.minX + pad.width, y: r.minY + pad.height).applying(transform)
        tv.frameRotation = 0
        tv.frame = CGRect(origin: origin, size: CGSize(width: max(r.width - pad.width * 2, 4) + mk.size * s, height: r.height - pad.height * 2))
        tv.frameRotation = atan2(transform.b, transform.a) * 180 / .pi
    }

    func textDidChange(_ n: Notification) {
        guard let tv = editor, let id = editingID else { return }
        model?.update(id) { $0.text = tv.string }
        layoutEditor()
    }

    func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)):
            endTextEdit(commit: true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            endTextEdit(commit: false)
            return true
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), #selector(NSResponder.insertLineBreak(_:)):
            tv.insertText("\n", replacementRange: tv.selectedRange())
            return true
        default: return false
        }
    }

    func endTextEdit(commit: Bool) {
        guard let tv = editor, let id = editingID, let m = model else { return }
        editor = nil
        editingID = nil
        tv.removeFromSuperview()
        window?.makeFirstResponder(self)
        needsDisplay = true
        guard let index = m.doc.marks.firstIndex(where: { $0.id == id }) else { return }

        let text = commit ? tv.string : editingBefore
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if commit && (editingNew ? !empty : text != editingBefore) {
            var before = m.doc
            if editingNew { before.marks.remove(at: index) }
            else { before.marks[index].text = editingBefore }
            m.history.record(before)
        }
        if empty && (commit || editingNew) {
            m.doc.marks.remove(at: index)
            m.selection = nil
        } else {
            m.doc.marks[index].text = text
        }
    }
}

private extension CGImage {
    /// A small copy, for previews that only need the gist.
    func thumbnailed(maxSide: CGFloat) -> CGImage { PolishRenderer.thumbnail(self, maxSide: maxSide) }
}


// MARK: - Click to redact

extension PolishCanvas {
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with e: NSEvent) {
        guard let m = model, let g = geometry else { return super.mouseMoved(with: e) }
        let v = convert(e.locationInWindow, from: nil)
        guard m.tool == .pick else { updateMarkHover(m, g, v); return }
        let p = g.source(v)
        pointer = p.hasFiniteCoordinates ? p : nil
        updateHover()
    }

    override func mouseExited(with e: NSEvent) {
        pointer = nil
        updateHover()
        if hoverMark != nil || hoverHandle != nil { hoverMark = nil; hoverHandle = nil; needsDisplay = true }
    }

    /// The select tool outlines the mark under the pointer, and a handle swells when it's about to be grabbed.
    private func updateMarkHover(_ m: PolishModel, _ g: Geometry, _ v: CGPoint) {
        let p = g.source(v)
        var mark: UUID?, grip: Handle?
        if v.hasFiniteCoordinates, p.hasFiniteCoordinates, editor == nil {
            if let id = m.selection, let mk = m.mark(id) { grip = handle(at: v, for: mk, g) }
            if m.tool == .select, grip == nil { mark = hitStack(at: p, m, g).first?.id }
        }
        guard mark != hoverMark || grip != hoverHandle else { return }
        hoverMark = mark
        hoverHandle = grip
        needsDisplay = true
    }

    override func flagsChanged(with e: NSEvent) {
        super.flagsChanged(with: e)
        // ⌥ switches the highlight between the line and the word under the pointer.
        if model?.tool == .pick { updateHover(); needsDisplay = true }
    }

    private var optionDown: Bool { NSEvent.modifierFlags.contains(.option) }

    private func syncPick(_ m: PolishModel) {
        guard m.tool == .pick else {
            pointer = nil; hoverTarget = nil; hoverShown = nil; hoverAlpha = 0; bandPreview = []; pickShown = nil
            return
        }
        if m.elements != pickShown {
            // Outlines fade in when the scan lands, not every time the tool is picked again.
            if pickShown == nil, m.elements != nil { pickAppear = CACurrentMediaTime() }
            pickShown = m.elements
            startLink()
        }
        if m.findingElements { startLink() }
        updateHover()
    }

    private func updateHover() {
        guard let m = model, m.tool == .pick, let g = geometry, let p = pointer, g.crop.contains(p), !isBanding else {
            if hoverTarget != nil { hoverTarget = nil; startLink() }
            return
        }
        let hit = m.pickHit(at: p, word: optionDown, slop: 3 / g.layout.scale)
        guard hit != hoverTarget else { return }
        hoverTarget = hit
        if let hit {
            // Appearing from nothing, the box starts where it lands; between targets, it glides.
            if hoverShown == nil || hoverAlpha < 0.05 || reduceMotion { hoverShown = hit.rect }
            hoverCovering = hit.covering
        }
        startLink()
    }

    private var isBanding: Bool {
        if case .pick(_, _, _, let band) = drag { return band != nil }
        return false
    }

    private func flash(_ change: PolishModel.PickChange) {
        let now = CACurrentMediaTime()
        flashes += change.added.map { ($0, now, true) } + change.removed.map { ($0, now, false) }
        hoverTarget = nil
        hoverAlpha = 0
        if !flashes.isEmpty { startLink() }
        // The pointer is still there: once the cover has landed, show what a second click would do.
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0 : 0.2)) { [weak self] in self?.updateHover() }
    }

    /// Steps the click-to-redact animations. Returns whether any are still running.
    private func tickPick(_ now: CFTimeInterval) -> Bool {
        let dt = lastTick == 0 ? 1.0 / 60 : min(0.1, now - lastTick)
        lastTick = now
        guard let m = model, m.tool == .pick else { flashes.removeAll(); lastTick = 0; return false }
        flashes.removeAll { now - $0.start >= flashDuration }
        var running = !flashes.isEmpty || m.findingElements || (pickShown != nil && now - pickAppear < outlineFade)
        // Ease toward the target: quick to follow the pointer, never jumpy.
        let k = CGFloat(1 - exp(-dt / 0.055))
        let wantAlpha: CGFloat = hoverTarget == nil ? 0 : 1
        hoverAlpha += (wantAlpha - hoverAlpha) * CGFloat(1 - exp(-dt / 0.07))
        if abs(hoverAlpha - wantAlpha) < 0.01 { hoverAlpha = wantAlpha } else { running = true }
        if let t = hoverTarget?.rect, let s = hoverShown {
            if reduceMotion { hoverShown = t } else {
                let next = CGRect(x: s.minX + (t.minX - s.minX) * k, y: s.minY + (t.minY - s.minY) * k,
                                  width: s.width + (t.width - s.width) * k, height: s.height + (t.height - s.height) * k)
                let close = abs(next.minX - t.minX) + abs(next.minY - t.minY) + abs(next.maxX - t.maxX) + abs(next.maxY - t.maxY) < 0.5
                hoverShown = close ? t : next
                if !close { running = true }
            }
        }
        if !running { lastTick = 0 }
        return running
    }

    private func rounded(_ r: CGRect) -> CGPath {
        let c = min(4, r.width / 2, r.height / 4)
        return CGPath(roundedRect: r, cornerWidth: c, cornerHeight: c, transform: nil)
    }

    private func drawPick(_ m: PolishModel, _ g: Geometry, _ ctx: CGContext) {
        let now = CACurrentMediaTime(), accent = NSColor(K.attention).cgColor
        let image = g.view(g.crop)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: image)

        // A soft light sweeps across while Vision looks.
        if m.findingElements && !reduceMotion {
            let phase = CGFloat((now * 0.7).truncatingRemainder(dividingBy: 1))
            let w = max(120, image.width * 0.3), x = image.minX - w + (image.width + w * 2) * phase
            let colors = [accent.copy(alpha: 0)!, accent.copy(alpha: 0.13)!, accent.copy(alpha: 0)!] as CFArray
            if let gradient = CGGradient(colorsSpace: nil, colors: colors, locations: [0, 0.5, 1]) {
                ctx.drawLinearGradient(gradient, start: CGPoint(x: x, y: 0), end: CGPoint(x: x + w, y: 0), options: [])
            }
        }

        let covers = m.covers
        if let elements = pickShown {
            let t = min(1, max(0, (now - pickAppear) / outlineFade)), fade = CGFloat(1 - pow(1 - t, 2))
            // Already hidden: the cover speaks for itself.
            let open = elements.filter { e in !covers.contains { $0.rect.insetBy(dx: -2, dy: -2).contains(e.rect) } }
            let outlines = CGMutablePath()
            for e in open { outlines.addPath(rounded(g.view(e.rect).insetBy(dx: -1.5, dy: -1.5))) }
            ctx.addPath(outlines)
            ctx.setFillColor(accent.copy(alpha: 0.05 * fade)!)
            ctx.fillPath()
            // A pale halo under the accent line keeps it visible on accent-colored backgrounds too.
            ctx.addPath(outlines)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.45 * fade))
            ctx.setLineWidth(2.5)
            ctx.strokePath()
            ctx.addPath(outlines)
            ctx.setStrokeColor(accent.copy(alpha: 0.5 * fade)!)
            ctx.setLineWidth(1)
            ctx.strokePath()
            // With ⌥ held, the words of the line under the pointer show where one click lands.
            if optionDown, let p = pointer, let i = RedactPick.element(at: p, in: elements, slop: 3 / g.layout.scale),
               elements[i].kind == .text, elements[i].words.count > 1 {
                ctx.setStrokeColor(accent.copy(alpha: 0.5 * fade)!)
                for w in elements[i].words { ctx.addPath(rounded(g.view(w).insetBy(dx: -1, dy: -1))) }
                ctx.strokePath()
            }
        }

        if case .pick(_, _, _, let band?) = drag {
            let r = g.view(band)
            ctx.setFillColor(accent.copy(alpha: 0.08)!)
            ctx.fill(r)
            ctx.setStrokeColor(accent.copy(alpha: 0.75)!)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
            ctx.setLineDash(phase: 0, lengths: [])
            for c in bandPreview {
                ctx.addPath(rounded(g.view(c)))
                ctx.setFillColor(accent.copy(alpha: 0.22)!)
                ctx.setStrokeColor(accent.copy(alpha: 0.9)!)
                ctx.setLineWidth(1.5)
                ctx.drawPath(using: .fillStroke)
            }
        }

        if let r = hoverShown, hoverAlpha > 0.01 {
            let a = hoverAlpha, path = rounded(g.view(r))
            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.8 * a))
            ctx.setLineWidth(3.5)
            ctx.strokePath()
            ctx.addPath(path)
            if hoverCovering {
                ctx.setFillColor(accent.copy(alpha: 0.2 * a)!)
                ctx.setStrokeColor(accent.copy(alpha: 0.95 * a)!)
                ctx.setLineWidth(1.5)
                ctx.drawPath(using: .fillStroke)
            } else {
                // Over a cover, a dashed outline says the click takes it off.
                ctx.setFillColor(CGColor(gray: 1, alpha: 0.14 * a))
                ctx.fillPath()
                ctx.addPath(path)
                ctx.setStrokeColor(accent.copy(alpha: 0.95 * a)!)
                ctx.setLineWidth(1.5)
                ctx.setLineDash(phase: 0, lengths: [4, 3])
                ctx.strokePath()
                ctx.setLineDash(phase: 0, lengths: [])
            }
        }

        for f in flashes {
            let t = CGFloat(min(1, (now - f.start) / flashDuration)), e = 1 - (1 - t) * (1 - t)
            let r = g.view(f.rect)
            if f.adding {
                // The cover lands with a bright wash that settles, and a ring that spreads out.
                ctx.addPath(rounded(r))
                ctx.setFillColor(CGColor(gray: 1, alpha: 0.55 * (1 - e)))
                ctx.fillPath()
                let grow = reduceMotion ? 0 : 6 * e
                ctx.addPath(rounded(r.insetBy(dx: -grow, dy: -grow)))
                ctx.setStrokeColor(accent.copy(alpha: 0.9 * (1 - e))!)
                ctx.setLineWidth(2)
                ctx.strokePath()
            } else {
                // Taken off: the outline lingers and fades where the cover was.
                let shrink = reduceMotion ? 0 : 3 * e
                ctx.addPath(rounded(r.insetBy(dx: shrink, dy: shrink)))
                ctx.setStrokeColor(accent.copy(alpha: 0.8 * (1 - e))!)
                ctx.setLineWidth(1.5)
                ctx.setLineDash(phase: 0, lengths: [4, 3])
                ctx.strokePath()
                ctx.setLineDash(phase: 0, lengths: [])
            }
        }
    }
}

extension PolishCanvas {
    /// Where a source pixel is in this view, for tests driving the canvas with events.
    func viewPoint(_ p: CGPoint) -> CGPoint { geometry?.view(p) ?? p }
}
